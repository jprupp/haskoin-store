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
-- block that is gone finds nothing. The table never changes either. The
-- newest rows, those since the table was made, are searched one by one, and
-- 'indexed' makes the table again before they are many.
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
    newest,
    heightOf,
    heightOfNumber,
    Numbers (..),
    blockOfNumber,
    numbersAt,
    placesOf,
  )
where

import Control.Applicative ((<|>))
import Control.Exception (mask_)
import Control.Monad (forM_)
import Control.Monad.ST (runST)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe qualified as BU
import Data.Foldable (find)
import Data.Vector qualified as V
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
    -- | the first tx number of each chunk
    starts :: !(VU.Vector Word64),
    -- | how many blocks from the genesis block up 'table' finds
    covered :: !Int,
    -- | heights, each at the slot of its hash ('slotOf') or at the first free
    -- one after it; a third of the slots are 'free'
    table :: !(VU.Vector Word32)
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
noBlocks = Blocks {rows = 0, chunks = V.empty, starts = VU.empty, covered = 0, table = VU.singleton free}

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
  | otherwise = Right b {rows, chunks, starts = startsOf chunks}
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
       in b {rows = n, chunks, starts = startsOf chunks, covered = min n b.covered}

-- | The same blocks, with a table of all of them if more than 256 are
-- outside it: 'heightOf' looks at each of those. The work is that of all the
-- blocks, so it is for the end of an addition, not for each part of one.
indexed :: Blocks -> Blocks
indexed b
  | b.rows - b.covered <= 256 = b
  | otherwise = b {covered = b.rows, table}
  where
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

-- | The first tx number of each chunk. No chunk is empty.
startsOf :: V.Vector ByteString -> VU.Vector Word64
startsOf = VU.convert . V.map (`firstOf` 0)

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
            -- a header has its numbers least significant byte first
            time = byteSwap32 (word32At row 32),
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

inside :: Blocks -> BlockHeight -> Bool
inside b height = toInteger height < toInteger b.rows

-- | The newest block.
newest :: Blocks -> Maybe Row
newest b
  | b.rows == 0 = Nothing
  | otherwise = rowAt b (fromIntegral (b.rows - 1))

-- | The height of a block of the main chain, by its hash.
heightOf :: Blocks -> BlockHash -> Maybe BlockHeight
heightOf b hash = fromIntegral <$> (find isIt [b.covered .. b.rows - 1] <|> inTable (slotOf slots prefix))
  where
    prefix = prefixOf hash
    slots = VU.length b.table
    isIt height = prefixIn b height == prefix && hashIn b height == hash
    inTable slot
      | held == free = Nothing
      | height < b.covered && isIt height = Just height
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

-- | The tx numbers of the block at a height, if the chain has one.
numbersAt :: Blocks -> BlockHeight -> Maybe Numbers
numbersAt b height
  | inside b height =
      let (c, row) = fromIntegral height `divMod` chunkRows
          chunk = b.chunks V.! c
          first = firstOf chunk row
       in Just Numbers {height, first, end = first + countOf chunk row}
  | otherwise = Nothing

-- | The block of the main chain that holds a tx number: a search for its
-- chunk, then one inside the chunk. It reads two numbers of a row and
-- decodes nothing else: every row of a history or of a list of unspent
-- outputs asks for it.
blockOfNumber :: Blocks -> Word64 -> Maybe Numbers
blockOfNumber b n
  | b.rows == 0 || VU.unsafeIndex b.starts 0 > n = Nothing
  | n < end = Just Numbers {height = fromIntegral (c * chunkRows + row), first, end}
  | otherwise = Nothing
  where
    c = highest (VU.unsafeIndex b.starts) (VU.length b.starts - 1)
    chunk = V.unsafeIndex b.chunks c
    row = highest (firstOf chunk) (BS.length chunk `div` rowSize - 1)
    first = firstOf chunk row
    end = first + countOf chunk row
    -- the highest of the places from 0 whose number is not above n: that
    -- of 0 is not
    highest :: (Int -> Word64) -> Int -> Int
    highest numberOf = go 0
      where
        go !lo !hi
          | lo >= hi = lo
          | numberOf mid <= n = go mid hi
          | otherwise = go lo (mid - 1)
          where
            mid = (lo + hi + 1) `div` 2
    {-# INLINE highest #-}

-- | The height and the position in its block of each of some tx numbers, in
-- their order, or the first of them that no block holds.
--
-- It is made for the numbers of a history, newest first: most are in the
-- block of the number before them or in one of the few below it, which one
-- loop finds with no search. Any other number is searched for
-- ('blockOfNumber').
placesOf :: Blocks -> VU.Vector Word64 -> Either Word64 (VU.Vector (BlockHeight, Word32))
placesOf b numbers = runST $ do
  places <- VUM.unsafeNew count
  let go !i !block
        | i == count = Right <$> VU.unsafeFreeze places
        | n >= block.first && n < block.end = do
            VUM.unsafeWrite places i (block.height, fromIntegral (n - block.first))
            go (i + 1) block
        | otherwise = maybe (return (Left n)) (go i) (from (4 :: Int) block n)
        where
          n = VU.unsafeIndex numbers i
  go 0 Numbers {height = 0, first = 0, end = 0}
  where
    count = VU.length numbers
    -- the block of a number, down from another block or searched for
    from steps block n
      | n >= block.first && n < block.end = Just block
      | steps > 0 && n < block.first = numbersAt b (block.height - 1) >>= \below -> from (steps - 1) below n
      | otherwise = blockOfNumber b n

-- | The bytes of the row at a height that the blocks have.
rowIn :: Blocks -> Int -> ByteString
rowIn b h =
  let (chunk, row) = h `divMod` chunkRows
   in BS.take rowSize (BS.drop (row * rowSize) (b.chunks V.! chunk))

-- | The hash in the row at a height.
hashIn :: Blocks -> Int -> BlockHash
hashIn b h = case decodeSmall (BS.take 32 (rowIn b h)) of
  Right hash -> hash
  Left e -> error ("hash of the block at height " <> show h <> ": " <> e)

-- | The first 8 bytes of the hash in the row at a height, as 'prefixOf'
-- gives them.
prefixIn :: Blocks -> Int -> Word64
prefixIn b h = word64At (rowIn b h) 0

-- | The first tx number in a row of a chunk.
firstOf :: ByteString -> Int -> Word64
firstOf chunk row = word64At chunk (row * rowSize + 40)
{-# INLINE firstOf #-}

-- | How many transactions a row of a chunk says its block has: the 4 bytes
-- before its first tx number.
countOf :: ByteString -> Int -> Word64
countOf chunk row = word64At chunk (row * rowSize + 36) `shiftR` 32
{-# INLINE countOf #-}

-- | The first 8 bytes of a hash, as a number. They are as good as random:
-- the zeros of the work are at the other end.
prefixOf :: BlockHash -> Word64
prefixOf hash = word64At (encodeSmall hash) 0
