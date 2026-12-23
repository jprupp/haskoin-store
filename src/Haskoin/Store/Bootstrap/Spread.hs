-- |
-- Module      : Haskoin.Store.Bootstrap.Spread
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The fundings of the scan of a bootstrap, each given the place of its
-- spender and put in the bucket of its address
-- (@cbits\/haskoin_store_spread.h@). It is in C because a bootstrap of
-- Bitcoin has billions of fundings, and Haskell works once for each file.
module Haskoin.Store.Bootstrap.Spread
  ( Spread (..),
    spreadFundings,
    addressRecordSize,
  )
where

import Control.Exception (throwIO)
import Control.Monad (when)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8)
import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import Haskoin.Store.Bootstrap.FileError (FileError (..))

-- | Bytes of a funding of the scan, and of an address record of the
-- spread (@HASKOIN_STORE_SPREAD_RECORD@).
addressRecordSize :: Int
addressRecordSize = 68

-- | Where the spread finds what it needs of the chain and of the join.
data Spread = Spread
  { -- | the part of the join that the fundings need: its first output,
    -- and its bytes, 8 for each output
    partFirst :: !Word64,
    part :: !(Ptr Word8),
    partOutputs :: !Word64,
    -- | the number of the first output of each height of the chain
    firstOutputs :: !(VS.Vector Word64),
    -- | the number of the first transaction of each height, then the count
    -- of the chain
    firstTxs :: !(VS.Vector Word64),
    buckets :: !Word32
  }

-- | Makes address records of this many fundings of the scan, with the
-- place of their spenders, in the order of their buckets, at the second
-- pointer (room for as many records); gives the count of each bucket
-- (@haskoin_store_spread@). Throws a t'FileError'.
spreadFundings :: Spread -> Ptr Word8 -> Int -> Ptr Word8 -> IO (VS.Vector Word64)
spreadFundings sp fundings count out = do
  counts <- VSM.new (fromIntegral sp.buckets)
  VS.unsafeWith sp.firstOutputs $ \firsts -> VS.unsafeWith sp.firstTxs $ \txs ->
    VSM.unsafeWith counts $ \cs -> alloca $ \why -> do
      status <-
        c_spread
          fundings
          (fromIntegral count)
          sp.part
          sp.partFirst
          sp.partOutputs
          firsts
          (fromIntegral (VS.length sp.firstOutputs))
          txs
          (fromIntegral (VS.length sp.firstTxs - 1))
          sp.buckets
          out
          cs
          why
      when (status /= 0) $ peek why >>= peekCString >>= throwIO . FileError "the spread of the fundings"
  VS.unsafeFreeze counts

foreign import ccall safe "haskoin_store_spread.h haskoin_store_spread"
  c_spread ::
    Ptr Word8 ->
    CSize ->
    Ptr Word8 ->
    Word64 ->
    Word64 ->
    Ptr Word64 ->
    CSize ->
    Ptr Word64 ->
    CSize ->
    Word32 ->
    Ptr Word8 ->
    Ptr Word64 ->
    Ptr CString ->
    IO CInt
