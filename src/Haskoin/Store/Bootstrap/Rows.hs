-- |
-- Module      : Haskoin.Store.Bootstrap.Rows
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The table files of the families @tx@, @addr-tx@ and @balance@ from the
-- bucket files of a bootstrap, and the spread of the fundings into the
-- buckets of the addresses (@docs\/bootstrap.md@).
--
-- = The buckets
--
-- A bucket file holds records of a fixed size, in no order. The buckets
-- of a kind follow each other in the order of the keys of their family:
-- a transaction goes to the bucket of the first bytes of its id, an
-- address record to the bucket of its route, which keeps the order of
-- the addresses ("Haskoin.Store.Settled.Kernel.ScanRecords"). So a
-- bucket sorted where it is, in memory ("Haskoin.Store.Settled.Kernel.Sort"),
-- makes a table file that overlaps no other of its family, and the
-- database takes them all to its last level with no compaction.
--
-- = Memory
--
-- A task holds one bucket, and the sort a spare of half of it: the
-- caller chooses the count of buckets so that a bucket is a small share
-- of the memory of the bootstrap, and runs as many tasks at once as that
-- memory holds.
module Haskoin.Store.Bootstrap.Rows
  ( txTables,
    addressTablesOf,
    spreadFile,
  )
where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Exception (throwIO)
import Control.Monad (forM_, unless, when)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word64)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin.Store.Bootstrap.Survey (pooled)
import Haskoin.Store.Bootstrap.Table
  ( Spread (..),
    TableError (..),
    TableOptions,
    addressRecordSize,
    addressTables,
    spreadFundings,
    txRecordSize,
    txTable,
  )
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import System.Directory (doesFileExist, getFileSize, removeFile)
import System.FilePath ((</>))
import System.IO (Handle, hPutBuf)
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | A bucket file read whole into memory of the C heap, sorted by a key,
-- then given to a writer, and deleted. A bucket that is not there, which
-- no record reached, gives the writer no record.
withSortedBucket :: Layout -> FilePath -> (Ptr a -> Int -> IO b) -> IO b
withSortedBucket layout path write = do
  there <- doesFileExist path
  size <- if there then fromIntegral <$> getFileSize path else pure 0
  when (size `mod` layout.recordSize /= 0) $
    throwIO (TableError path "a bucket file does not hold whole records")
  withMemory size $ \memory -> do
    when (size > 0) $ withFd path ReadOnly $ \fd -> readAt path fd 0 memory size
    sortBuffer layout memory size >>= either (\e -> throwIO (TableError path (show e))) pure
    result <- write (castPtr memory) (size `div` layout.recordSize)
    when there (removeFile path)
    pure result

-- | The table files of @tx@ from the buckets of the transactions, in
-- their order, so many at once: a record is the id, then the inverted
-- height and position, and is sorted whole, so that of two transactions
-- with one id the later comes first ('txTable'). Gives the files that
-- have rows.
txTables :: Int -> TableOptions -> FilePath -> [FilePath] -> IO [FilePath]
txTables atOnce options dir buckets =
  fmap concat . pooled atOnce (zip [0 :: Int ..] buckets) $ \(n, bucket) -> do
    let path = dir </> printf "tx-%05d.sst" n
    rows <- withSortedBucket (Layout txRecordSize 0 txRecordSize) bucket (txTable options path)
    pure [path | rows > 0]

-- | The table files of @addr-tx@ and @balance@ from the buckets of the
-- address records of the spread, in their order, so many at once: sorted
-- by the address, then the place of the funding. The rows of the
-- histories number the transactions by the first number of each height,
-- then the count of the chain, and have spans of the bits given
-- ('addressTables'). Gives the files of each family that have rows.
addressTablesOf ::
  Int ->
  (TableOptions, TableOptions) ->
  -- | the file of the fees of the transactions, by number
  FilePath ->
  -- | the number of the first transaction of each height, then the count
  -- of the chain
  VS.Vector Word64 ->
  -- | the bits of a span
  Int ->
  FilePath ->
  [FilePath] ->
  IO ([FilePath], [FilePath])
addressTablesOf atOnce (txOptions, balanceOptions) feesPath chainFirsts bits dir buckets = do
  written <- pooled atOnce (zip [0 :: Int ..] buckets) $ \(n, bucket) -> do
    let txPath = dir </> printf "addr-tx-%05d.sst" n
        balancePath = dir </> printf "balance-%05d.sst" n
    (rows, balances) <-
      withSortedBucket (Layout addressRecordSize 0 52) bucket $ \records count ->
        addressTables (txPath, txOptions) (balancePath, balanceOptions) feesPath chainFirsts bits records count
    pure ([txPath | rows > 0], [balancePath | balances > 0])
  pure (concatMap fst written, concatMap snd written)

-- | Spreads the fundings of a file of the scan into the buckets of the
-- addresses, with the place of their spenders, and deletes the file: the
-- spread is told the part of the join that the outputs of the file are
-- in. Each bucket is a handle with a lock, which the tasks of other files
-- share.
spreadFile :: Spread -> [MVar Handle] -> FilePath -> IO ()
spreadFile spread buckets path = do
  bytes <- B.readFile path
  let count = B.length bytes `div` addressRecordSize
  unless (B.length bytes `mod` addressRecordSize == 0) $
    throwIO (TableError path "a file of fundings does not hold whole records")
  unsafeUseAsCStringLen bytes $ \(fundings, _) ->
    withMemory (count * addressRecordSize) $ \out -> do
      counts <- spreadFundings spread {buckets = fromIntegral (length buckets)} (castPtr fundings) count out
      let starts = VS.prescanl' (+) 0 counts
      forM_ (zip3 buckets (VS.toList starts) (VS.toList counts)) $ \(bucket, start, n) ->
        unless (n == 0) . withMVar bucket $ \h ->
          hPutBuf h (out `plusPtr` (fromIntegral start * addressRecordSize)) (fromIntegral n * addressRecordSize)
  removeFile path
