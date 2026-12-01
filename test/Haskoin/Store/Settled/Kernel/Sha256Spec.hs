{-# LANGUAGE OverloadedStrings #-}

-- | The SHA-256 kernel against the digests of FIPS 180-4 and of Bitcoin,
-- with each implementation this processor runs. The digests that the
-- standard does not give come from coreutils' @sha256sum@.
module Haskoin.Store.Settled.Kernel.Sha256Spec (spec) where

import Control.Exception (IOException, try)
import Control.Monad (forM_)
import Crypto.Hash (SHA256 (..), digestFromByteString, hashWith)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.Text (Text)
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.Kernel.Sha256
import Haskoin.Util (encodeHex)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSize, prop)
import Test.QuickCheck ((===))

spec :: Spec
spec = do
  describe "implementations" $ do
    it "end with the portable implementation, which runs everywhere" $
      map show implementations `shouldEndWith` ["Portable"]
    it "start with the SHA instructions when the processor lists sha_ni" $ do
      cpuinfo <- try (readFile "/proc/cpuinfo") :: IO (Either IOException String)
      case cpuinfo of
        Right text
          | "sha_ni" `elem` words text ->
              map show implementations `shouldBe` ["ShaNi", "Portable"]
        _ -> pendingWith "this processor does not list sha_ni"

  describe "the fastest implementation" $ do
    it "hashes \"abc\"" $
      encodeHex (sha256 "abc")
        `shouldBe` "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    it "hashes the genesis block header to the genesis block hash" $
      encodeHex (doubleSha256 genesisHeader)
        `shouldBe` "6fe28c0ab6f1b372c1a6a246ae63f74f931e8365e15a089c68d6190000000000"
    it "hashes \"a\" and \"bc\" as \"abc\"" $
      encodeHex (sha256Pieces ["a", "bc"])
        `shouldBe` "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    it "hashes the genesis block header in three pieces to the genesis block hash" $
      encodeHex (doubleSha256Pieces (inThreePieces genesisHeader))
        `shouldBe` "6fe28c0ab6f1b372c1a6a246ae63f74f931e8365e15a089c68d6190000000000"

  forM_ implementations $ \impl -> describe (show impl) $ do
    describe "sha256With" $ do
      it "hashes the empty message" $
        encodeHex (sha256With impl "")
          `shouldBe` "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      it "hashes \"abc\"" $
        encodeHex (sha256With impl "abc")
          `shouldBe` "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      it "hashes the 448-bit message of the standard" $
        encodeHex (sha256With impl "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
          `shouldBe` "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
      it "hashes a million times \"a\"" $
        encodeHex (sha256With impl (C.replicate 1000000 'a'))
          `shouldBe` "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
      forM_ paddingCases $ \(size, why, digest) ->
        it ("hashes " <> show size <> " times \"a\", " <> why) $
          encodeHex (sha256With impl (C.replicate size 'a')) `shouldBe` digest
      modifyMaxSize (const 300) $
        prop "agrees with crypton on any message" $ \bytes ->
          let message = BS.pack bytes
           in digestFromByteString (sha256With impl message)
                === Just (hashWith SHA256 message)

    describe "doubleSha256With" $ do
      it "hashes the empty message twice" $
        encodeHex (doubleSha256With impl "")
          `shouldBe` "5df6e0e2761359d30a8275058e299fcc0381534545f55cf43e41983f5d4c9456"
      it "hashes \"abc\" twice" $
        encodeHex (doubleSha256With impl "abc")
          `shouldBe` "4f8b42c22dd3729b519ba6f68d2da7cc5b2d606d05daed5ad5128cc03e6c6358"
      it "hashes the genesis block header to the genesis block hash" $
        encodeHex (doubleSha256With impl genesisHeader)
          `shouldBe` "6fe28c0ab6f1b372c1a6a246ae63f74f931e8365e15a089c68d6190000000000"

    describe "sha256PiecesWith" $ do
      it "hashes no piece as the empty message" $
        encodeHex (sha256PiecesWith impl [])
          `shouldBe` "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      it "hashes \"a\" and \"bc\" as \"abc\"" $
        encodeHex (sha256PiecesWith impl ["a", "bc"])
          `shouldBe` "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      it "hashes pieces that cross a block, with an empty one, as their concatenation" $
        -- 1 + 62 + 0 + 2 + 55 = 120 times "a": the third piece ends the
        -- first block at byte 64, one byte into it
        encodeHex (sha256PiecesWith impl (map (`C.replicate` 'a') [1, 62, 0, 2, 55]))
          `shouldBe` "2f3d335432c70b580af0e8e1b3674a7c020d683aa5f73aaaedfdc55af904c21c"
      it "hashes a thousand pieces of a thousand times \"a\" as a million times \"a\"" $
        encodeHex (sha256PiecesWith impl (replicate 1000 (C.replicate 1000 'a')))
          `shouldBe` "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"

    describe "doubleSha256PiecesWith" $
      it "hashes the genesis block header in three pieces to the genesis block hash" $
        encodeHex (doubleSha256PiecesWith impl (inThreePieces genesisHeader))
          `shouldBe` "6fe28c0ab6f1b372c1a6a246ae63f74f931e8365e15a089c68d6190000000000"

-- | The lengths around the edges of the padding, which takes the byte 0x80
-- and 8 bytes of length after the message, with the SHA-256 of that many
-- times "a", from @sha256sum@.
paddingCases :: [(Int, String, Text)]
paddingCases =
  [ (55, "the longest message that one block pads", "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"),
    (56, "the shortest that needs a second block", "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"),
    (63, "one byte short of a block", "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34"),
    (64, "one whole block", "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"),
    (65, "one byte over a block", "635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0"),
    (119, "the longest that two blocks pad", "31eba51c313a5c08226adf18d4a359cfdfd8d2e816b13f4af952f7ea6584dcfb"),
    (120, "the shortest that needs a third block", "2f3d335432c70b580af0e8e1b3674a7c020d683aa5f73aaaedfdc55af904c21c")
  ]

-- | The header of the genesis block of Bitcoin. Its double SHA-256 is the
-- hash of the block, shown as
-- 000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f, which
-- is the order of the hash reversed.
genesisHeader :: ByteString
genesisHeader =
  hex $
    "01000000"
      <> "0000000000000000000000000000000000000000000000000000000000000000"
      <> "3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a"
      <> "29ab5f49ffff001d1dac2b7c"

-- | A header in three pieces, as the id of a SegWit transaction is
-- hashed: the 4 first bytes, the 72 in the middle and the 4 last.
inThreePieces :: ByteString -> [ByteString]
inThreePieces bytes = [BS.take 4 bytes, BS.take 72 (BS.drop 4 bytes), BS.drop 76 bytes]
