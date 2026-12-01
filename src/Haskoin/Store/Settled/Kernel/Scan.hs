{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Kernel.Scan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scanner kernel in C, @cbits\/haskoin_store_scan.c@: where each
-- transaction of a block starts and ends, and its id, straight from the
-- bytes of a block file. Also the mask of the files of the node, taken
-- off in place.
--
-- == The problem
--
-- The first build reads about 770 GB of blocks. It needs the place, the
-- sizes, the counts and the id of each transaction, and nothing else of
-- it. A decoder that builds each transaction as a value allocates for
-- every input and every script. The kernel steps over the fields and
-- hashes the bytes where they are. Its header says what it accepts and
-- refuses, and "Haskoin.Store.Settled.Scan.Reference" is the slow function that
-- it must agree with.
--
-- == One call for a whole file
--
-- 'scanBlocks' scans every wanted block of a block file in one call: the
-- caller gives the bytes of the file, unmasked, and the place and the
-- count of transactions of each block, which the map of the chain has.
-- The records of all the blocks are one array, whose size is known before
-- the call from the counts. 'scanBlock' is the same call for one block,
-- and 'withBlockScans' the same call with an array that is freed at once.
--
-- The blocks of a call are independent. A block that the node is still
-- writing is refused with a t'ScanError', and the others are scanned.
--
-- == The proof of a scan
--
-- A scan gives the merkle root that it computed from the ids. The caller
-- compares it with the root of the header that the map of the chain has
-- for the block: when they are equal, every id is right. The kernel does
-- not compare, because the header that deserves trust is the one whose
-- hash linked it to the chain, and not the 80 bytes that were just read
-- with the block, which nothing has checked at that moment.
--
-- == The foreign calls
--
-- The two calls are @safe@. A scan of a block file of 128 MB takes about
-- a tenth of a second. An @unsafe@ call keeps its capability for all that
-- time, and the garbage collector must stop every capability before it
-- runs: with one scan on each core, every thread of the program would
-- wait at each collection for the longest scan to end. A @safe@ call
-- gives the capability back first. It costs about a tenth of a
-- microsecond more for each call, which is nothing for a call that does
-- the work of a file, and little for a block.
--
-- During a @safe@ call the collector can run, and it moves the memory
-- that is not pinned. Every pointer given to the kernel is to pinned
-- memory: the bytes of a strict 'ByteString', memory from
-- 'mallocForeignPtrArray', 'allocaArray' and 'withArrayLen', and memory
-- of the C heap from 'mallocArray', which the collector never moves.
-- Never give
-- these calls the bytes of an unpinned array, such as a
-- 'Data.ByteString.Short.ShortByteString'.
module Haskoin.Store.Settled.Kernel.Scan
  ( -- * Scanning blocks
    scanBlock,
    scanBlocks,
    withBlockScans,
    BlockPlace (..),
    recordCount,
    ScanError (..),
    Refusal (..),

    -- * The mask of the files
    unmask,
    unmaskInPlace,

    -- * The structures of the kernel
    -- $structures
    KernelPlace (..),
    kernelPlace,
    KernelBlock (..),
    scanError,
  )
where

import Control.Exception (bracket)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (scanl')
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CSize (..))
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrArray, newForeignPtr_, withForeignPtr)
import Foreign.Marshal.Alloc (free)
import Foreign.Marshal.Array (allocaArray, mallocArray, peekArray, withArrayLen)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Validation.NodeFiles (XorKey)
import Haskoin.Validation.NodeFiles qualified as BlockFiles
import Haskoin.Store.Settled.Scan.Record
import System.IO.Unsafe (unsafePerformIO)

-- | A block to scan: where it is in the bytes that are given with it,
-- and the count of its transactions. Both come from the map of the chain.
data BlockPlace = BlockPlace
  { -- | the offset of the first byte of the block, its header
    offset :: !Int,
    -- | the size of the block in bytes
    size :: !Int,
    -- | the count of transactions that the block must have
    txCount :: !Int
  }
  deriving (Eq, Show)

-- $structures
-- The structures of the C header that both scans share, for
-- "Haskoin.Store.Settled.Kernel.ScanRecords", the binding of the scan with
-- records. Nothing else needs them.

-- | A block that the kernel refused.
data ScanError = ScanError
  { refusal :: !Refusal,
    -- | The offset of the field that is wrong or cut: in the block, or in
    -- the undo data for a refusal that names the undo data. The size of
    -- the block for 'Mutated' and 'WrongRoot', and 0 for a block that
    -- was not read: 'OutsideBuffer', 'UndoOutsideBuffer', 'UndoChecksum',
    -- 'TxNumberOverflow', and 'WrongTxCount' for a count that no block of
    -- this size can have.
    offset :: !Int
  }
  deriving (Eq, Show)

-- | Why bytes are not a block. The order is the one of
-- @enum haskoin_store_scan_status@ of the C header, from 1.
data Refusal
  = -- | the block ends inside a field
    Truncated
  | -- | A compact size is not in its shortest form, or is above the
    -- 33,554,432 of Bitcoin Core.
    BadCompactSize
  | -- | The count of transactions is not the one that was given, or the
    -- one that was given is 0 or more than a block of this size can hold.
    WrongTxCount
  | -- | a transaction has no input
    NoInput
  | -- | a transaction has no output
    NoOutput
  | -- | A transaction has the witness flag and no witness on any input:
    -- "Superfluous witness record" in Bitcoin Core.
    NoWitness
  | -- | A transaction has flags that Bitcoin Core does not know: "Unknown
    -- transaction optional data".
    UnknownFlags
  | -- | bytes are left after the last transaction
    TrailingBytes
  | -- | Two equal ids, or two equal nodes, are side by side in the merkle
    -- tree: a block with transactions twice, which has the merkle root of
    -- the block without the copies (CVE-2012-2459).
    Mutated
  | -- | the amounts of the outputs of the block, or its fees, do not sum
    -- in 64 bits
    AmountOverflow
  | -- | the place of the block is not inside the bytes
    OutsideBuffer
  | -- | The records do not fit in their arrays. The bindings size the
    -- arrays from the blocks, so they never give this.
    NoRoom
  | -- | The place of the undo record, with its checksum, is not inside
    -- the bytes of the undo file. From here to 'UndoAmountOverflow', the
    -- undo record is what is wrong, the offset is one of the undo data,
    -- and only the scan with records gives the refusal.
    UndoOutsideBuffer
  | -- | The checksum of the undo record is not the one of its undo data
    -- after the hash of the block before: a record that is damaged, or
    -- that the node is writing, or the record of another block.
    UndoChecksum
  | -- | the undo data ends inside a field
    UndoTruncated
  | -- | A number of the undo data does not fit in its field, or a compact
    -- size is not in its shortest form or is above 33,554,432.
    UndoBadNumber
  | -- | The undo data has not one entry for each transaction but the
    -- coinbase, or a block with such transactions has no undo record.
    UndoTxCount
  | -- | An entry of the undo data has not one output for each input of
    -- its transaction: the record of a rival block, when its checksum is
    -- right.
    UndoInputCount
  | -- | bytes are left after the last entry of the undo data
    UndoTrailingBytes
  | -- | A spent output has a height of 0: undo data that Bitcoin Core
    -- wrote before version 0.15, which gives no height for most outputs.
    -- The first build needs the height: such a node must be reindexed.
    UndoNoHeight
  | -- | a spent output has a height above the one of the block
    UndoHeightAbove
  | -- | the amounts of the outputs that a transaction spends do not sum
    -- in 64 bits
    UndoAmountOverflow
  | -- | A transaction pays more than the outputs that it spends: the
    -- amounts of the undo data are not those of this block.
    NegativeFee
  | -- | A transaction of the block would have a number above
    -- 4,294,967,294: the largest number of 32 bits is kept free.
    TxNumberOverflow
  | -- | The merkle root of the ids is not the one that was given with the
    -- block: a byte of a transaction is not the one that the header
    -- commits to. Only the scan with records compares the roots.
    WrongRoot
  deriving (Eq, Show, Enum, Bounded)

-- | The scan of the bytes of one block that must have this count of
-- transactions.
scanBlock :: Int -> ByteString -> Either ScanError BlockScan
scanBlock txCount bytes = case scanBlocks bytes [BlockPlace 0 (BS.length bytes) txCount] of
  result : _ -> result
  -- Never: one place gives one result
  [] -> Left (ScanError OutsideBuffer 0)

-- | The scans of blocks of one buffer, in one call of the kernel: the
-- bytes of a block file, unmasked, and the blocks to scan. The results
-- are in the order of the places.
--
-- The records of all the blocks are in one array, and each t'BlockScan'
-- has a part of it: see 'txs'.
scanBlocks :: ByteString -> [BlockPlace] -> [Either ScanError BlockScan]
scanBlocks bytes places = unsafePerformIO $ do
  -- Pinned, as the call is safe, and freed with the last scan that
  -- shares it
  records <- mallocForeignPtrArray (capacity asked)
  scanInto records bytes asked
  where
    asked = map kernelPlace places

-- | 'scanBlocks' for the scan of a whole block file: the records are in
-- memory that the garbage collector does not manage, which is freed as
-- soon as the action ends. The action must keep nothing of the scans
-- after it ends, not even a part of a t'BlockScan': evaluate what it
-- keeps first.
--
-- Why: the records of a block file take up to 52 bytes for each 60
-- bytes of the file, about 115 MB for a file of 134 MB. Memory of the
-- collector that a scan held while a collection ran is freed only by a
-- major collection, and a program that holds much, such as the map of
-- the chain, runs one seldom: several scans at once can leave the
-- records of many files behind them, and the memory of a scan then
-- depends on when the collector runs.
withBlockScans :: ByteString -> [BlockPlace] -> ([Either ScanError BlockScan] -> IO a) -> IO a
withBlockScans bytes places action =
  -- Not pinned memory of the collector but memory of the C heap, which
  -- a safe call can use as well
  bracket (mallocArray (capacity asked)) free $ \txs -> do
    records <- newForeignPtr_ txs
    action =<< scanInto records bytes asked
  where
    asked = map kernelPlace places

-- | The count of records that the blocks at these places can have.
capacity :: [KernelPlace] -> Int
capacity asked = sum [fromIntegral place.txCount | place <- asked]

-- | The count of records that a scan asks memory for, for the block at
-- this place: its count of transactions, or none for a count that no
-- block of its size can have, more than one for each 60 bytes, which the
-- kernel refuses. A record takes 52 bytes.
recordCount :: BlockPlace -> Int
recordCount place = capacity [kernelPlace place]

-- | Scans the blocks at these places with the records in this memory,
-- which has room for 'capacity' records.
scanInto :: ForeignPtr TxRecord -> ByteString -> [KernelPlace] -> IO [Either ScanError BlockScan]
scanInto records bytes asked = do
  results <-
    withForeignPtr records $ \txs ->
      unsafeUseAsCStringLen bytes $ \(dat, size) ->
        withArrayLen asked $ \count kernelPlaces ->
          allocaArray count $ \blocks -> do
            _ <- c_scanBlocks (castPtr dat) (fromIntegral size) kernelPlaces (fromIntegral count) txs (fromIntegral (capacity asked)) blocks
            peekArray count blocks
  pure (zipWith (blockScan records) firsts results)
  where
    -- Where the records of each block start: after those of the blocks
    -- before it, as the kernel puts them
    firsts = scanl' (+) 0 [fromIntegral place.txCount | place <- asked]

-- | The smallest size of a transaction in a block, in bytes: a version, one
-- input with an empty script, one output with an empty script and a lock
-- time. 4 + 1 + (36 + 1 + 4) + 1 + (8 + 1) + 4 = 60.
smallestTx :: Int
smallestTx = 60

-- | A place as the kernel takes it.
--
-- The count of transactions of a block comes from bytes that nothing has
-- checked, and it sizes the array of the records. So a count that no
-- block of this size can have is given as 0, which the kernel refuses as
-- a wrong count, and asks for no memory: the array is then never larger
-- than 52 bytes for each 60 bytes of block. A place that does not fit the
-- numbers of the kernel is given as one that is outside any buffer.
kernelPlace :: BlockPlace -> KernelPlace
kernelPlace place
  | place.offset < 0 || place.size < 0 || place.size > fromIntegral (maxBound :: Word32) =
      KernelPlace maxBound 0 0
  | place.txCount < 1 || place.txCount > place.size `div` smallestTx =
      KernelPlace (fromIntegral place.offset) (fromIntegral place.size) 0
  | otherwise =
      KernelPlace (fromIntegral place.offset) (fromIntegral place.size) (fromIntegral place.txCount)

-- | The scan of a block from its result in the kernel. Its records are
-- the part of the array that starts at this record.
blockScan :: ForeignPtr TxRecord -> Int -> KernelBlock -> Either ScanError BlockScan
blockScan records first block
  | block.status == 0 =
      Right
        BlockScan
          { txs = VS.unsafeFromForeignPtr records first (fromIntegral block.txCount),
            merkleRoot = block.merkleRoot,
            amount = block.amount,
            baseSize = fromIntegral block.baseSize,
            inputCount = fromIntegral block.inputCount,
            outputCount = fromIntegral block.outputCount
          }
  | otherwise = Left (scanError block)

-- | The refusal of a block whose status is not 0.
scanError :: KernelBlock -> ScanError
scanError block = ScanError (refusalOf block.status) (fromIntegral block.stoppedAt)

-- | The refusal with this number in the C header, which starts at 1. The
-- kernel gives no other number. A number that is added to the header and
-- not here reads as the last refusal, so that it is still a refusal.
refusalOf :: Word32 -> Refusal
refusalOf status
  | status >= 1 && status <= known = toEnum (fromIntegral status - 1)
  | otherwise = maxBound
  where
    known = fromIntegral (fromEnum (maxBound :: Refusal)) + 1

-- | @struct haskoin_store_scan_place@, 16 bytes: the offset of a block
-- in the buffer, its size, and the count of transactions it must have.
data KernelPlace = KernelPlace
  { offset :: !Word64,
    size :: !Word32,
    txCount :: !Word32
  }

-- | The layout of the C structure, which the C compiler checks against
-- the same numbers.
instance Storable KernelPlace where
  sizeOf _ = 16
  alignment _ = 8
  peek p = KernelPlace <$> peekByteOff p 0 <*> peekByteOff p 8 <*> peekByteOff p 12
  poke p place = do
    pokeByteOff p 0 place.offset
    pokeByteOff p 8 place.size
    pokeByteOff p 12 place.txCount

-- | @struct haskoin_store_scan_block@, 88 bytes: the totals of a block,
-- or the status that refuses it and the place where the scan stopped.
data KernelBlock = KernelBlock
  { merkleRoot :: !Hash256,
    amount :: !Word64,
    -- | 0 from the scan of the ids, as are the three counts of records
    fees :: !Word64,
    baseSize :: !Word32,
    txCount :: !Word32,
    witnessTxCount :: !Word32,
    inputCount :: !Word32,
    outputCount :: !Word32,
    spendCount :: !Word32,
    fundingCount :: !Word32,
    historyCount :: !Word32,
    status :: !Word32,
    stoppedAt :: !Word32
  }

-- | The layout of the C structure, which the C compiler checks against
-- the same numbers. Only the kernel writes one, so nothing is written
-- here.
instance Storable KernelBlock where
  sizeOf _ = 88
  alignment _ = 8
  peek p =
    KernelBlock
      <$> peekHash (castPtr p)
      <*> peekByteOff p 32
      <*> peekByteOff p 40
      <*> peekByteOff p 48
      <*> peekByteOff p 52
      <*> peekByteOff p 56
      <*> peekByteOff p 60
      <*> peekByteOff p 64
      <*> peekByteOff p 68
      <*> peekByteOff p 72
      <*> peekByteOff p 76
      <*> peekByteOff p 80
      <*> peekByteOff p 84
  poke _ _ = pure ()

-- | The true bytes, from bytes as they are in a block or undo file: byte
-- N of the file is combined by exclusive or with byte N modulo 8 of the
-- key. The offset is the place in the file of the first byte.
--
-- The same answer as 'Haskoin.Validation.NodeFiles.unmask', which
-- builds a mask as large as the bytes: this one makes the one copy that a
-- pure function needs, and the kernel works on 8 bytes at a time.
unmask :: XorKey -> Int -> ByteString -> ByteString
unmask key offset bytes = unsafePerformIO $
  unsafeUseAsCStringLen bytes $ \(masked, size) ->
    BI.create size $ \copy -> do
      copyBytes copy (castPtr masked) size
      unmaskInPlace key offset copy size

-- | Unmasks this count of bytes where they are: for the buffer that a
-- whole file was read into, which is too large to copy. The buffer must
-- be pinned, and nothing else may read it before the call ends.
unmaskInPlace :: XorKey -> Int -> Ptr Word8 -> Int -> IO ()
unmaskInPlace key offset bytes size =
  unsafeUseAsCStringLen (xorKeyBytes key) $ \(keyPtr, _) ->
    c_unmask bytes (fromIntegral (max 0 size)) (castPtr keyPtr) (fromIntegral offset)

-- | The 8 bytes of a key. haskoin-core keeps them to itself, and masks
-- with them: a mask of zeros is the key.
xorKeyBytes :: XorKey -> ByteString
xorKeyBytes key = BlockFiles.unmask key 0 (BS.replicate 8 0)

-- | @haskoin_store_scan_blocks@: scans the blocks at these places of a
-- buffer, and gives the count of blocks that it refused.
foreign import ccall safe "haskoin_store_scan_blocks"
  c_scanBlocks ::
    Ptr Word8 ->
    CSize ->
    Ptr KernelPlace ->
    CSize ->
    Ptr TxRecord ->
    CSize ->
    Ptr KernelBlock ->
    IO CSize

-- | @haskoin_store_scan_unmask@: unmasks bytes in place with a key of 8
-- bytes, from an offset in the file.
foreign import ccall safe "haskoin_store_scan_unmask"
  c_unmask :: Ptr Word8 -> CSize -> Ptr Word8 -> Word64 -> IO ()
