{-# LANGUAGE BangPatterns #-}

-- |
-- Module      : Haskoin.Store.Database.Rocks.BlockTable
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of the main chain in memory, one row a height: the hash of
-- the block, the number of its first transaction and how many it has, its
-- time, and where its records are in the node's files. It is what most
-- reads of a transaction or of a page of a history need of its block,
-- which the database holds under three keys of two column families
-- t'Haskoin.Store.Database.Types.HeightKey', t'Haskoin.Store.Database.Types.BlockKey',
-- t'Haskoin.Store.Database.Types.BlockFileKey', and the column family
-- @number@; the table answers without a read.
--
-- A table is a value: it never changes. Each view of the database
-- ("Haskoin.Store.Database.Views") holds the table of its own block, made
-- from the snapshot of that view ("Haskoin.Store.Database.Rocks.BlockTable.Sync"),
-- so a request reads the same chain from the table as from the database.
-- The table of the next block shares all but its last chunk with the
-- table before it.
--
-- = Layout
--
-- A row is @rowBytes@ bytes: the hash (32), the first number (8), the
-- count (4), the time (4), the file of the records (4, all ones when the
-- database has no place for them), the offset and size of the block's
-- record (4 each), and the offset and size of its undo record (4 each,
-- all ones in the offset when it has none), and the slot of its first
-- transaction ("Haskoin.Store.Database.Rocks.TxSlots", 8). The rows are in chunks of
-- @chunkRows@, each one pinned byte string: the collector never copies
-- them or looks inside.
module Haskoin.Store.Database.Rocks.BlockTable
  ( BlockTable,
    Row (..),
    emptyTable,
    tableSize,
    rowAt,
    hashAt,
    hashFirstAt,
    heightOfNumber,
    truncateTable,
    appendRows,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe qualified as BU
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Codec (decodeSmall, encodeSmall)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))

-- | The blocks of the main chain from the genesis block up to a block,
-- one row a height.
data BlockTable = BlockTable
  { -- | how many rows: the height of the newest block, plus one
    size :: !Int,
    -- | the rows, @chunkRows@ a chunk; the last chunk holds the rest
    chunks :: !(V.Vector ByteString),
    -- | the first number of the first row of each chunk: what
    -- 'heightOfNumber' looks in before it looks in a chunk
    starts :: !(VU.Vector Word64)
  }

-- | A block of the main chain, as the table keeps it.
data Row = Row
  { hash :: !BlockHash,
    -- | the number of its first transaction
    first :: !Word64,
    -- | how many transactions it has
    count :: !Word32,
    -- | the time in its header
    time :: !Word32,
    -- | where its records are in the node's files, if the database knows
    files :: !(Maybe BlockFileVal),
    -- | the slot of its first transaction in the file @txs.dat@
    slot :: !Word64
  }
  deriving (Eq, Show)

-- | Bytes of a row.
rowBytes :: Int
rowBytes = 76

-- | Rows of a chunk.
chunkRows :: Int
chunkRows = 256

-- | No blocks.
emptyTable :: BlockTable
emptyTable = BlockTable 0 V.empty VU.empty

-- | How many blocks: the height of the newest, plus one.
tableSize :: BlockTable -> Int
tableSize t = t.size

-- | The bytes of the row of a height, if the table has it.
rowBytesAt :: BlockTable -> Int -> Maybe (ByteString, Int)
rowBytesAt t i
  | i < 0 || i >= t.size = Nothing
  | otherwise = Just (V.unsafeIndex t.chunks (i `quot` chunkRows), rowBytes * (i `rem` chunkRows))

-- | The block of the main chain at a height.
rowAt :: BlockTable -> BlockHeight -> Maybe Row
rowAt t h = rowBytesAt t (fromIntegral h) >>= uncurry decodeRow

-- | The hash of the block of the main chain at a height.
hashAt :: BlockTable -> BlockHeight -> Maybe BlockHash
hashAt t h = rowBytesAt t (fromIntegral h) >>= \(c, o) -> hashIn c o

-- | The hash of the block of the main chain at a height, and the number
-- of its first transaction.
hashFirstAt :: BlockTable -> BlockHeight -> Maybe (BlockHash, Word64)
hashFirstAt t h = rowBytesAt t (fromIntegral h) >>= \(c, o) -> (\x -> (x, firstIn c o)) <$> hashIn c o

hashIn :: ByteString -> Int -> Maybe BlockHash
hashIn c o = either (const Nothing) Just (decodeSmall (BU.unsafeTake 32 (BU.unsafeDrop o c)))

-- | The height of the block of the main chain that holds the transaction
-- of a number: the newest block whose first number is not above it.
-- 'Nothing' for a number above every transaction of the table.
heightOfNumber :: BlockTable -> Word64 -> Maybe BlockHeight
heightOfNumber t n
  | t.size == 0 = Nothing
  | otherwise =
      let k = chunkOf 0 (VU.length t.starts - 1)
          c = V.unsafeIndex t.chunks k
          i = k * chunkRows + inChunk c 0 (BS.length c `quot` rowBytes - 1)
          last' = t.size - 1
       in case rowBytesAt t last' of
            Just (lc, o)
              | i == last',
                n >= firstIn lc o + fromIntegral (word32 lc (o + 40)) ->
                  Nothing
            _ -> Just (fromIntegral i)
  where
    -- the last chunk in [lo, hi] whose first number is at most n; lo's is
    -- (the genesis block's first number is 0)
    chunkOf !lo !hi
      | lo >= hi = lo
      | otherwise =
          let mid = (lo + hi + 1) `quot` 2
           in if VU.unsafeIndex t.starts mid <= n then chunkOf mid hi else chunkOf lo (mid - 1)
    -- the same for the rows of a chunk
    inChunk c !lo !hi
      | lo >= hi = lo
      | otherwise =
          let mid = (lo + hi + 1) `quot` 2
           in if firstIn c (mid * rowBytes) <= n then inChunk c mid hi else inChunk c lo (mid - 1)

firstIn :: ByteString -> Int -> Word64
firstIn c o = (fromIntegral (word32 c (o + 32)) `shiftL` 32) .|. fromIntegral (word32 c (o + 36))

-- | The table without its blocks above a height: those up to it.
truncateTable :: Int -> BlockTable -> BlockTable
truncateTable n t
  | n >= t.size = t
  | n <= 0 = emptyTable
  | otherwise =
      let full = (n - 1) `quot` chunkRows + 1
          lastRows = n - (full - 1) * chunkRows
          kept = V.take full t.chunks
          lastChunk = BS.take (lastRows * rowBytes) (V.last kept)
       in BlockTable n (V.snoc (V.init kept) lastChunk) (VU.take full t.starts)

-- | The table with blocks after its newest, in order of height. The last
-- chunk and the vector of chunks are copied, the other chunks shared.
appendRows :: [Row] -> BlockTable -> BlockTable
appendRows [] t = t
appendRows rows t =
  let partial
        | t.size `rem` chunkRows == 0 = Nothing
        | otherwise = Just (V.last t.chunks)
      kept = maybe t.chunks (const (V.init t.chunks)) partial
      new = BL.toStrict (BB.toLazyByteString (maybe mempty BB.byteString partial <> foldMap encodeRow rows))
      added = length rows
      fresh = slices new
   in BlockTable
        (t.size + added)
        (kept <> V.fromList fresh)
        (VU.take (V.length kept) t.starts <> VU.fromList [firstIn c 0 | c <- fresh])
  where
    slices bytes
      | BS.null bytes = []
      | otherwise = let (a, b) = BS.splitAt (chunkRows * rowBytes) bytes in BS.copy a : slices b

encodeRow :: Row -> BB.Builder
encodeRow r =
  BB.byteString (encodeSmall r.hash)
    <> BB.word64BE r.first
    <> BB.word32BE r.count
    <> BB.word32BE r.time
    <> files
    <> BB.word64BE r.slot
  where
    files = case r.files of
      Nothing -> BB.word32BE none <> BB.word32BE 0 <> BB.word32BE 0 <> BB.word32BE none <> BB.word32BE 0
      Just v ->
        BB.word32BE (w v.block.file)
          <> BB.word32BE (w v.block.offset)
          <> BB.word32BE (w v.block.size)
          <> case v.undo of
            Nothing -> BB.word32BE none <> BB.word32BE 0
            Just u -> BB.word32BE (w u.offset) <> BB.word32BE (w u.size)
    w :: Int -> Word32
    w = fromIntegral

none :: Word32
none = maxBound

decodeRow :: ByteString -> Int -> Maybe Row
decodeRow c o = do
  hash <- hashIn c o
  let file = word32 c (o + 48)
      undoAt = word32 c (o + 60)
      int = fromIntegral . word32 c
      files
        | file == none = Nothing
        | otherwise =
            Just
              BlockFileVal
                { block = Place (fromIntegral file) (int (o + 52)) (int (o + 56)),
                  undo =
                    if undoAt == none
                      then Nothing
                      else Just (Place (fromIntegral file) (fromIntegral undoAt) (int (o + 64)))
                }
      slot = (fromIntegral (word32 c (o + 68)) `shiftL` 32) .|. fromIntegral (word32 c (o + 72))
  return Row {hash, first = firstIn c o, count = word32 c (o + 40), time = word32 c (o + 44), files, slot}

word32 :: ByteString -> Int -> Word32
word32 c o =
  (b 0 `shiftL` 24) .|. (b 1 `shiftL` 16) .|. (b 2 `shiftL` 8) .|. b 3
  where
    b i = fromIntegral (BU.unsafeIndex c (o + i))
{-# INLINE word32 #-}
