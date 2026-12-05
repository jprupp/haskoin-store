{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.BlockStore.Import
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The part of the store that writes blocks to the database: an import or
-- a revert in one batch, the event of the new best block after it, and
-- the metrics of the import.
--
-- = Why apart
--
-- The follower of the node ("Haskoin.Store.Follower") decides which
-- blocks to take and where they are in the node's files; what is done
-- with a block once it is there is here. Every write of a block goes
-- through an t'Importer', so that the member of the fleet and the
-- subscribers of the events see each block the same way.
module Haskoin.Store.BlockStore.Import
  ( -- * The importer
    Importer (..),
    ImporterConfig (..),
    newImporter,
    startImporter,

    -- * Writing
    runImport,
    runImportNotify,
    withBlockTiming,
    setStoreHeight,

    -- * Metrics
    StoreMetrics (..),

    -- * Logs
    blockText,
  )
where

import Control.Exception (throwIO, try)
import Control.Monad (forM, forM_, (>=>))
import Data.ByteString qualified as B
import Data.Serialize (encode)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Haskoin
  ( Block (..),
    BlockHash (..),
    BlockHeader (..),
    Network (..),
    blockHashToHex,
    headerHash,
  )
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Writer (BatchReport (..), BlockTimes (..), ReadTimes (..), Writer, runWriterReport)
import Haskoin.Store.Logic (ImportException (..), initBest)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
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
    -- | log messages here
    logger :: !Logger
  }

-- | The writer of blocks of a store.
data Importer = Importer
  { config :: !ImporterConfig,
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe StoreMetrics)
  }

-- | An importer, with its metrics if StatsD is configured.
newImporter :: ImporterConfig -> IO Importer
newImporter config = do
  metrics <- newStoreMetrics config
  return Importer {config, metrics}

-- | Make the database ready, before any block is imported: an empty
-- database gets the genesis block ('initBest'), and the best block is
-- given to 'onBest'.
startImporter :: Importer -> IO ()
startImporter self = do
  let cfg = self.config
  runImport self cfg.net initBest >>= \case
    Left e -> do
      logError self ("Could not initialize: " <> cs (show e))
      throwIO e
    Right () -> getBestBlock self >>= mapM_ cfg.onBest

-- | Log a message with the logger of the importer.
logError :: Importer -> Text -> IO ()
logError self = logAt LevelError self.config.logger

-- | StatsD metrics of the block store.
data StoreMetrics = StoreMetrics
  { -- | height of the best block (@store.blocks@)
    blocks :: !StatGauge,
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

-- | Register the block store metrics, if StatsD is configured, with the
-- height of the best block of the database.
newStoreMetrics :: ImporterConfig -> IO (Maybe StoreMetrics)
newStoreMetrics cfg =
  forM cfg.stats $ \s -> do
    b <-
      Q.getBestBlock cfg.db >>= \case
        Nothing -> return 0
        Just best -> maybe 0 (.height) <$> Q.getBlock cfg.db best
    blocks <- g s "blocks" (fromIntegral b)
    block <- t s "block"
    blockPrepare <- t s "block_prepare"
    blockPrefetch <- t s "block_prefetch"
    blockReadUnspents <- t s "block_read_unspents"
    blockReadSpenders <- t s "block_read_spenders"
    blockReadBalances <- t s "block_read_balances"
    blockApply <- t s "block_apply"
    blockWrite <- t s "block_write"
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
