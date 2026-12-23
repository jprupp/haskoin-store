-- |
-- Module      : Haskoin.Store.Database.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the blocks of the main chain in memory
-- (the type t'Haskoin.Store.Database.Records.BlockRecord'), one a height, with the
-- height of each hash. Most reads of a transaction or of a page of a
-- history need its block, and find it here without a read of the folder.
--
-- A value of t'Blocks' never changes. Each view of the store holds the
-- blocks of its own step, and those of the next step share all but their
-- last chunk with them.
--
-- = Layout
--
-- The records stay in their bytes, @chunkRows@ of them a chunk, and each
-- chunk is one pinned byte string: the garbage collector never copies them
-- or looks inside. A record is decoded when it is read, and once when it is
-- added, so one that does not decode is refused there.
--
-- A hash is found by its first 8 bytes, as a number: in a sorted array
-- for most blocks, in a map for those added since the array was made. The
-- record at the height found says whether the hash is the one asked, so an
-- entry of a block that is gone finds nothing.
module Haskoin.Store.Database.Blocks
  ( Blocks,
    noBlocks,
    size,
    append,
    truncate,

    -- * Reading
    at,
    BodyBlock (..),
    bodyAt,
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

import Control.Monad.ST (runST)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe qualified as BU
import Data.Foldable (find)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sort)
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word32, Word64, byteSwap32)
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Codec (decodeSmall, encodeSmall)
import Haskoin.Store.Database.Records (BlockRecord (..), blockRecordSize, decodeBlockRecord, word64At)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))
import Prelude hiding (truncate)

-- | The blocks of the main chain from the genesis block up to a block.
data Blocks = Blocks
  { rows :: !Int,
    -- | the records, @chunkRows@ a chunk; the last chunk holds the rest
    chunks :: !(V.Vector ByteString),
    -- | the first tx number of each chunk
    starts :: !(VU.Vector Word64),
    -- | the start of the hash and the height of the blocks up to some
    -- height, in order
    sorted :: !(VU.Vector (Int, Int)),
    -- | the heights of the blocks added since, by the start of the hash
    added :: !(IntMap [Int])
  }

-- | Records in a chunk: 56 KiB of them, which is what a block copies.
chunkRows :: Int
chunkRows = 256

-- | No blocks: those of an empty folder.
noBlocks :: Blocks
noBlocks = Blocks {rows = 0, chunks = V.empty, starts = VU.empty, sorted = VU.empty, added = IntMap.empty}

-- | How many blocks: the height of the newest, plus one.
size :: Blocks -> Int
size b = b.rows

-- | Add the records of the next blocks, given in their bytes, or why they
-- are refused.
append :: ByteString -> Blocks -> Either String Blocks
append bytes b
  | BS.length bytes `mod` blockRecordSize /= 0 = Left ("records of blocks in " <> show (BS.length bytes) <> " bytes")
  | otherwise = do
      let new = BS.length bytes `div` blockRecordSize
          recordOf i = BU.unsafeTake blockRecordSize (BU.unsafeDrop (i * blockRecordSize) bytes)
      entries <- mapM (\i -> (\ !r -> (prefixOf r.hash, b.rows + i)) <$> named i (decodeBlockRecord (recordOf i))) [0 .. new - 1]
      let (whole, lastChunk) = case V.unsnoc b.chunks of
            Just (before, c) | BS.length c < chunkRows * blockRecordSize -> (before, c)
            _ -> (b.chunks, BS.empty)
          chunks = whole <> V.fromList (split (lastChunk <> bytes))
      return $
        settle
          Blocks
            { rows = b.rows + new,
              chunks,
              starts = startsOf chunks,
              sorted = b.sorted,
              added = foldl' (\m (k, h) -> IntMap.insertWith (<>) k [h] m) b.added entries
            }
  where
    named i = either (\e -> Left ("block at height " <> show (b.rows + i) <> ": " <> e)) Right
    split c
      | BS.null c = []
      | otherwise =
          -- a copy: a chunk does not hold the bytes that it was cut from
          let (this, rest) = BS.splitAt (chunkRows * blockRecordSize) c
           in BS.copy this : split rest

-- | Make the sorted array again when the map has grown to a part of it,
-- so that the map stays small and the work for each block does too.
settle :: Blocks -> Blocks
settle b
  | IntMap.size b.added <= 4096 + VU.length b.sorted `div` 4 = b
  | otherwise =
      b
        { sorted = VU.fromListN b.rows (sort [(prefixOf (hashIn b h), h) | h <- [0 .. b.rows - 1]]),
          added = IntMap.empty
        }

-- | The first so many blocks.
truncate :: Int -> Blocks -> Blocks
truncate n b
  | n >= b.rows = b
  | n <= 0 = noBlocks
  | otherwise =
      let (whole, rest) = n `divMod` chunkRows
          kept = V.take whole b.chunks
          part = BS.take (rest * blockRecordSize) (b.chunks V.! whole)
          chunks = if rest == 0 then kept else V.snoc kept part
       in b {rows = n, chunks, starts = startsOf chunks}

-- | The first tx number of each chunk. No chunk is empty.
startsOf :: V.Vector ByteString -> VU.Vector Word64
startsOf = VU.convert . V.map (`firstOf` 0)

-- | The record of the block at a height, if the chain has one.
at :: Blocks -> BlockHeight -> Maybe BlockRecord
at b height
  | inside b height = Just (either refused id (decodeBlockRecord (recordIn b (fromIntegral height))))
  | otherwise = Nothing
  where
    -- 'append' decoded these bytes
    refused e = error ("block at height " <> show height <> ": " <> e)

-- | What a read of the body of a transaction needs of its block.
data BodyBlock = BodyBlock
  { hash :: !BlockHash,
    -- | the time in its header
    time :: !Word32,
    -- | how many transactions it has
    count :: !Word32,
    -- | the number of its first output
    firstOutput :: !Word64,
    -- | where the node's files held it when it was added
    places :: !BlockFileVal
  }
  deriving (Eq, Show)

-- | The fields that a body needs of the block at a height, if the chain
-- has one. Each is read at its place in the record, which is as
-- 'Haskoin.Store.Database.Records.decodeBlockRecord' reads it, and the rest
-- of the record, the chain work among it, is not decoded.
bodyAt :: Blocks -> BlockHeight -> Maybe BodyBlock
bodyAt b height
  | inside b height =
      Just
        BodyBlock
          { hash = hashIn b (fromIntegral height),
            -- a header has its numbers least significant byte first
            time = byteSwap32 (word32At 68),
            count = word32At 152,
            firstOutput = word64At record 164,
            places =
              BlockFileVal
                { block = Place {file, offset = int 204, size = int 208},
                  undo = if BS.index record 220 == 0 then Nothing else Just Place {file, offset = int 212, size = int 216}
                }
          }
  | otherwise = Nothing
  where
    record = recordIn b (fromIntegral height)
    file = int 200
    int = fromIntegral . word32At
    word32At place = fromIntegral (word64At record (place - 4)) :: Word32

-- | The hash of the block at a height, if the chain has one.
hashAt :: Blocks -> BlockHeight -> Maybe BlockHash
hashAt b height
  | inside b height = Just (hashIn b (fromIntegral height))
  | otherwise = Nothing

-- | The number of the node's file that the record of the block at a height
-- names, if the chain has the block: four bytes of the record, and nothing
-- else of it is decoded.
fileAt :: Blocks -> BlockHeight -> Maybe Int
fileAt b height
  | inside b height = Just (fromIntegral (word64At (recordIn b (fromIntegral height)) 200 `shiftR` 32))
  | otherwise = Nothing

inside :: Blocks -> BlockHeight -> Bool
inside b height = toInteger height < toInteger b.rows

-- | The newest block.
newest :: Blocks -> Maybe BlockRecord
newest b
  | b.rows == 0 = Nothing
  | otherwise = at b (fromIntegral (b.rows - 1))

-- | The height of a block of the main chain, by its hash.
heightOf :: Blocks -> BlockHash -> Maybe BlockHeight
heightOf b hash = fromIntegral <$> find isIt (IntMap.findWithDefault [] prefix b.added <> inSorted)
  where
    prefix = prefixOf hash
    isIt h = h < b.rows && hashIn b h == hash
    inSorted = map snd . VU.toList . VU.takeWhile ((== prefix) . fst) $ VU.drop (lowest 0 (VU.length b.sorted)) b.sorted
    -- the first entry that is not below the prefix
    lowest lo hi
      | lo >= hi = lo
      | otherwise =
          let mid = (lo + hi) `div` 2
           in if fst (b.sorted VU.! mid) < prefix then lowest (mid + 1) hi else lowest lo mid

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
-- chunk, then one inside the chunk. It reads two numbers of a record and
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
    row = highest (firstOf chunk) (BS.length chunk `div` blockRecordSize - 1)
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

-- | The bytes of the record at a height below 'Haskoin.Store.Database.Blocks.size'.
recordIn :: Blocks -> Int -> ByteString
recordIn b h =
  let (chunk, row) = h `divMod` chunkRows
   in BS.take blockRecordSize (BS.drop (row * blockRecordSize) (b.chunks V.! chunk))

-- | The hash in a record: 32 bytes after the header of 80.
hashIn :: Blocks -> Int -> BlockHash
hashIn b h = case decodeSmall (BS.take 32 (BS.drop 80 (recordIn b h))) of
  Right hash -> hash
  Left e -> error ("hash of the block at height " <> show h <> ": " <> e)

-- | The first tx number in the record at a row of a chunk: after the
-- header, the hash, the work and three numbers of 4 bytes.
firstOf :: ByteString -> Int -> Word64
firstOf chunk row = word64At chunk (row * blockRecordSize + 156)
{-# INLINE firstOf #-}

-- | How many transactions the record at a row of a chunk says its block
-- has: the 4 bytes before its first tx number.
countOf :: ByteString -> Int -> Word64
countOf chunk row = word64At chunk (row * blockRecordSize + 152) `shiftR` 32
{-# INLINE countOf #-}

-- | A number, most significant byte first.
number :: ByteString -> Word64
number = BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0

-- | The first 8 bytes of a hash, as a number. They are as good as random:
-- the zeros of the work are at the other end.
prefixOf :: BlockHash -> Int
prefixOf = fromIntegral . number . BS.take 8 . encodeSmall
