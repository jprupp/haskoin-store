{-# LANGUAGE OverloadedStrings #-}

-- | The file of spenders: records written out in hex, the spender that a
-- fold wrote before it completed, and the one read of a run of outputs.
module Haskoin.Store.Settled.Files.SpendersSpec (spec) where

import Data.Either (isLeft)
import Haskoin.Store.Settled.CountedFile (countedFile)
import Haskoin.Store.Settled.Files.Spenders
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, forAll, suchThat, (===))

spec :: Spec
spec = do
  describe "encodeSpender" $ do
    it "writes the number of the spender, least significant byte first" $
      encodeSpender (Just 0x01020304) `shouldBe` hex "04030201"
    it "writes ffffffff for an output that nothing spends" $
      encodeSpender Nothing `shouldBe` hex "ffffffff"

  describe "decodeSpender" $ do
    it "reads the number of a settled spender" $
      decodeSpender 10 (hex "09000000") `shouldBe` Right (Just 9)
    it "reads ffffffff as no spender" $
      decodeSpender 10 (hex "ffffffff") `shouldBe` Right Nothing
    it "reads a number at the count of settled transactions as no spender" $
      -- Transaction 10 is not settled when 10 transactions are: a fold
      -- that did not complete wrote it
      decodeSpender 10 (hex "0a000000") `shouldBe` Right Nothing
    it "refuses 3 bytes" $
      decodeSpender 10 (hex "090000") `shouldSatisfy` isLeft
    prop "reads back the spender that encodeSpender wrote, when it is settled" $
      forAll ((,) <$> arbitrary `suchThat` (> 0) <*> arbitrary) $ \(count, n) ->
        let spender = n `mod` count
         in decodeSpender count (encodeSpender (Just spender)) === Right (Just spender)

  describe "spenderOffset" $ do
    it "puts the record of output 3 at byte 12" $
      spenderOffset 3 `shouldBe` 12
    it "puts the record of output 4,040,000,000, which 4 bytes count, at byte 16,160,000,000" $
      spenderOffset 4040000000 `shouldBe` 16160000000

  describe "readSpenders" $ do
    it "reads the spenders of a run of outputs with one read" $ do
      -- Outputs 1 to 3 of the five: bytes 4 to 15
      (file, asked) <- countedFile fiveRecords
      readSpenders file 100 1 3 `shouldReturn` Right [Nothing, Just 7, Just 99]
      asked `shouldReturn` [(4, 12)]
    it "reads a spender that is not settled as no spender" $ do
      (file, _) <- countedFile fiveRecords
      readSpenders file 50 0 5 `shouldReturn` Right [Just 5, Nothing, Just 7, Nothing, Nothing]
    it "refuses a file that ends before the last output" $ do
      (file, _) <- countedFile fiveRecords
      readSpenders file 100 3 3 >>= (`shouldSatisfy` isLeft)
  where
    -- The spenders of five outputs: 5, none, 7, 99 = 0x63, none
    fiveRecords = foldMap hex ["05000000", "ffffffff", "07000000", "63000000", "ffffffff"]
