-- | The bits of the unspent outputs of a range, from its part of the
-- file of spenders.
--
-- The range of most cases has the 18 outputs from number 3 to number
-- 20. Outputs 8 to 15 are byte 1 of the bits, which no other range
-- shares. Outputs 3 to 7 are in byte 0 with outputs 0 to 2 of the range
-- before, and outputs 16 to 20 in byte 2 with outputs 21 to 23 of the
-- range after.
module Haskoin.Store.Settled.Build.UnspentBitsSpec (spec) where

import Data.Word (Word8)
import Foreign.Marshal.Array (peekArray, withArray)
import Haskoin.Store.Settled.Build.SpendJoinRules (unspent)
import Haskoin.Store.Settled.Build.UnspentBits
import Haskoin.Store.Settled.Files.Spenders (Spender (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "wholeBytes" $ do
    it "gives bytes 0 and 1 to the outputs 0 to 15" $
      wholeBytes 0 16 `shouldBe` (0, 2)
    it "gives byte 1 alone to the outputs 3 to 20: bytes 0 and 2 have outputs of other ranges" $
      wholeBytes 3 21 `shouldBe` (1, 2)
    it "gives no byte to the outputs 3 to 6, which are a part of byte 0" $
      -- The first whole byte would be 1, and the end is byte 0
      wholeBytes 3 7 `shouldBe` (1, 0)
    it "gives no byte to the outputs 6 to 9, which are parts of bytes 0 and 1" $
      wholeBytes 6 10 `shouldBe` (1, 1)

  describe "packUnspent" $ do
    it
      "writes the byte of outputs 8 to 15 from their spenders, and no other byte: outputs 8, 10 and 15 have \
      \none, which is 85"
      $
      -- 85 = 10000101: bits 0, 2 and 7
      packed 3 (part [8, 10, 15]) [0, 0, 0] `shouldReturn` (3, [0x00, 0x85, 0x00])
    it "writes its byte whole, also the bits that were set" $
      packed 3 (part [8]) [0xff, 0xff, 0xff] `shouldReturn` (1, [0xff, 0x01, 0xff])
    it "writes nothing for the outputs 3 to 6, which have no byte of their own" $
      packed 3 (replicate 4 none) [0, 0] `shouldReturn` (0, [0, 0])

  describe "markUnspent" $ do
    it "sets the bits of the outputs with no spender that share a byte with another range: outputs 3, 7, 16 and 20" $
      -- Byte 0: bits 3 and 7 = 88. Byte 2: bits 0 and 4 = 11.
      marked 3 (part [3, 7, 8, 10, 16, 20]) [0, 0, 0] `shouldReturn` (4, [0x88, 0x00, 0x11])
    it "leaves the bits that the ranges before and after have set: outputs 0 and 23" $
      -- Byte 0: bits 0, 3 and 7 = 89. Byte 2: bits 0 and 7 = 81.
      marked 3 (part [3, 7, 16]) [0x01, 0x00, 0x80] `shouldReturn` (3, [0x89, 0x00, 0x81])
    it "sets every bit of a range that has no byte of its own: outputs 3 to 6, of which 4 has a spender" $
      -- Bits 3, 5 and 6 = 68
      marked 3 [none, spent, none, none] [0, 0] `shouldReturn` (3, [0x68, 0])

  describe "packUnspent and markUnspent" $
    it "set together one bit for each output of a range that has no spender, and count them: 6 of 18" $
      withArray
        (part [3, 7, 8, 10, 16, 20])
        ( \spenders ->
            withArray
              [0, 0, 0 :: Word8]
              ( \bits ->
                  (,,)
                    <$> packUnspent spenders 3 18 bits
                    <*> markUnspent spenders 3 18 bits
                    <*> peekArray 3 bits
              )
        )
        -- Byte 1: bits 0 and 2 = 05
        `shouldReturn` (2, 4, [0x88, 0x05, 0x11])
  where
    none = unspent
    -- an output that input 1 of transaction 7 spends
    spent = Spender 7 1
    -- The part of the outputs 3 to 20, where these outputs have no
    -- spender and each other one has transaction 7
    part free = [if output `elem` free then none else spent | output <- [3 .. 20 :: Int]]
    packed, marked :: Int -> [Spender] -> [Word8] -> IO (Int, [Word8])
    packed = with packUnspent
    marked = with markUnspent
    with set first spenders bytes =
      withArray spenders $ \memory -> withArray bytes $ \bits ->
        (,) <$> set memory first (length spenders) bits <*> peekArray (length bytes) bits
