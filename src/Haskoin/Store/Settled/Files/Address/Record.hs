{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE TypeFamilies #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Address.Record
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The record of an address in the address file: its bytes, how they are
-- written and how they are read.
--
-- == The problem
--
-- The wallet asks three things about an address: its balance, its newest
-- transactions, and its unspent outputs. It asks the balance of thousands
-- of addresses at each sync. The chain has 1.57 billion addresses with
-- 6.0 billion entries of history between them, so each byte of a
-- record is 1.6 GB of file. Most addresses were paid once and spent
-- once, and a few have millions of transactions and hundreds of thousands
-- of unspent outputs. One format must be small for the first and must
-- not make the second slow.
--
-- == The record
--
-- A record is its /start/, then three lists. The start is the key and a
-- few numbers of variable length ("Haskoin.Store.Settled.Files.Vlq"). It
-- answers the question of the balance alone, and says where each list
-- is, so that a list is read without the others.
--
-- +---------------+-------------------------------------------------+
-- | Size          | Field                                           |
-- +===============+=================================================+
-- | 12            | the address key                                 |
-- +---------------+-------------------------------------------------+
-- | 1 to 10       | the count of the bytes of the record after this |
-- |               | field                                           |
-- +---------------+-------------------------------------------------+
-- | 1 to 5        | the count of its transactions, 1 at least       |
-- +---------------+-------------------------------------------------+
-- | 1 to 5        | the count of its unspent outputs                |
-- +---------------+-------------------------------------------------+
-- | 1 to 10       | the total that it received, in satoshis         |
-- +---------------+-------------------------------------------------+
-- | 0, or 1 to 10 | its balance, in satoshis: the sum of its        |
-- |               | unspent outputs. Left out when it has none.     |
-- +---------------+-------------------------------------------------+
-- | 16 for each   | its unspent outputs, newest first               |
-- +---------------+-------------------------------------------------+
-- | 6 for each    | the table of the blocks of its history, when    |
-- |               | the history has more than one block             |
-- +---------------+-------------------------------------------------+
-- | the rest      | its history, in blocks, newest first            |
-- +---------------+-------------------------------------------------+
--
-- An __unspent output__ is 16 bytes: the number of its transaction (4),
-- its position among the outputs of its block (4), and its amount (8).
-- These are the last 16 bytes of the funding record of the first build.
-- The position gives the output number, for the file of spenders, with
-- the table of blocks alone, and the index of the output in its
-- transaction with the record of the transaction
-- ('Haskoin.Store.Settled.Files.Txs.outputIndex'), which a listing reads
-- anyway. The outputs are by falling transaction number, and those of one
-- transaction by rising position. Their size is fixed so that the place
-- of each list, and of output N, is arithmetic.
--
-- The __history__ is the number of each transaction that pays the address
-- or spends from it, once each, by falling number: a listing shows the
-- newest first. It is cut in blocks of 1,024 numbers, counted from the
-- oldest, so the newest block is the one that can have fewer. A block is
-- its newest number in 4 bytes, then each other number as its difference
-- from the one before it, which is 1 at least, in variable length. So a
-- block is read from its first byte, with no other block, and the blocks
-- follow each other with nothing between them: the newest transactions
-- are at the start of the history, at an offset that the start of the
-- record gives.
--
-- The __table of the blocks__ has, for each block, newest first, its
-- newest number (4 bytes) and its size in bytes (2 bytes: a block has
-- 5,119 bytes at most). It serves a listing that starts at a transaction
-- or deep in the history: the block is found in the table, and its
-- offset is the sum of the sizes before it. A listing of the newest
-- transactions does not read it.
--
-- Every number of fixed width has its most significant byte first, as in
-- the other sorted file and in the records of the first build.
--
-- == The record of the recent file
--
-- The address file exists twice: a large base, and a small recent file
-- for what changed since the base was written. A record of the recent
-- file has the same layout, with two more fields at the end of its start
-- and one more list after the unspent outputs:
--
-- +---------------+-------------------------------------------------+
-- | 1 to 5        | the count of the outputs of the base record     |
-- |               | that are now spent                              |
-- +---------------+-------------------------------------------------+
-- | 0, or 1 to 10 | the sum of their amounts. Left out when there   |
-- |               | is none.                                        |
-- +---------------+-------------------------------------------------+
-- | 16 for each   | these outputs, in the order and the form of the |
-- |               | unspent outputs                                 |
-- +---------------+-------------------------------------------------+
--
-- Its other fields count what the recent blocks add: their transactions,
-- what they paid to the address, and the outputs that they made and that
-- are still unspent. The two starts then give the balance of the address
-- with no read of a list
-- ('Haskoin.Store.Settled.Files.Address.Join.joinTotals'). The two kinds are
-- not told apart by a byte of the record, which would cost 1.6 GB in the
-- base: the manifest says which file is which.
--
-- == Sizes
--
-- An address that was paid once and spent once takes 26 bytes or so: 12
-- of key, 3 of counts, 3 to 5 for the amount received, 4 for the first
-- transaction number and 2 to 4 for the difference to the second. An
-- address with a million transactions and 1,000 unspent outputs takes
-- about 2 MB: 16 kB of outputs, 6 kB of table, and 1 to 3 bytes for each
-- transaction.
--
-- == The rejected designs
--
-- * Unspent outputs in variable length. About 10 bytes for each and
--   not 16, which is 1 GB less for the 160 million unspent outputs of the
--   addresses. The place of the history would then need a size in the
--   start of every record, which is 1.6 GB more.
-- * The table of blocks first, with offsets, in every record. The
--   newest block would be read through it, at the cost of a read for a
--   long table. With blocks that stand alone, the table is for the rare
--   listings only.
-- * Counts packed in half bytes, keys without the bytes that the block
--   shares. They save 1 to 4 GB of 49, and a record could no longer be
--   read alone or by hand.
module Haskoin.Store.Settled.Files.Address.Record
  ( -- * What a record holds
    Kind (..),
    Output (..),
    AddressData (..),

    -- * The whole record
    encodeRecord,
    decodeRecord,

    -- * The start of a record
    Start (..),
    maxStartSize,
    recordFrame,
    recordSizeAt,
    decodeStart,

    -- * The lists of outputs
    outputSize,
    decodeOutputs,

    -- * The history
    historyBlockLength,
    historyBlockCount,
    historyBlockLengths,
    maxHistoryBlockSize,
    directoryEntrySize,
    decodeDirectory,
    decodeHistoryBlocks,

    -- * Outputs in an unboxed vector
    -- $unboxed

    -- "pattern" exports a constructor without its type, which is the
    -- vector type of the library
    pattern MV_Output,
    pattern V_Output,
  )
where

import Control.Monad (replicateM, unless, when)
import Data.Bits (shiftL, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, shortByteString, word16BE, word32BE, word64BE)
import Data.ByteString.Unsafe qualified as BS (unsafeIndex)
import Data.ByteString.Builder.Extra (toLazyByteStringWith, untrimmedStrategy)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (toShort)
import Data.Serialize.Get (Get, getBytes, getWord16be, getWord32be, getWord64be, remaining, runGet, runGetState)
import Data.Vector.Generic qualified as VG
import Data.Vector.Generic.Mutable qualified as VGM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Files.Vlq (getVlq, putVlq, vlqSize)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKeySize)

-- $unboxed
-- An t'Output' can be an element of a vector of "Data.Vector.Unboxed":
-- an address can have hundreds of thousands of them. The two
-- constructors that this needs are exported because the instances name
-- them, and serve nobody else.

-- | Which of the two address files a record is of. The layout of the
-- recent file has three more fields: see the head of the module.
data Kind
  = -- | the large file, which the first build writes
    Base
  | -- | the small file of what changed since the base was written
    Recent
  deriving (Eq, Show)

-- | An output that pays to an address, as the address file names it.
data Output = Output
  { -- | the number of the transaction of the output
    tx :: !Word32,
    -- | The position of the output among the outputs of its block: the
    -- count of the outputs of the block before it.
    position :: !Word32,
    -- | the amount, in satoshis
    amount :: !Word64
  }
  deriving (Eq, Ord, Show)

-- | An output in an unboxed vector is its three numbers, in three arrays.
-- The five declarations that follow are what "Data.Vector.Unboxed" asks
-- for that.
instance VU.IsoUnbox Output (Word32, Word32, Word64) where
  toURepr output = (output.tx, output.position, output.amount)
  fromURepr (tx, position, amount) = Output {tx, position, amount}

-- | Outputs in an unboxed vector that can change: three arrays.
newtype instance VU.MVector s Output = MV_Output (VU.MVector s (Word32, Word32, Word64))

-- | Outputs in an unboxed vector: three arrays.
newtype instance VU.Vector Output = V_Output (VU.Vector (Word32, Word32, Word64))

deriving via (Output `VU.As` (Word32, Word32, Word64)) instance VGM.MVector VU.MVector Output

deriving via (Output `VU.As` (Word32, Word32, Word64)) instance VG.Vector VU.Vector Output

instance VU.Unbox Output

-- | What the record of an address holds, as values. The count of its
-- transactions and its balance are not fields: they are the length of
-- the history and the sum of the unspent outputs.
data AddressData = AddressData
  { key :: !AddressKey,
    -- | the total that the address received, in satoshis
    received :: !Word64,
    -- | The number of each transaction that pays the address or spends
    -- from it, once each, newest first. Never empty.
    history :: !(VU.Vector Word32),
    -- | Its unspent outputs: by falling transaction number, and those of
    -- one transaction by rising position.
    unspent :: !(VU.Vector Output),
    -- | In a record of the recent file, the outputs of the base record
    -- that are now spent, in the order of the unspent outputs. Empty in a
    -- record of the base.
    spent :: !(VU.Vector Output)
  }
  deriving (Eq, Show)

-- | Bytes with their count, so that a record knows its size before it is
-- written: the size is one of its first fields.
data Sized = Sized !Int Builder

instance Semigroup Sized where
  Sized a x <> Sized b y = Sized (a + b) (x <> y)

instance Monoid Sized where
  mempty = Sized 0 mempty

-- | A number of variable length.
vlq :: Word64 -> Sized
vlq n = Sized (vlqSize n) (putVlq n)

-- | The bytes, in one string of exactly their count.
bytesOf :: Sized -> ByteString
bytesOf (Sized size builder) = BL.toStrict (toLazyByteStringWith (untrimmedStrategy size size) BL.empty builder)

-- | The bytes of the record of an address, of a kind of file.
--
-- Refused, because the record could not be read back: no transaction, a
-- history that does not fall, outputs that are not in their order, and
-- spent outputs in a record of the base.
encodeRecord :: Kind -> AddressData -> Either String ByteString
encodeRecord kind address = do
  when (VU.null address.history) (Left "an address record has no transaction")
  unless (falling address.history) (Left "the history of an address record does not fall")
  unless (inOrder address.unspent && inOrder address.spent) (Left "the outputs of an address record are not in their order")
  when (kind == Base && not (VU.null address.spent)) (Left "an address record of the base has spent outputs")
  pure (bytesOf (Sized addressKeySize (shortByteString keyBytes) <> vlq (fromIntegral bodySize) <> body))
  where
    AddressKey keyBytes = address.key
    body@(Sized bodySize _) =
      count address.history
        <> count address.unspent
        <> vlq address.received
        <> ifAny address.unspent (vlq (sumOf address.unspent))
        <> (if kind == Recent then count address.spent <> ifAny address.spent (vlq (sumOf address.spent)) else mempty)
        <> outputs address.unspent
        <> outputs address.spent
        <> directory blocks
        <> foldMap snd blocks
    blocks = map (\numbers -> (VU.head numbers, historyBlock numbers)) (cutHistory address.history)
    count :: (VU.Unbox a) => VU.Vector a -> Sized
    count = vlq . fromIntegral . VU.length
    ifAny list sized = if VU.null list then mempty else sized
    sumOf = VU.foldl' (\total output -> total + output.amount) 0
    falling numbers = VU.and (VU.zipWith (>) numbers (VU.drop 1 numbers))
    inOrder list = VU.and (VU.zipWith before list (VU.drop 1 list))
    before a b = a.tx > b.tx || (a.tx == b.tx && a.position < b.position)

-- | Bytes of an output in a list of a record.
outputSize :: Int
outputSize = 16

-- | The bytes of a list of outputs.
outputs :: VU.Vector Output -> Sized
outputs list = Sized (outputSize * VU.length list) (VU.foldr (\output rest -> one output <> rest) mempty list)
  where
    one output = word32BE output.tx <> word32BE output.position <> word64BE output.amount

-- | The outputs of a list, from its bytes. Bytes that are not whole
-- outputs are refused.
decodeOutputs :: ByteString -> Either String (VU.Vector Output)
decodeOutputs bytes
  | size /= 0 = Left "a list of outputs of an address record does not end with an output"
  | otherwise = VU.fromListN count <$> runGet (replicateM count (Output <$> getWord32be <*> getWord32be <*> getWord64be)) bytes
  where
    (count, size) = BS.length bytes `divMod` outputSize

-- | How many numbers a block of a history has, but the newest block,
-- which can have fewer.
historyBlockLength :: Int
historyBlockLength = 1024

-- | How many blocks a history of this many transactions has.
historyBlockCount :: Int -> Int
historyBlockCount txCount = (txCount + historyBlockLength - 1) `div` historyBlockLength

-- | How many numbers each block of a history of this many transactions
-- has, newest block first. The blocks are counted from the oldest
-- transaction, so only the newest can have fewer than 1,024.
historyBlockLengths :: Int -> [Int]
historyBlockLengths txCount
  | txCount < 1 = []
  | otherwise = newest : replicate (historyBlockCount txCount - 1) historyBlockLength
  where
    newest = (txCount - 1) `mod` historyBlockLength + 1

-- | The most bytes of a block of a history: 4 for its newest number, and
-- 5 for each of the 1,023 differences, which are below 2^32.
maxHistoryBlockSize :: Int
maxHistoryBlockSize = 4 + 5 * (historyBlockLength - 1)

-- | Bytes of an entry of the table of the blocks of a history.
directoryEntrySize :: Int
directoryEntrySize = 6

-- | Bytes of the table of the blocks of a history of this many
-- transactions: none for a history of one block.
directorySize :: Int -> Int
directorySize txCount = case historyBlockCount txCount of
  1 -> 0
  blocks -> directoryEntrySize * blocks

-- | A history, newest first, cut in its blocks.
cutHistory :: VU.Vector Word32 -> [VU.Vector Word32]
cutHistory history = go (historyBlockLengths (VU.length history)) history
  where
    go [] _ = []
    go (size : sizes) numbers = let (block, rest) = VU.splitAt size numbers in block : go sizes rest

-- | The bytes of a block of a history, from its numbers, newest first.
historyBlock :: VU.Vector Word32 -> Sized
historyBlock numbers =
  Sized
    (4 + VU.foldl' (\size step -> size + vlqSize (fromIntegral step)) 0 steps)
    (word32BE (VU.head numbers) <> VU.foldr (\step rest -> putVlq (fromIntegral step) <> rest) mempty steps)
  where
    steps = VU.zipWith (-) numbers (VU.drop 1 numbers)

-- | The bytes of the table of the blocks of a history, from the newest
-- number and the bytes of each block.
directory :: [(Word32, Sized)] -> Sized
directory [_] = mempty
directory blocks = foldMap (\(newest, Sized size _) -> Sized directoryEntrySize (word32BE newest <> word16BE (fromIntegral size))) blocks

-- | The table of the blocks of a history, from its bytes or from the
-- bytes of its first entries: the newest number and the size in bytes of
-- each block, newest first.
decodeDirectory :: ByteString -> Either String [(Word32, Int)]
decodeDirectory bytes
  | size /= 0 = Left "the table of the blocks of an address record does not end with an entry"
  | otherwise = runGet (replicateM count ((,) <$> getWord32be <*> (fromIntegral <$> getWord16be))) bytes
  where
    (count, size) = BS.length bytes `divMod` directoryEntrySize

-- | Blocks of a history that follow each other, from their bytes and the
-- count of the numbers of each: for each block, its size in bytes and
-- its numbers, newest first. Bytes after the last block are left.
--
-- Refused: bytes that end inside a block, and a difference of 0 or one
-- that passes below 0, which no history has.
decodeHistoryBlocks :: [Int] -> ByteString -> Either String [(Int, [Word32])]
decodeHistoryBlocks [] _ = Right []
decodeHistoryBlocks (count : counts) bytes = do
  (numbers, rest) <- runGetState (getHistoryBlock count) bytes 0
  ((BS.length bytes - BS.length rest, numbers) :) <$> decodeHistoryBlocks counts rest

-- | Reads a block of a history of this many numbers.
getHistoryBlock :: Int -> Get [Word32]
getHistoryBlock count = do
  newest <- getWord32be
  (newest :) <$> older newest (count - 1)
  where
    older :: Word32 -> Int -> Get [Word32]
    older _ 0 = pure []
    older above left = do
      step <- getVlq
      when (step < 1 || step > fromIntegral above) (fail "a difference of a history is 0 or passes below 0")
      let number = above - fromIntegral step
      (number :) <$> older number (left - 1)

-- | The start of a record: what answers the question of the balance, and
-- where each list of the record is. Every offset is from the first byte
-- of the record.
data Start = Start
  { key :: !AddressKey,
    -- | the size of the whole record, in bytes
    size :: !Int,
    -- | the count of the transactions of its history
    txCount :: !Int,
    unspentCount :: !Int,
    -- | the total that the address received, in satoshis
    received :: !Word64,
    -- | the sum of its unspent outputs, in satoshis
    balance :: !Word64,
    -- | In a record of the recent file, the count of the outputs of the
    -- base record that are now spent. 0 in a record of the base.
    spentCount :: !Int,
    -- | the sum of their amounts, in satoshis
    spentAmount :: !Word64,
    -- | where the unspent outputs start, which is where the start ends
    unspentAt :: !Int,
    -- | where the spent outputs start
    spentAt :: !Int,
    -- | where the table of the blocks of the history starts
    directoryAt :: !Int,
    -- | where the history starts, which is its newest block
    historyAt :: !Int
  }
  deriving (Eq, Show)

-- | The most bytes of the start of a record: the key, and seven numbers
-- of 10 bytes at most. A read of this many bytes from the first byte of a
-- record always holds its start, and a block of the address file is
-- larger.
maxStartSize :: Int
maxStartSize = addressKeySize + 7 * 10

-- | The key of the record that starts these bytes, and the size of the
-- whole record: what a reader needs to step over it.
recordFrame :: ByteString -> Either String (ByteString, Int)
recordFrame bytes = do
  ((key, body), rest) <- runGetState ((,) <$> getBytes addressKeySize <*> getCount) bytes 0
  pure (key, BS.length bytes - BS.length rest + body)

-- | The size in bytes of the record that starts at an offset of these
-- bytes: the size that 'recordFrame' gives, with no value made on the
-- way. The table of first keys of the address file is cut by a walk of
-- every record of the file, 1.57 billion of them
-- ('Haskoin.Store.Settled.Files.Sorted.partKeys').
--
-- 0 when the bytes end inside the key or inside the count that follows
-- it, and when that count is not a count. The size can pass the end of
-- the bytes: the caller compares.
recordSizeAt :: ByteString -> Int -> Int
recordSizeAt bytes at = go (at + addressKeySize) 0
  where
    -- The count so far, and the offset of its next byte
    go :: Int -> Int -> Int
    go !next !count
      | next >= BS.length bytes || more > 0x3fffffffffff = 0
      | byte < 0x80 = next + 1 - at + more
      | otherwise = go (next + 1) more
      where
        byte = BS.unsafeIndex bytes next
        more = count `shiftL` 7 .|. fromIntegral (byte .&. 0x7f)
{-# INLINE recordSizeAt #-}

-- | Reads a count or a size, which must fit a number of the machine with
-- room to add a few of them.
getCount :: Get Int
getCount = do
  n <- getVlq
  when (n > 0x3fffffffffff) (fail "a count of an address record is not a count")
  pure (fromIntegral n)

-- | The start of a record of a kind of file, from the first bytes of the
-- record: 'maxStartSize' of them are enough, and more do no harm.
--
-- Refused: bytes that end inside the start, a record without a
-- transaction, and counts whose lists do not fit in the size of the
-- record.
decodeStart :: Kind -> ByteString -> Either String Start
decodeStart kind bytes = do
  (start, rest) <- runGetState getFields bytes 0
  let unspentAt = BS.length bytes - BS.length rest
      spentAt = unspentAt + outputSize * start.unspentCount
      directoryAt = spentAt + outputSize * start.spentCount
      historyAt = directoryAt + directorySize start.txCount
  when (start.txCount < 1) (Left "an address record has no transaction")
  -- A history takes one byte at least for each of its transactions
  unless (historyAt + start.txCount <= start.size) (Left "the lists of an address record do not fit in its size")
  pure start {unspentAt, spentAt, directoryAt, historyAt}
  where
    getFields = do
      key <- AddressKey . toShort <$> getBytes addressKeySize
      body <- getCount
      afterSize <- (BS.length bytes -) <$> remaining
      txCount <- getCount
      unspentCount <- getCount
      received <- getVlq
      balance <- if unspentCount > 0 then getVlq else pure 0
      spentCount <- if kind == Recent then getCount else pure 0
      spentAmount <- if spentCount > 0 then getVlq else pure 0
      pure Start {key, size = afterSize + body, txCount, unspentCount, received, balance, spentCount, spentAmount, unspentAt = 0, spentAt = 0, directoryAt = 0, historyAt = 0}

-- | The whole of the record that starts these bytes, and the bytes after
-- it: for a join of two files, and for tests. A lookup reads a record by
-- its parts ("Haskoin.Store.Settled.Files.Address.Lookup").
--
-- Refused, beside what 'decodeStart' refuses: bytes that end inside the
-- record, a table of blocks that does not say what the blocks are, and a
-- history that does not end with the record.
decodeRecord :: Kind -> ByteString -> Either String (AddressData, ByteString)
decodeRecord kind bytes = do
  start <- decodeStart kind bytes
  when (BS.length bytes < start.size) (Left "an address record is cut short")
  let part from to = BS.take (to - from) (BS.drop from bytes)
  unspent <- decodeOutputs (part start.unspentAt start.spentAt)
  spent <- decodeOutputs (part start.spentAt start.directoryAt)
  listed <- decodeDirectory (part start.directoryAt start.historyAt)
  blocks <- decodeHistoryBlocks (historyBlockLengths start.txCount) (part start.historyAt start.size)
  unless (start.historyAt + sum (map fst blocks) == start.size) (Left "the history of an address record does not end with the record")
  unless (null listed || listed == [(newest, size) | (size, newest : _) <- blocks]) (Left "the table of the blocks of an address record does not say what the blocks are")
  pure
    ( AddressData {key = start.key, received = start.received, history = VU.fromListN start.txCount (concatMap snd blocks), unspent, spent},
      BS.drop start.size bytes
    )
