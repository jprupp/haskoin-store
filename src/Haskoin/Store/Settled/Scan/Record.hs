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
-- The hashes in the records that the scanner kernel in C fills: an id or
-- a merkle root, 32 bytes in the byte order of the hash, read and
-- written where they are, for the bindings of the kernel.
module Haskoin.Store.Settled.Scan.Record
  ( peekHash,
    pokeHash,
  )
where

import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Serialize (Serialize, decode, encode)
import Data.Word (Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)

-- | Bytes of an id and of a merkle root.
hashSize :: Int
hashSize = 32

-- | The hash of 32 bytes at a place of a record of the kernel, in the
-- byte order of the hash. haskoin-core builds a hash only through its
-- decoder, which accepts any 32 bytes: the error cannot happen.
peekHash :: (Serialize hash) => Ptr Word8 -> IO hash
peekHash p =
  either (ioError . userError . ("a hash of 32 bytes: " <>)) pure . decode
    =<< BS.packCStringLen (castPtr p, hashSize)

-- | Writes the 32 bytes of a hash, and never more.
pokeHash :: (Serialize hash) => Ptr Word8 -> hash -> IO ()
pokeHash p hash =
  unsafeUseAsCStringLen (encode hash) $ \(bytes, size) -> copyBytes p (castPtr bytes) (min size hashSize)
