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
  describe "chainSize"
    $ it
      "gives the regtest chain 241 blocks, 530 transactions and 232,973 bytes of blocks, and the two files and the \
      \scan that take the most"
    $ do
      chain <- chainOf blocksFolder
      -- chain.json: len(c), the count of the transactions, and
      -- sum(b["size"] for b in c). The files that take the most are
      -- blk00002.dat and rev00002.dat, read up to 65,451 and 14,000
      -- (files.json): 79,451. The scan that holds the most is the one of
      -- blk00000.dat: 55,567 + 6,253 bytes of files, 27,797,784 of
      -- arrays and 1,024 for each of its 128 blocks, 131,072
      chainSize (firstTxNumbers chain) (filesOfChain chain)
        `shouldBe` ChainSize
          { blocks = 241,
            transactions = 530,
            blockBytes = 232973,
            largestFile = 79451,
            largestScan = 27990676
          }

  describe "estimateRecords"
    $ it
      "estimates 4,600 inputs and 5,200 outputs for each million bytes of blocks, and an address record for each \
      \output"
    $
    -- 800,000 × 4,600 and 800,000 × 5,200
    estimateRecords mainnet `shouldBe` Estimate {outputs = 4160000000, spends = 3680000000, addresses = 4160000000}

  describe "planScan" $ do
    -- What a later task sorts, by the estimate: 68 × 4.16 = 282.88 GB of
    -- addresses, 16 × 1.5 + 8 × 4.16 + 24 × 3.68 = 145.6 GB for the
    -- ranges, and 40 × 1.5 = 60 GB of transactions. What is held once: a bit for
    -- each output, 520 MB, and 256 bytes for each block, 256 MB.
    it
      "gives 4 processors with 5 GB buckets of half of 1,056 MB: 536 of addresses, 276 ranges and 114 of \
      \transactions"
      $ do
        -- (5,000 - 520 - 256) / 4 = 1,056 MB for a task. Twice 282,880
        -- / 1,056 = 535.8, twice 145,600 / 1,056 = 275.8, twice 60,000 /
        -- 1,056 = 113.6. The scan holds 114 + 276 = 390 files, fewer than
        -- the 944 left
        let plan = planScan (Machine 4 5000000000 1024) mainnet evenBlocks
        (plan.keyBuckets, VU.length plan.heightRanges, plan.idBuckets) `shouldBe` (536, 276, 114)
    it "gives 4 processors with 5 GB 4 scans, 4 readers, 8 files in memory and buffers of 256 kB" $ do
      -- 390 bucket files. 4 scans of 190 MB and 4 more files of 170 MB
      -- are 1,440 MB, and 1,560 buffers of 256 kB are 409 MB
      let plan = planScan (Machine 4 5000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.readers, plan.filesInMemory, plan.bufferBytes) `shouldBe` (4, 4, 8, 262144)
    it "says that this plan holds 2,173,380,096 bytes" $
      -- 56 bytes for each of 1,000,000 blocks, 268,435,456 of the
      -- collector, 4 scans of 190,000,000 with 390 buffers of 262,144
      -- each, and 4 files of 170,000,000: 56,000,000 + 268,435,456 + 4 ×
      -- (190,000,000 + 102,236,160) + 680,000,000
      planMemory (planScan (Machine 4 5000000000 1024) mainnet evenBlocks) mainnet `shouldBe` 2173380096
    it "starts the ranges of heights of a chain of blocks of 1,500 transactions each 3,623.2 blocks" $
      -- 1,000,000 blocks in 276 ranges: the first height at or above
      -- 3,623.2, 7,246.4 and 10,869.6
      VU.toList (VU.take 4 (planScan (Machine 4 5000000000 1024) mainnet evenBlocks).heightRanges)
        `shouldBe` [0, 3624, 7247, 10870]
    it
      "gives 24 processors with 40 GB 347 buckets of addresses, and 192 ranges and buckets of transactions: 8 for \
      \each processor"
      $ do
        -- (40,000 - 776) / 24 = 1,634.3 MB for a task. Twice 282,880 /
        -- 1,634.3 = 346.2. Twice 145,600 / 1,634.3 = 178.2 and twice
        -- 60,000 / 1,634.3 = 73.4, both below 8 × 24 = 192
        let plan = planScan (Machine 24 40000000000 1024) mainnet evenBlocks
        (plan.keyBuckets, VU.length plan.heightRanges, plan.idBuckets) `shouldBe` (347, 192, 192)
    it "gives 24 processors with 40 GB 24 scans, 24 readers, 48 files in memory and buffers of 256 kB" $ do
      let plan = planScan (Machine 24 40000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.readers, plan.filesInMemory, plan.bufferBytes) `shouldBe` (24, 24, 48, 262144)
    it
      "cuts the buckets of 4 processors with 2 GB down to the 944 files that a process of 1,024 open files has left: \
      \275 of transactions and 668 ranges, and 944 of addresses"
      $ do
        -- (2,000 - 776) / 4 = 306 MB for a task. Twice 60,000 / 306 =
        -- 392.2 and twice 145,600 / 306 = 951.6: 393 and 952, which are
        -- 1,345 files. 1,024 - 4 × 4 - 64 = 944 are left: 393 × 944 /
        -- 1,345 = 275.8 and 952 × 944 / 1,345 = 668.2. The spread holds the
        -- 1,849 buckets of addresses open alone: cut to 944
        let plan = planScan (Machine 4 2000000000 1024) mainnet evenBlocks
        (plan.idBuckets, VU.length plan.heightRanges, bucketFiles plan, plan.keyBuckets)
          `shouldBe` (275, 668, 943, 944)
    it "does not cut the buckets of the same machine when the process may open 8,192 files" $ do
      let plan = planScan (Machine 4 2000000000 8192) mainnet evenBlocks
      (plan.keyBuckets, VU.length plan.heightRanges) `shouldBe` (1849, 952)
    it "gives 4 processors with 2 GB smaller buffers, of 62,450 bytes, and keeps 8 files in memory" $ do
      -- 56,000,000, 268,435,456 of the collector, 4 scans of 190,000,000
      -- and 4 files of 170,000,000 are 1,764,435,456: 235,564,544 bytes
      -- are left for 4 × 943 = 3,772 buffers, 62,450.8 each
      let plan = planScan (Machine 4 2000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.filesInMemory, plan.bufferBytes) `shouldBe` (4, 8, 62450)
    it
      "reads no file ahead with 4 processors and 1 GB, and runs 3 scans: 3 files in memory, and buffers of 37,315 \
      \bytes"
      $ do
        -- 56,000,000, 268,435,456 of the collector and 4 scans of
        -- 190,000,000 with 943 buffers of 16,384 are 1,146,235,904: too
        -- much. 3 scans are 940,785,792, and a fourth file of 170,000,000
        -- does not fit. 59,214,208 bytes and the 2,829 smallest buffers,
        -- 46,350,336, are left for 2,829 buffers: 37,315.8 each
        let plan = planScan (Machine 4 1000000000 1024) mainnet evenBlocks
        (plan.scanners, plan.readers, plan.filesInMemory, plan.bufferBytes) `shouldBe` (3, 3, 3, 37315)
    it
      "plans one scan with the smallest buffers for 200 MB, and says that it holds 529,885,568 bytes, more than it \
      \was given"
      $ do
        -- 56,000,000 + 268,435,456 of the collector + 190,000,000 + 943
        -- buffers of 16,384 bytes
        let plan = planScan (Machine 4 200000000 1024) mainnet evenBlocks
        (plan.scanners, plan.filesInMemory, plan.bufferBytes, planMemory plan mainnet)
          `shouldBe` (1, 1, 16384, 529885568)
    it
      "plans the regtest chain with one bucket of each kind for each task of a later step: 8 for each of 2 processors"
      $ do
        chain <- chainOf blocksFolder
        let numbers = firstTxNumbers chain
            plan = planScan (Machine 2 1000000000 1024) (chainSize numbers (filesOfChain chain)) numbers
        -- With first[h] the count of the transactions of chain.json below
        -- height h: sorted(set(min(h for h in range(241) if first[h] >= i
        -- \* 530 // 16) for i in range(16))). Block 131 alone has 256
        -- transactions: 7 of the 16 ranges would start at block 132.
        (plan.keyBuckets, plan.idBuckets, VU.toList plan.heightRanges)
          `shouldBe` (16, 16, [0, 33, 66, 99, 125, 132, 152, 185, 211])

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
      map (\wanted -> VU.toList (heightRanges wanted (VU.fromList [0, 1, 2, 3, 4]))) [1, 0, -1]
        `shouldBe` [[0], [0], [0]]
    it "gives no range for a chain of no block" $
      VU.toList (heightRanges 4 (VU.fromList [0])) `shouldBe` []
    it
      "cuts the regtest chain into ranges that start at blocks 0, 125 and 132 when 4 are asked: two would start at \
      \block 132, after the 256 transactions of block 131"
      $ do
        chain <- chainOf blocksFolder
        -- With first[h] the count of the transactions of chain.json below
        -- height h: the first h with first[h] >= 132, 265 and 397
        VU.toList (heightRanges 4 (firstTxNumbers chain)) `shouldBe` [0, 125, 132]

  describe "rangeTable" $ do
    it "gives each of 6 heights its range among ranges that start at 0, 2 and 5" $
      VS.toList (rangeTable 6 (VU.fromList [0, 2, 5])) `shouldBe` [0, 0, 1, 1, 1, 2]
    it "gives a chain of no block an empty table" $
      VS.toList (rangeTable 0 (VU.fromList [0])) `shouldBe` []

-- | A made-up chain of the size of mainnet, in round numbers: 1,000,000
-- blocks, 1,500,000,000 transactions and 800 GB of blocks, with files
-- of 170 MB at most, block and undo, and scans of 190 MB at most.
mainnet :: ChainSize
mainnet =
  ChainSize
    { blocks = 1000000,
      transactions = 1500000000,
      blockBytes = 800000000000,
      largestFile = 170000000,
      largestScan = 190000000
    }

-- | The numbers of the first transactions of 1,000,000 blocks of 1,500
-- transactions each.
evenBlocks :: VU.Vector Int
evenBlocks = VU.generate 1000001 (* 1500)
