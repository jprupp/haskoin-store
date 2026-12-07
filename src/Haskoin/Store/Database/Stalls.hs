{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Database.Stalls
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- RocksDB's background work, and the write stalls it causes when it falls
-- behind.
--
-- RocksDB writes new data to memtables, flushes them to table files, and
-- compacts the files into larger ones in background threads. When the
-- compactions fall behind, RocksDB protects reads by slowing every write,
-- and in the end by stopping them: past 64 GiB of compaction pending in a
-- column family it delays writes, past 256 GiB it stops them. It says so
-- only in its own @LOG@ file, so the store looked frozen while its own log
-- and @\/health@ said nothing. A fresh sync of Bitcoin Cash froze that way
-- at height 436,814, with 209 GB of compaction pending in the transactions
-- and RocksDB's default of two background jobs on a machine of 24 cores.
--
-- This module does two things about it:
--
-- * 'defaultBackgroundJobs' gives RocksDB a background job for each core,
--   within bounds, instead of RocksDB's two;
--
-- * 'watchStalls' reads RocksDB's properties every few seconds, logs when
--   writes start to be delayed or stopped and when they recover, keeps the
--   state for @\/health@, and sends it to StatsD. The state is that of the
--   check of the database of haskoin-core
--   ('Haskoin.Store.Data.DatabaseHealth'): beside the writes, the
--   compactions and flushes running, the tables in memory waiting for a
--   flush, the size of the files and the errors in the background, which
--   say why writes are slow.
--
-- The properties are polled rather than heard from an event listener of
-- RocksDB, which the C API of the binding does not have: a stall lasts
-- minutes to hours, so a few seconds late is soon enough, and each poll is
-- a few reads, for each column family, of counters that RocksDB keeps
-- anyway, and one walk of the list of the table files for the live data
-- (@rocksdb.estimate-live-data-size@): 0.8 ms for a column family of 3,000
-- files, measured on RocksDB 11. The size of the files is
-- @rocksdb.live-sst-files-size@, which RocksDB keeps up to date: 6
-- microseconds there. It was @rocksdb.total-sst-files-size@, the one
-- property whose cost the documentation of RocksDB warns of: it walks the
-- files of every version that a read or a compaction still holds, 0.16 ms
-- for those 3,000 files in one version, and 2.1 ms for 1,000 files in
-- 1,001 versions, and grows with both.
--
-- A property that RocksDB does not give is not known, and is said so
-- ("Haskoin.Store.Database.Properties"): a store that cannot read whether
-- its writes are stopped fails the check, and a number that cannot be read
-- decides nothing.
module Haskoin.Store.Database.Stalls
  ( -- * Background jobs
    defaultBackgroundJobs,

    -- * Write stalls
    noStall,
    readStall,
    stallNote,
    watchStalls,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (TVar, atomically, readTVarIO, writeTVar)
import Control.Monad (forM, forM_, forever)
import Data.Bits (toIntegralSized)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Database.RocksDB (DB, Property (..))
import Haskoin.Store.Data (DatabaseHealth (..), DatabaseWrites (..))
import Haskoin.Store.Database.Properties (Properties (..), properties, summed)
import Haskoin.Store.Log (LogLevel (..))
import System.Metrics.StatsD (Stats, newStatGauge, setGauge)

-- | Background jobs for RocksDB on a machine with this many cores: one a
-- core, at least 2 and at most 16.
--
-- RocksDB's own default is two jobs, one flush and one compaction, and a
-- single compaction thread does about 90 MiB a second. A store that syncs
-- writes faster than that, and its pending compactions grow until RocksDB
-- stops writes. One job a core lets the compactions of the different
-- column families and levels run side by side.
--
-- * __Why not more than 16:__ past that, the disk is the limit on any
--   machine the store runs on, and more threads make every read wait
--   longer for it.
-- * __Why one a core and not fewer:__ compaction threads wait for the disk
--   much of the time, and RocksDB runs only the compactions that are due,
--   so idle jobs cost nothing. The number is not a setting of the
--   store: a builder who wants fewer, for a machine that serves traffic
--   with all its cores and has a slow disk, changes it here.
-- * __Why at least 2:__ RocksDB splits the jobs into a quarter for flushes
--   and the rest for compactions, at least one of each.
defaultBackgroundJobs :: Int -> Int
defaultBackgroundJobs cores = max 2 (min 16 cores)

-- | The state before the first poll: nothing known. The check of the
-- database fails until the first poll, which runs as soon as the watch
-- starts: a store that has not read whether its writes are stopped cannot
-- say that it imports blocks.
noStall :: DatabaseHealth
noStall =
  DatabaseHealth
    { writes = Nothing,
      pendingCompaction = Nothing,
      delayedWriteRate = Nothing,
      compactions = Nothing,
      flushes = Nothing,
      memtables = Nothing,
      size = Nothing,
      liveData = Nothing,
      errors = Nothing
    }

-- | Read the state of the database from RocksDB's properties. Those of a
-- column family are summed over all of them, and not known when one of
-- them does not give it; the others are of the whole database.
--
-- The state of the writes takes two properties: whether writes are
-- stopped, and the rate that they are slowed to. It is not known when
-- RocksDB does not say whether they are stopped, and when it says that
-- they are not but not how much it slows them: flowing or delayed would
-- be a guess.
readStall :: Properties -> IO DatabaseHealth
readStall ps = do
  pendingCompaction <- summed ps (PropertyName "rocksdb.estimate-pending-compaction-bytes")
  memtables <- narrow <$> summed ps (PropertyName "rocksdb.num-immutable-mem-table")
  size <- summed ps (PropertyName "rocksdb.live-sst-files-size")
  liveData <- summed ps (PropertyName "rocksdb.estimate-live-data-size")
  stopped <- whole "rocksdb.is-write-stopped"
  delayedWriteRate <- whole "rocksdb.actual-delayed-write-rate"
  compactions <- narrow <$> whole "rocksdb.num-running-compactions"
  flushes <- narrow <$> whole "rocksdb.num-running-flushes"
  errors <- whole "rocksdb.background-errors"
  let writes = case (stopped, delayedWriteRate) of
        (Just s, _) | s /= 0 -> Just WritesStopped
        (Just _, Just 0) -> Just WritesFlowing
        (Just _, Just _) -> Just WritesDelayed
        _ -> Nothing
  return DatabaseHealth {..}
  where
    whole name = ps.number Nothing (PropertyName name)
    -- a count that does not fit is not known either
    narrow :: Maybe Word64 -> Maybe Word32
    narrow = (>>= toIntegralSized)

-- | What to log when the state of writes was the first and is now the
-- second: nothing while it stays the same, a warning when it gets worse or
-- can no longer be read, and an info line when it gets better or can be
-- read again. From not known to flowing says nothing: that is the first
-- poll of a store that starts. A stall lasts long, and a line at every
-- poll would bury the rest of the log.
stallNote :: Maybe DatabaseWrites -> DatabaseHealth -> Maybe (LogLevel, Text)
stallNote before now = case (before, now.writes) of
  (b, n) | b == n -> Nothing
  (_, Nothing) -> Just (LevelWarn, "RocksDB does not say whether it stops or slows down writes")
  (Nothing, Just WritesFlowing) -> Nothing
  (Nothing, Just n) -> Just (LevelWarn, worse n)
  (Just b, Just n)
    | n > b -> Just (LevelWarn, worse n)
    | otherwise -> Just (LevelInfo, better n)
  where
    worse = \case
      WritesStopped -> "RocksDB stopped writes" <> behind <> hint
      _ -> "RocksDB delays writes to " <> rate <> behind <> hint
    better = \case
      WritesFlowing -> "RocksDB writes at full speed again" <> behind
      _ -> "RocksDB no longer stops writes, but delays them to " <> rate <> behind
    rate = maybe "a rate not known" (\r -> T.pack (show r) <> " bytes/s") now.delayedWriteRate
    behind = case now.pendingCompaction of
      Just p -> ": " <> T.pack (show p) <> " bytes of compaction pending"
      Nothing -> ": compaction pending not known"
    hint = "; more background jobs (defaultBackgroundJobs) may help if the cores and disk have room"

-- | Poll RocksDB every five seconds, forever: run it in a thread of its own.
-- It keeps the latest state in the variable, logs the changes
-- ('stallNote'), and sends the gauges @db.pending_compaction_bytes@ and
-- @db.write_delayed@ (0 flowing, 1 delayed, 2 stopped) to StatsD; a gauge
-- whose number is not known keeps the last one it had.
watchStalls :: (LogLevel -> Text -> IO ()) -> Maybe Stats -> DB -> TVar DatabaseHealth -> IO ()
watchStalls note stats db var = do
  gauges <- forM stats $ \s ->
    (,)
      <$> newStatGauge s "db.pending_compaction_bytes" 0
      <*> newStatGauge s "db.write_delayed" 0
  forever $ do
    before <- readTVarIO var
    now <- readStall (properties db)
    atomically (writeTVar var now)
    forM_ (stallNote before.writes now) (uncurry note)
    -- a gauge is left as it was when its number is not known
    forM_ gauges $ \(pendingG, writesG) -> do
      forM_ now.pendingCompaction (setGauge pendingG . fromIntegral)
      forM_ now.writes (setGauge writesG . fromEnum)
    threadDelay 5000000
