{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.BlockFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block files of the store: a folder of @blk*.dat@ and @rev*.dat@ that
-- the store owns and writes, byte for byte in the format of the full
-- nodes, Bitcoin Core 32.1 on Bitcoin and Bitcoin Cash Node 29.2.0 on
-- Bitcoin Cash (@docs\/block-files.md@).
--
-- = Why the format of the nodes
--
-- The store keeps each block it imports, and the coins that the block
-- spent (its undo data), so that a raw block is one read and, in later
-- phases, a block can be undone and served without the database. The
-- format of the nodes is a good one for that, and the only one with
-- tools: a node's own files can be copied in to start a store, and
-- Bitcoin Core can @-reindex@ from the store's. The bytes of a record
-- come from "Haskoin.Store.NodeFiles"
-- ('blockRecordBytes', 'undoRecordBytes'); this module only says where
-- they go, and keeps them safe.
--
-- = What the files hold
--
-- * @blkNNNNN.dat@: block records, each the disk magic, the length, the
--   block, in the order the blocks were imported.
-- * @revNNNNN.dat@: undo records, each the disk magic, the length, the
--   undo data and a checksum. The undo record of a block is in the undo
--   file of the number of its block file, as in the nodes.
-- * @xor.dat@, on Bitcoin only: a key of 8 bytes that masks every byte of
--   both kinds of file, made at random when the folder is made, as Bitcoin
--   Core 28 and later do. Bitcoin Cash Node has no such key, and neither
--   has the folder of a store of Bitcoin Cash.
--
-- What is not in the files, the place of each block and the size of each
-- file, is in the database: t'FileInfo', and the index of
-- "Haskoin.Store.Database.BlockIndex". The files say nothing that the
-- store needs to find a block, and the database never holds a block.
--
-- = Rolling, as the nodes do
--
-- A block file takes blocks until the next would bring it to 128 MiB
-- ('maxBlockFileSize'), as @FindNextBlockPos@ of Bitcoin Core does; then
-- the next number is started. Space is reserved ahead in chunks of 16 MiB
-- for block files and 1 MiB for undo files, filled with zeros that are not
-- masked ('blockChunkSize', 'undoChunkSize', @FlatFileSeq::Allocate@).
-- When a file is left, it and its undo file are cut to their true sizes
-- and synced to the disk (@FlushBlockFile@ with finalisation). A block
-- larger than a whole file goes alone into an empty one: Bitcoin Core
-- stops there, but the adaptive limit of Bitcoin Cash may one day allow
-- such a block.
--
-- = Safe through a crash
--
-- The rule is that the database never names bytes that are not on the
-- disk:
--
-- 1. a block's records are written ('appendBlock', 'appendUndo');
-- 2. the files are synced ('syncBlockFiles', @fdatasync@);
-- 3. only then is the batch of the block written to the database, with
--    the places of its records and the new sizes of the files.
--
-- So the database is always behind the files, never ahead. What a crash
-- can leave, and what 'openBlockFiles' does with it:
--
-- * __Bytes after the size that the database has for a file__: a record
--   written for a block whose batch never reached the database, whole or
--   cut short, with or without its undo record. They name nothing; the
--   file is cut to its size ('Truncated'). The zeros reserved after the
--   records of the current files are cut too, without a word, and
--   reserved again with the next record.
-- * __A file numbered after the last one that the database knows__: a
--   roll whose batch never reached the database. It is removed
--   ('Removed').
-- * __A file shorter than its size in the database__: only a disk or a
--   file system that lost what it said it had synced, or a hand, can do
--   that. The file is cut after its last whole record, its size made that
--   ('Shortened'), and the caller drops the index entries that point past
--   it; those blocks are then served the old way, from the database.
--
-- = Many readers, one writer
--
-- One writer appends, the block store; a lock ('MVar') keeps the place
-- where the next record goes. Readers do not take it: a reader is given
-- the place of a record by the database, and a place that the database
-- names was written and synced before it was named, and is never written
-- again. A reader reads with @pread@ on a descriptor opened for reading,
-- which any number of threads share, so no lock is held across a read of
-- the disk.
--
-- = A node's folder: read, never written
--
-- A store on the machine of its node reads the node's block files where
-- they are, and keeps none of its own (@docs\/shared-files.md@). The
-- types keep it from writing there:
--
-- * t'BlockReader' reads records, and does nothing else: no function of
--   this module takes it and writes, cuts, removes or locks a file. A
--   node's folder is opened only as one ('openNodeReader'), from the
--   folder that "Haskoin.Store.Node.Locate" checked.
-- * t'BlockFiles' is the store's own folder: the reader, and the cursor
--   that writes. Only 'openBlockFiles' makes one, from a
--   t'BlockFilesConfig', and only it repairs what a crash left.
-- * t'StoreBlocks' is what the database reader holds: one or the other.
--   The import keeps a block only in t'BlockFiles'.
--
-- So the code that writes, cuts or removes files is not reachable from a
-- node's folder: there is no value to call it with, which the compiler
-- checks, rather than a flag checked when the store runs.
module Haskoin.Store.BlockFiles
  ( -- * Settings
    BlockFilesConfig (..),
    blockFilesConfig,
    maxBlockFileSize,
    blockChunkSize,
    undoChunkSize,

    -- * What the database keeps of the files
    FileInfo (..),
    emptyFileInfo,
    withSize,
    withUndoSize,
    Committed (..),
    Written (..),

    -- * Reading a folder
    BlockReader,
    openNodeReader,
    closeBlockReader,
    readerFolder,
    readerMagic,
    readerKey,

    -- * The store's own folder
    BlockFiles,
    Kind (..),
    fileName,
    OpenError (..),
    Repair (..),
    openBlockFiles,
    closeBlockFiles,
    ownReader,
    blockFilesMagic,
    blockFilesKey,
    blockFilesConfigOf,

    -- * What the store reads its blocks from
    StoreBlocks (..),
    storeReader,
    closeStoreBlocks,

    -- * Writing
    appendBlock,
    appendUndo,
    syncBlockFiles,

    -- * Reading
    readBlockBytes,
    readUndoData,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, withMVar)
import Control.Exception (Exception (..), bracket, onException)
import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Internal (createAndTrim)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Char (isDigit)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Maybe (mapMaybe)
import Data.Serialize (Serialize (..), getWord32be, getWord64be, putWord32be, putWord64be)
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Error (throwErrnoIfMinus1Retry, throwErrnoIfMinus1Retry_)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import GHC.Generics (Generic)
import Haskoin (Block, BlockHash, BlockHeight, ChainFamily (..), Network (..))
import Haskoin.Store.NodeFiles
  ( BlockRecord (..),
    File (..),
    FileError (..),
    Place (..),
    UndoRecord (..),
    Walk (..),
    XorKey,
    blockRecordBytes,
    blockRecords,
    checkUndo,
    diskMagic,
    noXorKey,
    undoRecordBytes,
    undoRecords,
    unmask,
    xorKey,
  )
import Haskoin.Store.NodeFiles.Coin (Utxo)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, removeFile)
import System.FilePath ((</>))
import System.Posix.Files (fileSize, getFdStatus, setFdSize)
import System.Posix.IO
  ( OpenFileFlags (..),
    OpenMode (..),
    closeFd,
    defaultFileFlags,
    openFd,
  )
import System.Posix.Types (COff (..), CSsize (..), Fd (..))
import System.Random (randomIO)
import Text.Read (readMaybe)

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

-- | Where the files are, for which network, and how they roll.
data BlockFilesConfig = BlockFilesConfig
  { -- | the folder, made if missing
    folder :: !FilePath,
    -- | the network: its chain says whether there is a key, and its disk
    -- magic frames the records
    net :: !Network,
    -- | a block file takes no record that would bring it to this size, but
    -- for the first one
    maxFileSize :: !Int,
    -- | space reserved ahead in a block file
    blockChunk :: !Int,
    -- | space reserved ahead in an undo file
    undoChunk :: !Int
  }

-- | The settings of the nodes for a folder and a network.
blockFilesConfig :: Network -> FilePath -> BlockFilesConfig
blockFilesConfig net folder =
  BlockFilesConfig
    { folder,
      net,
      maxFileSize = maxBlockFileSize,
      blockChunk = blockChunkSize,
      undoChunk = undoChunkSize
    }

-- | 128 MiB, @MAX_BLOCKFILE_SIZE@ of Bitcoin Core 32.1.
maxBlockFileSize :: Int
maxBlockFileSize = 128 * 1024 * 1024

-- | 16 MiB, @BLOCKFILE_CHUNK_SIZE@.
blockChunkSize :: Int
blockChunkSize = 16 * 1024 * 1024

-- | 1 MiB, @UNDOFILE_CHUNK_SIZE@.
undoChunkSize :: Int
undoChunkSize = 1024 * 1024

-------------------------------------------------------------------------------
-- What the database keeps
-------------------------------------------------------------------------------

-- | What the database keeps of a pair of files of one number, as
-- @CBlockFileInfo@ of Bitcoin Core: the blocks in the block file, the
-- sizes of both files (the bytes of their records, without what is
-- reserved after them), and the heights and times of their blocks.
data FileInfo = FileInfo
  { blocks :: !Word32,
    size :: !Word32,
    undoSize :: !Word32,
    heightFirst :: !Word32,
    heightLast :: !Word32,
    timeFirst :: !Word64,
    timeLast :: !Word64
  }
  deriving (Eq, Show, Generic)

instance Serialize FileInfo where
  put i = do
    mapM_ putWord32be [i.blocks, i.size, i.undoSize, i.heightFirst, i.heightLast]
    mapM_ putWord64be [i.timeFirst, i.timeLast]
  get = FileInfo <$> w <*> w <*> w <*> w <*> w <*> getWord64be <*> getWord64be
    where
      w = getWord32be

-- | The record of a file with another size of its block file.
withSize :: Int -> FileInfo -> FileInfo
withSize n (FileInfo b _ u hf hl tf tl) = FileInfo b (fromIntegral n) u hf hl tf tl

-- | The record of a file with another size of its undo file.
withUndoSize :: Int -> FileInfo -> FileInfo
withUndoSize n (FileInfo b s _ hf hl tf tl) = FileInfo b s (fromIntegral n) hf hl tf tl

-- | The record of a file with nothing in it.
emptyFileInfo :: FileInfo
emptyFileInfo = FileInfo 0 0 0 0 0 0 0

-- | A block added to the record of its file (@CBlockFileInfo::AddBlock@).
addBlockInfo :: BlockHeight -> Word64 -> FileInfo -> FileInfo
addBlockInfo height time i
  | i.blocks == 0 = i {blocks = 1, heightFirst = height, heightLast = height, timeFirst = time, timeLast = time}
  | otherwise =
      i
        { blocks = i.blocks + 1,
          heightFirst = min i.heightFirst height,
          heightLast = max i.heightLast height,
          timeFirst = min i.timeFirst time,
          timeLast = max i.timeLast time
        }

-- | What the database holds of the files as the store last wrote it: the
-- number of the last file, and the record of each file.
data Committed = Committed
  { lastFile :: !Int,
    infos :: !(IntMap FileInfo)
  }
  deriving (Eq, Show)

-- | A record written: where it is, and what the database must hold of the
-- files once it names it, written in the same batch.
data Written = Written
  { place :: !Place,
    -- | the records of the files that changed
    changed :: ![(Int, FileInfo)],
    -- | the number of the last file
    lastFile :: !Int
  }
  deriving (Eq, Show)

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

-- | Where the next record goes, and what the database will be told.
data Cursor = Cursor
  { current :: !Int,
    infos :: !(IntMap FileInfo),
    -- | descriptors open for writing, of the current files
    writers :: !(Map (Kind, Int) Fd),
    -- | files written since they were last synced
    dirty :: ![(Kind, Int)]
  }

-- | A folder of block and undo files opened for reading only: the
-- store's own, inside its t'BlockFiles', or a node's ('openNodeReader').
-- Nothing that takes it writes.
data BlockReader = BlockReader
  { folder :: !FilePath,
    magic :: !Word32,
    key :: !XorKey,
    -- | descriptors open for reading, shared by every reader
    readers :: !(IORef (Map (Kind, Int) Fd))
  }

-- | The store's own folder, open: its reader, and where the next record
-- goes.
data BlockFiles = BlockFiles
  { config :: !BlockFilesConfig,
    reader :: !BlockReader,
    cursor :: !(MVar Cursor)
  }

-- | What the store reads its blocks from: block files of its own, which
-- it also writes, or the files of the node that it follows, which it only
-- reads (@docs\/shared-files.md@).
data StoreBlocks
  = OwnBlocks !BlockFiles
  | NodeBlocks !BlockReader

-- | The reader of either.
storeReader :: StoreBlocks -> BlockReader
storeReader = \case
  OwnBlocks bf -> bf.reader
  NodeBlocks r -> r

-- | Close the descriptors of either. It must not be used after.
closeStoreBlocks :: StoreBlocks -> IO ()
closeStoreBlocks = \case
  OwnBlocks bf -> closeBlockFiles bf
  NodeBlocks r -> closeBlockReader r

-- | The reader of the store's own folder.
ownReader :: BlockFiles -> BlockReader
ownReader bf = bf.reader

-- | The folder that a reader reads.
readerFolder :: BlockReader -> FilePath
readerFolder r = r.folder

-- | The disk magic that frames the records of a folder.
readerMagic :: BlockReader -> Word32
readerMagic r = r.magic

-- | The key that masks the files of a folder: 'noXorKey' on Bitcoin Cash.
readerKey :: BlockReader -> XorKey
readerKey r = r.key

-- | The disk magic that frames the records.
blockFilesMagic :: BlockFiles -> Word32
blockFilesMagic bf = bf.reader.magic

-- | The key that masks the files: 'noXorKey' on Bitcoin Cash.
blockFilesKey :: BlockFiles -> XorKey
blockFilesKey bf = bf.reader.key

-- | The settings that the folder was opened with.
blockFilesConfigOf :: BlockFiles -> BlockFilesConfig
blockFilesConfigOf bf = bf.config

-- | Why the folder cannot be opened. Nothing in it was changed.
data OpenError
  = -- | the database is new, and the folder holds block or undo files: a
    -- folder of a node, or of another store, that this one would write
    -- over
    FolderNotEmpty !FilePath
  | -- | the database knows files, and the folder is not there
    FolderMissing !FilePath
  | -- | a folder of Bitcoin with files and without its key
    KeyMissing !FilePath
  | -- | a key of the wrong size
    BadKey !String
  | -- | a network of Bitcoin Cash made by hand, whose disk magic is not
    -- known
    NoDiskMagic !String
  deriving (Eq, Show)

instance Exception OpenError where
  displayException = \case
    FolderNotEmpty d ->
      unwords
        [ "The folder of block files",
          d,
          "has block or undo files, and the database is new: they are not",
          "the store's. Give the store an empty folder (--blocks), or remove them."
        ]
    FolderMissing d ->
      unwords
        [ "The database names block files in",
          d <> ",",
          "which is not there. Give the folder back, or start with an empty database."
        ]
    KeyMissing d -> "The folder of block files " <> d <> " has files and no xor.dat: they cannot be read."
    BadKey e -> "The key of the block files: " <> e
    NoDiskMagic n -> "The disk magic of the files of network " <> n <> " is not known."

-- | What opening the folder repaired.
data Repair
  = -- | a file was cut from a size to the size that the database has
    Truncated !Kind !Int !Int !Int
  | -- | a file numbered after the last one that the database knows was
    -- removed
    Removed !Kind !Int
  | -- | a file was shorter than the database says, and was cut after its
    -- last whole record, at this size: the index entries that point past
    -- it are to be dropped
    Shortened !Kind !Int !Int
  deriving (Eq, Show)

-- | Open the folder, with what the database holds of it ('Nothing' for a
-- new database), and repair what a crash left ('Repair'). The repairs
-- that change the sizes ('Shortened') are in the records of the cursor,
-- and come out with the next t'Written'; the caller writes them now too.
openBlockFiles :: BlockFilesConfig -> Maybe Committed -> IO (Either OpenError (BlockFiles, [Repair]))
openBlockFiles cfg committed =
  case diskMagic cfg.net of
    Nothing -> return (Left (NoDiskMagic cfg.net.name))
    Just magic -> do
      exists <- doesDirectoryExist cfg.folder
      names <- if exists then listDirectory cfg.folder else return []
      let numbered = mapMaybe numberOf names
      case committed of
        Nothing
          | not (null numbered) -> return (Left (FolderNotEmpty cfg.folder))
          | otherwise -> do
              createDirectoryIfMissing True cfg.folder
              withKey magic True (fresh magic)
        Just c
          | not exists -> return (Left (FolderMissing cfg.folder))
          | otherwise -> withKey magic (null numbered) (recover magic c numbered)
  where
    withKey _ new k = case cfg.net.chain of
      BitcoinCash -> k noXorKey
      Bitcoin -> do
        let path = cfg.folder </> "xor.dat"
        have <- doesFileExist path
        if
          | have -> either (return . Left . BadKey) k . xorKey =<< B.readFile path
          | new -> do
              -- a key of its own, at random, as Bitcoin Core makes one for
              -- a new folder; it hides nothing, and need not be secret
              bytes <- B.pack <$> replicateM 8 (randomIO :: IO Word8)
              B.writeFile path bytes
              syncPath path
              syncPath cfg.folder
              either (return . Left . BadKey) k (xorKey bytes)
          | otherwise -> return (Left (KeyMissing cfg.folder))
    fresh magic key = do
      bf <- make magic key (Cursor 0 (IntMap.singleton 0 emptyFileInfo) Map.empty [])
      return (Right (bf, []))
    recover magic c numbered key = do
      -- files of a roll that never reached the database
      removed <- fmap concat . forM (filter ((> c.lastFile) . snd) numbered) $ \(kind, n) -> do
        removeFile (cfg.folder </> fileName kind n)
        return [Removed kind n]
      unless (null removed) (syncPath cfg.folder)
      fixed <- forM [0 .. c.lastFile] $ \n -> do
        let info = IntMap.findWithDefault emptyFileInfo n c.infos
        (bsize, br) <- fit magic key BlockKind n (fromIntegral info.size)
        (usize, ur) <- fit magic key UndoKind n (fromIntegral info.undoSize)
        return ((n, withUndoSize usize (withSize bsize info)), br <> ur)
      let infos = IntMap.fromList (map fst fixed)
      bf <- make magic key (Cursor c.lastFile infos Map.empty [])
      return (Right (bf, removed <> concatMap snd fixed))
    -- a file at the size that the database has for it: cut if longer, cut
    -- after its last whole record if shorter
    fit magic key kind n want = do
      let path = cfg.folder </> fileName kind n
      have <- doesFileExist path
      len <- if have then fromIntegral . fileSize <$> getFdStatus' path else return 0
      if
        | len == want -> return (want, [])
        | len > want -> do
            -- zeros reserved after the records are not a repair
            tail' <- bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \fd -> preadBytes fd want (len - want)
            truncatePath path want
            return (want, [Truncated kind n len want | B.any (/= 0) tail'])
        | otherwise -> do
            end <- wholeRecords magic key kind n path len
            when have (truncatePath path end)
            return (end, [Shortened kind n end])
    getFdStatus' path = bracket (openFd path ReadOnly defaultFileFlags) closeFd getFdStatus
    make magic key cur = do
      var <- newMVar cur
      readers <- newIORef Map.empty
      return BlockFiles {config = cfg, reader = BlockReader {folder = cfg.folder, magic, key, readers}, cursor = var}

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

-- | The size of a file up to the end of its last whole record.
wholeRecords :: Word32 -> XorKey -> Kind -> Int -> FilePath -> Int -> IO Int
wholeRecords _ _ _ _ _ 0 = return 0
wholeRecords magic key kind n path len =
  bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \fd -> do
    let file = File {size = return len, range = preadBytes fd}
    found <- case kind of
      BlockKind -> fmap (\w -> map (\r -> r.place) w.records) <$> blockRecords magic key n 0 file
      UndoKind -> fmap (\w -> map (\r -> r.place) w.records) <$> undoRecords magic key n 0 file
    return $ case found of
      -- every record before the one cut short is whole
      Left e -> e.offset
      Right ps -> foldl' (\_ p -> recordEnd kind p) 0 ps

-- | The offset after a record, its frame and its checksum counted.
recordEnd :: Kind -> Place -> Int
recordEnd BlockKind p = p.offset + p.size
recordEnd UndoKind p = p.offset + p.size + 32

-- | The kind and the number of a file of the folder, from its name.
numberOf :: FilePath -> Maybe (Kind, Int)
numberOf name = go BlockKind <|> go UndoKind
  where
    go kind = do
      rest <- stripPrefix (prefix kind) name
      let (digits, ext) = span isDigit rest
      when' (ext == ".dat" && length digits >= 5)
      (,) kind <$> readMaybe digits
    when' b = if b then Just () else Nothing
    a <|> b = maybe b Just a

-- | Close every descriptor. The folder must not be used after.
closeBlockFiles :: BlockFiles -> IO ()
closeBlockFiles bf = do
  withMVar bf.cursor $ \c -> mapM_ closeFd (Map.elems c.writers)
  closeBlockReader bf.reader

-------------------------------------------------------------------------------
-- Writing
-------------------------------------------------------------------------------

-- | Append the record of a block at a height, with the time of its header,
-- to the current block file, or to the next one if it would be too large.
-- Nothing is synced: call 'syncBlockFiles' before the database names the
-- place. If it throws, the cursor is as it was, and the next record goes
-- where this one would have, over what it left.
appendBlock :: BlockFiles -> BlockHeight -> Word64 -> Block -> IO Written
appendBlock bf height time block = modifyMVar bf.cursor $ \c0 -> do
  let record = blockRecordBytes bf.reader.magic block
      add = B.length record
  (c1, finished) <- roll c0 add
  let n = c1.current
      info = IntMap.findWithDefault emptyFileInfo n c1.infos
      start = fromIntegral info.size
  (c2, fd) <- writer bf c1 BlockKind n
  writeRecord bf fd bf.config.blockChunk start record
  let info' = addBlockInfo height time (withSize (start + add) info)
      c3 = c2 {infos = IntMap.insert n info' c2.infos, dirty = (BlockKind, n) : c2.dirty}
  return
    ( c3,
      Written
        { place = Place {file = n, offset = start + 8, size = add - 8},
          changed = finished <> [(n, info')],
          lastFile = n
        }
    )
  where
    -- leave the current files if the record does not fit, and make the
    -- next number current; a record goes into an empty file whatever its
    -- size
    roll c add
      | info.size == 0 || fromIntegral info.size + add < bf.config.maxFileSize = return (c, [])
      | otherwise = do
          c' <- finish c
          let n = c.current + 1
          return (c' {current = n, infos = IntMap.insert n emptyFileInfo c'.infos}, [(c.current, info)])
      where
        info = IntMap.findWithDefault emptyFileInfo c.current c.infos

-- | Append the undo record of a block whose block record is in a file, with
-- the hash of the parent of the block, to the undo file of that number.
-- Nothing is synced, as for 'appendBlock'.
appendUndo :: BlockFiles -> Int -> BlockHash -> [[Utxo]] -> IO Written
appendUndo bf n parent undo = modifyMVar bf.cursor $ \c0 -> do
  let record = undoRecordBytes bf.reader.magic parent undo
      add = B.length record
      info = IntMap.findWithDefault emptyFileInfo n c0.infos
      start = fromIntegral info.undoSize
  (c1, fd) <- writer bf c0 UndoKind n
  writeRecord bf fd bf.config.undoChunk start record
  let info' = withUndoSize (start + add) info
      c2 = c1 {infos = IntMap.insert n info' c1.infos, dirty = (UndoKind, n) : c1.dirty}
  return
    ( c2,
      Written
        { place = Place {file = n, offset = start + 8, size = add - 8 - 32},
          changed = [(n, info')],
          lastFile = c2.current
        }
    )

-- | Sync every file written since the last sync to the disk
-- (@fdatasync@). The database may name a record once this returns.
syncBlockFiles :: BlockFiles -> IO ()
syncBlockFiles bf = modifyMVar bf.cursor $ \c -> do
  mapM_ dataSync (Map.elems (Map.restrictKeys c.writers (Set.fromList c.dirty)))
  return (c {dirty = []}, ())

-- | The descriptor open for writing of a file, opened, and made, if it is
-- not yet. Only the files of the current number stay open.
writer :: BlockFiles -> Cursor -> Kind -> Int -> IO (Cursor, Fd)
writer bf c kind n = case Map.lookup (kind, n) c.writers of
  Just fd -> return (c, fd)
  Nothing -> do
    let path = bf.config.folder </> fileName kind n
    new <- not <$> doesFileExist path
    fd <- openFd path ReadWrite defaultFileFlags {creat = Just 0o644}
    when new (syncPath bf.config.folder)
    return (c {writers = Map.insert (kind, n) fd c.writers}, fd)

-- | Leave the files of the current number: cut both to their sizes and
-- sync them, and close their descriptors (@FlushBlockFile@ with
-- finalisation).
finish :: Cursor -> IO Cursor
finish c = do
  let n = c.current
      info = IntMap.findWithDefault emptyFileInfo n c.infos
  forM_ [(BlockKind, info.size), (UndoKind, info.undoSize)] $ \(kind, size) ->
    forM_ (Map.lookup (kind, n) c.writers) $ \fd -> do
      setFdSize fd (fromIntegral size)
      dataSync fd
      closeFd fd
  return
    c
      { writers = Map.delete (BlockKind, n) (Map.delete (UndoKind, n) c.writers),
        dirty = filter ((/= n) . snd) c.dirty
      }

-- | Write a record at an offset of a file, masked, after reserving space
-- ahead in chunks as the nodes do (@FlatFileSeq::Allocate@). On failure
-- the file is cut back to where the record was to start.
writeRecord :: BlockFiles -> Fd -> Int -> Int -> ByteString -> IO ()
writeRecord bf fd chunk start record = do
  len <- fromIntegral . fileSize <$> getFdStatus fd
  let end = start + B.length record
      reserved = ((end + chunk - 1) `div` chunk) * chunk
  when (len < end) (allocate fd len (reserved - len))
  pwriteAll fd start (unmask bf.reader.key start record)
    `onException` setFdSize fd (fromIntegral (max start len))

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | The block at a place, as the bytes of the network, unmasked, or
-- 'Nothing' if the file does not have all of them. Its hash is not
-- checked: a place comes from the database, which names only what was
-- synced, or in a node's folder what the watch of the store found there
-- ("Haskoin.Store.Node.Watch").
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

foreign import capi safe "unistd.h pwrite"
  c_pwrite :: CInt -> Ptr Word8 -> CSize -> COff -> IO CSsize

foreign import capi safe "unistd.h fdatasync"
  c_fdatasync :: CInt -> IO CInt

foreign import capi safe "unistd.h fsync"
  c_fsync :: CInt -> IO CInt

foreign import capi safe "fcntl.h posix_fallocate"
  c_posix_fallocate :: CInt -> COff -> COff -> IO CInt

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

-- | All the bytes at an offset of a file.
pwriteAll :: Fd -> Int -> ByteString -> IO ()
pwriteAll (Fd fd) offset bytes = unsafeUseAsCStringLen bytes $ \(ptr, len) -> go (castPtr ptr) len 0
  where
    go ptr len done
      | done == len = return ()
      | otherwise = do
          n <-
            throwErrnoIfMinus1Retry "pwrite" $
              c_pwrite fd (ptr `plusPtr` done) (fromIntegral (len - done)) (fromIntegral (offset + done))
          go ptr len (done + fromIntegral n)

-- | Sync the data of a file, and its size.
dataSync :: Fd -> IO ()
dataSync (Fd fd) = throwErrnoIfMinus1Retry_ "fdatasync" (c_fdatasync fd)

-- | Reserve space in a file, filled with zeros.
allocate :: Fd -> Int -> Int -> IO ()
allocate (Fd fd) offset len
  | len <= 0 = return ()
  | otherwise = do
      r <- c_posix_fallocate fd (fromIntegral offset) (fromIntegral len)
      unless (r == 0) $ ioError (userError ("posix_fallocate failed with error " <> show r))

-- | Sync a file or a folder by its path: a folder after a file in it was
-- made or removed, so that the name is on the disk.
syncPath :: FilePath -> IO ()
syncPath path =
  bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \(Fd fd) ->
    throwErrnoIfMinus1Retry_ "fsync" (c_fsync fd)

-- | Cut a file to a size.
truncatePath :: FilePath -> Int -> IO ()
truncatePath path size =
  bracket (openFd path ReadWrite defaultFileFlags) closeFd $ \fd -> do
    setFdSize fd (fromIntegral size)
    dataSync fd
