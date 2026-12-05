-- | The memory of step 4 of the first build: what the step holds once,
-- what a bucket takes, a room that grows, and the bucket that does not
-- fit.
module Haskoin.Store.Settled.Build.AddressesPlanSpec (spec) where

import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Settled.Build.AddressesPlan
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "heldOnce" $
    it "is 3,068 bytes for 1,343 outputs and 241 blocks" $
      -- 168 bytes of bits, 12 × 241 for the blocks, and 8
      heldOnce 1343 241 `shouldBe` 3068

  describe "sharedMemory" $ do
    it "is the memory of the machine, less what the step holds once" $
      -- 10,000 - 3,068
      sharedMemory (Machine 4 10000 1024) 1343 241 `shouldBe` 6932
    it "is nothing when the machine has less than the step holds once" $
      sharedMemory (Machine 4 3000 1024) 1343 241 `shouldBe` 0

  describe "the memory of a bucket" $ do
    it "has 176 bytes of files for 3 funding records and 2 history records" $
      -- 3 × 48 + 2 × 16
      bucketInputs 3 2 `shouldBe` 176
    it "keeps room for records of half the bytes of the files" $
      recordsRoom 176 `shouldBe` 88
    it "takes the bytes of the files and the room of the records: 264 bytes" $
      bucketNeed recordsRoom 3 2 `shouldBe` 264
    it "takes the room that another function gives" $
      -- 176 + 1
      bucketNeed (const 1) 3 2 `shouldBe` 177

  describe "grownRoom" $ do
    it "is twice the room when no record is written yet" $
      grownRoom 100 0 0 10 `shouldBe` 200
    it "is what the records to come need at the size of those that are written, and a sixteenth more" $
      -- 90 bytes for 3 of 10 funding records: 300 for all, and 18 more
      grownRoom 100 90 3 10 `shouldBe` 318
    it "is a quarter above the room, and one byte, when that is more" $
      -- 10 bytes for 9 of 10 records are 12 for all: 1,000 + 250 + 1
      grownRoom 1000 10 9 10 `shouldBe` 1251
    it "is above a room of nothing" $
      grownRoom 0 0 0 10 `shouldBe` 2

  describe "leastMemory" $ do
    it "is what the step holds once and what its largest bucket takes: 3,932 bytes" $
      -- The third bucket: 9 × 48 + 9 × 16 = 576 bytes of files, and 288.
      -- 3,068 + 864
      leastMemory recordsRoom 1343 241 (VU.fromList [3, 3, 9]) (VU.fromList [2, 3, 9]) `shouldBe` 3932
    it "is what the step holds once when there is no bucket" $
      leastMemory recordsRoom 1343 241 VU.empty VU.empty `shouldBe` 3068

  describe "tooLarge" $ do
    it "names the first bucket that needs more than the shared memory, with what it needs" $
      -- The second bucket: 3 × 48 + 3 × 16 = 192 bytes of files, and 96
      tooLarge recordsRoom 264 (VU.fromList [3, 3, 9]) (VU.fromList [2, 3, 9]) `shouldBe` Just (1, 288)
    it "names no bucket when each one fits alone" $
      tooLarge recordsRoom 288 (VU.fromList [3, 3]) (VU.fromList [2, 3]) `shouldBe` Nothing
    it "names no bucket when there is none" $
      tooLarge recordsRoom 0 VU.empty VU.empty `shouldBe` Nothing

  describe "taskCount" $ do
    it "is the count of the processors" $
      taskCount (Machine 4 0 1024) 7 `shouldBe` 4
    it "is no more than the buckets" $
      taskCount (Machine 4 0 1024) 3 `shouldBe` 3
    it "is one at least" $
      taskCount (Machine 4 0 1024) 0 `shouldBe` 1
