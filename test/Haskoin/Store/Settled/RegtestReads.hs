{-# LANGUAGE OverloadedRecordDot #-}

-- | The regtest data of "Haskoin.Store.Settled.RegtestData" as the readers of
-- the indexer read it: the key of @xor.dat@, the walks of the block and
-- undo files, the survey of a folder and the blocks of each file of the
-- main chain. Also the places of @files.json@, in the types of the
-- readers.
--
-- Unlike "Haskoin.Store.Settled.RegtestData", this module runs the code under
-- test. It is here so that the specs read the files in one way, and do
-- not each have their own copy of a walk. A spec of a later step, such as
-- the map of the chain, takes its input from here. A spec of a reader runs
-- the reader through here too, and compares what it gives with
-- "Haskoin.Store.Settled.RegtestData", which does not stand on the reader.
module Haskoin.Store.Settled.RegtestReads
  ( -- * The block and undo files
    loadKey,
    walkBlockBytes,
    walkBlockFile,
    loadBlockRecords,
    walkUndoBytes,
    walkUndoFile,

    -- * The folder
    surveyOf,
    chainOf,
    filesOf,

    -- * The places of @files.json@
    loadPlacedBlocks,
    loadPlacedUndo,
  )
where

import Data.ByteString (ByteString)
import Data.Functor.Identity (Identity (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Haskoin.Block.Common (BlockHash)
import Haskoin.Store.Settled.Hex (blockHash)
import Haskoin.Validation.NodeFiles (BlockRecord, FileError, Place (..), Walk (..), XorKey, blockRecords, bytesFile, xorKey)
import Haskoin.Store.Settled.Node.BlocksFolder (Survey (..), openBlocksFolder, surveyFolder)
import Haskoin.Validation.NodeFiles.ChainMap (ChainMap, bestChain)
import Haskoin.Validation.NodeFiles (UndoRecord, undoRecords)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.Plan (FileBlocks, filesOfChain)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Network (..))

-- | The key of the regtest node, as the readers take it from the 8 bytes
-- of @xor.dat@.
loadKey :: IO XorKey
loadKey = either fail pure . xorKey =<< loadXorKey

-- | The walk of these masked bytes as the regtest block file with this
-- number: a test changes the bytes of a file and walks them here.
walkBlockBytes :: XorKey -> Int -> ByteString -> Either FileError (Walk BlockRecord)
walkBlockBytes fileKey number = runIdentity . blockRecords btcRegTest.magic fileKey number 0 . bytesFile

-- | The walk of the regtest block file with this number, 0 to 4.
walkBlockFile :: Int -> IO (Either FileError (Walk BlockRecord))
walkBlockFile number = walkBlockBytes <$> loadKey <*> pure number <*> loadBlockFile number

-- | The blocks of the regtest block file with this number, 0 to 4, as its
-- walk gives them. A walk that fails stops the test.
loadBlockRecords :: Int -> IO [BlockRecord]
loadBlockRecords number = either (fail . show) (pure . (.records)) =<< walkBlockFile number

-- | The walk of these masked bytes as the regtest undo file with this
-- number: a test changes the bytes of a file and walks them here.
walkUndoBytes :: XorKey -> Int -> ByteString -> Either FileError (Walk UndoRecord)
walkUndoBytes fileKey number = runIdentity . undoRecords btcRegTest.magic fileKey number 0 . bytesFile

-- | The walk of the regtest undo file with this number, 0 to 4.
walkUndoFile :: Int -> IO (Either FileError (Walk UndoRecord))
walkUndoFile number = walkUndoBytes <$> loadKey <*> pure number <*> loadUndoFile number

-- | The survey of a folder of the regtest network, such as 'blocksFolder'
-- or a copy that a test changed, four files at a time. A folder that the
-- survey refuses stops the test.
surveyOf :: FilePath -> IO Survey
surveyOf path = either (fail . show) pure =<< surveyFolder 4 =<< openBlocksFolder btcRegTest path

-- | The map of the main chain of a folder of the regtest network.
chainOf :: FilePath -> IO ChainMap
chainOf path = do
  survey <- surveyOf path
  pure (bestChain survey.tree survey.pairing)

-- | The blocks of the main chain of a folder of the regtest network, by
-- file, as a scan takes them.
filesOf :: FilePath -> IO [FileBlocks]
filesOf path = filesOfChain <$> chainOf path

-- | The place of each of the 250 blocks, by its hash, from @files.json@.
loadPlacedBlocks :: IO (Map BlockHash Place)
loadPlacedBlocks = do
  files <- loadFiles
  pure (Map.fromList [(blockHash b.hash, Place number b.offset b.size) | (number, file) <- zip [0 ..] files.blockFiles, b <- file.blocks])

-- | The place of the undo data of each of the 246 blocks that have some,
-- by the hash of the block, from @files.json@.
loadPlacedUndo :: IO (Map BlockHash Place)
loadPlacedUndo = do
  files <- loadFiles
  pure (Map.fromList [(blockHash r.block, Place number r.offset r.size) | (number, file) <- zip [0 ..] files.undoFiles, r <- file.records])
