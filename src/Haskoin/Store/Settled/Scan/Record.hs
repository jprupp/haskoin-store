{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Scan.Record
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the scan of a block gives: one record of fixed size for each
-- transaction, and the totals of the block.
--
-- == The problem
--
-- The first build needs, for each of the 1.4 billion transactions of the
-- chain, its place in its block, its sizes, its counts of inputs and
-- outputs, and its id. The scanner kernel in C writes them as an array of
-- plain records, with no value on the Haskell heap for a transaction. This
-- module gives that array a type, so that the kernel
-- ("Haskoin.Store.Settled.Kernel.Scan") and the slow function that says what is
-- right (@Haskoin.Store.Settled.Scan.Reference@ of the tests) answer with the
-- same type, and
-- a test compares them with @==@.
--
-- == The design
--
-- The records of a block are a storable vector: the memory that the
-- kernel filled, read in place. The 'Storable' instance of t'TxRecord' is
-- the layout of @struct haskoin_store_scan_tx@ in
-- @cbits\/haskoin_store_scan.h@, which the C compiler checks against the
-- same numbers. Reading one record builds a value, and its id is copied:
-- this is for a test, a request or a block of the tip. Code that goes
-- through the records of a whole block file works on the memory of the
-- vector instead.
--
-- A record is not a format of the index. The modules of the settled files
-- choose what they keep of it.
module Haskoin.Store.Settled.Scan.Record
  ( TxRecord (..),
    txWeight,
    BlockScan (..),
    blockWeight,

    -- * For the bindings of the kernel
    peekHash,
    pokeHash,
  )
where

import Control.DeepSeq (NFData (..), rwhnf)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Serialize (Serialize, decode, encode)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Transaction.Common (TxHash)

-- | One transaction of a block, as a scan gives it.
data TxRecord = TxRecord
  { -- | the id of the transaction
    txid :: !TxHash,
    -- | the offset of its first byte in the block
    offset :: !Int,
    -- | its size in bytes, as it is in the block
    size :: !Int,
    -- | Its size without the marker, the flags and the witness of BIP 144.
    -- Equal to 'size' when the transaction has no witness.
    baseSize :: !Int,
    inputCount :: !Int,
    outputCount :: !Int
  }
  deriving (Eq, Show)

-- | Every field is kept evaluated.
instance NFData TxRecord where
  rnf = rwhnf

-- | The weight of a transaction, as BIP 141 defines it: three times its
-- size without the witness, plus its size.
txWeight :: TxRecord -> Int
txWeight tx = 3 * tx.baseSize + tx.size

-- | The layout of @struct haskoin_store_scan_tx@: the id at byte 0, then
-- five numbers of 4 bytes in the byte order of the processor, 52 bytes in
-- all.
instance Storable TxRecord where
  sizeOf _ = 52
  alignment _ = 4
  peek p =
    TxRecord
      <$> peekHash (castPtr p)
      <*> peekCount p 32
      <*> peekCount p 36
      <*> peekCount p 40
      <*> peekCount p 44
      <*> peekCount p 48
  poke p tx = do
    pokeHash (castPtr p) tx.txid
    pokeCount p 32 tx.offset
    pokeCount p 36 tx.size
    pokeCount p 40 tx.baseSize
    pokeCount p 44 tx.inputCount
    pokeCount p 48 tx.outputCount

-- | A number of 4 bytes of a record of the kernel.
peekCount :: Ptr a -> Int -> IO Int
peekCount p at = fromIntegral <$> (peekByteOff p at :: IO Word32)

-- | Writes a number of 4 bytes of a record of the kernel.
pokeCount :: Ptr a -> Int -> Int -> IO ()
pokeCount p at count = pokeByteOff p at (fromIntegral count :: Word32)

-- | Bytes of an id and of a merkle root.
hashSize :: Int
hashSize = 32

-- | The hash of 32 bytes at a place of a record of the kernel, in the
-- byte order of the hash. haskoin-core builds a hash only through its
-- decoder, which accepts any 32 bytes: the error cannot happen.
peekHash :: (Serialize hash) => Ptr Word8 -> IO hash
peekHash p = either (ioError . userError . ("a hash of 32 bytes: " <>)) pure . decode =<< BS.packCStringLen (castPtr p, hashSize)

-- | Writes the 32 bytes of a hash, and never more.
pokeHash :: (Serialize hash) => Ptr Word8 -> hash -> IO ()
pokeHash p hash = unsafeUseAsCStringLen (encode hash) $ \(bytes, size) -> copyBytes p (castPtr bytes) (min size hashSize)

-- | What the scan of one block gives.
--
-- The proof of a scan is 'merkleRoot': when it is the merkle root of the
-- header of the block, every id is right, since the header commits to the
-- ids. Compare it with the header of the map of the chain, whose hash
-- linked it to the chain. The root does not cover the bytes of a witness,
-- which no id covers.
data BlockScan = BlockScan
  { -- | The transactions, in the order of the block. After a scan by the
    -- kernel, this is a part of the memory of the records of every block
    -- of the call, and keeps all of it alive: copy what is kept for long.
    txs :: !(VS.Vector TxRecord),
    -- | the merkle root of the ids
    merkleRoot :: !Hash256,
    -- | the sum of the amounts of the outputs, in satoshis
    amount :: !Word64,
    -- | the size of the block in bytes without the witness data
    baseSize :: !Int,
    -- | the inputs of all the transactions, the one of the coinbase too
    inputCount :: !Int,
    outputCount :: !Int
  }
  deriving (Eq, Show)

-- | Every field is kept evaluated, and the records are plain memory.
instance NFData BlockScan where
  rnf = rwhnf

-- | The weight of a block from its size in bytes and its scan: three
-- times its size without the witness data, plus its size.
blockWeight :: Int -> BlockScan -> Int
blockWeight size scan = 3 * scan.baseSize + size
