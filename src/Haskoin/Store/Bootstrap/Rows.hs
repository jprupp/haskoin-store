{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Bootstrap.Rows
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the run @addresses@, the history and the balance of each
-- address, from the fundings that the scan of a bootstrap found: first
-- spread into the buckets of the addresses, then a bucket at a time
-- (@docs\/bootstrap.md@).
--
-- = The buckets
--
-- A bucket file holds the address records of a share of the address keys,
-- in no order ("Haskoin.Store.Bootstrap.Spread"). A record has all that
-- the rows need of its output, so a bucket is complete: its task reads the one file, from start to end, and nothing
-- at a random place.
--
-- The buckets rise with the keys. So the records that the buckets give,
-- in the order of the buckets, are in the order of the run: each bucket is a
-- part of it ('addressParts'), and the parts are made and written by
-- several tasks at once (@Sediment.Build.addRunParts@), with no other file
-- and no other sort between.
--
-- = Memory
--
-- A task reads its bucket, makes the entries of the history from it in the
-- same memory, sorts them, and writes the records of the run to a buffer
-- of a few MiB, which goes to the run each time that it is full. The run
-- keeps them compressed until the part is written. The part names the
-- memory of all of it, by the true size of its bucket ('addressTaskBytes').
module Haskoin.Store.Bootstrap.Rows
  ( -- * The spread
    spreadFile,

    -- * The records
    addressBucketsFor,
    addressBucketBytes,
    addressTaskBytes,
    largestRow,
    addressParts,
  )
where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Exception (bracket, throwIO)
import Control.Monad (forM, forM_, unless, when)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Marshal.Utils (copyBytes, moveBytes)
import Foreign.Ptr (Ptr, castPtr, minusPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Spread (Spread, addressRecordSize, addressRecords, bucketRecords, fundingSize)
import Haskoin.Store.Database.Records (BalVal (..), Entry (..), addressKeySize, pokeBalance, pokeEntry, spanOf)
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, peekBE64, pokeBE32)
import Haskoin.Store.Settled.Build.Packed (countRecords, fundingForm, unpackAll)
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import Sediment.Build (RunPart (..))
import Sediment.Vlq (pokeVlq, vlqSize)
import System.Directory (doesFileExist, getFileSize, removeFile)
import System.IO (Handle, hPutBuf)
import System.Posix.IO (OpenMode (ReadOnly))

-- | Spreads the fundings of a file of the scan into the buckets of the
-- addresses, and deletes the file: the spread is told the part of the
-- join that the outputs of the file are in. Each bucket is a handle with
-- a lock, which the tasks of other files share.
--
-- Gives what an action gives that reads the fundings and their address
-- records, both in the order of the scan, and their count.
spreadFile :: Spread -> [MVar Handle] -> FilePath -> (Ptr Word8 -> Ptr Word8 -> Int -> IO a) -> IO a
spreadFile spread buckets path also = do
  given <- bracket (loadFundings path) (free . fst) $ \(fundings, count) ->
    withMemory (count * addressRecordSize) $ \records -> do
      addressRecords spread fundings count records
      given <- also fundings records count
      withMemory (count * addressRecordSize) $ \out -> do
        counts <- bucketRecords (length buckets) records count out
        let starts = VS.prescanl' (+) 0 counts
        forM_ (zip3 buckets (VS.toList starts) (VS.toList counts)) $ \(bucket, start, n) ->
          unless (n == 0) . withMVar bucket $ \h ->
            hPutBuf h (out `plusPtr` (start * addressRecordSize)) (n * addressRecordSize)
      pure given
  removeFile path
  pure given

-- | The fundings of a file of the scan, unpacked
-- ("Haskoin.Store.Settled.Build.Packed"), in memory that the caller frees,
-- and their count.
loadFundings :: FilePath -> IO (Ptr Word8, Int)
loadFundings path = do
  size <- fromIntegral <$> getFileSize path
  withMemory size $ \packed -> do
    withFd path ReadOnly $ \fd -> readAt path fd 0 packed size
    count <-
      countRecords packed size
        >>= maybe (throwIO (FileError path "a file of fundings does not hold whole records")) pure
    fundings <- mallocBytes (max 1 (count * fundingSize))
    unpackAll fundingForm packed size fundings
    pure (fundings, count)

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

-- | The memory, in bytes, of a bucket of address records of this size,
-- until its records are written: two entries for each of its records, the
-- records of the run at their most (@recordsBound@), the buffer that they are
-- made in, and 1 MiB for the spare of the sort.
addressTaskBytes ::
  -- | the bits of a span
  Int ->
  Int ->
  Int
addressTaskBytes bits bucket = (2 * entrySize + recordsBound) * count + bufferBytes bits count + 1024 * 1024
  where
    count = bucket `div` addressRecordSize

-- | The most bytes that an address record gives the run: a row of its own
-- for the transaction that pays, and for the one that spends, and a balance
-- of its own. Each of the three has a key of 16 bytes and the size of its
-- value in 1; an entry is of 11 bytes, and the five numbers of the balance
-- of 10, 1, 5, 5 and 10.
recordsBound :: Int
recordsBound = (17 + 11) + (17 + 11) + (17 + 31)

-- | The bytes of the buffer that the records of a bucket with so many
-- address records are made in: 4 MiB that are filled, and room after them for
-- the largest record, a row.
bufferBytes :: Int -> Int -> Int
bufferBytes bits count = bufferFilled + largestRow bits count

bufferFilled :: Int
bufferFilled = 4 * 1024 * 1024

-- | The most bytes of a record of the run, for spans of so many bits and so
-- many address records: a row, or a balance, which is smaller than 64 bytes.
-- An entry of a row is of 19 bytes at most, and there is one for each number
-- of the span at most. An address record gives a row two amounts at most, each
-- with 11 bytes at most: 3 of an entry and 8 of the amount.
largestRow :: Int -> Int -> Int
largestRow bits count = 64 + min (19 * 2 ^ bits) (22 * count)

-- | The parts of the run @addresses@ (@Sediment.Build.addRunParts@), from
-- the buckets of the address records of the spread, one of each, in the
-- order of the buckets: for each address, its balance
-- ('Haskoin.Store.Database.Records.balanceKey') and a row of each span of
-- its history, the newest entry first
-- ('Haskoin.Store.Database.Records.rowKey'), as the steps of every block
-- leave them combined. An entry is a transaction of the address: what it
-- paid to it, and what it spent of it. A part deletes its bucket.
addressParts ::
  -- | the bits of a span
  Int ->
  [FilePath] ->
  IO [RunPart]
addressParts bits buckets = forM buckets $ \bucket -> do
  size <- sizeOf bucket
  pure RunPart {memory = addressTaskBytes bits size, records = addressRows bucket bits size}
  where
    -- a bucket that is not there has no records
    sizeOf bucket =
      doesFileExist bucket >>= \case
        True -> fromIntegral <$> getFileSize bucket
        False -> pure 0

-- | Bytes of a key of the run @addresses@.
keySize :: Int
keySize = 16

-- | Where the value of a record of the run starts, when its size takes one
-- byte.
valueAt :: Int
valueAt = keySize + 1

-- | Bytes of an entry of 'addressRows'.
--
-- +------+------+-----------------------------------------------------+
-- | Byte | Size | Field                                               |
-- +======+======+=====================================================+
-- | 0    | 12   | the address key                                     |
-- +------+------+-----------------------------------------------------+
-- | 12   | 4    | the tx number, inverted: the newest sorts first     |
-- +------+------+-----------------------------------------------------+
-- | 16   | 8    | the amount                                          |
-- +------+------+-----------------------------------------------------+
-- | 24   | 4    | what the entry is: 'unspent', 'spentLater', 'spend' |
-- +------+------+-----------------------------------------------------+
entrySize :: Int
entrySize = 28

-- | The kinds of an entry: an output paid to the address, that nothing
-- spends or that a transaction spends, and a spend of an output of it.
unspent, spentLater, spend :: Word32
unspent = 0
spentLater = 1
spend = 2

-- | Gives an action the records of the run from a bucket file of this many
-- bytes, in strings of whole records ("Sediment.RunRecord"), then deletes
-- the file. The memory of a string is used again when the action returns.
addressRows :: FilePath -> Int -> Int -> (ByteString -> IO ()) -> IO ()
addressRows path bits size give = do
  unless (size `mod` addressRecordSize == 0) $ refuse "a bucket file does not hold whole records"
  withMemory (2 * entrySize * count) $ \entries -> do
    -- The records are in the second half, and the entries of each go before
    -- the first byte of the next record
    let records = entries `plusPtr` ((2 * entrySize - addressRecordSize) * count)
    when (size > 0) . withFd path ReadOnly $ \fd -> readAt path fd 0 records size
    end <- fill records entries 0
    sortBuffer (Layout entrySize 0 keySize) entries (end `minusPtr` entries) >>= either (refuse . show) pure
    withMemory (bufferBytes bits count) $ \buffer -> addresses buffer entries end buffer >>= full buffer
  when (size > 0) $ removeFile path
  where
    -- Gives the records of the buffer, which end at a place
    full :: Ptr Word8 -> Ptr Word8 -> IO ()
    full buffer end = when (end > buffer) $ unsafePackCStringLen (castPtr buffer, end `minusPtr` buffer) >>= give

    -- Where the next record goes, after one that ended at a place: there, or
    -- at the start of the buffer, once it is filled and its records are given
    nextRecord :: Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    nextRecord buffer end
      | end `minusPtr` buffer < bufferFilled = pure end
      | otherwise = buffer <$ full buffer end

    count = size `div` addressRecordSize
    refuse :: String -> IO a
    refuse = throwIO . FileError path

    -- Writes the entries of the records from the ith on, and gives their end
    fill :: Ptr Word8 -> Ptr Word8 -> Int -> IO (Ptr Word8)
    fill records !to !i
      | i >= count = pure to
      | otherwise = do
          let record = records `plusPtr` (i * addressRecordSize) :: Ptr Word8
          key <- peekByteOff record 0 :: IO Word64
          keyEnd <- peekByteOff record 8 :: IO Word32
          payer <- peekBE32 record 12
          amount <- peekByteOff record 16 :: IO Word64
          spender <- peekBE32 record 24
          let entry at number kind = do
                pokeByteOff at 0 key
                pokeByteOff at 8 keyEnd
                pokeBE32 at 12 (complement number)
                pokeByteOff at 16 amount
                pokeByteOff at 24 (kind :: Word32)
          if spender == noSpender
            then entry to payer unspent >> fill records (to `plusPtr` entrySize) (i + 1)
            else do
              entry to payer spentLater
              entry (to `plusPtr` entrySize) spender spend
              fill records (to `plusPtr` (2 * entrySize)) (i + 1)

    -- Writes the records of the addresses whose entries are from a place
    -- to the end, and gives the end of the records in the buffer
    addresses :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    addresses buffer !at !end !out
      | at >= end = pure out
      | otherwise = do
          key <- peekByteOff at 0
          keyEnd <- peekByteOff at 8
          (balance, next) <- totals key keyEnd at end
          copyBytes out at addressKeySize
          pokeBE32 out addressKeySize 0
          pokeBalance balance (out `plusPtr` valueAt)
            >>= closeRecord out
            >>= nextRecord buffer
            >>= rows buffer at next
            >>= addresses buffer next end

    -- The balance of the address of this key, whose entries start at a
    -- place, and the end of its entries
    totals :: Word64 -> Word32 -> Ptr Word8 -> Ptr Word8 -> IO (BalVal, Ptr Word8)
    totals key keyEnd start end = go start 0 0 0 0 0
      where
        go :: Ptr Word8 -> Word64 -> Word64 -> Word64 -> Word64 -> Word64 -> IO (BalVal, Ptr Word8)
        go !at !before !confirmed !utxo !txs !received = do
          mine <- if at < end then sameKey at else pure False
          if not mine
            then pure (BalVal {confirmed, unconfirmed = 0, utxo, txs, received}, at)
            else do
              -- above every inverted number of 4 bytes, so never 'before'
              -- the first one
              number <- (+ 1) . fromIntegral <$> peekBE32 at 12
              amount <- peekBE64 at 16
              kind <- peekByteOff at 24 :: IO Word32
              let next = at `plusPtr` entrySize
                  seen = if number == before then txs else txs + 1
              if
                | kind == unspent -> go next number (confirmed + amount) (utxo + 1) seen (received + amount)
                | kind == spentLater -> go next number confirmed utxo seen (received + amount)
                | otherwise -> go next number confirmed utxo seen received
        sameKey at = do
          here <- peekByteOff at 0
          hereEnd <- peekByteOff at 8
          pure (here == key && hereEnd == keyEnd)

    -- Writes the rows of an address, whose entries are between two places
    rows :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    rows buffer !at !end !out
      | at >= end = pure out
      | otherwise = do
          number <- numberAt at
          let sp = spanOf bits number
          copyBytes out at addressKeySize
          pokeBE32 out addressKeySize (complement sp)
          (next, after) <- row sp at end (out `plusPtr` valueAt)
          closeRecord out after >>= nextRecord buffer >>= rows buffer next end

    -- Writes the entries of a span, and gives the end of what it read and
    -- of what it wrote
    row :: Word32 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8, Ptr Word8)
    row sp !at !end !out
      | at >= end = pure (at, out)
      | otherwise = do
          number <- numberAt at
          if spanOf bits number /= sp
            then pure (at, out)
            else do
              (entry, next) <- transaction number at end
              pokeEntry bits entry out >>= row sp next end

    -- The entries of one transaction, added up
    transaction number start end = go start 0 0
      where
        go !at !paid !spent = do
          same <- if at < end then (== number) <$> numberAt at else pure False
          if not same
            then pure (Entry {number, paid, spent}, at)
            else do
              amount <- peekBE64 at 16
              kind <- peekByteOff at 24 :: IO Word32
              let next = at `plusPtr` entrySize
              if kind == spend
                then go next paid (spent + amount)
                else go next (paid + amount) spent

    numberAt :: Ptr Word8 -> IO Word64
    numberAt at = fromIntegral . complement <$> peekBE32 at 12

-- | Writes the size of the value of the record at a place, by the place
-- where the value ends, and gives the end of the record. The value is moved
-- when its size takes more than the one byte left for it.
closeRecord :: Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
closeRecord record end = do
  when (sizeBytes > 1) $ moveBytes (record `plusPtr` (keySize + sizeBytes)) (record `plusPtr` valueAt) size
  value <- pokeVlq (record `plusPtr` keySize) (fromIntegral size)
  pure (value `plusPtr` size)
  where
    size = end `minusPtr` record - valueAt
    sizeBytes = vlqSize (fromIntegral size)
