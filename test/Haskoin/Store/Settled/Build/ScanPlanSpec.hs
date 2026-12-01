{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The plan of step 2 of the first build, for a few machines, on a
-- made-up chain of the size of mainnet, and the size of the regtest
-- chain.
module Haskoin.Store.Settled.Build.ScanPlanSpec (spec) where

import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Settled.Build.ScanPlan
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads
import Haskoin.Store.Settled.Scan.Plan (filesOfChain, firstTxNumbers)
import Test.Hspec

spec :: Spec
spec = do
  describe "chainSize" $
    it "gives the regtest chain 241 blocks, 530 transactions and 232,973 bytes of blocks, and the two files and the scan that take the most" $ do
      chain <- chainOf blocksFolder
      -- chain.json: len(c), the count of the transactions, and
      -- sum(b["size"] for b in c). The files that take the most are
      -- blk00002.dat and rev00002.dat, read up to 65,451 and 14,000
      -- (files.json): 79,451. The scan that holds the most is the one of
      -- blk00000.dat: 55,567 + 6,253 bytes of files, 13,194,192 of
      -- arrays and 1,024 for each of its 128 blocks, 131,072
      chainSize (firstTxNumbers chain) (filesOfChain chain)
        `shouldBe` ChainSize {blocks = 241, transactions = 530, blockBytes = 232973, largestFile = 79451, largestScan = 13387084}

  describe "estimateRecords" $
    it "estimates 4,600 inputs and 5,200 outputs for each million bytes of blocks, a funding record for each output and a history record for each input" $
      -- 800,000 × 4,600 and 800,000 × 5,200
      estimateRecords mainnet `shouldBe` Estimate {outputs = 4160000000, spends = 3680000000, fundings = 4160000000, histories = 3680000000}

  describe "planScan" $ do
    -- What a later task sorts, by the estimate: 28 × 4.16 + 16 × 3.68 =
    -- 175.36 GB of keys, 16 × 1.5 + 4 × 4.16 + 20 × 3.68 = 114.24 GB for
    -- the ranges, and 12 × 1.5 = 18 GB of ids. What is held once: a bit
    -- for each output, 520 MB, and 256 bytes for each block, 256 MB.
    it "gives 4 processors with 5 GB buckets of half of 1,056 MB: 333 of keys, 217 ranges and 35 of ids" $ do
      -- (5,000 - 520 - 256) / 4 = 1,056 MB for a task. Twice 175,360
      -- / 1,056 = 332.1, twice 114,240 / 1,056 = 216.4, twice 18,000 /
      -- 1,056 = 34.1
      let plan = planScan (Machine 4 5000000000 1024) mainnet evenBlocks
      (plan.keyBuckets, VU.length plan.heightRanges, plan.idBuckets) `shouldBe` (333, 217, 35)
    it "gives 4 processors with 5 GB 4 scans, 4 readers, 8 files in memory and buffers of 256 kB" $ do
      -- 883 bucket files. 4 scans of 190 MB and 4 more files of 170 MB
      -- are 1,440 MB, and 3,532 buffers of 256 kB are 926 MB
      let plan = planScan (Machine 4 5000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.readers, plan.filesInMemory, plan.bufferBytes) `shouldBe` (4, 4, 8, 262144)
    it "says that this plan holds 2,686,328,064 bytes" $
      -- 52 bytes for each of 1,000,000 blocks, 268,435,456 of the
      -- collector, 4 scans of 190,000,000 with 883 buffers of 262,144
      -- each, and 4 files of 170,000,000: 52,000,000 + 268,435,456 + 4 ×
      -- (190,000,000 + 231,473,152) + 680,000,000
      planMemory (planScan (Machine 4 5000000000 1024) mainnet evenBlocks) mainnet `shouldBe` 2686328064
    it "starts the ranges of heights of a chain of blocks of 1,500 transactions each 4,608.3 blocks" $
      -- 1,000,000 blocks in 217 ranges
      VU.toList (VU.take 4 (planScan (Machine 4 5000000000 1024) mainnet evenBlocks).heightRanges) `shouldBe` [0, 4609, 9217, 13825]
    it "gives 24 processors with 40 GB 215 buckets of keys, and 192 ranges and buckets of ids: 8 for each processor" $ do
      -- (40,000 - 776) / 24 = 1,634.3 MB for a task. Twice 175,360 /
      -- 1,634.3 = 214.6. Twice 114,240 / 1,634.3 = 139.8 and twice
      -- 18,000 / 1,634.3 = 22.03, both below 8 × 24 = 192
      let plan = planScan (Machine 24 40000000000 1024) mainnet evenBlocks
      (plan.keyBuckets, VU.length plan.heightRanges, plan.idBuckets) `shouldBe` (215, 192, 192)
    it "gives 24 processors with 40 GB 24 scans, 24 readers, 48 files in memory and buffers of 256 kB" $ do
      let plan = planScan (Machine 24 40000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.readers, plan.filesInMemory, plan.bufferBytes) `shouldBe` (24, 24, 48, 262144)
    it "cuts the buckets of 4 processors with 2 GB down to the 944 files that a process of 1,024 open files has left: 356 of keys twice, and 231 ranges" $ do
      -- (2,000 - 776) / 4 = 306 MB for a task. Twice 175,360 / 306 =
      -- 1,146.1 and twice 114,240 / 306 = 746.7: 1,147 and 747, which
      -- are 2 × 1,147 + 747 = 3,041 files. 1,024 - 4 × 4 - 64 = 944 are
      -- left: 1,147 × 944 / 3,041 = 356.05 and 747 × 944 / 3,041 = 231.9
      let plan = planScan (Machine 4 2000000000 1024) mainnet evenBlocks
      (plan.keyBuckets, VU.length plan.heightRanges, bucketFiles plan) `shouldBe` (356, 231, 943)
    it "does not cut the buckets of the same machine when the process may open 4,096 files" $ do
      let plan = planScan (Machine 4 2000000000 4096) mainnet evenBlocks
      (plan.keyBuckets, VU.length plan.heightRanges) `shouldBe` (1147, 747)
    it "gives 4 processors with 2 GB smaller buffers, of 63,511 bytes, and keeps 8 files in memory" $ do
      -- 52,000,000, 268,435,456 of the collector, 4 scans of 190,000,000
      -- and 4 files of 170,000,000 are 1,760,435,456: 239,564,544 bytes
      -- are left for 4 × 943 = 3,772 buffers, 63,511.3 each
      let plan = planScan (Machine 4 2000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.filesInMemory, plan.bufferBytes) `shouldBe` (4, 8, 63511)
    it "reads no file ahead with 4 processors and 1 GB, and runs 3 scans: 3 files in memory, and buffers of 38,729 bytes" $ do
      -- 52,000,000, 268,435,456 of the collector and 4 scans of
      -- 190,000,000 with 943 buffers of 16,384 are 1,142,235,904: too
      -- much. 3 scans are 936,785,792, and a fourth file of 170,000,000
      -- does not fit. 63,214,208 bytes and the 2,829 smallest buffers,
      -- 46,350,336, are left for 2,829 buffers: 38,729.8 each
      let plan = planScan (Machine 4 1000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.readers, plan.filesInMemory, plan.bufferBytes) `shouldBe` (3, 3, 3, 38729)
    it "plans one scan with the smallest buffers for 200 MB, and says that it holds 525,885,568 bytes, more than it was given" $ do
      -- 52,000,000 + 268,435,456 of the collector + 190,000,000 + 943
      -- buffers of 16,384 bytes
      let plan = planScan (Machine 4 200000000 1024) mainnet evenBlocks
      (plan.scanners, plan.filesInMemory, plan.bufferBytes, planMemory plan mainnet) `shouldBe` (1, 1, 16384, 525885568)
    it "plans the regtest chain with one bucket of each kind for each task of a later step: 8 for each of 2 processors" $ do
      chain <- chainOf blocksFolder
      let numbers = firstTxNumbers chain
          plan = planScan (Machine 2 1000000000 1024) (chainSize numbers (filesOfChain chain)) numbers
      -- With first[h] the count of the transactions of chain.json below
      -- height h: sorted(set(min(h for h in range(241) if first[h] >= i
      -- * 530 // 16) for i in range(16))). Block 131 alone has 256
      -- transactions: 7 of the 16 ranges would start at block 132.
      (plan.keyBuckets, plan.idBuckets, VU.toList plan.heightRanges) `shouldBe` (16, 16, [0, 33, 66, 99, 125, 132, 152, 185, 211])

  describe "heightRanges" $ do
    it "cuts 4 blocks of one transaction each into 2 ranges of 2 blocks" $
      VU.toList (heightRanges 2 (VU.fromList [0, 1, 2, 3, 4])) `shouldBe` [0, 2]
    it "gives each of 4 blocks a range when 8 are asked: a range has a block at least" $
      VU.toList (heightRanges 8 (VU.fromList [0, 1, 2, 3, 4])) `shouldBe` [0, 1, 2, 3]
    it "ends the first of 2 ranges before a block that has most of the transactions" $
      -- 3 blocks of 1, 10 and 1 transactions: half of the 12 are
      -- reached inside block 1, so the second range starts at block 2
      VU.toList (heightRanges 2 (VU.fromList [0, 1, 11, 12])) `shouldBe` [0, 2]
    it "gives one range from 0 when one is asked, or fewer" $
      map (\wanted -> VU.toList (heightRanges wanted (VU.fromList [0, 1, 2, 3, 4]))) [1, 0, -1] `shouldBe` [[0], [0], [0]]
    it "gives no range for a chain of no block" $
      VU.toList (heightRanges 4 (VU.fromList [0])) `shouldBe` []
    it "cuts the regtest chain into ranges that start at blocks 0, 125 and 132 when 4 are asked: two would start at block 132, after the 256 transactions of block 131" $ do
      chain <- chainOf blocksFolder
      -- With first[h] the count of the transactions of chain.json below
      -- height h: the first h with first[h] >= 132, 265 and 397
      VU.toList (heightRanges 4 (firstTxNumbers chain)) `shouldBe` [0, 125, 132]

  describe "rangeTable" $ do
    it "gives each of 6 heights its range among ranges that start at 0, 2 and 5" $
      VS.toList (rangeTable 6 (VU.fromList [0, 2, 5])) `shouldBe` [0, 0, 1, 1, 1, 2]
    it "gives a chain of no block an empty table" $
      VS.toList (rangeTable 0 (VU.fromList [0])) `shouldBe` []

  describe "rangeOf" $ do
    it "gives a height the last range that starts at or below it" $
      map (rangeOf (VU.fromList [0, 2, 5])) [0, 1, 2, 4, 5, 900] `shouldBe` [Just 0, Just 0, Just 1, Just 1, Just 2, Just 2]
    it "gives nothing for a height below the first range" $
      rangeOf (VU.fromList [3]) 2 `shouldBe` Nothing

-- | A made-up chain of the size of mainnet, in round numbers: 1,000,000
-- blocks, 1,500,000,000 transactions and 800 GB of blocks, with files
-- of 170 MB at most, block and undo, and scans of 190 MB at most.
mainnet :: ChainSize
mainnet = ChainSize {blocks = 1000000, transactions = 1500000000, blockBytes = 800000000000, largestFile = 170000000, largestScan = 190000000}

-- | The numbers of the first transactions of 1,000,000 blocks of 1,500
-- transactions each.
evenBlocks :: VU.Vector Int
evenBlocks = VU.generate 1000001 (* 1500)
