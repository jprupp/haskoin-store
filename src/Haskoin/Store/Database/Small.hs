{-# OPTIONS_GHC -Wno-redundant-constraints #-}

-- | Serialising small values, such as the keys of the database, without
-- the cost of the general way. 'Data.Persist.encode' takes 64 KB from the
-- C allocator for every value, gives most of it back, and leaves a
-- finalizer for the garbage collector: half a microsecond for a key of
-- some thirty bytes, and twice that when four cores do it at once. The
-- reads of the database serialise a key for every row they look up.
--
-- The warning of redundant constraints is off for 'retrieve' and
-- 'retrieveCF': their @KeyValue@ has no methods, and is there so that a
-- key is read only as the type of value that belongs to it.
module Haskoin.Store.Database.Small
  ( encodeSmall,
    runPutSmall,
    decodeSmall,
    runGetSmall,
    retrieve,
    retrieveCF,
  )
where

import Control.Exception (catch, displayException)
import Control.Monad ((<$!>))
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as B
import Data.IORef (newIORef, readIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Persist (Get, Persist, put, runPut)
import Data.Persist qualified as P
import Data.Persist.Internal (Chunk (..), GetException, Put (..), PutEnv (..), runGetIO, (:!:) (..))
import Database.RocksDB (ColumnFamily, DB, get, getCF)
import Database.RocksDB.Query (KeyValue)
import Foreign.ForeignPtr (touchForeignPtr)
import Foreign.ForeignPtr.Unsafe (unsafeForeignPtrToPtr)
import Foreign.Marshal.Alloc (allocaBytes, free)
import Foreign.Ptr (minusPtr, plusPtr)
import GHC.ForeignPtr (mallocPlainForeignPtrBytes)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- | The bytes of a value, the same as 'Data.Persist.encode' gives, made
-- cheaply when they are few ('runPutSmall').
encodeSmall :: (Persist a) => a -> ByteString
encodeSmall = runPutSmall . put
{-# INLINE encodeSmall #-}

-- | The bytes that a serialiser writes, the same as 'runPut' gives. It
-- writes into a buffer of 'smallSize' bytes of the Haskell heap, which
-- needs no finalizer; a serialiser that needs more room is run again
-- with 'runPut'.
runPutSmall :: Put () -> ByteString
runPutSmall p = unsafeDupablePerformIO $ do
  fp <- mallocPlainForeignPtrBytes smallSize
  let begin = unsafeForeignPtrToPtr fp
      limit = begin `plusPtr` smallSize
  chunks <- newIORef (Chunk begin limit :| [])
  end <- newIORef limit
  after :!: () <- allocaBytes 8 $ \tmp -> p.unPut PutEnv {chunks = chunks, end = end, tmp = tmp} begin
  touchForeignPtr fp
  readIORef chunks >>= \case
    _ :| [] -> return (B.BS fp (after `minusPtr` begin))
    -- it grew: the chunks after the first are the serialiser's own, from
    -- the C allocator, and the first, last in this list, is the buffer
    newest :| older -> do
      mapM_ (\c -> free c.begin) (init (newest : older))
      return (runPut p)

-- | Bytes of the buffer of 'runPutSmall': more than any key of the
-- database takes.
smallSize :: Int
smallSize = 128

-- | The value of a key outside the column families, if the database has
-- it: what 'Database.RocksDB.Query.retrieve' does, with the key
-- serialised cheaply ('encodeSmall'). A value that does not decode is an
-- error: the database contradicts itself.
retrieve :: (KeyValue key value, Persist key, Persist value) => DB -> key -> IO (Maybe value)
retrieve db key = get db (encodeSmall key) >>= mapM decoded

-- | The value of a key of a column family, as 'retrieve' reads it.
retrieveCF :: (KeyValue key value, Persist key, Persist value) => DB -> ColumnFamily -> key -> IO (Maybe value)
retrieveCF db cf key = getCF db cf (encodeSmall key) >>= mapM decoded

-- | A value from its bytes in the database.
decoded :: (Persist value) => ByteString -> IO value
decoded = either error return . decodeSmall

-- | 'Data.Persist.decode' without its walk of the stack. The general way
-- runs under @unsafePerformIO@, which first makes sure that no other
-- thread is doing the same work, by walking the stack of the thread. A
-- request reads keys and values deep in its stack, and a tenth of the
-- time of a page of an address's transactions went into those walks.
-- Decoding only reads bytes that do not change and holds nothing to
-- release, so two threads that decode the same bytes at once do no harm.
decodeSmall :: (Persist a) => ByteString -> Either String a
decodeSmall = runGetSmall P.get

-- | 'Data.Persist.runGet' without its walk of the stack ('decodeSmall').
runGetSmall :: Get a -> ByteString -> Either String a
runGetSmall g bytes = unsafeDupablePerformIO (catch (Right <$!> runGetIO g bytes) refused)
  where
    refused :: GetException -> IO (Either String a)
    refused = return . Left . displayException
