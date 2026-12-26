{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Bootstrap.KeyBuckets
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of a run of a sediment folder, sorted by key on the drive
-- in bounded memory.
--
-- = The problem
--
-- @Sediment.Build.addRunParts@ takes the records of a run in parts that are
-- in the order of their keys. A bootstrap makes them in another order, on
-- every core, and on a main network they are far larger than the memory.
--
-- = The design
--
-- The records go to bucket files by the first 4 bytes of their keys, so
-- that the buckets follow each other in the order of the keys. Then each
-- bucket is a part of the run: it is read, sorted and given to the run, and
-- several are at work at once ('keyBucketParts'). The keys start with a
-- keyed hash, so the buckets are about equal, and their count follows from
-- the bytes that all the records take and the bytes that one bucket may
-- take ('keyBucketsFor').
--
-- The records are in the files as the run has them
-- ("Sediment.RunRecord"): the key, the size of the value, and the value. So
-- a record is made once, in the buffer of its writer, and copied whole from
-- then on.
--
-- Only the records of one address, whose keys start with the same 12
-- bytes, cannot be parted: a bucket is above the limit by what one
-- address has.
--
-- = Memory
--
-- Nothing here is a list of records. A writer holds two buffers of
-- 'writerBuffer' bytes. A part holds the bytes of its bucket, its key and 8
-- bytes for each record, and a buffer of a few MiB; the run holds what it
-- has compressed of the part until that is written. All of it is on the C
-- heap, and 'keyPartBytes' says how much it is.
module Haskoin.Store.Bootstrap.KeyBuckets
  ( KeyBuckets (..),
    keyBucketsFor,
    newKeyBuckets,
    PutRecord,
    withKeyWriter,
    keyWriterMemory,
    writerBuffer,
    keyBucketParts,
    keyPartBytes,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (throwIO)
import Control.Monad (foldM_, forM_, when)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeDrop, unsafePackCStringLen, unsafeTake, unsafeUseAsCStringLen)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Vector qualified as V
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import Sediment.Build (RunPart (..))
import Sediment.RunRecord (runRecordSize)
import System.Directory (getFileSize, removeFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | Files of the records of a run, in the order of the keys. A record is
-- as in the run ("Sediment.RunRecord").
data KeyBuckets = KeyBuckets
  { paths :: !(V.Vector FilePath),
    locks :: !(V.Vector (MVar ())),
    -- | the bytes of every key
    keySize :: !Int,
    -- | the bytes that every record has at least
    smallest :: !Int
  }

-- | How many buckets keep each to a limit, in bytes, for records that
-- take so many bytes in all at most: one at least, and 65,536 at most.
keyBucketsFor ::
  -- | the bytes that a bucket may have
  Int ->
  -- | the bytes of all the records
  Int ->
  Int
keyBucketsFor limit bytes = max 1 (min 65536 ((bytes + most - 1) `div` most))
  where
    most = max 1 limit

-- | So many buckets in a folder, with a name of their own, empty, for
-- records whose keys have the first size, and which are of the second one
-- at least.
newKeyBuckets :: FilePath -> String -> (Int, Int) -> Int -> IO KeyBuckets
newKeyBuckets dir name (keySize, smallest) count = do
  let paths = V.fromList [dir </> printf "%s-%05d.dat" name n | n <- [0 .. max 1 count - 1]]
  V.forM_ paths $ \path -> B.writeFile path B.empty
  locks <- V.replicateM (V.length paths) (newMVar ())
  pure KeyBuckets {paths, locks, keySize, smallest}

-- | The bytes of each of the two buffers of a writer: 4 MiB. With a
-- thousand buckets a file still takes 4 kB at a time.
writerBuffer :: Int
writerBuffer = 4 * 1024 * 1024

-- | The memory, in bytes, of a writer.
keyWriterMemory :: Int
keyWriterMemory = 2 * writerBuffer

-- | Writes one whole record of so many bytes, which the action puts at the
-- place that it is given.
type PutRecord = Int -> (Ptr Word8 -> IO ()) -> IO ()

-- | Runs an action with a writer of records, and has the last ones
-- written when it ends. Tasks may share the buckets, each with a writer
-- of its own, which one thread uses.
withKeyWriter :: KeyBuckets -> (PutRecord -> IO a) -> IO a
withKeyWriter kb action =
  withMemory writerBuffer $ \buffer -> withMemory writerBuffer $ \sorted -> do
    used <- newIORef 0
    let flush = do
          size <- readIORef used
          when (size > 0) $ spread kb buffer sorted size
          writeIORef used 0
        put size fill
          | size > writerBuffer = withMemory size $ \own -> do
              fill own
              bucket <- bucketAt kb own
              append kb bucket own size
          | otherwise = do
              before <- readIORef used
              when (before + size > writerBuffer) flush
              at <- readIORef used
              fill (buffer `plusPtr` at)
              writeIORef used (at + size)
    action put <* flush

-- | The bucket of the record at a place, by the first 4 bytes of its key.
bucketAt :: KeyBuckets -> Ptr Word8 -> IO Int
bucketAt kb record = do
  first <- peekBE32 record 0
  pure ((fromIntegral first * V.length kb.paths) `shiftR` 32)

-- | Runs an action on the place and the size of each record of this many
-- bytes, in their order. Throws t'FileError', with this path, for bytes that
-- end inside a record.
eachRecord :: KeyBuckets -> FilePath -> Ptr Word8 -> Int -> (Int -> Int -> IO ()) -> IO ()
eachRecord kb path from size use = do
  bytes <- unsafePackCStringLen (castPtr from, size)
  let go at
        | at >= size = pure ()
        | record <= 0 || at + record > size =
            throwIO (FileError path "a bucket of records ends inside a record")
        | otherwise = use at record >> go (at + record)
        where
          record = runRecordSize kb.keySize bytes at
  go 0
{-# INLINE eachRecord #-}

-- | Appends the records of a buffer to their buckets, through a second
-- buffer where those of a bucket are together.
spread :: KeyBuckets -> Ptr Word8 -> Ptr Word8 -> Int -> IO ()
spread kb buffer sorted size = do
  let buckets = V.length kb.paths
      each f = eachRecord kb (V.head kb.paths) buffer size $ \at bytes -> do
        let record = buffer `plusPtr` at
        bucket <- bucketAt kb record
        f bucket record bytes
  ends <- VUM.replicate (buckets + 1) (0 :: Int)
  each (\bucket _ bytes -> VUM.modify ends (+ bytes) (bucket + 1))
  -- where the records of each bucket start, moved to their end by the copy
  forM_ [1 .. buckets] $ \n -> VUM.read ends (n - 1) >>= \before -> VUM.modify ends (+ before) n
  each $ \bucket record bytes -> do
    to <- VUM.read ends bucket
    copyBytes (sorted `plusPtr` to) record bytes
    VUM.write ends bucket (to + bytes)
  foldM_
    ( \start bucket -> do
        end <- VUM.read ends bucket
        when (end > start) $ append kb bucket (sorted `plusPtr` start) (end - start)
        pure end
    )
    0
    [0 .. buckets - 1]

-- | Appends bytes to a bucket.
append :: KeyBuckets -> Int -> Ptr Word8 -> Int -> IO ()
append kb bucket bytes size = do
  chunk <- unsafePackCStringLen (castPtr bytes, size)
  withMVar (kb.locks V.! bucket) $ \() -> B.appendFile (kb.paths V.! bucket) chunk

-- | The parts of the run (@Sediment.Build.addRunParts@) once every writer
-- has ended: one for each bucket, in the order of the keys. A part deletes
-- its bucket. It throws t'FileError' for a bucket that ends inside a
-- record; the run refuses two records of one key.
keyBucketParts :: KeyBuckets -> IO [RunPart]
keyBucketParts kb = mapM part (V.toList kb.paths)
  where
    part path = do
      size <- fromIntegral <$> getFileSize path
      pure RunPart {memory = keyPartBytes kb size, records = sortedRecords kb path size}

-- | The memory, in bytes, of a bucket of this size until its records are
-- written: the bucket, the entries that are sorted, the buffer of the sorted
-- records, and the records again, compressed.
keyPartBytes :: KeyBuckets -> Int -> Int
keyPartBytes kb size = 2 * size + (size `div` kb.smallest) * entryBytes kb + sortedBuffer

-- | The bytes of an entry of the sort: the key of a record, then where the
-- record starts, in 8 bytes.
entryBytes :: KeyBuckets -> Int
entryBytes kb = kb.keySize + 8

-- | The bytes of the buffer that takes the records of a bucket in their
-- order.
sortedBuffer :: Int
sortedBuffer = 4 * 1024 * 1024

-- | Gives an action the records of a bucket file of this many bytes in the
-- order of their keys, in strings of whole records, and deletes the file.
-- The memory of a string is used again when the action returns.
sortedRecords :: KeyBuckets -> FilePath -> Int -> (ByteString -> IO ()) -> IO ()
sortedRecords kb path size give = do
  withMemory size $ \from -> do
    when (size > 0) $ withFd path ReadOnly $ \fd -> readAt path fd 0 from size
    counted <- newIORef 0
    eachRecord kb path from size $ \_ _ -> readIORef counted >>= \n -> writeIORef counted $! n + 1
    count <- readIORef counted
    withMemory (count * entrySize) $ \entries -> do
      next <- newIORef entries
      eachRecord kb path from size $ \at _ -> do
        entry <- readIORef next
        copyBytes entry (from `plusPtr` at) kb.keySize
        pokeByteOff entry kb.keySize (fromIntegral at :: Word64)
        writeIORef next $! entry `plusPtr` entrySize
      sortBuffer (Layout entrySize 0 kb.keySize) entries (count * entrySize)
        >>= either (throwIO . FileError path . show) pure
      bytes <- unsafePackCStringLen (castPtr from, size)
      withMemory sortedBuffer $ \buffer -> inOrderOf bytes entries count buffer
  removeFile path
  where
    entrySize = entryBytes kb
    -- Copies the records to the buffer in the order of the entries, and gives
    -- it each time that the next one has no room
    inOrderOf :: ByteString -> Ptr Word8 -> Int -> Ptr Word8 -> IO ()
    inOrderOf bytes entries count buffer = go 0 0
      where
        filled used = when (used > 0) $ unsafePackCStringLen (castPtr buffer, used) >>= give
        go !n !used
          | n >= count = filled used
          | otherwise = do
              at <- fromIntegral <$> (peekByteOff entries (n * entrySize + kb.keySize) :: IO Word64)
              let record = runRecordSize kb.keySize bytes at
              if
                | used + record <= sortedBuffer -> do
                    unsafeUseAsCStringLen (unsafeDrop at bytes) $ \(start, _) ->
                      copyBytes (buffer `plusPtr` used) (castPtr start) record
                    go (n + 1) (used + record)
                | record > sortedBuffer -> do
                    filled used
                    give (unsafeTake record (unsafeDrop at bytes))
                    go (n + 1 :: Int) 0
                | otherwise -> filled used >> go n 0
