-- |
-- Module      : Haskoin.Store.StartSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The start of a store with Podman ("Haskoin.Store.Start"): its own node
-- and Valkey when nothing runs, the user's node found where its
-- @bitcoin-cli@ finds it, the Redis on the default port, a store killed
-- and started again, and two stores on one folder. Each example has a home
-- of its own, so that the machine's own node and Redis are never found:
-- the user's node of an example runs in a container, with its data
-- directory, its configuration and its ZeroMQ sockets at the same paths
-- inside as on this machine, and its RPC published on a free port of
-- @127.0.0.1@, as a node installed on the machine has them. The Redis of
-- an example is looked for on a port of its own.
--
-- The decisions themselves are tested whole, without Podman, in
-- "Haskoin.Store.ResolveSpec".
module Haskoin.Store.StartSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Time.Clock (UTCTime)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryReadMVar)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Data.Aeson qualified as A
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Store.Bootstrap (Confirmed (..), HandOver (..), handOverPath, readHandOver)
import Haskoin.Store.Bootstrap.FromNode (defaultMargin)
import Haskoin.Store.Data (Except (BehindFleet), HealthCheck (..), NodeHealth (..), isOK)
import Haskoin.Store.Prepare (DatabaseState (..), PrepareConfig (..), Preparing (..), databaseState, prepare)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), servePreparing)
import Network.HTTP.Client (defaultManagerSettings, httpLbs, newManager, parseRequest, responseBody, responseStatus)
import Network.HTTP.Types (status200, statusCode)
import Network.Wai (responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket)
import System.IO (stderr, hPutStrLn)
import Control.Exception (bracket, finally, try)
import Control.Monad (forM, forM_, forever, void)
import Data.Aeson (Value (..))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.List (isInfixOf, isPrefixOf)
import Data.Maybe (fromJust)
import Data.Text qualified as T
import Data.Vector qualified as V
import Haskoin
  ( Address (..),
    BlockHash,
    Network (..),
    addrToText,
    bchRegTest,
    btcRegTest,
    hexToBlockHash,
    ripemd160,
  )
import Haskoin.Bitcoind.Local (Environment (..), Platform (..))
import Haskoin.Bitcoind.Rpc (NodeKind (..), RpcConfig, call, describeRpcError, rawMethod)
import Haskoin.Store (Store (..), StoreConfig (..), settledConfig, withStore)
import Haskoin.Store.Container
  ( Launch (..),
    Podman,
    awaitExit,
    containerName,
    findPodman,
    label,
    launch,
    podmanRun,
    podmanStatus,
    release,
  )
import Haskoin.Store.Container.Image (ensureImage, nodeDaemon, nodeRecipe, releaseOf)
import Haskoin.Store.Container.Image qualified as Image
import Haskoin.Store.Container.Node (parsePeer)
import Haskoin.Store.Container.Valkey (Valkey (..), ValkeyConfig (..), withValkey)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.IntegrationSpec (Server (..), baseConfig, getJSON, listening, webConfig, withTestLog)
import Haskoin.Store.Web (runWebSocket)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Manager.Config qualified as Manager
import Haskoin.Store.Node.Rpc (parseRpcUrl)
import Haskoin.Bitcoind.Config (NodeNetwork)
import Haskoin.Store.Container.Node (Peer)
import Haskoin.Store.Resolve (Given (..), noArguments, nodeNetworkFor)
import Haskoin.Store.Start (StartConfig (..), Started (..), StoreLocked (..), withStart)
import Haskoin.Store.Startup (StartupError (..))
import Network.Socket
  ( Family (..),
    SockAddr (..),
    Socket,
    SocketType (..),
    accept,
    bind,
    close,
    defaultProtocol,
    getSocketName,
    listen,
    socket,
    tupleToHostAddress,
  )
import Network.Socket.ByteString (recv, sendAll)
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    getFileSize,
    getModificationTime,
    listDirectory,
  )
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hFlush, hGetLine, hSetBuffering, stdout)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process (CreateProcess (..), StdStream (..), createProcess, getPid, proc, waitForProcess)
import Test.Hspec

spec :: Spec
spec = do
  role <- runIO (lookupEnv ownerVariable)
  case role of
    Just dir -> describe "start-owner-role" (it "holds a store's containers until it is killed" (ownerRole dir))
    Nothing -> do
      usable <- runIO podmanReady
      case usable of
        Left why -> it "starts what a store needs" (pendingWith why)
        Right () -> aroundAll (\act -> findPodman >>= either (fail . show) act) everything

-- | The variable that makes this program the store of the example of a
-- store killed: the folder of the store.
ownerVariable :: String
ownerVariable = "HASKOIN_START_OWNER"

everything :: SpecWith Podman
everything = do
  -- each in a group of its own, so that each runs in a process of its own
  -- (@slow-specs@)
  forM_ [btcRegTest, bchRegTest] $ \net ->
    describe ("the store's own node of " <> net.name) $
      it "runs, with its own Valkey, when nothing runs, publishes its peer port, and is followed" (ownNode net)
  describe "the store's own node with --peer" $
    it "connects to those peers alone and publishes no port" ownPeers
  describe "a store killed" $
    it "leaves containers that the next start replaces" killed
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    describe ("the user's " <> show kind) $
      it "is found where bitcoin-cli finds it, decides the network, and is followed" (found kind)
  describe "the user's node without ZeroMQ" $
    it "is refused, with the lines to add to its configuration" noZmq
  describe "the user's node with its topics on two addresses" $
    it "is followed at both" twoAddresses
  describe "the user's node with --peer, and the Redis on the default port" $
    it "refuses the peers, takes that Redis, and starts no container" foreignAndRedis
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    describe ("an empty store of the user's " <> show kind <> " with a chain longer than the margin") $
      it "builds its database by the bootstrap, and answers as a store that followed from genesis" (bootstrapped kind)
  describe "an empty store of its own node" $
    it "waits for the node's initial download, says so on /health, and then follows" waitsForDownload
  describe "a store whose database has data" $
    it "never bootstraps by itself, however far behind its node is" (hasData)

-------------------------------------------------------------------------------
-- The store's own node
-------------------------------------------------------------------------------

ownNode :: Network -> Podman -> IO ()
ownNode net p = withDir $ \dir -> withTestLog $ \logger _ -> withClosedPort $ \redisPort -> do
  p2p <- freePort
  let cfg = (startConfig logger dir redisPort) {given = asking (nodeNetworkFor net) [], p2pPort = Just p2p}
      folder = dir </> "store" </> net.name
  cleaning p folder $ do
    withStart cfg $ \started -> do
      started.network.name `shouldBe` net.name
      started.folder `shouldBe` folder
      started.follow.embedded `shouldBe` True
      started.redis `shouldSatisfy` isPrefixOf "unix:"
      ports <- podmanRun p ["port", containerName "node" (folder </> "node")] >>= orFail
      ports `shouldSatisfy` isInfixOf (":" <> show p2p)
      -- a second store on the folder stops before it starts anything
      second <- try (withStart cfg (\_ -> return ()))
      either (\(StoreLocked d) -> d) (const "started") second `shouldBe` folder
      follows logger net started
    -- the store stopped its containers
    leftOf p folder `shouldReturn` []

ownPeers :: Podman -> IO ()
ownPeers p = withDir $ \dir -> withTestLog $ \logger _ -> withClosedPort $ \redisPort -> do
  peer <- either (fail . show) return (parsePeer "192.0.2.1:18444")
  let cfg = (startConfig logger dir redisPort) {given = asking (nodeNetworkFor btcRegTest) [peer]}
      folder = dir </> "store" </> btcRegTest.name
  cleaning p folder $ withStart cfg $ \started -> do
    podmanRun p ["port", containerName "node" (folder </> "node")] `shouldReturn` Right ""
    -- the node is told to connect to the peer alone
    args <- podmanRun p ["inspect", "--format", "{{.Args}}", containerName "node" (folder </> "node")] >>= orFail
    args `shouldSatisfy` isInfixOf "-connect=192.0.2.1:18444"
    started.follow.embedded `shouldBe` True

-- | A store killed with @SIGKILL@, in a process of its own; the next start
-- on its folder waits for its containers to stop, and replaces them.
killed :: Podman -> IO ()
killed p = withDir $ \dir -> withTestLog $ \logger _ -> withClosedPort $ \redisPort -> do
  exe <- getExecutablePath
  environment <- getEnvironment
  let folder = dir </> "store" </> btcRegTest.name
      child =
        (proc exe ["--match", "start-owner-role"])
          { env = Just ((ownerVariable, dir) : environment),
            std_out = CreatePipe,
            close_fds = True
          }
  cleaning p folder $ do
    (_, Just out, _, ph) <- createProcess child
    hSetBuffering out LineBuffering
    let awaitReady = hGetLine out >>= \l -> if l == "READY" then return () else awaitReady
    awaitReady
    getPid ph >>= maybe (fail "the store has no pid") (signalProcess sigKILL)
    _ <- waitForProcess ph
    withStart (killedConfig logger dir redisPort) $ \started -> do
      started.follow.embedded `shouldBe` True
      logText <- B.readFile (folder </> "node" </> "regtest" </> "debug.log")
      -- the node of the killed store stopped cleanly before this one started
      "Shutdown done" `B.isInfixOf` logText `shouldBe` True
      follows logger btcRegTest started

-- | The store of 'killed', with no published port.
killedConfig :: Logger -> FilePath -> Int -> StartConfig
killedConfig logger dir redisPort =
  (startConfig logger dir redisPort)
    { given = asking (nodeNetworkFor btcRegTest) (either (error . show) pure (parsePeer "192.0.2.1"))
    }

-- | The killed store: start, say so, and wait to be killed.
ownerRole :: FilePath -> IO ()
ownerRole dir = withTestLog $ \logger _ -> withClosedPort $ \redisPort ->
  withStart (killedConfig logger dir redisPort) $ \_ -> do
    hSetBuffering stdout LineBuffering
    putStrLn "READY"
    hFlush stdout
    forever (void getLine)

-------------------------------------------------------------------------------
-- The user's node
-------------------------------------------------------------------------------

found :: NodeKind -> Podman -> IO ()
found kind p = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNode p dir kind (allAt kind (dir </> "z" </> "zmq.sock")) $ \rpc ->
    withValkeyIn p dir $ \url -> do
      let cfg = (startConfig logger dir 1) {redisUrl = Just (T.pack url)}
          net = regtestOf kind
          folder = dir </> "store" </> net.name
      withStart cfg $ \started -> do
        -- no --net: the node decides
        started.network.name `shouldBe` net.name
        started.follow.embedded `shouldBe` False
        started.follow.zmq `shouldBe` Nothing
        started.follow.blocks `shouldBe` Just (dir </> "home" </> ".bitcoin" </> "regtest" </> "blocks")
        follows logger net started
        _ <- mine rpc net
        return ()
      leftOf p folder `shouldReturn` []

noZmq :: Podman -> IO ()
noZmq p = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNode p dir BitcoinCore [] $ \_ ->
    withValkeyIn p dir $ \url ->
      withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started ->
        try (withStore (storeOf logger started) (\_ -> return ())) >>= \case
          Left (StartupError why) -> do
            T.unpack why `shouldSatisfy` isInfixOf "zmqpubhashblock="
            T.unpack why `shouldSatisfy` isInfixOf "zmqpubsequence="
          Right () -> expectationFailure "The store followed a node that publishes nothing"

twoAddresses :: Podman -> IO ()
twoAddresses p = withDir $ \dir -> withTestLog $ \logger _ -> do
  let a = dir </> "z" </> "a.sock"
      b = dir </> "z" </> "b.sock"
      lines' = [("hashblock", a), ("hashtx", b), ("sequence", b)]
  withUserNode p dir BitcoinCore lines' $ \_ ->
    withValkeyIn p dir $ \url ->
      withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started ->
        follows logger btcRegTest started

foreignAndRedis :: Podman -> IO ()
foreignAndRedis p = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNode p dir BitcoinCashNode (allAt BitcoinCashNode (dir </> "z" </> "zmq.sock")) $ \_ ->
    withFakeRedis $ \redisPort -> do
      peer <- either (fail . show) return (parsePeer "192.0.2.1")
      let cfg = startConfig logger dir redisPort
          folder = dir </> "store" </> bchRegTest.name
      try (withStart cfg {given = asking Nothing [peer]} (\_ -> return ())) >>= \case
        Left (StartupError why) -> do
          T.unpack why `shouldSatisfy` isInfixOf "--peer (or PEERS) is for the store's own node"
          T.unpack why `shouldSatisfy` isInfixOf "the node that it found"
        Right () -> expectationFailure "The store took --peer with the user's node"
      withStart cfg $ \started -> do
        started.redis `shouldBe` "redis://127.0.0.1:" <> show redisPort
        started.network.name `shouldBe` bchRegTest.name
      leftOf p folder `shouldReturn` []

-------------------------------------------------------------------------------
-- An empty store ("Haskoin.Store.Prepare")
-------------------------------------------------------------------------------

-- | A store started with no argument in an empty folder, on the user's
-- node with 130 blocks and its index of coin statistics: the bootstrap
-- builds its database to block 30, checked by the node; started again, it
-- does nothing more. The store then follows the node to its tip, and
-- answers the blocks, the transactions and the address of the miner as a
-- store that followed the same node from the genesis block does. Neither
-- the bootstrap nor the store adds a file to the node's folder, or
-- changes one of its block files.
bootstrapped :: NodeKind -> Podman -> IO ()
bootstrapped kind p = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNodeWith p dir kind ["coinstatsindex=1"] (allAt kind (dir </> "z" </> "zmq.sock")) $ \rpc ->
    withValkeyIn p dir $ \url -> withValkeyIn p (dir </> "genesis") $ \genesisUrl -> do
      let net = regtestOf kind
      tip <- mineMany rpc net 130
      let nodeFolder = dir </> "home" </> ".bitcoin" </> "regtest"
      filesBefore <- filesOf nodeFolder
      withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started -> do
        let settled = started.folder </> "settled"
        reports <- newIORef []
        took <- timed (prepare (prepareConfig logger started (\r -> modifyIORef' reports (r :))))
        hPutStrLn stderr ("The bootstrap of " <> net.name <> " took " <> show took <> " s")
        handOver <- readHandOver settled >>= maybe (fail "no hand-over") return
        (handOver.height, handOver.confirmed) `shouldBe` (30, ByNode)
        said <- readIORef reports
        map (.doing) said `shouldSatisfy` any ("building its database by the bootstrap" `T.isPrefixOf`)
        -- taken over only when the store opens it: a start before that,
        -- after a crash, finds the hand-over and does nothing more
        databaseState net started.folder `shouldReturn` EmptyDatabase
        prepare (prepareConfig logger started (\_ -> return ()))
        readHandOver settled `shouldReturn` Just handOver
        let booted = (storeOf logger started) {settled = Just (settledConfig settled)}
            genesis = (baseConfig net logger (dir </> "genesis-db") genesisUrl) {Manager.follow = Just started.follow}
            miner = T.unpack (addressText net)
        serving logger booted $ \fromBoot -> serving logger genesis $ \fromGenesis -> do
          waitBest fromBoot.store tip
          waitBest fromGenesis.store tip
          txids <- concat <$> mapM (txidsAt rpc) [0 .. 130]
          let paths =
                ["/block/height/" <> show h | h <- [0 .. 130 :: Int]]
                  <> ["/transaction/" <> t | t <- txids]
                  <> ["/address/" <> miner <> "/balance", "/address/" <> miner <> "/transactions?limit=200"]
          forM_ paths $ \path -> do
            a <- getJSON fromBoot.server path
            b <- getJSON fromGenesis.server path
            (path, a) `shouldBe` (path, b)
            fst a `shouldBe` 200
        -- the store and its bootstrap wrote nothing in the node's folder
        filesAfter <- filesOf nodeFolder
        let new = [f | f@(path, _) <- filesAfter, path `notElem` map fst filesBefore, not (nodeMade path)]
            changed = [(path, was) | (path, was) <- filesBefore, readOnly path, lookup path filesAfter /= Just was]
        (new, changed) `shouldBe` ([], [])
  where
    -- what the node writes by itself: its databases, its log and its state
    nodeMade path = any (`isPrefixOf` path) ["blocks/index/", "chainstate/", "indexes/"] || '/' `notElem` path
    -- the files that the store reads, which nothing writes once the node
    -- has its blocks
    readOnly path = any (`isPrefixOf` path) ["blocks/blk", "blocks/rev", "blocks/xor"]

-- | The hashes of the transactions of the block at a height of the node.
txidsAt :: RpcConfig -> Int -> IO [String]
txidsAt rpc h = do
  hash <- call rpc (rawMethod "getblockhash" [Number (fromIntegral h)]) >>= orFail
  call rpc (rawMethod "getblock" [hash, Number 1]) >>= orFail >>= \case
    Object o | Just (Array ts) <- KeyMap.lookup "tx" o -> return [T.unpack t | String t <- V.toList ts]
    v -> fail ("getblock answered " <> show v)

-- | The files under a folder, with their sizes and times of change, by
-- their paths in it.
filesOf :: FilePath -> IO [(FilePath, (Integer, UTCTime))]
filesOf top = go ""
  where
    go rel = do
      names <- listDirectory (top </> rel)
      concat <$> forM names (\n -> entry (if null rel then n else rel </> n))
    entry rel = do
      isDir <- doesDirectoryExist (top </> rel)
      if isDir
        then go rel
        else do
          size <- getFileSize (top </> rel)
          time <- getModificationTime (top </> rel)
          return [(rel, (size, time))]

-- | A store and its web server on a Unix socket, for an action.
serving :: Logger -> StoreConfig -> (Serving -> IO a) -> IO a
serving logger cfg go =
  withStore cfg $ \store -> listening $ \(sock, server) ->
    withAsync (runWebSocket (webConfig logger store) sock) $ \a -> link a >> go Serving {store, server}

data Serving = Serving {store :: !Store, server :: !Server}

-- | The store's own regtest node starts with its genesis block alone, in
-- its initial download: the store waits, and @\/health@ says so (503,
-- @synced@ false, what it waits for). A block ends the download; the
-- chain, of one block, is shorter than the margin, so the store follows
-- it from the genesis block, with no bootstrap. The socket of the server
-- that said so is the store's web server's after it.
waitsForDownload :: Podman -> IO ()
waitsForDownload p = withDir $ \dir -> withTestLog $ \logger _ -> withClosedPort $ \redisPort -> do
  let cfg = (startConfig logger dir redisPort) {given = asking (nodeNetworkFor btcRegTest) []}
      folder = dir </> "store" </> btcRegTest.name
  cleaning p folder $ withStart cfg $ \started -> do
    args <- podmanRun p ["inspect", "--format", "{{.Args}}", containerName "node" (folder </> "node")] >>= orFail
    args `shouldSatisfy` isInfixOf "-coinstatsindex=1"
    state <- newTVarIO Preparing {doing = "starting", rpc = False, synced = False, headers = Nothing}
    done <- newEmptyMVar
    bracket loopback close $ \sock -> do
      port <- portOf sock
      manager <- newManager defaultManagerSettings
      let web =
            PreparingWeb
              { net = btcRegTest,
                version = "test",
                embedded = True,
                maxLaggingBlocks = 3,
                blockTimeout = 7200,
                txTimeout = 600,
                maxPendingTxs = 100,
                tls = Nothing
              }
          get path = do
            req <- parseRequest ("http://127.0.0.1:" <> show port <> path)
            r <- httpLbs req manager
            return (statusCode (responseStatus r), responseBody r)
      withAsync (servePreparing web sock state) $ \_ ->
        withAsync (prepare (prepareConfig logger started (atomically . writeTVar state)) >> putMVar done ()) $ \_ -> do
          -- the store says that it waits for the download
          atomically $
            readTVar state >>= \s' -> check ("waiting for its node's initial block download" `T.isPrefixOf` s'.doing)
          (code, body) <- get "/health"
          code `shouldBe` 503
          health :: HealthCheck <- either fail return (A.eitherDecode body)
          (fmap (.synced) health.node, fmap (.embedded) health.node, isOK health)
            `shouldBe` (Just False, Just True, False)
          fmap (.stop) health.node `shouldSatisfy` maybe False (maybe False ("initial block download" `T.isInfixOf`))
          (code', body') <- get "/block/best"
          (code', A.decode body') `shouldBe` (503, Just (A.toJSON BehindFleet))
          -- nothing done until a block ends the download
          tryReadMVar done `shouldReturn` Nothing
          _ <- mine started.follow.rpc btcRegTest
          takeMVar done
      doesFileExist (handOverPath (folder </> "settled")) `shouldReturn` False
      databaseState btcRegTest folder `shouldReturn` EmptyDatabase
      -- the socket listens still, for the store's web server
      let ok _ respond = respond (responseLBS status200 [] "ok")
      withAsync (runSettingsSocket defaultSettings sock ok) $ \_ ->
        get "/" `shouldReturn` (200, "ok")
    follows logger btcRegTest started
  where
    loopback = do
      s <- socket AF_INET Stream defaultProtocol
      bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
      listen s 8
      return s

-- | A store that followed its node's short chain, stopped while the node
-- found 150 blocks more: started again, it does not bootstrap, and
-- catches up block by block.
hasData :: Podman -> IO ()
hasData p = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNodeWith p dir BitcoinCore ["coinstatsindex=1"] (allAt BitcoinCore (dir </> "z" </> "zmq.sock")) $ \rpc ->
    withValkeyIn p dir $ \url -> do
      let cfg = (startConfig logger dir 1) {redisUrl = Just (T.pack url)}
          folder = dir </> "store" </> btcRegTest.name
      -- a block ends the node's initial download: its genesis block alone
      -- is too old
      _ <- mine rpc btcRegTest
      withStart cfg $ \started -> do
        prepare (prepareConfig logger started (\_ -> return ()))
        follows logger btcRegTest started
      databaseState btcRegTest folder `shouldReturn` HasData
      tip <- mineMany rpc btcRegTest 150
      withStart cfg $ \started -> do
        reports <- newIORef []
        prepare (prepareConfig logger started (\r -> modifyIORef' reports (r :)))
        readIORef reports `shouldReturn` []
        readHandOver (folder </> "settled") `shouldReturn` Nothing
        withStore (storeOf logger started) (`waitBest` tip)

-- | The preparation of a store, as the program runs it.
prepareConfig :: Logger -> Started -> (Preparing -> IO ()) -> PrepareConfig
prepareConfig logger started report =
  PrepareConfig
    { net = started.network,
      folder = started.folder,
      node = started.follow,
      margin = defaultMargin,
      rpcWait = 1000000,
      logger,
      report
    }

-- | Seconds that an action took.
timed :: IO () -> IO Double
timed act = do
  t0 <- getPOSIXTime
  act
  t1 <- getPOSIXTime
  return (realToFrac (t1 - t0))

-- | Mine blocks to the address of 'mine': the hash of the last.
mineMany :: RpcConfig -> Network -> Int -> IO BlockHash
mineMany rpc net n =
  call rpc (rawMethod "generatetoaddress" [Number (fromIntegral n), String (addressText net)]) >>= \case
    Right (Array hs)
      | Just (String h) <- V.unsnoc hs >>= Just . snd ->
          maybe (fail ("not a hash: " <> T.unpack h)) return (hexToBlockHash h)
    Right v -> fail ("generatetoaddress answered " <> show v)
    Left e -> fail (T.unpack (describeRpcError e))

-- | The address that the blocks of 'mine' pay.
minerAddress :: Network -> Address
minerAddress _ = PubKeyAddress (ripemd160 (C.pack "haskoin-store start"))

-- | 'minerAddress' as text.
addressText :: Network -> Text
addressText net = fromJust (addrToText net (minerAddress net))

-- | The topics that a store hears of a node, all at one socket.
allAt :: NodeKind -> FilePath -> [(String, FilePath)]
allAt kind path = [(t, path) | t <- topics]
  where
    topics = case kind of
      BitcoinCore -> ["hashblock", "hashtx", "sequence"]
      BitcoinCashNode -> ["hashblock", "hashtx", "hashds"]

-- | A node of the user's, in a container: its data directory is
-- @~\/.bitcoin@ of the example's home, at the same path inside, with a
-- @bitcoin.conf@ for regtest; its RPC on a free port of @127.0.0.1@,
-- with a user and a password; its ZeroMQ topics at the sockets given, in
-- a folder at the same path inside. Gives its RPC as the tests reach it.
withUserNode :: Podman -> FilePath -> NodeKind -> [(String, FilePath)] -> (RpcConfig -> IO a) -> IO a
withUserNode p dir kind = withUserNodeWith p dir kind []

-- | 'withUserNode', with more lines in the default section of its
-- @bitcoin.conf@.
withUserNodeWith :: Podman -> FilePath -> NodeKind -> [String] -> [(String, FilePath)] -> (RpcConfig -> IO a) -> IO a
withUserNodeWith p dir kind extra zmq act = do
  port <- freePort
  let home = dir </> "home"
      datadir = home </> ".bitcoin"
      zdir = dir </> "z"
      runDir = dir </> "user-run"
      name = containerName "user-node" datadir
      scheme = case kind of
        BitcoinCore -> "unix:"
        BitcoinCashNode -> "ipc://"
      conf =
        unlines $
          [ "regtest=1",
            "server=1",
            "disablewallet=1"
          ]
            <> extra
            <> [ "[regtest]",
                 "rpcport=" <> show port,
                 "rpcbind=0.0.0.0",
                 "rpcallowip=0.0.0.0/0",
                 "rpcuser=user",
                 "rpcpassword=password",
                 "dbcache=16",
                 "maxmempool=16"
               ]
            <> ["zmqpub" <> t <> "=" <> scheme <> path | (t, path) <- zmq]
  mapM_ (createDirectoryIfMissing True) [datadir, zdir, runDir]
  writeFile (datadir </> "bitcoin.conf") conf
  image <- ensureImage p workDir (\_ -> return ()) (nodeRecipe (releaseOf (imageKind kind))) >>= orFail
  bracket
    ( launch
        Launch
          { podman = p,
            name,
            labelled = label datadir,
            runDir,
            owner = "owner.sock",
            identity = ["--userns=keep-id"],
            options =
              [ "--volume",
                datadir <> ":" <> datadir,
                "--volume",
                zdir <> ":" <> zdir,
                "--publish",
                "127.0.0.1:" <> show port <> ":" <> show port
              ],
            image,
            command = ["-", nodeDaemon, "-datadir=" <> datadir, "-printtoconsole=1"],
            ready = ("init message: Done loading" `T.isSuffixOf`),
            log = \_ -> return ()
          }
        >>= orFail
    )
    (\r -> release r >> void (awaitExit r))
    (\_ -> act (userRpc port))
    `finally` podmanStatus p ["rm", "--force", "--ignore", name]
  where
    imageKind = \case
      BitcoinCore -> Image.BitcoinCore
      BitcoinCashNode -> Image.BitcoinCashNode

-- | The RPC of 'withUserNode', with the credentials of its configuration.
userRpc :: Int -> RpcConfig
userRpc port =
  either (error . T.unpack) id (parseRpcUrl ("http://user:password@127.0.0.1:" <> show port <> "/") Nothing)

-------------------------------------------------------------------------------
-- The store
-------------------------------------------------------------------------------

-- | What a user gives: a network or none, and peers.
asking :: Maybe NodeNetwork -> [Peer] -> Given
asking network peers = Given {network, node = Nothing, ownNode = False, peers, published = False}

-- | A start with nothing given, a home of its own and Redis looked for on
-- a port given.
startConfig :: Logger -> FilePath -> Int -> StartConfig
startConfig logger dir redisPort =
  StartConfig
    { given = noArguments,
      redisUrl = Nothing,
      redisPort,
      environment = Environment {home = Just (dir </> "home"), workingDirectory = dir, platform = Unix},
      dir = dir </> "store",
      nodeBlocks = Nothing,
      p2pPort = Nothing,
      rpcPublished = Nothing,
      rpcWait = 1000000,
      logger
    }

-- | The store of what a start gave, as the program runs it.
storeOf :: Logger -> Started -> StoreConfig
storeOf logger started =
  (baseConfig started.network logger (started.folder </> "db") started.redis) {Manager.follow = Just started.follow}

-- | The store follows the node: a block mined is the store's best block.
follows :: Logger -> Network -> Started -> IO ()
follows logger net started =
  withStore (storeOf logger started) $ \store -> do
    h <- mine started.follow.rpc net
    waitBest store h

-- | Mine a block to an address that no one holds: its hash.
mine :: RpcConfig -> Network -> IO BlockHash
mine rpc net = do
  call rpc (rawMethod "generatetoaddress" [Number 1, String (addressText net)]) >>= \case
    Right (Array hs)
      | [String h] <- V.toList hs ->
          maybe (fail ("not a hash: " <> T.unpack h)) return (hexToBlockHash h)
    Right v -> fail ("generatetoaddress answered " <> show v)
    Left e -> fail (T.unpack (describeRpcError e))

waitBest :: Store -> BlockHash -> IO ()
waitBest store h = go (480 :: Int)
  where
    go n = do
      best <- Q.getBestBlock store.db
      if best == Just h
        then return ()
        else
          if n <= 0
            then expectationFailure ("The store did not reach block " <> show h)
            else threadDelay 250000 >> go (n - 1)

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | The store's containers of a folder, which none should outlive.
leftOf :: Podman -> FilePath -> IO [String]
leftOf p folder =
  concat <$> mapM names ["node", "valkey"]
  where
    names what = do
      let (k, v) = label (folder </> what)
      listed <- podmanRun p ["ps", "--all", "--filter", "label=" <> k <> "=" <> v, "--format", "{{.Names}}"]
      lines <$> orFail listed

-- | Run an action, and remove the store's containers of a folder after it
-- whatever happens.
cleaning :: Podman -> FilePath -> IO a -> IO a
cleaning p folder act =
  act `finally` mapM_ remove ["node", "valkey"]
  where
    remove w = podmanStatus p ["rm", "--force", "--ignore", containerName w (folder </> w)]

-- | A Valkey of the store's library, in a folder of the example, for the
-- examples that give their Redis: its address.
withValkeyIn :: Podman -> FilePath -> (String -> IO a) -> IO a
withValkeyIn p dir act = do
  r <-
    withValkey
      ValkeyConfig
        { podman = p,
          dataDir = dir </> "valkey",
          runDir = dir </> "valkey-run",
          workDir,
          maxMemory = Nothing,
          log = \_ -> return ()
        }
      (\v -> act v.url)
  either (fail . show) return r

-- | A port of 127.0.0.1 bound and not listened on, held for an action: a
-- connection to it is refused, as to a port that nothing listens on.
withClosedPort :: (Int -> IO a) -> IO a
withClosedPort act = bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  portOf s >>= act

-- | Something on a port of 127.0.0.1 that answers @+PONG@ to anything, as
-- a Redis answers @PING@: what the start takes for a Redis.
withFakeRedis :: (Int -> IO a) -> IO a
withFakeRedis act = bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  listen s 8
  port <- portOf s
  let serve = forever $ do
        (c, _) <- accept s
        (void (recv c 4096) >> sendAll c "+PONG\r\n") `finally` close c
  withAsync serve (\_ -> act port)

freePort :: IO Int
freePort = bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  portOf s

portOf :: Socket -> IO Int
portOf s =
  getSocketName s >>= \case
    SockAddrInet port _ -> return (fromIntegral port)
    a -> fail ("not an IPv4 address: " <> show a)

regtestOf :: NodeKind -> Network
regtestOf = \case
  BitcoinCore -> btcRegTest
  BitcoinCashNode -> bchRegTest

-- | Where the images are built, shared with "Haskoin.Store.ContainerSpec".
workDir :: FilePath
workDir = "/tmp/haskoin-store-container-builds"

-- | A temporary directory with a short path, for the Unix sockets.
withDir :: (FilePath -> IO a) -> IO a
withDir = withSystemTempDirectory "hss"

orFail :: (Show e) => Either e a -> IO a
orFail = either (fail . show) return
