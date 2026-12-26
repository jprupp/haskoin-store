-- |
-- Module      : Haskoin.Store.Bootstrap.Rows
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the run @addresses@, the history and the balance of each
-- address, from the address records that the scan of a bootstrap put in
-- buckets, a bucket at a time (@docs\/bootstrap.md@).
--
-- = The buckets
--
-- A bucket has the address records of an even part of the keys, in no order
-- ("Haskoin.Store.Settled.Build.ScanFiles"): one for each output that pays
-- an address, and one for each input that spends from one. The history and
-- the balance of an address are sums over its records, so a bucket is
-- complete: its task reads the one file, from start to end, and nothing at a
-- random place.
--
-- The buckets rise with the keys. So the records that the buckets give,
-- in the order of the buckets, are in the order of the run: each bucket is a
-- part of it ('addressParts'), and the parts are made and written by
-- several tasks at once (@Sediment.Build.addRunParts@), with no other file
-- and no other sort between.
--
-- = Memory
--
-- A task holds its packed bucket and the records unpacked, which are sorted
-- on their way ("Haskoin.Store.Settled.Kernel.Addresses"). Then it writes the
-- records of the run to a buffer of a few MiB, which goes to the run each time
-- that it is full. The run keeps them compressed until the part is
-- written. The part names the memory of all of it, by the true count of
-- the records of its bucket ('addressTaskBytes').
module Haskoin.Store.Bootstrap.Rows
  ( addressTaskBytes,
    largestRow,
    TakeRecords,
    addressParts,
  )
where

import Control.Exception (throwIO)
import Control.Monad (unless, when)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes, moveBytes)
import Foreign.Ptr (Ptr, castPtr, minusPtr, plusPtr)
import Foreign.Storable (peekByteOff)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Database.Records (BalVal (..), Entry (..), addressKeySize, pokeBalance, pokeEntry, spanOf)
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, peekBE64, pokeBE32)
import Haskoin.Store.Settled.Build.Packed (Form (..), addressForm)
import Haskoin.Store.Settled.Build.ScanPlan (addressRecordMemory)
import Haskoin.Store.Settled.Kernel.Addresses (padding, sortMemory, sortedBucket)
import Sediment.Build (RunPart (..))
import Sediment.Vlq (pokeVlq, vlqSize)
import System.Directory (getFileSize, removeFile)
import System.Posix.IO (OpenMode (ReadOnly))

-- | The memory, in bytes, of a bucket of so many address records until the
-- records of the run are written: what the records take
-- ('addressRecordMemory'), the buffer that those of the run are made in, and
-- what the sort takes beside the records.
addressTaskBytes ::
  -- | the bits of a span
  Int ->
  Int ->
  Int
addressTaskBytes bits count = addressRecordMemory * count + bufferBytes bits count + padding + sortMemory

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
-- of the span at most. An address record gives a row one amount at most, with
-- 11 bytes at most: 3 of an entry and 8 of the amount.
largestRow :: Int -> Int -> Int
largestRow bits count = 64 + min (19 * 2 ^ bits) (11 * count)

-- | The parts of the run @addresses@ (@Sediment.Build.addRunParts@), from
-- the buckets of the address records, each with its count of records, in the
-- order of the buckets: for each address, its balance
-- ('Haskoin.Store.Database.Records.balanceKey') and a row of each span of
-- its history, the newest entry first
-- ('Haskoin.Store.Database.Records.rowKey'), as the steps of every block
-- leave them combined. An entry is a transaction of the address: what it
-- paid to it, and what it spent of it. A part deletes its bucket.
--
-- The buckets are even parts of the keys
-- ('Haskoin.Store.Settled.Kernel.Route.routeEvenly').
addressParts ::
  -- | the bits of a span
  Int ->
  -- | the memory, in bytes, that what takes the records too needs
  Int ->
  TakeRecords ->
  [(FilePath, Int)] ->
  [RunPart]
addressParts bits taken takeRecords buckets =
  [ RunPart
      { memory = taken + addressTaskBytes bits count,
        records = addressRows bits (length buckets, bucket) path count takeRecords
      }
  | (bucket, (path, count)) <- zip [0 ..] buckets
  ]

-- | What takes the records of a bucket too, for the coins: it gives an action
-- the function that is called with the records of each block of the file,
-- before they are sorted.
type TakeRecords = ((Ptr Word8 -> Int -> IO ()) -> IO ()) -> IO ()

-- | Bytes of a key of the run @addresses@.
keySize :: Int
keySize = 16

-- | Where the value of a record of the run starts, when its size takes one
-- byte.
valueAt :: Int
valueAt = keySize + 1

-- | Bytes of an address record in memory
-- ('Haskoin.Store.Settled.Scan.BuildRecord.AddressRecord'): the key of the
-- address, the inverted number of the transaction, the amount, and the
-- position of the output, or 'spend'.
recordSize :: Int
recordSize = addressForm.recordBytes

-- | What an address record of an input has in place of the position of an
-- output.
spend :: Word32
spend = maxBound

-- | Gives an action the records of the run from a bucket file of this many
-- address records, in strings of whole records ("Sediment.RunRecord"), then
-- deletes the file. The memory of a string is used again when the action
-- returns.
addressRows ::
  Int -> (Int, Int) -> FilePath -> Int -> TakeRecords -> (ByteString -> IO ()) -> IO ()
addressRows bits part path count takeRecords give = do
  withMemory size $ \records -> do
    packedSize <- fromIntegral <$> getFileSize path
    withMemory (packedSize + padding) $ \packed -> do
      withFd path ReadOnly $ \fd -> readAt path fd 0 packed packedSize
      takeRecords $ \also -> do
        whole <- sortedBucket part (packed, packedSize) (count, records) also
        unless whole $ refuse "a bucket file does not hold the records that the scan counted"
    withMemory (bufferBytes bits count) $ \buffer ->
      addresses buffer records (records `plusPtr` size) buffer >>= full buffer
  removeFile path
  where
    size = recordSize * count

    -- Gives the records of the buffer, which end at a place
    full :: Ptr Word8 -> Ptr Word8 -> IO ()
    full buffer end = when (end > buffer) $ unsafePackCStringLen (castPtr buffer, end `minusPtr` buffer) >>= give

    -- Where the next record goes, after one that ended at a place: there, or
    -- at the start of the buffer, once it is filled and its records are given
    nextRecord :: Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    nextRecord buffer end
      | end `minusPtr` buffer < bufferFilled = pure end
      | otherwise = buffer <$ full buffer end

    refuse :: String -> IO a
    refuse = throwIO . FileError path

    -- Writes the records of the addresses whose address records are from a place
    -- to the end, and gives the end of the records in the buffer
    addresses :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    addresses buffer !at !end !out
      | at >= end = pure out
      | otherwise = do
          key <- peekByteOff at 0
          keyEnd <- peekByteOff at 8
          Totals balance next <- totals key keyEnd at end
          copyBytes out at addressKeySize
          pokeBE32 out addressKeySize 0
          pokeBalance balance (out `plusPtr` valueAt)
            >>= closeRecord out
            >>= nextRecord buffer
            >>= rows buffer at next
            >>= addresses buffer next end

    -- The balance of the address of this key, whose address records start at
    -- a place, and the end of them. The newest is first, so the amount is
    -- below zero, around the end of the numbers, until the outputs are added
    totals :: Word64 -> Word32 -> Ptr Word8 -> Ptr Word8 -> IO Totals
    totals key keyEnd start end = go start 0 0 0 0 0
      where
        go :: Ptr Word8 -> Word64 -> Word64 -> Word64 -> Word64 -> Word64 -> IO Totals
        go !at !before !confirmed !utxo !txs !received = do
          mine <- if at < end then sameKey at else pure False
          if not mine
            then pure (Totals BalVal {confirmed, unconfirmed = 0, utxo, txs, received} at)
            else do
              -- above every inverted number of 4 bytes, so never 'before'
              -- the first one
              number <- (+ 1) . fromIntegral <$> peekBE32 at 12
              amount <- peekBE64 at 16
              kind <- peekBE32 at 24
              let next = at `plusPtr` recordSize
                  seen = if number == before then txs else txs + 1
              if kind == spend
                then go next number (confirmed - amount) (utxo - 1) seen received
                else go next number (confirmed + amount) (utxo + 1) seen (received + amount)
        sameKey at = do
          here <- peekByteOff at 0
          hereEnd <- peekByteOff at 8
          pure (here == key && hereEnd == keyEnd)

    -- Writes the rows of an address, whose address records are between two places
    rows :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    rows buffer !at !end !out
      | at >= end = pure out
      | otherwise = do
          number <- numberAt at
          let sp = spanOf bits number
          copyBytes out at addressKeySize
          pokeBE32 out addressKeySize (complement sp)
          Row next after <- row sp at end (out `plusPtr` valueAt)
          closeRecord out after >>= nextRecord buffer >>= rows buffer next end

    -- Writes the entries of a span: one for each transaction, of all its
    -- address records, which are together
    row :: Word32 -> Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO Row
    row sp start end = \out -> numberAt start >>= \number -> go start number 0 0 out
      where
        go :: Ptr Word8 -> Word64 -> Word64 -> Word64 -> Ptr Word8 -> IO Row
        go !at !number !paid !spent !out
          | at >= end = Row at <$> pokeEntry bits Entry {number, paid, spent} out
          | otherwise = do
              here <- numberAt at
              if here == number
                then do
                  amount <- peekBE64 at 16
                  kind <- peekBE32 at 24
                  let next = at `plusPtr` recordSize
                  if kind == spend
                    then go next number paid (spent + amount) out
                    else go next number (paid + amount) spent out
                else do
                  after <- pokeEntry bits Entry {number, paid, spent} out
                  if spanOf bits here == sp then go at here 0 0 after else pure (Row at after)

    numberAt :: Ptr Word8 -> IO Word64
    numberAt at = fromIntegral . complement <$> peekBE32 at 12

-- | The balance of an address, and the end of its address records.
data Totals = Totals !BalVal !(Ptr Word8)

-- | The end of the address records of a row, and the end of its entries.
data Row = Row !(Ptr Word8) !(Ptr Word8)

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
