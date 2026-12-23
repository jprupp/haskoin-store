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
import Control.Exception (SomeException, bracket, finally, throwIO, try)
import Control.Monad (forM, forM_, forever, unless, void)
import Data.ByteString.Char8 qualified as C
import Data.Bytewise.Json (Value (..))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Either (isRight)
import Data.Foldable (toList)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, isPrefixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime)
import Haskoin
  ( Address (..),
    BlockHash,
    KnownNetwork,
    Net (..),
    Network,
    SomeNetwork (..),
    addrToText,
    bchRegTest,
    btcRegTest,
    hexToBlockHash,
    ripemd160,
  )
import Haskoin.Bitcoind.Local (Environment (..), Platform (..))
import Haskoin.Bitcoind.Rpc (NodeKind (..), RpcConfig, call, describeRpcError, rawMethod)
import Haskoin.Store (Store (..), StoreConfig (..), withStore)
import Haskoin.Store.Data
  ( BlockData (..),
    PreparationHealth (..),
    PreparePhase (..),
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Version (FoundVersion (..), storeVersion, storedVersion, versionRefusal)
import Haskoin.Store.Histories (openLayered, stampVersion, startChain)
import Haskoin.Store.Integration.Backoff (holdsWithin)
import Haskoin.Store.Integration.Image (bchnImage, coreImage)
import Haskoin.Store.Integration.Node (quietNetwork, wholeOf)
import Haskoin.Store.Integration.Node qualified as Node
import Haskoin.Store.Integration.Secret (newPassword)
import Haskoin.Store.Integration.Temp (withSocketDirectory)
import Haskoin.Store.IntegrationSpec (Server (..), baseConfig, getJSON, listening, webConfig, withTestLog)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Manager.Config qualified as Manager
import Haskoin.Store.Node.Rpc (parseRpcUrl)
import Haskoin.Store.Prepare
  ( DatabaseRefused (..),
    DatabaseState (..),
    PrepareConfig (..),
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
import System.FilePath ((</>))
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
  -- each group runs in a process of its own under haskell-dev
  -- (@slow-specs@), in one process in the Nix check; the examples of a
  -- shared node one after the other
  describe "the user's BitcoinCore with its index of coin statistics" $
    sequential $
      aroundAll (sharedNode BitcoinCore) $ do
        it "is found where bitcoin-cli finds it, decides the network, and is followed" (found BitcoinCore)
        it "builds the database of an empty store by the bootstrap, as a store that followed from the genesis block" $
          bootstrapped BitcoinCore
        it "is followed on from a store whose database has data, block by block, however far behind it is" hasData
        it
          "builds the database in the folder of a store that wrote no block, and again after each build that stopped"
          stoppedBuild
        it "refuses a database of an older version untouched, and with --replace-old-database builds it again" $
          olderDatabase
  describe "the user's BitcoinCashNode with its index of coin statistics" $
    sequential $
      aroundAll (sharedNode BitcoinCashNode) $ do
        it "is found where bitcoin-cli finds it, decides the network, and is followed" (found BitcoinCashNode)
        it "builds the database of an empty store by the bootstrap, as a store that followed from the genesis block" $
          bootstrapped BitcoinCashNode
        it "takes the Redis on the default port, or refuses to start when none answers there" defaultRedis
  describe "the user's node without ZeroMQ" $
    it "is refused, with the lines to add to its configuration" noZmq
  describe "the user's node with its topics on two addresses" $
    it "is followed at both" twoAddresses
  describe "an empty store of a regtest node that says that it is in its initial download" $
    it "does not wait for it, and follows from the genesis block" startsAtOnce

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
        folder = dir </> "found" </> (regtestOf kind).name
    SomeNetwork net <- pure (regtestOf kind)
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
        try (storeOf logger started (\c -> withStore c (\_ -> return ()))) >>= \case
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
-- with its genesis block alone, and says that it is in its initial
-- download, which on regtest only means that its last block is a day old.
-- The store does not wait for it: it follows the node from the genesis
-- block at once, with no block mined.
startsAtOnce :: IO ()
startsAtOnce = withDir $ \dir -> withTestLog $ \logger _ ->
  withUserNodeWith dir BitcoinCore ["coinstatsindex=1"] (allAt BitcoinCore (dir </> "z" </> "zmq.sock")) $ \_ ->
    withValkey $ \url -> withStart (startConfig logger dir 1) {redisUrl = Just (T.pack url)} $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) prepare
      readIORef reports >>= \rs -> [p.phase | p <- rs] `shouldNotContain` [PrepareWaitingForDownload]
      follows logger btcRegTest started

-- | A store whose database has blocks in its files, stopped while the node
-- found 150 blocks more: started again, it catches up block by block.
hasData :: Shared -> IO ()
hasData (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> do
    let cfg = (startConfigIn logger dir "has-data" 1) {redisUrl = Just (T.pack url)}
        folder = dir </> "has-data" </> btcRegTest.name
    _ <- mineMany rpc btcRegTest 130
    withStart cfg $ \started -> do
      prepareConfig logger started (\_ -> return ()) prepare
      follows logger btcRegTest started
    databaseState folder `shouldReturn` HasData
    tip <- mineMany rpc btcRegTest 150
    withStart cfg $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) prepare
      readIORef reports `shouldReturn` []
      storeOf logger started $ \c -> withStore c (`waitBest` tip)

-- | A store that followed the first blocks of its node and stopped before
-- it wrote one to its files, so that its folder has no block: once the
-- node has a chain, the store builds its database by the bootstrap in that
-- folder.
--
-- The build is then stopped at its first step, and that of the next start
-- at its second, and so on: each start deletes what the last one left, and
-- builds from nothing, until a build ends.
stoppedBuild :: Shared -> IO ()
stoppedBuild (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> do
    let cfg = (startConfigIn logger dir "stopped-build" 1) {redisUrl = Just (T.pack url)}
        folder = dir </> "stopped-build" </> btcRegTest.name
        -- a start whose build is stopped at a step, and those after it:
        -- the step at which the build ended first
        stoppedAt :: Int -> IO Int
        stoppedAt n = do
          seen <- newIORef 0
          reports <- newIORef []
          let report r = do
                modifyIORef' reports (r :)
                forM_ r.step $ \_ -> modifyIORef' seen (+ 1)
                k <- readIORef seen
                if k == n then fail "stopped by the test" else return ()
          result <- try (withStart cfg $ \started -> prepareConfig logger started report prepare)
          said <- readIORef reports
          -- every start but the first says that a build did not end
          [T.isInfixOf "did not end" <$> r.rebuild | r <- said]
            `shouldSatisfy` all (== if n == 1 then Nothing else Just True)
          case result of
            Right () -> return n
            Left (e :: SomeException) -> do
              k <- readIORef seen
              if k == n then return () else throwIO e
              databaseState folder `shouldReturn` EmptyDatabase
              doesFileExist (bootstrapMarker folder) `shouldReturn` True
              stoppedAt (n + 1)
    tip <- mineMany rpc btcRegTest 130
    createDirectoryIfMissing True folder
    openLayered btcRegTest (folder </> "db") startChain
    databaseState folder `shouldReturn` EmptyDatabase
    steps <- stoppedAt 1
    steps `shouldSatisfy` (> 2)
    databaseState folder `shouldReturn` HasData
    doesFileExist (bootstrapMarker folder) `shouldReturn` False
    withStart cfg $ \started -> storeOf logger started $ \c -> withStore c (`waitBest` tip)

-- | A store whose database a release of an older version wrote: without
-- @--replace-old-database@ it refuses the database, and no file of it
-- changes; with it, the store deletes the database and builds it again by
-- the bootstrap, follows the node to its best block, and says why on each
-- report of the preparation (what @\/health@ serves). The old database is
-- made by a bootstrap of this store, with an older version written over
-- its own and a file that only it has.
olderDatabase :: Shared -> IO ()
olderDatabase (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> do
    let cfg = (startConfigIn logger dir "older" 1) {redisUrl = Just (T.pack url)}
        folder = dir </> "older" </> btcRegTest.name
        db = folder </> "db"
        old = storeVersion - 1
        oldFile = db </> "left-by-the-older-version"
    _ <- mineMany rpc btcRegTest 130
    withStart cfg $ \started -> prepareConfig logger started (\_ -> return ()) prepare
    stampVersion db old
    writeFile oldFile "old"
    tip <- mineMany rpc btcRegTest 5
    was <- filesOf folder
    withStart cfg $ \started ->
      prepareConfig logger started (\_ -> return ()) prepare `shouldThrow` \(DatabaseRefused why) ->
        T.pack (versionRefusal False (FolderVersion old)) == why
    filesOf folder `shouldReturn` was
    withStart cfg $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) (\c -> prepare c {replaceOld = True})
      said <- readIORef reports
      map (.phase) said `shouldSatisfy` elem PrepareBootstrap
      map (.rebuild) said `shouldSatisfy` all (maybe False (T.isInfixOf "--replace-old-database"))
      storedVersion db `shouldReturn` Just (FolderVersion storeVersion)
      doesFileExist oldFile `shouldReturn` False
      doesDirectoryExist (replacedFolder folder) `shouldReturn` False
      storeOf logger started $ \c -> withStore c (`waitBest` tip)

-- | A store started with no argument in an empty folder, on the user's
-- node with its index of coin statistics, which finds 130 blocks first
-- (on top of what the other examples of the shared node left): the
-- bootstrap builds its database to 100 blocks below the node's best block,
-- checked by the node. The store then follows the node to its tip, and answers the
-- blocks, the transactions and the address of the miner as a store that
-- followed the same node from the genesis block does. Neither adds a file
-- to the node's folder, or changes one of its block files.
bootstrapped :: NodeKind -> Shared -> IO ()
bootstrapped kind (Shared dir rpc) = withTestLog $ \logger _ ->
  withValkey $ \url -> withValkey $ \genesisUrl -> do
    SomeNetwork net <- pure (regtestOf kind)
    tip <- mineMany rpc net 130
    top <-
      call rpc (rawMethod "getblockcount" []) >>= \case
        Right (Number n) -> return (wholeOf n :: Int)
        other -> fail ("getblockcount answered " <> show other)
    let nodeFolder = dir </> "home" </> ".bitcoin" </> "regtest"
    filesBefore <- filesOfBut nodeMade nodeFolder
    withStart (startConfigIn logger dir "bootstrapped" 1) {redisUrl = Just (T.pack url)} $ \started -> do
      reports <- newIORef []
      prepareConfig logger started (\r -> modifyIORef' reports (r :)) prepare
      said <- readIORef reports
      map (.phase) said `shouldSatisfy` elem PrepareBootstrap
      -- each step of the bootstrap is told, in the same phase
      [st | r <- said, r.phase == PrepareBootstrap, Just st <- [r.step]] `shouldSatisfy` (not . null)
      databaseState started.folder `shouldReturn` HasData
      doesFileExist (bootstrapMarker started.folder) `shouldReturn` False
      createDirectoryIfMissing False (dir </> "genesis")
      let genesis = (baseConfig net logger (dir </> "genesis") genesisUrl) {Manager.follow = Just started.follow}
          miner = T.unpack (addressText net)
      openLayered net (started.folder </> "db") $ \db -> do
        best <- Q.getBestBlock db >>= traverse (Q.getBlock db)
        fmap (fmap (\d -> fromIntegral d.height)) best `shouldBe` Just (Just (top - 100))
      storeOf logger started $ \c -> serving logger c $ \fromBoot -> serving logger genesis $ \fromGenesis -> do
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
      filesAfter <- filesOfBut nodeMade nodeFolder
      let new = [f | f@(path, _) <- filesAfter, path `notElem` map fst filesBefore]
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
    Object o | Just (Array ts) <- KeyMap.lookup "tx" o -> return [T.unpack t | String t <- toList ts]
    v -> fail ("getblock answered " <> show v)

-- | The files under a folder, with their sizes and times of change, by
-- their paths in it.
filesOf :: FilePath -> IO [(FilePath, (Integer, UTCTime))]
filesOf = filesOfBut (const False)

-- | 'filesOf', but for the paths that a test leaves out: a folder by its
-- path with a slash at the end, and all that it holds. A running node
-- writes, renames and deletes its own files at any moment, so a file of
-- it may go between the listing of its folder and the look at its size:
-- those are left out before anything looks at them.
filesOfBut :: (FilePath -> Bool) -> FilePath -> IO [(FilePath, (Integer, UTCTime))]
filesOfBut skip top = go ""
  where
    go rel = do
      names <- listDirectory (top </> rel)
      concat <$> forM names (\n -> entry (if null rel then n else rel </> n))
    entry rel = do
      isDir <- doesDirectoryExist (top </> rel)
      if skip (if isDir then rel <> "/" else rel)
        then return []
        else
          if isDir
            then go rel
            else do
              size <- getFileSize (top </> rel)
              time <- getModificationTime (top </> rel)
              return [(rel, (size, time))]

-- | A store and its web server on a Unix socket, for an action.
serving :: (KnownNetwork n) => Logger -> StoreConfig n -> (Serving n -> IO a) -> IO a
serving logger cfg go =
  withStore cfg $ \store -> listening $ \(sock, server) ->
    withAsync (runWebSocket (webConfig logger store) sock) $ \a -> link a >> go Serving {store, server}

data Serving (n :: Net) = Serving {store :: !(Store n), server :: !Server}

-- | The preparation of a store, as the program runs it, on the network
-- that the start found.
prepareConfig ::
  Logger ->
  Started ->
  (PreparationHealth -> IO ()) ->
  (forall n. (KnownNetwork n) => PrepareConfig n -> IO a) ->
  IO a
prepareConfig logger started report go = do
  ask <- newAsk
  case started.network of
    SomeNetwork net ->
      go
        PrepareConfig
          { net,
            folder = started.folder,
            node = started.follow,
            keep = 100,
            ask,
            rpcWait = 1000000,
            replaceOld = False,
            logger,
            report,
            ready = return ()
          }

-- | Mine blocks to the address of 'mine': the hash of the last.
mineMany :: (KnownNetwork n) => RpcConfig -> Network n -> Int -> IO BlockHash
mineMany rpc net n =
  call rpc (rawMethod "generatetoaddress" [Number (fromIntegral n), String (addressText net)]) >>= \case
    Right (Array hs)
      | String h : _ <- reverse (toList hs) ->
          maybe (fail ("not a hash: " <> T.unpack h)) return (hexToBlockHash h)
    Right v -> fail ("generatetoaddress answered " <> show v)
    Left e -> fail (T.unpack (describeRpcError e))

-- | The address that the blocks of 'mine' pay.
minerAddress :: Network n -> Address n
minerAddress _ = PubKeyAddress (ripemd160 (C.pack "haskoin-store start"))

-- | 'minerAddress' as text.
addressText :: (KnownNetwork n) => Network n -> Text
addressText net = addrToText (minerAddress net)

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

-- | The store of what a start gave, as the program runs it, on the network
-- that the start found.
storeOf :: Logger -> Started -> (forall n. (KnownNetwork n) => StoreConfig n -> IO a) -> IO a
storeOf logger started go = case started.network of
  SomeNetwork net ->
    go (baseConfig net logger started.folder started.redis) {Manager.follow = Just started.follow}

-- | The store follows the node: a block mined is the store's best block.
follows :: (KnownNetwork n) => Logger -> Network n -> Started -> IO ()
follows logger net started =
  storeOf logger started $ \c -> withStore c $ \store -> do
    h <- mine started.follow.rpc net
    waitBest store h

-- | Mine a block to an address that no one holds: its hash.
mine :: (KnownNetwork n) => RpcConfig -> Network n -> IO BlockHash
mine rpc net = do
  call rpc (rawMethod "generatetoaddress" [Number 1, String (addressText net)]) >>= \case
    Right (Array hs)
      | [String h] <- toList hs ->
          maybe (fail ("not a hash: " <> T.unpack h)) return (hexToBlockHash h)
    Right v -> fail ("generatetoaddress answered " <> show v)
    Left e -> fail (T.unpack (describeRpcError e))

waitBest :: Store n -> BlockHash -> IO ()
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

regtestOf :: NodeKind -> SomeNetwork
regtestOf = \case
  BitcoinCore -> SomeNetwork btcRegTest
  BitcoinCashNode -> SomeNetwork bchRegTest

-- | A temporary directory with a short path, for the Unix sockets.
withDir :: (FilePath -> IO a) -> IO a
withDir = withSocketDirectory "hss"

orFail :: (Show e) => Either e a -> IO a
orFail = either (fail . show) return

-- | A store started with no argument.
noArguments :: Given
noArguments =
  Given {network = Nothing, node = Nothing}
