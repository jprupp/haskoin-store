-- |
-- Module      : Haskoin.Store.Database.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of the main chain in memory: of each a t'Row', the part of its
-- record (the type t'Haskoin.Store.Database.Records.BlockRecord') that the
-- reads of transactions and histories need, with the height of each hash.
-- Those reads find the block here without a read of the folder. What a row
-- lacks (the header, the work, the sizes and the amounts) is read from the
-- folder, in the view that the rows were made of:
-- 'Haskoin.Store.Database.Chain.recordAt'.
--
-- A value of t'Blocks' never changes. Each view of the store holds the
-- blocks of its own step, and those of the next step share all but their
-- last chunk with them.
--
-- = Layout
--
-- A row is 'rowSize' bytes, copied from the record as they are, and
-- 'chunkRows' of them are a chunk, which is one byte string. A full chunk
-- never changes, and its memory comes from @malloc@: it does not count as
-- live in the heap, which GHC lets grow in proportion to what is live. The
-- last chunk is made again with each block, so it stays in the heap, where
-- its garbage counts and brings the next collection closer.
--
-- A hash is found in a table of heights, by its first 8 bytes. The row at a
-- height found says whether the hash is the one asked, so an entry of a
-- block that is gone finds nothing.
--
-- A tx number is found by a second table, of the height of the block at
-- every number that is a multiple of a power of two (its marks): the block
-- of a number is that of the mark before it, that of the mark after it, or
-- between the two. There are at most as many marks as blocks.
--
-- The tables never change either. The newest rows, those since the tables
-- were made, are searched by themselves, and 'indexed' makes the tables
-- again before they are many.
module Haskoin.Store.Database.Blocks
  ( Blocks,
    noBlocks,
    size,
    append,
    truncate,
    indexed,
    chunkRows,
    rowSize,

    -- * Reading
    Row (..),
    rowAt,
    hashAt,
    fileAt,
    timeAt,
    newest,
    heightOf,
    heightOfNumber,
    Numbers (..),
    noNumbers,
    within,
    blockOfNumber,
    numbersAt,
    outputsAt,
    placesOf,
  )
where

import Control.Exception (mask_)
import Control.Monad (forM_)
import Control.Monad.ST (runST)
import Data.Bits (unsafeShiftL, unsafeShiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe qualified as BU
import Data.Foldable (find)
import Data.Vector.Strict qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word32, Word64, Word8, byteSwap32)
import Foreign.Marshal.Alloc (mallocBytes)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Codec (decodeSmall, encodeSmall)
import Haskoin.Store.Database.Records (blockRecordSize, word64At)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))
import System.IO.Unsafe (unsafePerformIO)
import Prelude hiding (truncate)

-- | The blocks of the main chain from the genesis block up to a block.
data Blocks = Blocks
  { rows :: !Int,
    -- | the rows, 'chunkRows' a chunk; the last chunk holds the rest
    chunks :: !(V.Vector ByteString),
    -- | how many blocks from the genesis block up the two tables below find
    covered :: !Int,
    -- | heights, each at the slot of its hash ('slotOf') or at the first free
    -- one after it; a third of the slots are 'free'
    table :: !(VU.Vector Word32),
    -- | at each place @k@ the height of the highest block whose first tx
    -- number is not above @k * 2 ^ apart@. The heights are those of the
    -- chain that the marks were made of: they hold below 'covered'
    marks :: !(VU.Vector Word32),
    -- | the power of two between the numbers of two marks
    apart :: !Int
  }

-- | Rows in a chunk: 81 KiB of them, which is the most that a block copies.
chunkRows :: Int
chunkRows = 1024

-- | Bytes of a row: 81.
--
-- +------+------+-----------------------------------------------+--------------+
-- | Byte | Size | Field                                         | In a record  |
-- +======+======+===============================================+==============+
-- | 0    | 32   | hash                                          | 80           |
-- +------+------+-----------------------------------------------+--------------+
-- | 32   | 4    | time of the header, least significant first   | 68           |
-- +------+------+-----------------------------------------------+--------------+
-- | 36   | 4    | tx count                                      | 152          |
-- +------+------+-----------------------------------------------+--------------+
-- | 40   | 16   | first tx number, first output number (8 each) | 156          |
-- +------+------+-----------------------------------------------+--------------+
-- | 56   | 4    | output count                                  | 172          |
-- +------+------+-----------------------------------------------+--------------+
-- | 60   | 12   | block place: file, offset, size               | 200          |
-- +------+------+-----------------------------------------------+--------------+
-- | 72   | 8    | undo place: offset, size                      | 212          |
-- +------+------+-----------------------------------------------+--------------+
-- | 80   | 1    | 1 if there is an undo record, else 0          | 220          |
-- +------+------+-----------------------------------------------+--------------+
rowSize :: Int
rowSize = 81

-- | Write the row of a record ('rowSize').
writeRow :: Ptr Word8 -> Ptr Word8 -> IO ()
writeRow record row = forM_ [(80, 0, 32), (68, 32, 4), (152, 36, 24), (200, 60, 21)] $ \(from, to, bytes) ->
  copyBytes (row `plusPtr` to) (record `plusPtr` from) bytes

-- | No blocks: those of an empty folder.
noBlocks :: Blocks
noBlocks = Blocks {rows = 0, chunks = V.empty, covered = 0, table = VU.singleton free, marks = VU.empty, apart = 0}

-- | How many blocks: the height of the newest, plus one.
size :: Blocks -> Int
size b = b.rows

-- | Add the next blocks, given their records in their bytes, or why they
-- are refused: as 'Haskoin.Store.Database.Records.decodeBlockRecord' refuses
-- one, by its size or by what it says of its undo record.
append :: ByteString -> Blocks -> Either String Blocks
append bytes b
  | BS.length bytes `mod` blockRecordSize /= 0 = Left ("records of blocks in " <> show (BS.length bytes) <> " bytes")
  | Just i <- find ((> 1) . undoFlag) [0 .. new - 1] =
      Left $
        "block at height " <> show (b.rows + i) <> ": " <> show (undoFlag i) <> " for whether it has an undo record"
  | otherwise = Right b {rows, chunks}
  where
    new = BS.length bytes `div` blockRecordSize
    undoFlag i = BS.index bytes (i * blockRecordSize + 220)
    rows = b.rows + new
    whole = b.rows `div` chunkRows
    chunks = V.take whole b.chunks <> V.generate ((rows + chunkRows - 1) `div` chunkRows - whole) (chunkAt . (+ whole))
    -- the rows that the blocks have of it, then those of the records
    chunkAt c = make ((end - start) * rowSize) $ \to -> do
      forM_ (b.chunks V.!? c) $ \before ->
        BU.unsafeUseAsCStringLen before $ \(from, size') -> copyBytes to (castPtr from) size'
      BU.unsafeUseAsCString bytes $ \from ->
        forM_ [max start b.rows .. end - 1] $ \h ->
          writeRow (from `plusPtr` ((h - b.rows) * blockRecordSize)) (to `plusPtr` ((h - start) * rowSize))
      where
        start = c * chunkRows
        end = min rows (start + chunkRows)
        make = if end - start == chunkRows then outsideHeap else BI.unsafeCreate

-- | A byte string of a size in memory from @malloc@, which is freed when
-- nothing holds it any more, given what writes its bytes.
outsideHeap :: Int -> (Ptr Word8 -> IO ()) -> ByteString
outsideHeap bytes write = unsafePerformIO . mask_ $ do
  memory <- mallocBytes bytes
  write memory
  BU.unsafePackMallocCStringLen (castPtr memory, bytes)

-- | The first so many blocks.
truncate :: Int -> Blocks -> Blocks
truncate n b
  | n >= b.rows = b
  | n <= 0 = noBlocks
  | otherwise =
      let (whole, rest) = n `divMod` chunkRows
          kept = V.take whole b.chunks
          part = BS.take (rest * rowSize) (b.chunks V.! whole)
          chunks = if rest == 0 then kept else V.snoc kept part
       in b {rows = n, chunks, covered = min n b.covered}

-- | The same blocks, with tables of all of them if more than 256 are
-- outside the tables: 'heightOf' looks at each of those. The work is that of
-- all the blocks, so it is for the end of an addition, not for each part of
-- one.
indexed :: Blocks -> Blocks
indexed b
  | b.rows - b.covered <= 256 = b
  | otherwise = b {covered = b.rows, table, marks, apart}
  where
    lastFirst = firstAt b (b.rows - 1)
    apart = until (\power -> lastFirst `unsafeShiftR` power < fromIntegral b.rows) (+ 1) 0
    marks = VU.unfoldrExactN (fromIntegral (lastFirst `unsafeShiftR` apart) + 1) next (0, 0)
    next (!mark, !from) = (fromIntegral height, (mark + 1, height))
      where
        height = climb from
        climb h
          | h + 1 < b.rows && firstAt b (h + 1) <= mark `unsafeShiftL` apart = climb (h + 1)
          | otherwise = h
    table = VU.create $ do
      slots <- VUM.replicate (b.rows + b.rows `div` 2 + 1) free
      let put height slot =
            VUM.read slots slot >>= \held ->
              if held == free
                then VUM.write slots slot (fromIntegral height)
                else put height (after (VUM.length slots) slot)
      forM_ [0 .. b.rows - 1] $ \height -> put height (slotOf (VUM.length slots) (prefixIn b height))
      return slots

-- | A slot of the table that holds no height.
free :: Word32
free = maxBound

-- | The slot of a hash in a table of so many, by its first 8 bytes
-- ('prefixOf').
slotOf :: Int -> Word64 -> Int
slotOf slots prefix = fromIntegral (prefix `rem` fromIntegral slots)

-- | The slot after another in a table of so many.
after :: Int -> Int -> Int
after slots slot = if slot + 1 == slots then 0 else slot + 1

-- | What the memory holds of a block. Its fields are those of its record,
-- the type t'Haskoin.Store.Database.Records.BlockRecord'.
data Row = Row
  { hash :: !BlockHash,
    -- | the time in its header
    time :: !Word32,
    -- | how many transactions it has
    count :: !Word32,
    -- | the number of its first transaction
    first :: !Word64,
    -- | the number of its first output
    firstOutput :: !Word64,
    -- | how many outputs it has, of all its transactions
    outputCount :: !Word32,
    -- | where the node's files held it when it was added
    places :: !BlockFileVal
  }
  deriving (Eq, Show)

-- | The block at a height, if the chain has one.
rowAt :: Blocks -> BlockHeight -> Maybe Row
rowAt b height
  | inside b height =
      Just
        Row
          { hash = hashIn b (fromIntegral height),
            time = timeIn row,
            count = word32At row 36,
            first = word64At row 40,
            firstOutput = word64At row 48,
            outputCount = word32At row 56,
            places =
              BlockFileVal
                { block = Place {file, offset = int 64, size = int 68},
                  undo = if BS.index row 80 == 0 then Nothing else Just Place {file, offset = int 72, size = int 76}
                }
          }
  | otherwise = Nothing
  where
    row = rowIn b (fromIntegral height)
    file = int 60
    int = fromIntegral . word32At row

-- | The four bytes of a row from a place that is not in its first four.
word32At :: ByteString -> Int -> Word32
word32At row place = fromIntegral (word64At row (place - 4))

-- | The hash of the block at a height, if the chain has one.
hashAt :: Blocks -> BlockHeight -> Maybe BlockHash
hashAt b height
  | inside b height = Just (hashIn b (fromIntegral height))
  | otherwise = Nothing

-- | The number of the node's file that the row of the block at a height
-- names, if the chain has the block: four bytes of the row, and nothing
-- else of it is decoded.
fileAt :: Blocks -> BlockHeight -> Maybe Int
fileAt b height
  | inside b height = Just (fromIntegral (word32At (rowIn b (fromIntegral height)) 60))
  | otherwise = Nothing

-- | The time in the header of the block at a height, if the chain has the
-- block.
timeAt :: Blocks -> BlockHeight -> Maybe Word32
timeAt b height
  | inside b height = Just $! timeIn (rowIn b (fromIntegral height))
  | otherwise = Nothing

-- | The time in a row. A header has its numbers least significant byte
-- first.
timeIn :: ByteString -> Word32
timeIn row = byteSwap32 (word32At row 32)

inside :: Blocks -> BlockHeight -> Bool
inside b height = toInteger height < toInteger b.rows

-- | The newest block.
newest :: Blocks -> Maybe Row
newest b
  | b.rows == 0 = Nothing
  | otherwise = rowAt b (fromIntegral (b.rows - 1))

-- | The height of a block of the main chain, by its hash.
heightOf :: Blocks -> BlockHash -> Maybe BlockHeight
heightOf b hash = newer (b.rows - 1)
  where
    -- the block asked for is most often the newest
    newer height
      | height < b.covered = inTable (slotOf slots prefix)
      | isIt height = Just $! fromIntegral height
      | otherwise = newer (height - 1)
    prefix = prefixOf hash
    slots = VU.length b.table
    isIt height = prefixIn b height == prefix && hashIn b height == hash
    inTable slot
      | held == free = Nothing
      | height < b.covered && isIt height = Just $! fromIntegral height
      | otherwise = inTable (after slots slot)
      where
        held = b.table VU.! slot
        height = fromIntegral held

-- | The height of the block of the main chain that holds a tx number.
heightOfNumber :: Blocks -> Word64 -> Maybe BlockHeight
heightOfNumber b n = (.height) <$> blockOfNumber b n

-- | A block as the search for a tx number finds it.
data Numbers = Numbers
  { height :: !BlockHeight,
    -- | the number of its first transaction
    first :: !Word64,
    -- | the number after that of its last
    end :: !Word64
  }
  deriving (Eq, Show)

-- | The numbers of no block: no number is within them.
noNumbers :: Numbers
noNumbers = Numbers {height = 0, first = 0, end = 0}

-- | The tx numbers of the block at a height, if the chain has one.
numbersAt :: Blocks -> BlockHeight -> Maybe Numbers
numbersAt b height
  | inside b height = Just $! numbersIn b (fromIntegral height)
  | otherwise = Nothing

-- | The number of the first output of the block at a height, and how many
-- outputs it has, if the chain has one.
outputsAt :: Blocks -> BlockHeight -> Maybe (Word64, Word32)
outputsAt b height
  | inside b height =
      let row = rowIn b (fromIntegral height)
          !first = word64At row 48
          !outputs = word32At row 56
       in Just (first, outputs)
  | otherwise = Nothing

-- | The block of the main chain that holds a tx number. It reads two
-- numbers of a row and decodes nothing else: every row of a history or of a
-- list of unspent outputs asks for it.
blockOfNumber :: Blocks -> Word64 -> Maybe Numbers
blockOfNumber b n
  | b.rows > 0, found <- numbersIn b (highestUpTo b n), n `within` found = Just found
  | otherwise = Nothing

-- | Whether a tx number is of a block.
within :: Word64 -> Numbers -> Bool
within n block = n >= block.first && n < block.end
{-# INLINE within #-}

-- | The height of the highest block whose first tx number is not above a
-- number, or 0 if that of no block is. There must be a block.
--
-- It is between the heights of the marks on each side of the number, which
-- are the same or next to each other where blocks are full. A mark at the
-- top of the blocks covered or above it says only that the block is not
-- below the top: the chain of the marks ended there, or had other blocks.
highestUpTo :: Blocks -> Word64 -> Int
highestUpTo b n = go (min top (markAt mark)) (if above < top then above else b.rows - 1)
  where
    mark = n `unsafeShiftR` b.apart
    above = markAt (mark + 1)
    top = max 0 (b.covered - 1)
    markAt k
      | k < fromIntegral (VU.length b.marks) = fromIntegral (VU.unsafeIndex b.marks (fromIntegral k))
      | otherwise = top
    go !lo !hi
      | lo >= hi = lo
      | firstAt b middle <= n = go middle hi
      | otherwise = go lo (middle - 1)
      where
        middle = (lo + hi + 1) `div` 2

-- | The height and the position in its block of each of some tx numbers, in
-- their order, or the first of them that no block holds.
--
-- It is made for the numbers of a history, which are in order: a number is
-- looked for in the block of the number before it, and searched for
-- ('highestUpTo') only when it is of another.
placesOf :: Blocks -> VU.Vector Word64 -> Either Word64 (VU.Vector (BlockHeight, Word32))
placesOf b numbers = runST $ do
  places <- VUM.unsafeNew count
  let go !i !block
        | i == count = Right <$> VU.unsafeFreeze places
        | n `within` block = do
            VUM.unsafeWrite places i (block.height, fromIntegral (n - block.first))
            go (i + 1) block
        | b.rows > 0, found <- numbersIn b (highestUpTo b n), n `within` found = go i found
        | otherwise = return (Left n)
        where
          n = VU.unsafeIndex numbers i
  go 0 noNumbers
  where
    count = VU.length numbers

-- | The bytes of the row at a height that the blocks have.
rowIn :: Blocks -> Int -> ByteString
rowIn b h = BS.take rowSize (BS.drop (rowStart h) (chunkOf b h))

-- | The chunk of a height that the blocks have, and where in it the row of
-- a height starts.
chunkOf :: Blocks -> Int -> ByteString
chunkOf b h = V.unsafeIndex b.chunks (h `div` chunkRows)
{-# INLINE chunkOf #-}

rowStart :: Int -> Int
rowStart h = (h `mod` chunkRows) * rowSize
{-# INLINE rowStart #-}

-- | The hash in the row at a height.
hashIn :: Blocks -> Int -> BlockHash
hashIn b h = case decodeSmall (BS.take 32 (rowIn b h)) of
  Right hash -> hash
  Left e -> error ("hash of the block at height " <> show h <> ": " <> e)

-- | The first 8 bytes of the hash in the row at a height, as 'prefixOf'
-- gives them.
prefixIn :: Blocks -> Int -> Word64
prefixIn b h = word64At (chunkOf b h) (rowStart h)

-- | The first tx number in the row at a height.
firstAt :: Blocks -> Int -> Word64
firstAt b h = word64At (chunkOf b h) (rowStart h + 40)
{-# INLINE firstAt #-}

-- | The tx numbers in the row at a height: the count is the 4 bytes before
-- the first.
numbersIn :: Blocks -> Int -> Numbers
numbersIn b h = Numbers {height = fromIntegral h, first, end = first + count}
  where
    first = firstAt b h
    count = word64At (chunkOf b h) (rowStart h + 36) `unsafeShiftR` 32
{-# INLINE numbersIn #-}

-- | The first 8 bytes of a hash, as a number. They are as good as random:
-- the zeros of the work are at the other end.
prefixOf :: BlockHash -> Word64
prefixOf hash = word64At (encodeSmall hash) 0
