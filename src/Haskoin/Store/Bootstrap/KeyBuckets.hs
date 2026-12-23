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
-- @Sediment.Build.addRun@ takes the records of a run in the order of
-- their keys. A bootstrap makes them in another order, on every core,
-- and on a main network they are far larger than the memory.
--
-- = The design
--
-- The records go to bucket files by the first 4 bytes of their keys, so
-- that the buckets follow each other in the order of the keys. Then one
-- bucket at a time is read, sorted and given to the run. The keys start
-- with a keyed hash, so the buckets are about equal, and their count
-- follows from the bytes that all the records take and the bytes that
-- one bucket may take ('keyBucketsFor').
--
-- Only the records of one address, whose keys start with the same 12
-- bytes, cannot be parted: a bucket is above the limit by what one
-- address has, about 30 bytes at most for each transaction of its
-- history.
--
-- = Memory
--
-- Nothing here is a list of records. A writer holds two buffers of
-- 'writerBuffer' bytes. The drain holds the bytes of one bucket, and for
-- each record its key and 8 bytes: less than twice the bucket, on the C
-- heap.
module Haskoin.Store.Bootstrap.KeyBuckets
  ( KeyBuckets (..),
    keyBucketsFor,
    newKeyBuckets,
    withKeyWriter,
    writerBuffer,
    drainKeyBuckets,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (throwIO)
import Control.Monad (foldM, foldM_, forM_, unless, when)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafePackCStringLen, unsafeUseAsCStringLen)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Vector qualified as V
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import System.Directory (getFileSize, removeFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | Files of the records of a run, in the order of the keys. A record is
-- the size of its key (4 bytes), the key, the size of its value (4
-- bytes) and the value, the sizes most significant byte first.
data KeyBuckets = KeyBuckets
  { paths :: !(V.Vector FilePath),
    locks :: !(V.Vector (MVar ())),
    -- | the bytes of every key
    keySize :: !Int
  }

-- | How many buckets keep each to a limit, in bytes, for records that
-- take so many bytes in all at most: one at least, and 65,536 at most.
keyBucketsFor ::
  -- | the bytes that a bucket may have
  Int ->
  -- | the bytes of all the records, with 8 bytes for each for its sizes
  Int ->
  Int
keyBucketsFor limit bytes = max 1 (min 65536 ((bytes + most - 1) `div` most))
  where
    most = max 1 limit

-- | So many buckets in a folder, with a name of their own, empty, for
-- records whose keys have this size.
newKeyBuckets :: FilePath -> String -> Int -> Int -> IO KeyBuckets
newKeyBuckets dir name keySize count = do
  let paths = V.fromList [dir </> printf "%s-%05d.dat" name n | n <- [0 .. max 1 count - 1]]
  V.forM_ paths $ \path -> B.writeFile path B.empty
  locks <- V.replicateM (V.length paths) (newMVar ())
  pure KeyBuckets {paths, locks, keySize}

-- | The bytes of each of the two buffers of a writer: 4 MiB. With a
-- thousand buckets a file still takes 4 kB at a time.
writerBuffer :: Int
writerBuffer = 4 * 1024 * 1024

-- | Runs an action with a writer of records, and has the last ones
-- written when it ends. Tasks may share the buckets, each with a writer
-- of its own, which one thread uses. The writer copies what it is given.
withKeyWriter :: KeyBuckets -> ((ByteString -> ByteString -> IO ()) -> IO a) -> IO a
withKeyWriter kb action =
  withMemory writerBuffer $ \buffer -> withMemory writerBuffer $ \sorted -> do
    used <- newIORef 0
    let flush = do
          size <- readIORef used
          when (size > 0) $ spread kb buffer sorted size
          writeIORef used 0
        put key value = do
          let size = 8 + B.length key + B.length value
          unless (B.length key == kb.keySize) $
            throwIO (FileError (V.head kb.paths) "a record of a run has a key of another size")
          before <- readIORef used
          when (before + size > writerBuffer) flush
          if size > writerBuffer
            then withMemory size $ \own -> do
              pokeRecord own key value
              bucket <- bucketAt kb own
              append kb bucket own size
            else do
              at <- readIORef used
              pokeRecord (buffer `plusPtr` at) key value
              writeIORef used (at + size)
    action put <* flush

-- | Writes a record at a place.
pokeRecord :: Ptr Word8 -> ByteString -> ByteString -> IO ()
pokeRecord at key value = do
  pokeSize at (B.length key)
  pokeBytes (at `plusPtr` 4) key
  pokeSize (at `plusPtr` (4 + B.length key)) (B.length value)
  pokeBytes (at `plusPtr` (8 + B.length key)) value

pokeBytes :: Ptr Word8 -> ByteString -> IO ()
pokeBytes to bytes = unsafeUseAsCStringLen bytes $ \(from, size) -> copyBytes to (castPtr from) size

-- | A size in 4 bytes, most significant first.
pokeSize :: Ptr Word8 -> Int -> IO ()
pokeSize at n = forM_ [0 .. 3] $ \i -> pokeByteOff at i (fromIntegral (n `shiftR` (24 - 8 * i)) :: Word8)

peekSize :: Ptr Word8 -> Int -> IO Int
peekSize at offset =
  foldM (\n i -> (\b -> n `shiftL` 8 .|. fromIntegral (b :: Word8)) <$> peekByteOff at (offset + i)) 0 [0 .. 3]

-- | The bucket of the record at a place, by the first 4 bytes of its key.
bucketAt :: KeyBuckets -> Ptr Word8 -> IO Int
bucketAt kb record = do
  first <- peekSize record 4
  pure ((first * V.length kb.paths) `shiftR` 32)

-- | Appends the records of a buffer to their buckets, through a second
-- buffer where those of a bucket are together.
spread :: KeyBuckets -> Ptr Word8 -> Ptr Word8 -> Int -> IO ()
spread kb buffer sorted size = do
  let buckets = V.length kb.paths
      each f = go 0
        where
          go at
            | at >= size = pure ()
            | otherwise = do
                let record = buffer `plusPtr` at
                value <- peekSize record (4 + kb.keySize)
                bucket <- bucketAt kb record
                let bytes = 8 + kb.keySize + value
                f bucket record bytes
                go (at + bytes)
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

-- | Gives every record of the buckets to an action, in the order of
-- their keys, one bucket in memory at a time, and deletes the buckets.
-- Gives the count of records. Throws t'FileError' for a key that two
-- records have, or a bucket that ends inside a record.
drainKeyBuckets :: KeyBuckets -> (ByteString -> ByteString -> IO ()) -> IO Int
drainKeyBuckets kb put = foldM one 0 (V.toList kb.paths)
  where
    keySize = kb.keySize
    -- the key of a record, then where the record starts
    entrySize = keySize + 8
    one done path = do
      size <- fromIntegral <$> getFileSize path
      count <- withMemory size $ \bytes -> do
        when (size > 0) $ withFd path ReadOnly $ \fd -> readAt path fd 0 bytes size
        count <- countRecords path bytes size
        withMemory (count * entrySize) $ \entries -> do
          index bytes entries count
          sortBuffer (Layout entrySize 0 keySize) entries (count * entrySize)
            >>= either (throwIO . FileError path . show) pure
          give path bytes entries count
        pure count
      removeFile path
      pure (done + count)
    countRecords :: FilePath -> Ptr Word8 -> Int -> IO Int
    countRecords path bytes size = go 0 0
      where
        go !n at
          | at == size = pure n
          | at + 8 + keySize > size = refuse "a bucket of records ends inside a record"
          | otherwise = do
              key <- peekSize bytes at
              unless (key == keySize) $ refuse "a record of a run has a key of another size"
              value <- peekSize bytes (at + 4 + keySize)
              let next = at + 8 + keySize + value
              if next > size then refuse "a bucket of records ends inside a record" else go (n + 1 :: Int) next
        refuse :: String -> IO a
        refuse = throwIO . FileError path
    index :: Ptr Word8 -> Ptr Word8 -> Int -> IO ()
    index bytes entries count = go 0 0
      where
        go n at
          | n >= count = pure ()
          | otherwise = do
              let entry = entries `plusPtr` (n * entrySize)
              copyBytes entry (bytes `plusPtr` (at + 4)) keySize
              pokeByteOff entry keySize (fromIntegral at :: Word64)
              value <- peekSize bytes (at + 4 + keySize)
              go (n + 1) (at + 8 + keySize + value)
    -- The run may keep a key or a value longer than the bucket is in
    -- memory, so it is given copies
    give :: FilePath -> Ptr Word8 -> Ptr Word8 -> Int -> IO ()
    give path bytes entries count = go 0 B.empty
      where
        go n before
          | n >= count = pure ()
          | otherwise = do
              let entry = entries `plusPtr` (n * entrySize) :: Ptr Word8
              key <- B.packCStringLen (castPtr entry, keySize)
              when (key == before) $ throwIO (FileError path "two records of a run have one key")
              at <- fromIntegral <$> (peekByteOff entry keySize :: IO Word64)
              size <- peekSize bytes (at + 4 + keySize)
              value <- B.packCStringLen (bytes `plusPtr` (at + 8 + keySize), size)
              put key value
              go (n + 1) key
