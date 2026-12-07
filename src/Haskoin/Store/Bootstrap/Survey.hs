{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Bootstrap.Survey
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The survey of a node's @blocks@ folder for the bootstrap: a walk of
-- every file, for the map of the chain, the first step of
-- "Haskoin.Store.Bootstrap".
--
-- The folder is opened and read through "Haskoin.Store.BlockFiles", the
-- one reader of the node's files: a walk is its 'withNodeFile'. What
-- is here is the bootstrap's own: the order of the walks, how many run
-- at once, and the pairing of blocks with undo records. What the bytes
-- mean is in the pure modules "Haskoin.Store.NodeFiles" and
-- "Haskoin.Store.NodeFiles.ChainMap".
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
-- the pairing hold arrays too ("Haskoin.Store.NodeFiles.ChainMap"). The
-- survey of a mainnet node of 913,000 blocks took 3.3 GB when it kept
-- lists and maps.
--
-- == What is refused
--
-- A file that ends inside a record stops the survey ('Damaged'), and so
-- do files without the first block of the network ('Unmapped'). A failure
-- of the system, such as a file that went between the listing and the
-- walk, throws an 'IOError'.
module Haskoin.Store.Bootstrap.Survey
  ( -- * The survey of all the files
    Survey (..),
    SurveyError (..),
    describeSurveyError,
    surveyFolder,

    -- * Actions several at once
    pooled,
  )
where

import Control.Concurrent.Async (replicateConcurrently)
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Data.ByteString qualified as BS
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Store.Attempt (Attempt, attempt, io, mapFailure, orFail, runAttempt)
import Haskoin.Store.BlockFiles
  ( BlockReader (..),
    Kind (..),
    checksumSize,
    fileName,
    fileNumbers,
    withNodeFile,
  )
import Haskoin.Store.Settled.Kernel.Scan (unmask)
import Haskoin.Store.NodeFiles hiding (readBlock, readUndo, unmask)
import Haskoin.Store.NodeFiles.BlockTable (blockTable)
import Haskoin.Store.NodeFiles.ChainMap
import System.FilePath ((</>))
import Text.Printf (printf)

-- | What the walk of all the files of a folder found.
data Survey = Survey
  { -- | the blocks of the block files, linked
    tree :: !BlockTree,
    -- | The undo records of the blocks. Give both to
    -- 'Haskoin.Store.NodeFiles.ChainMap.bestChain' or to
    -- 'Haskoin.Store.NodeFiles.ChainMap.chainTo' for the main chain.
    pairing :: !Pairing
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
  Damaged (TruncatedRecord file offset) ->
    printf "A record at byte %d of the node's block or undo file number %d passes the end of the file." offset file
  Unmapped failure -> describeMapError failure

-- | Walks every undo file, then every block file, links the blocks and
-- pairs them with their undo records. See the head of the module for the
-- order of the walks, and "Haskoin.Store.NodeFiles.ChainMap" for the pairing.
surveyFolder ::
  -- | How many files are read at once. A walk waits for the disk, so more
  -- than the count of cores is useful on a fast drive.
  Int ->
  BlockReader ->
  IO (Either SurveyError Survey)
surveyFolder readers folder = runAttempt $ do
  undoWalks <- walkAll readers folder UndoFile undoRecords packUndo
  blockWalks <- walkAll readers folder BlockFile blockRecords blockTable
  -- The tables of the files joined now: the survey must not keep the
  -- walks of the block files beside the tree
  blocks <- io . evaluate $ mconcat (Map.elems blockWalks)
  tree <- mapFailure Unmapped . orFail $ linkBlocks folder.network blocks
  pairings <-
    io . pooled readers (Map.toList undoWalks) $ \(number, walk) ->
      let inFile = blocksOfFile tree number
          records = unpackUndo walk
       in case pairByOrder tree inFile records of
            -- Evaluated now: a pairing left for later would keep the
            -- blocks of its file as values
            Just byOrder -> evaluate (force byOrder)
            Nothing -> pairWhole folder inFile number records
  -- Evaluated now: the survey must not keep the pairing of each file
  pairing <- io . evaluate . force $ mconcat pairings
  pure Survey {tree, pairing}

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

-- | The records of every file of one kind, by the number of the file,
-- several files at once.
walkAll ::
  Int ->
  BlockReader ->
  Kind ->
  FileWalk record ->
  ([record] -> records) ->
  Attempt SurveyError (Map Int records)
walkAll readers folder kind walk pack = do
  numbers <- io (fileNumbers folder kind)
  walks <- mapFailure Damaged . attempt $ sequence <$> pooled readers numbers packed
  pure (Map.fromList (zip numbers walks))
  where
    -- Packed now, in the thread of the walk: the list of the records of a
    -- file must not outlive it
    packed number =
      walkFile folder kind walk number >>= \case
        Left failure -> pure (Left failure)
        Right found -> do
          Right <$> evaluate (pack found.records)

-- | The records of one file of the folder.
walkFile :: BlockReader -> Kind -> FileWalk record -> Int -> IO (Either FileError (Walk record))
walkFile folder kind walk number = withNodeFile folder kind number (walk folder.magic folder.key number 0)

-- | Pairs the blocks of a block file with these records of its undo file
-- by the checksums, which reads the undo file whole.
pairWhole :: BlockReader -> [LinkedBlock] -> Int -> [UndoRecord] -> IO Pairing
pairWhole folder blocks number records = do
  bytes <- unmask folder.key 0 <$> BS.readFile (folder.path </> fileName UndoFile number)
  let stored record = BS.take (record.place.size + checksumSize) (BS.drop record.place.offset bytes)
      pairing = pairByChecksum blocks [(record, stored record) | record <- records]
  -- Evaluated now: a pairing left for later would keep the bytes of the
  -- whole file in memory
  evaluate (force pairing)

-- | Runs an action on each item, at most so many at once, and gives the
-- results in the order of the items. The survey walks files this way.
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
