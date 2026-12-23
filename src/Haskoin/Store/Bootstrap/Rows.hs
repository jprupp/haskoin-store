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
-- A task holds one bucket, and the sort a spare of 1 MiB at most. The
-- caller chooses the count of buckets so that a bucket is a small share
-- of the memory of the bootstrap. For a sediment folder a task also
-- holds a flat array of the entries of the bucket, and takes its memory
-- from what the tasks share, by the true size of its bucket
-- ('addressTaskBytes'), so a few large buckets run with fewer others.
module Haskoin.Store.Bootstrap.Rows
  ( txTables,
    addressTablesOf,
    spreadFile,

    -- * Into a sediment folder
    addressBucketsFor,
    addressBucketBytes,
    addressTaskBytes,
    bytesPerFunding,
    addressRecordsOf,
    expandAddress,
  )
where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Exception (bracket, throwIO)
import Control.Monad (foldM, forM_, unless, when)
import Data.Bits (Bits, complement, shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, nullPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Store.Bootstrap.KeyBuckets (KeyBuckets, withKeyWriter, writerBuffer)
import Haskoin.Store.Bootstrap.Numbers (placeNumber)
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
import Haskoin.Store.Database.Records
  ( BalVal (..),
    Entry (..),
    addressKeyFrom,
    addressKeySize,
    balanceKey,
    encodeBalance,
    encodeEntries,
    entryOf,
    rowKey,
    spanOf,
  )
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Tasks (inThreads, newRoom, withRoom)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import Haskoin.Store.Settled.Scan.BuildRecord (compactAddressSize)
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

-------------------------------------------------------------------------------
-- Into a sediment folder
-------------------------------------------------------------------------------

-- | How many buckets the fundings of a chain are spread to, for address
-- records of so many bytes in all: about 'addressBucketBytes' each, and
-- no more than the files that may be open.
addressBucketsFor ::
  -- | the files that the buckets may take
  Int ->
  -- | the bytes of the address records
  Int ->
  Int
addressBucketsFor files bytes = max 1 (min files ((bytes + addressBucketBytes - 1) `div` addressBucketBytes))

-- | The bytes planned for a bucket of address records: 32 MiB. A bucket
-- with an address of millions of outputs is larger, and is not cut.
addressBucketBytes :: Int
addressBucketBytes = 32 * 1024 * 1024

-- | The memory, in bytes, of the task of a bucket of address records of
-- this size: the bucket; two entries of 24 bytes for each of its records
-- of 68; the two buffers of its writer; and 8 MiB for the spare of the
-- sort and the entries of one row.
addressTaskBytes :: Int -> Int
addressTaskBytes bucket = bucket + 2 * entrySize * (bucket `div` addressRecordSize) + 2 * writerBuffer + 8 * 1024 * 1024

-- | The most bytes that an address record gives the run @addresses@, with
-- the sizes that a bucket keeps: a row of its own for the transaction
-- that pays and for the one that spends (8 of sizes, 16 of key, 11 and 20
-- of entry), and a balance of its own (8 of sizes, 16 of key and 29 of
-- numbers).
bytesPerFunding :: Int
bytesPerFunding = 35 + 44 + 53

-- | The records of the run @addresses@ from the buckets of the address
-- records of the spread, into key buckets: for each address, its balance
-- ('Haskoin.Store.Database.Records.balanceKey') and a row of each span of
-- its history, the newest entry first
-- ('Haskoin.Store.Database.Records.rowKey'), as the steps of every block
-- leave them combined. An entry is a transaction of the address: what it
-- paid to it, and what it spent of it, with its fee. Deletes the buckets
-- of the spread.
--
-- A bucket is a task, on so many threads. A task waits until the memory
-- given has room for it ('addressTaskBytes'), and one that needs more
-- than all of it runs alone. The fee of a spend is read from its place
-- in a read-only map of the file of the fees: its pages are the page
-- cache's, which the system may reclaim, and are not counted in the memory
-- given.
addressRecordsOf ::
  -- | the threads
  Int ->
  -- | the memory of the tasks, in bytes
  Int ->
  -- | the keyed hash of the folder's seed
  (ByteString -> ByteString) ->
  -- | the file of the fees of the transactions, 8 bytes each by number,
  -- least significant byte first
  FilePath ->
  -- | the number of the first transaction of each height, then the count
  -- of the chain
  VS.Vector Word64 ->
  -- | the bits of a span
  Int ->
  KeyBuckets ->
  [FilePath] ->
  IO ()
addressRecordsOf threads memory keyed feesPath firsts bits out buckets = do
  feesSize <- getFileSize feesPath
  when (fromIntegral feesSize < 8 * VS.last firsts) $
    throwIO (TableError feesPath "a transaction has no fee in the file of the fees")
  let shared = max 1 memory
  room <- newRoom shared
  withFees feesPath (fromIntegral feesSize) $ \feeOf ->
    inThreads threads buckets (const (pure ())) ($ feeOf) $ \fee bucket -> do
      there <- doesFileExist bucket
      size <- if there then fromIntegral <$> getFileSize bucket else pure 0
      withRoom room (min shared (addressTaskBytes size)) $
        withSortedBucket (Layout addressRecordSize 0 52) bucket $ \records count ->
          withKeyWriter out (addressRowsOf bucket keyed fee firsts bits records count)

-- | Gives the use the fee of a transaction by its number, from a read-only
-- map of the file of the fees (@size@ bytes). Every thread reads the same
-- map. The pages belong to the page cache: the system can reclaim them
-- and takes them from the file again when they are needed. A number
-- outside the file is an error. The map is undone on every exit.
withFees :: FilePath -> Int -> ((Word32 -> IO Word64) -> IO a) -> IO a
withFees path size use
  | size <= 0 = use (outside path size)
  | otherwise = bracket open (`c_unmap_file` fromIntegral size) $ \bytes -> use $ \number ->
      if 8 * (fromIntegral number + 1) > size
        then outside path size number
        else foldM (\n i -> (\byte -> n `shiftL` 8 .|. fromIntegral (byte :: Word8)) <$> peekByteOff bytes (8 * fromIntegral number + i)) (0 :: Word64) [7, 6 .. 0 :: Int]
  where
    open = withCString path $ \cpath -> do
      bytes <- c_map_file cpath (fromIntegral size)
      when (bytes == nullPtr) . throwIO $ TableError path "the file of the fees cannot be mapped, or is not of the size that it was given"
      pure bytes

outside :: FilePath -> Int -> Word32 -> IO a
outside path size number =
  throwIO . TableError path $
    "the fee of transaction " <> show number <> " is outside the file of the fees, of " <> show size <> " bytes"

foreign import ccall unsafe "haskoin_store_table.h haskoin_store_map_file"
  c_map_file :: CString -> CSize -> IO (Ptr Word8)

foreign import ccall unsafe "haskoin_store_table.h haskoin_store_unmap_file"
  c_unmap_file :: Ptr Word8 -> CSize -> IO ()

-- | The bytes of an entry of 'addressRowsOf': which address of the bucket
-- (the index of its first record, 4 bytes) and the tx number (4), most
-- significant byte first, then the amounts paid and spent, 8 bytes each
-- as the machine has them.
entrySize :: Int
entrySize = 24

-- | Gives a writer the records of @addresses@ of so many address records,
-- sorted by address: see 'addressRecordsOf'. The path is the bucket's,
-- for the t'TableError' of a record that is refused.
addressRowsOf ::
  FilePath ->
  (ByteString -> ByteString) ->
  -- | the fee of a transaction, by its number
  (Word32 -> IO Word64) ->
  VS.Vector Word64 ->
  Int ->
  Ptr Word8 ->
  Int ->
  (ByteString -> ByteString -> IO ()) ->
  IO ()
addressRowsOf path keyed feeOf firsts bits records count put =
  withMemory (2 * entrySize * count) $ \entries -> do
    size <- (entrySize *) <$> fill entries 0 0 0
    sortBuffer (Layout entrySize 0 8) entries size >>= either (refuse . show) pure
    addresses entries size 0 0
  where
    refuse :: String -> IO a
    refuse = throwIO . TableError path
    recordAt i = records `plusPtr` (i * addressRecordSize) :: Ptr Word8
    amountAt i = be64At (recordAt i) (compactAddressSize + 8)
    unspentAt i = (== maxBound) <$> be64At (recordAt i) (compactAddressSize + 16)
    sameAddress a b
      | a == b = pure True
      | otherwise = (== 0) <$> memcmp (recordAt a) (recordAt b) (fromIntegral compactAddressSize)
    numberAt i offset = do
      height <- complement <$> be32At (recordAt i) offset
      position <- complement <$> be32At (recordAt i) (offset + 4)
      either refuse pure (placeNumber firsts height position)
    -- Writes the entries of the records from the ith on, after n of them.
    -- The start is the first record of the address of the record before.
    -- Gives the count of the entries.
    fill :: Ptr Word8 -> Int -> Int -> Int -> IO Int
    fill entries !n !start !i
      | i >= count = pure n
      | otherwise = do
          same <- sameAddress start i
          let first = if same then start else i
          amount <- amountAt i
          paid <- numberAt i compactAddressSize
          pokeEntry (entries `plusPtr` (n * entrySize)) first paid amount 0
          unspent <- unspentAt i
          if unspent
            then fill entries (n + 1) first (i + 1)
            else do
              spender <- numberAt i (compactAddressSize + 16)
              pokeEntry (entries `plusPtr` ((n + 1) * entrySize)) first spender 0 amount
              fill entries (n + 2) first (i + 1)
    pokeEntry :: Ptr Word8 -> Int -> Word32 -> Word64 -> Word64 -> IO ()
    pokeEntry to first number paid spent = do
      pokeBe32 to 0 (fromIntegral first)
      pokeBe32 to 4 number
      pokeByteOff to 8 paid
      pokeByteOff to 16 spent
    -- The addresses from the one whose first record is the ith, and whose
    -- first entry is at a byte of the entries
    addresses :: Ptr Word8 -> Int -> Int -> Int -> IO ()
    addresses entries size !i !at
      | i >= count = pure ()
      | otherwise = do
          compact <- B.packCStringLen (castPtr (recordAt i), compactAddressSize)
          address <- maybe (refuse "an address record has a tag that no script has") pure (expandAddress compact)
          key <- either refuse pure (addressKeyFrom (B.take addressKeySize (keyed address)))
          (txs, next) <- history entries size key (fromIntegral i) at
          (balance, after) <- outputs i i BalVal {confirmed = 0, unconfirmed = 0, utxo = 0, txs, received = 0}
          put (balanceKey key) (encodeBalance balance)
          addresses entries size after next
    -- What the outputs of an address add to its balance, and the first
    -- record of the next address
    outputs :: Int -> Int -> BalVal -> IO (BalVal, Int)
    outputs first !i !balance
      | i >= count = pure (balance, i)
      | otherwise =
          sameAddress first i >>= \case
            False -> pure (balance, i)
            True -> do
              amount <- amountAt i
              unspent <- unspentAt i
              let received = balance.received + amount
              outputs first (i + 1) $
                if unspent
                  then balance {confirmed = balance.confirmed + amount, utxo = balance.utxo + 1, received}
                  else balance {received}
    -- Writes the rows of an address, and gives the count of its
    -- transactions and where the entries of the next address start. The
    -- entries of one row are in memory, the newest first.
    history entries size key ordinal = go 0 []
      where
        go !txs row !at = do
          mine <- if at < size then (== ordinal) <$> be32At (entries `plusPtr` at) 0 else pure False
          if not mine
            then (txs, at) <$ writeRow row
            else do
              number <- be32At (entries `plusPtr` at) 4
              (paid, spent, next) <- amounts number 0 0 at
              fee <- if spent > 0 then feeOf number else pure 0
              let !entry = entryOf (fromIntegral number) paid spent fee
              case row of
                newest : _ | spanOf bits newest.number /= spanOf bits entry.number -> writeRow row >> go (txs + 1) [entry] next
                _ -> go (txs + 1) (entry : row) next
        writeRow = \case
          [] -> pure ()
          row@(newest : _) -> put (rowKey key (spanOf bits newest.number)) (encodeEntries bits row)
        -- the entries of one transaction, added up
        amounts :: Word32 -> Word64 -> Word64 -> Int -> IO (Word64, Word64, Int)
        amounts number !paid !spent !at
          | at >= size = pure (paid, spent, at)
          | otherwise = do
              let entry = entries `plusPtr` at
              first <- be32At entry 0
              this <- be32At entry 4
              if first /= ordinal || this /= number
                then pure (paid, spent, at)
                else do
                  p <- peekByteOff entry 8
                  s <- peekByteOff entry 16
                  amounts number (paid + p) (spent + s) (at + entrySize)

-- | The bytes of an address ('Haskoin.Store.Database.Records.addressBytes')
-- from its compact form ("Haskoin.Store.Settled.Scan.BuildRecord"):
-- 'Nothing' for a tag that no script has.
expandAddress :: ByteString -> Maybe ByteString
expandAddress compact = case B.uncons compact of
  Just (t, rest)
    | t <= 2 -> Just (B.cons t (B.take 20 rest))
    | t == 3 || t == 5 -> Just (B.cons t (B.take 32 rest))
    | t == 4 -> case B.unpack (B.take 2 rest) of
        [version, len]
          | len >= 2 && len <= 40 ->
              Just (B.concat [B.pack [t, version], B.replicate 7 0, B.singleton len, B.take (fromIntegral len) (B.drop 2 rest)])
        _ -> Nothing
  _ -> Nothing

-- | Numbers of bytes at a place, most significant byte first.
be32At :: Ptr Word8 -> Int -> IO Word32
be32At = beAt 4

be64At :: Ptr Word8 -> Int -> IO Word64
be64At = beAt 8

beAt :: (Num a, Bits a) => Int -> Ptr Word8 -> Int -> IO a
beAt size from offset = go 0 0
  where
    go !n i
      | i >= size = pure n
      | otherwise = peekByteOff from (offset + i) >>= \byte -> go (n `shiftL` 8 .|. fromIntegral (byte :: Word8)) (i + 1)
{-# INLINE beAt #-}

pokeBe32 :: Ptr Word8 -> Int -> Word32 -> IO ()
pokeBe32 to offset n = forM_ [0 .. 3] $ \i -> pokeByteOff to (offset + i) (fromIntegral (n `shiftR` (24 - 8 * i)) :: Word8)

-- | Compares bytes: 0 when they are the same. The one of the C library.
foreign import ccall unsafe "string.h memcmp"
  memcmp :: Ptr Word8 -> Ptr Word8 -> CSize -> IO CInt
