-- | Serialising small values, such as the keys of the database, without
-- a client of a database, so that the web handlers may use them too.
--
-- These were once faster ways than persist's: @Data.Persist.encode@ took
-- 64 KB from the C allocator for every value, and its reads walked the
-- stack of the thread. bytewise does neither, so each is now its function
-- of bytewise, under the name that the store calls it by.
module Haskoin.Store.Codec
  ( encodeSmall,
    runPutSmall,
    decodeSmall,
    runGetSmall,
  )
where

import Data.ByteString (ByteString)
import Data.Bytewise (Get, Put, Serial, decode, encode, runGet, runPut)

-- | 'Data.Bytewise.encode': the bytes of a value, in one buffer of its
-- exact size.
encodeSmall :: (Serial a) => a -> ByteString
encodeSmall = encode
{-# INLINE encodeSmall #-}

-- | 'Data.Bytewise.runPut': the bytes that a writer writes.
runPutSmall :: Put () -> ByteString
runPutSmall = runPut
{-# INLINE runPutSmall #-}

-- | 'Data.Bytewise.decode': a value read from the start of the bytes.
decodeSmall :: (Serial a) => ByteString -> Either String a
decodeSmall = decode
{-# INLINE decodeSmall #-}

-- | 'Data.Bytewise.runGet'.
runGetSmall :: Get a -> ByteString -> Either String a
runGetSmall = runGet
{-# INLINE runGetSmall #-}
