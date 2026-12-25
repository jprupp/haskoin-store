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
      "gives the regtest chain 241 blocks, 530 transactions and 232,973 bytes of blocks, and the scan \
      \that holds the most"
    $ do
      chain <- chainOf blocksFolder
      -- chain.json: len(c), the count of the transactions, and
      -- sum(b["size"] for b in c). A scan has the room of the
      -- largest files, blk00002.dat and rev00002.dat, read up to 65,451
      -- and 14,000 (files.json), 39,708,888 bytes of arrays, and 1,024
      -- for each of the 128 blocks of blk00000.dat, 131,072
      chainSize (firstTxNumbers chain) (filesOfChain chain)
        `shouldBe` ChainSize
          { blocks = 241,
            transactions = 530,
            blockBytes = 232973,
            largestScan = 39919411
          }

  describe "estimateRecords"
    $ it
      "estimates 4,600 inputs and 5,200 outputs for each million bytes of blocks"
    $
    -- 800,000 × 4,600 and 800,000 × 5,200
    estimateRecords mainnet `shouldBe` Estimate {outputs = 4160000000, spends = 3680000000}

  describe "planScan" $ do
    -- What the ranges take, by the estimate: 16 × 1.5 + 8 × 4.16 + 24 ×
    -- 3.68 = 145.6 GB. What is held once: a bit for each output, 520 MB,
    -- and 256 bytes for each block, 256 MB.
    it "gives 4 processors with 5 GB 276 ranges, of half of 1,056 MB" $
      -- (5,000 - 520 - 256) / 4 = 1,056 MB for a task. Twice 145,600 /
      -- 1,056 = 275.8, fewer than the 944 files that may be open
      VU.length (planScan (Machine 4 5000000000 1024) mainnet evenBlocks).heightRanges `shouldBe` 276
    it "gives 4 processors with 5 GB 8 scans, two for each, and buffers of 256 kB" $ do
      -- 8 scans of 191 MB are 1,528 MB, and 8 × 276 = 2,208 buffers of
      -- 256 kB are 579 MB
      let plan = planScan (Machine 4 5000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.bufferBytes) `shouldBe` (8, 262144)
    it "says that this plan holds 2,435,638,016 bytes" $
      -- 60 bytes for each of 1,000,000 blocks, 268,435,456 of the
      -- collector, and 8 scans of 190,000,000 with 276 buffers of 262,144
      -- and 1,048,576 to pack in: 60,000,000 + 268,435,456 + 8 ×
      -- (190,000,000 + 72,351,744 + 1,048,576)
      planMemory (planScan (Machine 4 5000000000 1024) mainnet evenBlocks) mainnet `shouldBe` 2435638016
    it "starts the ranges of heights of a chain of blocks of 1,500 transactions each 3,623.2 blocks" $
      -- 1,000,000 blocks in 276 ranges: the first height at or above
      -- 3,623.2, 7,246.4 and 10,869.6
      VU.toList (VU.take 4 (planScan (Machine 4 5000000000 1024) mainnet evenBlocks).heightRanges)
        `shouldBe` [0, 3624, 7247, 10870]
    it "gives 24 processors with 40 GB 192 ranges: 8 for each processor" $
      -- (40,000 - 776) / 24 = 1,634.3 MB for a task. Twice 145,600 /
      -- 1,634.3 = 178.2, below 8 × 24 = 192
      VU.length (planScan (Machine 24 40000000000 1024) mainnet evenBlocks).heightRanges `shouldBe` 192
    it "gives 24 processors with 40 GB 48 scans and buffers of 256 kB" $ do
      let plan = planScan (Machine 24 40000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.bufferBytes) `shouldBe` (48, 262144)
    it "cuts the ranges of 4 processors with 2 GB down to the 944 files that a process of 1,024 open files has left" $
      -- (2,000 - 776) / 4 = 306 MB for a task. Twice 145,600 / 306 =
      -- 951.6: 952 ranges. 1,024 - 4 × 4 - 64 = 944 are left
      VU.length (planScan (Machine 4 2000000000 1024) mainnet evenBlocks).heightRanges `shouldBe` 944
    it "gives the same machine its 952 ranges when the process may open 8,192 files" $
      VU.length (planScan (Machine 4 2000000000 8192) mainnet evenBlocks).heightRanges `shouldBe` 952
    it "gives 4 processors with 2 GB 8 scans still, and smaller buffers, of 18,958 bytes" $ do
      -- 60,000,000, 268,435,456 of the collector and 8 scans of
      -- 190,000,000 with 1,048,576 to pack in are 1,856,824,064:
      -- 143,175,936 bytes are left for 8 × 944 = 7,552 buffers, 18,958.7
      -- each
      let plan = planScan (Machine 4 2000000000 1024) mainnet evenBlocks
      (plan.scanners, plan.bufferBytes) `shouldBe` (8, 18958)
    it "gives 4 processors with 1 GB the 3 scans that fit, and buffers of 34,752 bytes" $
      do
        -- 60,000,000, 268,435,456 of the collector and 4 scans of
        -- 190,000,000 with 944 buffers of 16,384 and 1,048,576 to pack
        -- in are 1,154,495,744: too
        -- much. 3 scans are 947,980,672. 52,019,328 bytes and the 2,832 smallest buffers,
        -- 46,399,488, are left for 2,832 buffers: 34,752.4 each
        let plan = planScan (Machine 4 1000000000 1024) mainnet evenBlocks
        (plan.scanners, plan.bufferBytes) `shouldBe` (3, 34752)
    it
      "plans one scan with the smallest buffers for 200 MB, and says that it holds 534,950,528 bytes, more than it \
      \was given"
      $ do
        -- 60,000,000 + 268,435,456 of the collector + 190,000,000 + 944
        -- buffers of 16,384 bytes + 1,048,576 to pack in
        let plan = planScan (Machine 4 200000000 1024) mainnet evenBlocks
        (plan.scanners, plan.bufferBytes, planMemory plan mainnet)
          `shouldBe` (1, 16384, 534950528)
    it
      "plans the regtest chain with at most 8 ranges for each of 2 processors: 9 of the 16, as a block is in one range"
      $ do
        chain <- chainOf blocksFolder
        let numbers = firstTxNumbers chain
            plan = planScan (Machine 2 1000000000 1024) (chainSize numbers (filesOfChain chain)) numbers
        -- With first[h] the count of the transactions of chain.json below
        -- height h: sorted(set(min(h for h in range(241) if first[h] >= i
        -- \* 530 // 16) for i in range(16))). Block 131 alone has 256
        -- transactions: 7 of the 16 ranges would start at block 132.
        VU.toList plan.heightRanges `shouldBe` [0, 33, 66, 99, 125, 132, 152, 185, 211]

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
-- blocks, 1,500,000,000 transactions and 800 GB of blocks, with scans of
-- 190 MB.
mainnet :: ChainSize
mainnet =
  ChainSize
    { blocks = 1000000,
      transactions = 1500000000,
      blockBytes = 800000000000,
      largestScan = 190000000
    }

-- | The numbers of the first transactions of 1,000,000 blocks of 1,500
-- transactions each.
evenBlocks :: VU.Vector Int
evenBlocks = VU.generate 1000001 (* 1500)
