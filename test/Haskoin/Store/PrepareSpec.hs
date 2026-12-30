-- | The decision of a store that starts on a database: follow it, wait
-- for the node or its index, bootstrap, or refuse
-- ("Haskoin.Store.Prepare"), and
-- what @\/health@ says meanwhile ("Haskoin.Store.Web.Preparing"). Pure:
-- the runs against a node are in "Haskoin.Store.StartSpec".
module Haskoin.Store.PrepareSpec (spec) where

import Control.Concurrent.Async (concurrently_, wait, withAsync)
import Control.Concurrent.STM
  ( atomically,
    check,
    modifyTVar',
    newTVarIO,
    readTVar,
    readTVarIO,
    writeTVar,
  )
import Control.Exception (IOException, bracket)
import Control.Monad (forM_, forever)
import Data.ByteString.Char8 qualified as C8
import Data.Default (def)
import Data.List (sort)
import Data.Serialize (encode)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime)
import Data.Word (Word32)
import Database.RocksDB (Config (..), columnFamilies, flush, mergeCF, put, withDBCF)
import Database.RocksDB.Query (insert)
import Haskoin (Block (..), Network, bchRegTest, btc, btcRegTest, genesisBlock, headerHash)
import Haskoin.Store.Data
  ( Check (..),
    CheckStatus (..),
    Detail (..),
    Health (..),
    PreparationHealth (..),
    PreparePhase (..),
    checkType,
  )
import Haskoin.Store.Database.Merge (balanceOperator, historyOperator)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Types (BestKey (..), VersionKey (..))
import Haskoin.Store.Database.Version (currentVersion, versionRefusal)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Notify (notifyReadyTo)
import Haskoin.Store.Prepare
  ( Ask (..),
    DatabaseRefused (..),
    DatabaseState (..),
    IndexState (..),
    NodeState (..),
    PrepareStep (..),
    acceptDatabase,
    answered,
    askAgain,
    awaitAsk,
    bootstrapMarker,
    clearMarked,
    needsIndex,
    newAsk,
    prepareStep,
    replacedFolder,
    settleVersion,
  )
import Haskoin.Store.Web.Preparing (PreparingWeb (..), preparingHealth)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Datagram), bind, close, connect, socket)
import Network.Socket.ByteString (recv, sendAll)
import System.Directory
  ( createDirectory,
    doesDirectoryExist,
    doesPathExist,
    getFileSize,
    getModificationTime,
    listDirectory,
    removeFile,
    renameDirectory,
  )
import System.FilePath ((</>))
import Test.Hspec

-- | A network that is regtest or is not.
net :: Bool -> Network
net r = if r then btcRegTest else btc

spec :: Spec
spec = describe "Haskoin.Store.Prepare" $ do
  describe "prepareStep" $ do
    it "follows a database that has data, whatever its node and its index" $
      forM_ [(r, d, h, x) | r <- [False, True], d <- [False, True], h <- heights, x <- indexes] $ \(r, d, h, x) ->
        prepareStep (net r) HasData (NodeState d h) x `shouldBe` FollowData
    it "waits for a node in its initial download, with an empty database, whatever its height" $
      forM_ [(h, x) | h <- heights, x <- indexes] $ \(h, x) ->
        prepareStep btc EmptyDatabase (NodeState True h) x `shouldBe` WaitForNode
    it "does not wait on regtest for a node that says that it is in its initial download" $ do
      prepareStep btcRegTest EmptyDatabase (NodeState True 0) NoIndex `shouldBe` FollowFromGenesis
      prepareStep bchRegTest EmptyDatabase (NodeState True 0) NoIndex `shouldBe` FollowFromGenesis
      prepareStep btc EmptyDatabase (NodeState True 0) NoIndex `shouldBe` WaitForNode
    it "follows from the genesis block a node that has the genesis block alone" $
      forM_ [(r, x) | r <- [False, True], x <- indexes] $ \(r, x) ->
        prepareStep (net r) EmptyDatabase (NodeState False 0) x `shouldBe` FollowFromGenesis
    it "bootstraps a chain of one block or more when the node's index of coin statistics has it" $
      forM_ [(r, h) | r <- [False, True], h <- longer] $ \(r, h) ->
        prepareStep (net r) EmptyDatabase (NodeState False h) IndexReady `shouldBe` Bootstrap
    it "waits for an index of coin statistics that is being built" $
      forM_ [(r, h) | r <- [False, True], h <- longer] $ \(r, h) ->
        prepareStep (net r) EmptyDatabase (NodeState False h) (IndexAt 10) `shouldBe` WaitForIndex
    it "follows from the genesis block on regtest a node without the index, and refuses one elsewhere" $
      forM_ longer $ \h -> do
        prepareStep btcRegTest EmptyDatabase (NodeState False h) NoIndex `shouldBe` FollowFromGenesis
        prepareStep btc EmptyDatabase (NodeState False h) NoIndex `shouldBe` NeedsIndex
    it "tells the operator the line to add to the node's configuration" $
      needsIndex `shouldSatisfy` T.isInfixOf "coinstatsindex=1"
  describe "clearMarked" $ do
    it "deletes the database and the files of a bootstrap that did not end, and leaves a folder with no marker" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        createDirectory (folder </> "bootstrap")
        writeFile (bootstrapMarker folder) ""
        clearMarked quiet folder `shouldReturn` ["A bootstrap started and did not end"]
        listDirectory folder `shouldReturn` []
        createDirectory (folder </> "db")
        clearMarked quiet folder `shouldReturn` []
        doesPathExist (folder </> "db") `shouldReturn` True
  describe "settleVersion" $ do
    it "replaces a database of an older version with the setting: deleted, and why said" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        versioned folder (currentVersion - 1)
        writeFile (folder </> "store.lock") ""
        settleVersion quiet True folder `shouldReturn` [replacedWhy]
        -- the lock of the folder stays, and nothing of the database
        listDirectory folder `shouldReturn` ["store.lock"]
    it "replaces and refuses alike a database of the column families of 2.2.0, which the store cannot open" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        withDBCF (folder </> "db") def {createIfMissing = True, createMissingColumnFamilies = True} families22 $
          \db -> put db (encode VersionKey) (encode (24 :: Word32))
        was <- treeOf folder
        settleVersion quiet False folder `shouldThrow` \(DatabaseRefused why) ->
          T.pack (versionRefusal False 24) == why
        treeOf folder `shouldReturn` was
        let why24 = T.replace (T.pack (show (currentVersion - 1))) "24" replacedWhy
        settleVersion quiet True folder `shouldReturn` [why24]
        listDirectory folder `shouldReturn` []
    it "refuses a database of another version without the setting, untouched, and replaces a newer one with it" $ do
      forM_ [currentVersion - 1, currentVersion + 1] $ \v ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          versioned folder v
          was <- treeOf folder
          settleVersion quiet False folder `shouldThrow` \(DatabaseRefused why) ->
            T.pack (versionRefusal False v) == why
          treeOf folder `shouldReturn` was
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        versioned folder (currentVersion + 1)
        writeFile (folder </> "store.lock") ""
        said <- settleVersion quiet True folder
        said `shouldSatisfy` \case
          [why] -> T.isInfixOf "newer" why && T.isInfixOf "--replace-old-database" why
          _ -> False
        listDirectory folder `shouldReturn` ["store.lock"]
    it "replaces an unopenable database when --replace-old-database is on, and throws without it" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        writeFile (folder </> "db" </> "CURRENT") "MANIFEST-999999\n"
        writeFile (folder </> "store.lock") ""
        settleVersion quiet False folder `shouldThrow` \(_ :: IOException) -> True
        doesPathExist (folder </> "db") `shouldReturn` True
        said <- settleVersion quiet True folder
        said `shouldSatisfy` \case
          [why] -> T.isInfixOf "could not be opened" why && T.isInfixOf "--replace-old-database" why
          _ -> False
        listDirectory folder `shouldReturn` ["store.lock"]
    it "replaces or refuses cleanly a v2.3.0 database with unflushed spender merge records in its WAL" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        let families23 =
              [ ("spender", def {mergeOperator = Just historyOperator}),
                ("balance", def {mergeOperator = Just balanceOperator}),
                ("mempool", def),
                ("mempool-addr", def),
                ("merge-operators", def)
              ]
        let opts23 = def {createIfMissing = True, createMissingColumnFamilies = True}
        withDBCF (folder </> "db") opts23 families23 $ \db -> do
          put db (encode VersionKey) (encode (24 :: Word32))
          forM_ (take 1 (columnFamilies db)) $ \spenderCf -> do
            mergeCF db spenderCf "outpoint-group-1" "\x01\x00\x00\x00\x00"
            flush db Nothing
            mergeCF db spenderCf "outpoint-group-2" "\x01\x00\x00\x00\x01"
        was <- treeOf folder
        settleVersion quiet False folder `shouldThrow` \(DatabaseRefused why) ->
          T.pack (versionRefusal False 24) == why
        treeOf folder `shouldReturn` was
        let why24 = T.replace (T.pack (show (currentVersion - 1))) "24" replacedWhy
        settleVersion quiet True folder `shouldReturn` [why24]
        listDirectory folder `shouldReturn` []
    it "keeps a database of the current version, and a folder with none, setting or not" $
      forM_ [False, True] $ \on ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          settleVersion quiet on folder `shouldReturn` []
          versioned folder currentVersion
          was <- treeOf folder
          settleVersion quiet on folder `shouldReturn` []
          treeOf folder `shouldReturn` was
    it "deletes what a replacement cut short left, which is never taken for a database" $
      forM_ [False, True] $ \on ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          -- killed after the rename, in the middle of the deletion: part
          -- of the old database under the other name, and none under db
          versioned folder (currentVersion - 1)
          renameDirectory (folder </> "db") (replacedFolder folder)
          listDirectory (replacedFolder folder) >>= mapM_ (removeFile . (replacedFolder folder </>)) . take 2
          settleVersion quiet on folder `shouldReturn` []
          listDirectory folder `shouldReturn` []
          -- killed before the rename: the old database whole, decided again
          versioned folder (currentVersion - 1)
          createDirectory (replacedFolder folder)
          if on
            then settleVersion quiet on folder `shouldReturn` [replacedWhy]
            else settleVersion quiet on folder `shouldThrow` \(DatabaseRefused _) -> True
          doesPathExist (replacedFolder folder) `shouldReturn` False
  describe "acceptDatabase" $ do
    -- a stand-in for systemd's socket of notifications, in the folder of
    -- a test; the action that the store runs once it has accepted its
    -- database sends READY=1 there and records the database as it is then
    let notified go =
          withSystemTempDirectory "haskoin-store-notify-" $ \dir ->
            bracket (socket AF_UNIX Datagram 0) close $ \s -> do
              let path = dir </> "notify"
              bind s (SockAddrUnix path)
              go s path
        -- the next message; the test sends its own END after, so a READY
        -- that was never sent is never waited for
        nextMessage s path = do
          notifyEnd path
          first <- recv s 64
          if first == C8.pack "END" then pure Nothing else Just first <$ recv s 64
        notifyEnd path =
          bracket (socket AF_UNIX Datagram 0) close $ \c -> do
            connect c (SockAddrUnix path)
            sendAll c (C8.pack "END")
    it "sends READY once the database is accepted, before anything changes it" $
      forM_ [(False, Nothing), (True, Nothing), (False, Just currentVersion), (True, Just currentVersion)] $
        \(on, v) -> withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> notified $ \s path -> do
          mapM_ (versioned folder) v
          was <- treeOf folder
          seen <- newTVarIO Nothing
          let ready = notifyReadyTo (Just path) >> treeOf folder >>= atomically . writeTVar seen . Just
          acceptDatabase quiet on folder ready `shouldReturn` []
          readTVarIO seen `shouldReturn` Just was
          nextMessage s path `shouldReturn` Just (C8.pack "READY=1")
    it "sends READY after an older database is replaced, which is no migration" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> notified $ \s path -> do
        versioned folder (currentVersion - 1)
        acceptDatabase quiet True folder (notifyReadyTo (Just path)) `shouldReturn` [replacedWhy]
        nextMessage s path `shouldReturn` Just (C8.pack "READY=1")
    it "sends nothing when it refuses the database" $
      forM_ [currentVersion - 1, currentVersion + 1] $ \v ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> notified $ \s path -> do
          versioned folder v
          acceptDatabase quiet False folder (notifyReadyTo (Just path)) `shouldThrow` \(DatabaseRefused _) -> True
          nextMessage s path `shouldReturn` Nothing
    it "sends nothing without a socket" $
      notifyReadyTo Nothing >> notifyReadyTo (Just "")
  describe "askAgain" $ do
    let waiting =
          PreparationHealth
            { phase = PrepareWaitingForDownload,
              rpc = True,
              synced = False,
              headers = Just 0,
              blocks = Just 0,
              index = Nothing,
              step = Nothing,
              problem = Nothing,
              rebuild = Nothing
            }
    it "answers a request with what the node says after the request, while the store waits for it" $ do
      ask <- newAsk
      state <- newTVarIO waiting
      node <- newTVarIO (0 :: Int)
      gate <- newTVarIO True
      -- the wait of the store: a call, whose answer is read when it starts,
      -- and which may be held back
      let call = do
            awaitAsk ask
            seen <- readTVarIO node
            atomically (readTVar gate >>= check)
            atomically (modifyTVar' state (\p -> p {headers = Just (fromIntegral seen)}))
            answered ask
          headersOf = (.headers) <$> readTVarIO state
      withAsync (forever call) $ \_ -> do
        -- the first call, wanted at the start
        atomically (readTVar ask.done >>= check . (>= 1))
        headersOf `shouldReturn` Just 0
        -- the node moved, and no block said so
        atomically (writeTVar node 5)
        askAgain ask state
        headersOf `shouldReturn` Just 5
        -- a call that began before a request does not answer it: the request
        -- waits for the one after, which sees what changed meanwhile
        atomically (writeTVar gate False)
        atomically (writeTVar node 6)
        withAsync (askAgain ask state) $ \first -> do
          atomically $ do
            began <- readTVar ask.started
            ended <- readTVar ask.done
            check (began > ended)
          atomically (writeTVar node 7)
          concurrently_
            (askAgain ask state)
            (atomically (readTVar ask.wanted >>= check) >> atomically (writeTVar gate True))
          wait first
        headersOf `shouldReturn` Just 7
    it "does nothing in a phase where the store does not wait for the node, and stops when the phase changes" $ do
      ask <- newAsk
      state <- newTVarIO waiting {phase = PrepareWaitingForNode}
      -- no call is made, and none is awaited
      askAgain ask state
      readTVarIO ask.started `shouldReturn` 0
      atomically (writeTVar state waiting)
      -- nobody answers: the phase moves on, which ends the wait
      concurrently_
        (askAgain ask state)
        (atomically (readTVar ask.wanted >>= check >> writeTVar state waiting {phase = PrepareBootstrap}))
  describe "preparingHealth" $
    it "fails, with the service and what the store does and how far its node is" $ do
      let web = PreparingWeb {net = btcRegTest, version = "test", tls = Nothing, refresh = pure ()}
          p =
            PreparationHealth
              { phase = PrepareWaitingForDownload,
                rpc = True,
                synced = False,
                headers = Just 812,
                blocks = Just 700,
                index = Nothing,
                step = Nothing,
                problem = Nothing,
                rebuild = Just "A bootstrap started and did not end"
              }
          health = preparingHealth web 2000000000 p
      health.ok `shouldBe` False
      map (\c -> (checkType c.detail, c.status)) health.checks
        `shouldBe` [("service", Passing), ("preparation", Failing)]
      [d | Check {detail = PreparationDetail d} <- health.checks] `shouldBe` [p]
      health.text `shouldSatisfy` T.isInfixOf "initial block download"
      health.text `shouldSatisfy` T.isInfixOf "A bootstrap started and did not end"
  where
    replacedWhy =
      T.unwords
        [ "The database was of version",
          T.pack (show (currentVersion - 1)) <> ",",
          "older than version",
          T.pack (show currentVersion),
          "that this store runs on, and --replace-old-database is on"
        ]
    -- the column families of 2.2.0 that this layout has not
    families22 = [(n, def) | n <- ["mempool", "mempool-addr", "merge-operators"]]
    -- a database in the folder of a network, of a version, with a block
    versioned folder v =
      withLayeredReader btcRegTest 32 (folder </> "db") Nothing Nothing $ \db ->
        insert db.db VersionKey v >> insert db.db BestKey (headerHash (genesisBlock btcRegTest).header)
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> pure ()}
    heights = [0, 1, 144, 925301, maxBound]
    longer = [1, 7, 144, 925301, maxBound]
    indexes = [NoIndex, IndexAt 0, IndexAt 500, IndexReady]

-- | Every file under a folder, with its size and time of change, by its
-- path in the folder, but RocksDB's own log of what it did (@LOG@), which
-- it starts again at each open, even read-only.
treeOf :: FilePath -> IO [(FilePath, (Integer, UTCTime))]
treeOf top = go ""
  where
    go rel = do
      names <- sort <$> listDirectory (top </> rel)
      concat <$> mapM (entry . (rel </>)) [n | n <- names, take 3 n /= "LOG"]
    entry rel = do
      isDir <- doesDirectoryExist (top </> rel)
      if isDir
        then go rel
        else do
          size <- getFileSize (top </> rel)
          time <- getModificationTime (top </> rel)
          return [(rel, (size, time))]
