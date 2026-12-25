{-# LANGUAGE CApiFFI #-}

-- |
-- Module      : Haskoin.Store.BlockFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The one reader of a node's @blocks@ folder: the @blk*.dat@ and
-- @rev*.dat@ files, read where they are (@docs\/shared-files.md@,
-- @docs\/block-files.md@). Every part of the store that opens the folder
-- opens it here: the follower and the request handlers, the watch of the
-- node's files ("Haskoin.Store.Node.Watch"), the check of a folder
-- ("Haskoin.Store.Node.Locate") and the bootstrap
-- ("Haskoin.Store.Bootstrap", whose map of the folder is
-- "Haskoin.Store.Bootstrap.Survey"). So a change of the files of a node is
-- a change of this module alone. What the bytes of a record mean is in
-- the pure modules of "Haskoin.Store.NodeFiles"; here are only the opening
-- of the folder, its key, and the reads.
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
-- No lock is taken either: the node runs and writes while its files are
-- read.
--
-- The tests and the benchmarks that need block files of a made-up chain
-- write them with a writer of their own, in their code
-- (@Haskoin.Store.Integration.BlockWriter@ of the internal library of the
-- tests), and read them through this reader, as the store reads a node's.
--
-- = What the files hold
--
-- * @blkNNNNN.dat@: block records, each the disk magic, the length, the
--   block, in the order the node wrote them.
-- * @revNNNNN.dat@: undo records, each the disk magic, the length, the
--   undo data and a checksum. The undo record of a block is in the undo
--   file of the number of its block file.
-- * @xor.dat@, on Bitcoin only: a key of 8 bytes that masks every byte
--   of both kinds of file, which Bitcoin Core 28 and later make. Bitcoin
--   Cash Node does not know the file, and an @xor.dat@ in its folder is
--   ignored ('openNodeReader').
--
-- The place of each block and of its undo record is in the database of
-- the store ("Haskoin.Store.Database.BlockIndex"), as the watch of the
-- node's files found it.
--
-- = Two ways to read
--
-- * __A record at a known place__ ('readBlockBytes', 'readUndoData',
--   'readUndoBytes'): a block, an undo record, or a slice of one, such as
--   the bytes of one transaction. The follower, the request handlers and
--   the bootstrap read so, many threads at once. The descriptor of each
--   file is opened the first time that one of its records is read, and
--   kept: every thread shares it, and reads with @pread@, at an offset,
--   so no lock is held across a read of the disk and no thread moves what
--   another reads. A mainnet node has about 11,000 files, so a reader can
--   hold that many descriptors in the end. The program raises its limit
--   of open files at its start, and a store that follows its node refuses
--   to start under a limit that cannot hold them
--   ('Haskoin.Store.Settled.Build.Machine.raiseOpenFiles',
--   'Haskoin.Store.Settled.Build.Machine.roomForFolder').
-- * __A walk of a whole file__ ('withNodeFile'): the watch, the check of
--   a folder and the bootstrap's map step through every record of a file.
--   They open the file anew each time and close it after: they must see
--   what the name holds now, a file that the node has just started, or a
--   folder that was replaced, and not the file that a kept descriptor
--   still holds open.
--
-- = Failures
--
-- * A file that does not hold the whole of a record, which the node may
--   still be writing, is a value: 'Nothing', or 'Left' for an undo record.
--   So is a file that is not there, which the node pruned, or removed when
--   it indexed its files again: the record is not at that place, and may
--   be at another. The caller decides what that means.
-- * An undo record whose checksum is not the one of its data and of the
--   hash of the parent of its block is a 'Left' ('readUndoData').
-- * A walk of a file that is not there throws an 'IOError'
--   ('withNodeFile'), or is a 'Nothing' for a caller that listed the files
--   first, since the node can remove one after ('withListedFile').
-- * Any other failure of the system, such as a file that may not be read
--   or too many open files, throws an 'IOError'.
--
-- The size of the file is looked at before a read of more than 64 KiB: a
-- place that the records of a file that the node wrote again name can be
-- gigabytes long, more than any file of the node, and the memory taken for
-- it would stop the program. A shorter read takes its memory first, and
-- gives 'Nothing' if the file holds fewer bytes: one @fstat@ would cost
-- more than the read of a transaction.
--
-- A read is tried first from the page cache of the system, with an unsafe
-- call that does not wait for the drive (@cbits\/haskoin_store_read.c@),
-- and only bytes that are not there are read with a safe call, which may
-- wait: a safe call hands the capability over to another thread of the
-- system and back, which costs more than the read of a transaction.
module Haskoin.Store.BlockFiles
  ( -- * Opening a folder
    BlockReader (path, network, magic, key),
    OpenError (..),
    openNodeReader,
    closeBlockReader,
    tellingReads,
    Kind (..),
    fileName,
    fileNumbers,

    -- * A record at a known place
    readBlockBytes,
    readUndoData,
    readUndoBytes,
    checksumSize,
    notHeld,

    -- * A walk of a whole file
    withNodeFile,
    withListedFile,

    -- * A read of any file
    preadBytes,
  )
where

import Control.Exception (Exception (..), bracket, tryJust)
import Control.Monad (guard)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Internal (createAndTrim)
import Data.ByteString.Unsafe qualified as BU
import Data.Char (isDigit)
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Int (Int64)
import Data.List (sort, stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Error (throwErrnoIfMinus1Retry)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin (BlockHash, ChainFamily (..), Net, Network)
import Haskoin.Store.NodeFiles
  ( File (..),
    Place (..),
    XorKey,
    checkUndo,
    checksumSize,
    diskMagic,
    noXorKey,
    xorKey,
  )
import Haskoin.Store.NodeFiles qualified as NodeFiles
import Haskoin.Store.Settled.Kernel.Scan (unmaskInPlace)
import Sediment.CacheFirst (fromDrive)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath (stripExtension, (</>))
import System.IO.Error (isDoesNotExistError)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO
  ( OpenMode (..),
    closeFd,
    defaultFileFlags,
    openFd,
  )
import System.Posix.Types (COff (..), CSsize (..), Fd (..))
import Text.Printf (printf)
import Text.Read (readMaybe)

-------------------------------------------------------------------------------
-- The folder
-------------------------------------------------------------------------------

-- | The two kinds of file that hold records.
data Kind
  = -- | @blk*.dat@
    BlockFile
  | -- | @rev*.dat@
    UndoFile
  deriving (Eq, Ord, Show)

-- | The start of the name of the files of a kind.
prefix :: Kind -> String
prefix BlockFile = "blk"
prefix UndoFile = "rev"

-- | The name of a file of a kind and a number, as the nodes name it:
-- @blk00012.dat@, @rev00012.dat@.
fileName :: Kind -> Int -> FilePath
fileName kind = printf "%s%05d.dat" (prefix kind)

-- | A node's @blocks@ folder, opened for reading only, with what it takes
-- to read its files. Nothing that takes it writes.
data BlockReader (n :: Net) = BlockReader
  { -- | the folder: @blocks@ in the data directory of the node for
    -- mainnet, and in a folder of that directory for another network
    path :: !FilePath,
    -- | the network of the node, for the magic bytes of its records and
    -- for its first block
    network :: !(Network n),
    -- | the four bytes that start each record of the files: those of the
    -- messages of the network on Bitcoin, and others on Bitcoin Cash
    -- ('Haskoin.Store.NodeFiles.diskMagic')
    magic :: !Word32,
    -- | the key that masks the files
    key :: !XorKey,
    -- | whether the key masks anything: a key of zeros leaves the bytes
    -- as they are read
    masked :: !Bool,
    -- | the 8 bytes of the key, for the C code that unmasks
    keyBytes :: !ByteString,
    -- | descriptors open for reading, shared by every reader of a record
    descriptors :: !(IORef (Map (Kind, Int) Fd)),
    -- | told of each read before it is made ('tellingReads')
    asked :: !(Kind -> Place -> IO ())
  }

-- | Why the folder cannot be opened.
data OpenError
  = -- | the folder is not there
    FolderMissing !FilePath
  | -- | a folder of Bitcoin without its key
    KeyMissing !FilePath
  | -- | a key of the wrong size, on Bitcoin: the file, and what is wrong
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

-- | Open the blocks folder of a node for reading only: its disk magic,
-- and on Bitcoin its key (@xor.dat@), which must be there: a node of
-- Bitcoin Core 28 or later always makes one, with zeros for a folder that
-- an older node began.
--
-- On Bitcoin Cash the key is zeros, which masks nothing, and an
-- @xor.dat@ in the folder is ignored. The store reads the files as the
-- node does, and Bitcoin Cash Node (29.2) does not know the file: it
-- writes and reads its files unmasked whatever lies in the folder. If a
-- later Bitcoin Cash Node adopts the key, every read fails its check of a
-- hash or of a checksum, loudly, and this is the place to change.
--
-- Nothing in the folder is written, cut, removed or locked, now or later:
-- a t'BlockReader' cannot. No file is opened yet: a file is opened the
-- first time that it is read, so the files that the node makes later are
-- read as well as those that it had. The folder is the one that
-- "Haskoin.Store.Node.Locate" checked to be the node's.
openNodeReader :: Network n -> FilePath -> IO (Either OpenError (BlockReader n))
openNodeReader net dir = case diskMagic net of
  Nothing -> pure (Left (NoDiskMagic net.name))
  Just magic -> do
    exists <- doesDirectoryExist dir
    have <- doesFileExist file
    case (exists, net.chain, have) of
      (False, _, _) -> pure (Left (FolderMissing dir))
      (True, BitcoinCash, _) -> Right <$> make magic noXorKey
      (True, Bitcoin, False) -> pure (Left (KeyMissing dir))
      (True, Bitcoin, True) ->
        B.readFile file >>= either (pure . Left . BadKey . ((file <> ": ") <>)) (fmap Right . make magic) . xorKey
  where
    file = dir </> "xor.dat"
    make magic key = do
      descriptors <- newIORef Map.empty
      -- the key masks nothing if it turns zeros into zeros
      let keyBytes = NodeFiles.unmask key 0 (B.replicate 8 0)
          masked = B.any (/= 0) keyBytes
      pure BlockReader {path = dir, network = net, magic, key, masked, keyBytes, descriptors, asked = \_ _ -> pure ()}

-- | Close every descriptor that the reads of records kept. The reader
-- must not be used after.
closeBlockReader :: BlockReader n -> IO ()
closeBlockReader r = readIORef r.descriptors >>= mapM_ closeFd . Map.elems

-- | The same reader, which tells an action of the file and the bytes of
-- each read that is asked of it, before the read: it exists for the tests
-- only, which count what the store asks for. How many calls of the system
-- a read takes is not told.
tellingReads :: (Kind -> Place -> IO ()) -> BlockReader n -> BlockReader n
tellingReads asked r = r {asked}

-- | The numbers of the files of a kind in the folder, rising. An undo
-- file has the number of its block file.
fileNumbers :: BlockReader n -> Kind -> IO [Int]
fileNumbers r kind = sort . mapMaybe number <$> listDirectory r.path
  where
    number name = do
      digits <- stripPrefix (prefix kind) =<< stripExtension "dat" name
      guard (length digits >= 5 && all isDigit digits)
      readMaybe digits

-------------------------------------------------------------------------------
-- A record at a known place
-------------------------------------------------------------------------------

-- | The block at a place, as the bytes of the network, unmasked, or
-- 'Nothing' if the file does not have all of them, or is not there. Its
-- hash is not checked: the node can still be writing the last block of a
-- file, and after a crash it writes other blocks over the newest ones, so
-- the caller checks that the header has the hash of the block that it
-- expects ("Haskoin.Store.Node.Shared").
readBlockBytes :: BlockReader n -> Place -> IO (Maybe ByteString)
readBlockBytes r = readRecord r BlockFile 0

-- | The undo data at a place, checked against its checksum and the hash
-- of the parent of its block ('checkUndo'). 'Left' says why it is not:
-- the file does not hold the whole record, or is not there ('notHeld'), or
-- the checksum differs.
readUndoData :: BlockReader n -> Place -> BlockHash -> IO (Either String ByteString)
readUndoData r place parent =
  readRecord r UndoFile checksumSize place <&> \case
    Just bytes -> checkUndo parent bytes
    Nothing -> Left (notHeld UndoFile place)

-- | Bytes of an undo file at a place, unmasked, or 'Nothing' if the file
-- does not have all of them: a part of an undo record, such as the coins
-- of one transaction ("Haskoin.Store.Database.Bodies"). Nothing is
-- checked: the checksum is over the whole record, and the caller checks
-- what it reads.
readUndoBytes :: BlockReader n -> Place -> IO (Maybe ByteString)
readUndoBytes r = readRecord r UndoFile 0

-- | Why the bytes at a place could not be read, for a caller that cannot go
-- on without them: a read gives nothing in both cases.
notHeld :: Kind -> Place -> String
notHeld kind place = fileName kind place.file <> " is not there, or ends inside the record"

-- | The bytes at a place of a file, and some more after them, unmasked,
-- or 'Nothing' if the file does not hold them all, or is not there.
readRecord :: BlockReader n -> Kind -> Int -> Place -> IO (Maybe ByteString)
readRecord r kind more place =
  descriptor r kind place.file >>= \case
    Nothing -> pure Nothing
    Just fd -> do
      size <-
        if wanted > 65536
          then fromIntegral . fileSize <$> getFdStatus fd
          else pure (place.offset + wanted)
      if place.offset < 0 || place.size < 0 || place.offset + wanted > size
        then pure Nothing
        else do
          r.asked kind Place {file = place.file, offset = place.offset, size = wanted}
          bytes <- preadBytes fd place.offset wanted (unmasking r place.offset)
          pure (if B.length bytes == wanted then Just bytes else Nothing)
  where
    wanted = place.size + more

-- | What takes the mask off the bytes read at an offset, where they were
-- read: no copy. Nothing for a key of zeros. Up to 64 KiB, such as a
-- transaction, in an unsafe call: a safe one hands the capability to
-- another thread of the system and back, which costs more than the work.
unmasking :: BlockReader n -> Int -> Ptr Word8 -> Int -> IO ()
unmasking r offset buffer count
  | not r.masked = pure ()
  | count <= 65536 =
      BU.unsafeUseAsCString r.keyBytes $ \keyPtr ->
        c_unmaskSmall buffer (fromIntegral (max 0 count)) (castPtr keyPtr) (fromIntegral offset)
  | otherwise = unmaskInPlace r.key offset buffer count

-- | The descriptor open for reading of a file, shared by every reader, or
-- 'Nothing' if the file is not there: the next read looks for it again.
-- Two readers that open it at once keep one, and the other closes its own.
descriptor :: BlockReader n -> Kind -> Int -> IO (Maybe Fd)
descriptor r kind n =
  Map.lookup (kind, n) <$> readIORef r.descriptors >>= \case
    kept@(Just _) -> pure kept
    Nothing -> openIfThere r kind n >>= traverse keep
  where
    keep fd = do
      (kept, extra) <- atomicModifyIORef' r.descriptors $ \m -> case Map.lookup (kind, n) m of
        Just other -> (m, (other, Just fd))
        Nothing -> (Map.insert (kind, n) fd m, (fd, Nothing))
      mapM_ closeFd extra
      pure kept

-- | A file of the folder opened for reading.
openNodeFile :: BlockReader n -> Kind -> Int -> IO Fd
openNodeFile r kind n = openFd (r.path </> fileName kind n) ReadOnly defaultFileFlags

-- | A file of the folder opened for reading, or 'Nothing' if it is not
-- there. Any other refusal of the system is thrown.
openIfThere :: BlockReader n -> Kind -> Int -> IO (Maybe Fd)
openIfThere r kind n =
  either (const Nothing) Just <$> tryJust (guard . isDoesNotExistError) (openNodeFile r kind n)

-------------------------------------------------------------------------------
-- A walk of a whole file
-------------------------------------------------------------------------------

-- | Opens a file of the folder for reading and runs an action on it, then
-- closes it. The bytes that the action reads are those of the disk, still
-- masked: the walks of "Haskoin.Store.NodeFiles" take the key themselves.
--
-- The file is opened anew, and not through a kept descriptor: see the
-- head of the module. It is read through its descriptor, and not through
-- a 'System.IO.Handle': a walk reads about 100 bytes at each of a million
-- places, and a handle makes a new buffer of 2 kB or more at each place.
withNodeFile :: BlockReader n -> Kind -> Int -> (File IO -> IO a) -> IO a
withNodeFile r kind number action = bracket (openNodeFile r kind number) closeFd (action . openFile r kind number)

-- | 'withNodeFile' for a file of a listing ('fileNumbers'): 'Nothing' if
-- the node removed it since.
withListedFile :: BlockReader n -> Kind -> Int -> (File IO -> IO a) -> IO (Maybe a)
withListedFile r kind number action =
  bracket (openIfThere r kind number) (mapM_ closeFd) (traverse (action . openFile r kind number))

-- | The reads of an open file.
openFile :: BlockReader n -> Kind -> Int -> Fd -> File IO
openFile r kind number fd =
  File
    { size = fromIntegral . fileSize <$> getFdStatus fd,
      range = \offset count -> do
        r.asked kind Place {file = number, offset, size = count}
        preadBytes fd offset count (\_ _ -> pure ())
    }

-------------------------------------------------------------------------------
-- The system
-------------------------------------------------------------------------------

foreign import capi safe "unistd.h pread"
  c_pread :: CInt -> Ptr Word8 -> CSize -> COff -> IO CSsize

foreign import ccall unsafe "haskoin_store_scan_unmask"
  c_unmaskSmall :: Ptr Word8 -> CSize -> Ptr Word8 -> Word64 -> IO ()

foreign import capi unsafe "haskoin_store_read.h haskoin_store_cached_read"
  c_cachedRead :: CInt -> Ptr Word8 -> CSize -> Int64 -> IO Int64

-- | At most so many bytes of a file at an offset, from the page cache if
-- it holds them, and from the drive otherwise, which ends an attempt that
-- reads from memory only ("Sediment.CacheFirst"). Reads of more than 64 kB
-- go to the drive at once: an unsafe call stops the collector of every
-- capability while it runs.
readSome :: CInt -> Ptr Word8 -> Int -> Int -> IO Int
readSome fd buffer count offset = do
  cached <-
    if count <= 65536
      then c_cachedRead fd buffer (fromIntegral count) (fromIntegral offset)
      else pure (-1)
  if cached >= 0
    then pure (fromIntegral cached)
    else
      fromDrive $
        fromIntegral
          <$> throwErrnoIfMinus1Retry "pread" (c_pread fd buffer (fromIntegral count) (fromIntegral offset))

-- | At most so many bytes of a file from an offset: fewer at its end, and
-- none past it or for a negative offset. The last argument is run on the
-- bytes read, in the buffer, before it is given out.
preadBytes :: Fd -> Int -> Int -> (Ptr Word8 -> Int -> IO ()) -> IO ByteString
preadBytes (Fd fd) offset count after
  | count <= 0 || offset < 0 = pure B.empty
  | otherwise = createAndTrim count $ \buffer -> do
      got <- go 0 buffer
      after buffer got
      pure got
  where
    -- A read may give fewer bytes than it was asked for before the end of
    -- the file: only a read that gives none says that the file ends
    go got buffer
      | got == count = pure got
      | otherwise = do
          n <- readSome fd (buffer `plusPtr` got) (count - got) (offset + got)
          if n == 0 then pure got else go (got + n) buffer
