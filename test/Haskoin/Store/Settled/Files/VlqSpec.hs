{-# LANGUAGE OverloadedStrings #-}

-- | The numbers of variable length of the address file: numbers written
-- out in hex, the forms that are refused, and generated numbers written
-- and read back.
module Haskoin.Store.Settled.Files.VlqSpec (spec) where

import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.Serialize.Get (runGet)
import Data.Word (Word64)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr, minusPtr)
import Haskoin.Store.Settled.Files.Vlq
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, chooseInt, forAll, ioProperty, (===))

spec :: Spec
spec = do
  describe "putVlq" $ do
    it "writes 0 as one byte 00" $
      written 0 `shouldBe` hex "00"
    it "writes 127, the largest number of 7 bits, as 7f" $
      written 127 `shouldBe` hex "7f"
    it "writes 128 as 8100: the group 1 with the high bit set, then the group 0" $
      written 128 `shouldBe` hex "8100"
    it "writes 300 as 822c" $
      -- 300 = 2 × 128 + 44, and 44 is 0x2c
      written 300 `shouldBe` hex "822c"
    it "writes 16,383, the largest number of 14 bits, as ff7f" $
      written 16383 `shouldBe` hex "ff7f"
    it "writes 16,384 as 818000" $
      written 16384 `shouldBe` hex "818000"
    it "writes the largest number of 64 bits in 10 bytes" $
      -- 64 bits are one bit, then 9 groups of 7 bits
      written maxBound `shouldBe` hex "81ffffffffffffffff7f"

  describe "pokeVlq" $ do
    it "writes 300 as 822c at the place, and gives the place after its 2 bytes" $
      poked 300 `shouldReturn` hex "822c"
    it "writes 0 as one byte" $
      poked 0 `shouldReturn` hex "00"
    it "writes the largest number of 64 bits in 10 bytes" $
      poked maxBound `shouldReturn` hex "81ffffffffffffffff7f"
    prop "writes the bytes that putVlq writes" $
      forAll arbitrary $ \n -> ioProperty ((=== written n) <$> poked n)

  describe "vlqSize" $ do
    it "counts 1 byte up to 127, 2 up to 16,383, 3 up to 2,097,151, then 4" $
      map vlqSize [0, 127, 128, 16383, 16384, 2097151, 2097152] `shouldBe` [1, 1, 2, 2, 3, 3, 4]
    it "counts 10 bytes for the largest number of 64 bits" $
      vlqSize maxBound `shouldBe` 10

  describe "getVlq" $ do
    it "reads 822c as 300" $
      runGet getVlq (hex "822c") `shouldBe` Right 300
    it "reads 81ffffffffffffffff7f as the largest number of 64 bits" $
      runGet getVlq (hex "81ffffffffffffffff7f") `shouldBe` Right maxBound
    it "reads one number and leaves the bytes after it" $
      runGet ((,) <$> getVlq <*> getVlq) (hex "81007f") `shouldBe` Right (128, 127)
    it "refuses 8001, which is 1 with a group of zeros before it" $
      runGet getVlq (hex "8001") `shouldSatisfy` isLeft
    it "refuses a number of 65 bits" $
      -- The first group is 2, where the largest number of 64 bits has 1
      runGet getVlq (hex "82ffffffffffffffff7f") `shouldSatisfy` isLeft
    it "refuses bytes that end inside a number" $
      runGet getVlq (hex "8180") `shouldSatisfy` isLeft

  describe "a number written and read back" $
    prop "is the same number, in as many bytes as vlqSize says" $
      -- Numbers of every length: a number of 64 bits, less its last bits
      forAll ((,) <$> arbitrary <*> chooseInt (0, 63)) $ \(bits, cut) ->
        let n = (bits :: Word64) `shiftR` cut
         in (runGet getVlq (written n), vlqSize n) === (Right n, BS.length (written n))

-- | The bytes of a number.
written :: Word64 -> ByteString
written = BL.toStrict . toLazyByteString . putVlq

-- | The bytes that 'pokeVlq' writes for a number: from the place that
-- it is given to the place that it gives.
poked :: Word64 -> IO ByteString
poked n = allocaBytes 16 $ \at -> do
  end <- pokeVlq at n
  BS.packCStringLen (castPtr at, end `minusPtr` at)
