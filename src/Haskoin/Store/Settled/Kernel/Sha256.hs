-- |
-- Module      : Haskoin.Store.Settled.Kernel.Sha256
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- SHA-256, and the double SHA-256 that gives the ids of Bitcoin, from the
-- SHA-256 kernel in C, @cbits\/haskoin_store_sha256.c@.
--
-- The first build hashes every transaction of the chain twice, and also
-- hashes output scripts and undo records. The @crypton@ library that
-- haskoin-core hashes with has no code for the SHA instructions of x86-64
-- processors. The kernel has, and it asks the processor once whether it
-- can run them. Else it uses a portable implementation in plain C.
--
-- Each function is pure, over strict 'ByteString'. A message can be given
-- in pieces, hashed as one message without copying them together: the id
-- of a SegWit transaction is the double hash of three ranges of its block.
-- Hashing a whole block file stays in C, where the scanner calls the
-- kernel directly; this module is for the hashes that Haskell makes.
--
-- The foreign calls are @unsafe@: they are short, never call back into
-- Haskell, and cost a few nanoseconds, where a @safe@ call also hands the
-- capability of the thread over and back. A hash makes two such calls and one more for each piece. While
-- an @unsafe@ call runs the garbage collector cannot start, so a message
-- of many megabytes holds up every thread for its time: about 0.2
-- milliseconds a megabyte with the SHA instructions, and 2 without.
module Haskoin.Store.Settled.Kernel.Sha256
  ( -- * Hashes
    sha256,
    doubleSha256,
    sha256Pieces,
    doubleSha256Pieces,

    -- * Choosing the implementation, for tests
    -- $choosing
    Implementation,
    implementations,
    sha256With,
    doubleSha256With,
    sha256PiecesWith,
    doubleSha256PiecesWith,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Word (Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (allocaBytesAligned)
import Foreign.Ptr (Ptr, castPtr)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- $choosing
-- The functions above use the fastest implementation this processor can
-- run. The ones below take the implementation, so that a test checks each
-- of them on the same machine. They cannot be misused: an 'Implementation'
-- can only be taken from 'implementations', which holds only those this
-- processor runs, and choosing one changes nothing for any other call, as
-- there is no setting to switch. Choosing the slower one is the worst that
-- ordinary code can do with them.

-- | The SHA-256 of a message.
sha256 :: ByteString -> ByteString
sha256 = sha256With fastest

-- | The SHA-256 of the SHA-256 of a message, as Bitcoin hashes its
-- transactions and blocks. The bytes are in the order of the hash, which
-- is the reverse of the order in which ids are shown.
doubleSha256 :: ByteString -> ByteString
doubleSha256 = doubleSha256With fastest

-- | The SHA-256 of the pieces, one after the other, as one message.
sha256Pieces :: [ByteString] -> ByteString
sha256Pieces = sha256PiecesWith fastest

-- | The double SHA-256 of the pieces, one after the other, as one message.
doubleSha256Pieces :: [ByteString] -> ByteString
doubleSha256Pieces = doubleSha256PiecesWith fastest

-- | An implementation of the compression function of SHA-256. 'show'
-- gives its name.
data Implementation
  = -- | the SHA instructions of x86-64
    ShaNi
  | -- | plain C, on every processor
    Portable
  deriving (Eq, Show)

-- | The implementations this processor can run, the fastest first. The
-- portable one is always there, last.
implementations :: [Implementation]
implementations = filter available [ShaNi, Portable]

-- | 'sha256' with the given implementation.
sha256With :: Implementation -> ByteString -> ByteString
sha256With impl message = sha256PiecesWith impl [message]

-- | 'doubleSha256' with the given implementation.
doubleSha256With :: Implementation -> ByteString -> ByteString
doubleSha256With impl message = doubleSha256PiecesWith impl [message]

-- | 'sha256Pieces' with the given implementation.
sha256PiecesWith :: Implementation -> [ByteString] -> ByteString
sha256PiecesWith = hashPieces c_final

-- | 'doubleSha256Pieces' with the given implementation.
doubleSha256PiecesWith :: Implementation -> [ByteString] -> ByteString
doubleSha256PiecesWith = hashPieces c_doubleFinal

-- | The first of 'implementations'. The list is never empty, as the
-- portable implementation runs everywhere.
fastest :: Implementation
fastest = case implementations of
  impl : _ -> impl
  [] -> Portable

-- | Whether this processor can run the implementation.
available :: Implementation -> Bool
available impl = c_available (code impl) /= 0

-- | The number of the implementation in @enum haskoin_store_sha256_impl@
-- of the C header.
code :: Implementation -> CInt
code Portable = 0
code ShaNi = 1

-- | Hashes the pieces with a context of the kernel, which lives only for
-- this call. Running it twice by accident, which 'unsafeDupablePerformIO'
-- allows, gives each run a context of its own, so it is harmless.
hashPieces :: Finish -> Implementation -> [ByteString] -> ByteString
hashPieces finish impl pieces =
  unsafeDupablePerformIO $
    allocaBytesAligned (fromIntegral c_contextSize) contextAlignment $ \ctx -> do
      -- Always 1: an Implementation is one that this processor runs
      _ <- c_init ctx (code impl)
      mapM_ (update ctx) pieces
      BI.create digestSize (finish ctx)
  where
    update ctx piece =
      unsafeUseAsCStringLen piece $ \(bytes, size) ->
        c_update ctx (castPtr bytes) (fromIntegral size)

-- | Bytes of a digest.
digestSize :: Int
digestSize = 32

-- | The alignment of a context, which the C header promises is at most 16.
contextAlignment :: Int
contextAlignment = 16

-- | The context of a hash in C, @haskoin_store_sha256_ctx@, only ever
-- seen through a pointer.
data Context

-- | The last call of a hash: it writes the digest and spends the context.
type Finish = Ptr Context -> Ptr Word8 -> IO ()

-- | @haskoin_store_sha256_available@: 1 when the processor runs it.
-- Pure, since the processor does not change while the program runs.
foreign import ccall unsafe "haskoin_store_sha256_available"
  c_available :: CInt -> CInt

-- | @haskoin_store_sha256_ctx_size@: the size of a context.
foreign import ccall unsafe "haskoin_store_sha256_ctx_size"
  c_contextSize :: CSize

-- | @haskoin_store_sha256_init_impl@: starts a hash.
foreign import ccall unsafe "haskoin_store_sha256_init_impl"
  c_init :: Ptr Context -> CInt -> IO CInt

-- | @haskoin_store_sha256_update@: adds bytes to the message.
foreign import ccall unsafe "haskoin_store_sha256_update"
  c_update :: Ptr Context -> Ptr Word8 -> CSize -> IO ()

-- | @haskoin_store_sha256_final@: writes the SHA-256.
foreign import ccall unsafe "haskoin_store_sha256_final"
  c_final :: Finish

-- | @haskoin_store_sha256d_final@: writes the double SHA-256.
foreign import ccall unsafe "haskoin_store_sha256d_final"
  c_doubleFinal :: Finish
