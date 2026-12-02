{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The plan of step 5 of the first build, for a few machines, with the
-- 1,489,207,759 transactions of mainnet at height 978,170 and the 530 of
-- the regtest chain, and the groups of buckets that fit in memory.
--
-- What every plan of mainnet counts: 12 × 1,489,207,759 =
-- 17,870,493,108 bytes of records, 267 buckets of 64 MiB (17,870,493,108
-- / 67,108,864 = 266.3), chunks of 4,194,304 starts, 33,554,432 bytes,
-- of which there are 356 (1,489,207,759 / 4,194,304 = 355.1), a table of
-- 14 bytes for each of 4,367,179 blocks of 341 records, 61,140,506
-- bytes, counted twice, and counts of 2 × 8 × 267 × 356 = 1,520,832
-- bytes.
module Haskoin.Store.Settled.Build.TxidsPlanSpec (spec) where

import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Build.TxidsPlan
import Haskoin.Store.Settled.Kernel.Route (Selector (..), bucketOf)
import Test.Hspec

spec :: Spec
spec = do
  describe "planTxids" $ do
    it "gives 4 processors with 8 GiB 4 threads, 267 buckets and groups of 7,253,978,892 bytes: three passes" $
      -- 8,589,934,592 less an eighth, 1,073,741,824, less 4 chunks of
      -- 33,554,432 and 4 spares of 1,048,576, twice 61,140,506 and
      -- 1,520,832
      planTxids (Machine 4 (8 * gib) 1024) mainnet
        `shouldBe` Plan {tasks = 4, buckets = 267, chunkStarts = 4194304, groupBytes = 7253978892}
    it "says that this plan holds 7 GiB: all the memory but the eighth that it leaves" $
      -- 4 × (33,554,432 + 1,048,576) + 7,253,978,892 + 2 × 61,140,506
      -- + 1,520,832
      planMemory (planTxids (Machine 4 (8 * gib) 1024) mainnet) mainnet `shouldBe` 7516192768
    it "gives 24 processors with 32 GiB groups larger than all the records: one pass" $
      -- 34,359,738,368 less 4,294,967,296, less 24 chunks of
      -- 33,554,432 and 24 spares of 1,048,576, twice 61,140,506 and
      -- 1,520,832
      planTxids (Machine 24 (32 * gib) 1024) mainnet
        `shouldBe` Plan {tasks = 24, buckets = 267, chunkStarts = 4194304, groupBytes = 29110497036}
    it "says that this plan holds the chunks, the spares, all the records, the tables and the counts" $
      -- 24 × (33,554,432 + 1,048,576) + 17,870,493,108 + 2 × 61,140,506
      -- + 1,520,832
      planMemory (planTxids (Machine 24 (32 * gib) 1024) mainnet) mainnet `shouldBe` 18824767144
    it "keeps buckets of 64 MiB, two to a group, with a memory too small for two of them" $
      -- 268,435,456 less 33,554,432, less 2 chunks, twice 61,140,506 and
      -- 1,520,832 leaves 43,970,316 bytes, below 2 × 67,108,864
      planTxids (Machine 2 (256 * mib) 1024) mainnet
        `shouldBe` Plan {tasks = 2, buckets = 267, chunkStarts = 4194304, groupBytes = 134217728}
    it "gives a budget of no memory one thread, 267 buckets and groups of two buckets" $
      planTxids (Machine 4 0 1024) mainnet
        `shouldBe` Plan {tasks = 1, buckets = 267, chunkStarts = 4194304, groupBytes = 134217728}
    it "gives no more threads than chunks of a quarter of the memory" $
      -- 4 chunks of 33,554,432 are a quarter of 512 MiB
      (planTxids (Machine 24 (512 * mib) 1024) mainnet).tasks `shouldBe` 4
    it "gives the 530 transactions of the regtest chain one bucket and chunks of their size" $
      -- 530 × 12 = 6,360 bytes. A chunk of 530 × 8 = 4,240 bytes, a
      -- spare of 3,180. 1 GiB less 134,217,728, less 4 × (4,240 +
      -- 3,180), twice 2 × 14 and 2 × 8
      planTxids (Machine 4 gib 1024) 530
        `shouldBe` Plan {tasks = 4, buckets = 1, chunkStarts = 4194304, groupBytes = 939494344}
    it "says that the regtest plan holds 36,112 bytes" $
      -- 4 × (4,240 + 3,180) + 6,360 + 2 × 28 + 2 × 8 × 1 × 1
      planMemory (planTxids (Machine 4 gib 1024) 530) 530 `shouldBe` 36112
    it "gives a chain of no transaction one bucket" $
      (planTxids (Machine 1 gib 1024) 0).buckets `shouldBe` 1

  describe "groupsOf" $ do
    it "puts the next buckets in a group while their records fit" $
      -- Groups of 120 bytes, 10 records: 4 + 4, then 4 + 1 + 0, then 9
      groupsOf 120 (VU.fromList [4, 4, 4, 1, 0, 9]) `shouldBe` [(0, 2), (2, 5), (5, 6)]
    it "makes a bucket that is larger than a group a group alone" $
      -- Groups of 24 bytes, 2 records
      groupsOf 24 (VU.fromList [1, 5, 1]) `shouldBe` [(0, 1), (1, 2), (2, 3)]
    it "puts empty buckets in the group before them" $
      groupsOf 12 (VU.fromList [0, 0, 1, 0, 0]) `shouldBe` [(0, 5)]
    it "gives no group for no bucket" $
      groupsOf 12 VU.empty `shouldBe` []

  describe "bucketStart" $ do
    it "starts bucket 1 of 3 at 2^32 / 3 rounded up" $
      -- 4,294,967,296 / 3 = 1,431,655,765.33
      bucketStart 3 1 `shouldBe` 1431655766
    it "starts the first bucket at 0" $
      bucketStart 267 0 `shouldBe` 0
    it "ends the last bucket at 2^32" $
      bucketStart 3 3 `shouldBe` 4294967296
    it "gives a value that the router puts in the bucket, and the value before it in the bucket before" $
      -- 1,431,655,766 × 3 = 4,294,967,298, which is 2^32 + 2;
      -- 1,431,655,765 × 3 = 4,294,967,295, below 2^32
      (bucketOf Even 3 1431655766, bucketOf Even 3 1431655765) `shouldBe` (Just 1, Just 0)

  describe "txidBuckets" $ do
    it "gives the transactions of mainnet 267 buckets" $
      txidBuckets mainnet `shouldBe` 267
    it "gives the 530 transactions of the regtest chain one bucket" $
      txidBuckets 530 `shouldBe` 1

  describe "chunkCount" $
    it "gives a last chunk to the starts that are left" $
      -- 7 starts in chunks of 3: 3, 3 and 1
      map (chunkCount 3) [0, 6, 7] `shouldBe` [0, 2, 3]
  where
    mainnet = 1489207759
    mib = 1024 * 1024
    gib = 1024 * mib
