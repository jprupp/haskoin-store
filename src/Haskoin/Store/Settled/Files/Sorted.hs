{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Sorted
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the two sorted files of the index share: their records in blocks
-- of 4 kB, and the table of the first key of each block, which finds the
-- block of a key with no read of the disk.
--
-- == The problem
--
-- The file of transaction ids and the address file are sorted by a key,
-- and hold 1.5 billion records each. A search by halves in such a file is
-- 30 reads of the disk. The wallet asks about thousands of addresses in
-- one sync, most of them never used, so a lookup must cost one read,
-- whether the key is in the file or not.
--
-- == The design
--
-- A sorted file is its records one after the other, with nothing between
-- them and nothing around them. Each record starts with its key, of a
-- fixed size for the file. The records are cut in /blocks/: a block is a
-- run of whole records of 4,096 bytes at most ('blockSize'). The table
-- has one entry for each block: the key of its first record, and the
-- offset of the block in the file. It is held in memory whole.
--
-- A lookup is a search by halves in the table for the last block whose
-- first key is not above the key ('blockOf'), then one read of that block.
-- A key below the first key of the file needs no read at all.
--
-- Two cases bend the limit of 4,096 bytes:
--
-- * A record that is larger than a block is a block alone. The record of
--   a busy address is megabytes long. Its block starts with it, so one
--   read of 4,096 bytes at the offset of the block still gives its start.
-- * Records with the same key are never in two blocks: a block starts
--   with a record whose key differs from the one before. Two transactions
--   can share the first 8 bytes of their id, and one read must give both.
--   So the first keys of the blocks are all different, and rise. When a
--   record would take its block past the limit and has the key of the
--   record before it, the block ends before the first record of that
--   key. So a block has more than 4,096 bytes only when all its records
--   have one key.
--
-- == The rejected designs
--
-- * The first key of each 4,096 bytes of the file, at fixed offsets.
--   The entry needs no offset, and 2 bytes say where the first record of
--   the page starts: 14 bytes for an address entry and not 18. But a
--   record crosses a page boundary more often than not, a page inside a
--   long record has no first key, and the tables of two parts of a file
--   cannot be joined without the offset of the second part modulo 4,096.
--   The first build writes the parts of a file on several cores
--   ('concatKeys'): with blocks that start at a record, the table of a
--   part depends on nothing but the part.
-- * Records padded to the limits of the pages. The read of a block is
--   then one page of the system exactly, but the padding must be told
--   from a record, and a long record wastes half a page before and after
--   it.
-- * Only the first 8 bytes of an address key in the table. This saves
--   4 bytes for each entry, and a key that shares its first 8 bytes with
--   the first key of a block must then be searched in two blocks.
--
-- == Byte order and size
--
-- An entry is the key, then the offset in 6 bytes, most significant byte
-- first: a file can have 256 TB. The stored table ('storedKeys') is the
-- entries one after the other, and it is also the table in memory, so
-- loading it is one read with no decoding. The size of the file is not in
-- it: the manifest has it.
--
-- For mainnet at height 978,169 this is 18 bytes for each 4 kB of the
-- address file, 0.21 GB for its 48.8 GB, and 14 bytes for each 4,092
-- bytes of the file of transaction ids, 0.06 GB for its 17.9 GB.
module Haskoin.Store.Settled.Files.Sorted
  ( -- * The table of first keys
    FirstKeys,
    blockSize,
    keysBlockCount,
    keysEnd,

    -- * Building a table
    Filling,
    noRecords,
    addRecord,
    firstKeys,
    fixedKeys,
    concatKeys,

    -- * A table built part by part
    Seam,
    fileStart,
    seamEnd,
    partKeys,

    -- * A file from its records
    Stream (..),
    sortedStream,
    checkedStream,
    collect,

    -- * Records read from a file
    chunkRecords,
    mergeRecords,
    mergeFixed,

    -- * The stored table
    storedKeys,
    loadKeys,

    -- * Finding the block of a key
    Span (..),
    blockOf,
    blocksOfRange,
    bytesBelow,

    -- * A file read in parts
    cutsOf,
  )
where

import Control.Monad (unless, when)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, byteString, toLazyByteString, word16BE, word32BE)
import Data.ByteString.Lazy qualified as BL

-- | The most bytes of a block, unless one key alone has more: 4,096, the
-- size of a page of the system and of a block of most drives, so that the
-- read of a block is one read of the drive.
blockSize :: Int
blockSize = 4096

-- | Bytes of the offset of an entry.
offsetSize :: Int
offsetSize = 6

-- | The first offset that an entry cannot hold: 2^48.
offsetLimit :: Int
offsetLimit = 1 `shiftL` (8 * offsetSize)

-- | The table of the first keys of a sorted file: see the head of the
-- module.
data FirstKeys = FirstKeys
  { -- | the size of a key of the file, in bytes
    keySize :: !Int,
    -- | one entry for each block, in the order of the file: the first key
    -- of the block, then its offset
    entries :: !ByteString,
    -- | the size of the file in bytes: where its last block ends
    end :: !Int
  }
  deriving (Eq, Show)

-- | How many blocks a file has.
keysBlockCount :: FirstKeys -> Int
keysBlockCount keys = BS.length keys.entries `div` entrySize keys.keySize

-- | The size in bytes of the file of a table.
keysEnd :: FirstKeys -> Int
keysEnd keys = keys.end

-- | Bytes of an entry of a table with keys of this size.
entrySize :: Int -> Int
entrySize keySize = keySize + offsetSize

-- | The first key of a block of a table, from 0.
entryKey :: FirstKeys -> Int -> ByteString
entryKey keys block = BS.take keys.keySize (BS.drop (block * entrySize keys.keySize) keys.entries)

-- | The offset in the file of a block of a table, from 0.
entryOffset :: FirstKeys -> Int -> Int
entryOffset keys block =
  BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0 $
    BS.take offsetSize (BS.drop (block * entrySize keys.keySize + keys.keySize) keys.entries)

-- | One entry: a key, then the offset of its block.
entry :: ByteString -> Int -> Builder
entry key offset = byteString key <> word16BE (fromIntegral (offset `shiftR` 32)) <> word32BE (fromIntegral offset)

-- | The records of a file so far, as far as its table needs them. A
-- table is built by adding the records one by one, in the order of the
-- file: 'noRecords', 'addRecord' for each, then 'firstKeys'.
data Filling = Filling
  { keySize :: !Int,
    -- | the bytes of the records so far: where the next one starts
    written :: !Int,
    -- | where the last block starts
    blockStart :: !Int,
    -- | where the first record with the key of the last record starts
    keyStart :: !Int,
    -- | The key of the last record, in memory of its own. Empty before
    -- the first record.
    lastKey :: !ByteString,
    -- | The entries so far, 1,024 in each string, last first. A list of
    -- the entries one by one would take 100 bytes for each of the 12
    -- million blocks of the address file.
    packs :: ![ByteString],
    -- | the entries since the last pack, and their count
    loose :: !Builder,
    looseCount :: !Int,
    -- | the first record that was refused, if one was
    refused :: !(Maybe String)
  }

-- | No record yet, of a file with keys of this size.
noRecords :: Int -> Filling
noRecords keySize =
  Filling {keySize, written = 0, blockStart = 0, keyStart = 0, lastKey = BS.empty, packs = [], loose = mempty, looseCount = 0, refused = Nothing}

-- | One more record, from its key and its size in bytes.
--
-- A record whose block would pass 'blockSize' with it starts a block
-- when its key is not the key before it. When it has the key before it,
-- the block starts at the first record of that key, unless this is where
-- the block starts already. A key that is empty or not of the size of
-- the file, a record without a byte, and a key below the one before it
-- are refused: 'firstKeys' then gives the first of these errors, and no
-- table.
addRecord :: ByteString -> Int -> Filling -> Filling
addRecord key size filling
  | Just _ <- filling.refused = filling
  | BS.null key || BS.length key /= filling.keySize = refuse ("a key of " <> show (BS.length key) <> " bytes in a file with keys of " <> show filling.keySize)
  | size < 1 = refuse ("the record at offset " <> show filling.written <> " has no byte")
  | first = newKey (startBlock filling.written)
  | otherwise = case compare key filling.lastKey of
      LT -> refuse ("the record at offset " <> show filling.written <> " has a key below the key before it")
      EQ
        | passes && filling.keyStart > filling.blockStart -> (startBlock filling.keyStart) {written = end}
        | otherwise -> filling {written = end}
      GT
        | passes -> newKey (startBlock filling.written)
        | otherwise -> newKey filling
  where
    first = BS.null filling.lastKey
    end = filling.written + size
    passes = end - filling.blockStart > blockSize
    refuse why = filling {refused = Just why}
    -- The record is the first of its key
    newKey :: Filling -> Filling
    newKey f = f {written = end, keyStart = filling.written, lastKey = BS.copy key}
    -- An entry for a block that starts at this offset, with a record of
    -- this key
    startBlock :: Int -> Filling
    startBlock at = pack filling {blockStart = at, loose = filling.loose <> entry key at, looseCount = filling.looseCount + 1}

-- | Packs the loose entries when there are enough of them.
pack :: Filling -> Filling
pack filling
  | filling.looseCount < packed = filling
  | otherwise = filling {packs = run filling.loose : filling.packs, loose = mempty, looseCount = 0}

-- | How many entries a pack has.
packed :: Int
packed = 1024

-- | The bytes of a builder, in one string.
run :: Builder -> ByteString
run = BL.toStrict . toLazyByteString

-- | The table of the records that were added, or why there is none: a
-- record that 'addRecord' refused, or a file of 256 TB or more.
firstKeys :: Filling -> Either String FirstKeys
firstKeys filling = case filling.refused of
  Just why -> Left why
  Nothing -> do
    checkEnd filling.written
    pure FirstKeys {keySize = filling.keySize, entries = BS.concat (reverse (run filling.loose : filling.packs)), end = filling.written}

-- | Refuses the size of a file whose offsets do not fit in an entry.
checkEnd :: Int -> Either String ()
checkEnd end = when (end >= offsetLimit) (Left ("a sorted file of " <> show end <> " bytes is too large for its table"))

-- | The table of records of one fixed size that are in one string, each
-- with its key at its start. The answer is the one of 'addRecord' for
-- each record, and it costs one look for each block and not one for each
-- record: the first build has 1.5 billion transaction ids.
--
-- The records must be sorted by their key: this is not checked. Bytes
-- after the last whole record are not a record.
fixedKeys ::
  -- | the size of a key
  Int ->
  -- | the size of a record
  Int ->
  ByteString ->
  Either String FirstKeys
fixedKeys keySize recordSize records = do
  unless (keySize > 0 && keySize <= recordSize) (Left "the key of a record is not inside the record")
  checkEnd end
  pure FirstKeys {keySize, entries = run (foldMap startOf (takeWhile (< count) (iterate next 0))), end}
  where
    count = BS.length records `div` recordSize
    end = count * recordSize
    keyAt record = BS.take keySize (BS.drop (record * recordSize) records)
    startOf record = entry (keyAt record) (record * recordSize)
    -- How many records fit in a block
    fit = max 1 (blockSize `div` recordSize)
    sameAsBefore r = keyAt r == keyAt (r - 1)
    -- The first record of the block after the block that starts here: the
    -- one past a full block, or the first record of its key. When the
    -- whole block has that key, the first record of the next key.
    next record
      | past >= count = count
      | firstOfKey > record = firstOfKey
      | otherwise = until (\r -> r >= count || not (sameAsBefore r)) (+ 1) past
      where
        past = record + fit
        firstOfKey = until (\r -> r == record || not (sameAsBefore r)) (subtract 1) past

-- | The table of a file that is these parts one after the other, from
-- the table of each part. The first build writes the parts of a file on
-- several cores, and each part gives its table without the others.
--
-- Every key of a part must be above every key of the part before it.
-- What the tables show of this is checked: a part whose first key is not
-- above the first key of the last block before it is refused.
concatKeys ::
  -- | the size of a key
  Int ->
  [FirstKeys] ->
  Either String FirstKeys
concatKeys keySize parts = do
  unless (all (\part -> part.keySize == keySize) parts) (Left "the parts of a sorted file have keys of several sizes")
  unless (and (zipWith (<) (map snd limits) (map fst (drop 1 limits)))) $
    Left "the parts of a sorted file are not in the order of their keys"
  checkEnd end
  pure FirstKeys {keySize, entries = BS.concat (zipWith moved starts parts), end}
  where
    starts = scanl (+) 0 [part.end | part <- parts]
    end = last starts
    -- The entries of a part that starts at this offset of the file
    moved 0 part = part.entries
    moved start part = run (foldMap (\block -> entry (entryKey part block) (start + entryOffset part block)) [0 .. keysBlockCount part - 1])
    -- The first keys of the first and of the last block of each part
    -- that has a block
    limits = [(entryKey part 0, entryKey part (keysBlockCount part - 1)) | part <- parts, keysBlockCount part > 0]

-- | Where the table of a file stands between two parts of its records:
-- how many bytes the records before take, and where the last block
-- starts.
--
-- The first build makes the address file in parts, on several cores, and
-- the count of the parts depends on the memory of the machine.
-- 'concatKeys' starts a block at each part, so its table would depend on
-- the machine too. A seam carries the block that is open from one part
-- to the next: the table is then the one of 'addRecord' for every record
-- of the file, however the file is cut. The price is that the parts are
-- walked one after the other, record by record.
data Seam = Seam
  { -- | the bytes of the records so far
    recordsEnd :: !Int,
    -- | where the last block starts
    lastBlock :: !Int
  }
  deriving (Eq, Show)

-- | The seam before the first record of a file.
fileStart :: Seam
fileStart = Seam {recordsEnd = 0, lastBlock = 0}

-- | The bytes of the records before a seam: where the next part starts
-- in the file.
seamEnd :: Seam -> Int
seamEnd seam = seam.recordsEnd

-- | The entries of the blocks that start in the next part of a file,
-- and the seam after it. The entries of all the parts, one after the
-- other, are the stored table of the file ('storedKeys').
--
-- The part is whole records, each with its key at its start. The
-- function gives the size of the record that starts at an offset of the
-- part: it is called once for each record, so it must make no value.
--
-- Every key of the file must be above the key before it: this is not
-- checked, and the one who makes the records knows it. With such keys
-- the answer is the one of 'addRecord' for each record.
--
-- Refused: a record of no byte, or shorter than its key, or one that
-- passes the end of the part, and a file of 256 TB or more.
partKeys ::
  -- | the size of a key
  Int ->
  -- | the size of the record at an offset of the part
  (ByteString -> Int -> Int) ->
  Seam ->
  ByteString ->
  Either String (ByteString, Seam)
partKeys keySize sizeAt seam part = checkEnd (seam.recordsEnd + BS.length part) >> go 0 seam.lastBlock mempty
  where
    go :: Int -> Int -> Builder -> Either String (ByteString, Seam)
    go !at !blockStart entries
      | at >= BS.length part = Right (run entries, Seam {recordsEnd = seam.recordsEnd + at, lastBlock = blockStart})
      | size < max 1 keySize || at + size > BS.length part = Left ("the record at offset " <> show offset <> " of a sorted file is not whole")
      -- The first record of the file, or a record that would take its
      -- block past the limit
      | offset == 0 || offset + size - blockStart > blockSize = go (at + size) offset (entries <> entry (BS.take keySize (BS.drop at part)) offset)
      | otherwise = go (at + size) blockStart entries
      where
        size = sizeAt part at
        offset = seam.recordsEnd + at
{-# INLINE partKeys #-}

-- | A sorted file as it is written: its records in their order, then its
-- table. Whoever writes the file takes the records one by one, and holds
-- none of them: a pair of all the bytes and of the table would keep every
-- record in memory until the table is read.
data Stream
  = -- | the bytes of the next record of the file
    Record !ByteString Stream
  | -- | The end of the file, with its table, or with the reason why the
    -- records do not make a sorted file ('firstKeys').
    End !(Either String FirstKeys)

-- | The file of these records, which start with their key and are sorted
-- by it.
sortedStream ::
  -- | the size of a key
  Int ->
  [ByteString] ->
  Stream
sortedStream keySize = checkedStream keySize . map Right

-- | The file of these records, as 'sortedStream' makes it, or the first
-- failure among them: for records read from another file, or joined by
-- a rule that can find a defect. The file then ends with that failure.
checkedStream ::
  -- | the size of a key
  Int ->
  [Either String ByteString] ->
  Stream
checkedStream keySize = go (noRecords keySize)
  where
    go !filling [] = End (firstKeys filling)
    go _ (Left why : _) = End (Left why)
    go !filling (Right record : rest) = Record record (go (addRecord (BS.take keySize record) (BS.length record) filling) rest)

-- | The records of a file, in their order, from its bytes in chunks of any
-- size, as a lazy read gives them: a file larger than the memory is read
-- with a few chunks in memory at a time. A record larger than a chunk is
-- gathered from its chunks once, not grown chunk by chunk.
--
-- The size of a record comes from its first bytes: a positive size, 0
-- when the bytes are too few to say it, or a negative number when they
-- cannot start a record. Bytes that are not a record, and bytes at the
-- end that are not a whole record, end the list with a failure.
chunkRecords :: (ByteString -> Int) -> [ByteString] -> [Either String ByteString]
chunkRecords sizeOf = go 0 BS.empty
  where
    -- at: the offset in the file of the bytes that are left
    go :: Int -> ByteString -> [ByteString] -> [Either String ByteString]
    go !at left chunks
      | size > 0 && size <= BS.length left = Right (BS.take size left) : go (at + size) (BS.drop size left) chunks
      | size < 0 = [Left ("the bytes at offset " <> show at <> " of a sorted file are not a record")]
      | null chunks = if BS.null left then [] else [Left ("a sorted file ends inside the record at offset " <> show at)]
      | otherwise = let (more, rest) = gather (max size (BS.length left + 1) - BS.length left) chunks in go at (BS.concat (left : more)) rest
      where
        size = sizeOf left
    -- Chunks that hold at least so many bytes, or all of them
    gather :: Int -> [ByteString] -> ([ByteString], [ByteString])
    gather need = \case
      chunk : rest | need > 0 -> let (more, after) = gather (need - BS.length chunk) rest in (chunk : more, after)
      chunks -> ([], chunks)

-- | Records of a file and new records, both sorted by all their bytes, as
-- one sorted list: the records of a recent file after a fold. A failure
-- among the records of the file ends the list.
mergeRecords :: [Either String ByteString] -> [ByteString] -> [Either String ByteString]
mergeRecords old [] = old
mergeRecords [] new = map Right new
mergeRecords (Left why : _) _ = [Left why]
mergeRecords (Right first : old) (next : new)
  | next < first = Right next : mergeRecords (Right first : old) new
  | otherwise = Right first : mergeRecords old (next : new)

-- | Two runs of records of one size, each sorted by all its bytes, as one
-- sorted run: a part of the file of ids of the join of base and recent.
-- A record of the second run comes after an equal record of the first.
-- Bytes after the last whole record of a run are not a record.
--
-- The second run is the small one: the records of the first are copied
-- in runs, between the places of the records of the second, which a
-- search by halves finds. A merge record by record, as 'mergeRecords'
-- makes it, would make a value for each of the 1.5 billion ids of
-- mainnet.
mergeFixed ::
  -- | the size of a record
  Int ->
  ByteString ->
  ByteString ->
  ByteString
mergeFixed size first second = BS.concat (go 0 0)
  where
    count bytes = BS.length bytes `div` max 1 size
    firsts = count first
    recordOf bytes rank = BS.take size (BS.drop (rank * size) bytes)
    -- The pieces from this record of each run on
    go :: Int -> Int -> [ByteString]
    go !from !rank
      | rank >= count second = [BS.drop (from * size) (BS.take (firsts * size) first)]
      | otherwise =
          let record = recordOf second rank
              to = after record from firsts
           in BS.take ((to - from) * size) (BS.drop (from * size) first) : record : go to (rank + 1)
    -- The first record of the first run, from low to before high, that
    -- is above a record, or high when none is
    after record low high
      | low >= high = low
      | recordOf first middle <= record = after record (middle + 1) high
      | otherwise = after record low middle
      where
        middle = (low + high) `div` 2

-- | The bytes of a whole file and its table, in memory: for a part of a
-- file that the first build holds anyway, and for tests.
collect :: Stream -> Either String (ByteString, FirstKeys)
collect = go []
  where
    go records (Record record rest) = go (record : records) rest
    go records (End keys) = (,) (BS.concat (reverse records)) <$> keys

-- | The bytes of a table, as its file holds them: the entries, one after
-- the other.
storedKeys :: FirstKeys -> ByteString
storedKeys keys = keys.entries

-- | The table from the bytes of its file. The size of the sorted file
-- comes from the manifest.
--
-- A table that cannot be the one of the file is refused: bytes that are
-- not whole entries, a first block that is not at offset 0, and keys or
-- offsets that do not rise up to the end of the file.
loadKeys ::
  -- | the size of a key
  Int ->
  -- | the size of the sorted file, in bytes
  Int ->
  ByteString ->
  Either String FirstKeys
loadKeys keySize end entries = do
  unless (BS.length entries `mod` entrySize keySize == 0) (Left "a table of first keys does not end with an entry")
  checkEnd end
  let keys = FirstKeys {keySize, entries, end}
      count = keysBlockCount keys
      -- Where each block starts, and the end of the file after the last
      offsetAt block
        | block == count = end
        | otherwise = entryOffset keys block
      -- Each check walks the blocks by their number and keeps no list:
      -- a list of the 12 million blocks of mainnet, shared by two checks,
      -- held 0.5 GB while the index opened
      rising value = all (\block -> value block < value (block + 1))
  unless (count == 0 || entryOffset keys 0 == 0) (Left "the first block of a table of first keys is not at the start of the file")
  unless ((count == 0) == (end == 0)) (Left "a table of first keys and its file are not both empty")
  unless (rising offsetAt [0 .. count - 1]) (Left "the offsets of a table of first keys do not rise to the end of the file")
  unless (rising (entryKey keys) [0 .. count - 2]) (Left "the keys of a table of first keys do not rise")
  pure keys

-- | A range of the bytes of a file.
data Span = Span
  { offset :: !Int,
    size :: !Int
  }
  deriving (Eq, Show)

-- | The block that holds the records of a key, if the file has any: the
-- last block whose first key is not above the key. 'Nothing' when the key
-- is below the first key of the file, or the file is empty: the file then
-- has no record of the key, and nothing is read.
--
-- A block has 'blockSize' bytes at most, unless its first key alone has
-- more: see the head of the module.
blockOf :: FirstKeys -> ByteString -> Maybe Span
blockOf keys key
  | count == 0 || key < entryKey keys 0 = Nothing
  | otherwise = Just (spanOf (search 0 count))
  where
    count = keysBlockCount keys
    -- The last block whose first key is not above the key is from low,
    -- whose first key is not above it, to before high
    search low high
      | high - low <= 1 = low
      | entryKey keys middle <= key = search middle high
      | otherwise = search low middle
      where
        middle = (low + high) `div` 2
    spanOf block =
      let offset = entryOffset keys block
          next = if block + 1 < count then entryOffset keys (block + 1) else keys.end
       in Span {offset, size = next - offset}

-- | The blocks that hold the records of the keys from one to another,
-- both included, if the file has any: from the block of the first key,
-- or the first block of the file when the first key is below it, to the
-- block of the last key ('blockOf'), as one range of the file, so one
-- read. 'Nothing' when the last key is below the first key of the file,
-- or below the first key asked: the file then has no record in the range.
--
-- The keys of a range share their first bytes, as the short ids of
-- Blockchain.info do: the range is then one block or two, and rarely
-- more.
blocksOfRange :: FirstKeys -> ByteString -> ByteString -> Maybe Span
blocksOfRange keys low high
  | high < low = Nothing
  | otherwise = do
      last' <- blockOf keys high
      let start = maybe (entryOffset keys 0) (\first -> first.offset) (blockOf keys low)
      pure Span {offset = start, size = last'.offset + last'.size - start}

-- | The bytes at the start of whole records, such as a block that
-- 'blockOf' gives, whose keys are below a key: where the records of the
-- key start, or would start. With the block of the key, the offset of
-- the block plus these bytes is that place in the file.
--
-- The function gives the size of the record that starts at an offset of
-- the bytes, as for 'partKeys'. Refused: a record of no byte, or shorter
-- than its key, or one that passes the end of the bytes.
bytesBelow ::
  -- | the size of a key
  Int ->
  -- | the size of the record at an offset of the bytes
  (ByteString -> Int -> Int) ->
  -- | the key
  ByteString ->
  ByteString ->
  Either String Int
bytesBelow keySize sizeAt key records = go 0
  where
    go at
      | at >= BS.length records = Right at
      | size < max 1 keySize || at + size > BS.length records = Left ("the record at offset " <> show at <> " of a block of a sorted file is not whole")
      | BS.take keySize (BS.drop at records) >= key = Right at
      | otherwise = go (at + size)
      where
        size = sizeAt records at

-- | Where a file is cut into parts of so many bytes at least, the last
-- one shorter: the offset and the first key of the block that starts
-- each part after the first, in the order of the file. A part starts at
-- a block, so the records of a key are in one part, and the first key
-- of the part after it bounds the keys of a part.
cutsOf :: FirstKeys -> Int -> [(Int, ByteString)]
cutsOf keys size = go 0 1
  where
    count = keysBlockCount keys
    go from block
      | block >= count = []
      | entryOffset keys block - from >= max 1 size = (entryOffset keys block, entryKey keys block) : go (entryOffset keys block) (block + 1)
      | otherwise = go from (block + 1)
