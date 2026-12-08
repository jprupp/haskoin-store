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
import Test.QuickCheck
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

spec :: Spec
spec = do
  describe "stored blocks read in part" $ do
    -- the edges: no transaction (the coinbase is read lazily), one, and
    -- many; work that the encoding of an integer writes small, up to 2^31
    -- - 1, and large, from 2^31
    it "read a block of 0, 1, 2 and 65,536 transactions, and of any work, as the full decoder does" $ do
      let base = unGen arbitraryBlockData (mkQCGen 7) 30
          hashes n = take n (unGen (infiniteListOf arbitraryTxHash) (mkQCGen 8) 30)
          cases =
            [ base {txs = hashes n, work = w}
              | n <- [0, 1, 2, 65536],
                w <- [0, 2 ^ (31 :: Int) - 1, 2 ^ (31 :: Int), 2 ^ (100 :: Int)]
            ]
      [b.work | b <- cases, blockData (encode b) /= Right b] `shouldBe` []
      [ length b.txs
        | b <- cases,
          not (null b.txs),
          let bytes = encode b,
          either (const False) (const True) (blockData (B.take (B.length bytes - 25) bytes))
        ]
        `shouldBe` []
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
