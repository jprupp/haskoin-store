{-# LANGUAGE OverloadedRecordDot #-}

-- | The rules of the marks of the unspent outputs: the output number of
-- a funding record, the blocks that are those of a chain, and the cases
-- of "Haskoin.Store.Settled.Build.MarkCases".
module Haskoin.Store.Settled.Build.UnspentMarkSpec (spec) where

import Data.Vector.Storable qualified as VS
import Haskoin.Store.Settled.Build.MarkCases
import Haskoin.Store.Settled.Build.UnspentMark
import Test.Hspec

spec :: Spec
spec = do
  describe "outputOf, on four blocks that start at transactions 0, 1, 4 and 6 and at outputs 0, 2, 7 and 10" $ do
    it "numbers position 2 of the block of transaction 4 as output 9" $
      outputOf fourBlocks 4 2 `shouldBe` Right 9
    it "numbers position 4 of the block of transaction 3, the last of the second block, as output 6" $
      outputOf fourBlocks 3 4 `shouldBe` Right 6
    it "has no output for transaction 7, where the chain has 7 transactions" $
      outputOf fourBlocks 7 0 `shouldBe` Left NoTransaction
    it "has no output at position 5 of the second block, which has 5 outputs" $
      outputOf fourBlocks 2 5 `shouldBe` Left NoOutput

  describe "chainOutputs" $
    it "is 11 for the four blocks" $
      chainOutputs fourBlocks `shouldBe` 11

  describe "wellFormed" $ do
    it "takes the four blocks" $
      wellFormed fourBlocks `shouldBe` True
    it "takes a block without an output" $
      wellFormed (ChainBlocks (VS.fromList [0, 1]) 2 (VS.fromList [0, 0, 3])) `shouldBe` True
    it "refuses a chain without a block" $
      wellFormed (ChainBlocks VS.empty 0 (VS.fromList [0])) `shouldBe` False
    it "refuses a block without a transaction" $
      wellFormed (ChainBlocks (VS.fromList [0, 1, 1, 6]) 7 (VS.fromList [0, 2, 7, 10, 11])) `shouldBe` False
    it "refuses a last block that starts at the count of the transactions" $
      wellFormed (ChainBlocks (VS.fromList [0, 1, 4, 7]) 7 (VS.fromList [0, 2, 7, 10, 11])) `shouldBe` False
    it "refuses first outputs that fall" $
      wellFormed (ChainBlocks (VS.fromList [0, 1, 4, 6]) 7 (VS.fromList [0, 2, 1, 10, 11])) `shouldBe` False
    it "refuses first outputs without the count of the chain at their end" $
      wellFormed (ChainBlocks (VS.fromList [0, 1, 4, 6]) 7 (VS.fromList [0, 2, 7, 10])) `shouldBe` False
    it "refuses blocks that do not start at transaction 0 and at output 0" $
      map wellFormed [ChainBlocks (VS.fromList [1, 2]) 3 (VS.fromList [0, 1, 2]), ChainBlocks (VS.fromList [0, 2]) 3 (VS.fromList [1, 1, 2])] `shouldBe` [False, False]

  describe "markFundings" (marksOfCases markFundings)
