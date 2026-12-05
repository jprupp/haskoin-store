{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Address.Pack
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the base address file, written into memory from the
-- sorted records of a bucket: what step 4 of the first build runs for
-- each bucket.
--
-- == The problem
--
-- "Haskoin.Store.Settled.Files.Address.Build" says what the record of an
-- address is, from its funding records and its history records. It
-- makes a string of bytes for the records of each address, vectors for
-- its outputs and its history, and a builder for each field. Mainnet
-- has 7.3 billion records in its buckets, and the encoding must stay in
-- Haskell: no kernel in C knows a format of the index. So the same
-- record is written here with no value for an address, a record or a
-- number.
--
-- == The design
--
-- 'packBucket' reads the two sorted arrays of a bucket where they are,
-- and writes the address records one after the other into a buffer of
-- the caller. All of it is loops over memory: a number is read from its
-- bytes and written as bytes, and the state of a loop is a few numbers
-- of the machine.
--
-- Each number that an action gives, and each one that a @let@ binds,
-- is strict here, with a @!@. The compiler does not see that a number
-- is used when an action stands between its binding and its use,
-- because the action can stop the program. It then makes a value of
-- the heap for the number: 330 bytes for each address before the
-- marks, and a pause of all the threads of the build each time 4 MB
-- of such values are made. With the marks the loops allocate nothing.
--
-- A record has sizes and counts before the lists that they count. So
-- an address is read twice. A first pass sums its funding records and
-- counts its transactions. The second writes: the key, the counts, the
-- unspent outputs, then the history, block by block, and the size of
-- each block in the table of the blocks, whose place is known from the
-- count. The size of the whole record is written last, in the byte
-- that was left for it: a record of 128 bytes or more, which needs more
-- than that byte, is moved to make room.
--
-- An output is unspent when its funding record is marked
-- ('Haskoin.Store.Settled.Files.Address.Build.unspentMark'): the caller marks
-- the records before it sorts them ("Haskoin.Store.Settled.Kernel.Mark").
--
-- == A buffer that is full
--
-- The size of the records of a bucket is known only when they are
-- written. 'packBucket' writes the record of an address only when the
-- most bytes that it can take ('recordBound') fit in what is left of
-- the buffer. When they do not, it stops, and its t'Packed' says how
-- far it is: the caller gives a larger buffer, with the bytes that
-- were written, and calls again from there. The router kernel stops at
-- a full buffer in the same way.
--
-- == What is checked
--
-- The arrays come from the sort kernel, and a wrong order would give a
-- wrong record, or more bytes than the bound. So each address is
-- checked as it is read: the keys rise, the funding records of an
-- address rise by transaction and position, its history records do not
-- fall, and every history record has the key of a funding record. The
-- first record that is wrong ends the bucket with an error.
--
-- A test compares the bytes with those of
-- 'Haskoin.Store.Settled.Files.Address.Build.bucketRecords' on buckets drawn
-- at random.
--
-- == The keys of the exact path
--
-- The pass that sums the funding records of an address also compares
-- the rest of the hash of their scripts, after the key: two rests are two
-- scripts that share the key. It looks for the transactions that share
-- their id with another too, which the caller gives: few chains have
-- any. The key of either case goes to the list of t'Packed', for the
-- manifest ("Haskoin.Store.Settled.Files.Manifest", "The keys of the
-- exact path").
--
-- == Speed
--
-- One bucket of mainnet on one thread, 8.2 million funding records
-- and 7.9 million history records of 3.6 million addresses: 0.26
-- seconds, which is 16 nanoseconds for a record that is read and 72
-- for an address, and 0.43 GB of address records a second. The sort
-- kernel takes 0.73 seconds for the same bucket, and the mark kernel
-- 0.06. For the whole chain the encoding is 131 seconds summed over
-- the threads of 4 cores, 18% of their time, where the sort is 49%: it
-- does not limit the step, and it stays in Haskell.
module Haskoin.Store.Settled.Files.Address.Pack
  ( Bucket (..),
    Packed (..),
    nothingPacked,
    packBucket,
    recordBound,

    -- * A whole bucket
    packWhole,
    packedRecords,
    packedWith,
  )
where

import Control.Exception (onException)
import Control.Monad (when)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackMallocCStringLen, unsafeUseAsCStringLen)
import Data.Word (Word16, Word32, Word64, Word8, byteSwap16, byteSwap32, byteSwap64)
import Foreign.Marshal.Alloc (allocaBytes, free, mallocBytes, reallocBytes)
import Foreign.Marshal.Utils (copyBytes, moveBytes)
import Foreign.Ptr (Ptr, castPtr, minusPtr, plusPtr)
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Foreign.Storable (Storable, peekByteOff, peekElemOff, pokeByteOff, pokeElemOff)
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)
import Haskoin.Store.Settled.Files.Address.Build (fundingSize, historySize, unspentMark)
import Haskoin.Store.Settled.Files.Address.Record (directoryEntrySize, historyBlockCount, historyBlockLength, maxStartSize, outputSize)
import Haskoin.Store.Settled.Files.Vlq (pokeVlq, vlqSize)
import Haskoin.Store.Settled.Scan.AddressKey (addressKeySize)
import System.IO.Unsafe (unsafePerformIO)

-- | The sorted records of a bucket, in memory that the collector does
-- not move: the funding records by their first 20 bytes, with the mark
-- of each unspent output, and the history records by their 16 bytes.
data Bucket = Bucket
  { fundings :: !(Ptr Word8),
    -- | the count of the funding records
    fundingCount :: !Int,
    histories :: !(Ptr Word8),
    -- | the count of the history records
    historyCount :: !Int,
    -- | the numbers of the transactions of the chain that share their id
    -- with another: their addresses take the exact path
    twins :: !IntSet
  }
  deriving (Eq, Show)

-- | How far the records of a bucket are written, and what they hold so
-- far.
data Packed = Packed
  { -- | the funding records that are in a record
    fundingsDone :: !Int,
    -- | the history records that are in a record
    historiesDone :: !Int,
    -- | the bytes of the records, from the start of the buffer
    bytes :: !Int,
    -- | the records, which is the count of the address keys
    addresses :: !Int,
    -- | the transactions of all the histories
    transactions :: !Int,
    -- | the unspent outputs of all the records
    unspent :: !Int,
    -- | the sum of what the addresses received, in satoshis
    received :: !Word64,
    -- | the sum of the balances, in satoshis
    balance :: !Word64,
    -- | The address keys of the records, last first, that two scripts
    -- share, or that hold a transaction that shares its id with another:
    -- see the head of the module.
    exactKeys :: ![ByteString]
  }
  deriving (Eq, Show)

-- | Nothing is written yet: what the first call for a bucket takes.
nothingPacked :: Packed
nothingPacked = Packed 0 0 0 0 0 0 0 0 []

-- | The most bytes of the record of an address with this many
-- transactions and unspent outputs: the start, 16 bytes for each
-- output, 6 for each block of the history, and 5 for each transaction,
-- which is the most of a difference, and more than the 4 bytes of the
-- first number of a block.
recordBound :: Int -> Int -> Int
recordBound txCount unspentCount =
  maxStartSize + outputSize * unspentCount + directoryEntrySize * historyBlockCount txCount + 5 * txCount

-- | Writes the records of the addresses of a bucket into a buffer of
-- this many bytes, from where an earlier call stopped: the bytes of
-- that call are at the start of the buffer.
--
-- Gives how far it came. It stops before an address whose record may
-- not fit: the bucket is done when the count of the funding records
-- that are in a record is the count of the bucket. An error is the
-- first record that is not what a sorted bucket holds: see the head of
-- the module.
packBucket :: Bucket -> Ptr Word8 -> Int -> Packed -> IO (Either String Packed)
packBucket bucket buffer capacity from =
  -- The sums of the funding records of an address: what it received,
  -- its balance and the count of its unspent outputs
  allocaBytes 24 $ \sums ->
    let go !fundingAt !historyAt !bytes !addresses !transactions !unspent !received !balance exact
          | fundingAt >= bucket.fundingCount =
              pure $
                if historyAt < bucket.historyCount
                  then Left orphan
                  else Right (Packed fundingAt historyAt bytes addresses transactions unspent received balance exact)
          | otherwise = do
              !keyStart <- keyStartAt bucket.fundings (fundingSize * fundingAt)
              !keyEnd <- keyEndAt bucket.fundings (fundingSize * fundingAt)
              !fundingEnd <- runEnd bucket.fundings fundingSize bucket.fundingCount keyStart keyEnd (fundingAt + 1)
              !keysRise <- if fundingEnd < bucket.fundingCount then (== GT) <$> compareKey bucket.fundings (fundingSize * fundingEnd) keyStart keyEnd else pure True
              !historyOrder <- if historyAt < bucket.historyCount then compareKey bucket.histories (historySize * historyAt) keyStart keyEnd else pure GT
              !historyEnd <- if historyOrder == EQ then runEnd bucket.histories historySize bucket.historyCount keyStart keyEnd (historyAt + 1) else pure historyAt
              !fundingsRise <- sumFundings bucket.fundings fundingAt fundingEnd sums
              !historiesRise <- txsRise bucket.histories historyAt historyEnd
              let sorted = keysRise && fundingsRise && historiesRise
                  stopped = Packed fundingAt historyAt bytes addresses transactions unspent received balance exact
              case () of
                _ | historyOrder == LT -> pure (Left orphan)
                _ | not sorted -> pure (Left "the records of a bucket are not sorted")
                _ -> do
                  !paid <- peekElemOff sums 0
                  !held <- peekElemOff sums 1
                  !outputs <- fromIntegral <$> peekElemOff sums 2
                  !txCount <- countTxs bucket.fundings fundingAt fundingEnd bucket.histories historyAt historyEnd
                  if bytes + recordBound txCount outputs > capacity
                    then pure (Right stopped)
                    else do
                      let address = Address bucket.fundings fundingAt fundingEnd bucket.histories historyAt historyEnd
                      !end <- writeRecord address txCount outputs paid held (buffer `plusPtr` bytes)
                      !twoScripts <- restsDiffer bucket.fundings fundingAt fundingEnd
                      !twin <-
                        if IntSet.null bucket.twins
                          then pure False
                          else (||) <$> holdsAny bucket.twins bucket.fundings fundingSize fundingAt fundingEnd
                                <*> holdsAny bucket.twins bucket.histories historySize historyAt historyEnd
                      !exact' <-
                        if twoScripts || twin
                          then
                            (: exact)
                              <$> BS.packCStringLen
                                (castPtr (bucket.fundings `plusPtr` (fundingSize * fundingAt)), addressKeySize)
                          else pure exact
                      go
                        fundingEnd
                        historyEnd
                        (end `minusPtr` buffer)
                        (addresses + 1)
                        (transactions + txCount)
                        (unspent + outputs)
                        (received + paid)
                        (balance + held)
                        exact'
     in go
          from.fundingsDone
          from.historiesDone
          from.bytes
          from.addresses
          from.transactions
          from.unspent
          from.received
          from.balance
          from.exactKeys
  where
    orphan = "a history record of a bucket has a key without a funding record"

-- | Writes the records of all the addresses of a bucket into a buffer
-- of the C heap, which starts with room for this many bytes. Each time
-- 'packBucket' stops at an address that may not fit, the action gives
-- the room of a larger buffer, from the room that the buffer has and
-- how far the records are written: it must give more, and it is where
-- a caller that counts its memory takes the difference.
--
-- Gives the buffer, which the caller frees, and what it holds. Nothing
-- is left to free after an error.
--
-- The buffer grows where it is when the C library can do that, and is
-- copied when not: a first room that is too small costs time, never a
-- wrong record.
packWhole :: Bucket -> Int -> (Int -> Packed -> IO Int) -> IO (Either String (Ptr Word8, Packed))
packWhole bucket room larger = mallocBytes first >>= \buffer -> go buffer first nothingPacked
  where
    first = max 1 room
    go buffer capacity from =
      (packBucket bucket buffer capacity from `onException` free buffer) >>= \case
        Left refused -> Left refused <$ free buffer
        Right packed
          | packed.fundingsDone >= bucket.fundingCount -> pure (Right (buffer, packed))
          | otherwise -> do
              grown <- max (capacity + 1) <$> larger capacity packed `onException` free buffer
              moved <- reallocBytes buffer grown `onException` free buffer
              go moved grown packed

-- | The bytes of the records of the addresses of a bucket, from its
-- sorted funding records, with their marks, and its sorted history
-- records, and what the records hold: 'packWhole' on strings, for tests
-- and small buckets. Bytes after the last whole record of a string are
-- not a record.
packedRecords :: ByteString -> ByteString -> Either String (ByteString, Packed)
packedRecords = packedWith IntSet.empty

-- | 'packedRecords' with the numbers of the transactions that share their
-- id with another.
packedWith :: IntSet -> ByteString -> ByteString -> Either String (ByteString, Packed)
packedWith twins fundings histories = unsafePerformIO $
  unsafeUseAsCStringLen fundings $ \(fundingsAt, fundingBytes) ->
    unsafeUseAsCStringLen histories $ \(historiesAt, historyBytes) -> do
      let bucket =
            Bucket
              (castPtr fundingsAt)
              (fundingBytes `div` fundingSize)
              (castPtr historiesAt)
              (historyBytes `div` historySize)
              twins
      -- A small first room, so that the buffer grows on the way
      packWhole bucket 64 (\room _ -> pure (2 * room)) >>= \case
        Left refused -> pure (Left refused)
        Right (buffer, packed) -> do
          -- A copy of its exact size: the buffer has room that is not used
          records <- BS.copy <$> unsafePackMallocCStringLen (castPtr buffer, packed.bytes)
          pure (Right (records, packed))

-- | The records of one address in the arrays of its bucket: the funding
-- records from a rank to before another, and the history records.
data Address = Address
  { fundings :: !(Ptr Word8),
    fundingAt :: !Int,
    fundingEnd :: !Int,
    histories :: !(Ptr Word8),
    historyAt :: !Int,
    historyEnd :: !Int
  }

-- | A number of 2, 4 or 8 bytes with its most significant byte first,
-- from the number that the processor reads at its place.
fromBig16 :: Word16 -> Word16
fromBig16 = case targetByteOrder of
  LittleEndian -> byteSwap16
  BigEndian -> id

fromBig32 :: Word32 -> Word32
fromBig32 = case targetByteOrder of
  LittleEndian -> byteSwap32
  BigEndian -> id

fromBig64 :: Word64 -> Word64
fromBig64 = case targetByteOrder of
  LittleEndian -> byteSwap64
  BigEndian -> id

-- | The first 8 bytes of the address key of the record at an offset of
-- an array, as a number that orders as the bytes do.
keyStartAt :: Ptr Word8 -> Int -> IO Word64
keyStartAt records at = fromBig64 <$> peekByteOff records at

-- | The last 4 bytes of the address key of the record at an offset.
keyEndAt :: Ptr Word8 -> Int -> IO Word32
keyEndAt records at = fromBig32 <$> peekByteOff records (at + 8)

-- | The order of the address key of the record at an offset, and of a
-- key that is given by its two parts.
compareKey :: Ptr Word8 -> Int -> Word64 -> Word32 -> IO Ordering
compareKey records at keyStart keyEnd = do
  !start <- keyStartAt records at
  !end <- keyEndAt records at
  pure (compare start keyStart <> compare end keyEnd)

-- | The transaction number of the record at a rank of an array of
-- records of a size: both kinds of record have it after the key.
txAt :: Ptr Word8 -> Int -> Int -> IO Int
txAt records size rank = fromIntegral . fromBig32 <$> peekByteOff records (size * rank + addressKeySize)

-- | The rank after the last record of a run of records with one key,
-- from a rank of an array of this count of records of a size.
runEnd :: Ptr Word8 -> Int -> Int -> Word64 -> Word32 -> Int -> IO Int
runEnd records size count keyStart keyEnd = go
  where
    go :: Int -> IO Int
    go !rank
      | rank >= count = pure rank
      | otherwise = do
          !start <- keyStartAt records (size * rank)
          !end <- keyEndAt records (size * rank)
          if start == keyStart && end == keyEnd then go (rank + 1) else pure rank

-- | Sums the funding records of an address into three numbers: what
-- they pay, what those with a mark pay, and the count of those with a
-- mark. Gives whether the records rise by transaction and position.
sumFundings :: Ptr Word8 -> Int -> Int -> Ptr Word64 -> IO Bool
sumFundings fundings from to sums = go from 0 0 0 0 True
  where
    go :: Int -> Word64 -> Word64 -> Word64 -> Word64 -> Bool -> IO Bool
    go !rank !paid !held !outputs !before !rising
      | rank >= to = do
          pokeElemOff sums 0 paid
          pokeElemOff sums 1 held
          pokeElemOff sums 2 outputs
          pure rising
      | otherwise = do
          -- The transaction and the position, as one number that orders
          -- as the two do
          !place <- fromBig64 <$> peekByteOff fundings (fundingSize * rank + addressKeySize)
          !marked <- fromBig64 <$> peekByteOff fundings (fundingSize * rank + amountAt)
          let amount = marked .&. (unspentMark - 1)
              rises = rising && (rank == from || place > before)
          if marked >= unspentMark
            then go (rank + 1) (paid + amount) (held + amount) (outputs + 1) place rises
            else go (rank + 1) (paid + amount) held outputs place rises

-- | Where the amount is in a funding record.
amountAt :: Int
amountAt = 20

-- | Where the rest of the hash of the script is in a funding record, and
-- its bytes: 'Haskoin.Store.Settled.Scan.BuildRecord.digestRestSize'.
restAt :: Int
restAt = 28

-- | Whether funding records, from a rank to before another, have more
-- than one rest of the hash of their script: two scripts share their key.
-- The rest is 20 bytes, read as two numbers of 8 bytes and one of 4.
restsDiffer :: Ptr Word8 -> Int -> Int -> IO Bool
restsDiffer fundings from to = do
  !a <- part from 0 :: IO Word64
  !b <- part from 8 :: IO Word64
  !c <- part from 16 :: IO Word32
  let go :: Int -> IO Bool
      go !rank
        | rank >= to = pure False
        | otherwise = do
            !a' <- part rank 0
            !b' <- part rank 8
            !c' <- part rank 16
            if a' == a && b' == b && c' == c then go (rank + 1) else pure True
  go (from + 1)
  where
    part :: (Storable n) => Int -> Int -> IO n
    part rank offset = peekByteOff fundings (fundingSize * rank + restAt + offset)

-- | Whether records of a size, from a rank to before another, have the
-- transaction number of one of a set.
holdsAny :: IntSet -> Ptr Word8 -> Int -> Int -> Int -> IO Bool
holdsAny numbers records size from to = go from
  where
    go :: Int -> IO Bool
    go !rank
      | rank >= to = pure False
      | otherwise = do
          !tx <- txAt records size rank
          if tx `IntSet.member` numbers then pure True else go (rank + 1)

-- | Whether the transaction numbers of history records, from a rank to
-- before another, do not fall.
txsRise :: Ptr Word8 -> Int -> Int -> IO Bool
txsRise histories from to = go from 0
  where
    go :: Int -> Int -> IO Bool
    go !rank !before
      | rank >= to = pure True
      | otherwise = do
          !tx <- txAt histories historySize rank
          if tx >= before then go (rank + 1) tx else pure False

-- | The rank of the first record, from a rank to before another, whose
-- transaction is not this one.
skipTx :: Ptr Word8 -> Int -> Int -> Int -> Int -> IO Int
skipTx records size to tx = go
  where
    go :: Int -> IO Int
    go !rank
      | rank >= to = pure rank
      | otherwise = txAt records size rank >>= \found -> if found == tx then go (rank + 1) else pure rank

-- | The rank of the first record of the run of records with this
-- transaction that ends at a rank, which is not below another.
runStart :: Ptr Word8 -> Int -> Int -> Int -> Int -> IO Int
runStart records size from tx = go
  where
    go :: Int -> IO Int
    go !rank
      | rank <= from = pure from
      | otherwise = txAt records size (rank - 1) >>= \found -> if found == tx then go (rank - 1) else pure rank

-- | The count of the transactions of an address, each once: its
-- funding records, from a rank to before another, and its history
-- records rise, and both are walked at once.
--
-- Each case of the loop reads its numbers with no choice between two
-- actions: a choice that gives a number makes a value for it, and this
-- loop runs for each of the 6 billion transactions of the histories.
countTxs :: Ptr Word8 -> Int -> Int -> Ptr Word8 -> Int -> Int -> IO Int
countTxs fundings fundingAt fundingEnd histories historyAt historyEnd = go fundingAt historyAt 0
  where
    go :: Int -> Int -> Int -> IO Int
    go !funding !history !count
      | funding >= fundingEnd && history >= historyEnd = pure count
      | history >= historyEnd = do
          !tx <- txAt fundings fundingSize funding
          !next <- skipTx fundings fundingSize fundingEnd tx funding
          go next history (count + 1)
      | funding >= fundingEnd = do
          !tx <- txAt histories historySize history
          !next <- skipTx histories historySize historyEnd tx history
          go funding next (count + 1)
      | otherwise = do
          !funded <- txAt fundings fundingSize funding
          !spent <- txAt histories historySize history
          let !tx = min funded spent
          !nextFunding <- skipTx fundings fundingSize fundingEnd tx funding
          !nextHistory <- skipTx histories historySize historyEnd tx history
          go nextFunding nextHistory (count + 1)

-- | Writes the record of an address at a place, which has room for
-- 'recordBound' bytes, and gives the place after it. The arguments
-- after the address are the count of its transactions, the count of its
-- unspent outputs, what it received and its balance.
writeRecord :: Address -> Int -> Int -> Word64 -> Word64 -> Ptr Word8 -> IO (Ptr Word8)
writeRecord address txCount outputs paid held record = do
  copyBytes record (address.fundings `plusPtr` (fundingSize * address.fundingAt)) addressKeySize
  -- One byte is left for the size of what follows it: enough for most
  -- records
  let !body = record `plusPtr` (addressKeySize + 1)
  !afterCounts <- pokeVlq body (fromIntegral txCount) >>= (`pokeVlq` fromIntegral outputs) >>= (`pokeVlq` paid)
  -- The places after the balance and after the outputs are sums, and
  -- not what the two writes give: a place that comes out of a choice
  -- between two actions is a value of the heap for each address
  let !afterStart = afterCounts `plusPtr` (if outputs > 0 then vlqSize held else 0)
      !directory = afterStart `plusPtr` (outputSize * outputs)
  when (outputs > 0) $ do
    _ <- pokeVlq afterCounts held
    _ <- writeUnspent address (address.fundingEnd - 1) afterStart
    pure ()
  let !blocks = historyBlockCount txCount
      -- A history of one block has no table of its blocks
      !listed = blocks > 1
      !history = if listed then directory `plusPtr` (directoryEntrySize * blocks) else directory
      !newestBlock = (txCount - 1) `mod` historyBlockLength + 1
  !end <- writeHistory address listed (address.fundingEnd - 1) (address.historyEnd - 1) directory history newestBlock 0 history
  let !size = end `minusPtr` body
      !extra = vlqSize (fromIntegral size) - 1
  when (extra > 0) (moveBytes (body `plusPtr` extra) body size)
  _ <- pokeVlq (record `plusPtr` addressKeySize) (fromIntegral size)
  pure (end `plusPtr` extra)

-- | Writes the unspent outputs of an address at a place, newest
-- transaction first, and those of one transaction by rising position:
-- from the funding record at a rank down to the first one. Gives the
-- place after them.
writeUnspent :: Address -> Int -> Ptr Word8 -> IO (Ptr Word8)
writeUnspent address !rank at
  | rank < address.fundingAt = pure at
  | otherwise = do
      !tx <- txAt address.fundings fundingSize rank
      !first <- runStart address.fundings fundingSize address.fundingAt tx rank
      !after <- writeMarked address.fundings first (rank + 1) at
      writeUnspent address (first - 1) after

-- | Writes the last 16 bytes of each funding record with a mark, from a
-- rank to before another, without the mark: an output of an address
-- record. Gives the place after them.
writeMarked :: Ptr Word8 -> Int -> Int -> Ptr Word8 -> IO (Ptr Word8)
writeMarked fundings !rank to at
  | rank >= to = pure at
  | otherwise = do
      let !funding = fundings `plusPtr` (fundingSize * rank)
      !first <- peekByteOff funding amountAt :: IO Word8
      if first < markByte
        then writeMarked fundings (rank + 1) to at
        else do
          copyBytes at (funding `plusPtr` addressKeySize) outputSize
          pokeByteOff at (amountAt - addressKeySize) (first - markByte)
          writeMarked fundings (rank + 1) to (at `plusPtr` outputSize)

-- | The mark in the first byte of the amount of a funding record.
markByte :: Word8
markByte = 0x80

-- | Writes the history of an address: each of its transactions once,
-- newest first, in blocks. The funding records and the history records
-- are walked from their last rank down, both at once.
--
-- The arguments after the address: whether the history has a table of
-- its blocks; the ranks of the last records that are left; where the
-- entry of the block that is being written goes in that table; where
-- that block starts; how many numbers it still takes; the number
-- before; and where to write. Gives the place after the history.
writeHistory :: Address -> Bool -> Int -> Int -> Ptr Word8 -> Ptr Word8 -> Int -> Int -> Ptr Word8 -> IO (Ptr Word8)
writeHistory address listed = go
  where
    go :: Int -> Int -> Ptr Word8 -> Ptr Word8 -> Int -> Int -> Ptr Word8 -> IO (Ptr Word8)
    go !fundingRank !historyRank !entry !block !left !before at
      | fundingRank < address.fundingAt && historyRank < address.historyAt = pure at
      | otherwise = do
          !funded <- if fundingRank >= address.fundingAt then txAt address.fundings fundingSize fundingRank else pure (-1)
          !spent <- if historyRank >= address.historyAt then txAt address.histories historySize historyRank else pure (-1)
          let !tx = max funded spent
          !nextFunding <- subtract 1 <$> runStart address.fundings fundingSize address.fundingAt tx (fundingRank + 1)
          !nextHistory <- subtract 1 <$> runStart address.histories historySize address.historyAt tx (historyRank + 1)
          -- A block starts with its newest number in 4 bytes, and each
          -- other number is its difference from the one before
          after <-
            if at == block
              then poke32 at (fromIntegral tx) >> pure (at `plusPtr` 4)
              else pokeVlq at (fromIntegral (before - tx))
          if left > 1
            then go nextFunding nextHistory entry block (left - 1) tx after
            else do
              -- The entry of the block in the table: its newest number,
              -- which is its first 4 bytes, and its size
              when listed $ do
                copyBytes entry block 4
                poke16 (entry `plusPtr` 4) (fromIntegral (after `minusPtr` block))
              go nextFunding nextHistory (entry `plusPtr` directoryEntrySize) after historyBlockLength tx after

-- | Writes a number of 4 bytes, most significant byte first.
poke32 :: Ptr Word8 -> Word32 -> IO ()
poke32 at = pokeByteOff at 0 . fromBig32

-- | Writes a number of 2 bytes, most significant byte first.
poke16 :: Ptr Word8 -> Word16 -> IO ()
poke16 at = pokeByteOff at 0 . fromBig16
