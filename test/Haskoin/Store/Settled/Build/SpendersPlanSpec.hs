-- | The work of step 3 for each range of heights, and its memory.
--
-- The chain of the first cases has 5 blocks:
--
-- > height  transactions  outputs  first transaction  first output
-- > 0       1             2        0                  0
-- > 1       2             3        1                  2
-- > 2       3             4        3                  5
-- > 3       1             1        6                  9
-- > 4       3             5        7                  10
--
-- It has 10 transactions and 15 outputs, and three ranges of heights,
-- which start at heights 0, 2 and 4.
module Haskoin.Store.Settled.Build.SpendersPlanSpec (spec) where

import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Build.SpendJoin (RangeBlocks (..))
import Haskoin.Store.Settled.Build.SpendersPlan
import Test.Hspec

spec :: Spec
spec = do
  describe "rangeWorks" $ do
    it "gives each range its blocks, its transactions, its outputs and its spend records" $
      rangeWorks (VU.fromList [0, 2, 4]) (VU.fromList [3, 4, 1]) firstTxs firstOutputs
        `shouldBe` Right
          [ RangeWork
              { range = 0,
                firstHeight = 0,
                blocks = 2,
                firstTx = 0,
                txs = 3,
                firstOutput = 0,
                outputs = 5,
                spends = 3
              },
            RangeWork
              { range = 1,
                firstHeight = 2,
                blocks = 2,
                firstTx = 3,
                txs = 4,
                firstOutput = 5,
                outputs = 5,
                spends = 4
              },
            RangeWork
              { range = 2,
                firstHeight = 4,
                blocks = 1,
                firstTx = 7,
                txs = 3,
                firstOutput = 10,
                outputs = 5,
                spends = 1
              }
          ]
    it "gives one range the whole chain" $
      rangeWorks (VU.fromList [0]) (VU.fromList [8]) firstTxs firstOutputs
        `shouldBe` Right
          [ RangeWork
              { range = 0,
                firstHeight = 0,
                blocks = 5,
                firstTx = 0,
                txs = 10,
                firstOutput = 0,
                outputs = 15,
                spends = 8
              }
          ]
    it "refuses ranges that do not start with the first block" $
      rangeWorks (VU.fromList [1, 2]) (VU.fromList [3, 4]) firstTxs firstOutputs
        `shouldBe` Left "the first range of heights of the scan does not start with the first block"
    it
      "gives no block to a range that starts after the last block, which is at height 4: step 2 leaves an empty file \
      \for it"
      $ rangeWorks (VU.fromList [0, 7]) (VU.fromList [8, 0]) firstTxs firstOutputs
        `shouldBe` Right
          [ RangeWork
              { range = 0,
                firstHeight = 0,
                blocks = 5,
                firstTx = 0,
                txs = 10,
                firstOutput = 0,
                outputs = 15,
                spends = 8
              },
            RangeWork
              { range = 1,
                firstHeight = 5,
                blocks = 0,
                firstTx = 10,
                txs = 0,
                firstOutput = 15,
                outputs = 0,
                spends = 0
              }
          ]
    it "refuses two ranges that start at the same height" $
      rangeWorks (VU.fromList [0, 2, 2]) (VU.fromList [3, 4, 1]) firstTxs firstOutputs
        `shouldBe` Left "the ranges of heights of the scan do not follow each other"
    it "refuses 2 counts of spend records for 3 ranges" $
      rangeWorks (VU.fromList [0, 2, 4]) (VU.fromList [3, 4]) firstTxs firstOutputs
        `shouldBe` Left "the marker of the scan does not count the spend records of each range of heights"
    it "refuses a chain with no block" $
      rangeWorks (VU.fromList [0]) (VU.fromList [0]) (VU.fromList [0]) (VU.fromList [0])
        `shouldBe` Left "the totals of the blocks are not those of a chain"

  describe "blocksOfRange"
    $ it
      "counts the transactions and the outputs of each block of a range from the first of the range: the range of \
      \heights 2 and 3 has 4 transactions and 5 outputs"
    $ blocksOfRange
      firstTxs
      firstOutputs
      RangeWork
        { range = 1,
          firstHeight = 2,
          blocks = 2,
          firstTx = 3,
          txs = 4,
          firstOutput = 5,
          outputs = 5,
          spends = 4
        }
      `shouldBe` RangeBlocks 2 (VS.fromList [0, 3, 4]) (VS.fromList [0, 4, 5])

  describe "rangeMemory" $ do
    it
      "counts the index, the part of the file of spenders with one piece of records and of their packed file, \
      \and the arrays of the blocks: \
      \7,388,224 bytes for 1,000 transactions with 3,000 outputs in 10 blocks"
      $
      -- Index: 16 × (1,000 + 500 + 1) = 24,016. Part and piece: 8 ×
      -- 3,000 + 24 × 131,072 + 4,194,304 = 7,364,032, above the 16 ×
      -- 1,000 of the ids and the places. Blocks: 16 × 11 = 176.
      rangeMemory (work 10 1000 3000) `shouldBe` 7388224
    it
      "counts the ids, the places and the rows when they are larger than the part and the piece: 41,050,196 bytes for 1,000,000 \
      \transactions with 1,000,000 outputs in 100 blocks"
      $
      -- Index: 16 × 1,500,001 = 24,000,016. Ids and places: 16 ×
      -- 1,000,000, and 23,831 rows of 44, 1,048,564, above 8 × 1,000,000 + 7,340,032. Blocks: 16 × 101 =
      -- 1,616.
      rangeMemory (work 100 1000000 1000000) `shouldBe` 41050196

  describe "heldOnce"
    $ it
      "is one bit for each output and 16 bytes for each block and one more: 520,556,455 bytes for mainnet at block \
      \978,169"
    $
    -- 4,039,245,749 outputs are 504,905,719 bytes of bits, and
    -- 978,171 × 16 = 15,650,736
    heldOnce 4039245749 978170 `shouldBe` 520556455

  describe "sharedMemory" $ do
    it "is the memory of the machine less what the step holds once: 8,069,378,137 bytes of 8 GiB for mainnet" $
      -- 8,589,934,592 − 520,556,455
      sharedMemory (machine 4 8589934592) 4039245749 978170 `shouldBe` 8069378137
    it "is 1 byte when the machine has less than what the step holds once, so that one task at a time runs" $
      sharedMemory (machine 4 1000000) 4039245749 978170 `shouldBe` 1

  describe "taskShare" $ do
    it "is the memory of the task when the shared memory holds it" $
      taskShare 8000000 (work 10 1000 3000) `shouldBe` 7388224
    it "is the whole shared memory for a task that needs more, which then runs alone" $
      taskShare 3000000 (work 10 1000 3000) `shouldBe` 3000000
  where
    firstTxs = VU.fromList [0, 1, 3, 6, 7, 10]
    firstOutputs = VU.fromList [0, 2, 5, 9, 10, 15]
    work blocks txs outputs =
      RangeWork
        { range = 0,
          firstHeight = 0,
          blocks,
          firstTx = 0,
          txs,
          firstOutput = 0,
          outputs,
          spends = 0
        }
    machine processors memory = Machine {processors, memory, openFiles = 1024}
