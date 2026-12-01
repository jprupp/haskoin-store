{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Node.BlocksFolder
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The @blocks@ folder of a Bitcoin Core node on disk: its key, its files,
-- a block or an undo record at a known place, and the survey that walks
-- every file for the map of the chain.
--
-- This is the input and output of the readers of the node's files, and
-- nothing else. What the bytes mean is in the pure modules
-- "Haskoin.Validation.NodeFiles", "Haskoin.Validation.NodeFiles" and
-- "Haskoin.Validation.NodeFiles.ChainMap", which read through the two actions of a
-- t'File'. Here these actions are a seek and a read of a file that is open
-- for reading only.
--
-- == The node is never disturbed
--
-- Every file is opened for reading only, and no lock is taken: the node
-- can run and write while its files are read. Nothing is ever written in
-- the folder.
--
-- == A node that writes while it is read
--
-- A survey takes seconds, and the node adds blocks and undo records in
-- that time. So 'surveyFolder' walks __every undo file first, then every
-- block file__. The node writes a block to disk before it connects it,
-- and connects it after all the blocks before it. So each undo record
-- that the survey saw belongs to a block that it sees after, with all the
-- blocks before it. What the node adds in between are blocks that have no
-- record yet for the survey, which is the state of a node a moment
-- earlier. The block files are listed after the walk of the undo files,
-- so that a block file that the node started in between is walked too.
--
-- == Speed and memory
--
-- A walk reads about 100 bytes for each block and 17 for each undo
-- record, at places that are megabytes apart: it waits for the disk, not
-- for the processor. So the files are walked several at once, and the
-- caller says how many, as the right count depends on the drive and not
-- on the count of cores.
--
-- A mainnet node has a million blocks, so the survey keeps no value for
-- each: a walk packs its records in arrays as it goes, and the tree and
-- the pairing hold arrays too ("Haskoin.Validation.NodeFiles.ChainMap"). The
-- survey of a mainnet node of 913,000 blocks took 3.3 GB when it kept
-- lists and maps.
--
-- == What is refused
--
-- A file that ends inside a record stops the survey ('Damaged'), and so
-- do files without the first block of the network ('Unmapped'). A read of
-- a block or of an undo record that does not get all its bytes throws an
-- 'IOError', like any other failure of the system.
module Haskoin.Store.Settled.Node.BlocksFolder
  ( -- * The folder
    BlocksFolder (..),
    openBlocksFolder,
    readXorKey,
    Kind (..),
    fileName,
    fileNumbers,
    withNodeFile,

    -- * A block and its undo record
    readBlock,
    readUndo,

    -- * The survey of all the files
    Survey (..),
    SurveyError (..),
    describeSurveyError,
    surveyFolder,
    pairAgain,

    -- * Actions several at once
    pooled,

    -- * Sizes
    checksumSize,
  )
where

import Control.Concurrent.Async (replicateConcurrently)
import Control.DeepSeq (force)
import Control.Exception (bracket, evaluate)
import Control.Monad (guard, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, withExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.Char (isDigit)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (sort, stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Foreign.Ptr (plusPtr)
import Haskoin.Store.Settled.Kernel.Scan (unmask)
import Haskoin.Validation.NodeFiles hiding (readBlock, readUndo, unmask)
import Haskoin.Validation.NodeFiles.BlockTable (blockTable)
import Haskoin.Validation.NodeFiles.ChainMap
import Haskoin.Network.Data (Network (..))
import System.Directory (doesFileExist, listDirectory)
import System.FilePath (stripExtension, (</>))
import System.IO (SeekMode (AbsoluteSeek))
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, fdReadBuf, fdSeek, openFd)
import System.Posix.Types (Fd)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | The @blocks@ folder of a node, with what is needed to read its files.
data BlocksFolder = BlocksFolder
  { -- | the folder: @blocks@ in the data directory of the node for
    -- mainnet, and in a folder of that directory for another network
    path :: !FilePath,
    -- | the network of the node, for the magic bytes of its records and
    -- for its first block
    network :: !Network,
    -- | the key that masks the files
    key :: !XorKey,
    -- | the four bytes that start each record of the files: those of the
    -- messages of the network on Bitcoin, and others on Bitcoin Cash
    -- ('Haskoin.Validation.NodeFiles.diskMagic')
    magic :: !Word32
  }

-- | The folder of a node of this network, with its key read from
-- @xor.dat@.
--
-- A network of Bitcoin Cash made by hand, whose node's disk magic
-- haskoin-core does not know, throws an 'IOError'.
openBlocksFolder :: Network -> FilePath -> IO BlocksFolder
openBlocksFolder network path = do
  magic <- maybe (ioError (userError unknown)) pure (diskMagic network)
  key <- readXorKey path
  pure BlocksFolder {path, network, key, magic}
  where
    unknown = "the magic bytes of the block files of the network " <> network.name <> " are not known"

-- | The key of @xor.dat@ in this folder. A folder without that file has a
-- key of zeros, which masks nothing. A file that is not 8 bytes throws an
-- 'IOError'.
readXorKey :: FilePath -> IO XorKey
readXorKey path = do
  exists <- doesFileExist file
  if exists
    then either (ioError . userError . ((file <> ": ") <>)) pure . xorKey =<< BS.readFile file
    else pure noXorKey
  where
    file = path </> "xor.dat"

-- | The two kinds of file that hold records.
data Kind
  = -- | @blk*.dat@
    BlockFile
  | -- | @rev*.dat@
    UndoFile
  deriving (Eq, Show)

-- | The start of the name of the files of a kind.
prefix :: Kind -> String
prefix BlockFile = "blk"
prefix UndoFile = "rev"

-- | The name of the file of a kind with a number: @blk00012.dat@.
fileName :: Kind -> Int -> FilePath
fileName kind = printf "%s%05d.dat" (prefix kind)

-- | The numbers of the files of a kind in the folder, rising. An undo
-- file has the number of its block file.
fileNumbers :: BlocksFolder -> Kind -> IO [Int]
fileNumbers folder kind = sort . mapMaybe number <$> listDirectory folder.path
  where
    number name = do
      digits <- stripPrefix (prefix kind) =<< stripExtension "dat" name
      guard (length digits >= 5 && all isDigit digits)
      readMaybe digits

-- | Opens a file of the folder for reading and runs an action on it. The
-- bytes that the action reads are those of the disk, still masked.
--
-- The file is read through its descriptor, and not through a
-- 'System.IO.Handle': a walk reads about 100 bytes at each of a million
-- places, and a handle makes a new buffer of 2 kB or more at each place.
withNodeFile :: BlocksFolder -> Kind -> Int -> (File IO -> IO a) -> IO a
withNodeFile folder kind number action =
  bracket (openFd (folder.path </> fileName kind number) ReadOnly defaultFileFlags) closeFd $ \descriptor ->
    action
      File
        { size = fromIntegral . fileSize <$> getFdStatus descriptor,
          range = readRange descriptor
        }

-- | At most this count of bytes of an open file from this offset: fewer
-- at the end of the file, and none past it.
readRange :: Fd -> Int -> Int -> IO ByteString
readRange descriptor offset count = do
  _ <- fdSeek descriptor AbsoluteSeek (fromIntegral offset)
  createAndTrim count (fill 0)
  where
    -- A read may give fewer bytes than it was asked for before the end of
    -- the file: only a read that gives none says that the file ends
    fill got buffer
      | got == count = pure got
      | otherwise =
          fdReadBuf descriptor (buffer `plusPtr` got) (fromIntegral (count - got)) >>= \case
            0 -> pure got
            more -> fill (got + fromIntegral more) buffer

-- | The bytes of the block at this place, unmasked. Nothing checks them:
-- the node can still be writing the last block of a file, so the reader
-- checks that the header has the hash of the block it expects.
readBlock :: BlocksFolder -> Place -> IO ByteString
readBlock folder = readPlace folder BlockFile 0

-- | The undo record at this place, unmasked: the undo data, then its
-- checksum of 32 bytes. Give it to
-- 'Haskoin.Validation.NodeFiles.checkUndo'.
readUndo :: BlocksFolder -> Place -> IO ByteString
readUndo folder = readPlace folder UndoFile checksumSize

-- | The bytes at a place of a file, and some more after them, unmasked.
--
-- The size of the file is looked at before the read, which takes memory
-- for all the bytes that it asks: a place that a damaged record of the
-- index names can be gigabytes long, more than any file of the node, and
-- the memory taken for it would stop the program.
readPlace :: BlocksFolder -> Kind -> Int -> Place -> IO ByteString
readPlace folder kind more place = do
  masked <- withNodeFile folder kind place.file $ \file -> do
    size <- file.size
    if place.offset < 0 || wanted < 0 || place.offset + wanted > size
      then pure BS.empty
      else file.range place.offset wanted
  unless (BS.length masked == wanted) . ioError . userError $
    printf "%s ends before byte %d" (folder.path </> fileName kind place.file) (place.offset + wanted)
  pure (unmask folder.key place.offset masked)
  where
    wanted = place.size + more

-- | What the walk of all the files of a folder found.
data Survey = Survey
  { -- | the blocks of the block files, linked
    tree :: !BlockTree,
    -- | The undo records of the blocks. Give both to
    -- 'Haskoin.Validation.NodeFiles.ChainMap.bestChain' or to
    -- 'Haskoin.Validation.NodeFiles.ChainMap.chainTo' for the main chain.
    pairing :: !Pairing,
    -- | the count of undo records in all the undo files
    undoCount :: !Int,
    -- | The numbers of the undo files that were read whole, because the
    -- order of their records did not decide the pairing.
    readWhole :: [Int],
    -- | The files that end with bytes that are neither a record nor the
    -- space that the node reserves, each with the offset of these bytes:
    -- 'NotARecord'. The survey has the records before them only.
    strangeEnds :: [(FilePath, Int)]
  }

-- | Why a folder gives no survey.
data SurveyError
  = -- | a file ends inside a record
    Damaged !FileError
  | -- | the blocks do not make a chain
    Unmapped !MapError
  deriving (Eq, Show)

-- | A sentence that says why a folder gives no survey.
describeSurveyError :: SurveyError -> String
describeSurveyError = \case
  Damaged (TruncatedRecord file offset) -> printf "A record at byte %d of the node's block or undo file number %d passes the end of the file." offset file
  Unmapped failure -> describeMapError failure

-- | Walks every undo file, then every block file, links the blocks and
-- pairs them with their undo records. See the head of the module for the
-- order of the walks, and "Haskoin.Validation.NodeFiles.ChainMap" for the pairing.
surveyFolder ::
  -- | How many files are read at once. A walk waits for the disk, so more
  -- than the count of cores is useful on a fast drive.
  Int ->
  BlocksFolder ->
  IO (Either SurveyError Survey)
surveyFolder readers folder = runExceptT $ do
  undoWalks <- walkAll readers folder UndoFile undoRecords packUndo
  blockWalks <- walkAll readers folder BlockFile blockRecords blockTable
  -- Evaluated now, and the tables of the files joined now: the survey
  -- must not keep the walks of the block files beside the tree
  strangeEnds <- lift . evaluate . force $ strange UndoFile undoWalks <> strange BlockFile blockWalks
  blocks <- lift . evaluate $ mconcat (map (.records) (Map.elems blockWalks))
  tree <- withExceptT Unmapped . ExceptT . pure $ linkBlocks folder.network blocks
  pairings <-
    lift . pooled readers (Map.toList undoWalks) $ \(number, walk) ->
      let inFile = blocksOfFile tree number
          records = unpackUndo walk.records
       in case pairByOrder tree inFile records of
            -- Evaluated now: a pairing left for later would keep the
            -- blocks of its file as values
            Just byOrder -> (,[]) <$> evaluate (force byOrder)
            Nothing -> (,[number]) <$> pairWhole folder inFile number records
  -- Evaluated now: the survey must not keep the pairing of each file
  (pairing, readWhole) <- lift . evaluate . force $ (foldMap fst pairings, concatMap snd pairings)
  pure
    Survey
      { tree,
        pairing,
        undoCount = sum (fmap (VU.length . (.records)) undoWalks),
        readWhole,
        strangeEnds
      }
  where
    strange kind walks =
      [(fileName kind number, offset) | (number, Packed {end = NotARecord offset}) <- Map.toList walks]

-- | The undo records of a file as four numbers each (file, offset, size,
-- entries), which the collector does not walk: a main network has a
-- million of them.
packUndo :: [UndoRecord] -> VU.Vector (Int, Int, Int, Int)
packUndo records = VU.fromList [(r.place.file, r.place.offset, r.place.size, r.txCount) | r <- records]

-- | The records that 'packUndo' packed.
unpackUndo :: VU.Vector (Int, Int, Int, Int) -> [UndoRecord]
unpackUndo packed = [UndoRecord (Place file offset size) count | (file, offset, size, count) <- VU.toList packed]

-- | A walk of a file from an offset, as haskoin-core gives it.
type FileWalk record = Word32 -> XorKey -> Int -> Int -> File IO -> IO (Either FileError (Walk record))

-- | The records of a walk, packed, and how the walk ended.
data Packed records = Packed
  { records :: !records,
    end :: !End
  }

-- | The records of every file of one kind, by the number of the file,
-- several files at once.
walkAll ::
  Int ->
  BlocksFolder ->
  Kind ->
  FileWalk record ->
  ([record] -> records) ->
  ExceptT SurveyError IO (Map Int (Packed records))
walkAll readers folder kind walk pack = do
  numbers <- lift (fileNumbers folder kind)
  walks <- withExceptT Damaged . ExceptT $ sequence <$> pooled readers numbers packed
  pure (Map.fromList (zip numbers walks))
  where
    -- Packed now, in the thread of the walk: the list of the records of a
    -- file must not outlive it
    packed number =
      walkFile folder kind walk number >>= \case
        Left failure -> pure (Left failure)
        Right found -> do
          records <- evaluate (pack found.records)
          pure (Right Packed {records, end = found.end})

-- | The records of one file of the folder.
walkFile :: BlocksFolder -> Kind -> FileWalk record -> Int -> IO (Either FileError (Walk record))
walkFile folder kind walk number = withNodeFile folder kind number (walk folder.magic folder.key number 0)

-- | Pairs the blocks of a block file with these records of its undo file
-- by the checksums, which reads the undo file whole.
pairWhole :: BlocksFolder -> [LinkedBlock] -> Int -> [UndoRecord] -> IO Pairing
pairWhole folder blocks number records = do
  bytes <- unmask folder.key 0 <$> BS.readFile (folder.path </> fileName UndoFile number)
  let stored record = BS.take (record.place.size + checksumSize) (BS.drop record.place.offset bytes)
      pairing = pairByChecksum blocks [(record, stored record) | record <- records]
  -- Evaluated now: a pairing left for later would keep the bytes of the
  -- whole file in memory
  evaluate (force pairing)

-- | Pairs one file again by the checksums, when
-- 'Haskoin.Validation.NodeFiles.checkUndo' has refused an undo record
-- of that file: the pairing by order was wrong for it. The undo file is
-- read whole, as it is now.
pairAgain ::
  -- | the number of the file
  Int ->
  BlocksFolder ->
  Survey ->
  IO (Either SurveyError Survey)
pairAgain number folder survey = runExceptT $ do
  walk <- withExceptT Damaged . ExceptT $ walkFile folder UndoFile undoRecords number
  new <- lift (pairWhole folder (blocksOfFile survey.tree number) number walk.records)
  pure
    Survey
      { tree = survey.tree,
        pairing = replacePairing number new survey.pairing,
        undoCount = survey.undoCount,
        readWhole = number : filter (/= number) survey.readWhole,
        strangeEnds = survey.strangeEnds
      }

-- | Runs an action on each item, at most so many at once, and gives the
-- results in the order of the items. The survey walks files this way, and
-- the answers of the index read the disk this way
-- ("Haskoin.Store.Settled.Settled.Index").
--
-- So many workers each take the next item until none is left. One thread
-- for each item, all waiting for their turn, would take 32 kB of stack
-- each: 190 MB for the 5,700 files of a mainnet node.
pooled :: Int -> [a] -> (a -> IO b) -> IO [b]
pooled atOnce items action = do
  waiting <- newIORef (zip [0 :: Int ..] items)
  let next = atomicModifyIORef' waiting (\case [] -> ([], Nothing); item : rest -> (rest, Just item))
      -- The results of one worker, each with the rank of its item
      worker done =
        next >>= \case
          Nothing -> pure done
          Just (rank, item) -> do
            result <- action item
            worker ((rank, result) : done)
  Map.elems . Map.fromList . concat <$> replicateConcurrently (max 1 atOnce) (worker [])

-- | Bytes of the checksum that follows the undo data of a record.
checksumSize :: Int
checksumSize = 32
