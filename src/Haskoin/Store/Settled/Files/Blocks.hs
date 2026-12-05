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
-- The table of blocks, @blocks.dat@: one record for each settled block of
-- the main chain, by height, which the indexer holds in memory whole.
--
-- == The problem
--
-- Three routes of the wallet are about blocks alone: the best block, the
-- blocks at some heights and the latest blocks, each with its work, its
-- size, its weight and its fees. Every other route needs a block on its
-- way: a transaction number is turned into a block and a place in it, an
-- output into an output number, a block hash into a height. All of this
-- must cost no read of the disk, and the fees of a block cannot be
-- computed at the time of the question: they need every output that the
-- block spends.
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
-- about its block, the last one too, and the totals of the chain are in
-- the last record ('settledTxCount', 'settledOutputCount').
--
-- The record does not hold the hash of the block. The table computes the
-- hashes when it is loaded, with the SHA-256 kernel, which takes a
-- fraction of a second for a million headers.
--
-- == The table in memory
--
-- The table is the bytes of the file, and a block is decoded when it is
-- asked for: a million values on the heap would cost more than the bytes
-- and would be copied by the garbage collector. Beside the bytes, the
-- table holds the hash of each block and an index of the hashes
-- ("Haskoin.Store.NodeFiles.HashIndex").
--
-- The transaction numbers rise with the height, so the block of a
-- transaction is found by a search by halves on the bytes: 20 steps for a
-- million blocks, with no array beside the file.
--
-- For mainnet at height 978,160: 978,161 records, 176 MB of file. In
-- memory: these 176 MB, 31 MB of hashes and 16 MB of index, 0.22 GB in
-- all.
--
-- == A table for each generation
--
-- Each generation of the settled files has its table: a fold adds the
-- records of its blocks to the end of the file, and the next generation
-- counts them. A store has several generations open at once, as long as
-- views of the database name the older ones
-- (@Haskoin.Store.Settled.Generations@, removed). A table read whole for each would
-- hold the whole chain once for each: 0.22 GB on mainnet each time. So a
-- later table is laid on the table of an earlier generation of the same
-- file ('blocksOnTop'): it shares that table's base, the part read whole,
-- and holds only the records above it. The file is only appended to, and
-- a fold that stopped is cut back to the last settled block of its
-- generation, so the base is what the file says; the first record above
-- it must follow its last one. Past 'shareLimit' records above the base,
-- a table is read whole and becomes the base of those after it, so that
-- what a generation holds of its own stays small and a lookup goes
-- through two parts at most.
--
-- Not holding the table in the heap at all, as a map of the file into
-- memory, was weighed: it saves the base's bytes from the heap but needs
-- a binding of @mmap@, bytes over memory that the program does not own
-- and care for a file cut under the map, and the pages that requests
-- read are in the memory of the process all the same. The counts were
-- in @docs\/tip-layer.md@, removed with the readers on 2026-12-05.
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
    blocksOnTop,
    sharedCount,
    shareLimit,
    blockCount,
    ownBlocks,
    blockAt,
    heightOfHash,
    heightOfTx,
    outputNumber,
    settledTxCount,
    settledOutputCount,
    firstTxs,
    firstOutputs,
  )
where

import Control.Monad (guard, unless)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (byteString, toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (listToMaybe)
import Data.Serialize (decode, encode)
import Data.Serialize.Get (Get, getBytes, getWord32le, getWord64le, runGet)
import Data.Serialize.Put (Put, putByteString, putWord32le, putWord64le, putWord8, runPut)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Store.Settled.Kernel.Sha256 (doubleSha256)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.BlockTable (headerSize)
import Haskoin.Store.NodeFiles.HashIndex (HashIndex, firstRow, hashAt, indexHashes)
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
-- scan: the first build makes one for each block of the chain, and a fold
-- one for each block that it settles.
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

-- | Where the number of the first transaction is in a record.
firstTxAt :: Int
firstTxAt = 104

-- | Where the number of the first output is in a record.
firstOutputAt :: Int
firstOutputAt = 120

-- | The 180 bytes of a record.
--
-- A value that does not fit its field is refused: a place with a number
-- that is negative or above 4 bytes, undo data of no byte, and work that
-- is negative or above 32 bytes.
encodeEntry :: BlockEntry -> Either String ByteString
encodeEntry entry = do
  unless (all fits places) (Left "a place of a block does not fit in 4 bytes")
  unless (maybe True (\place -> place.size > 0) entry.undo) (Left "the undo data of a block has no byte")
  unless (entry.work >= 0 && entry.work < 1 `shiftL` (8 * workSize)) (Left "the work of a chain does not fit in 32 bytes")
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

-- | The table of blocks in memory: see the head of the module. It is made
-- of parts, the newest first, each the records of the heights from its
-- start up to the start of the part before it, with their hashes: one
-- part for a table read whole, and two for a table laid on the table of
-- an earlier generation ('blocksOnTop'), whose oldest part, the base, it
-- shares with that table.
data Blocks = Blocks
  { -- | how many blocks the table has: the height of the last one, plus 1
    count :: !Int,
    -- | the first height whose record the table holds itself, and does
    -- not share: 0 for a table read whole
    own :: !Int,
    -- | the parts, the newest first; the last starts at height 0, and
    -- each ends where the one before it starts
    parts :: ![Part]
  }
  deriving (Eq, Show)

-- | Records of consecutive heights, with their hashes.
data Part = Part
  { -- | the height of the first record
    start :: !Int,
    -- | the records, one after the other
    entries :: !ByteString,
    -- | the hash of each block, by its height less 'start', and the
    -- height less 'start' of a hash
    hashes :: !HashIndex
  }
  deriving (Eq, Show)

-- | The part of the records of the heights from a start: the first
-- records of the bytes, as many as given, with their hashes.
partOf :: Int -> Int -> ByteString -> Part
partOf start records bytes = Part {start, entries, hashes = indexHashes hashBytes}
  where
    entries = BS.take (records * entrySize) bytes
    hashBytes = BL.toStrict (toLazyByteString (foldMap hashOf [0 .. records - 1]))
    hashOf row = byteString (doubleSha256 (BS.take headerSize (BS.drop (row * entrySize) entries)))

-- | The table from the bytes of its file. The count of settled blocks
-- comes from the manifest: the height of the last settled block, plus 1.
-- Bytes after that many records are not part of the index, and are left
-- out: a fold that did not complete can have added some. A file with
-- fewer records is refused.
blocksTable ::
  -- | the count of the settled blocks
  Int ->
  ByteString ->
  Either String Blocks
blocksTable count bytes
  | count < 0 = Left "the table of blocks has a negative count of blocks"
  | BS.length bytes < count * entrySize = Left ("the table of blocks has fewer than its " <> show count <> " records")
  | otherwise = Right Blocks {count, own = 0, parts = [partOf 0 count bytes]}

-- | The most records that a table laid on another holds of its own
-- ('blocksOnTop'): 16,384 records, 3.7 MB with their hashes and index.
-- Past that many blocks above the base, a generation reads its table
-- whole and becomes the base of those after it. A fold every 6 blocks
-- reads the table whole once in some 2,700 folds, every four months on
-- mainnet.
shareLimit :: Int
shareLimit = 16384

-- | The height from which a table laid on this one reads its own records:
-- the count of the base of this one, the part that it would share.
sharedCount :: Blocks -> Int
sharedCount blocks = if blocks.own == 0 then blocks.count else blocks.own

-- | The table of a later generation laid on the table of an earlier one of
-- the same file of blocks: the base of the earlier table, shared, and the
-- records above it, given as the bytes of the file from 'sharedCount' of
-- the earlier table on. A fold only appends to the file, and a fold that
-- stopped is cut back to the last settled block of its generation
-- (@undoStoppedFold@ of @Haskoin.Store.Settled.Fold@, removed), so the records of the
-- base are those of the file. The first record above the base must follow
-- the last record of the base; a table of fewer blocks than the base, or
-- bytes for fewer records than the count asks, are refused.
blocksOnTop ::
  -- | the table of the earlier generation
  Blocks ->
  -- | the count of the settled blocks of the later generation
  Int ->
  -- | the bytes of its file from 'sharedCount' of the earlier table
  ByteString ->
  Either String Blocks
blocksOnTop before count bytes = case reverse before.parts of
  [] -> Left "the table of blocks laid on is empty"
  base : _
    | count < from -> Left ("the table of blocks has fewer blocks than the " <> show from <> " that it is laid on")
    | BS.length bytes < records * entrySize ->
        Left ("the table of blocks has fewer than its " <> show records <> " records above the shared ones")
    | records == 0 -> Right Blocks {count, own = from, parts = [base]}
    | from > 0 && not follows -> Left "the first record above the shared ones does not follow the last of them"
    | otherwise -> Right Blocks {count, own = from, parts = [partOf from records bytes, base]}
    where
      follows = case decode (BS.take headerSize bytes) :: Either String BlockHeader of
        Right header -> encode header.prev == hashAt base.hashes (from - 1 - base.start)
        Left _ -> False
  where
    from = sharedCount before
    records = count - from

-- | How many blocks a table has.
blockCount :: Blocks -> Int
blockCount blocks = blocks.count

-- | How many records the table holds itself, and not through the table
-- of an earlier generation that it shares.
ownBlocks :: Blocks -> Int
ownBlocks blocks = blocks.count - blocks.own

-- | The bytes of the record of a height that the table has, from the part
-- that holds it; none for a height that no part holds.
entryBytes :: Blocks -> Int -> ByteString
entryBytes blocks height = case filter (\p -> p.start <= height) blocks.parts of
  p : _ -> BS.take entrySize (BS.drop ((height - p.start) * entrySize) p.entries)
  [] -> BS.empty

-- | The block at a height, if the table has it.
blockAt :: Blocks -> BlockHeight -> Maybe BlockEntry
blockAt blocks height = do
  guard (fromIntegral height < blocks.count)
  either (const Nothing) Just (decodeEntry (entryBytes blocks (fromIntegral height)))

-- | The height of the settled block of the main chain with this hash, if
-- there is one. A block that left the main chain is not in the table.
heightOfHash :: Blocks -> BlockHash -> Maybe BlockHeight
heightOfHash blocks hash =
  listToMaybe [fromIntegral (p.start + row) | p <- blocks.parts, Just row <- [firstRow p.hashes (encode hash)]]

-- | The number of the first transaction of a height that the table has,
-- read from the bytes of its record.
firstTxOf :: Blocks -> Int -> Word32
firstTxOf blocks height = either (const 0) id (runGet getWord32le (BS.drop firstTxAt (entryBytes blocks height)))

-- | The height of the block of a transaction number, if the transaction
-- is settled. The index of the transaction in its block is its number,
-- less the number of the first transaction of the block.
heightOfTx :: Blocks -> Word32 -> Maybe BlockHeight
heightOfTx blocks number = do
  guard (number < settledTxCount blocks)
  pure (fromIntegral (search 0 blocks.count))
  where
    -- The last block whose first transaction is not above the number is
    -- from low, whose first transaction is not above it, to before high
    search low high
      | high - low <= 1 = low
      | firstTxOf blocks middle <= number = search middle high
      | otherwise = search low middle
      where
        middle = (low + high) `div` 2

-- | The number of an output: the number of the first output of the block
-- of its transaction, plus its position among the outputs of that block.
-- 'Nothing' when the transaction is not settled, or its block has no
-- output at this position.
outputNumber ::
  Blocks ->
  -- | the transaction number
  Word32 ->
  -- | the position of the output among the outputs of its block
  Word32 ->
  Maybe Word64
outputNumber blocks tx position = do
  entry <- blockAt blocks =<< heightOfTx blocks tx
  guard (position < entry.outputCount)
  pure (entry.firstOutput + fromIntegral position)

-- | The count of the transactions of all the blocks of a table: the
-- first transaction number that is not settled.
settledTxCount :: Blocks -> Word32
settledTxCount = maybe 0 (\entry -> entry.firstTx + entry.txCount) . lastBlock

-- | The count of the outputs of all the blocks of a table: the first
-- output number that is not settled.
settledOutputCount :: Blocks -> Word64
settledOutputCount = maybe 0 (\entry -> entry.firstOutput + fromIntegral entry.outputCount) . lastBlock

-- | The last block of a table, if it has a block.
lastBlock :: Blocks -> Maybe BlockEntry
lastBlock blocks = guard (blocks.count > 0) >> blockAt blocks (fromIntegral (blocks.count - 1))

-- | The number of the first transaction of each block of a table, by
-- height: one array of 4 bytes for each block, for the one who asks the
-- block of billions of transactions, as step 4 of the first build does.
firstTxs :: Blocks -> VS.Vector Word32
firstTxs blocks = VS.generate blocks.count (firstTxOf blocks)

-- | The number of the first output of each block of a table, by
-- height, then the count of the outputs of all its blocks: one number
-- more than the table has blocks.
firstOutputs :: Blocks -> VS.Vector Word64
firstOutputs blocks = VS.generate (blocks.count + 1) $ \height ->
  if height < blocks.count
    then either (const 0) id (runGet getWord64le (BS.drop firstOutputAt (entryBytes blocks height)))
    else settledOutputCount blocks
