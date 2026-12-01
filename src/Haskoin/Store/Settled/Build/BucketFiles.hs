{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.BucketFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The bucket files of one kind of record, as step 2 of the first build
-- writes them: every file open at once, and each written at its end by
-- every task.
--
-- == The problem
--
-- Several tasks scan at once, and each has records for every bucket. A
-- bucket file must hold whole records, and nothing else matters: a later
-- step sorts it.
--
-- == The design
--
-- Each bucket has one file, which is opened once, to add at its end
-- (@O_APPEND@), and all the tasks write to it through the same
-- descriptor. A task writes a buffer of whole records with one call of
-- the system. The system puts the bytes of one such call at the end of
-- the file in one piece, whoever else writes: so the records of two
-- tasks never mix, and no task waits for a lock of this program.
--
-- A write that takes fewer bytes than it was given would break that:
-- the rest of the buffer would land after the records of another task,
-- with a record cut in two. On a file of a drive, this happens when the
-- drive is full or the process may write no more. So a short write is
-- an error that stops the build, and is never completed by a second
-- write.
--
-- Rejected:
--
-- * A file for each task and bucket. It needs no rule about the writes,
--   but the open files are the product of the two counts: 20,000 for 24
--   tasks and 850 buckets, where most systems allow a process 1,024.
-- * A file that is opened for each write and closed after it. The open
--   files are then no limit at all. But a file system gives a file that
--   grows room ahead only while it is open, and takes it back when the
--   file is closed: hundreds of files that grow together would be laid
--   out on the drive in pieces of one buffer.
-- * A lock of this program around the writes of a bucket: the system
--   has that lock already.
--
-- The open files are the count of the buckets. The plan keeps that count
-- below what the process may open
-- ('Haskoin.Store.Settled.Build.ScanPlan.planScan').
module Haskoin.Store.Settled.Build.BucketFiles
  ( BucketFiles,
    createBuckets,
    appendTo,
    bucketSizes,
    syncBuckets,
    closeBuckets,

    -- * Writes that are whole
    writeWhole,
  )
where

import Control.Exception (onException)
import Control.Monad (unless)
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word8)
import Foreign.Ptr (Ptr)
import System.Directory (createDirectoryIfMissing)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenFileFlags (..), OpenMode (WriteOnly), closeFd, defaultFileFlags, fdWriteBuf, openFd)
import System.Posix.Types (Fd)
import System.Posix.Unistd (fileSynchronise)

-- | The bucket files of one kind, open.
newtype BucketFiles = BucketFiles (V.Vector (FilePath, Fd))

-- | Creates the folder of the bucket files of one kind, and one empty
-- file for each of these paths, in the order of the buckets. A file
-- that exists stops it: step 2 starts in a folder that it has emptied.
createBuckets :: FilePath -> [FilePath] -> IO BucketFiles
createBuckets folder paths = do
  createDirectoryIfMissing True folder
  BucketFiles . V.fromList <$> open [] paths
  where
    flags = defaultFileFlags {append = True, exclusive = True, creat = Just 0o644}
    -- The files that are open are closed when one cannot be
    open _ [] = pure []
    open opened (path : rest) = do
      descriptor <- openFd path WriteOnly flags `onException` mapM_ closeFd opened
      ((path, descriptor) :) <$> open (descriptor : opened) rest

-- | Adds this count of bytes, whole records, at the end of the file of
-- a bucket, in one piece. Several threads may call it at once, for the
-- same bucket too.
appendTo :: BucketFiles -> Int -> Ptr Word8 -> Int -> IO ()
appendTo (BucketFiles files) bucket = uncurry writeWhole (files V.! bucket)

-- | Writes this count of bytes to an open file with one call of the
-- system, at the place where the descriptor is. Throws an 'IOError' when
-- the system takes fewer bytes: see the head of the module. The path is
-- for that message.
writeWhole :: FilePath -> Fd -> Ptr Word8 -> Int -> IO ()
writeWhole path descriptor bytes size = do
  written <- fdWriteBuf descriptor bytes (fromIntegral size)
  unless (fromIntegral written == size) . ioError . userError $
    path <> ": only " <> show written <> " of " <> show size <> " bytes could be written. Is the drive full?"

-- | The size in bytes of the file of each bucket, as the system has it
-- now.
bucketSizes :: BucketFiles -> IO (VU.Vector Int)
bucketSizes (BucketFiles files) = VU.fromList <$> mapM (fmap (fromIntegral . fileSize) . getFdStatus . snd) (V.toList files)

-- | Has the system write what the files hold to the drive, and returns
-- when it is there.
syncBuckets :: BucketFiles -> IO ()
syncBuckets (BucketFiles files) = V.mapM_ (fileSynchronise . snd) files

-- | Closes the files.
closeBuckets :: BucketFiles -> IO ()
closeBuckets (BucketFiles files) = V.mapM_ (closeFd . snd) files
