{-# LANGUAGE OverloadedStrings #-}

-- | The file of transactions: records written out in hex, the place of a
-- record, the one read of a lookup, and generated records.
module Haskoin.Store.Settled.Files.TxsSpec (spec) where

import Data.Either (isLeft)
import Haskoin.Store.Settled.CountedFile (countedFile)
import Haskoin.Store.Settled.Files.Txs
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.Scan.BuildRecord (TxPlace (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, forAll, (===))

spec :: Spec
spec = do
  describe "encodeTxPlace" $ do
    it "writes the offset, then the position of the first output, least significant byte first" $
      encodeTxPlace (TxPlace 0x01020304 0x0a0b0c0d) `shouldBe` hex "040302010d0c0b0a"
    it "writes a coinbase, at offset 81 of its block with the first output of the block" $
      -- 81 = 0x51: the header of 80 bytes and the count of transactions
      encodeTxPlace (TxPlace 81 0) `shouldBe` hex "5100000000000000"

  describe "decodeTxPlace" $ do
    it "reads the two numbers of a record" $
      decodeTxPlace (hex "040302010d0c0b0a") `shouldBe` Right (TxPlace 0x01020304 0x0a0b0c0d)
    it "refuses 7 bytes" $
      decodeTxPlace (hex "04030201000000") `shouldSatisfy` isLeft
    prop "reads back what encodeTxPlace wrote" $
      forAll ((,) <$> arbitrary <*> arbitrary) $ \(offset, firstOutput) ->
        decodeTxPlace (encodeTxPlace (TxPlace offset firstOutput)) === Right (TxPlace offset firstOutput)

  describe "txPlaceOffset" $ do
    it "puts the record of transaction 3 at byte 24" $
      txPlaceOffset 3 `shouldBe` 24
    it "puts the record of transaction 1,490,000,000 past the 4 GB that 4 bytes count" $
      txPlaceOffset 1490000000 `shouldBe` 11920000000

  describe "readTxPlace" $ do
    it "reads the record of a transaction with one read of its 8 bytes" $ do
      (file, asked) <- countedFile threeRecords
      readTxPlace file 3 2 `shouldReturn` Right (Just (TxPlace 600 7))
      asked `shouldReturn` [(16, 8)]
    it "has no record, and reads nothing, for a number at the count of settled transactions" $ do
      -- The file has three records, and the manifest counts two
      (file, asked) <- countedFile threeRecords
      readTxPlace file 2 2 `shouldReturn` Right Nothing
      asked `shouldReturn` []
    it "refuses a file that ends before the record of a settled transaction" $ do
      (file, _) <- countedFile threeRecords
      readTxPlace file 4 3 >>= (`shouldSatisfy` isLeft)

  describe "outputIndex" $ do
    it "is the position of the output in the block, less the position of the first output of the transaction" $
      outputIndex (TxPlace 600 7) 9 `shouldBe` Just 2
    it "is 0 for the first output of the transaction" $
      outputIndex (TxPlace 600 7) 7 `shouldBe` Just 0
    it "is nothing for a position before the outputs of the transaction" $
      outputIndex (TxPlace 600 7) 6 `shouldBe` Nothing
  where
    -- Transactions at offsets 81, 300 = 0x12c and 600 = 0x258 of a block,
    -- whose first outputs are outputs 0, 2 and 7 of the block
    threeRecords = foldMap hex ["5100000000000000", "2c01000002000000", "5802000007000000"]
