{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The builder of address records: the records of a bucket of the first
-- build, written out in hex, and the address record that each address
-- gets from them.
module Haskoin.Store.Settled.Files.Address.BuildSpec (spec) where

import Data.ByteString (ByteString)
import Data.Either (isLeft)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Store.Settled.Files.Address.Build
import Haskoin.Store.Settled.Files.Address.Cases
import Haskoin.Store.Settled.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Store.Settled.Files.Sorted (collect, keysEnd, storedKeys)
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec

spec :: Spec
spec = do
  describe "addressRecord" $ do
    it "gives the record of 23 bytes to an address that was paid once and spent once" $
      addressRecord allSpent spentOnceFunding spentOnceHistory `shouldBe` Right spentOnceBytes
    it "gives the same record when one transaction paid the same total with two outputs, and another spent both" $
      -- 100,000 + 50,000 = 150,000, and one history record for each of
      -- the two inputs of transaction 300
      addressRecord allSpent (fundingRecord keyA 200 1 100000 <> fundingRecord keyA 200 2 50000) (spentOnceHistory <> spentOnceHistory)
        `shouldBe` Right spentOnceBytes
    it "gives no unspent output and no balance to an address whose every output is spent" $
      fmap (\address -> (address.unspent, address.received)) (addressData allSpent threeFundings oneHistory)
        `shouldBe` Right (VU.empty, 100000)
    it "lists the outputs that pass the test as unspent, newest first, and sums every output as received" $
      -- The output of transaction 5 is spent, and the two others are not
      addressRecord (\tx _ -> tx /= 5) threeFundings oneHistory `shouldBe` Right twoUnspentBytes
    it "asks the test with the transaction number and the position of each output" $
      -- Only output 3 of the block of transaction 1,000 is unspent
      fmap (\address -> address.unspent) (addressData (\tx position -> (tx, position) == (1000, 3)) threeFundings oneHistory)
        `shouldBe` Right (VU.fromList [Output 1000 3 70000])
    it "has a transaction once in the history when it pays the address and spends from it" $
      -- Transaction 900 has a funding record and a history record
      fmap (\address -> address.history) (addressData allSpent threeFundings oneHistory)
        `shouldBe` Right (VU.fromList [1000, 900, 5])
    it "has a transaction once in the history when it pays the address with two outputs" $
      fmap (\address -> address.history) (addressData allSpent (fundingRecord keyA 7 0 10 <> fundingRecord keyA 7 4 20) "")
        `shouldBe` Right (VU.fromList [7])
    it "keeps the unspent outputs of one transaction by rising position, with the newest transaction first" $
      fmap (\address -> address.unspent) (addressData noneSpent (fundingRecord keyA 10 1 100 <> fundingRecord keyA 10 4 200 <> fundingRecord keyA 20 0 300 <> fundingRecord keyA 20 2 400) "")
        `shouldBe` Right (VU.fromList [Output 20 0 300, Output 20 2 400, Output 10 1 100, Output 10 4 200])
    it "refuses an address without a funding record" $
      addressRecord allSpent "" spentOnceHistory `shouldSatisfy` isLeft
    it "refuses a funding record of another address" $
      addressRecord allSpent (spentOnceFunding <> fundingRecord keyB 400 0 10) "" `shouldSatisfy` isLeft
    it "refuses a history record of another address" $
      addressRecord allSpent spentOnceFunding (historyRecord keyB 300) `shouldSatisfy` isLeft
    it "refuses funding records that are cut short" $
      addressRecord allSpent (spentOnceFunding <> hex "aabbccddeeff001122334455") "" `shouldSatisfy` isLeft
    it "refuses funding records that are not sorted by transaction" $
      addressRecord allSpent (fundingRecord keyA 20 0 300 <> fundingRecord keyA 10 1 100) "" `shouldSatisfy` isLeft

  describe "bucketRecords" $ do
    it "gives one record for each address of the bucket, in the order of the keys" $
      -- The first key has three funding records and one history record,
      -- and the second has one and two
      bucketRecords (\tx _ -> tx /= 5 && tx /= 200) (threeFundings <> spentOnceFunding) (oneHistory <> spentOnceHistory <> spentOnceHistory)
        `shouldBe` [Right twoUnspentBytes, Right spentOnceBytes]
    it "gives a record to an address without a history record" $
      bucketRecords allSpent spentOnceFunding "" `shouldBe` [Right spentOnceFundedOnly]
    it "gives no record for a bucket without a record" $
      bucketRecords allSpent "" "" `shouldBe` []
    it "ends with an error at a history record whose key has no funding record" $
      -- The key of the history record is between the two keys that have
      -- funding records
      map isLeft (bucketRecords allSpent (threeFundings <> spentOnceFunding) (historyRecord "020202020202020202020202" 7))
        `shouldBe` [False, True]
    it "ends with an error at a history record whose key is after the last funding record" $
      map isLeft (bucketRecords allSpent threeFundings (historyRecord keyB 7)) `shouldBe` [False, True]

  describe "addressStream" $
    it "gives the records as the bytes of the file, and the table with the first key at offset 0" $
      fmap (\(bytes, keys) -> (bytes, storedKeys keys, keysEnd keys)) (collect (addressStream [twoUnspentBytes, spentOnceBytes]))
        `shouldBe` Right (twoUnspentBytes <> spentOnceBytes, hex "0102030405060708090a0b0c000000000000", 83)
  where
    allSpent, noneSpent :: Word32 -> Word32 -> Bool
    allSpent _ _ = False
    noneSpent _ _ = True
    keyA = "aabbccddeeff001122334455"
    keyB = "bbbbbbbbbbbbbbbbbbbbbbbb"

-- | The record of the address of 'spentOnce' when nothing spent it yet,
-- and its output is counted as spent all the same: one transaction.
spentOnceFundedOnly :: ByteString
spentOnceFundedOnly = foldMap hex ["aabbccddeeff001122334455", "09", "01" <> "00", "899370", "000000c8"]
