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
-- Nothing here is written to survive a loss of power: a bootstrap that
-- stops starts again from nothing ("Haskoin.Store.Bootstrap").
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
module Haskoin.Store.Settled.Build.Drive
  ( -- * Flat files
    createFlat,
    readAt,
    writeAt,
    withFd,

    -- * Memory
    withMemory,
    Arena,
    withArena,
    release,

    -- * A file read whole
    readStart,

    -- * Time
    timed,
  )
where

import Control.Exception (IOException, bracket, mask_, throwIO, try)
import Control.Monad (void, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Set qualified as Set
import Data.Word (Word8)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (Ptr, plusPtr)
import GHC.Clock (getMonotonicTime)
import Sediment.Drive (mallocForReads, readFileStart)
import System.IO (SeekMode (AbsoluteSeek))
import System.IO.Error (isFullError)
import System.Posix.Fcntl (Advice (..), fileAdvise, fileAllocate)
import System.Posix.Files (setFdSize)
import System.Posix.IO
  ( OpenFileFlags (..),
    OpenMode (ReadOnly, WriteOnly),
    closeFd,
    defaultFileFlags,
    fdReadBuf,
    fdSeek,
    fdWriteBuf,
    openFd,
  )
import System.Posix.IO qualified as Posix (OpenMode)
import System.Posix.Types (Fd)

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
              0 ->
                ioError . userError $
                  path
                    <> ": the file ends at byte "
                    <> show (at + got)
                    <> ", before the "
                    <> show size
                    <> " bytes that were to be read at byte "
                    <> show at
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
              0 ->
                ioError . userError $
                  path
                    <> ": only "
                    <> show written
                    <> " of "
                    <> show size
                    <> " bytes could be written at byte "
                    <> show at
                    <> ". Is the drive full?"
              more -> go (written + fromIntegral more)
  go 0

-- | Runs an action with a descriptor of a file that is there, for the
-- one thread that reads or writes at places of it.
withFd :: FilePath -> Posix.OpenMode -> (Fd -> IO a) -> IO a
withFd path mode = bracket (openFd path mode defaultFileFlags) closeFd

-- | Memory of the C heap that is freed when the run ends, however it
-- ends: the files that the readers load pass from thread to thread, and
-- a run that fails stops its threads wherever they are.
newtype Arena = Arena (IORef (Set.Set (Ptr Word8)))

-- | Runs an action with an arena, and frees what it still holds.
withArena :: (Arena -> IO a) -> IO a
withArena = bracket (Arena <$> newIORef Set.empty) (\(Arena live) -> readIORef live >>= mapM_ free)

-- | This count of bytes of an arena, at a place that 'readFileStart' reads
-- into.
allocate :: Arena -> Int -> IO (Ptr Word8)
allocate (Arena live) size = mask_ $ do
  memory <- mallocForReads size
  atomicModifyIORef' live (\held -> (Set.insert memory held, ()))
  pure memory

-- | Frees memory of an arena. Nothing may read it after the call.
release :: Arena -> Ptr Word8 -> IO ()
release (Arena live) memory = mask_ $ do
  held <- atomicModifyIORef' live (\held -> (Set.delete memory held, Set.member memory held))
  when held (free memory)

-- | Reads the first bytes of a file, this count at most, into memory of
-- an arena: the memory and the count of the bytes read, which is less only
-- when the file is shorter. A file that nothing is wanted from is not
-- opened: a chain of one block has no undo record, and its folder may have
-- no undo file.
--
-- This is how the scan reads a block file of a node, 128 MiB, whole and
-- once, with the other threads free to run. The read goes past the cache of
-- the system where the file system allows it ('readFileStart'): the
-- block files of a chain are many times the memory, and nothing reads them
-- again, so in the cache they would only push out the temporary files that
-- the build does read again. A file system that reads through the cache all
-- the same is told that the pages are not needed ('AdviceDontNeed' of
-- @posix_fadvise@). That is advice: an error is ignored.
readStart :: Arena -> FilePath -> Int -> IO (Ptr Word8, Int)
readStart arena path wanted
  | wanted <= 0 = (,0) <$> allocate arena 0
  | otherwise = do
      memory <- allocate arena wanted
      got <- readFileStart path memory wanted
      withFd path ReadOnly $ \descriptor ->
        void (try (fileAdvise descriptor 0 0 AdviceDontNeed) :: IO (Either IOException ()))
      pure (memory, got)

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
