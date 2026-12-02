-- |
-- Module      : Haskoin.Store.Settled.Build.Drive
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the steps of the first build ask of the drive, beside the bucket
-- files of "Haskoin.Store.Settled.Build.BucketFiles".
--
-- == The problem
--
-- A step is done when its marker is there, and the marker must say the
-- truth after a loss of power. So every file of a step is written to
-- the drive, and not only given to the system, before the marker, and
-- the marker itself is there whole or not at all ('writeDurably',
-- 'syncFile', 'syncFolder').
--
-- A flat file is written by several tasks, each at the place of its
-- records, and read back by parts. It gets its whole size when it is
-- created ('createFlat'), and a task reads or writes a part through a
-- descriptor of its own ('readAt', 'writeAt'): the @unix@ package has
-- no call that reads or writes at a place, so a descriptor that two
-- tasks shared would have its place moved by one under the other.
--
-- The reads and the writes go through descriptors, with calls that
-- leave the other threads of the program free: a read through a
-- 'System.IO.Handle' holds one of the few threads of the runtime for as
-- long as the drive takes.
--
-- The join of the base and recent files, which writes a second copy of
-- them, asks the room on the drive first ('freeBytes').
module Haskoin.Store.Settled.Build.Drive
  ( -- * Files that are whole after a loss of power
    writeDurably,
    writeDurablyWith,
    syncFile,
    syncFolder,
    removeIfThere,
    removeDurably,
    readDecoded,
    sizesDiffer,

    -- * Flat files
    createFlat,
    readAt,
    writeAt,
    withFd,

    -- * Room
    freeBytes,

    -- * Memory
    withMemory,
    Arena,
    withArena,
    allocate,
    release,

    -- * A file read whole
    readStart,
    readStartWith,
    pieceSize,

    -- * Time
    timed,
  )
where

import Control.Exception (IOException, bracket, mask_, onException, throwIO, try)
import Control.Monad (void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Set qualified as Set
import Data.Word (Word64, Word8)
import Foreign.C.Error (throwErrnoPathIfMinus1_)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Alloc (alloca, free, mallocBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (peek)
import GHC.Clock (getMonotonicTime)
import System.Directory (doesFileExist, removeFile, renameFile)
import System.FilePath (takeDirectory)
import System.IO (Handle, IOMode (WriteMode), SeekMode (AbsoluteSeek), withBinaryFile)
import System.IO.Error (isFullError)
import System.Posix.Fcntl (Advice (..), fileAdvise, fileAllocate)
import System.Posix.Files (FileStatus, fileSize, getFdStatus, getFileStatus, setFdSize)
import System.Posix.IO (OpenFileFlags (..), OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, fdReadBuf, fdSeek, fdWriteBuf, openFd)
import System.Posix.IO qualified as Posix (OpenMode)
import System.Posix.Types (Fd)
import System.Posix.Unistd (fileSynchronise)
import Text.Printf (printf)

-- | Writes a file so that it is there whole, or not at all, also after a
-- loss of power: under another name, to the drive, then renamed.
writeDurably :: FilePath -> ByteString -> IO ()
writeDurably path bytes = writeDurablyWith path (`BS.hPut` bytes)

-- | Writes a file as 'writeDurably' does, with an action that writes
-- its bytes, and gives what the action gives: for a file that is not in
-- memory whole. When the action fails, the file under the other name is
-- removed, and the file that was there stays.
writeDurablyWith :: FilePath -> (Handle -> IO a) -> IO a
writeDurablyWith path write = do
  written <- (withBinaryFile temporary WriteMode write <* syncFile temporary) `onException` removeIfThere temporary
  renameFile temporary path
  syncFolder (takeDirectory path)
  pure written
  where
    temporary = path <> ".new"

-- | Has the system write a file to the drive.
syncFile :: FilePath -> IO ()
syncFile path = bracket (openFd path WriteOnly defaultFileFlags) closeFd fileSynchronise

-- | Has the system write the names of the files of a folder to the
-- drive.
syncFolder :: FilePath -> IO ()
syncFolder path = bracket (openFd path ReadOnly defaultFileFlags {directory = True}) closeFd fileSynchronise

-- | Removes a file, if it is there.
removeIfThere :: FilePath -> IO ()
removeIfThere path = doesFileExist path >>= \there -> when there (removeFile path)

-- | Removes a file, if it is there, and has the system write the names
-- of its folder to the drive: for a marker, whose removal must be on
-- the drive before the files that it describes are touched.
removeDurably :: FilePath -> IO ()
removeDurably path = doesFileExist path >>= \there -> when there (removeFile path >> syncFolder (takeDirectory path))

-- | What a decoder gives for the bytes of a file, such as the marker
-- of a step: 'Nothing' when the file is not there, cannot be read, or
-- does not decode, which a marker of another version of the indexer
-- does not.
readDecoded :: (ByteString -> Either String a) -> FilePath -> IO (Maybe a)
readDecoded decoder path = do
  bytes <- try (BS.readFile path) :: IO (Either IOException ByteString)
  pure (either (const Nothing) (either (const Nothing) Just . decoder) bytes)

-- | The first file of a list that is not there with exactly its count
-- of bytes, with what is wrong, or 'Nothing' when each one is: for a
-- step that looks at the files that it reads before it deletes anything
-- of its own. A file of another size is not the one that a marker
-- describes, and a file that is not there was deleted since.
sizesDiffer :: [(FilePath, Int)] -> IO (Maybe String)
sizesDiffer = \case
  [] -> pure Nothing
  (path, size) : rest ->
    (try (getFileStatus path) :: IO (Either IOException FileStatus)) >>= \case
      Left _ -> pure (Just (path <> " is not there"))
      Right status
        | fromIntegral (fileSize status) /= size ->
            pure (Just (printf "%s has %d bytes, and the markers of the build say %d" path (fromIntegral (fileSize status) :: Int) size))
        | otherwise -> sizesDiffer rest

-- | Creates a flat file of this size in bytes. The file system is asked
-- for the whole room at once, so that it gives room in one piece when it
-- can, and so that a drive that is too small is seen now: that error is
-- thrown. A file system that cannot give room ahead sets the size only.
-- A file that exists stops it: a step starts in folders that it has
-- emptied.
createFlat :: FilePath -> Int -> IO ()
createFlat path size =
  bracket (openFd path WriteOnly defaultFileFlags {creat = Just 0o644, exclusive = True}) closeFd $ \descriptor ->
    when (size > 0) $ do
      reserved <- try (fileAllocate descriptor 0 (fromIntegral size))
      case reserved of
        Left failure | isFullError failure -> throwIO failure
        Left _ -> setFdSize descriptor (fromIntegral size)
        Right () -> pure ()

-- | The most bytes that one call of the system is asked to read or to
-- write. Linux takes 2 GB less a page in one call, and gives fewer bytes
-- than asked above that.
largestCall :: Int
largestCall = 1024 * 1024 * 1024

-- | Reads this count of bytes at a place of a file into memory, through
-- a descriptor that no other thread uses. Throws an 'IOError' when the
-- file ends before: the path is for that message.
readAt :: FilePath -> Fd -> Int -> Ptr Word8 -> Int -> IO ()
readAt path descriptor at memory size = do
  _ <- fdSeek descriptor AbsoluteSeek (fromIntegral at)
  -- A read may give fewer bytes than it was asked for before the end of
  -- the file: only a read that gives none says that the file ends
  let fill got
        | got >= size = pure ()
        | otherwise =
            fdReadBuf descriptor (memory `plusPtr` got) (fromIntegral (min largestCall (size - got))) >>= \case
              0 -> ioError . userError $ path <> ": the file ends at byte " <> show (at + got) <> ", before the " <> show size <> " bytes that were to be read at byte " <> show at
              more -> fill (got + fromIntegral more)
  fill 0

-- | Writes this count of bytes at a place of a flat file, through a
-- descriptor that no other thread uses. Throws an 'IOError' when the
-- system takes no byte, as on a drive that is full: the path is for
-- that message.
--
-- Unlike a write at the end of a bucket file
-- ('Haskoin.Store.Settled.Build.BucketFiles.writeWhole'), a write at a place
-- that the system cut short is completed by a second call: nobody else
-- writes these bytes of the file.
writeAt :: FilePath -> Fd -> Int -> Ptr Word8 -> Int -> IO ()
writeAt path descriptor at bytes size = do
  _ <- fdSeek descriptor AbsoluteSeek (fromIntegral at)
  let go written
        | written >= size = pure ()
        | otherwise =
            fdWriteBuf descriptor (bytes `plusPtr` written) (fromIntegral (min largestCall (size - written))) >>= \case
              0 -> ioError . userError $ path <> ": only " <> show written <> " of " <> show size <> " bytes could be written at byte " <> show at <> ". Is the drive full?"
              more -> go (written + fromIntegral more)
  go 0

-- | Runs an action with a descriptor of a file that is there, for the
-- one thread that reads or writes at places of it.
withFd :: FilePath -> Posix.OpenMode -> (Fd -> IO a) -> IO a
withFd path mode = bracket (openFd path mode defaultFileFlags) closeFd

-- | The bytes that the indexer may still take on the drive of a file or
-- a folder: what @statvfs@ gives a program that has not the rights of
-- the administrator of the system. Throws an 'IOError' that names the
-- path when the system cannot say.
freeBytes :: FilePath -> IO Word64
freeBytes path = withCString path $ \name -> alloca $ \bytes -> do
  throwErrnoPathIfMinus1_ "statvfs" path (c_freeBytes name bytes)
  peek bytes

-- | @haskoin_store_free_bytes@ of @cbits\/haskoin_store_room.h@.
foreign import ccall safe "haskoin_store_free_bytes"
  c_freeBytes :: CString -> Ptr Word64 -> IO CInt

-- | Memory of the C heap that is freed when the run ends, however it
-- ends: the files that the readers load pass from thread to thread, and
-- a run that fails stops its threads wherever they are.
newtype Arena = Arena (IORef (Set.Set (Ptr Word8)))

-- | Runs an action with an arena, and frees what it still holds.
withArena :: (Arena -> IO a) -> IO a
withArena = bracket (Arena <$> newIORef Set.empty) (\(Arena live) -> readIORef live >>= mapM_ free)

-- | This count of bytes of an arena.
allocate :: Arena -> Int -> IO (Ptr Word8)
allocate (Arena live) size = mask_ $ do
  memory <- mallocBytes (max 1 size)
  atomicModifyIORef' live (\held -> (Set.insert memory held, ()))
  pure memory

-- | Frees memory of an arena. Nothing may read it after the call.
release :: Arena -> Ptr Word8 -> IO ()
release (Arena live) memory = mask_ $ do
  held <- atomicModifyIORef' live (\held -> (Set.delete memory held, Set.member memory held))
  when held (free memory)

-- | Reads the first bytes of a file, this count at most, into memory of
-- an arena: the memory and the count of the bytes read. A file that
-- nothing is wanted from is not opened: a chain of one block has no undo
-- record, and its folder may have no undo file.
--
-- The file is read through its descriptor, with calls that leave the
-- other threads of the program free: a read through a
-- 'System.IO.Handle' holds one of the few threads of the runtime for as
-- long as the drive takes, and every other thread with it at the next
-- collection.
--
-- This is how the steps read a block file of a node, 128 MiB, whole and
-- once. So the system is told that the file is read from start to end,
-- which makes it read further ahead, and, once the bytes are in the
-- memory of the arena, that its pages of the file are not needed
-- ('AdviceSequential', 'AdviceDontNeed' of @posix_fadvise@). A
-- bootstrap of Bitcoin reads 1.6 TB of block files this way, each byte
-- once in a pass: pages that the system would keep, count against the
-- memory limit of the unit, and have to free later for the pages that
-- the same steps write and read again. The effect of the advice was not
-- measured apart from the other changes of the read path. Both are
-- advice: a file system that takes none answers an error, which is
-- ignored.
readStart :: Arena -> FilePath -> Int -> IO (Ptr Word8, Int)
readStart = readStartWith (\_ _ _ -> pure ())

-- | 'readStart', with an action on each piece of the file as soon as it
-- is read: its memory, its offset in the file and its count of bytes.
-- A piece is what one read gave, 'pieceSize' bytes at most, and the
-- action sees the pieces in the order of the file.
--
-- For the unmasking of the files of a node: done on the whole file
-- after the read, it reads and writes 128 MiB that have left the caches
-- of the processor, a pass over the memory as long as the read itself
-- on the owner's server (180 seconds of the scan of Bitcoin). On a piece
-- that was just read, it works in the cache.
readStartWith :: (Ptr Word8 -> Int -> Int -> IO ()) -> Arena -> FilePath -> Int -> IO (Ptr Word8, Int)
readStartWith action arena path wanted
  | wanted <= 0 = (,0) <$> allocate arena 0
  | otherwise =
      bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \descriptor -> do
        size <- min wanted . fromIntegral . fileSize <$> getFdStatus descriptor
        memory <- allocate arena size
        advise descriptor AdviceSequential
        -- A read may give fewer bytes than it was asked for before the
        -- end of the file: only a read that gives none says that the
        -- file ends
        let fill got
              | got >= size = pure got
              | otherwise =
                  fdReadBuf descriptor (memory `plusPtr` got) (fromIntegral (min pieceSize (size - got))) >>= \case
                    0 -> pure got
                    more -> do
                      action (memory `plusPtr` got) got (fromIntegral more)
                      fill (got + fromIntegral more)
        got <- fill 0
        advise descriptor AdviceDontNeed
        pure (memory, got)
  where
    advise descriptor advice =
      void (try (fileAdvise descriptor 0 0 advice) :: IO (Either IOException ()))

-- | The bytes of a read of 'readStartWith': 1 MiB, which stays in the
-- caches of the processor until the action has seen it.
pieceSize :: Int
pieceSize = 1024 * 1024

-- | Runs an action with this count of bytes of memory of the C heap,
-- which the collector does not manage and does not move, and frees
-- them.
withMemory :: Int -> (Ptr Word8 -> IO a) -> IO a
withMemory size = bracket (mallocBytes (max 1 size)) free

-- | The result of an action and the time it took, in seconds.
timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTime
  result <- action
  end <- getMonotonicTime
  pure (result, end - start)
