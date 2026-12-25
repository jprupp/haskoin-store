-- |
-- Module      : Haskoin.Store.Settled.Build.ScanFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that the scan of a bootstrap writes ("Haskoin.Store.Bootstrap"):
-- where each one is, and what its records are.
--
-- == The files
--
-- All but @txs.dat@ are temporary: the later steps of the bootstrap read them and
-- delete them, and the bootstrap deletes the folder at its end. The folder
-- of the build holds the index files and a folder of steps:
--
-- > INDEX/txs.dat                 the place of each transaction
-- > BUILD/scan/txids.dat          the start of the id of each transaction
-- > BUILD/scan/fees-large.dat     the fees that 4 bytes do not hold
-- > BUILD/scan/totals.dat         the totals of each block
-- > BUILD/scan/spends/00000.dat   the spend records of a range of heights
-- > BUILD/scan/fundings/00000.dat the outputs with an address of a block file
-- > BUILD/scan/facts/00000.dat    what the blocks of a block file need for their rows
-- > BUILD/scan/settled.dat        the undo records of the blocks of doubts
--
-- * @txs.dat@ and @txids.dat@ are flat: the record of a transaction is
--   at 8 times its number. A record of @txs.dat@ is a
--   t'Haskoin.Store.Settled.Scan.BuildRecord.TxPlace', and one of
--   @txids.dat@ the first 8 bytes of an id.
-- * @totals.dat@ is flat too: the record of a block is at 52 times its
--   height, a t'Haskoin.Store.Settled.Scan.BuildRecord.BlockResult'.
-- * A file of spends holds whole records, in no order, 28 bytes each
--   ('paidSpendSize'): a spend record of 24 bytes, as
--   "Haskoin.Store.Settled.Scan.BuildRecord" lays it out, every number
--   with its most significant byte first, then the fee of the transaction
--   that spends, in 4 bytes ('shortFees'). The history of an address
--   needs that fee with the spend, and carrying it here saves a read of
--   it at a random place for each spend of the chain.
-- * A fee of 2^32 - 1 satoshis or more (some 42.9 coins) does not fit in
--   its 4 bytes, and is in @fees-large.dat@ ('LargeFees'), which is
--   always there, and is empty but for its first line on most chains.
-- * A file of fundings holds the 68-byte address records of the outputs
--   of one block file ('fundingsFile'), and a file of facts the
--   t'Haskoin.Store.Bootstrap.Blocks.BlockFacts' of its blocks
--   ('factsFile'): the spread and the rows of the blocks read them by
--   block file.
-- * @settled.dat@ is there only when the chain has a block of a doubt
--   ('Haskoin.Store.NodeFiles.ChainMap.Doubt'): it names the undo record
--   that the scan chose for each such block, a t'SettledUndo'.
--
-- The file of a range of heights holds the spend records of the outputs
-- that the blocks of the range made, whichever block spends them.
--
-- == What the step leaves
--
-- A t'Marker' says what the scan wrote: the later steps take the counts
-- and the ranges from it, and never from a plan that they
-- would compute again.
--
-- This module names the files and lays out their records;
-- "Haskoin.Store.Settled.Build.Scan" writes them.
module Haskoin.Store.Settled.Build.ScanFiles
  ( -- * Where the files are
    ScanFolders (..),
    ScanSettings (..),
    scanFolder,
    txsFile,
    txIdsFile,
    largeFeesFile,
    totalsFile,
    fundingsFile,
    factsFile,
    spendsFolder,
    spendsFile,
    paidSpendSize,

    -- * The fees
    LargeFees,
    shortFees,
    feeFrom,
    encodeLargeFees,
    decodeLargeFees,
    readLargeFees,

    -- * The undo records of the doubts
    SettledUndo (..),
    settledFile,
    encodeSettled,
    decodeSettled,
    readSettled,

    -- * What the step leaves
    Marker (..),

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
import Data.Bytewise (getLE, putByteString, putLE, runGet, runPut)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, byteSwap32)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (castPtr)
import Foreign.Storable (Storable (..))
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Store.Settled.Build.ScanPlan (Machine)
import Haskoin.Store.Settled.Scan.BuildRecord (SpendRecord, TxFee (..))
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

-- | What the scan and the join are given: their folders, and the
-- processors, the memory and the open files that they may use.
data ScanSettings = ScanSettings
  { folders :: !ScanFolders,
    machine :: !Machine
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

-- | The fees that do not fit in the 4 bytes of 'shortFees'.
largeFeesFile :: ScanFolders -> FilePath
largeFeesFile folders = scanFolder folders </> "fees-large.dat"

-- | The fees that 4 bytes do not hold, by transaction number.
type LargeFees = IntMap Word64

-- | The fees in 4 bytes of transactions that follow
-- each other, from the number of the first, and those of them that are
-- large. A record is the fee, least significant byte first, or 2^32 - 1
-- for a fee of that or more.
shortFees :: Int -> VS.Vector TxFee -> (VS.Vector Word32, LargeFees)
shortFees firstTx fees = (VS.map short fees, IntMap.fromDistinctAscList (VS.ifoldr' listed [] fees))
  where
    short (TxFee fee)
      | isLarge fee = maxBound
      | otherwise = leastFirst (fromIntegral fee)
    listed i (TxFee fee) later
      | isLarge fee = (firstTx + i, fee) : later
      | otherwise = later
    isLarge fee = fee >= fromIntegral (maxBound :: Word32)

-- | The fee of the transaction of this number, from its record as the
-- machine reads it. 'Nothing' for a record of a large fee that is not in
-- 'LargeFees'.
feeFrom :: LargeFees -> Int -> Word32 -> Maybe Word64
feeFrom large number record
  | record == maxBound = IntMap.lookup number large
  | otherwise = Just (fromIntegral (leastFirst record))
{-# INLINE feeFrom #-}

-- | Turns a number of the machine to one with its least significant byte
-- first, and back.
leastFirst :: Word32 -> Word32
leastFirst = case targetByteOrder of
  LittleEndian -> id
  BigEndian -> byteSwap32
{-# INLINE leastFirst #-}

-- | The first bytes of the file of the large fees.
largeFeesMagic :: ByteString
largeFeesMagic = "haskoin-store large fees 1\n"

-- | The bytes of the file of the large fees: the name and the version of
-- the file, as a line of text, then 12 bytes for each: the number of the
-- transaction (4) and its fee (8), least significant byte first.
encodeLargeFees :: LargeFees -> ByteString
encodeLargeFees large = runPut $ do
  putByteString largeFeesMagic
  mapM_ (\(number, fee) -> putLE @Word32 (fromIntegral number) >> putLE fee) (IntMap.toAscList large)

-- | The large fees from the bytes of their file, or why the bytes are not
-- such a file.
decodeLargeFees :: ByteString -> Either String LargeFees
decodeLargeFees bytes
  | not (largeFeesMagic `BS.isPrefixOf` bytes) = Left "not a file of large fees of this version"
  | BS.length records `mod` 12 /= 0 = Left "the file of the large fees is cut"
  | otherwise = IntMap.fromList <$> runGet (replicateM (BS.length records `div` 12) record) records
  where
    records = BS.drop (BS.length largeFeesMagic) bytes
    record = (,) . fromIntegral <$> getLE @Word32 <*> getLE @Word64

-- | The large fees of a build folder, or why they cannot be read. The
-- file is always there after step 2.
readLargeFees :: ScanFolders -> IO (Either String LargeFees)
readLargeFees folders = do
  bytes <- try (BS.readFile (largeFeesFile folders)) :: IO (Either IOException ByteString)
  pure (first show bytes >>= decodeLargeFees)

-- | The totals of the blocks, by height.
totalsFile :: ScanFolders -> FilePath
totalsFile folders = scanFolder folders </> "totals.dat"

-- | The undo record that step 2 chose for a block of a doubt
-- ('Haskoin.Store.NodeFiles.ChainMap.Doubt'), which is not always the one
-- that the map of the chain gives the block.
--
-- The map cannot tell which of the records of a doubt is the one of a
-- block, and only a scan of the block can
-- ("Haskoin.Store.Settled.Build.Doubt"). The table of blocks of the index
-- names the undo record of each block, and step 3 writes it from the
-- map, so step 2 leaves it what it found.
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
  mapM_
    (\record -> putLE record.height >> mapM_ (putLE @Word32 . fromIntegral) [record.offset, record.size])
    records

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
      height <- getLE @Word32
      [offset, size] <- replicateM 2 (fromIntegral <$> getLE @Word32)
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

-- | The fundings of the blocks of a block file of the node, by its
-- number: the address records of the scan
-- (@struct haskoin_store_scan_address@), in the order of the heights of
-- their blocks. The spread reads them with the spenders of the same
-- outputs ("Haskoin.Store.Bootstrap.Rows").
fundingsFile :: ScanFolders -> Int -> FilePath
fundingsFile folders file = scanFolder folders </> "fundings" </> printf "%05d.dat" file

-- | What the scan learns of each block of a block file of the node, by
-- its number, for the rows of the blocks ("Haskoin.Store.Bootstrap.Blocks").
factsFile :: ScanFolders -> Int -> FilePath
factsFile folders file = scanFolder folders </> "facts" </> printf "%05d.dat" file

-- | The folder of the files of the spend records.
spendsFolder :: ScanFolders -> FilePath
spendsFolder folders = scanFolder folders </> "spends"

-- | Bytes of a record of a file of spends: a spend record, then the fee
-- of its spender ('shortFees').
paidSpendSize :: Int
paidSpendSize = sizeOf (undefined :: SpendRecord) + 4

-- | The spend records of a range of heights, by its rank, from 0, each
-- with the fee of its spender.
spendsFile :: ScanFolders -> Int -> FilePath
spendsFile folders range = spendsFolder folders </> printf "%05d.dat" range

-- | What a complete step 2 leaves for the steps after it.
data Marker = Marker
  { -- | the height of the last block that was scanned
    tipHeight :: !BlockHeight,
    -- | The hash of that block: the chain that the files describe. A
    -- later step works on the chain that ends there, and on no other.
    tipHash :: !BlockHash,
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
    spendCounts :: !(VU.Vector Int)
  }
  deriving (Eq, Show)

-- | The records of the bytes of a file that holds whole records of one
-- kind, such as a file of spends: a copy. 'Nothing' when the bytes are not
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
