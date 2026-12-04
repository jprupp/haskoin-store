{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.BlockStore.Import
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The part of the block store that writes to the database, whatever the
-- blocks come from: an import or a revert in one batch, the event of the
-- new best block after it, the metrics of the import, and the folds of
-- the tip layer into the settled files.
--
-- = Why apart
--
-- A store takes its blocks from one of two places: the peers of the
-- network ("Haskoin.Store.BlockStore"), or the node that it follows
-- through its RPC ("Haskoin.Store.Follower"). How a block is found
-- differs; what is done with it once it is there does not. Both hold an
-- t'Importer', and every write of a block goes through it, so that the
-- member of the fleet, the subscribers of the events and the tip layer
-- see the same thing whichever way the block came.
module Haskoin.Store.BlockStore.Import
  ( -- * The importer
    Importer (..),
    ImporterConfig (..),
    newImporter,
    startImporter,
    stopImporter,

    -- * Writing
    runImport,
    runImportNotify,
    withBlockTiming,
    setStoreHeight,

    -- * The tip layer
    Pending (..),
    pendingThread,
    settleFiles,
    foldIfDue,
    pendingDoneSTM,

    -- * Metrics
    StoreMetrics (..),

    -- * Logs
    blockText,
  )
where

import Control.Concurrent.Async (Async, async, cancel, poll, pollSTM)
import Control.Concurrent.STM (STM, TVar, atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (SomeException, throwIO, try)
import Control.Monad (forM, forM_, void, (>=>))
import Data.ByteString qualified as B
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Set qualified as Set
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word64)
import Haskoin
  ( Block (..),
    BlockHash (..),
    BlockHeader (..),
    BlockHeight,
    Network (..),
    blockHashToHex,
    headerHash,
  )
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.Database.Writer (BatchReport (..), BlockTimes (..), ReadTimes (..), Writer, runWriterReport)
import Haskoin.Store.Logic (ImportException (..), initBest)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Settled.Build.Drive (readDecoded)
import Haskoin.Store.Settled.Files.Manifest (decodeManifest)
import Haskoin.Store.Settled.Fold (generationsOnDrive, manifestOf, removeGeneration, settleStart)
import Haskoin.Store.Settled.Generations (forgetGeneration, generationAt)
import Haskoin.Store.Settled.Read (Generation (..))
import Haskoin.Store.TipLayer.Fold
  ( FoldFailed (..),
    FoldPlan (..),
    SettledConfig (..),
    finishFold,
    finishJoin,
    foldDue,
    joinDue,
    prepareFold,
    prepareJoin,
  )
import Haskoin.Store.TipLayer.Start (takeOver)
import NQE (Publisher, publish)
import System.Metrics.StatsD

-- | What the importer needs of the store.
data ImporterConfig = ImporterConfig
  { -- | where the events of the store go: the new best block
    pub :: !(Publisher StoreEvent),
    -- | RocksDB database handle
    db :: !DatabaseReader,
    -- | network constants
    net :: !Network,
    -- | what to do with the best block right after it changes, and when
    -- the store starts, before anything else is written to the database:
    -- a member of a fleet takes a view of the database for the block here
    -- ('Haskoin.Store.Fleet.Member.noteBest')
    onBest :: !(BlockHash -> IO ()),
    -- | StatsD client, if metrics are enabled
    stats :: !(Maybe Stats),
    -- | the settled files, for a store that has them: a database that a
    -- bootstrap filled is taken over from its hand-over in their folder
    -- ("Haskoin.Store.TipLayer.Start"), and the tip layer is folded into
    -- them by the depth and the interval of the configuration
    settled :: !(Maybe SettledConfig),
    -- | the height of the tip of the fleet, if the store is a member of
    -- one that has a tip: a fold moves no block that a view of the fleet
    -- can be of ("Haskoin.Store.TipLayer.Fold")
    fleetHeight :: !(IO (Maybe BlockHeight)),
    -- | of the generations of the settled files that have files, given
    -- the current one, those that no view names any more
    -- ('Haskoin.Store.Database.Views.retiredGenerations'): their files
    -- are deleted
    retired :: !(Word64 -> Set.Set Word64 -> IO (Set.Set Word64)),
    -- | whether the blocks of the store's chain above the first height, up
    -- to the second, may be folded into the settled files now, or why they
    -- wait. Blocks of the store's own files always may: they were synced
    -- before the database named them. Blocks in the files of the node
    -- that the store shares wait until the node has flushed their places
    -- (@docs\/shared-files.md@)
    foldable :: !(BlockHeight -> BlockHeight -> IO (Maybe Text)),
    -- | told of each fold written, with the fold height before and after
    folded :: !(BlockHeight -> BlockHeight -> IO ()),
    -- | log messages here
    logger :: !Logger
  }

-- | The writer of blocks of a store.
data Importer = Importer
  { config :: !ImporterConfig,
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe StoreMetrics),
    -- | tip layer: the part of a fold or of a join that runs beside the
    -- block store, if one runs ('foldIfDue')
    folding :: !(TVar (Maybe Pending))
  }

-- | An importer, with the height of the best header and the count of
-- peers for the first values of their gauges.
newImporter :: ImporterConfig -> BlockHeight -> Int -> IO Importer
newImporter config headers peers = do
  metrics <- newStoreMetrics config headers peers
  folding <- newTVarIO Nothing
  return Importer {config, metrics, folding}

-- | Make the database ready, before any block is imported: a database
-- that a bootstrap filled is taken over at its end height, in place of
-- the import of the genesis block ("Haskoin.Store.TipLayer.Start"); the
-- settled files of a fold that stopped are undone ('settleFiles'); and
-- the best block is given to 'onBest'.
startImporter :: Importer -> IO ()
startImporter self = do
  let cfg = self.config
  runImport self cfg.net (\wr -> forM_ cfg.settled (takeOver wr . (.folder)) >> initBest wr) >>= \case
    Left e -> do
      logError self ("Could not initialize: " <> cs (show e))
      throwIO e
    Right () -> do
      settleFiles self
      getBestBlock self >>= mapM_ cfg.onBest

-- | Stop what runs beside the importer: a fold stops with the store, and
-- the next start undoes what its files got.
stopImporter :: Importer -> IO ()
stopImporter self = readTVarIO self.folding >>= mapM_ (cancel . pendingThread)

-- | Log a message with the logger of the importer.
logInfo, logError :: Importer -> Text -> IO ()
logInfo self = logAt LevelInfo self.config.logger
logError self = logAt LevelError self.config.logger

-- | Tip layer: what runs beside the block store and makes the next
-- generation of the settled files: the files and the plan of a fold, or
-- the new base of a join. One at a time: both make the next generation.
data Pending
  = Folding !(Async FoldPlan)
  | Joining !(Async (SettledVal, SettledVal))

-- | Whether a fold or a join runs beside the block store and has ended:
-- 'foldIfDue' then finishes it, and starts the next if one is due. A
-- caller that has no other event to call 'foldIfDue' at waits for this
-- one, so that a fold is finished when it ends and not at the next block.
pendingDoneSTM :: Importer -> STM Bool
pendingDoneSTM self =
  readTVar self.folding >>= \case
    Nothing -> return False
    Just p -> maybe False (const True) <$> pollSTM (pendingThread p)

-- | The thread of what runs beside the block store.
pendingThread :: Pending -> Async ()
pendingThread = \case
  Folding a -> void a
  Joining a -> void a

-- | StatsD metrics of the block store.
data StoreMetrics = StoreMetrics
  { -- | height of the best block (@store.blocks@)
    blocks :: !StatGauge,
    -- | height of the best header (@store.headers@)
    headers :: !StatGauge,
    -- | online peers (@store.peers@)
    peers :: !StatGauge,
    -- | milliseconds to import a block (@store.block@)
    block :: !StatTiming,
    -- | milliseconds of each stage of the import of a block
    -- ('Haskoin.Store.Logic.importBlock'): working out what it
    -- needs of the block (@store.block_prepare@)
    blockPrepare :: !StatTiming,
    -- | reading ahead what the rules will read (@store.block_prefetch@)
    blockPrefetch :: !StatTiming,
    -- | of the read ahead, each kind of key
    -- ('Haskoin.Store.Database.Writer.ReadTimes'): the unspent outputs
    -- that the block spends (@store.block_read_unspents@)
    blockReadUnspents :: !StatTiming,
    -- | the groups of spenders of those outputs
    -- (@store.block_read_spenders@): zero, as a block reads none
    blockReadSpenders :: !StatTiming,
    -- | the balances of the addresses of the block
    -- (@store.block_read_balances@): zero, as a block reads none
    blockReadBalances :: !StatTiming,
    -- | the rules, in memory (@store.block_apply@)
    blockApply :: !StatTiming,
    -- | writing the batch to RocksDB (@store.block_write@)
    blockWrite :: !StatTiming,
    -- | validating the block, its scripts too (@store.block_validate@),
    -- and of that the scripts alone (@store.block_scripts@)
    blockValidate :: !StatTiming,
    blockScripts :: !StatTiming,
    -- | scripts of inputs run for blocks (@store.scripts_run@), and inputs
    -- whose scripts the script cache spared (@store.scripts_cached@)
    scriptsRun :: !StatCounter,
    scriptsCached :: !StatCounter,
    -- | blocks refused by validation (@store.blocks_refused@)
    blocksRefused :: !StatCounter,
    -- | the same times of the latest block, as gauges that keep their value
    -- until the next block (@store.last_block_ms@, @store.last_block_prepare_ms@,
    -- @store.last_block_prefetch_ms@, @store.last_block_apply_ms@ and
    -- @store.last_block_write_ms@): a timing has a value only in the second of
    -- its block, so a chart that averages seconds shows it smaller the more it
    -- is zoomed out; a gauge shows the time of the latest block at any zoom
    lastBlock :: !StatGauge,
    lastPrepare :: !StatGauge,
    lastPrefetch :: !StatGauge,
    lastApply :: !StatGauge,
    lastWrite :: !StatGauge
  }

-- | Register the block store metrics, if StatsD is configured, with their
-- current values: the height of the best block of the database, and the
-- height of the best header and the count of peers given.
newStoreMetrics :: ImporterConfig -> BlockHeight -> Int -> IO (Maybe StoreMetrics)
newStoreMetrics cfg h p =
  forM cfg.stats $ \s -> do
    b <-
      Q.getBestBlock cfg.db >>= \case
        Nothing -> return 0
        Just best -> maybe 0 (.height) <$> Q.getBlock cfg.db best
    blocks <- g s "blocks" (fromIntegral b)
    headers <- g s "headers" (fromIntegral h)
    peers <- g s "peers" p
    block <- t s "block"
    blockPrepare <- t s "block_prepare"
    blockPrefetch <- t s "block_prefetch"
    blockReadUnspents <- t s "block_read_unspents"
    blockReadSpenders <- t s "block_read_spenders"
    blockReadBalances <- t s "block_read_balances"
    blockApply <- t s "block_apply"
    blockWrite <- t s "block_write"
    blockValidate <- t s "block_validate"
    blockScripts <- t s "block_scripts"
    scriptsRun <- newStatCounter s "store.scripts_run" 1
    scriptsCached <- newStatCounter s "store.scripts_cached" 1
    blocksRefused <- newStatCounter s "store.blocks_refused" 1
    lastBlock <- g s "last_block_ms" 0
    lastPrepare <- g s "last_block_prepare_ms" 0
    lastPrefetch <- g s "last_block_prefetch_ms" 0
    lastApply <- g s "last_block_apply_ms" 0
    lastWrite <- g s "last_block_write_ms" 0
    return StoreMetrics {..}
  where
    g s x = newStatGauge s ("store." <> x)
    -- every sample is sent: there is one a block. The timing of a block
    -- was made with a rate of 0 until version 1.15.1, which sends none,
    -- so it never reached the StatsD server
    t s x = newStatTiming s ("store." <> x) 1

-- | Update the gauge of the best block height.
setStoreHeight :: Importer -> IO ()
setStoreHeight self =
  forM_ self.metrics $ \m ->
    getBestBlock self >>= mapM_ (getBlock self >=> mapM_ (setGauge m.blocks . fromIntegral . (.height)))

-- | Record how long a successful block import took.
withBlockTiming :: Importer -> IO (Either l r) -> IO (Either l r)
withBlockTiming self go = do
  case self.metrics of
    Just m -> do
      start <- round . (* 1000) <$> getPOSIXTime
      go >>= \case
        Right x -> do
          end <- round . (* 1000) <$> getPOSIXTime
          addTiming m.block (end - start)
          setGauge m.lastBlock (end - start)
          return (Right x)
        Left y -> return (Left y)
    Nothing -> go

-- | Run an import against the database, returning the import error if it fails.
runImport :: Importer -> Network -> (Writer -> IO a) -> IO (Either ImportException a)
runImport self net f = do
  r <- try $ runWriterReport net self.config.db self.config.logger f
  forM_ r $ \(_, report) ->
    forM_
      self.metrics
      ( \m ->
          -- only a batch that imported a block has these
          forM_ report.block $ \t -> do
            addTiming m.blockPrepare (milliseconds t.prepare)
            addTiming m.blockPrefetch (milliseconds t.prefetch)
            addTiming m.blockReadUnspents (milliseconds t.reads.unspentReads)
            addTiming m.blockReadSpenders (milliseconds t.reads.spenderReads)
            addTiming m.blockReadBalances (milliseconds t.reads.balanceReads)
            addTiming m.blockApply (milliseconds t.apply)
            addTiming m.blockWrite (milliseconds t.write)
            setGauge m.lastPrepare (milliseconds t.prepare)
            setGauge m.lastPrefetch (milliseconds t.prefetch)
            setGauge m.lastApply (milliseconds t.apply)
            setGauge m.lastWrite (milliseconds t.write)
      )
  return (fst <$> r)
  where
    milliseconds :: Double -> Int
    milliseconds = round . (* 1000)

-- | Run an import, then publish the new best block if there is one.
runImportNotify ::
  Importer -> Maybe BlockHash -> (Writer -> IO a) -> IO (Either ImportException a)
runImportNotify self block f = do
  net <- getNetwork self
  runImport self net f >>= \case
    Left e -> return (Left e)
    Right x -> do
      let l = self.config.pub
      forM_ block $ \h -> do
        -- before the event, so that whoever hears of the block finds what
        -- was done for it
        self.config.onBest h
        publish (StoreBestBlock h) l
      return (Right x)

-- | Best block in the database.
getBestBlock :: Importer -> IO (Maybe BlockHash)
getBestBlock self = Q.getBestBlock self.config.db

-- | Data of a block in the database.
getBlock :: Importer -> BlockHash -> IO (Maybe BlockData)
getBlock self = Q.getBlock self.config.db

-- | Network of the block store.
getNetwork :: Importer -> IO Network
getNetwork self = return self.config.net

-- | Tip layer: the settled files of a start, for a store that has them:
-- a fold that stopped before the database named its generation is
-- undone, and the files of every other generation are deleted
-- ('settleStart'). No view is taken yet.
settleFiles :: Importer -> IO ()
settleFiles self =
  forM_ ((.folder) <$> self.config.settled) $ \folder ->
    Q.getSettled self.config.db >>= mapM_ (\now ->
      settleStart folder now.generation >>= \case
        Right _ -> return ()
        Left why -> do
          logError self $ "The settled files cannot be used: " <> cs why
          throwIO (FilesFailed why))

-- | Tip layer: fold the oldest blocks of the tip layer into the settled
-- files when a fold is due ('foldDue'), checked after each block that the
-- block store connects. Then delete the files of the generations that no
-- view names any more.
--
-- A fold takes minutes on a main network, so the block store does not
-- wait for it. The files of the next generation and the plan of the
-- batch are made in a thread of their own ('prepareFold'): they read only
-- blocks a fold depth below the tip, which no import or revert changes.
-- The block store goes on importing and answering. After a later block,
-- when that thread is done, the block store writes the batch, which reads
-- the balances as they are then ('finishFold'): it is the one that writes
-- to the database. A fold that fails is logged, and tried again after the
-- next block: the database is on the generation of before.
foldIfDue :: Importer -> IO ()
foldIfDue self =
  forM_ self.config.settled $ \settled -> do
    let folder = settled.folder
        cfg = self.config
    Q.getSettled cfg.db >>= mapM_ (\now -> do
      current <-
        readTVarIO self.folding >>= \case
          Just (Folding running) ->
            poll running >>= \case
              Nothing -> return now
              Just done -> do
                atomically (writeTVar self.folding Nothing)
                finished now done $ \plan -> do
                  new <- finishFold cfg.net cfg.db cfg.logger folder plan
                  logInfo self $ "Folded the blocks up to height " <> cs (show new.height)
                  cfg.folded now.height new.height
                  return new
          Just (Joining running) ->
            poll running >>= \case
              Nothing -> return now
              Just done -> do
                atomically (writeTVar self.folding Nothing)
                finished now done $ \names -> do
                  new <- finishJoin cfg.net cfg.db cfg.logger names
                  logInfo self $
                    "Joined the recent settled files into a new base, generation " <> cs (show new.generation)
                  return new
          Nothing -> do
            manifest <- readDecoded decodeManifest (manifestOf folder now.generation)
            own <- getBestBlock self >>= maybe (return Nothing) (getBlock self)
            fleet <- cfg.fleetHeight
            let ownHeight = maybe 0 (.height) own
            case (manifest, cfg.db.settled) of
              -- the join first: it makes the next fold small
              (Just m, Just gens) | joinDue settled m -> do
                logInfo self "Joining the recent settled files into a new base"
                running <- async (generationAt gens now.generation >>= prepareJoin folder now . (.index))
                atomically (writeTVar self.folding (Just (Joining running)))
              _ -> do
                let due = foldDue settled.depth settled.every now.height ownHeight (fromMaybe ownHeight fleet)
                forM_ due $ \newFold ->
                  cfg.foldable now.height newFold >>= \case
                    Just why -> logInfo self $ "The fold up to height " <> cs (show newFold) <> " waits: " <> why
                    Nothing -> do
                      logInfo self $
                        "Folding the blocks up to height " <> cs (show newFold) <> " into the settled files"
                      running <- async (prepareFold cfg.net cfg.db cfg.logger folder newFold (\_ -> return ()))
                      atomically (writeTVar self.folding (Just (Folding running)))
            return now
      -- a generation above the current one is that of a fold or a join
      -- whose files are being made: it is not retired, it is not named yet
      onDrive <- Set.fromList . filter (<= current.generation) <$> generationsOnDrive folder
      gone <- cfg.retired current.generation onDrive
      -- the generations that requests opened are closed first: no view
      -- names them, so no request reads them
      forM_ (Set.toList gone) $ \g -> do
        forM_ cfg.db.settled (`forgetGeneration` g)
        removeGeneration folder g)
  where
    -- the end of what ran beside the block store, in its batch
    finished :: SettledVal -> Either SomeException x -> (x -> IO SettledVal) -> IO SettledVal
    finished now done finish = case done of
      Left e -> failed e >> return now
      Right x -> try (finish x) >>= either (\e -> failed e >> return now) return
    failed (e :: SomeException) = logError self $ "The fold or the join failed: " <> cs (show e)

-- | Describe a block for logs: height, time, hash and, if the block is given, size.
blockText :: BlockNode -> Maybe Block -> Text
blockText bn mblock = case mblock of
  Nothing ->
    height <> sep <> t <> sep <> hash
  Just block ->
    height <> sep <> t <> sep <> hash <> sep <> size block
  where
    height = cs $ show bn.height
    b = posixSecondsToUTCTime $ fromIntegral bn.header.timestamp
    t = cs $ formatTime defaultTimeLocale "%FT%T" b
    hash = blockHashToHex (headerHash bn.header)
    sep = " | "
    size = (<> " bytes") . cs . show . B.length . encode
