{-# LANGUAGE CApiFFI #-}

-- |
-- Module      : Haskoin.Store.Database.RefPage
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A page of the history of an address in arrays: for each transaction its
-- id and its place in the chain. A history may have hundreds of thousands
-- of them, and an answer that sends them needs no value of its own for
-- each: their JSON is written straight from the arrays ('refJson').
module Haskoin.Store.Database.RefPage
  ( RefPage (..),
    refCount,
    refAt,
    refPageList,
    refJson,
    refJsonMost,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder.Prim (primBounded)
import Data.ByteString.Builder.Prim.Internal (boundedPrim)
import Data.ByteString.Unsafe qualified as BU
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Store.Database.Records (decodeTxId)

-- | Transactions of the chain, in the order in which they are shown.
data RefPage = RefPage
  { -- | the ids, 32 bytes each, as the table @txs@ holds them
    ids :: !ByteString,
    -- | the height and the position of each
    places :: !(VU.Vector (Word32, Word32))
  }
  deriving (Eq, Show)

-- | How many transactions a page has.
refCount :: RefPage -> Int
refCount p = VU.length p.places

-- | The transaction at a place of a page, from 0.
refAt :: RefPage -> Int -> TxRef
refAt p i = case decodeTxId (BS.take 32 (BS.drop (32 * i) p.ids)) of
  Right txid -> TxRef {block = BlockRef {height, position}, txid}
  Left e -> error ("transaction " <> show i <> " of a page of a history: " <> e)
  where
    (height, position) = p.places VU.! i

-- | The transactions of a page, in its order.
refPageList :: RefPage -> [TxRef]
refPageList p = map (refAt p) [0 .. refCount p - 1]

-- | The JSON of the transaction at a place of a page, from 0: the bytes
-- that the codec of the API writes for 'refAt'.
refJson :: RefPage -> Int -> Builder
refJson p i = primBounded (boundedPrim refJsonMost write) (p.places VU.! i)
  where
    write (height, position) out =
      BU.unsafeUseAsCString p.ids $ \ids ->
        plusPtr out . fromIntegral <$> c_refJson (castPtr ids `plusPtr` (32 * i)) height position out

-- | The most bytes that 'refJson' takes.
refJsonMost :: Int
refJsonMost = fromIntegral c_refJsonMost

foreign import capi unsafe "haskoin_store_refs.h value HASKOIN_STORE_REF_JSON_MOST"
  c_refJsonMost :: CInt

foreign import ccall unsafe "haskoin_store_refs.h haskoin_store_ref_json"
  c_refJson :: Ptr Word8 -> Word32 -> Word32 -> Ptr Word8 -> IO CSize
