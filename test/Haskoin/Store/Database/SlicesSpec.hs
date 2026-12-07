{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The stored blocks read in part, held to the full decoder on random
-- values: a block whose transactions are decoded when used.
module Haskoin.Store.Database.SlicesSpec (spec) where

import Data.ByteString qualified as B
import Data.Serialize (encode)
import Haskoin.Store.Data
import Haskoin.Store.Database.Slices (blockData)
import Haskoin.Util.Arbitrary
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck

spec :: Spec
spec = do
  modifyMaxSuccess (const 500) $ describe "stored blocks read in part" $ do
    it "read a block as the full decoder does" $
      forAll arbitraryBlockData $
        \b -> blockData (encode b) `shouldBe` Right b
    it "refuse a block that has fewer bytes than its count of transactions" $
      forAll arbitraryBlockData $ \b ->
        let bytes = encode b
            cut = B.take (B.length bytes - 25) bytes
         in not (null b.txs) ==> either (const True) (const False) (blockData cut)

arbitraryBlockData :: Gen BlockData
arbitraryBlockData =
  BlockData
    <$> arbitrary
    <*> arbitrary
    <*> oneof [choose (0, 2 ^ (31 :: Int)), choose (2 ^ (31 :: Int), 2 ^ (100 :: Int))]
    <*> arbitraryBlockHeader
    <*> arbitrary
    <*> arbitrary
    <*> oneof [listOf arbitraryTxHash, vectorOf 300 arbitraryTxHash]
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
