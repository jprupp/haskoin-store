{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.ScanFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that step 2 of the first build writes: where each one is,
-- what its records are, and the marker that says that the step is
-- complete.
--
-- == The files
--
-- Step 2 writes one file of the index, at its final place, and
-- temporary files, which the later steps read and then delete. The
-- temporary files are in the folder @scan@ of the build folder, which
-- can be on another drive than the index:
--
-- > INDEX/txs.dat                 the place of each transaction
-- > BUILD/scan/txids.dat          the start of the id of each transaction
-- > BUILD/scan/totals.dat         the totals of each block
-- > BUILD/scan/spends/00000.dat   the spend records of a range of heights
-- > BUILD/scan/fundings/00000.dat the funding records of a bucket of keys
-- > BUILD/scan/histories/00000.dat  the history records of the same bucket
-- > BUILD/scan/settled.dat        the undo records of the blocks of doubts
-- > BUILD/scan/complete           the marker
--
-- * @txs.dat@ and @txids.dat@ are flat: the record of a transaction is
--   at 8 times its number. A record of @txs.dat@ is a
--   t'Haskoin.Store.Settled.Scan.BuildRecord.TxPlace', and one of @txids.dat@
--   the first 8 bytes of an id.
-- * @totals.dat@ is flat too: the record of a block is at 48 times its
--   height, a t'Haskoin.Store.Settled.Scan.BuildRecord.BlockResult'.
-- * A bucket file holds whole records of its kind, in no order: 20 bytes
--   for a spend record, 28 for a funding record and 16 for a history
--   record ('recordSize'), as "Haskoin.Store.Settled.Scan.BuildRecord" lays
--   them out, every number with its most significant byte first. The
--   sort kernel sorts a bucket by the first bytes of its records.
-- * @settled.dat@ is there only when the chain has a block of a doubt
--   ('Haskoin.Validation.NodeFiles.ChainMap.Doubt'): it names the undo record
--   that the scan chose for each such block, a t'SettledUndo'.
--
-- The file of a bucket of keys with rank N of C holds the records whose
-- key starts with 4 bytes that, read as a number, times C, divided by
-- 2^32, give N ('Haskoin.Store.Settled.Kernel.Route.Even'). So the buckets in
-- their order hold the keys in their order. The file of a range of
-- heights holds the spend records of the outputs that the blocks of the
-- range made, whichever block spends them.
--
-- == The marker
--
-- The t'Marker' is written last, when every other file is complete and
-- on the drive. It says which chain was scanned and how: the later
-- steps take the counts, the buckets and the ranges from it, and never
-- from a plan that they would compute again, since the memory that is
-- given to the build can change between two runs. It has the count of
-- the records of each bucket file, so a later step knows the size of
-- its work, and sees a file that is not the one that was written. It
-- has the digest of the places of the chain in the node's files, so a
-- later run sees a node that was reindexed
-- ("Haskoin.Store.Settled.Build.Tip").
--
-- The first build deletes the temporary files of the step when no step
-- needs them any more, a t'ScanPart' at a time. The marker then says
-- which parts are gone: it is written again before the files are
-- deleted ('Haskoin.Store.Settled.Build.Scan.releaseParts').
--
-- This module is pure, but for the read of the marker.
-- "Haskoin.Store.Settled.Build.Scan" writes the files.
module Haskoin.Store.Settled.Build.ScanFiles
  ( -- * Where the files are
    ScanFolders (..),
    scanFolder,
    txsFile,
    txIdsFile,
    totalsFile,
    markerFile,
    RecordKind (..),
    kinds,
    recordSize,
    kindFolder,
    bucketFile,
    bucketFileSizes,

    -- * The undo records of the doubts
    SettledUndo (..),
    settledFile,
    encodeSettled,
    decodeSettled,
    readSettled,

    -- * The parts that the build deletes
    ScanPart (..),
    partPaths,
    partFiles,
    partName,

    -- * The marker
    Marker (..),
    encodeMarker,
    decodeMarker,
    readMarker,

    -- * Records read back
    storedRecords,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (replicateM)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Serialize (Get, Put, get, getByteString, getWord32le, getWord64le, getWord8, put, putByteString, putWord32le, putWord64le, putWord8, runGet, runPut)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (castPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Store.Settled.Build.Drive (readDecoded)
import Haskoin.Store.Settled.Build.Marker (markerBytes, markerFields)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Store.Settled.Scan.BuildRecord (idPrefixSize)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import Text.Printf (printf)

-- | The two folders of a first build.
data ScanFolders = ScanFolders
  { -- | the folder of the index, where the settled files are
    index :: !FilePath,
    -- | The folder of the temporary files of the build. It can be the
    -- folder of the index, or a folder of another drive, which takes
    -- most of the writes away from the drive of the index.
    build :: !FilePath
  }
  deriving (Eq, Show)

-- | The folder of the temporary files of step 2: @scan@ in the build
-- folder. Nothing else writes there.
scanFolder :: ScanFolders -> FilePath
scanFolder folders = folders.build </> "scan"

-- | The file of transactions of the index, which step 2 writes at its
-- final place.
txsFile :: ScanFolders -> FilePath
txsFile folders = folders.index </> "txs.dat"

-- | The starts of the ids, by transaction number.
txIdsFile :: ScanFolders -> FilePath
txIdsFile folders = scanFolder folders </> "txids.dat"

-- | The totals of the blocks, by height.
totalsFile :: ScanFolders -> FilePath
totalsFile folders = scanFolder folders </> "totals.dat"

-- | The marker of a complete step 2.
markerFile :: ScanFolders -> FilePath
markerFile folders = scanFolder folders </> "complete"

-- | The undo record that step 2 chose for a block of a doubt
-- ('Haskoin.Validation.NodeFiles.ChainMap.Doubt'), which is not always the one
-- that the map of the chain gives the block.
--
-- The map cannot tell which of the records of a doubt is the one of a
-- block, and only a scan of the block can
-- ("Haskoin.Store.Settled.Build.Doubt"). The table of blocks of the index
-- names the undo record of each block, and step 3 writes it from the
-- map, so step 2 leaves it what it found. Rejected: a second scan of
-- these blocks by step 3, which would be the code of step 2 again.
data SettledUndo = SettledUndo
  { -- | the height of the block
    height :: !BlockHeight,
    -- | where its undo data starts in the undo file that has the number
    -- of its block file
    offset :: !Int,
    -- | the bytes of its undo data, without the checksum
    size :: !Int
  }
  deriving (Eq, Show)

-- | The undo records of the blocks of doubts. Step 2 writes the file
-- only when the chain has such a block: no file says that the map is
-- right for every block.
settledFile :: ScanFolders -> FilePath
settledFile folders = scanFolder folders </> "settled.dat"

-- | The first bytes of the file of the settled undo records.
settledMagic :: ByteString
settledMagic = "haskoin-store settled 1\n"

-- | The bytes of the file of the settled undo records: the name and the
-- version of the file, as a line of text, then 12 bytes for each
-- record: the height, the offset and the size, 4 bytes each, least
-- significant byte first.
encodeSettled :: [SettledUndo] -> ByteString
encodeSettled records = runPut $ do
  putByteString settledMagic
  mapM_ (\record -> putWord32le record.height >> mapM_ (putWord32le . fromIntegral) [record.offset, record.size]) records

-- | The settled undo records from the bytes of their file, or why the
-- bytes are not such a file.
decodeSettled :: ByteString -> Either String [SettledUndo]
decodeSettled bytes
  | not (settledMagic `BS.isPrefixOf` bytes) = Left "not a file of settled undo records of this version"
  | BS.length records `mod` 12 /= 0 = Left "the file of the settled undo records is cut"
  | otherwise = runGet (replicateM (BS.length records `div` 12) record) records
  where
    records = BS.drop (BS.length settledMagic) bytes
    record = do
      height <- getWord32le
      [offset, size] <- replicateM 2 (fromIntegral <$> getWord32le)
      pure SettledUndo {height, offset, size}

-- | The settled undo records of a build folder: none when step 2 wrote
-- no file, and why a file that is there cannot be read.
readSettled :: ScanFolders -> IO (Either String [SettledUndo])
readSettled folders = do
  there <- doesFileExist path
  if not there
    then pure (Right [])
    else do
      bytes <- try (BS.readFile path) :: IO (Either IOException ByteString)
      pure (first show bytes >>= decodeSettled)
  where
    path = settledFile folders

-- | The three kinds of record that go to bucket files.
data RecordKind
  = -- | by the range of the height of the output that is spent
    Spends
  | -- | by the bucket of the address key
    Fundings
  | -- | by the bucket of the address key
    Histories
  deriving (Eq, Show, Enum, Bounded)

-- | The three kinds.
kinds :: [RecordKind]
kinds = [minBound .. maxBound]

-- | Bytes of a record of a kind.
recordSize :: RecordKind -> Int
recordSize = \case
  Spends -> 20
  Fundings -> 28
  Histories -> 16

-- | The folder of the bucket files of a kind.
kindFolder :: ScanFolders -> RecordKind -> FilePath
kindFolder folders kind = scanFolder folders </> name
  where
    name = case kind of
      Spends -> "spends"
      Fundings -> "fundings"
      Histories -> "histories"

-- | The file of a bucket of a kind, by the rank of the bucket, from 0.
bucketFile :: ScanFolders -> RecordKind -> Int -> FilePath
bucketFile folders kind bucket = kindFolder folders kind </> printf "%05d.dat" bucket

-- | The bucket files of a kind, each with its count of bytes, from the
-- count of records of each bucket that the marker gives.
bucketFileSizes :: ScanFolders -> RecordKind -> VU.Vector Int -> [(FilePath, Int)]
bucketFileSizes folders kind counts = [(bucketFile folders kind bucket, recordSize kind * count) | (bucket, count) <- zip [0 ..] (VU.toList counts)]

-- | A part of the temporary files of step 2 that the first build
-- deletes as soon as the steps that read it are complete, before the
-- index is: 72 GB of spend records and 12 GB of @txids.dat@ on mainnet,
-- which leave room for the files of steps 5 and 4
-- ("Haskoin.Store.Settled.Build.FirstBuild"). The other temporary files go
-- when the index is complete.
data ScanPart
  = -- | the spend records, which step 3 reads
    SpendRecords
  | -- | @txids.dat@, the starts of the ids, which steps 3 and 5 read
    IdStarts
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The files and the folders of a part.
partPaths :: ScanFolders -> ScanPart -> [FilePath]
partPaths folders = \case
  SpendRecords -> [kindFolder folders Spends]
  IdStarts -> [txIdsFile folders]

-- | The files of a part, each with the count of bytes that the marker
-- gives it: for a step that looks at its inputs before it starts.
partFiles :: ScanFolders -> Marker -> ScanPart -> [(FilePath, Int)]
partFiles folders marker = \case
  SpendRecords -> bucketFileSizes folders Spends marker.spendCounts
  IdStarts -> [(txIdsFile folders, idPrefixSize * marker.transactions)]

-- | What a part is, for a message.
partName :: ScanPart -> String
partName = \case
  SpendRecords -> "the spend records of the scan"
  IdStarts -> "the starts of the transaction ids of the scan"

-- | What a complete step 2 leaves for the steps after it.
--
-- A marker says only what is there. When the build deletes a part of
-- the temporary files, it first writes the marker again with that part
-- in 'released', and only then deletes the files: a step that needs the
-- part sees in the marker that it is gone, before it deletes anything
-- of its own.
data Marker = Marker
  { -- | the height of the last block that was scanned
    tipHeight :: !BlockHeight,
    -- | The hash of that block: the chain that the files describe. A
    -- later step works on the chain that ends there, and on no other.
    tipHash :: !BlockHash,
    -- | The SHA-256 of the places of the blocks and of the undo records
    -- of the chain in the node's files
    -- ('Haskoin.Store.Settled.Build.Tip.chainPlaces'), which a reindex of the
    -- node changes.
    places :: !ByteString,
    -- | the transactions of the chain: the records of @txs.dat@ and of
    -- @txids.dat@
    transactions :: !Int,
    -- | the inputs of the chain, those of the coinbases too
    inputs :: !Int,
    -- | the outputs of the chain: the records that @spenders.dat@ will
    -- have
    outputs :: !Int,
    -- | The first height of each range of heights, rising, from 0. A
    -- range ends before the next one starts, and the last one at the
    -- tip.
    heightRanges :: !(VU.Vector BlockHeight),
    -- | the records in the file of each range of heights
    spendCounts :: !(VU.Vector Int),
    -- | The funding records in the file of each bucket of keys. The
    -- count of the buckets is the length.
    fundingCounts :: !(VU.Vector Int),
    -- | the history records in the file of each bucket of keys, which
    -- are the same buckets
    historyCounts :: !(VU.Vector Int),
    -- | the buckets that the plan gives step 5 for the ids
    idBuckets :: !Int,
    -- | the parts of the temporary files that the build deleted, in
    -- their order, each once
    released :: ![ScanPart]
  }
  deriving (Eq, Show)

-- | The first bytes of a marker: what the file is, and the version of
-- its layout. Version 2 has the places of the chain and the parts that
-- were deleted, and comes with the file of the settled undo records: a
-- build folder of version 1 is scanned again.
magic :: ByteString
magic = "haskoin-store scan 2\n"

-- | The bytes of a marker: the name and the version of the file, as a
-- line of text, then each field in its order. A number is 8 bytes and a
-- height 4, least significant byte first, a hash is its 32 bytes, and a
-- list starts with its count in 4 bytes. A part is one byte: 0 for the
-- spend records, 1 for @txids.dat@.
encodeMarker :: Marker -> ByteString
encodeMarker marker = markerBytes magic $ do
  putWord32le marker.tipHeight
  put marker.tipHash
  putByteString marker.places
  mapM_ number [marker.transactions, marker.inputs, marker.outputs]
  list putWord32le marker.heightRanges
  mapM_ (list number) [marker.spendCounts, marker.fundingCounts, marker.historyCounts]
  number marker.idBuckets
  list putWord8 (VU.fromList (map (fromIntegral . fromEnum) marker.released))
  where
    number :: Int -> Put
    number = putWord64le . fromIntegral
    list :: (VU.Unbox a) => (a -> Put) -> VU.Vector a -> Put
    list one items = putWord32le (fromIntegral (VU.length items)) >> VU.mapM_ one items

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, bytes after the end, or
-- a part that is not one.
decodeMarker :: ByteString -> Either String Marker
decodeMarker = markerFields magic "step 2" $ do
  tipHeight <- getWord32le
  tipHash <- get
  places <- getByteString 32
  [transactions, inputs, outputs] <- replicateM 3 number
  heightRanges <- list getWord32le
  [spendCounts, fundingCounts, historyCounts] <- replicateM 3 (list number)
  idBuckets <- number
  released <- mapM part . VU.toList =<< list getWord8
  pure Marker {tipHeight, tipHash, places, transactions, inputs, outputs, heightRanges, spendCounts, fundingCounts, historyCounts, idBuckets, released}
  where
    number :: Get Int
    number = fromIntegral <$> getWord64le
    list :: (VU.Unbox a) => Get a -> Get (VU.Vector a)
    list one = getWord32le >>= \count -> VU.replicateM (fromIntegral count) one
    part :: Word8 -> Get ScanPart
    part byte
      | fromIntegral byte <= fromEnum (maxBound :: ScanPart) = pure (toEnum (fromIntegral byte))
      | otherwise = fail "the marker names a part of the files that is not one"

-- | The marker of the build folder, if step 2 is complete there:
-- 'Nothing' when there is no marker, or when its file does not decode,
-- which a marker of another version of the indexer does not.
readMarker :: ScanFolders -> IO (Maybe Marker)
readMarker folders = readDecoded decodeMarker (markerFile folders)

-- | The records of the bytes of a file that holds whole records of one
-- kind, such as a bucket file: a copy. 'Nothing' when the bytes are not
-- a whole count of records. For a file that fits in memory twice.
storedRecords :: forall a. (Storable a) => ByteString -> Maybe (VS.Vector a)
storedRecords bytes
  | BS.length bytes `mod` size /= 0 = Nothing
  | otherwise = Just . unsafePerformIO $ do
      records <- VSM.new (BS.length bytes `div` size)
      unsafeUseAsCStringLen bytes $ \(source, count) ->
        VSM.unsafeWith records (\target -> copyBytes (castPtr target) source count)
      VS.unsafeFreeze records
  where
    size = sizeOf (undefined :: a)
