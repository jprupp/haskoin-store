{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The row of a block without its ids, held to the block that it comes
-- from: what is written reads back, and the head with the ids of its
-- transactions is the block.
module Haskoin.Store.BlockHeadSpec (spec) where

import Data.Bytewise (decode, encode)
import Haskoin (Net (..), Satoshi (..))
import Haskoin.Store.BlockHead (BlockHead (..), headOf, withTxIds)
import Haskoin.Store.Data
import Haskoin.Util.Arbitrary
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "the row of a block" $ do
  it "reads back, with its number and its slot, and is the block with its ids" $
    forAll arbitraryBlockData $ \b -> do
      let h = headOf 7 11 b
      decode (encode h) `shouldBe` Right h
      (h.first, h.slot, h.count) `shouldBe` (7, 11, length b.txs)
      withTxIds h b.txs `shouldBe` b

arbitraryBlockData :: Gen (BlockData 'BtcRegTest)
arbitraryBlockData =
  BlockData
    <$> arbitrary
    <*> arbitrary
    <*> oneof [choose (0, 2 ^ (31 :: Int)), choose (2 ^ (31 :: Int), 2 ^ (100 :: Int))]
    <*> arbitraryBlockHeader
    <*> arbitrary
    <*> arbitrary
    <*> oneof [listOf arbitraryTxHash, vectorOf 300 arbitraryTxHash]
    <*> (Satoshi <$> arbitrary)
    <*> (Satoshi <$> arbitrary)
    <*> (Satoshi <$> arbitrary)
