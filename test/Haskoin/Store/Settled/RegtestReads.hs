{-# LANGUAGE OverloadedRecordDot #-}

-- | The regtest data of "Haskoin.Store.Settled.RegtestData" as the readers of
-- the bootstrap read it: the key of @xor.dat@, the survey of a folder and the blocks of each file of the
-- main chain. Also the places of @files.json@, in the types of the
-- readers.
--
-- Unlike "Haskoin.Store.Settled.RegtestData", this module runs the code under
-- test. It is here so that the specs read the files in one way, and do
-- not each have their own copy of a survey. A spec of a later step, such as
-- the map of the chain, takes its input from here. A spec of a reader runs
-- the reader through here too, and compares what it gives with
-- "Haskoin.Store.Settled.RegtestData", which does not stand on the reader.
module Haskoin.Store.Settled.RegtestReads
  ( -- * The block and undo files
    loadKey,

    -- * The folder
    openRegtest,
    surveyOf,
    chainOf,
    filesOf,

    -- * The places of @files.json@
    loadPlacedBlocks,
    loadPlacedUndo,
  )
where

import Control.Exception (displayException)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Haskoin.Block.Common (BlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.BlockFiles (BlockReader, openNodeReader)
import Haskoin.Store.Bootstrap.Survey (Survey (..), surveyFolder)
import Haskoin.Store.NodeFiles (Place (..), XorKey, xorKey)
import Haskoin.Store.NodeFiles.ChainMap (ChainMap, bestChain)
import Haskoin.Store.Settled.Hex (blockHash)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.Plan (FileBlocks, filesOfChain)

-- | The key of the regtest node, as the readers take it from the 8 bytes
-- of @xor.dat@.
loadKey :: IO XorKey
loadKey = either fail pure . xorKey =<< loadXorKey

-- | The survey of a folder of the regtest network, such as 'blocksFolder'
-- or a copy that a test changed, four files at a time. A folder that the
-- survey refuses stops the test.
surveyOf :: FilePath -> IO Survey
surveyOf path = either (fail . show) pure =<< surveyFolder 4 =<< openRegtest path

-- | The reader of a folder of the regtest network. A folder that it
-- refuses stops the test.
openRegtest :: FilePath -> IO (BlockReader 'BtcRegTest)
openRegtest path = either (fail . displayException) pure =<< openNodeReader btcRegTest path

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
  pure
    ( Map.fromList
        [ (blockHash b.hash, Place number b.offset b.size)
        | (number, file) <- zip [0 ..] files.blockFiles,
          b <- file.blocks
        ]
    )

-- | The place of the undo data of each of the 246 blocks that have some,
-- by the hash of the block, from @files.json@.
loadPlacedUndo :: IO (Map BlockHash Place)
loadPlacedUndo = do
  files <- loadFiles
  pure
    ( Map.fromList
        [ (blockHash r.block, Place number r.offset r.size)
        | (number, file) <- zip [0 ..] files.undoFiles,
          r <- file.records
        ]
    )
