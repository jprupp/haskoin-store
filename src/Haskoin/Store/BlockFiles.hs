{-# LANGUAGE CApiFFI #-}

-- |
-- Module      : Haskoin.Store.BlockFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The reader of the block files of the node that the store follows: the
-- @blk*.dat@ and @rev*.dat@ of its @blocks@ folder, read where they are
-- (@docs\/shared-files.md@).
--
-- = Read, never written: a rule of the whole program
--
-- The store keeps no block files of its own, and never writes to a
-- node's. No module of the program creates, extends, cuts or removes a
-- @blk@, @rev@ or @xor.dat@ file; a t'BlockReader' is all there is, and
-- it reads records and does nothing else. The node's files are the node's:
-- it writes them, prunes them, reindexes them, and a byte that the store
-- changed would be a block that the node no longer has, or a chain that
-- it cannot start from. A store that kept a second copy would keep the
-- chain twice on the machine: hundreds of gigabytes, for bytes that the
-- node already has. So a store needs a node on its machine whose files it
-- can read ("Haskoin.Store.Node.Locate"), and refuses to start otherwise.
--
-- The tests and the benchmarks that need block files of a made-up chain
-- write them with a writer of their own, in their code
-- (@Haskoin.Store.Integration.BlockWriter@ of the internal library of the
-- tests), and read them through this
-- reader, as the store reads a node's.
--
-- = What the files hold
--
-- * @blkNNNNN.dat@: block records, each the disk magic, the length, the
--   block, in the order the node wrote them.
-- * @revNNNNN.dat@: undo records, each the disk magic, the length, the
--   undo data and a checksum. The undo record of a block is in the undo
--   file of the number of its block file.
-- * @xor.dat@, on Bitcoin only: a key of 8 bytes that masks every byte of
--   both kinds of file, which Bitcoin Core 28 and later make. Bitcoin Cash
--   Node has no such key.
--
-- The place of each block and of its undo record is in the database of
-- the store ("Haskoin.Store.Database.BlockIndex"), as the watch of the
-- node's files found it ("Haskoin.Store.Node.Watch").
--
-- = Many readers
--
-- A reader reads with @pread@ on a descriptor opened for reading, which
-- any number of threads share, so no lock is held across a read of the
-- disk.
module Haskoin.Store.BlockFiles
  ( -- * Reading a folder
    BlockReader,
    OpenError (..),
    openNodeReader,
    closeBlockReader,
    readerFolder,
    readerMagic,
    readerKey,
    Kind (..),
    fileName,

    -- * Reading
    readBlockBytes,
    readUndoData,
  )
where

import Control.Exception (Exception (..))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Internal (createAndTrim)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Word (Word32, Word8)
import Foreign.C.Error (throwErrnoIfMinus1Retry)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, plusPtr)
import Haskoin (BlockHash, ChainFamily (..), Network (..))
import Haskoin.Store.NodeFiles
  ( Place (..),
    XorKey,
    checkUndo,
    diskMagic,
    noXorKey,
    unmask,
    xorKey,
  )
import System.Directory (doesDirectoryExist, doesFileExist)
import System.FilePath ((</>))
import System.Posix.IO
  ( OpenMode (..),
    closeFd,
    defaultFileFlags,
    openFd,
  )
import System.Posix.Types (COff (..), CSsize (..), Fd (..))

-------------------------------------------------------------------------------
-- The folder
-------------------------------------------------------------------------------

-- | The two kinds of file.
data Kind = BlockKind | UndoKind
  deriving (Eq, Ord, Show)

-- | The name of a file of a kind and a number, as the nodes name it:
-- @blk00012.dat@, @rev00012.dat@.
fileName :: Kind -> Int -> FilePath
fileName kind n = prefix kind <> pad (show n) <> ".dat"
  where
    pad s = replicate (5 - length s) '0' <> s

prefix :: Kind -> String
prefix BlockKind = "blk"
prefix UndoKind = "rev"

-- | A node's folder of block and undo files, opened for reading only.
-- Nothing that takes it writes.
data BlockReader = BlockReader
  { folder :: !FilePath,
    magic :: !Word32,
    key :: !XorKey,
    -- | descriptors open for reading, shared by every reader
    readers :: !(IORef (Map (Kind, Int) Fd))
  }

-- | The folder that a reader reads.
readerFolder :: BlockReader -> FilePath
readerFolder r = r.folder

-- | The disk magic that frames the records of a folder.
readerMagic :: BlockReader -> Word32
readerMagic r = r.magic

-- | The key that masks the files of a folder: 'noXorKey' on Bitcoin Cash.
readerKey :: BlockReader -> XorKey
readerKey r = r.key

-- | Why the folder cannot be opened.
data OpenError
  = -- | the folder is not there
    FolderMissing !FilePath
  | -- | a folder of Bitcoin without its key
    KeyMissing !FilePath
  | -- | a key of the wrong size
    BadKey !String
  | -- | a network of Bitcoin Cash made by hand, whose disk magic is not
    -- known
    NoDiskMagic !String
  deriving (Eq, Show)

instance Exception OpenError where
  displayException = \case
    FolderMissing d -> "The folder of block files " <> d <> " is not there."
    KeyMissing d -> "The folder of block files " <> d <> " has no xor.dat: its files cannot be read."
    BadKey e -> "The key of the block files: " <> e
    NoDiskMagic n -> "The disk magic of the files of network " <> n <> " is not known."

-- | Open the blocks folder of a node for reading only: its disk magic, and
-- on Bitcoin its key (@xor.dat@, which a node of Bitcoin Core 28 or later
-- always has). Nothing in the folder is written, cut, removed or locked,
-- now or later: a t'BlockReader' cannot. The folder is the one that
-- "Haskoin.Store.Node.Locate" checked to be the node's.
openNodeReader :: Network -> FilePath -> IO (Either OpenError BlockReader)
openNodeReader net dir = case diskMagic net of
  Nothing -> return (Left (NoDiskMagic net.name))
  Just magic -> do
    exists <- doesDirectoryExist dir
    if not exists
      then return (Left (FolderMissing dir))
      else case net.chain of
        BitcoinCash -> Right <$> make magic noXorKey
        Bitcoin -> do
          let path = dir </> "xor.dat"
          have <- doesFileExist path
          if have
            then B.readFile path >>= either (return . Left . BadKey) (fmap Right . make magic) . xorKey
            else return (Left (KeyMissing dir))
  where
    make magic key = do
      readers <- newIORef Map.empty
      return BlockReader {folder = dir, magic, key, readers}

-- | Close every descriptor of a reader. It must not be used after.
closeBlockReader :: BlockReader -> IO ()
closeBlockReader r = readIORef r.readers >>= mapM_ closeFd . Map.elems

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | The block at a place, as the bytes of the network, unmasked, or
-- 'Nothing' if the file does not have all of them. Its hash is not
-- checked: a place comes from the database, which names what the watch
-- of the store found in the node's folder ("Haskoin.Store.Node.Watch").
readBlockBytes :: BlockReader -> Place -> IO (Maybe ByteString)
readBlockBytes bf place = do
  fd <- descriptor bf BlockKind place.file
  bytes <- preadBytes fd place.offset place.size
  return $
    if B.length bytes == place.size
      then Just (unmask bf.key place.offset bytes)
      else Nothing

-- | The undo data at a place, checked against the hash of the parent of
-- its block ('checkUndo').
readUndoData :: BlockReader -> Place -> BlockHash -> IO (Either String ByteString)
readUndoData bf place parent = do
  fd <- descriptor bf UndoKind place.file
  bytes <- preadBytes fd place.offset (place.size + 32)
  return $
    if B.length bytes == place.size + 32
      then checkUndo parent (unmask bf.key place.offset bytes)
      else Left "the undo record is not whole in the file"

-- | The descriptor open for reading of a file, shared by every reader.
-- Two readers that open it at once keep one, and the other closes its own.
descriptor :: BlockReader -> Kind -> Int -> IO Fd
descriptor bf kind n =
  Map.lookup (kind, n) <$> readIORef bf.readers >>= \case
    Just fd -> return fd
    Nothing -> do
      fd <- openFd (bf.folder </> fileName kind n) ReadOnly defaultFileFlags
      (kept, extra) <- atomicModifyIORef' bf.readers $ \m -> case Map.lookup (kind, n) m of
        Just other -> (m, (other, Just fd))
        Nothing -> (Map.insert (kind, n) fd m, (fd, Nothing))
      mapM_ closeFd extra
      return kept

-------------------------------------------------------------------------------
-- The system
-------------------------------------------------------------------------------

foreign import capi safe "unistd.h pread"
  c_pread :: CInt -> Ptr Word8 -> CSize -> COff -> IO CSsize

-- | At most so many bytes of a file from an offset: fewer at its end.
preadBytes :: Fd -> Int -> Int -> IO ByteString
preadBytes (Fd fd) offset count
  | count <= 0 || offset < 0 = return B.empty
  | otherwise = createAndTrim count (go 0)
  where
    go got buf
      | got == count = return got
      | otherwise = do
          n <-
            throwErrnoIfMinus1Retry "pread" $
              c_pread fd (buf `plusPtr` got) (fromIntegral (count - got)) (fromIntegral (offset + got))
          if n == 0 then return got else go (got + fromIntegral n) buf
