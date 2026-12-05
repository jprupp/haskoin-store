{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The plan of the scan of a chain: the blocks of each file of the
-- regtest node, the bytes to read and the memory of each file, and the
-- count of workers.
module Haskoin.Store.Settled.Scan.PlanSpec (spec) where

import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Haskoin.Block.Common (blockHashToHex)
import Haskoin.Store.Settled.Hex (blockHash)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..))
import Haskoin.Store.Settled.Kernel.ScanRecords (BlockJob (..), Capacity (..), UndoPlace (..))
import Haskoin.Store.NodeFiles.ChainMap
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads
import Haskoin.Store.Settled.Scan.Plan
import Test.Hspec

spec :: Spec
spec = do
  describe "filesOfChain" $ do
    it "puts the 241 blocks of the main chain in the five files: 128, 1, 21, 78 and 13" $ do
      -- The table "Which block is in which file" of the README: blocks 0
      -- to 127, block 131, blocks 128 to 130 and 132 to 149, blocks 150 to
      -- 227, blocks 228 to 240
      files <- filesOf blocksFolder
      [(f.file, length (fileBlocks f)) | f <- files] `shouldBe` [(0, 128), (1, 1), (2, 21), (3, 78), (4, 13)]
    it "lists the blocks of each file in the order of files.json, which is not the order of the chain" $ do
      files <- filesOf blocksFolder
      placed <- loadFiles
      chain <- Set.fromList . map (.hash) <$> loadChain
      [map (blockHashToHex . (.hash)) (fileBlocks f) | f <- files]
        `shouldBe` [[b.hash | b <- file.blocks, Set.member b.hash chain] | file <- placed.blockFiles]

  describe "recordsEnd" $
    it "reads blk00004.dat up to the end of block 240, byte 3,426, and not the zeros that the node reserved after it" $ do
      files <- filesOf blocksFolder
      -- files.json: block 240 is 252 bytes at offset 3,174, and the file
      -- has 16,384 bytes. 3,174 + 252 = 3,426
      map recordsEnd files `shouldBe` [55567, 49358, 65451, 65288, 3426]

  describe "filePeak" $ do
    it "holds for blk00004.dat its 3,426 bytes, 52 bytes for each of its 13 transactions and 512 for each of its 13 blocks" $ do
      files <- filesOf blocksFolder
      -- 3,426 + 52 × 13 + 512 × 13 = 3,426 + 676 + 6,656 = 10,758
      filePeak (files !! 4) `shouldBe` 10758
    it "holds for blk00001.dat its 49,358 bytes, 52 bytes for each of the 256 transactions of block 131 and 512 for the block" $ do
      files <- filesOf blocksFolder
      -- 49,358 + 52 × 256 + 512 = 49,358 + 13,312 + 512 = 63,182
      filePeak (files !! 1) `shouldBe` 63182

  describe "workerCount" $ do
    it "runs 4 workers on 4 processors with 8 GiB for files of 150 MB" $
      workerCount 4 (8 * 1024 ^ (3 :: Int)) 150000000 `shouldBe` 4
    it "runs 7 workers on 64 processors with 1 GiB for files of 150 MB" $
      -- 1,073,741,824 / 150,000,000 = 7.16
      workerCount 64 (1024 ^ (3 :: Int)) 150000000 `shouldBe` 7
    it "runs 1 worker when the budget is below the peak of one file" $
      workerCount 8 100000000 150000000 `shouldBe` 1
    it "runs 1 worker with no budget at all" $
      workerCount 8 0 150000000 `shouldBe` 1

  describe "firstTxNumbers" $ do
    it "gives each block of the regtest chain the count of the transactions below it" $ do
      numbers <- firstTxNumbers <$> chainOf blocksFolder
      -- chain.json: one transaction in each block up to 120, two in
      -- block 121, and so on: sum(b["tx_count"] for b in c[:height])
      map (numbers VU.!) [0, 1, 2, 121, 122, 131, 132, 240] `shouldBe` [0, 1, 2, 121, 123, 150, 406, 529]
    it "ends with the count of the transactions of the whole chain, 530, after the numbers of the 241 blocks" $ do
      numbers <- firstTxNumbers <$> chainOf blocksFolder
      (VU.length numbers, VU.last numbers) `shouldBe` (242, 530)

  describe "fileJobs" $ do
    it "gives block 131, alone in blk00001.dat, its place, its undo data, its height, the number 150, the hash of block 130 and its merkle root" $ do
      numbers <- firstTxNumbers <$> chainOf blocksFolder
      files <- filesOf blocksFolder
      -- files.json: the block is 49,350 bytes at offset 8, and its undo
      -- data 7,649 bytes at offset 8 of rev00001.dat
      fileJobs numbers (files !! 1)
        `shouldBe` [ BlockJob
                       { block = BlockPlace 8 49350 256,
                         undo = Just (UndoPlace 8 7649),
                         height = 131,
                         firstTx = 150,
                         previous = blockHash "412c0f90501cdf753d56a7b3d91c485c1751c3edf903df031b7e2ba5796430cc",
                         merkleRoot = "912fbf8ac0b898e93fe6c29fa54041547790d31153b3123c8cb3cbaf8c7a1e54"
                       }
                   ]
    it "gives the first block of the chain no undo record, and the number 0" $ do
      numbers <- firstTxNumbers <$> chainOf blocksFolder
      files <- filesOf blocksFolder
      take 1 (concatMap (fileJobs numbers) files)
        `shouldBe` [ BlockJob
                       { block = BlockPlace 8 285 1,
                         undo = Nothing,
                         height = 0,
                         firstTx = 0,
                         -- The first block has the hash of no block
                         -- before it
                         previous = blockHash "0000000000000000000000000000000000000000000000000000000000000000",
                         merkleRoot = "3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a"
                       }
                   ]
    it "gives the 13 blocks of blk00004.dat, heights 228 to 240, the numbers 517 to 529: each has one transaction" $ do
      numbers <- firstTxNumbers <$> chainOf blocksFolder
      files <- filesOf blocksFolder
      [(job.height, job.firstTx) | job <- fileJobs numbers (files !! 4)]
        `shouldBe` zip [228 .. 240] [517 .. 529]

  describe "undoEnd" $
    it "reads each undo file up to the end of the checksum of its last record of the chain" $ do
      files <- filesOf blocksFolder
      -- files.json: the last record of rev00004.dat, of block 240, is 1
      -- byte at offset 500, and its checksum ends at 500 + 1 + 32 = 533
      map undoEnd files `shouldBe` [6253, 7689, 14000, 11050, 533]

  describe "recordCapacity" $
    it "gives the arrays of a file of small blocks the room of a block of 4,000,000 bytes" $ do
      files <- filesOf blocksFolder
      -- 4,000,000 / 60 = 66,666, 4,000,000 / 41 = 97,560 and
      -- 4,000,000 / 13 = 307,692
      recordCapacity (files !! 4) `shouldBe` Capacity {txs = 66666, spends = 97560, fundings = 307692, histories = 97560}

  describe "recordsPeak" $
    it
      "holds for blk00004.dat its 3,426 bytes, the 533 of its undo file, 19,348,032 bytes of arrays and 1,024 for \
      \each of its 13 blocks"
      $ do
      files <- filesOf blocksFolder
      -- The arrays: 16 × 66,666 + 20 × 97,560 + 48 × 307,692 + 16 ×
      -- 97,560 = 1,066,656 + 1,951,200 + 14,769,216 + 1,560,960 =
      -- 19,348,032. In all: 3,426 + 533 + 19,348,032 + 13,312
      recordsPeak (files !! 4) `shouldBe` 19365303
