{-# LANGUAGE OverloadedStrings #-}

-- | The compact forms of a coin ("Haskoin.Store.NodeFiles.Compress", and
-- its writer of the tests, "Haskoin.Store.Integration.NodeFilesWriter"):
-- the vectors of @compress_tests.cpp@ and @coins_tests.cpp@ of Bitcoin Core
-- 32.1, the variable-length number of the disk formats, and a key that is
-- not on the curve, which the node reads as an empty script.
module Haskoin.Store.NodeFiles.CompressSpec (spec) where

import Crypto.Secp256k1 (derivePubKey, exportPubKey, secKey)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Haskoin.Store.Integration.NodeFilesWriter
  ( compressAmount,
    compressScript,
    diskVarIntBytes,
    putCoin,
  )
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.NodeFiles.Compress
import Haskoin.Transaction.Common (Satoshi (..), TxOut (..))
import Haskoin.Util.Helpers (decodeHex, encodeHex)
import Test.Hspec

spec :: Spec
spec = do
  compressSpec
  coinSpec

compressSpec :: Spec
compressSpec = describe "compressor.cpp" $ do
  it "compresses the amounts of compress_amounts" $ do
    let cent = 1000000
        coin = 100000000
        pairs = [(0, 0x0), (1, 0x1), (cent, 0x7), (coin, 0x9), (50 * coin, 0x32), (21000000 * coin, 0x1406f40)]
    map (compressAmount . fst) pairs `shouldBe` map snd pairs
    map (decompressAmount . snd) pairs `shouldBe` map fst pairs
  it "decodes what it encodes, as compress_amounts loops" $ do
    let encodes xs = all (\i -> decompressAmount (compressAmount i) == i) xs
    encodes [1 .. 100000] `shouldBe` True
    encodes (map (* 1000000) [1 .. 10000]) `shouldBe` True
    encodes (map (* 100000000) [1 .. 10000]) `shouldBe` True
    encodes (map (* 5000000000) [1 .. 420000]) `shouldBe` True
    all (\i -> compressAmount (decompressAmount i) == i) [0 .. 99999] `shouldBe` True
  it "wraps around in 64 bits, as the C++ does" $
    decompressAmount maxBound `shouldBe` 2049638230412174624
  it "compresses pay to public key hash and pay to script hash" $ do
    let h = B.replicate 20 0xab
        p2pkh = B.pack [0x76, 0xa9, 20] <> h <> B.pack [0x88, 0xac]
        p2sh = B.pack [0xa9, 20] <> h <> B.singleton 0x87
    compressScript p2pkh `shouldBe` Just (B.cons 0 h)
    compressScript p2sh `shouldBe` Just (B.cons 1 h)
    decompressScript 0 h `shouldBe` Just p2pkh
    decompressScript 1 h `shouldBe` Just p2sh
  it "compresses pay to a public key, compressed or not" $ do
    let c = pubKeyBytes True
        u = pubKeyBytes False
        scriptC = B.singleton 33 <> c <> B.singleton 0xac
        scriptU = B.singleton 65 <> u <> B.singleton 0xac
        parity = B.last u `mod` 2
    compressScript scriptC `shouldBe` Just c
    compressScript scriptU `shouldBe` Just (B.cons (4 + parity) (B.take 32 (B.drop 1 u)))
    (compressScript scriptU >>= roundTrip) `shouldBe` Just scriptU
    (compressScript scriptC >>= roundTrip) `shouldBe` Just scriptC
  it "does not compress a key that is not on the curve, nor decompress it" $ do
    let x = notOnCurve
        script = B.pack [65, 4] <> x <> B.replicate 32 0 <> B.singleton 0xac
    compressScript script `shouldBe` Nothing
    decompressScript 4 x `shouldBe` Nothing
    decompressScript 5 x `shouldBe` Nothing
  it "writes the VARINT of coins_tests" $
    encodeHex (diskVarIntBytes 3000000000) `shouldBe` "8a95c0bb00"
  it "refuses a VARINT too large for its type" $ do
    readDiskVarInt 0xffffffff (B.pack [0x8f, 0xff, 0xff, 0xff, 0x7f]) 0 `shouldBe` DiskVarIntTooLarge
    readDiskVarInt 0xffffffff (B.pack [0x8e, 0xfe, 0xfe, 0xfe, 0x7f]) 0 `shouldBe` DiskVarInt 0xffffffff 5
    readDiskVarInt 0xffffffff (B.pack [0x80]) 0 `shouldBe` DiskVarIntShort
  it "reads back every number it writes" $
    all (\n -> readDiskVarInt maxBound (diskVarIntBytes n) 0 == DiskVarInt n (B.length (diskVarIntBytes n))) samples
      `shouldBe` True
  where
    roundTrip x = B.uncons x >>= \(n, rest) -> decompressScript (fromIntegral n) rest
    samples = [0 .. 300] <> [2 ^ k - d | k <- [7 .. 63 :: Int], d <- [0, 1]] <> [maxBound]

-- | A public key, compressed or not.
pubKeyBytes :: Bool -> ByteString
pubKeyBytes c = exportPubKey c (derivePubKey (fromMaybe (error "key") (secKey (B.replicate 32 7))))

-- | An x that is not on the curve: x = 5 has no y (5^3 + 7 = 132 is not a
-- square modulo the prime).
notOnCurve :: ByteString
notOnCurve = B.replicate 31 0 <> B.singleton 5

-- | The coins of @ccoins_serialization@, as an undo record holds them
-- (@TxInUndoFormatter@): the same bytes, with the dummy number 0 after the
-- code of a height above zero.
coinSpec :: Spec
coinSpec = describe "TxInUndoFormatter::Unser, on the coins of ccoins_serialization" $ do
  it "reads the good examples" $ do
    coinOf "97f23c00835800816115944e077fe7c803cfa57f29b36bf87c1d35"
      `shouldBe` Right
        (Utxo (TxOut (Satoshi 60000000000) (p2pkh "816115944e077fe7c803cfa57f29b36bf87c1d35")) 203998 False)
    coinOf "8ddf7700bbd123008c988f1a4a4de2161e0f50aac7f17e7f9555caa4"
      `shouldBe` Right (Utxo (TxOut (Satoshi 110397) (p2pkh "8c988f1a4a4de2161e0f50aac7f17e7f9555caa4")) 120891 True)
    coinOf "000006" `shouldBe` Right (Utxo (TxOut (Satoshi 0) "") 0 False)
  it "refuses a script that ends beyond the bytes" $ do
    coinOf "000007" `shouldSatisfy` isLeft
    coinOf "00008a95c0bb00" `shouldSatisfy` isLeft
  it "writes the good examples back" $
    hexOf
      (putCoin (Utxo (TxOut (Satoshi 60000000000) (p2pkh "816115944e077fe7c803cfa57f29b36bf87c1d35")) 203998 False))
      `shouldBe` "97f23c835800816115944e077fe7c803cfa57f29b36bf87c1d35"
  it "reads a script of a key not on the curve as empty, as the node does" $
    coinOf ("000004" <> encodeHex notOnCurve) `shouldBe` Right (Utxo (TxOut (Satoshi 0) "") 0 False)
  where
    p2pkh h = B.pack [0x76, 0xa9, 20] <> fromHexText h <> B.pack [0x88, 0xac]
    hexOf = encodeHex . BL.toStrict . toLazyByteString
    coinOf h = case runParse (parseUndoCoin False) (fromHexText h) 0 of
      Done c n
        | n == B.length (fromHexText h) -> Right (rawCoinUtxo c.code c.amount c.script)
        | otherwise -> Left ("bytes left: " <> show n)
      Short n -> Left ("short " <> show n)
      Bad e -> Left e

fromHexText :: Text -> ByteString
fromHexText = fromMaybe (error "hex") . decodeHex
