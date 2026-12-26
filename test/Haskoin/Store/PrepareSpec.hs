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
import Control.Exception (IOException, bracket, catch)
import Control.Monad (forM_, forever, when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.List (sort)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime)
import Haskoin (bchRegTest, btc, btcRegTest)
import Haskoin.Store.Data
  ( Check (..),
    CheckStatus (..),
    Detail (..),
    Health (..),
    PreparationHealth (..),
    PreparePhase (..),
    checkType,
  )
import Haskoin.Store.Database.Version (FoundVersion (..), storeVersion, versionRefusal)
import Haskoin.Store.Histories (openSettling, rocksFolder, settledFolder, stampFormat, stampTag, stampVersion)
import Haskoin.Store.Integration.Temp (withSocketDirectory, withSystemTempDirectory)
import Haskoin.Store.IntegrationSpec (baseConfig)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Manager.Fleet (connectDB)
import Haskoin.Store.Node.Locate (SharedFolder (..))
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
    bootstrapMargin,
    bootstrapMarker,
    clearMarked,
    creatingDatabase,
    databaseFolder,
    databaseState,
    markBootstrap,
    markRebuild,
    needsIndex,
    newAsk,
    prepareStep,
    rebuildMarker,
    replacedFolder,
    settleVersion,
  )
import Haskoin.Store.Startup (explainDatabase)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), preparingHealth)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Datagram), bind, close, connect, socket)
import Network.Socket.ByteString (recv, sendAll)
import System.Directory
  ( createDirectory,
    doesDirectoryExist,
    doesFileExist,
    doesPathExist,
    getFileSize,
    getModificationTime,
    listDirectory,
    removeDirectory,
    removePathForcibly,
    renameDirectory,
  )
import System.FilePath ((</>))
import Test.Hspec

-- | The step on a network that is regtest or is not.
stepOn :: Bool -> DatabaseState -> NodeState -> IndexState -> PrepareStep
stepOn r = if r then prepareStep btcRegTest else prepareStep btc

spec :: Spec
spec = describe "Haskoin.Store.Prepare" $ do
  describe "prepareStep" $ do
    it "follows a database that has data, whatever its node and its index" $
      forM_ [(r, d, h, x) | r <- [False, True], d <- [False, True], h <- heights, x <- indexes] $ \(r, d, h, x) ->
        stepOn r HasData (NodeState d h) x `shouldBe` FollowData
    it "waits for a node in its initial download, with an empty database, whatever its height" $
      forM_ [(h, x) | h <- heights, x <- indexes] $ \(h, x) ->
        prepareStep btc EmptyDatabase (NodeState True h) x `shouldBe` WaitForNode
    it "does not wait on regtest for a node that says that it is in its initial download" $ do
      prepareStep btcRegTest EmptyDatabase (NodeState True 0) NoIndex `shouldBe` FollowFromGenesis
      prepareStep bchRegTest EmptyDatabase (NodeState True 0) NoIndex `shouldBe` FollowFromGenesis
      prepareStep btc EmptyDatabase (NodeState True 0) NoIndex `shouldBe` WaitForNode
    it "follows from the genesis block a node with no more blocks than a bootstrap leaves to follow" $
      forM_ [(r, h, x) | r <- [False, True], h <- [0, 1, 7, bootstrapMargin], x <- indexes] $ \(r, h, x) ->
        stepOn r EmptyDatabase (NodeState False h) x `shouldBe` FollowFromGenesis
    it "bootstraps a longer chain when the node's index of coin statistics has it" $
      forM_ [(r, h) | r <- [False, True], h <- longer] $ \(r, h) ->
        stepOn r EmptyDatabase (NodeState False h) IndexReady `shouldBe` Bootstrap
    it "waits for an index of coin statistics that is being built" $
      forM_ [(r, h) | r <- [False, True], h <- longer] $ \(r, h) ->
        stepOn r EmptyDatabase (NodeState False h) (IndexAt 10) `shouldBe` WaitForIndex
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
        clearMarked quiet folder `shouldReturn` ["A database was being made and did not end"]
        listDirectory folder `shouldReturn` []
        createDirectory (folder </> "db")
        clearMarked quiet folder `shouldReturn` []
        doesPathExist (folder </> "db") `shouldReturn` True
    it "deletes the database after a reorganisation deeper than the store keeps, and says why the marker says" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        writeFile (folder </> "db" </> "CURRENT") "x"
        -- what a replacement cut short left, and the files of a bootstrap
        createDirectory (replacedFolder folder)
        createDirectory (folder </> "bootstrap")
        markRebuild folder "A reorganisation deeper than 100 blocks"
        doesFileExist (rebuildMarker folder) `shouldReturn` True
        clearMarked quiet folder `shouldReturn` ["A reorganisation deeper than 100 blocks"]
        listDirectory folder `shouldReturn` []
    it "says a reason of its own for a marker that says nothing, and deletes a folder with no database too" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        writeFile (rebuildMarker folder) ""
        clearMarked quiet folder `shouldReturn` ["A reorganisation deeper than the store keeps"]
        listDirectory folder `shouldReturn` []
    it "says both reasons when both markers are there, the reorganisation first" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        markRebuild folder "deep"
        writeFile (bootstrapMarker folder) ""
        clearMarked quiet folder `shouldReturn` ["deep", "A database was being made and did not end"]
        listDirectory folder `shouldReturn` []
  describe "settleVersion" $ do
    it "replaces a database of an older version with the setting: deleted, and why said" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        versioned folder (storeVersion - 1)
        writeFile (folder </> "store.lock") ""
        settleVersion quiet True folder `shouldReturn` [replacedWhy]
        -- the lock of the folder stays, and nothing of the database
        listDirectory folder `shouldReturn` ["store.lock"]
    it "refuses a RocksDB database of an earlier release, untouched, and replaces it with the setting" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        rocksFolder (folder </> "db")
        was <- treeOf folder
        settleVersion quiet False folder `shouldThrow` \(DatabaseRefused why) ->
          T.pack (versionRefusal False RocksDatabase) == why
        treeOf folder `shouldReturn` was
        settleVersion quiet True folder `shouldReturn` [replacedAs "a RocksDB database, of an earlier release"]
        listDirectory folder `shouldReturn` []
    it "refuses a database whose manifest is of format 2, untouched, and replaces it with the setting" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        versioned folder (storeVersion - 1)
        stampFormat (folder </> "db") 2
        was <- treeOf folder
        settleVersion quiet False folder `shouldThrow` \(DatabaseRefused why) ->
          T.pack (versionRefusal False (OlderFormat 2)) == why
        treeOf folder `shouldReturn` was
        settleVersion quiet True folder
          `shouldReturn` [replacedAs "of an earlier release, with a manifest of format 2"]
        listDirectory folder `shouldReturn` []
    it "refuses a database of an older version without the setting, and of a newer one with it, untouched" $
      forM_ [(False, storeVersion - 1), (True, storeVersion + 1), (False, storeVersion + 1)] $ \(on, v) ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          versioned folder v
          was <- treeOf folder
          settleVersion quiet on folder `shouldThrow` \(DatabaseRefused why) ->
            T.pack (versionRefusal on (FolderVersion v)) == why
          treeOf folder `shouldReturn` was
    it "keeps a database of the current version, and a folder with none, setting or not" $
      forM_ [False, True] $ \on ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          settleVersion quiet on folder `shouldReturn` []
          versioned folder storeVersion
          was <- treeOf folder
          settleVersion quiet on folder `shouldReturn` []
          treeOf folder `shouldReturn` was
    it "deletes what a replacement cut short left, which is never taken for a database" $
      forM_ [False, True] $ \on ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          -- killed after the rename, in the middle of the deletion: part
          -- of the old database under the other name, and none under db
          versioned folder (storeVersion - 1)
          renameDirectory (folder </> "db") (replacedFolder folder)
          names <- sort <$> listDirectory (replacedFolder folder)
          mapM_ (removePathForcibly . (replacedFolder folder </>)) (take 2 names)
          settleVersion quiet on folder `shouldReturn` []
          listDirectory folder `shouldReturn` []
          -- killed before the rename: the old database whole, decided again
          versioned folder (storeVersion - 1)
          createDirectory (replacedFolder folder)
          if on
            then settleVersion quiet on folder `shouldReturn` [replacedWhy]
            else settleVersion quiet on folder `shouldThrow` \(DatabaseRefused _) -> True
          doesPathExist (replacedFolder folder) `shouldReturn` False
    it "refuses with 78 (DatabaseRefused) a database that it can never open, untouched, setting or not" $
      forM_ [False, True] $ \on ->
        forM_ (["newer format", "unreadable", "version that is no number"] :: [String]) $ \what ->
          withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
            versioned folder storeVersion
            case what of
              "newer format" -> stampFormat (folder </> "db") 999
              "unreadable" -> B.writeFile (folder </> "db" </> "manifest") "not a manifest\n"
              _ -> stampTag (folder </> "db") "four"
            was <- treeOf folder
            settleVersion quiet on folder `shouldThrow` \(DatabaseRefused why) ->
              "Nothing was changed" `T.isInfixOf` why && "--dir" `T.isInfixOf` why
            treeOf folder `shouldReturn` was
    it "refuses a database folder of files that it does not know, untouched, and replaces it with the setting" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        writeFile (folder </> "db" </> "notes.txt") "mine"
        was <- treeOf folder
        settleVersion quiet False folder `shouldThrow` \(DatabaseRefused why) ->
          T.pack (versionRefusal False UnknownFolder) == why
        treeOf folder `shouldReturn` was
        settleVersion quiet True folder `shouldReturn` [unknownWhy]
        listDirectory folder `shouldReturn` []
    it "keeps no folder, an empty one, and one with a manifest and no step, which it may delete when it builds" $
      forM_ [False, True] $ \on ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          settleVersion quiet on folder `shouldReturn` []
          createDirectory (folder </> "db")
          settleVersion quiet on folder `shouldReturn` []
          removeDirectory (folder </> "db")
          openSettling btcRegTest (folder </> "db") (\_ -> return ())
          was <- treeOf folder
          settleVersion quiet on folder `shouldReturn` []
          treeOf folder `shouldReturn` was
    it "deletes the folder of a bootstrap that did not end, whatever it holds, because the marker accounts for it" $
      forM_ [False, True] $ \on ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          createDirectory (folder </> "db")
          writeFile (folder </> "db" </> "notes.txt") "half built"
          markBootstrap folder
          doesFileExist (bootstrapMarker folder) `shouldReturn` True
          acceptDatabase quiet on folder (pure ()) `shouldReturn` ["A database was being made and did not end"]
          listDirectory folder `shouldReturn` []
    it "clears the remains of a creation that was killed, with the marker, and refuses the same files without it" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        forM_ ["writer.lock", "blocks.arr"] $ \n -> writeFile (folder </> "db" </> n) ""
        settleVersion quiet False folder `shouldThrow` \(DatabaseRefused _) -> True
        markBootstrap folder
        acceptDatabase quiet False folder (pure ()) `shouldReturn` ["A database was being made and did not end"]
        listDirectory folder `shouldReturn` []
    it "marks a database folder that is absent or empty while it is opened, and removes the marker before the action" $
      forM_ [False, True] $ \existing ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
          when existing (createDirectory (folder </> "db"))
          let open k = do
                doesFileExist (bootstrapMarker folder) `shouldReturn` True
                writeFile (folder </> "db" </> "manifest") "x" `catch` \(_ :: IOException) ->
                  createDirectory (folder </> "db") >> writeFile (folder </> "db" </> "manifest") "x"
                k ()
          creatingDatabase folder open $ \() ->
            doesFileExist (bootstrapMarker folder) `shouldReturn` False
    it "never marks a database folder that has files: a kill would delete a good database" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        versioned folder storeVersion
        let open k = (doesFileExist (bootstrapMarker folder) >>= (`shouldBe` False)) >> k ()
        creatingDatabase folder open $ \() ->
          doesFileExist (bootstrapMarker folder) `shouldReturn` False
    it "makes the database of a store while another is being made in the folder above, and each has its own marker" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        let blocks = folder </> "blocks"
            inner = folder </> "inner"
            cfg = baseConfig bchRegTest quiet inner "redis://127.0.0.1:1"
            files = SharedFolder {blocks, index = blocks </> "index"}
            -- the other store starts and opens its database between the
            -- marker of this one and its removal
            open k = connectDB cfg files (\_ -> pure ()) >> k ()
        mapM_ createDirectory [blocks, inner]
        explainDatabase (databaseFolder folder) (creatingDatabase folder open) (\() -> pure ())
        sort <$> listDirectory folder `shouldReturn` ["blocks", "inner"]
        databaseState inner `shouldReturn` EmptyDatabase
        listDirectory inner `shouldReturn` ["db"]
  describe "acceptDatabase" $ do
    -- a stand-in for systemd's socket of notifications, in the folder of
    -- a test; the action that the store runs once it has accepted its
    -- database sends READY=1 there and records the database as it is then
    let notified go =
          withSocketDirectory "haskoin-store-notify-" $ \dir ->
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
      forM_ [(False, Nothing), (True, Nothing), (False, Just storeVersion), (True, Just storeVersion)] $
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
        versioned folder (storeVersion - 1)
        acceptDatabase quiet True folder (notifyReadyTo (Just path)) `shouldReturn` [replacedWhy]
        nextMessage s path `shouldReturn` Just (C8.pack "READY=1")
    it "sends nothing when it refuses the database" $
      forM_ [(False, storeVersion - 1), (True, storeVersion + 1)] $ \(on, v) ->
        withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> notified $ \s path -> do
          versioned folder v
          acceptDatabase quiet on folder (notifyReadyTo (Just path)) `shouldThrow` \(DatabaseRefused _) -> True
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
                rebuild = Just "A database was being made and did not end"
              }
          health = preparingHealth web 2000000000 p
      health.ok `shouldBe` False
      map (\c -> (checkType c.detail, c.status)) health.checks
        `shouldBe` [("service", Passing), ("preparation", Failing)]
      [d | Check {detail = PreparationDetail d} <- health.checks] `shouldBe` [p]
      health.text `shouldSatisfy` T.isInfixOf "initial block download"
      health.text `shouldSatisfy` T.isInfixOf "A database was being made and did not end"
  where
    replacedWhy = replacedAs ("of version " <> T.pack (show (storeVersion - 1)))
    unknownWhy = "The database folder held files that this store did not write, and --replace-old-database is on"
    replacedAs found =
      T.unwords
        [ "The database was",
          found <> ",",
          "older than version",
          T.pack (show storeVersion),
          "that this store runs on, and --replace-old-database is on"
        ]
    -- a database in the folder of a network, of a version, with blocks
    versioned folder v = settledFolder (folder </> "db") >> stampVersion (folder </> "db") v
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> pure ()}
    heights = [0, 1, bootstrapMargin, bootstrapMargin + 1, 144, 925301, maxBound]
    longer = [bootstrapMargin + 1, 144, 925301, maxBound]
    indexes = [NoIndex, IndexAt 0, IndexAt 500, IndexReady]

-- | Every file under a folder, with its size and time of change, by its
-- path in the folder.
treeOf :: FilePath -> IO [(FilePath, (Integer, UTCTime))]
treeOf top = go ""
  where
    go rel = do
      names <- sort <$> listDirectory (top </> rel)
      concat <$> mapM (entry . (rel </>)) names
    entry rel = do
      isDir <- doesDirectoryExist (top </> rel)
      if isDir
        then go rel
        else do
          size <- getFileSize (top </> rel)
          time <- getModificationTime (top </> rel)
          return [(rel, (size, time))]
