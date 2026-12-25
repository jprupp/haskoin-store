-- |
-- Module      : Haskoin.Store.Settled.Kernel.Scan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the two halves of the scanner kernel in C,
-- @cbits\/haskoin_store_scan.c@, share: the place of a block, the
-- refusals of a block, and the structures of the C header, for
-- "Haskoin.Store.Settled.Kernel.ScanRecords", the binding of the scan of
-- the bootstrap. Also the mask of the files of the node, taken off in
-- place, and the id and the size of a transaction.
--
-- == The foreign calls
--
-- The call that unmasks is @safe@. A block file of 128 MB takes a while
-- to unmask, and an @unsafe@ call keeps its capability for all that
-- time: the garbage collector must stop every capability before it runs,
-- so every thread of the program would wait at each collection for it to
-- end. A @safe@ call gives the capability back first, for about a tenth
-- of a microsecond more. The calls for an id and for a size are @unsafe@
-- for the bytes of most transactions, which are few, and @safe@ for the
-- others.
--
-- During a @safe@ call the collector can run, and it moves the memory
-- that is not pinned. The buffer given to the kernel is pinned memory:
-- the bytes of a strict 'ByteString', or memory of the C heap. Never give
-- the call the bytes of an unpinned array, such as a
-- 'Data.ByteString.Short.ShortByteString'.
module Haskoin.Store.Settled.Kernel.Scan
  ( -- * Blocks and their refusals
    BlockPlace (..),
    ScanError (..),
    Refusal (..),

    -- * The mask of the files
    unmask,
    unmaskInPlace,

    -- * One transaction
    idOfTx,
    sizeOfTx,

    -- * The structures of the kernel
    -- $structures
    KernelPlace (..),
    kernelPlace,
    KernelBlock (..),
    scanError,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Store.NodeFiles (XorKey)
import Haskoin.Store.NodeFiles qualified as BlockFiles
import Haskoin.Store.Settled.Scan.Record (peekHash)
import Haskoin.Transaction.Common (TxHash)
import System.IO.Unsafe (unsafeDupablePerformIO, unsafePerformIO)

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
-- The structures of the C header, for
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
    -- undo record is what is wrong, and the offset is one of the undo
    -- data.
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
    -- commits to.
    WrongRoot
  deriving (Eq, Show, Enum, Bounded)

-- | The smallest size of a transaction in a block, in bytes: a version, one
-- input with an empty script, one output with an empty script and a lock
-- time. 4 + 1 + (36 + 1 + 4) + 1 + (8 + 1) + 4 = 60.
smallestTx :: Int
smallestTx = 60

-- | A place as the kernel takes it.
--
-- The count of transactions of a block comes from bytes that nothing has
-- checked. So a count that no block of this size can have is given as 0,
-- which the kernel refuses as a wrong count before any read. A place that
-- does not fit the numbers of the kernel is given as one that is outside
-- any buffer.
kernelPlace :: BlockPlace -> KernelPlace
kernelPlace place
  | place.offset < 0 || place.size < 0 || place.size > fromIntegral (maxBound :: Word32) =
      KernelPlace maxBound 0 0
  | place.txCount < 1 || place.txCount > place.size `div` smallestTx =
      KernelPlace (fromIntegral place.offset) (fromIntegral place.size) 0
  | otherwise =
      KernelPlace (fromIntegral place.offset) (fromIntegral place.size) (fromIntegral place.txCount)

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

-- | @struct haskoin_store_scan_block@, 96 bytes: the totals of a block,
-- or the status that refuses it and the place where the scan stopped.
data KernelBlock = KernelBlock
  { merkleRoot :: !Hash256,
    amount :: !Word64,
    coinbaseAmount :: !Word64,
    fees :: !Word64,
    baseSize :: !Word32,
    txCount :: !Word32,
    witnessTxCount :: !Word32,
    inputCount :: !Word32,
    outputCount :: !Word32,
    spendCount :: !Word32,
    addressCount :: !Word32,
    keptCount :: !Word32,
    status :: !Word32,
    stoppedAt :: !Word32
  }

-- | The layout of the C structure, which the C compiler checks against
-- the same numbers. Only the kernel writes one, so nothing is written
-- here.
instance Storable KernelBlock where
  sizeOf _ = 96
  alignment _ = 8
  peek p =
    KernelBlock
      <$> peekHash (castPtr p)
      <*> peekByteOff p 32
      <*> peekByteOff p 40
      <*> peekByteOff p 48
      <*> peekByteOff p 56
      <*> peekByteOff p 60
      <*> peekByteOff p 64
      <*> peekByteOff p 68
      <*> peekByteOff p 72
      <*> peekByteOff p 76
      <*> peekByteOff p 80
      <*> peekByteOff p 84
      <*> peekByteOff p 88
      <*> peekByteOff p 92
  poke _ _ = pure ()

-- | The true bytes, from bytes as they are in a block or undo file: byte
-- N of the file is combined by exclusive or with byte N modulo 8 of the
-- key. The offset is the place in the file of the first byte.
--
-- The same answer as 'Haskoin.Store.NodeFiles.unmask', which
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

-- | The id of the transaction that these bytes are, from the bytes: no
-- transaction is built. 'Nothing' if they are not one transaction, or have
-- others after it. The flag says whether the network has SegWit: on any
-- other, a transaction with a witness is refused.
--
-- It is the answer of 'Haskoin.Transaction.txHash' for the decoded bytes.
-- It also refuses what no block of a chain has: a transaction without an
-- input or an output, and amounts that do not sum in 64 bits.
idOfTx :: Bool -> ByteString -> Maybe TxHash
idOfTx segWit bytes = unsafeDupablePerformIO $
  unsafeUseAsCStringLen bytes $ \(start, size) ->
    allocaBytes 32 $ \out ->
      (if size <= unsafeMost then c_txIdSmall else c_txId) (castPtr start) (fromIntegral size) (witnessFlag segWit) out
        >>= \case
          0 -> pure Nothing
          _ -> Just <$> peekHash out

-- | The size of the transaction that these bytes start with, for a block
-- cut into its transactions: no transaction is built. 'Truncated' if it
-- does not end in them, so that more bytes may have the rest; any other
-- refusal says why they start with no transaction. The flag, and what is
-- refused, are those of 'idOfTx'.
sizeOfTx :: Bool -> ByteString -> Either Refusal Int
sizeOfTx segWit bytes = case scanned c_txSizeSmall (BS.take unsafeMost bytes) of
  -- a long transaction: scanned again, from its start, in all the bytes
  Left Truncated | BS.length bytes > unsafeMost -> scanned c_txSize bytes
  found -> found
  where
    scanned scan part = unsafeDupablePerformIO $
      unsafeUseAsCStringLen part $ \(start, size) ->
        alloca $ \out ->
          scan (castPtr start) (fromIntegral size) (witnessFlag segWit) out >>= \case
            0 -> Right . fromIntegral <$> peek out
            status -> pure (Left (refusalOf status))

-- | The most bytes that an @unsafe@ call is given.
unsafeMost :: Int
unsafeMost = 16384

-- | Whether the network has SegWit, as the kernel takes it.
witnessFlag :: Bool -> CInt
witnessFlag segWit = if segWit then 1 else 0

-- | The 8 bytes of a key. "Haskoin.Store.NodeFiles" keeps them abstract, and masks
-- with them: a mask of zeros is the key.
xorKeyBytes :: XorKey -> ByteString
xorKeyBytes key = BlockFiles.unmask key 0 (BS.replicate 8 0)

-- | @haskoin_store_scan_unmask@: unmasks bytes in place with a key of 8
-- bytes, from an offset in the file.
foreign import ccall safe "haskoin_store_scan_unmask"
  c_unmask :: Ptr Word8 -> CSize -> Ptr Word8 -> Word64 -> IO ()

-- | @haskoin_store_scan_tx_id@: whether bytes are one transaction, and
-- its id.
foreign import ccall unsafe "haskoin_store_scan_tx_id"
  c_txIdSmall :: Ptr Word8 -> CSize -> CInt -> Ptr Word8 -> IO CInt

foreign import ccall safe "haskoin_store_scan_tx_id"
  c_txId :: Ptr Word8 -> CSize -> CInt -> Ptr Word8 -> IO CInt

-- | @haskoin_store_scan_tx_size@: the size of the transaction that bytes
-- start with, or the refusal.
foreign import ccall unsafe "haskoin_store_scan_tx_size"
  c_txSizeSmall :: Ptr Word8 -> CSize -> CInt -> Ptr Word32 -> IO Word32

foreign import ccall safe "haskoin_store_scan_tx_size"
  c_txSize :: Ptr Word8 -> CSize -> CInt -> Ptr Word32 -> IO Word32
