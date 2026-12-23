-- |
-- Module      : Haskoin.Store.Prepare
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a store does between finding its node ("Haskoin.Store.Start") and
-- following it ("Haskoin.Store.Manager"): with an empty database, it waits
-- until its node has the chain, then builds the database by the bootstrap
-- ("Haskoin.Store.Bootstrap") or follows from the genesis block.
--
-- = The problem
--
-- A store that follows its node from the genesis block indexes the blocks
-- one by one, which takes days on the main network. The bootstrap builds
-- the same database from the node's block files, much faster, and checks its coins against the
-- node's count of its own. It needs a node that has the whole chain, and that can count its coins at
-- a height of the past: its index of coin statistics
-- (@coinstatsindex=1@, in both nodes).
--
-- = The decision ('prepareStep')
--
-- Pure, and tested whole:
--
-- * __The database has data__ (its files hold a block): the store follows
--   its node. A store that stopped before the first fold of its folder
--   left files with no block, and prepares again.
-- * __The database is empty and the node is in its initial block
--   download__: the store waits for the download to end. It is the case of
--   a node that starts with nothing.
-- * __The database is empty, and the node has at most 'bootstrapMargin'
--   blocks__: the bootstrap, which stops that many blocks below the best
--   one, would build nothing, and the store follows from the genesis
--   block.
-- * __The database is empty, the chain is longer, and the node's index of
--   coin statistics has the chain__: the bootstrap, then the store
--   follows the blocks that came meanwhile one by one.
-- * __The index is still being built__: the store waits, and says so.
-- * __The node has no such index__: on regtest the store follows from the
--   genesis block, which takes seconds there, and is what most tests do.
--   On any other network it stops at once with what to add to the node's
--   configuration ('needsIndex'): a sync of days behind a line of the log
--   is no default that an operator would choose.
--
-- = A bootstrap that did not end
--
-- A bootstrap is never resumed: one that stops, or a process killed in
-- the middle of one, starts again from nothing. So it writes a marker
-- before it starts and deletes it at its end ('bootstrapMarker'). At the
-- next start, the marker makes the store delete its database and its
-- temporary files, and prepare again: a bootstrap, on its own.
--
-- = A reorganisation deeper than the store keeps
--
-- A store takes back at most @keep@ blocks (100) in a reorganisation
-- ("Haskoin.Store.Follow", 'Haskoin.Store.Follow.TooDeep'). Deeper, its
-- follower writes the marker @rebuild@ in the folder of the network, with
-- why, the block and the time, and syncs it ('markRebuild'); then the
-- store stops as at any stop, and the program exits with EX_TEMPFAIL (75,
-- t'RebuildNeeded'), which its units restart. At the next start the
-- marker is handled as that of a bootstrap that did not end, before
-- anything else: the database is moved aside, deleted, and built again
-- from nothing, and every report of the preparation says why, with the
-- check @preparation@ of @\/health@ (503). To its fleet, this is a store
-- that stopped and a new one that joins.
--
-- = A database of another version
--
-- Before it looks at the data, the store reads the version of its
-- database and decides what to do with it ('settleVersion', with the
-- decision of "Haskoin.Store.Database.Version"): keep it, refuse it and
-- stop, or, for one of an older version with @--replace-old-database@,
-- delete it and prepare as for an empty database, which is a bootstrap.
-- Every report of the preparation then says why the database is built
-- again, as for a bootstrap that did not end.
--
-- Once the database is accepted, kept or replaced, and before anything
-- else, the store tells systemd that it has started ('acceptDatabase',
-- "Haskoin.Store.Notify"): a bootstrap, however long, comes after it.
--
-- The deletion is safe against a crash. The store first renames the
-- folder of the database (@db@) to @db-replaced@, which is one step of
-- the file system: after it, there is no database under the name that a
-- store opens. It then deletes @db-replaced@. A store killed in the
-- middle leaves part of @db-replaced@, which no store opens, and the next
-- start deletes it before anything else; killed before the rename, it
-- leaves the old database whole, and the next start decides again.
--
-- Nothing else is deleted: not the folder of the network, which holds the
-- store's lock, not the data directory, not the node's files. The
-- temporary files of a bootstrap exist only with its marker, which the
-- start has handled just before.
--
-- = The wait, by events
--
-- The node says nothing when its download ends. It says when it takes a
-- block (@hashblock@ over ZeroMQ), and its download ends only with a block.
-- So the store subscribes to that topic and asks @getblockchaininfo@
-- once, then again after each block that it hears, one call at a time
-- however many blocks came meanwhile. While the node does not answer, or
-- its socket is closed, it asks again every @rpcWait@, as
-- @bitcoin-cli -rpcwait@ does ("Haskoin.Store.Node.Link"). The download
-- also ends when the node finishes loading blocks from its own files
-- (@-reindex@), with no new block: the store then waits for the next one.
-- An index of coin statistics that is being built is waited for alike:
-- the store asks again at the next block.
--
-- A node that downloads publishes no block until it has the chain, hours
-- on a main network, and the figures of its progress would stay those of
-- the first answer. So a request of @\/health@ is an event too: while the
-- store waits for the download or for the index, it makes the store ask
-- once more, and answers with what the node says then (a t'Ask',
-- 'askAgain'). Requests share the one call that the wait makes at a time.
--
-- = What the store says meanwhile
--
-- What the store does is a 'Haskoin.Store.Data.PreparationHealth' of
-- haskoin-core, the data of the check @preparation@, which the caller
-- serves on @\/health@ ("Haskoin.Store.Web.Preparing") and logs, the steps
-- of a bootstrap too. Nothing else is served. The member of the store's fleet
-- does not exist yet, and so takes no turn.
module Haskoin.Store.Prepare
  ( -- * The decision
    DatabaseState (..),
    NodeState (..),
    IndexState (..),
    PrepareStep (..),
    prepareStep,
    bootstrapMargin,
    needsIndex,

    -- * Running it
    Ask (..),
    newAsk,
    askAgain,
    awaitAsk,
    answered,
    PrepareConfig (..),
    PrepareFailed (..),
    DatabaseRefused (..),
    databaseState,
    prepare,

    -- * The markers
    bootstrapMarker,
    rebuildMarker,
    markBootstrap,
    creatingDatabase,
    databaseFolder,
    markRebuild,
    RebuildNeeded (..),
    clearMarked,

    -- * The version
    settleVersion,
    acceptDatabase,
    replacedFolder,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (Exception (..), bracket, handle, throwIO, try)
import Control.Monad (void, when)
import Data.Foldable (find)
import Data.List.NonEmpty qualified as NE
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import GHC.Conc (getNumProcessors)
import Haskoin (BlockHeight, KnownNetwork, Net, Network)
import Haskoin.Bitcoind.Endpoint (Endpoint, describeEndpoint)
import Haskoin.Bitcoind.Rpc (ChainInfo (..), RpcError (..), call, getBlockchainInfo, rpcServerTimeout)
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Bitcoind.Zmq (Topic (..), ZmqEnd (..), describeZmqEnd, zmqConnect)
import Haskoin.Bitcoind.Zmq.Discover (ZmqDiscovery (..))
import Haskoin.Store.Bootstrap (BootstrapFailed (..), Bootstrapped (..), Settings (..), bootstrapFolder)
import Haskoin.Store.Bootstrap.Node (nodeFolder)
import Haskoin.Store.Data (PreparationHealth (..), PreparePhase (..))
import Haskoin.Store.Database.Folder (FolderFailure)
import Haskoin.Store.Database.Version
  ( FoundVersion (..),
    VersionStep (..),
    describeFound,
    folderRefusal,
    settledData,
    storeVersion,
    storedVersion,
    versionRefusal,
    versionStep,
  )
import Haskoin.Store.Log (Logger, logInfo, logWarn)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Node.Rpc
  ( IndexState (..),
    describeCallFailure,
    describeCallFailureAt,
    describeDiscovery,
    getCoinStatsIndex,
    untilAnswered,
  )
import Haskoin.Store.Node.Topics (Subscriptions (..), discoverSubscriptions)
import Haskoin.Store.NodeHealth (isRegtest, nodeSynced)
import System.Directory
  ( doesDirectoryExist,
    doesFileExist,
    doesPathExist,
    listDirectory,
    removeFile,
    removePathForcibly,
    renameDirectory,
    renamePath,
  )
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Unistd (fileSynchronise)
import System.Timeout (timeout)

-- | Whether the database of a store holds anything.
data DatabaseState
  = -- | no database, or one whose files hold no block: what the store
    -- followed and did not fold went with its process
    EmptyDatabase
  | -- | files that hold a block
    HasData
  deriving (Eq, Show, Enum, Bounded)

-- | What the node said of its chain (@getblockchaininfo@).
data NodeState = NodeState
  { initialDownload :: !Bool,
    -- | the height of its best block
    height :: !BlockHeight
  }
  deriving (Eq, Show)

-- | What the store does before it follows its node: see the head of the
-- module.
data PrepareStep
  = -- | follow its node now: the database has data
    FollowData
  | -- | follow its node now, from the genesis block
    FollowFromGenesis
  | -- | wait for the node's initial block download to end, and decide again
    WaitForNode
  | -- | wait for the node's index of coin statistics to have the chain
    WaitForIndex
  | -- | build the database by the bootstrap, then follow
    Bootstrap
  | -- | stop: the node has no index of coin statistics, on a network that
    -- is not regtest ('needsIndex')
    NeedsIndex
  deriving (Eq, Show)

-- | The decision, from the network, the state of the database, what the node last said of its
-- chain and of its index. Pure:
-- see the head of the module.
prepareStep :: Network n -> DatabaseState -> NodeState -> IndexState -> PrepareStep
prepareStep net database node index = case database of
  HasData -> FollowData
  EmptyDatabase
    | not (nodeSynced net node.initialDownload) -> WaitForNode
    | node.height <= bootstrapMargin -> FollowFromGenesis
    | otherwise -> case index of
        IndexReady -> Bootstrap
        IndexAt _ -> WaitForIndex
        NoIndex
          | isRegtest net -> FollowFromGenesis
          | otherwise -> NeedsIndex

-- | How far below the node's best block a bootstrap stops
-- ('Haskoin.Store.Bootstrap.bootstrapFolder'), so that the store follows
-- the last blocks one by one, as steps that it can take back.
bootstrapMargin :: BlockHeight
bootstrapMargin = 100

-- | What an operator reads when the node has no index of coin
-- statistics: what is missing, and the line to add.
needsIndex :: Text
needsIndex =
  T.unwords
    [ "The database of the store is empty, and the store builds it by the bootstrap, which checks its coins",
      "against the node's index of coin statistics: the node keeps none.",
      "Add the line coinstatsindex=1 to the node's configuration file (bitcoin.conf, for Bitcoin Core",
      "and Bitcoin Cash Node alike) and start the node again: it builds the index in the background,",
      "and the store waits for it."
    ]

-- | Why the store does not start, in a sentence for the operator: its
-- node publishes no block, has no index of coin statistics, or the
-- bootstrap stopped.
newtype PrepareFailed = PrepareFailed Text
  deriving (Eq, Show)

instance Exception PrepareFailed where
  displayException (PrepareFailed why) = T.unpack why

-- | The database is of a version that this store does not open, and it may
-- not replace it: a setting of the operator must change, not the moment.
-- The program exits with EX_CONFIG (78), which its units do not restart.
newtype DatabaseRefused = DatabaseRefused Text
  deriving (Eq, Show)

instance Exception DatabaseRefused where
  displayException (DatabaseRefused why) = T.unpack why

-- | The events that make the wait for the node ask it again, other than a
-- block that it publishes: the request of @\/health@ ('askAgain'). It is
-- shared by the wait ('awaitAsk', 'answered') and the web server of the
-- preparation.
--
-- The wait asks one call at a time. A request wants a call that starts
-- after it came: it counts the calls started, and waits until the call
-- after that count has been answered.
data Ask = Ask
  { -- | the node should be asked again
    wanted :: !(TVar Bool),
    -- | calls that the wait has begun
    started :: !(TVar Int),
    -- | calls that the wait has begun, and whose answer the store has
    -- taken in: the report of the store says what the node said
    done :: !(TVar Int)
  }

-- | A new t'Ask', which wants a first call.
newAsk :: IO Ask
newAsk = Ask <$> newTVarIO True <*> newTVarIO 0 <*> newTVarIO 0

-- | Wait until the node should be asked, and take the want: the call that
-- follows is one more started.
awaitAsk :: Ask -> IO ()
awaitAsk ask =
  atomically $ do
    readTVar ask.wanted >>= check
    writeTVar ask.wanted False
    modifyTVar' ask.started (+ 1)

-- | The answer of the call that 'awaitAsk' began is taken in and reported.
answered :: Ask -> IO ()
answered ask = atomically (readTVar ask.started >>= writeTVar ask.done)

-- | The request of @\/health@ while the store waits for its node (its
-- download or its index): make the store ask the node again, and wait for
-- the answer to be in the state, so that the request is answered with the
-- node's figures of now. It waits no longer than the node itself waits for
-- a request ('rpcServerTimeout'), and ends at once when the store goes on
-- to another phase. In any other phase it does nothing: the store asks
-- again by itself, or does not wait for the node.
askAgain :: Ask -> TVar PreparationHealth -> IO ()
askAgain ask state = do
  before <- (.phase) <$> readTVarIO state
  when (before `elem` [PrepareWaitingForDownload, PrepareWaitingForIndex]) $ do
    target <- atomically $ do
      writeTVar ask.wanted True
      (+ 1) <$> readTVar ask.started
    void . timeout rpcServerTimeout . atomically $ do
      seen <- readTVar ask.done
      now <- (.phase) <$> readTVar state
      check (seen >= target || now /= before)

-- | What 'prepare' needs.
data PrepareConfig (n :: Net) = PrepareConfig
  { net :: !(Network n),
    -- | the folder of the network in the data directory (@DIR\/NET@)
    folder :: !FilePath,
    -- | the node, as the start found or started it
    node :: !FollowNode,
    -- | the most blocks that the store takes back in a reorganisation, the
    -- @keep@ of its configuration, which the bootstrap records in the
    -- folder
    keep :: !BlockHeight,
    -- | the events that ask the node again besides its blocks (a t'Ask')
    ask :: !Ask,
    -- | the wait between two calls while the node does not answer
    rpcWait :: !Int,
    -- | whether to delete a database of an older version and build it
    -- again (@--replace-old-database@), rather than refuse it
    replaceOld :: !Bool,
    logger :: !Logger,
    -- | told each change of what the store does
    report :: !(PreparationHealth -> IO ()),
    -- | run once the store has accepted its database, before anything
    -- else ('acceptDatabase'): the store tells systemd that it has started
    -- ("Haskoin.Store.Notify")
    ready :: !(IO ())
  }

-- | The folder of the database, in the folder of a network.
databaseFolder :: FilePath -> FilePath
databaseFolder folder = folder </> "db"

-- | The marker of a bootstrap that started and has not ended, in the
-- folder of a network.
bootstrapMarker :: FilePath -> FilePath
bootstrapMarker folder = folder </> "bootstrap-started"

-- | The marker of a database to be built again from nothing, after a
-- reorganisation deeper than the store keeps, in the folder of a network:
-- see the head of the module.
rebuildMarker :: FilePath -> FilePath
rebuildMarker folder = folder </> "rebuild"

-- | Write the marker of a database to be built again, in the folder of a
-- network, with why (the reason, the block and the time), and sync it
-- and the folder: once this returns, the next start builds the database
-- again, whatever happens to the process. The next start reads only that
-- the marker is there; what it says is for the operator.
markRebuild :: FilePath -> Text -> IO ()
markRebuild folder why = writeMarker (rebuildMarker folder) folder (why <> "\n")

-- | Write the marker of a bootstrap, and sync it and the folder of the
-- network: the first file of the database is written after this returns,
-- so a power loss never leaves a database that no marker accounts for.
markBootstrap :: FilePath -> IO ()
markBootstrap folder = writeMarker (bootstrapMarker folder) folder "A database was being made and did not end"

-- | Remove the marker once the database is whole and on the drive, and sync
-- the folder: a marker that came back after a power loss would have the
-- next start delete a good database ('clearMarked').
unmarkBootstrap :: FilePath -> IO ()
unmarkBootstrap folder = do
  removeFile (bootstrapMarker folder)
  syncedPath folder

-- | Write a file with this text, and sync it and the folder that holds it.
writeMarker :: FilePath -> FilePath -> Text -> IO ()
writeMarker marker folder text = do
  T.writeFile marker text
  syncedPath marker
  syncedPath folder

-- | Have the system write a file or a folder to the drive.
syncedPath :: FilePath -> IO ()
syncedPath path = bracket (openFd path ReadOnly defaultFileFlags) closeFd fileSynchronise

-- | Whether the database folder of a network is not there or is empty: the
-- store is about to create it.
absentOrEmpty :: FilePath -> IO Bool
absentOrEmpty dir =
  doesDirectoryExist dir >>= \case
    True -> null <$> listDirectory dir
    False -> not <$> doesPathExist dir

-- | Run the opening of the database folder of a network, which creates it
-- if it is absent or empty. A kill during the creation would leave files
-- and no manifest, which the next start refuses as unknown. So the marker
-- is written first ('markBootstrap'), and removed, with the folder synced,
-- once the open has returned and its manifest is on the drive, before
-- anything is pushed: the action gets nothing to do with it. A folder that
-- has files is never marked: a kill would then delete a good database. A
-- failed open leaves the marker, since the folder held nothing.
--
-- The first argument is the folder of the network.
creatingDatabase :: FilePath -> ((a -> IO b) -> IO b) -> (a -> IO b) -> IO b
creatingDatabase folder open action = do
  creating <- absentOrEmpty (databaseFolder folder)
  when creating (markBootstrap folder)
  open $ \r -> do
    when creating (unmarkBootstrap folder)
    action r

-- | The store stops to be built again at its next start: it wrote the
-- marker ('markRebuild'), and says why. The program exits with
-- EX_TEMPFAIL (75), and whatever runs it starts it again.
newtype RebuildNeeded = RebuildNeeded Text
  deriving (Eq, Show)

instance Exception RebuildNeeded where
  displayException (RebuildNeeded why) = T.unpack why

-- | Whether the database in the folder of a network has data: see the
-- head of the module. Only the manifest of its folder is read: nothing is
-- opened or locked.
databaseState :: FilePath -> IO DatabaseState
databaseState folder = do
  settled <- settledData (databaseFolder folder)
  pure (if settled then HasData else EmptyDatabase)

-- | Delete the database to be built again, as a marker says: that of a
-- reorganisation deeper than the store keeps ('rebuildMarker'), or that
-- of a bootstrap that did not end ('bootstrapMarker'), with its
-- temporary files. Each with a warning that says why: gives why, for
-- each marker that was there. The marker goes last, once the database
-- is gone: a start killed in between does it again.
clearMarked :: Logger -> FilePath -> IO [Text]
clearMarked logger folder = do
  deep <- clearRebuild logger folder
  started <- clearBootstrap logger folder
  pure (deep <> started)

-- | The marker of a database to be built again after a reorganisation
-- deeper than the store keeps: the database is moved aside in one step
-- of the file system, then deleted, as for a database of an older version
-- ('settleVersion'). What a replacement cut short left aside goes first.
clearRebuild :: Logger -> FilePath -> IO [Text]
clearRebuild logger folder = do
  let marker = rebuildMarker folder
      dir = databaseFolder folder
      aside = replacedFolder folder
  there <- doesFileExist marker
  if not there
    then pure []
    else do
      said <- T.strip <$> T.readFile marker
      let why
            | T.null said = "A reorganisation deeper than the store keeps"
            | otherwise = said
      logWarn logger . T.unwords $
        [why <> ":", "the store deletes its database and builds it again from nothing"]
      removePathForcibly aside
      exists <- doesDirectoryExist dir
      when exists (renameDirectory dir aside)
      removePathForcibly aside
      removePathForcibly (folder </> "bootstrap")
      removeFile marker
      pure [why]

-- | The marker of a bootstrap that did not end: the database and the
-- temporary files of the bootstrap are deleted.
clearBootstrap :: Logger -> FilePath -> IO [Text]
clearBootstrap logger folder = do
  let marker = bootstrapMarker folder
      why = "A database was being made and did not end"
  there <- doesFileExist marker
  if not there
    then pure []
    else do
      logWarn logger . T.unwords $
        [why <> ":", "the store deletes its database and builds it again, by the bootstrap"]
      removePathForcibly (databaseFolder folder)
      removePathForcibly (folder </> "bootstrap")
      removeFile marker
      pure [why]

-- | Where a database being replaced is while it is deleted, in the folder
-- of a network: see the head of the module.
replacedFolder :: FilePath -> FilePath
replacedFolder folder = folder </> "db-replaced"

-- | Decide what to do with the database in the folder of a network by its
-- version, given @--replace-old-database@, and do it: see the head of the
-- module. First delete what a replacement cut short left. Gives why the
-- database is built again, if it is replaced; throws t'DatabaseRefused',
-- having changed nothing, if it is refused, which is also a folder whose
-- manifest cannot be read or is of a newer format, and a folder of files
-- that this store did not write, which only @--replace-old-database@
-- deletes. Any other failure to read the folder is a t'PrepareFailed'.
settleVersion :: Logger -> Bool -> FilePath -> IO [Text]
settleVersion logger replaceOld folder = do
  let dir = databaseFolder folder
      aside = replacedFolder folder
  left <- doesDirectoryExist aside
  when left $ do
    logWarn logger "A database that was being replaced was not wholly deleted: the store deletes the rest"
    removePathForcibly aside
  found <- handle unreadable (storedVersion dir)
  case versionStep replaceOld found of
    KeepDatabase -> pure []
    RefuseDatabase v -> throwIO (DatabaseRefused (T.pack (versionRefusal replaceOld v)))
    ReplaceDatabase v -> do
      let why = case v of
            UnknownFolder ->
              "The database folder held files that this store did not write, and --replace-old-database is on"
            _ ->
              T.unwords
                [ "The database was",
                  T.pack (describeFound v) <> ",",
                  "older than version",
                  T.pack (show storeVersion),
                  "that this store runs on, and --replace-old-database is on"
                ]
      logWarn logger . T.unwords $
        [ why <> ":",
          "the store deletes the database and builds it again from the node's files,",
          "which takes as long as a first start"
        ]
      -- one step, after which no store opens it; then the deletion
      renamePath dir aside
      removePathForcibly aside
      pure [why]
  where
    unreadable :: FolderFailure -> IO a
    unreadable e = case folderRefusal e of
      Just why -> throwIO (DatabaseRefused (T.pack why))
      Nothing -> throwIO (PrepareFailed (T.pack (displayException e)))

-- | The first step of the preparation: delete what a bootstrap cut short
-- left ('clearMarked'), then keep, replace or refuse the database by its
-- version ('settleVersion'), then run the last action, which tells systemd
-- that the store has started: after the store accepted its database, and
-- before it builds or follows anything, so that a bootstrap, however long,
-- comes after it. A refused database throws, and the action
-- is not run. Gives why the database is built again, which every report
-- of the preparation says: the marker first, which deletes the database of
-- a bootstrap cut short whatever its version.
acceptDatabase :: Logger -> Bool -> FilePath -> IO () -> IO [Text]
acceptDatabase logger replaceOld folder ready = do
  marked <- clearMarked logger folder
  replaced <- settleVersion logger replaceOld folder
  ready
  pure (marked <> replaced)

-- | Make the database of the store ready to follow its node: nothing when
-- it has data; otherwise wait for the node's download to end, then build
-- it by the bootstrap or follow from the genesis block. Before that, a
-- database of another version is kept, refused or replaced
-- ('settleVersion'). Throws t'PrepareFailed', with what to do.
prepare :: forall n. (KnownNetwork n) => PrepareConfig n -> IO ()
prepare cfg = do
  again <- acceptDatabase cfg.logger cfg.replaceOld cfg.folder cfg.ready
  let rebuild = case again of
        [] -> Nothing
        whys -> Just (T.intercalate "; " whys)
  databaseState cfg.folder >>= \case
    HasData -> logInfo cfg.logger "The database has data: the store follows its node from its best block"
    EmptyDatabase -> do
      logInfo cfg.logger "The database is empty: the store asks its node whether it has the chain"
      cfg.report (preparing rebuild PrepareAsking)
      endpoint <- hashBlockAt cfg rebuild
      withAsync (hear endpoint) $ \_ -> decide rebuild
  where
    -- every block that the node takes, and every new subscription, makes
    -- the store ask again
    -- a socket that does not speak as a node (a misconfigured endpoint) is
    -- warned of once when it starts, and its end said once more
    hear endpoint = go False
      where
        go failing = do
          end <- zmqConnect @n endpoint [HashBlock] (\_ -> atomically (writeTVar cfg.ask.wanted True))
          let protocol = case end of ProtocolError _ -> True; _ -> False
          case end of
            ProtocolError _
              | not failing ->
                  logWarn cfg.logger . T.pack $
                    "ZeroMQ endpoint " <> describeEndpoint endpoint <> ": " <> T.unpack (describeZmqEnd end)
            _
              | failing && not protocol ->
                  logInfo cfg.logger . T.pack $
                    "ZeroMQ endpoint " <> describeEndpoint endpoint <> ": no longer a protocol error"
            _ -> pure ()
          threadDelay cfg.rpcWait
          go protocol
    decide rebuild = do
      awaitAsk cfg.ask
      answers <- (,) <$> call cfg.node.rpc getBlockchainInfo <*> indexState cfg
      case answers of
        -- a refused password is not a node that is not ready: asking
        -- again changes nothing, so the store stops and says so
        (Left e@RpcUnauthorized, _) ->
          throwIO (PrepareFailed (describeCallFailureAt cfg.node.rpc [getBlockchainInfo.name] e))
        (Left e, _) -> notAnswering rebuild (describeCallFailure [getBlockchainInfo.name] e)
        (_, Left why) -> notAnswering rebuild why
        (Right info, Right index) -> do
          let state = NodeState {initialDownload = info.initialBlockDownload, height = info.blocks}
              -- what the node said, in a phase; the height of its index of
              -- coin statistics while the store waits for it
              said phase =
                PreparationHealth
                  { phase,
                    rpc = True,
                    synced = nodeSynced cfg.net info.initialBlockDownload,
                    headers = Just info.headers,
                    blocks = Just info.blocks,
                    index = case index of
                      IndexAt h | phase == PrepareWaitingForIndex -> Just h
                      _ -> Nothing,
                    step = Nothing,
                    problem = Nothing,
                    rebuild
                  }
          case prepareStep cfg.net EmptyDatabase state index of
            FollowData -> pure ()
            WaitForNode -> do
              cfg.report (said PrepareWaitingForDownload)
              answered cfg.ask
              decide rebuild
            WaitForIndex -> do
              cfg.report (said PrepareWaitingForIndex)
              answered cfg.ask
              decide rebuild
            NeedsIndex -> throwIO (PrepareFailed needsIndex)
            FollowFromGenesis ->
              logInfo cfg.logger . T.unwords $
                [ "The node's chain has",
                  T.pack (show info.blocks),
                  "blocks: the store follows it from the genesis block"
                ]
            Bootstrap -> build (said PrepareBootstrap)
    notAnswering rebuild why = do
      cfg.report (unanswered rebuild why)
      answered cfg.ask
      threadDelay cfg.rpcWait
      atomically (writeTVar cfg.ask.wanted True)
      decide rebuild
    build said = do
      cfg.report said
      shared <- nodeFolder cfg.net cfg.node.rpc cfg.node.blocks >>= either (throwIO . PrepareFailed . T.pack) pure
      processors <- getNumProcessors
      let settings =
            Settings
              { net = cfg.net,
                shared,
                rpc = cfg.node.rpc,
                dbDir = databaseFolder cfg.folder,
                buildDir = cfg.folder </> "bootstrap",
                processors,
                logger = cfg.logger
              }
      markBootstrap cfg.folder
      -- a store that followed a few blocks and stopped before it wrote one
      -- leaves a folder with no block, which a build does not start on
      removePathForcibly (databaseFolder cfg.folder)
      -- each step in the log too: a bootstrap of Bitcoin takes hours, and
      -- the report of the step is only on /health
      let step what = do
            logInfo cfg.logger ("The bootstrap is " <> what)
            cfg.report (stepped said what)
      try (bootstrapFolder (fromIntegral cfg.keep) settings step) >>= \case
        Left (BootstrapFailed why) ->
          throwIO . PrepareFailed . T.unwords $
            ["The bootstrap stopped:", why, "The next start deletes what it wrote and starts it again."]
        Right done -> do
          unmarkBootstrap cfg.folder
          logInfo cfg.logger . T.unwords $
            [ "The bootstrap ended at block",
              T.pack (show done.height) <> ",",
              "with",
              T.pack (show done.coins),
              "coins, counted alike by the node: the store follows it from there"
            ]

-- | What the node says of its index of coin statistics, or why it said
-- nothing, with the method named: a node whose @-rpcwhitelist@ leaves it
-- out answers HTTP 403 with no body.
indexState :: PrepareConfig n -> IO (Either Text IndexState)
indexState cfg =
  either (Left . describeCallFailure [getCoinStatsIndex.name]) Right <$> call cfg.node.rpc getCoinStatsIndex

-- | Where the node publishes @hashblock@: from the addresses that the
-- start found, or asked of the node as the store asks it when it follows
-- ("Haskoin.Store.Node.Topics"). A node that publishes no block is refused
-- here as it would be there; one that does not answer is asked again
-- every @rpcWait@.
hashBlockAt :: PrepareConfig n -> Maybe Text -> IO Endpoint
hashBlockAt cfg rebuild = case cfg.node.zmq of
  Just addresses -> pick addresses
  Nothing ->
    untilAnswered cfg.rpcWait (cfg.report . unanswered rebuild) $
      discoverSubscriptions cfg.node.rpc cfg.node.configFile >>= \case
        Right subs -> Right <$> pick subs.addresses
        Left e@(ZmqRpcFailed (RpcCannotConnect _)) -> return (Left (describeDiscovery e))
        Left e@(ZmqRpcFailed (RpcWarmingUp _ _)) -> return (Left (describeDiscovery e))
        Left e ->
          throwIO . PrepareFailed $
            "The store cannot ask its node where it publishes over ZeroMQ: " <> describeDiscovery e
  where
    pick addresses = case find ((HashBlock `elem`) . snd) (NE.toList addresses) of
      Just (endpoint, _) -> pure endpoint
      Nothing -> throwIO (PrepareFailed "The node publishes no hashblock over ZeroMQ, which the store needs")

-- | What the store says in a phase before its node has answered, with why
-- the database is built again, if it is.
preparing :: Maybe Text -> PreparePhase -> PreparationHealth
preparing rebuild phase =
  PreparationHealth
    { phase,
      rpc = False,
      synced = False,
      headers = Nothing,
      blocks = Nothing,
      index = Nothing,
      step = Nothing,
      problem = Nothing,
      rebuild
    }

-- | What the store says while its node does not answer its RPC, and why.
unanswered :: Maybe Text -> Text -> PreparationHealth
unanswered rebuild why = (preparing rebuild PrepareWaitingForNode) {problem = Just why}

-- | What the store says at a step of the bootstrap.
stepped :: PreparationHealth -> Text -> PreparationHealth
stepped p what = p {step = Just what}
