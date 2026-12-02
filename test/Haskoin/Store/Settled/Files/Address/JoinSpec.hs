{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The join of the record of an address in the base file and its record
-- in the recent file: on the two records written out by hand, and on
-- small lists.
module Haskoin.Store.Settled.Files.Address.JoinSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Store.Settled.Files.Address.Cases
import Haskoin.Store.Settled.Files.Address.Join
import Haskoin.Store.Settled.Files.Address.Lookup (Page (..), newest)
import Haskoin.Store.Settled.Files.Address.Record
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec

spec :: Spec
spec = do
  describe "joinTotals" $ do
    it "adds the transactions and what was received, and takes the spent output from the count and from the balance" $
      -- 3 + 1 transactions, 2 - 1 unspent outputs, 75,000 - 5,000
      (joinTotals . Just <$> baseStart <*> recentStart)
        `shouldBe` Right (Right (Just (Totals {txCount = 4, unspentCount = 1, balance = 70000, received = 100000})))
    it "gives the totals of the base record to an address without a recent record" $
      (\base -> joinTotals (Just base) Nothing) <$> baseStart
        `shouldBe` Right (Right (Just (Totals {txCount = 3, unspentCount = 2, balance = 75000, received = 100000})))
    it "gives the totals of the recent record to an address that the base does not have" $
      -- The record of 23 bytes, as a recent file has it for an address
      -- that is new since the base was written
      joinTotals Nothing . Just <$> (decodeStart Recent =<< encodeRecord Recent spentOnce)
        `shouldBe` Right (Right (Just (Totals {txCount = 2, unspentCount = 0, balance = 0, received = 150000})))
    it "gives no totals to an address that neither file has" $
      joinTotals Nothing Nothing `shouldBe` Right Nothing
    it "refuses a recent record that spends an output when the base has no record" $
      (joinTotals Nothing <$> recentStart) `shouldSatisfy` either (const False) isLeft
    it "refuses a recent record that spends a larger amount than the balance of the base record" $
      -- The record of 23 bytes has no balance
      (joinTotals . Just <$> decodeStart Base spentOnceBytes <*> recentStart) `shouldSatisfy` either (const False) isLeft

  describe "withoutSpent" $ do
    it "takes the spent output out of the unspent outputs of the base" $
      withoutSpent [Output 900 0 5000] [Output 1000 3 70000, Output 900 0 5000] `shouldBe` Right [Output 1000 3 70000]
    it "takes out several outputs, of one transaction and of another" $
      withoutSpent [Output 20 2 400, Output 10 1 100] [Output 20 0 300, Output 20 2 400, Output 10 1 100, Output 10 4 200]
        `shouldBe` Right [Output 20 0 300, Output 10 4 200]
    it "leaves the list as it is when nothing is spent" $
      withoutSpent [] [Output 1000 3 70000] `shouldBe` Right [Output 1000 3 70000]
    it "refuses a spent output that the base does not have" $
      withoutSpent [Output 950 0 5000] [Output 1000 3 70000, Output 900 0 5000] `shouldSatisfy` isLeft
    it "refuses a spent output with another amount than the base has" $
      withoutSpent [Output 900 0 5001] [Output 1000 3 70000, Output 900 0 5000] `shouldSatisfy` isLeft

  describe "newestOfBoth" $ do
    it "takes a page from the recent part alone, and does not read the base, when the recent part fills it" $
      paged (newest 2) `shouldReturn` ([9, 8], 0)
    it "does not read the base when the recent part has exactly as many entries as the page" $
      paged (newest 3) `shouldReturn` ([9, 8, 7], 0)
    it "goes on with the base when the recent part does not fill the page" $
      paged (newest 5) `shouldReturn` ([9, 8, 7, 5, 4], 1)
    it "leaves out entries of the recent part, then takes from both" $
      paged (Page Nothing 2 3) `shouldReturn` ([7, 5, 4], 1)
    it "leaves out all the recent part and some of the base" $
      -- 4 to leave out: the three recent entries and one of the base
      paged (Page Nothing 4 2) `shouldReturn` ([4, 3], 1)
    it "starts in the base for a start below the recent part" $
      paged (Page (Just 4) 1 2) `shouldReturn` ([3, 2], 1)
    it "gives everything for the largest limit" $
      paged (Page Nothing 0 maxBound) `shouldReturn` ([9, 8, 7, 5, 4, 3, 2, 1], 1)

  describe "joinData" $ do
    it "puts the recent history before the base history, and keeps the base outputs that are not spent" $
      joinData twoUnspent recentSpend `shouldBe` Right joined
    it "gives a record that is written as the 46 bytes of a base record" $
      (encodeRecord Base =<< joinData twoUnspent recentSpend) `shouldBe` Right joinedBytes
    it "puts the unspent outputs of the recent record first" $
      fmap (\address -> address.unspent) (joinData twoUnspent (recentWith [2000] [Output 2000 1 300] []))
        `shouldBe` Right (VU.fromList [Output 2000 1 300, Output 1000 3 70000, Output 900 0 5000])
    it "adds what the recent blocks paid to the total received" $
      fmap (\address -> address.received) (joinData twoUnspent (recentWith [2000] [Output 2000 1 300] []))
        `shouldBe` Right 100300
    it "refuses two records of two addresses" $
      joinData spentOnce recentSpend `shouldSatisfy` isLeft
    it "refuses a recent history that is not above the base history" $
      joinData twoUnspent (recentWith [1000] [] []) `shouldSatisfy` isLeft
    it "refuses a recent record that spends an output that the base record does not have" $
      joinData twoUnspent (recentWith [2000] [] [Output 5 9 25000]) `shouldSatisfy` isLeft

  describe "joinPart" $ do
    it "gives one record to an address of both files, and passes on the record of an address that only the base has" $
      joinPart (const 0) (twoUnspentBytes <> spentOnceBytes) recentSpendBytes `shouldBe` Right (joinedBytes <> spentOnceBytes)
    it "writes as a base record the recent record of a new address, at its place in the order of the keys" $
      joinPart (const 0) spentOnceBytes newAddressRecent `shouldBe` Right (newAddressBase <> spentOnceBytes)
    it "writes the recent records that are after the last record of the base" $
      -- The record of 23 bytes as a recent file has it: one more byte 00
      -- for the count of spent outputs, so 11 bytes follow the size
      joinPart (const 0) twoUnspentBytes (foldMap hex ["aabbccddeeff001122334455", "0b", "02" <> "00", "899370", "00", "0000012c" <> "64"])
        `shouldBe` Right (twoUnspentBytes <> spentOnceBytes)
    it "gives the records of the base as they are when the recent file has none" $
      joinPart (const 0) (twoUnspentBytes <> spentOnceBytes) "" `shouldBe` Right (twoUnspentBytes <> spentOnceBytes)
    it "starts the search of a key where the function says, and copies the base records before it" $
      -- The record of 60 bytes of twoUnspent is first: a search that
      -- starts at its end finds the place of key 0b0b..., before aabb...
      joinPart (const 60) (twoUnspentBytes <> spentOnceBytes) (otherKey <> BS.drop 12 newAddressRecent)
        `shouldBe` Right (twoUnspentBytes <> otherKey <> BS.drop 12 newAddressBase <> spentOnceBytes)
    it "refuses a recent record that spends an output of an address that the base does not have" $
      joinPart (const 0) spentOnceBytes recentSpendBytes `shouldSatisfy` isLeft
    it "refuses a recent record that spends an output that its base record does not have" $
      -- The base record of the same address, after the join: the output
      -- of transaction 900 is no longer in it
      joinPart (const 0) (joinedBytes <> spentOnceBytes) recentSpendBytes `shouldSatisfy` isLeft
    it "refuses recent records whose keys do not rise" $
      joinPart (const 0) spentOnceBytes (newAddressRecent <> newAddressRecent) `shouldSatisfy` isLeft
    it "refuses a recent record that the part cuts short" $
      joinPart (const 0) spentOnceBytes (BS.take 20 newAddressRecent) `shouldSatisfy` isLeft
  where
    -- An address that the blocks after the base paid 5,000 satoshis in
    -- transaction 2,000 = 0x7d0, and that transaction 2,001 spent: its
    -- record in the recent file, with a count of 0 spent outputs of the
    -- base, and its record in a base file, which is one byte shorter
    newAddressRecent = foldMap hex ["0102030405060708090a0b0c", "0a", "02" <> "00", "a708", "00", "000007d1" <> "01"]
    newAddressBase = foldMap hex ["0102030405060708090a0b0c", "09", "02" <> "00", "a708", "000007d1" <> "01"]
    -- A key between those of twoUnspent and spentOnce
    otherKey = hex "0b0b0b0b0b0b0b0b0b0b0b0b"
    baseStart = decodeStart Base twoUnspentBytes
    recentStart = Just <$> decodeStart Recent recentSpendBytes
    -- A record of the recent file for the address of 'twoUnspent': its
    -- history, its unspent outputs, which pay 300 satoshis, and the
    -- outputs of the base that it spends
    recentWith history unspent spent =
      AddressData {key = "0102030405060708090a0b0c", received = 300 * fromIntegral (length unspent), history = VU.fromList history, unspent = VU.fromList unspent, spent = VU.fromList spent}
    -- A page of a list whose recent part is 9, 8, 7 and whose base part
    -- is 5 to 1, and how many times the base part was read
    paged :: Page -> IO ([Word32], Int)
    paged page = do
      baseReads <- newIORef (0 :: Int)
      let part numbers p = take p.limit (drop p.skip (filter (\n -> maybe True (n <=) p.from) numbers))
      entries <- newestOfBoth (pure . part [9, 8, 7]) (\p -> modifyIORef' baseReads (+ 1) >> pure (part [5, 4, 3, 2, 1] p)) page
      (,) entries <$> readIORef baseReads
