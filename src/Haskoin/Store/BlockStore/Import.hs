{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.BlockStore.Import
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The part of the store that takes blocks into the database: an import or
-- the taking back of a block, the event of the new best block after it,
-- and the metrics of the import.
--
-- = Why apart
--
-- The follower of the node ("Haskoin.Store.Follower") decides which
-- blocks to take and where they are in the node's files; what is done
-- with a block once it is there is here. Every block goes in and out
-- through an t'Importer', so that the member of the fleet and the
-- subscribers of the events see each block the same way.
module Haskoin.Store.BlockStore.Import
  ( -- * The importer
    Importer (..),
    ImporterConfig (..),
    newImporter,
    startImporter,

    -- * Blocks in and out
    importNotify,
    takeBackNotify,
    setStoreHeight,

    -- * Metrics
    StoreMetrics (..),

    -- * Logs
    blockText,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM, forM_, (>=>))
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Haskoin
  ( Block (..),
    BlockHash (..),
    BlockHeader (..),
    KnownNetwork,
    Net,
    Network,
    blockHashToHex,
    headerHash,
  )
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Logic (BlockTimes (..), TakeBackFailure, importBlockTimed, initBest, takeBack)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader)
import Haskoin.Store.Database.Types (BlockFileVal)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Prepared (ImportException)
import NQE (Publisher, publish)
import System.Metrics.StatsD

-- | What the importer needs of the store.
data ImporterConfig (n :: Net) = ImporterConfig
  { -- | where the events of the store go: the new best block
    pub :: !(Publisher StoreEvent),
    -- | the reader of the store's folder, at its newest view
    db :: !(DatabaseReader n),
    -- | network constants
    net :: !(Network n),
    -- | what to do with the best block right after it changes, and when
    -- the store starts, before anything else changes the database:
    -- a member of a fleet takes a view of the database for the block here
    -- ('Haskoin.Store.Fleet.Member.noteBest')
    onBest :: !(BlockHash -> IO ()),
    -- | StatsD client, if metrics are enabled
    stats :: !(Maybe Stats),
    -- | log messages here
    logger :: !Logger
  }

-- | The writer of blocks of a store.
data Importer (n :: Net) = Importer
  { config :: !(ImporterConfig n),
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe StoreMetrics)
  }

-- | An importer, with its metrics if StatsD is configured.
newImporter :: ImporterConfig n -> IO (Importer n)
newImporter config = do
  metrics <- newStoreMetrics config
  return Importer {config, metrics}

-- | Make the database ready, before any block is imported: an empty
-- database gets the genesis block ('initBest'), and the best block is
-- given to 'onBest'.
startImporter :: (KnownNetwork n) => Importer n -> IO ()
startImporter self = do
  let cfg = self.config
  initBest cfg.db >>= \case
    Left e -> do
      logError self ("Could not initialize: " <> T.pack (show e))
      throwIO e
    Right () -> getBestBlock self >>= mapM_ cfg.onBest

-- | Log a message with the logger of the importer.
logError :: Importer n -> Text -> IO ()
logError self = logAt LevelError self.config.logger

-- | StatsD metrics of the block store.
data StoreMetrics = StoreMetrics
  { -- | height of the best block (@store.blocks@)
    blocks :: !StatGauge,
    -- | milliseconds to import a block (@store.block@)
    block :: !StatTiming,
    -- | milliseconds of each stage of the import of a block
    -- ('Haskoin.Store.Database.Logic.importBlockTimed'): working out what it
    -- needs of the block (@store.block_prepare@)
    blockPrepare :: !StatTiming,
    -- | reading its undo record and finding the outputs that it spends
    -- (@store.block_prefetch@)
    blockPrefetch :: !StatTiming,
    -- | of those, finding the outputs that the block spends
    -- (@store.block_read_unspents@)
    blockReadUnspents :: !StatTiming,
    -- | making its step, in memory (@store.block_apply@)
    blockApply :: !StatTiming,
    -- | putting the step on the recent layer, with the wait for a fold when it
    -- is full (@store.block_write@)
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
-- height of the best block of the database. A database with no best block
-- has imported nothing, and its gauge of the height starts at 0, to be
-- set at its first block. A best block without its header is an error.
newStoreMetrics :: ImporterConfig n -> IO (Maybe StoreMetrics)
newStoreMetrics cfg =
  forM cfg.stats $ \s -> do
    b <-
      Q.getBestBlock cfg.db >>= \case
        Nothing -> return 0
        Just best ->
          Q.getBlock cfg.db best >>= \case
            Just bd -> return bd.height
            Nothing -> ioError (userError ("The database has the best block " <> show best <> " without its header"))
    blocks <- g s "blocks" (fromIntegral b)
    block <- t s "block"
    blockPrepare <- t s "block_prepare"
    blockPrefetch <- t s "block_prefetch"
    blockReadUnspents <- t s "block_read_unspents"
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
    -- every sample is sent: there is one a block
    t s x = newStatTiming s ("store." <> x) 1

-- | Update the gauge of the best block height.
setStoreHeight :: Importer n -> IO ()
setStoreHeight self =
  forM_ self.metrics $ \m ->
    getBestBlock self >>= mapM_ (getBlock self >=> mapM_ (setGauge m.blocks . fromIntegral . (.height)))

-- | Import a block that builds on the best block, given where the node's
-- files hold it ('importBlockTimed'), record how long it took, and tell
-- 'onBest' and then the subscribers of the new best block. A block that is
-- refused changes nothing, and nobody is told.
importNotify ::
  (KnownNetwork n) =>
  Importer n -> Block n -> BlockNode -> BlockFileVal -> IO (Either ImportException (BlockData n))
importNotify self b node places = do
  start <- getPOSIXTime
  importBlockTimed self.config.db b node places >>= \case
    Left e -> return (Left e)
    Right (bd, times) -> do
      told self (headerHash b.header)
      end <- getPOSIXTime
      forM_ self.metrics (timed times (realToFrac (end - start)))
      return (Right bd)
  where
    timed :: BlockTimes -> Double -> StoreMetrics -> IO ()
    timed t took m = do
      addTiming m.block (milliseconds took)
      addTiming m.blockPrepare (milliseconds t.prepare)
      addTiming m.blockPrefetch (milliseconds t.prefetch)
      addTiming m.blockReadUnspents (milliseconds t.unspentReads)
      addTiming m.blockApply (milliseconds t.apply)
      addTiming m.blockWrite (milliseconds t.write)
      setGauge m.lastBlock (milliseconds took)
      setGauge m.lastPrepare (milliseconds t.prepare)
      setGauge m.lastPrefetch (milliseconds t.prefetch)
      setGauge m.lastApply (milliseconds t.apply)
      setGauge m.lastWrite (milliseconds t.write)
    milliseconds :: Double -> Int
    milliseconds = round . (* 1000)

-- | Take the best block back ('takeBack'), and tell 'onBest' and then the
-- subscribers of its parent, the best block again.
takeBackNotify :: Importer n -> BlockHash -> IO (Either TakeBackFailure ())
takeBackNotify self h =
  takeBack self.config.db h >>= \case
    Left e -> return (Left e)
    Right _ -> Right () <$ (getBestBlock self >>= mapM_ (told self))

-- | Tell of a new best block: 'onBest' before the event, so that whoever
-- hears of the block finds what was done for it.
told :: Importer n -> BlockHash -> IO ()
told self h = do
  self.config.onBest h
  publish (StoreBestBlock h) self.config.pub

-- | Best block in the database.
getBestBlock :: Importer n -> IO (Maybe BlockHash)
getBestBlock self = Q.getBestBlock self.config.db

-- | Data of a block in the database.
getBlock :: Importer n -> BlockHash -> IO (Maybe (BlockData n))
getBlock self = Q.getBlock self.config.db

-- | Describe a block for logs: height, time, hash and, if the block is given, size.
blockText :: (KnownNetwork n) => BlockNode -> Maybe (Block n) -> Text
blockText bn mblock = case mblock of
  Nothing ->
    height <> sep <> t <> sep <> hash
  Just block ->
    height <> sep <> t <> sep <> hash <> sep <> size block
  where
    height = T.pack $ show bn.height
    b = posixSecondsToUTCTime $ fromIntegral bn.header.timestamp
    t = T.pack $ formatTime defaultTimeLocale "%FT%T" b
    hash = blockHashToHex (headerHash bn.header)
    sep = " | "
    size = (<> " bytes") . T.pack . show . B.length . encode
