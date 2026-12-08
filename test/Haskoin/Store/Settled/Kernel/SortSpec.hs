{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The sort kernel: on records written out in hex, against 'sortOn' on
-- generated records of many layouts, on the inputs that make simple sorts
-- slow, and on the arguments that it must refuse.
module Haskoin.Store.Settled.Kernel.SortSpec (spec) where

import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as Builder
import Data.ByteString.Lazy qualified as BL
import Data.List (sort, sortOn)
import Data.Bits (shiftR)
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.Kernel.Sort
import System.Timeout (timeout)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, choose, elements, forAll, frequency, vectorOf, (===))

spec :: Spec
spec = do
  describe "sortRecords on records written out" $ do
    it "orders records of 12 bytes by their first 8 bytes" $
      sortRecords
        (Layout 12 0 8)
        (foldMap hex ["0300000000000000aaaaaaaa", "0100000000000000bbbbbbbb", "0200000000000000cccccccc"])
        `shouldBe` Right
          (foldMap hex ["0100000000000000bbbbbbbb", "0200000000000000cccccccc", "0300000000000000aaaaaaaa"])
    it "orders records with the same 8 first bytes by the big-endian number after them" $
      -- 0x00000100 = 256, 0x000000ff = 255, 0x01000000 = 16,777,216, 1
      sortRecords
        (Layout 12 0 12)
        ( foldMap
            hex
            [ "aaaaaaaaaaaaaaaa00000100",
              "aaaaaaaaaaaaaaaa000000ff",
              "aaaaaaaaaaaaaaaa01000000",
              "aaaaaaaaaaaaaaaa00000001"
            ]
        )
        `shouldBe` Right
          ( foldMap
              hex
              [ "aaaaaaaaaaaaaaaa00000001",
                "aaaaaaaaaaaaaaaa000000ff",
                "aaaaaaaaaaaaaaaa00000100",
                "aaaaaaaaaaaaaaaa01000000"
              ]
          )
    it "compares bytes as unsigned numbers, so 80 comes after 7f" $
      sortRecords (Layout 1 0 1) (hex "807fff00")
        `shouldBe` Right (hex "007f80ff")
    it "orders keys by the first byte where they differ" $
      sortRecords (Layout 3 0 3) (foldMap hex ["020000", "010203", "0101ff"])
        `shouldBe` Right (foldMap hex ["0101ff", "010203", "020000"])
    it "orders by a key in the middle of the record, whatever the bytes around it" $
      sortRecords (Layout 4 1 2) (foldMap hex ["000300ff", "ff010000", "77020077"])
        `shouldBe` Right (foldMap hex ["ff010000", "77020077", "000300ff"])
    it "orders records of 24 bytes by an address key of 12 bytes and the number after it" $
      -- the key is the 16 first bytes; the 8 last bytes are not in it
      sortRecords
        (Layout 24 0 16)
        ( foldMap
            hex
            [ "bbbbbbbbbbbbbbbbbbbbbbbb000000010000000000000001",
              "aaaaaaaaaaaaaaaaaaaaaaaa000000020000000000000002",
              "aaaaaaaaaaaaaaaaaaaaaaaa000000010000000000000003"
            ]
        )
        `shouldBe` Right
          ( foldMap
              hex
              [ "aaaaaaaaaaaaaaaaaaaaaaaa000000010000000000000003",
                "aaaaaaaaaaaaaaaaaaaaaaaa000000020000000000000002",
                "bbbbbbbbbbbbbbbbbbbbbbbb000000010000000000000001"
              ]
          )
    it "accepts a key of 64 bytes, the longest" $
      sortRecords (Layout 64 0 64) (hex (mconcat (replicate 64 "02") <> mconcat (replicate 64 "01")))
        `shouldBe` Right (hex (mconcat (replicate 64 "01") <> mconcat (replicate 64 "02")))
    it "leaves the records as they are for an empty key" $
      sortRecords (Layout 2 1 0) (hex "0302ff01")
        `shouldBe` Right (hex "0302ff01")
    it "gives no records for no records" $
      sortRecords (Layout 12 0 12) "" `shouldBe` Right ""
    -- a group of 32 records or fewer is sorted by insertion, a larger one
    -- by its bits
    it "puts 31, 32 and 33 reversed records in order, on either side of the sort by insertion" $
      forM_ [31, 32, 33] $ \n ->
        sortRecords (Layout 12 0 12) (numbered [n - 1, n - 2 .. 0]) `shouldBe` Right (numbered [0 .. n - 1])
    it "gives one record as it is" $
      sortRecords (Layout 12 0 12) (hex "ffeeddccbbaa998877665544")
        `shouldBe` Right (hex "ffeeddccbbaa998877665544")

  describe "sortRecords refuses" $ do
    it "25 bytes of records of 12 bytes" $
      sortRecords (Layout 12 0 12) (BS.replicate 25 0) `shouldBe` Left PartialRecord
    it "11 bytes of records of 12 bytes" $
      sortRecords (Layout 12 0 12) (BS.replicate 11 0) `shouldBe` Left PartialRecord
    it "a record size of 0" $
      sortRecords (Layout 0 0 0) "" `shouldBe` Left BadLayout
    it "a key that ends past the record" $
      sortRecords (Layout 12 8 5) (BS.replicate 24 0) `shouldBe` Left BadLayout
    it "a key that starts past the record" $
      sortRecords (Layout 12 13 0) (BS.replicate 24 0) `shouldBe` Left BadLayout
    it "a key at a negative offset" $
      sortRecords (Layout 12 (-1) 4) (BS.replicate 24 0) `shouldBe` Left BadLayout
    it "a key of 65 bytes, one more than the longest" $
      sortRecords (Layout 65 0 65) (BS.replicate 130 0) `shouldBe` Left BadLayout

  describe "sortRecords on generated records" $ do
    prop "puts the keys in the order that sortOn gives" $
      forAll generated $ \(layout, records) ->
        fmap (map (keyOf layout) . split layout) (sortRecords layout (BS.concat records))
          === Right (map (keyOf layout) (sortOn (keyOf layout) records))
    prop "keeps every record that went in, and no other" $
      forAll generated $ \(layout, records) ->
        fmap (sort . split layout) (sortRecords layout (BS.concat records))
          === Right (sort records)
    prop "gives the order of sortOn when the key is the whole record" $
      forAll generated $ \(layout, records) ->
        let whole = Layout layout.recordSize 0 (min maxKeySize layout.recordSize)
         in fmap (split whole) (sortRecords whole (BS.concat records))
              === Right (sortOn (keyOf whole) records)

  describe "sortRecords on 200,000 records of 12 bytes" $ do
    it "leaves equal records as they are" $
      sortRecords (Layout 12 0 12) (BS.replicate (200000 * 12) 0x5a)
        `shouldBe` Right (BS.replicate (200000 * 12) 0x5a)
    it "leaves sorted records as they are" $
      sortRecords (Layout 12 0 12) (numbered [0 .. 199999])
        `shouldBe` Right (numbered [0 .. 199999])
    it "puts reversed records in order" $
      sortRecords (Layout 12 0 12) (numbered [199999, 199998 .. 0])
        `shouldBe` Right (numbered [0 .. 199999])
    it "groups the records of 4 distinct keys, in the order of the keys" $
      sortRecords (Layout 12 0 12) (numbered (concat (replicate 50000 [3, 1, 0, 2])))
        `shouldBe` Right (numbered (concatMap (replicate 50000) [0, 1, 2, 3]))
    it "keeps every record when the keys are equal and the bytes after them differ" $
      -- every key is the 8 bytes 5a5a5a5a5a5a5a5a; the records, sorted
      -- whole, are those of the numbers 0 to 199,999 in order
      fmap (sort . split (Layout 12 0 8)) (sortRecords (Layout 12 0 8) (numbered [199999, 199998 .. 0]))
        `shouldBe` Right (split (Layout 12 0 8) (numbered [0 .. 199999]))

  describe "sortRecords on a bucket of funding records" $ do
    -- 300,000 records of 28 bytes, 8.4 MB, keyed by their first 20 bytes,
    -- which share their first 7 bits as in a bucket of step 4: the
    -- kernel passes in place over the whole array, then sorts its groups
    -- out of place in the spare of 4.2 MB
    it "gives the order of sort, as each record has a key of its own" $ do
      let records = fundingLike 300000
      fmap (split (Layout 28 0 20)) (sortRecords (Layout 28 0 20) (BS.concat records))
        `shouldBe` Right (sortOn (BS.take 20) records)

  describe "sortRecords is not quadratic" $ do
    -- A quadratic sort makes about 2 million squared steps: hours
    it "sorts 2 million records with equal keys in less than 10 seconds" $
      sortsWithinTenSeconds (Layout 12 0 12) (BS.replicate (2000000 * 12) 0x5a)
    it "sorts 2 million records with equal keys and different bytes after them in less than 10 seconds" $
      sortsWithinTenSeconds (Layout 12 0 8) (numbered [1999999, 1999998 .. 0])
    it "sorts 2 million reversed records in less than 10 seconds" $
      sortsWithinTenSeconds (Layout 12 0 12) (numbered [1999999, 1999998 .. 0])

-- | The records of these bytes, one after the other.
split :: Layout -> ByteString -> [ByteString]
split layout bytes
  | BS.null bytes = []
  | otherwise = record : split layout rest
  where
    (record, rest) = BS.splitAt layout.recordSize bytes

-- | The key of a record.
keyOf :: Layout -> ByteString -> ByteString
keyOf layout = BS.take layout.keySize . BS.drop layout.keyOffset

-- | Records of 12 bytes: the 8 bytes 5a5a5a5a5a5a5a5a, then each number
-- in 4 bytes, big-endian.
numbered :: [Word32] -> ByteString
numbered numbers =
  BL.toStrict . Builder.toLazyByteString $
    foldMap (\n -> Builder.word64BE 0x5a5a5a5a5a5a5a5a <> Builder.word32BE n) numbers

-- | Records of 28 bytes from a fixed sequence of numbers that look
-- random, whose first byte is 5a or 5b: their first 7 bits are the same.
-- The record at rank i holds i in 4 bytes at byte 12, after the 12 bytes
-- of an address key, so that no two keys of 20 bytes are equal; one
-- record in 8 has the address key of the record before it.
fundingLike :: Int -> [ByteString]
fundingLike count = zipWith3 record [0 ..] numbers (first : numbers)
  where
    first = 0x243f6a8885a308d3
    numbers = take count (iterate step first)
    step :: Word64 -> Word64
    step x = x * 6364136223846793005 + 1442695040888963407
    record :: Int -> Word64 -> Word64 -> ByteString
    record rank x previous =
      let key = if rank `mod` 8 == 7 then previous else x
       in BL.toStrict . Builder.toLazyByteString $
            Builder.word8 (0x5a + fromIntegral (key `shiftR` 63))
              <> Builder.word64BE key
              <> Builder.word16BE (fromIntegral (key `shiftR` 16))
              <> Builder.word8 0x11
              <> Builder.word32BE (fromIntegral rank)
              <> Builder.word64BE (step x)
              <> Builder.word32BE (fromIntegral (x `shiftR` 32))

-- | A layout of 1 to 40 bytes with a key anywhere in it, and up to 1,000
-- records. The bytes are spread, or of two values, or all the same, so
-- that keys are often equal, and the counts are often above 32, where the
-- kernel stops sorting by insertion.
generated :: Gen (Layout, [ByteString])
generated = do
  size <- choose (1, 40)
  offset <- choose (0, size)
  keySize <- choose (0, min maxKeySize (size - offset))
  count <- frequency [(1, choose (0, 40)), (3, choose (0, 1000))]
  values <- elements [[minBound .. maxBound], [0, 0xff], [0x5a]]
  records <- vectorOf count (BS.pack <$> vectorOf size (elements values))
  pure (Layout size offset keySize, records)

-- | Whether the sort of the records, built before the clock starts, ends
-- within 10 seconds with this many bytes.
sortsWithinTenSeconds :: Layout -> ByteString -> Expectation
sortsWithinTenSeconds layout records = do
  size <- evaluate (BS.length records)
  (fmap . fmap . fmap) BS.length (timeout 10000000 (evaluate (sortRecords layout records)))
    `shouldReturn` Just (Right size)

-- | The longest key, in bytes: @HASKOIN_STORE_SORT_MAX_KEY@ of the C
-- header.
maxKeySize :: Int
maxKeySize = 64
