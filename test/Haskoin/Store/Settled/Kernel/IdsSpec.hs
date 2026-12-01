{-# LANGUAGE OverloadedStrings #-}

-- | The id kernel: the counts of the starts of ids by bucket, and the
-- records that it writes for a window of buckets, on starts written out
-- in hex.
module Haskoin.Store.Settled.Kernel.IdsSpec (spec) where

import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Text (Text)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr, nullPtr)
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.Kernel.Ids
import Test.Hspec

spec :: Spec
spec = do
  describe "countsOf" $ do
    it "counts in each of 4 buckets the starts whose first 2 bits are its rank" $
      -- First bytes 00 and 3f are bucket 0, 40 and 41 bucket 1, ff bucket 3
      countsOf 4 (starts ["00ffffffffffffff", "4000000000000000", "3fffffffffffffff", "41", "ff"]) `shouldBe` Right [2, 2, 0, 1]
    it "puts a start in the bucket of its first 4 bytes times the count of buckets, divided by 2^32" $
      -- 0x55555555 × 3 = 0xffffffff is below 2^32: bucket 0. 0x55555556 ×
      -- 3 = 0x100000002: bucket 1. 0xaaaaaaab × 3 = 0x200000001: bucket 2
      countsOf 3 (starts ["55555555ffffffff", "5555555600000000", "aaaaaaaaffffffff", "aaaaaaab00000000"]) `shouldBe` Right [1, 2, 1]
    it "refuses 0 buckets" $
      countsOf 0 (starts ["00"]) `shouldBe` Left BadLayout
    it "gives 0 for each bucket of no start" $
      countsOf 2 "" `shouldBe` Right [0, 0]

  describe "countStarts" $
    it "adds to the counts that are there" $ do
      counts <- VS.thaw (VS.fromList [5, 7])
      _ <- unsafeUseAsCStringLen (starts ["80", "00", "ff"]) $ \(bytes, size) -> countStarts (castPtr bytes) (size `div` 8) counts
      VS.toList <$> VS.freeze counts `shouldReturn` [6, 9]

  describe "spreadOf" $ do
    it "writes for each start of a bucket of the window its 8 bytes, then its number, most significant byte first" $
      -- Numbers 258, 259 and 260: 0x102, 0x103 and 0x104
      spreadOf (Window 4 0 4) 258 (starts ["4000000000000001", "0000000000000002", "c0000000000000ff"])
        `shouldBe` Right [hex "000000000000000200000103", hex "400000000000000100000102", "", hex "c0000000000000ff00000104"]
    it "writes nothing for the starts outside the window" $
      spreadOf (Window 4 1 3) 0 (starts ["4000000000000001", "0000000000000002", "8000000000000003", "c000000000000004"])
        `shouldBe` Right [hex "400000000000000100000000", hex "800000000000000300000002"]
    it "keeps the order of the starts in a bucket" $
      spreadOf (Window 1 0 1) 7 (starts ["ff", "00", "ff"])
        `shouldBe` Right [hex "ff0000000000000000000007" <> hex "000000000000000000000008" <> hex "ff0000000000000000000009"]
    it "gives the last number, 2^32 - 1, to a start" $
      spreadOf (Window 1 0 1) 4294967295 (starts ["01"]) `shouldBe` Right [hex "0100000000000000ffffffff"]
    it "refuses starts whose numbers pass 2^32 - 1" $
      spreadOf (Window 1 0 1) 4294967295 (starts ["01", "02"]) `shouldBe` Left BadLayout
    it "refuses a window that ends past the buckets" $
      spreadOf (Window 2 1 3) 0 (starts ["01"]) `shouldBe` Left BadLayout
    it "refuses a window that ends before it starts" $
      spreadOf (Window 4 2 1) 0 (starts ["01"]) `shouldBe` Left BadLayout

  describe "spreadStarts" $ do
    it "stops at the first start whose bucket has no room left, with the records before it written" $
      -- One bucket with room for 2 records, and 3 starts
      allocaBytes 24 $ \records -> do
        cursors <- VS.thaw (VS.fromList [0])
        result <- unsafeUseAsCStringLen (starts ["01", "02", "03"]) $ \(bytes, size) ->
          spreadStarts (Window 1 0 1) (castPtr bytes) (size `div` 8) 0 records cursors (VS.fromList [2])
        result `shouldBe` Left (Full 2)
        written <- BS.packCStringLen (castPtr records, 24)
        written `shouldBe` hex "010000000000000000000000" <> hex "020000000000000000000001"
    it "writes each record at the cursor of its bucket, and moves the cursor" $
      -- Bucket 0 writes from record 2, bucket 1 from record 0
      allocaBytes 36 $ \records -> do
        cursors <- VS.thaw (VS.fromList [2, 0])
        result <- unsafeUseAsCStringLen (starts ["01", "81"]) $ \(bytes, size) ->
          spreadStarts (Window 2 0 2) (castPtr bytes) (size `div` 8) 5 records cursors (VS.fromList [3, 1])
        result `shouldBe` Right ()
        VS.toList <$> VS.freeze cursors `shouldReturn` [3, 1]
        first <- BS.packCStringLen (castPtr records, 12)
        third <- BS.drop 24 <$> BS.packCStringLen (castPtr records, 36)
        (first, third) `shouldBe` (hex "810000000000000000000006", hex "010000000000000000000005")
    it "refuses cursors that are not one for each bucket of the window" $ do
      cursors <- VSM.replicate 1 0
      result <- spreadStarts (Window 4 0 2) nullPtr 0 0 nullPtr cursors (VS.fromList [0])
      result `shouldBe` Left BadLayout

-- | Starts of 8 bytes from their hex, each padded with zeros at its end.
starts :: [Text] -> BS.ByteString
starts = BS.concat . map (\text -> let bytes = hex text in bytes <> BS.replicate (8 - BS.length bytes) 0)
