{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The table of blocks, @blocks.dat@: one record for each block of the
-- main chain up to the end of a bootstrap, by height, which the bootstrap
-- writes in its first steps and holds in memory whole.
--
-- == The problem
--
-- The later steps of a bootstrap read the blocks again, for their unspent
-- outputs and their tokens, and each needs, for each block, where it and
-- its undo data are in the node's files, the numbers of its first
-- transaction and its first output, and its totals. All of this is known
-- once the scan is done, and costs no read of the disk afterwards if it is
-- kept in one flat file that the bootstrap loads whole.
--
-- == The format
--
-- A flat array: the record of the block at height H is the 180 bytes at
-- offset 180 × H. Every number has its least significant byte first, on
-- every machine. The header is the 80 bytes of the block.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 80   | the header of the block                            |
-- +------+------+----------------------------------------------------+
-- | 80   | 4    | the number of the block file of the node           |
-- +------+------+----------------------------------------------------+
-- | 84   | 4    | the offset of the block in it                      |
-- +------+------+----------------------------------------------------+
-- | 88   | 4    | the size of the block in bytes, witnesses included |
-- +------+------+----------------------------------------------------+
-- | 92   | 4    | the number of the undo file of the node            |
-- +------+------+----------------------------------------------------+
-- | 96   | 4    | the offset of the undo data in it                  |
-- +------+------+----------------------------------------------------+
-- | 100  | 4    | the size of the undo data, without its checksum;   |
-- |      |      | 0 for a block without undo data: the first block   |
-- +------+------+----------------------------------------------------+
-- | 104  | 4    | the number of its first transaction                |
-- +------+------+----------------------------------------------------+
-- | 108  | 4    | the count of its transactions                      |
-- +------+------+----------------------------------------------------+
-- | 112  | 4    | the count of its outputs                           |
-- +------+------+----------------------------------------------------+
-- | 116  | 4    | the count of its inputs, the one of the coinbase   |
-- |      |      | included                                           |
-- +------+------+----------------------------------------------------+
-- | 120  | 8    | the number of its first output                     |
-- +------+------+----------------------------------------------------+
-- | 128  | 8    | the sum of the fees of its transactions, in        |
-- |      |      | satoshis                                           |
-- +------+------+----------------------------------------------------+
-- | 136  | 8    | the sum of the amounts of its outputs, in satoshis |
-- +------+------+----------------------------------------------------+
-- | 144  | 4    | its weight                                         |
-- +------+------+----------------------------------------------------+
-- | 148  | 32   | the work of the chain up to it, the block included |
-- +------+------+----------------------------------------------------+
--
-- The undo data of a block is 1 byte at least, so a size of 0 says that
-- there is none. The two places are those of the map of the chain, each
-- with its file number: the node keeps the undo data of a block in the
-- undo file with the number of its block file, and the record does not
-- rest on that.
--
-- The counts of the transactions and of the outputs are in the record,
-- though the record of the next block gives them: a record then says all
-- about its block, the last one too.
--
-- == The table in memory
--
-- The table is the bytes of the file, and a block is decoded when it is
-- asked for: a million values on the heap would cost more than the bytes
-- and would be copied by the garbage collector. For mainnet at height
-- 978,160: 978,161 records, 176 MB.
module Haskoin.Store.Settled.Files.Blocks
  ( -- * The record of a block
    BlockEntry (..),
    blockEntry,
    entrySize,
    encodeEntry,
    decodeEntry,

    -- * The table
    Blocks,
    blocksTable,
    blockCount,
    blockAt,
  )
where

import Control.Monad (guard, unless)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (decode, encode)
import Data.Serialize.Get (Get, getBytes, getWord32le, getWord64le, runGet)
import Data.Serialize.Put (Put, putByteString, putWord32le, putWord64le, putWord8, runPut)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeader (..), BlockHeight)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.BlockTable (headerSize)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..))

-- | A settled block of the main chain: what the table of blocks keeps of
-- it. Its height is its rank in the table, and is not in the record.
data BlockEntry = BlockEntry
  { -- | Decoded when it is first read: most readers of a block want its
    -- place or its numbers only.
    header :: BlockHeader,
    -- | Where the block is in the block files of the node. Its size is
    -- the size of the block, witnesses included.
    block :: !Place,
    -- | Where its undo data is in the undo files of the node. 'Nothing'
    -- for the first block of the chain, which has none.
    undo :: !(Maybe Place),
    -- | The number of its first transaction, which is its coinbase. The
    -- number of a transaction is this, plus its index in the block.
    firstTx :: !Word32,
    -- | the count of its transactions, the coinbase included
    txCount :: !Word32,
    outputCount :: !Word32,
    -- | the count of its inputs, the one of the coinbase included
    inputCount :: !Word32,
    -- | The number of its first output. The number of an output is this,
    -- plus the position of the output among the outputs of the block.
    firstOutput :: !Word64,
    -- | the sum of the fees of its transactions, in satoshis
    fees :: !Word64,
    -- | the sum of the amounts of its outputs, in satoshis
    outputValue :: !Word64,
    -- | its weight, as BIP 141 defines it
    weight :: !Word32,
    -- | the work of the chain up to the block, the block included
    work :: !Integer
  }
  deriving (Eq, Show)

-- | The entry of one block in the table of blocks, from the totals of its
-- scan: the bootstrap makes one for each block of the chain.
blockEntry ::
  BlockHeader ->
  -- | where the block is in the node's files
  Place ->
  -- | where its undo data is
  Maybe Place ->
  -- | the number of its first transaction
  Word32 ->
  -- | the number of its first output
  Word64 ->
  -- | the work of the chain up to it, the block included
  Integer ->
  BlockResult ->
  BlockEntry
blockEntry header place undo firstTx firstOutput work result =
  BlockEntry
    { header,
      block = place,
      undo,
      firstTx,
      txCount = fromIntegral result.txCount,
      outputCount = fromIntegral result.outputCount,
      inputCount = fromIntegral result.inputCount,
      firstOutput,
      fees = result.fees,
      outputValue = result.amount,
      weight = fromIntegral (3 * result.baseSize + place.size),
      work
    }

-- | Bytes of a record.
entrySize :: Int
entrySize = 180

-- | Bytes of the work of a chain.
workSize :: Int
workSize = 32

-- | The 180 bytes of a record.
--
-- A value that does not fit its field is refused: a place with a number
-- that is negative or above 4 bytes, undo data of no byte, and work that
-- is negative or above 32 bytes.
encodeEntry :: BlockEntry -> Either String ByteString
encodeEntry entry = do
  unless (all fits places) (Left "a place of a block does not fit in 4 bytes")
  unless (maybe True (\place -> place.size > 0) entry.undo) (Left "the undo data of a block has no byte")
  unless
    (entry.work >= 0 && entry.work < 1 `shiftL` (8 * workSize))
    (Left "the work of a chain does not fit in 32 bytes")
  pure . runPut $ do
    putByteString (encode entry.header)
    mapM_ (putWord32le . fromIntegral) places
    mapM_ putWord32le [entry.firstTx, entry.txCount, entry.outputCount, entry.inputCount]
    mapM_ putWord64le [entry.firstOutput, entry.fees, entry.outputValue]
    putWord32le entry.weight
    putWork entry.work
  where
    places = numbers entry.block <> maybe [0, 0, 0] numbers entry.undo
    numbers place = [place.file, place.offset, place.size]
    fits n = n >= 0 && n < 1 `shiftL` 32

-- | The work of a chain in 32 bytes, least significant first.
putWork :: Integer -> Put
putWork work = mapM_ (\byte -> putWord8 (fromIntegral (work `shiftR` (8 * byte)))) [0 .. workSize - 1]

-- | The work of a chain from its 32 bytes.
workOf :: ByteString -> Integer
workOf = BS.foldr' (\byte work -> work `shiftL` 8 .|. fromIntegral byte) 0

-- | A record from its 180 bytes. Bytes that are fewer are refused.
decodeEntry :: ByteString -> Either String BlockEntry
decodeEntry bytes
  | BS.length bytes < entrySize = Left "a record of the table of blocks is cut short"
  | otherwise = runGet getEntry bytes

-- | Reads a record.
getEntry :: Get BlockEntry
getEntry = do
  headerBytes <- getBytes headerSize
  block <- getPlace
  undo <- getPlace
  firstTx <- getWord32le
  txCount <- getWord32le
  outputCount <- getWord32le
  inputCount <- getWord32le
  firstOutput <- getWord64le
  fees <- getWord64le
  outputValue <- getWord64le
  weight <- getWord32le
  work <- workOf <$> getBytes workSize
  pure
    BlockEntry
      { -- 80 bytes always decode: every field of a header has a fixed size
        header = either (\problem -> error ("Blocks: a header does not decode: " <> problem)) id (decode headerBytes),
        block,
        undo = if undo.size == 0 then Nothing else Just undo,
        firstTx,
        txCount,
        outputCount,
        inputCount,
        firstOutput,
        fees,
        outputValue,
        weight,
        work
      }
  where
    getPlace = Place <$> number <*> number <*> number
    number = fromIntegral <$> getWord32le

-- | The table of blocks in memory: see the head of the module.
data Blocks = Blocks
  { -- | how many blocks the table has: the height of the last one, plus 1
    count :: !Int,
    -- | the records, one after the other
    entries :: !ByteString
  }
  deriving (Eq, Show)

-- | The table from the bytes of its file and the count of its blocks.
-- Bytes after that many records are left out. A file with fewer records
-- is refused.
blocksTable ::
  -- | the count of the blocks
  Int ->
  ByteString ->
  Either String Blocks
blocksTable count bytes
  | count < 0 = Left "the table of blocks has a negative count of blocks"
  | BS.length bytes < count * entrySize = Left ("the table of blocks has fewer than its " <> show count <> " records")
  | otherwise = Right Blocks {count, entries = BS.take (count * entrySize) bytes}

-- | How many blocks a table has.
blockCount :: Blocks -> Int
blockCount blocks = blocks.count

-- | The block at a height, if the table has it.
blockAt :: Blocks -> BlockHeight -> Maybe BlockEntry
blockAt blocks height = do
  guard (fromIntegral height < blocks.count)
  either (const Nothing) Just (decodeEntry (BS.take entrySize (BS.drop at blocks.entries)))
  where
    at = fromIntegral height * entrySize
