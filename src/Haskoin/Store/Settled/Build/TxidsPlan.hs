{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.TxidsPlan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The plan of step 5 of the first build, which writes the file of
-- transaction ids: how many buckets the records go to, how many of them
-- are in memory at once, and how many threads work.
--
-- == The problem
--
-- Step 5 sorts one record of 12 bytes for each transaction: 17.9 GB on
-- mainnet, where the smallest machine that the indexer supports has 8 GB.
-- A large machine holds all of it at once, and a small one cannot. So the
-- plan comes from the processors, the memory and the count of the
-- transactions, which the marker of step 2 gives.
--
-- == The design
--
-- The records go to buckets by the first 4 bytes of the id, in ranges of
-- the same width ('Haskoin.Store.Settled.Kernel.Route.Even'). The ids are
-- hashes, so the buckets hold nearly the same count of records, and the
-- buckets in their order are the file in its order. A /group/ is a run of
-- buckets that is in memory at once: each pass over @txids.dat@ makes the
-- records of one group in one array, and the step sorts each bucket of it
-- on its own. The plan gives the bytes of a group ('groupBytes'), and
-- 'groupsOf' cuts the buckets into groups once their true counts are
-- known.
--
-- A bucket is about 'bucketTarget' bytes, whatever the machine: the sort
-- kernel sorts a bucket of 8 MB as fast as one of 64 MB, so the size of a
-- bucket costs nothing, and a count that does not depend on the machine
-- makes a table of first keys that does not depend on it either (each
-- bucket starts a block of the sorted file).
--
-- A group holds two such buckets at least, whatever the memory: 128 MiB.
-- A machine whose budget is smaller than that and the chunks still runs
-- the step, above its budget, rather than stop. Rejected: buckets that
-- get smaller with the memory, as the plan made them before. They made
-- the table of first keys depend on the machine, and with a budget near
-- nothing they made a bucket for each few records: millions of buckets,
-- and counts that take more memory than the records.
--
-- == What a small memory costs
--
-- Each group is a pass over the 11.9 GB of @txids.dat@, after a first
-- pass that counts the records of each bucket. With 8 GiB, a group is
-- 7.3 GB, so mainnet is three groups, and the step reads @txids.dat@ four
-- times: 47.7 GB of reads, and no temporary file. A machine that holds
-- every record at once reads it twice.
--
-- Rejected: bucket files. The records would go to a file for each
-- bucket in one pass, and come back one bucket at a time: 11.9 GB of
-- reads, then 17.9 GB of writes and 17.9 GB of reads more, and 17.9 GB
-- of room on the drive. Writes are the slow part: in 8 GB, the step
-- wrote the file of ids at about 1 GB a second, and read @txids.dat@ at
-- about 3 GB a second. So the passes of reads cost less than the writes
-- that they save, and need no room on the drive.
--
-- == The buckets outside the first build
--
-- The table of first keys of the file of ids starts a block at each
-- bucket, so the buckets are part of the bytes of the file. The join of
-- base and recent, in the phase that folds new blocks, writes the file again,
-- and must write the bytes of a first build: it takes the count of the
-- buckets ('txidBuckets') and the first id of each ('bucketStart') from
-- here.
--
-- Everything here is pure. The step that ran the plan, and the file of
-- ids that it wrote, were deleted with the settled files: the plan stays
-- for a later bootstrap.
module Haskoin.Store.Settled.Build.TxidsPlan
  ( Plan (..),
    planTxids,
    planMemory,
    groupsOf,
    chunkCount,
    bucketTarget,
    chunkTarget,
    txidBuckets,
    bucketStart,
  )
where

import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Kernel.Sort (spareSize)

-- | The plan of step 5.
data Plan = Plan
  { -- | the threads that read, spread and sort at once
    tasks :: !Int,
    -- | the buckets of the records, by the first 4 bytes of the id
    buckets :: !Int,
    -- | The starts of ids that a thread reads at once: a /chunk/ of
    -- @txids.dat@. Each chunk is counted, then spread once for each
    -- group.
    chunkStarts :: !Int,
    -- | The most bytes of records of a group, unless one bucket alone
    -- has more: see 'groupsOf'.
    groupBytes :: !Int
  }
  deriving (Eq, Show)

-- | The bytes of a bucket that a plan aims at: 64 MiB, about 5.6 million
-- records. The sort kernel sorts 41 to 47 million records of 12 bytes a
-- second on one core for buckets from 1 to 67 MB (an Intel Core Ultra 9
-- 275HX), so a bucket takes a tenth of a second.
bucketTarget :: Int
bucketTarget = 64 * 1024 * 1024

-- | The starts of a chunk that a plan aims at: 4 Mi, 32 MiB of
-- @txids.dat@, a read large enough that the drive is at its speed.
chunkTarget :: Int
chunkTarget = 4 * 1024 * 1024

-- | The plan of step 5 for a machine and a count of transactions.
--
-- Each processor gets a thread, with a chunk of 'chunkTarget' starts,
-- unless the chunks would take more than a quarter of the memory. A
-- group gets the memory that is left after the chunks and the spares of
-- the sorts ('Haskoin.Store.Settled.Kernel.Sort.spareSize'), the table of
-- first keys (twice: the tables of the buckets, and the table that joins
-- them) and the counts of each chunk, less one part in 8, which is left
-- to the runtime and to the pages of the files that the system writes.
-- The buckets are about 'bucketTarget' bytes, and a group is two of
-- them at least, so that the counts can be above an even share without
-- harm.
planTxids :: Machine -> Int -> Plan
planTxids machine transactions =
  Plan {tasks, buckets, chunkStarts = chunkTarget, groupBytes}
  where
    chunk = chunkBytes chunkTarget transactions
    tasks = max 1 (min machine.processors (machine.memory `div` (4 * chunk)))
    buckets = txidBuckets transactions
    held =
      tasks * (chunk + spareSize (12 * transactions))
        + 2 * tableBytes transactions
        + countsBytes transactions chunkTarget buckets
    groupBytes = max (2 * bucketTarget) (machine.memory - machine.memory `div` 8 - held)

-- | The memory, in bytes, that step 5 holds with a plan for a count of
-- transactions: the chunks of the threads and the spares of their sorts,
-- the largest group, the tables
-- of first keys and the counts. The largest group is the smaller of
-- 'groupBytes' and all the records.
planMemory :: Plan -> Int -> Int
planMemory plan transactions =
  plan.tasks * (chunkBytes plan.chunkStarts transactions + spareSize (12 * transactions))
    + min plan.groupBytes (12 * transactions)
    + 2 * tableBytes transactions
    + countsBytes transactions plan.chunkStarts plan.buckets

-- | The bytes of the memory of a chunk for a count of starts in a chunk
-- and of transactions: a chain with fewer transactions than a chunk has
-- one chunk, of its size.
chunkBytes :: Int -> Int -> Int
chunkBytes chunk transactions = 8 * max 1 (min chunk transactions)

-- | The bytes of the table of first keys of the file of ids: 14 bytes
-- for each block of 341 records.
tableBytes :: Int -> Int
tableBytes transactions = 14 * ceilDiv transactions 341

-- | The bytes of the counts of every bucket for each chunk, and of the
-- places that come from them.
countsBytes :: Int -> Int -> Int -> Int
countsBytes transactions chunk buckets = 2 * 8 * buckets * chunkCount chunk transactions

-- | The chunks of @txids.dat@ for a count of starts in a chunk and of
-- transactions.
chunkCount :: Int -> Int -> Int
chunkCount chunk transactions = ceilDiv (max 0 transactions) (max 1 chunk)

-- | The groups of buckets for a size of a group in bytes and the count of
-- the records of each bucket: the first bucket of each group and the one
-- after its last, in the order of the buckets.
--
-- A group takes the next buckets while their records fit in the size.
-- A bucket that is larger than the size is a group alone: the step then
-- holds more than its plan, and does not fail. Ids are hashes, but
-- whoever makes transactions can choose the first bits of their ids, so
-- a bucket can be larger than its share.
groupsOf :: Int -> VU.Vector Int -> [(Int, Int)]
groupsOf size counts = go 0
  where
    buckets = VU.length counts
    go first
      | first >= buckets = []
      | otherwise = (first, end) : go end
      where
        end = extend (first + 1) (12 * counts VU.! first)
    -- The bucket after the last of a group that holds these bytes so far
    extend bucket bytes
      | bucket < buckets && bytes + 12 * counts VU.! bucket <= size = extend (bucket + 1) (bytes + 12 * counts VU.! bucket)
      | otherwise = bucket

-- | The buckets of the file of ids of a chain of so many transactions:
-- one for each 'bucketTarget' bytes of records, and 1 at least. It
-- depends on the count of transactions alone, so the file is the same
-- on every machine: see the head of the module.
txidBuckets :: Int -> Int
txidBuckets transactions = max 1 (ceilDiv (12 * max 0 transactions) bucketTarget)

-- | The first value of the first 4 bytes of an id, read as a number with
-- the most significant byte first, that is in a bucket, among so many:
-- the value times the count of buckets, divided by 2^32, is the bucket
-- of a value ('Haskoin.Store.Settled.Kernel.Route.bucketOf'), so a bucket
-- starts at its rank times 2^32 divided by the count, rounded up. The
-- rank of the count gives 2^32, where the last bucket ends.
bucketStart :: Int -> Int -> Word64
bucketStart buckets bucket = fromInteger ((toInteger bucket * 2 ^ (32 :: Int) + toInteger buckets - 1) `div` toInteger buckets)

-- | A division rounded up, of numbers that are not negative.
ceilDiv :: Int -> Int -> Int
ceilDiv a b = (a + b - 1) `div` b
