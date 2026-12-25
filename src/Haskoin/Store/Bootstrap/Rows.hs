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
-- the rows need of its output, the fee of its spender too, so a bucket is
-- complete: its task reads the one file, from start to end, and nothing
-- at a random place.
--
-- The buckets rise with the keys. So the records that the tasks make,
-- taken in the order of the buckets, are in the order of the run, and go
-- to it with no other file and no other sort between.
--
-- = Memory
--
-- A task reads its bucket, makes the entries of the history from it in the
-- same memory, sorts them, and writes the records of the run to a buffer,
-- which waits for the records of the buckets before it. It takes its
-- memory from what the tasks share, by the true size of its bucket
-- ('addressTaskBytes'), and keeps what its buffer holds until the run has
-- it.
module Haskoin.Store.Bootstrap.Rows
  ( -- * The spread
    spreadFile,

    -- * The records
    addressBucketsFor,
    addressBucketBytes,
    addressTaskBytes,
    addressRecordsOf,
  )
where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Exception (bracketOnError, throwIO)
import Control.Monad (forM_, unless, when)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.ForeignPtr (ForeignPtr, finalizeForeignPtr, newForeignPtr, withForeignPtr)
import Foreign.Marshal.Alloc (finalizerFree, free, mallocBytes, reallocBytes)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, minusPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Spread (Spread (..), addressRecordSize, fundingSize, spreadFundings)
import Haskoin.Store.Database.Records (BalVal (..), addressKeySize, entryOf, pokeBalance, pokeEntry, spanOf)
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, peekBE64, pokeBE32)
import Haskoin.Store.Settled.Build.ScanFiles (LargeFees, feeFrom)
import Haskoin.Store.Settled.Build.Tasks (giveRoom, inOrder, newRoom, takeRoom)
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import System.Directory (doesFileExist, getFileSize, removeFile)
import System.IO (Handle, hPutBuf)
import System.Posix.IO (OpenMode (ReadOnly))

-- | Spreads the fundings of a file of the scan into the buckets of the
-- addresses, and deletes the file: the spread is told the part of the
-- join that the outputs of the file are in. Each bucket is a handle with
-- a lock, which the tasks of other files share.
spreadFile :: Spread -> [MVar Handle] -> FilePath -> IO ()
spreadFile spread buckets path = do
  size <- fromIntegral <$> getFileSize path
  let count = size `div` fundingSize
  unless (size `mod` fundingSize == 0) $
    throwIO (FileError path "a file of fundings does not hold whole records")
  withMemory (count * addressRecordSize) $ \out -> do
    counts <- withMemory size $ \fundings -> do
      withFd path ReadOnly $ \fd -> readAt path fd 0 fundings size
      spreadFundings spread fundings count out
    let starts = VS.prescanl' (+) 0 counts
    forM_ (zip3 buckets (VS.toList starts) (VS.toList counts)) $ \(bucket, start, n) ->
      unless (n == 0) . withMVar bucket $ \h ->
        hPutBuf h (out `plusPtr` (start * addressRecordSize)) (n * addressRecordSize)
  removeFile path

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
-- this size: two entries for each of its records, the records of the run
-- at their most (@recordsBound@), and 1 MiB for the spare of the sort.
addressTaskBytes :: Int -> Int
addressTaskBytes bucket = (2 * entrySize + recordsBound) * (bucket `div` addressRecordSize) + 1024 * 1024

-- | The most bytes that an address record gives the buffer of a task: a
-- row of its own for the transaction that pays, and for the one that
-- spends, and a balance of its own. Each of the three has 20 bytes before
-- its value ('valueAt'); the entries are of 11 and 20 bytes, and the five
-- numbers of the balance of 10, 1, 5, 5 and 10.
recordsBound :: Int
recordsBound = (20 + 11) + (20 + 20) + (20 + 31)

-- | Gives an action the records of the run @addresses@, in the order of
-- the run, from the buckets of the address records of the spread, in the
-- order of the buckets: for each address, its balance
-- ('Haskoin.Store.Database.Records.balanceKey') and a row of each span of
-- its history, the newest entry first
-- ('Haskoin.Store.Database.Records.rowKey'), as the steps of every block
-- leave them combined. An entry is a transaction of the address: what it
-- paid to it, and what it spent of it, with its fee. Deletes the buckets.
--
-- A bucket is a task, on so many threads. The tasks take their memory in
-- the order of the buckets ('addressTaskBytes'), and one that needs more
-- than all of it runs alone.
addressRecordsOf ::
  -- | the threads
  Int ->
  -- | the memory of the tasks, in bytes
  Int ->
  -- | the fees that 4 bytes do not hold
  LargeFees ->
  -- | the bits of a span
  Int ->
  [FilePath] ->
  -- | called by one thread, with a key and its value
  (ByteString -> ByteString -> IO ()) ->
  IO ()
addressRecordsOf threads memory large bits buckets put = do
  room <- newRoom shared
  sizes <- mapM sizeOf buckets
  let share = min shared . addressTaskBytes
      -- a task gives back what its buffer does not hold as soon as it ends
      make (bucket, size) = do
        records <- addressRows bucket large bits size
        let held = min (share size) records.size
        giveRoom room (share size - held)
        pure (records, held)
      use (records, held) = do
        eachRecord records put
        finalizeForeignPtr records.bytes
        giveRoom room held
  inOrder threads (zip buckets sizes) (takeRoom room . share . snd) make use
  where
    shared = max 1 memory
    -- a bucket that is not there has no records
    sizeOf bucket =
      doesFileExist bucket >>= \case
        True -> fromIntegral <$> getFileSize bucket
        False -> pure 0

-- | Records of a run, one after the other: the key of 16 bytes, the size
-- of the value in 4, as the machine has it, and the value.
data Records = Records
  { bytes :: !(ForeignPtr Word8),
    size :: !Int
  }

-- | Bytes of a key of the run @addresses@.
keySize :: Int
keySize = 16

-- | Where the value of a record of t'Records' starts.
valueAt :: Int
valueAt = keySize + 4

-- | Gives an action each record. The key is a copy, which the run keeps
-- until the next one; the value is not, and the run must have written it
-- when the action ends.
eachRecord :: Records -> (ByteString -> ByteString -> IO ()) -> IO ()
eachRecord records put = withForeignPtr records.bytes (go 0)
  where
    go at from
      | at >= records.size = pure ()
      | otherwise = do
          let record = from `plusPtr` at :: Ptr Word8
          size <- fromIntegral <$> (peekByteOff record keySize :: IO Word32)
          key <- B.packCStringLen (castPtr record, keySize)
          value <- unsafePackCStringLen (castPtr (record `plusPtr` valueAt), size)
          put key value
          go (at + valueAt + size) from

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
-- | 24   | 4    | for a spend, the fee as the address record has it   |
-- +------+------+-----------------------------------------------------+
-- | 28   | 4    | what the entry is: 'unspent', 'spentLater', 'spend' |
-- +------+------+-----------------------------------------------------+
entrySize :: Int
entrySize = 32

-- | The kinds of an entry: an output paid to the address, that nothing
-- spends or that a transaction spends, and a spend of an output of it.
unspent, spentLater, spend :: Word32
unspent = 0
spentLater = 1
spend = 2

-- | The records of the run from a bucket file of this many bytes, which is
-- deleted.
addressRows :: FilePath -> LargeFees -> Int -> Int -> IO Records
addressRows path large bits size = do
  unless (size `mod` addressRecordSize == 0) $ refuse "a bucket file does not hold whole records"
  withMemory (2 * entrySize * count) $ \entries -> do
    -- The records are in the second half, and the entries of each go before
    -- the first byte of the next record
    let records = entries `plusPtr` ((2 * entrySize - addressRecordSize) * count)
    when (size > 0) . withFd path ReadOnly $ \fd -> readAt path fd 0 records size
    end <- fill records entries 0
    sortBuffer (Layout entrySize 0 keySize) entries (end `minusPtr` entries) >>= either (refuse . show) pure
    given <- bracketOnError (mallocBytes (max 1 (recordsBound * count))) free $ \out -> do
      written <- (`minusPtr` out) <$> addresses entries end out
      -- only the bytes that are used stay taken
      kept <- reallocBytes out (max 1 written)
      pure (kept, written)
    bytes <- newForeignPtr finalizerFree (fst given)
    when (size > 0) $ removeFile path
    pure Records {bytes, size = snd given}
  where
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
          fee <- peekByteOff record 28 :: IO Word32
          let entry at number paid kind = do
                pokeByteOff at 0 key
                pokeByteOff at 8 keyEnd
                pokeBE32 at 12 (complement number)
                pokeByteOff at 16 amount
                pokeByteOff at 24 (paid :: Word32)
                pokeByteOff at 28 (kind :: Word32)
          if spender == noSpender
            then entry to payer 0 unspent >> fill records (to `plusPtr` entrySize) (i + 1)
            else do
              entry to payer 0 spentLater
              entry (to `plusPtr` entrySize) spender fee spend
              fill records (to `plusPtr` (2 * entrySize)) (i + 1)

    -- Writes the records of the addresses whose entries are from a place
    -- to the end, and gives the end of the records
    addresses :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    addresses !at !end !out
      | at >= end = pure out
      | otherwise = do
          key <- peekByteOff at 0
          keyEnd <- peekByteOff at 8
          (balance, next) <- totals key keyEnd at end
          copyBytes out at addressKeySize
          pokeBE32 out addressKeySize 0
          afterBalance <- pokeBalance balance (out `plusPtr` valueAt)
          closeRecord out afterBalance
          rows at next afterBalance >>= addresses next end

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
              kind <- peekByteOff at 28 :: IO Word32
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
    rows :: Ptr Word8 -> Ptr Word8 -> Ptr Word8 -> IO (Ptr Word8)
    rows !at !end !out
      | at >= end = pure out
      | otherwise = do
          number <- numberAt at
          let sp = spanOf bits number
          copyBytes out at addressKeySize
          pokeBE32 out addressKeySize (complement sp)
          (next, after) <- row sp at end (out `plusPtr` valueAt)
          closeRecord out after
          rows next end after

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
    transaction number start end = go start 0 0 Nothing
      where
        go !at !paid !spent !record = do
          same <- if at < end then (== number) <$> numberAt at else pure False
          if not same
            then do
              fee <- if spent > 0 then maybe (pure 0) (feeOf number) record else pure 0
              pure (entryOf number paid spent fee, at)
            else do
              amount <- peekBE64 at 16
              kind <- peekByteOff at 28 :: IO Word32
              let next = at `plusPtr` entrySize
              if kind == spend
                then peekByteOff at 24 >>= go next paid (spent + amount) . Just
                else go next (paid + amount) spent record

    numberAt :: Ptr Word8 -> IO Word64
    numberAt at = fromIntegral . complement <$> peekBE32 at 12

    feeOf number record =
      maybe
        (refuse ("the fee of transaction " <> show number <> " is not in the file of the large fees"))
        pure
        (feeFrom large (fromIntegral number) record)

-- | Writes the size of the value of the record at a place, by the place
-- where the value ends.
closeRecord :: Ptr Word8 -> Ptr Word8 -> IO ()
closeRecord record end = pokeByteOff record keySize (fromIntegral (end `minusPtr` record - valueAt) :: Word32)
