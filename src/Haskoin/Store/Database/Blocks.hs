{-# LANGUAGE BangPatterns #-}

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
    hashAt,
    newest,
    heightOf,
    heightOfNumber,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe qualified as BU
import Data.Foldable (find)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sort)
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Codec (decodeSmall, encodeSmall)
import Haskoin.Store.Database.Records (BlockRecord (..), blockRecordSize, decodeBlockRecord)
import Prelude hiding (truncate)

-- | The blocks of the main chain from the genesis block up to a block.
data Blocks = Blocks
  { rows :: !Int,
    -- | the records, @chunkRows@ a chunk; the last chunk holds the rest
    chunks :: !(V.Vector ByteString),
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
noBlocks = Blocks {rows = 0, chunks = V.empty, sorted = VU.empty, added = IntMap.empty}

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
      return $
        settle
          Blocks
            { rows = b.rows + new,
              chunks = whole <> V.fromList (split (lastChunk <> bytes)),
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
       in b {rows = n, chunks = if rest == 0 then kept else V.snoc kept part}

-- | The record of the block at a height, if the chain has one.
at :: Blocks -> BlockHeight -> Maybe BlockRecord
at b height
  | inside b height = Just (either refused id (decodeBlockRecord (recordIn b (fromIntegral height))))
  | otherwise = Nothing
  where
    -- 'append' decoded these bytes
    refused e = error ("block at height " <> show height <> ": " <> e)

-- | The hash of the block at a height, if the chain has one.
hashAt :: Blocks -> BlockHeight -> Maybe BlockHash
hashAt b height
  | inside b height = Just (hashIn b (fromIntegral height))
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
heightOfNumber b n
  | b.rows == 0 || firstIn b 0 > n = Nothing
  | otherwise =
      let h = go 0 (b.rows - 1)
       in if n < firstIn b h + countIn b h then Just (fromIntegral h) else Nothing
  where
    -- the highest block whose first number is not above n
    go lo hi
      | lo >= hi = lo
      | otherwise =
          let mid = (lo + hi + 1) `div` 2
           in if firstIn b mid <= n then go mid hi else go lo (mid - 1)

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

-- | The first tx number in a record: after the header, the hash, the work
-- and three numbers of 4 bytes.
firstIn :: Blocks -> Int -> Word64
firstIn b h = number (BS.take 8 (BS.drop 156 (recordIn b h)))

-- | How many transactions a record says its block has: the 4 bytes before
-- its first tx number.
countIn :: Blocks -> Int -> Word64
countIn b h = number (BS.take 4 (BS.drop 152 (recordIn b h)))

-- | A number, most significant byte first.
number :: ByteString -> Word64
number = BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0

-- | The first 8 bytes of a hash, as a number. They are as good as random:
-- the zeros of the work are at the other end.
prefixOf :: BlockHash -> Int
prefixOf = fromIntegral . number . BS.take 8 . encodeSmall
