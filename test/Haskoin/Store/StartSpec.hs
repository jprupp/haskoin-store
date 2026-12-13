-- |
-- Module      : Haskoin.Store.StartSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The start of a store ("Haskoin.Store.Start"): the user's node found
-- where its @bitcoin-cli@ finds it, the Redis on the default port, two
-- stores on one folder, and the refusals when no node or no Redis runs.
-- Each example has a home that is not the user's, so that the machine's
-- own node and Redis are never found: the user's node of an example runs
-- on the services of the suite ("Haskoin.Store.Services"), as a plain
-- process or in a container of testbed, with its data directory, its
-- configuration and its ZeroMQ sockets at the same paths inside as on
-- this machine, and its RPC on a port of @127.0.0.1@, as a node
-- installed on the machine has them. The Redis of an example is looked
-- for on a port of its own.
--
-- The examples whose node has the same configuration share it: one node
-- of each kind with its index of coin statistics and its topics at one
-- socket ('sharedNode'), each example with a store folder of its own
-- beside it, in any order. A node of another configuration (no ZeroMQ,
-- topics at two addresses, a node still in its initial download) is the
-- example's own.
--
-- The decisions themselves are tested whole, without Podman, in
-- "Haskoin.Store.ResolveSpec".
module Haskoin.Store.StartSpec (spec) where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryReadMVar)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket, finally, try)
import Control.Monad (forM, forM_, forever, unless, void)
import Data.Aeson (Value (..))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as C
import Data.Either (isRight)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, isPrefixOf)
import Data.Maybe (fromJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime)
import Data.Vector qualified as V
import Database.RocksDB (get, put)
import Database.RocksDB.Query (insert)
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
import Haskoin.Store (Store (..), StoreConfig (..), withStore)
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Data
  ( BlockData (..),
    Check (..),
    Detail (..),
    Except (BehindFleet),
    Health (..),
    PreparationHealth (..),
    PreparePhase (..),
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Types (VersionKey (..))
import Haskoin.Store.Database.Version (currentVersion, storedVersion, versionRefusal)
import Haskoin.Store.Histories (allFamilies)
import Haskoin.Store.Integration.Image (bchnImage, coreImage)
import Haskoin.Store.Integration.Node (quietNetwork)
import Haskoin.Store.Integration.Node qualified as Node
import Haskoin.Store.Integration.Secret (newPassword)
import Haskoin.Store.Integration.Temp (withSocketDirectory)
import Haskoin.Store.Integration.Wait (holdsWithin)
import Haskoin.Store.IntegrationSpec (Server (..), baseConfig, getJSON, listening, webConfig, withTestLog)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Manager.Config qualified as Manager
import Haskoin.Store.Node.Rpc (parseRpcUrl)
import Haskoin.Store.Prepare
  ( Ask (..),
    DatabaseState (..),
    PrepareConfig (..),
    PrepareFailed (..),
    askAgain,
    bootstrapMarker,
    databaseState,
    newAsk,
    prepare,
    replacedFolder,
  )
import Haskoin.Store.Resolve (Given (..), podSection)
import Haskoin.Store.Services (Backend (..), backend, nodeVariable, nodeVersion, programPath)
import Haskoin.Store.Services qualified as Services
import Haskoin.Store.Start (StartConfig (..), Started (..), StoreLocked (..), withStart)
import Haskoin.Store.Startup (StartupError (..))
import Haskoin.Store.Web (runWebSocket)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), servePreparing)
import Network.HTTP.Client (defaultManagerSettings, httpLbs, newManager, parseRequest, responseBody, responseStatus)
import Network.HTTP.Types (status200, statusCode)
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
import Network.Wai (responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket)
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    getFileSize,
    getModificationTime,
    listDirectory,
  )
import System.FilePath (takeFileName, (</>))
import System.Posix.Files (setFileMode)
import Test.Hspec
import Testbed.Address qualified as Process (Address (..))
import Testbed.Container
  ( ContainerSpec (..),
    Endpoint (..),
    address,
    container,
    containerGroup,
    withGroup,
  )
import Testbed.Container qualified as Container (Address (..), GroupSpec (..))
import Testbed.Process (Listen (..), Place (..), Process (..), Ready (..), process, processPlace, withProcess)

spec :: Spec
spec = do
  describe "a store with no node and no Redis" $
    it "does not start, and says what is missing and what to set" nothingRuns
  everything

everything :: Spec
everything = do
  -- each group runs in a process of its own (@slow-specs@); the examples
  -- of a shared node one after the other, in one process
  describe "the user's BitcoinCore with its index of coin statistics" $ aroundAll (sharedNode BitcoinCore) $ do
    it "is found where bitcoin-cli finds it, decides the network, and is followed" (found BitcoinCore)
    it "builds the database of an empty store by the bootstrap, as a store that followed from the genesis block" $
      bootstrapped BitcoinCore
    it "is followed on from a store whose database has data, block by block, however far behind it is" hasData
    it "refuses a database of an older version untouched, and with --replace-old-database builds it again" $
      olderDatabase
  describe "the user's BitcoinCashNode with its index of coin statistics" $ aroundAll (sharedNode BitcoinCashNode) $ do
    it "is found where bitcoin-cli finds it, decides the network, and is followed" (found BitcoinCashNode)
    it "builds the database of an empty store by the bootstrap, as a store that followed from the genesis block" $
      bootstrapped BitcoinCashNode
    it "takes the Redis on the default port, or refuses to start when none answers there" defaultRedis
  describe "the user's node without ZeroMQ" $
    it "is refused, with the lines to add to its configuration" noZmq
  describe "the user's node with its topics on two addresses" $
    it "is followed at both" twoAddresses
  describe "an empty store of a node in its initial download" $
    it "waits for the node's initial download, says so on /health, and then follows" waitsForDownload

-------------------------------------------------------------------------------
-- Nothing to follow
-------------------------------------------------------------------------------

-- | No node runs in the example's home, and nothing listens on its port
-- of Redis: the store does not start, and its error names what it looked
-- for, the setting to give, and the section of the README of the pod.
nothingRuns :: IO ()
nothingRuns = withDir $ \dir -> withTestLog $ \logger _ -> withClosedPort $ \redisPort ->
  try (withStart (startConfig logger dir redisPort) (\_ -> return ())) >>= \case
    Left (StartupError why) -> do
      why `shouldSatisfy` T.isInfixOf "none runs where bitcoin-cli would find it"
      why `shouldSatisfy` T.isInfixOf "--node-rpc (or NODE_RPC)"
      why `shouldSatisfy` T.isInfixOf podSection
    Right () -> expectationFailure "The store started with no node"

-------------------------------------------------------------------------------
-- The user's node
-------------------------------------------------------------------------------

found :: NodeKind -> Shared -> IO ()
found kind (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> do
    let cfg = (startConfigIn logger dir "found" 1) {redisUrl = Just (T.pack url)}
        net = regtestOf kind
        folder = dir </> "found" </> net.name
    withStart cfg $ \started -> do
      -- no --net: the node decides
      started.network.name `shouldBe` net.name
      started.folder `shouldBe` folder
      started.follow.zmq `shouldBe` Nothing
      started.follow.blocks `shouldBe` Just (dir </> "home" </> ".bitcoin" </> "regtest" </> "blocks")
      -- a second store on the folder stops before it looks for Redis
      second <- try (withStart cfg (\_ -> return ()))
      either (\(StoreLocked d) -> d) (const "started") second `shouldBe` folder
      follows logger net started
      _ <- mine rpc net
      return ()

noZmq :: IO ()
noZmq = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNode dir BitcoinCore [] $ \_ ->
    withValkey $ \url ->
      withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started ->
        try (withStore (storeOf logger started) (\_ -> return ())) >>= \case
          Left (StartupError why) -> do
            T.unpack why `shouldSatisfy` isInfixOf "zmqpubhashblock="
            T.unpack why `shouldSatisfy` isInfixOf "zmqpubsequence="
          Right () -> expectationFailure "The store followed a node that publishes nothing"

twoAddresses :: IO ()
twoAddresses = withDir $ \dir -> withTestLog $ \logger _ -> do
  let a = dir </> "z" </> "a.sock"
      b = dir </> "z" </> "b.sock"
      lines' = [("hashblock", a), ("hashtx", b), ("sequence", b)]
  withUserNode dir BitcoinCore lines' $ \_ ->
    withValkey $ \url ->
      withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started ->
        follows logger btcRegTest started

-- | The user's node, found, and a Redis looked for on the default port:
-- something that answers @+PONG@ there is taken; with nothing there, the
-- store does not start, and says what to set.
defaultRedis :: Shared -> IO ()
defaultRedis (Shared dir _) = withTestLog $ \logger _ -> do
  withFakeRedis $ \redisPort ->
    withStart (startConfigIn logger dir "default-redis" redisPort) $ \started -> do
      started.redis `shouldBe` "redis://127.0.0.1:" <> show redisPort
      started.network.name `shouldBe` bchRegTest.name
  withClosedPort $ \redisPort ->
    try (withStart (startConfigIn logger dir "default-redis" redisPort) (\_ -> return ())) >>= \case
      Left (StartupError why) -> do
        why `shouldSatisfy` T.isInfixOf ("none answers on port " <> T.pack (show redisPort))
        why `shouldSatisfy` T.isInfixOf "--redis-url (or REDIS_URL)"
        why `shouldSatisfy` T.isInfixOf podSection
      Right () -> expectationFailure "The store started with no Redis"

-------------------------------------------------------------------------------
-- An empty store ("Haskoin.Store.Prepare")
-------------------------------------------------------------------------------

-- | The user's regtest node, with its index of coin statistics, starts
-- with its genesis block alone, in its initial download: the store waits,
-- and @\/health@ says so (503, @synced@ false, what it waits for). A block
-- ends the download, and the store bootstraps its chain of one block with
-- the node's index, then follows the node from there. The socket of the
-- server that said so is the store's web server's after it.
waitsForDownload :: IO ()
waitsForDownload = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNodeWith dir BitcoinCore ["coinstatsindex=1"] (allAt BitcoinCore (dir </> "z" </> "zmq.sock")) $ \_ ->
    withValkey $ \url -> withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started -> do
      let folder = dir </> "store" </> btcRegTest.name
      state <-
        newTVarIO
          PreparationHealth
            { phase = PrepareStarting,
              rpc = False,
              synced = False,
              headers = Nothing,
              blocks = Nothing,
              index = Nothing,
              step = Nothing,
              problem = Nothing,
              rebuild = Nothing
            }
      done <- newEmptyMVar
      bracket loopback close $ \sock -> do
        port <- portOf sock
        manager <- newManager defaultManagerSettings
        ask <- newAsk
        let web = PreparingWeb {net = btcRegTest, version = "test", tls = Nothing, refresh = askAgain ask state}
            get path = do
              req <- parseRequest ("http://127.0.0.1:" <> show port <> path)
              r <- httpLbs req manager
              return (statusCode (responseStatus r), responseBody r)
        withAsync (servePreparing web sock state) $ \_ -> do
          let preparation = do
                c <- prepareConfig logger started (atomically . writeTVar state)
                prepare c {ask}
                putMVar done ()
          withAsync preparation $ \_ -> do
            -- the store says that it waits for the download
            atomically $
              readTVar state >>= \s' -> check (s'.phase == PrepareWaitingForDownload)
            -- the node says nothing when its download ends, only when it takes
            -- a block: each request asks it again, and is answered with what
            -- it said then
            calls <- readTVarIO ask.started
            (code, body) <- get "/health"
            calls' <- readTVarIO ask.started
            -- (the new subscription to the node's blocks may ask once more)
            calls' `shouldSatisfy` (>= calls + 1)
            readTVarIO ask.done >>= (`shouldSatisfy` (>= calls + 1))
            code `shouldBe` 503
            health :: Health <- either fail return (A.eitherDecode body)
            health.ok `shouldBe` False
            [(d.phase, d.synced) | Check {detail = PreparationDetail d} <- health.checks]
              `shouldBe` [(PrepareWaitingForDownload, False)]
            health.text `shouldSatisfy` T.isInfixOf "initial block download"
            (code', body') <- get "/block/best"
            (code', A.decode body') `shouldBe` (503, Just (A.toJSON BehindFleet))
            -- nothing done until a block ends the download
            tryReadMVar done `shouldReturn` Nothing
            _ <- mine started.follow.rpc btcRegTest
            takeMVar done
        databaseState btcRegTest folder `shouldReturn` HasData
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
-- found 150 blocks more: started again, it catches up block by block.
hasData :: Shared -> IO ()
hasData (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> do
    let cfg = (startConfigIn logger dir "has-data" 1) {redisUrl = Just (T.pack url)}
        folder = dir </> "has-data" </> btcRegTest.name
    -- a block ends the node's initial download: its genesis block alone
    -- is too old
    _ <- mine rpc btcRegTest
    withStart cfg $ \started -> do
      prepareConfig logger started (\_ -> return ()) >>= prepare
      follows logger btcRegTest started
    databaseState btcRegTest folder `shouldReturn` HasData
    tip <- mineMany rpc btcRegTest 150
    withStart cfg $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) >>= prepare
      readIORef reports `shouldReturn` []
      withStore (storeOf logger started) (`waitBest` tip)

-- | A store whose database a release of an older version wrote: without
-- @--replace-old-database@ it refuses the database, and no file of it
-- changes; with it, the store deletes the database and builds it again by
-- the bootstrap, to the node's best block, and says why on each report of
-- the preparation (what @\/health@ serves). The old database is made by a
-- bootstrap of this store, with an older version written over its own and
-- a key that only it has.
olderDatabase :: Shared -> IO ()
olderDatabase (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> do
    let cfg = (startConfigIn logger dir "older" 1) {redisUrl = Just (T.pack url)}
        folder = dir </> "older" </> btcRegTest.name
        db = folder </> "db"
        old = currentVersion - 1
        oldKey = C.pack "left by the older version"
        opened :: (DatabaseReader -> IO a) -> IO a
        opened = withLayeredReader btcRegTest 32 db Nothing Nothing
    _ <- mine rpc btcRegTest
    withStart cfg $ \started -> prepareConfig logger started (\_ -> return ()) >>= prepare
    stored <- opened $ \r -> insert r.db VersionKey old >> put r.db oldKey oldKey >> allFamilies r
    tip <- mineMany rpc btcRegTest 5
    was <- filesOf folder
    withStart cfg $ \started ->
      (prepareConfig logger started (\_ -> return ()) >>= prepare) `shouldThrow` \(PrepareFailed why) ->
        T.pack (versionRefusal False old) == why
    -- every file as it was, but RocksDB's own log of what it did, LOG,
    -- which it starts again at each open
    let kept = filter (not . ("LOG" `isPrefixOf`) . takeFileName . fst)
    (kept <$> filesOf folder) `shouldReturn` kept was
    opened allFamilies `shouldReturn` stored
    withStart cfg $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) >>= \c -> prepare c {replaceOld = True}
      said <- readIORef reports
      map (.phase) said `shouldSatisfy` elem PrepareBootstrap
      map (.rebuild) said `shouldSatisfy` all (maybe False (T.isInfixOf "--replace-old-database"))
    storedVersion db `shouldReturn` Just currentVersion
    opened $ \r -> do
      (chainRead r).getBestBlock `shouldReturn` Just tip
      get r.db oldKey `shouldReturn` Nothing
    doesDirectoryExist (replacedFolder folder) `shouldReturn` False

-- | A store started with no argument in an empty folder, on the user's
-- node with its index of coin statistics, which finds 130 blocks first
-- (on top of what the other examples of the shared node left): the
-- bootstrap builds its database to the node's best block, checked by the
-- node. The store then follows the node to its tip, and answers the
-- blocks, the transactions and the address of the miner as a store that
-- followed the same node from the genesis block does. Neither adds a file
-- to the node's folder, or changes one of its block files.
bootstrapped :: NodeKind -> Shared -> IO ()
bootstrapped kind (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> withValkey $ \genesisUrl -> do
    let net = regtestOf kind
    tip <- mineMany rpc net 130
    top <-
      call rpc (rawMethod "getblockcount" []) >>= \case
        Right (Number n) -> return (round n :: Int)
        other -> fail ("getblockcount answered " <> show other)
    let nodeFolder = dir </> "home" </> ".bitcoin" </> "regtest"
    filesBefore <- filesOf nodeFolder
    withStart (startConfigIn logger dir "bootstrapped" 1) {redisUrl = Just (T.pack url)} $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) >>= prepare
      said <- readIORef reports
      map (.phase) said `shouldSatisfy` elem PrepareBootstrap
      -- each step of the bootstrap is told, in the same phase
      [st | r <- said, r.phase == PrepareBootstrap, Just st <- [r.step]] `shouldSatisfy` (not . null)
      databaseState net started.folder `shouldReturn` HasData
      doesFileExist (bootstrapMarker started.folder) `shouldReturn` False
      let genesis = (baseConfig net logger (dir </> "genesis-db") genesisUrl) {Manager.follow = Just started.follow}
          miner = T.unpack (addressText net)
      withStore (storeOf logger started) $ \built -> do
        best <- Q.getBestBlock built.db
        height <- traverse (Q.getBlock built.db) best
        fmap (fmap (\(d :: BlockData) -> fromIntegral d.height)) height `shouldBe` Just (Just top)
      serving logger (storeOf logger started) $ \fromBoot -> serving logger genesis $ \fromGenesis -> do
        waitBest fromBoot.store tip
        waitBest fromGenesis.store tip
        txids <- concat <$> mapM (txidsAt rpc) [0 .. top]
        let paths =
              ["/block/height/" <> show h | h <- [0 .. top]]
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

-- | The preparation of a store, as the program runs it.
prepareConfig :: Logger -> Started -> (PreparationHealth -> IO ()) -> IO PrepareConfig
prepareConfig logger started report = do
  ask <- newAsk
  return
    PrepareConfig
      { net = started.network,
        folder = started.folder,
        node = started.follow,
        cached = False,
        ask,
        rpcWait = 1000000,
        replaceOld = False,
        logger,
        report
      }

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

-- | A node of the user's, a plain process or in a container that runs the
-- node of the package's flake ("Haskoin.Store.Services"): its data directory is @~\/.bitcoin@ of
-- the example's home, at the same path inside, with a @bitcoin.conf@ for
-- regtest, open to the user alone; its RPC on a port of @127.0.0.1@, with
-- a user and a password made for it; its ZeroMQ topics at the sockets
-- given, in a folder at the same path inside. Gives its RPC as the tests
-- reach it, once it answers.
withUserNode :: FilePath -> NodeKind -> [(String, FilePath)] -> (RpcConfig -> IO a) -> IO a
withUserNode dir kind = withUserNodeWith dir kind []

-- | 'withUserNode', with more lines in the default section of its
-- @bitcoin.conf@.
--
-- The port of the machine is known only once the node runs (a plain
-- process is given a free port of the loopback interface as it starts,
-- and the port that Podman publishes is known once the pod runs), and the
-- node reads its @bitcoin.conf@ as it starts: so the node is told its port
-- on its command line (which wins over the file), and the file is then
-- given the port of the machine, as a @bitcoin-cli@ of the machine, and the
-- store, read it. A node in a container runs as root of its container,
-- which is the user of the tests on the machine, who must read its block
-- files ("Haskoin.Store.Integration.Node").
withUserNodeWith :: FilePath -> NodeKind -> [String] -> [(String, FilePath)] -> (RpcConfig -> IO a) -> IO a
withUserNodeWith dir kind extra zmq act = do
  secret <- newPassword
  ran <- backend
  let home = dir </> "home"
      datadir = home </> ".bitcoin"
      zdir = dir </> "z"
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
                 -- a plain process listens on the loopback interface
                 -- alone; a node in a container on that of its pod
                 "rpcbind=" <> if ran == Processes then "127.0.0.1" else "0.0.0.0",
                 "rpcallowip=" <> if ran == Processes then "127.0.0.1" else "0.0.0.0/0",
                 "rpcuser=user",
                 "rpcpassword=" <> secret,
                 "dbcache=16",
                 "maxmempool=16"
               ]
            <> quietNetwork nodeKind
            <> ["zmqpub" <> t <> "=" <> scheme <> path | (t, path) <- zmq]
      node =
        ( container
            "user-node"
            ( case kind of
                BitcoinCore -> coreImage
                BitcoinCashNode -> bchnImage
            )
        )
          { memory = Just "1g",
            options = ["--user", "0:0"] <> concat [["--volume", d <> ":" <> d <> ":z"] | d <- [datadir, zdir]],
            command = ["-datadir=" <> datadir, "-printtoconsole=1", "-rpcport=" <> show insidePort],
            endpoints = [Published "rpc" insidePort]
          }
      userProcess path =
        (process "user-node" path (nodeVersion nodeKind))
          { listen = ListenOnLoopback,
            arguments = \place -> case place.address of
              Process.TcpPort _ port -> ["-datadir=" <> datadir, "-printtoconsole=1", "-rpcport=" <> show port]
              Process.UnixSocket _ -> error "The user's node is started on a port of the loopback interface",
            ready = ReadyOnLine "Done loading",
            portTaken = isInfixOf "Unable to bind any endpoint for RPC server"
          }
      started port = do
        -- the last section of the file is [regtest]
        appendFile (datadir </> "bitcoin.conf") ("rpcport=" <> show port <> "\n")
        let rpc = userRpc secret port
        answers <- holdsWithin 120 (isRight <$> call rpc (rawMethod "getblockchaininfo" []))
        unless answers $ expectationFailure "The user's node did not answer its RPC"
        act rpc
  mapM_ (createDirectoryIfMissing True) [datadir, zdir]
  writeFile (datadir </> "bitcoin.conf") conf
  setFileMode (datadir </> "bitcoin.conf") 0o600
  case ran of
    Processes -> do
      path <- programPath (nodeVariable nodeKind)
      withProcess (userProcess path) $ \r -> case (processPlace r).address of
        Process.TcpPort _ port -> started port
        a -> fail ("The RPC of the user's node is not a port: " <> show a)
    Containers -> withGroup (containerGroup "user-node" [node]) {Container.ready = []} $ \p -> do
      port <- case address p "rpc" of
        Container.TcpPort _ q -> return q
        a -> fail ("The RPC of the user's node is not a port: " <> show a)
      started port
  where
    insidePort = 18443
    nodeKind = case kind of
      BitcoinCore -> Node.BitcoinCore
      BitcoinCashNode -> Node.BitcoinCashNode

-- | A node of the user's that examples share, and the folder of its home.
data Shared = Shared FilePath RpcConfig

-- | The user's node of a kind with its index of coin statistics and every
-- topic at one socket, for the examples of a group ('aroundAll'), and the
-- folder of its home. Each example puts its store in a folder of its own
-- there, and finds as many blocks as it needs on top of what the node has.
sharedNode :: NodeKind -> (Shared -> IO ()) -> IO ()
sharedNode kind go = withDir $ \dir ->
  withUserNodeWith dir kind ["coinstatsindex=1"] (allAt kind (dir </> "z" </> "zmq.sock")) (go . Shared dir)

-- | The RPC of 'withUserNode', with the credentials of its configuration.
userRpc :: String -> Int -> RpcConfig
userRpc secret port =
  either (error . T.unpack) id (parseRpcUrl ("http://user:" <> secret <> "@127.0.0.1:" <> show port <> "/"))

-------------------------------------------------------------------------------
-- The store
-------------------------------------------------------------------------------

-- | A start with nothing given, a home of its own and Redis looked for on
-- a port given.
startConfig :: Logger -> FilePath -> Int -> StartConfig
startConfig logger dir = startConfigIn logger dir "store"

-- | 'startConfig', with the store's folder under a name of the example's
-- own beside the home: the examples of a shared node have the node's home
-- and a store each.
startConfigIn :: Logger -> FilePath -> FilePath -> Int -> StartConfig
startConfigIn logger dir folder redisPort =
  StartConfig
    { given = noArguments,
      redisUrl = Nothing,
      redisPort,
      environment = Environment {home = Just (dir </> "home"), workingDirectory = dir, platform = Unix},
      dir = dir </> folder,
      nodeBlocks = Nothing,
      fasterBlocksTime = Nothing,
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
waitBest store h = do
  reached <- holdsWithin 120 ((== Just h) <$> Q.getBestBlock store.db)
  unless reached $ expectationFailure ("The store did not reach block " <> show h)

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | A Valkey of the services of the suite ("Haskoin.Store.Services"), for
-- the examples that give their Redis: its address.
withValkey :: (String -> IO a) -> IO a
withValkey act = Services.withValkey (act . (.url))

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

portOf :: Socket -> IO Int
portOf s =
  getSocketName s >>= \case
    SockAddrInet port _ -> return (fromIntegral port)
    a -> fail ("not an IPv4 address: " <> show a)

regtestOf :: NodeKind -> Network
regtestOf = \case
  BitcoinCore -> btcRegTest
  BitcoinCashNode -> bchRegTest

-- | A temporary directory with a short path, for the Unix sockets.
withDir :: (FilePath -> IO a) -> IO a
withDir = withSocketDirectory "hss"

orFail :: (Show e) => Either e a -> IO a
orFail = either (fail . show) return

-- | A store started with no argument.
noArguments :: Given
noArguments =
  Given {network = Nothing, node = Nothing}
