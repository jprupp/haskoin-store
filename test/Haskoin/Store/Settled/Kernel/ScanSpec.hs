-- | The mask of the files, taken off by the kernel in C, against the plain
-- Haskell function, and the id and the size of a transaction, from its
-- bytes, against those of the transaction decoded.
module Haskoin.Store.Settled.Kernel.ScanSpec (spec) where

import Data.ByteString qualified as BS
import Data.Bytewise (encode)
import Data.Maybe (isJust)
import Foreign.Marshal.Array (peekArray, withArrayLen)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Database.GoldenChains (Golden (..), bitcoinGolden, cashGolden, coinbase, pay, spend)
import Haskoin.Store.NodeFiles (noXorKey, xorKey)
import Haskoin.Store.NodeFiles qualified as BlockFiles
import Haskoin.Store.Settled.Hex (hex, key)
import Haskoin.Store.Settled.Kernel.Scan
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads (loadKey)
import Haskoin.Store.Settled.Scan.ByHand (plainTx, witnessTx)
import Haskoin.Transaction.Common (Tx, txHash)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (NonNegative (..), forAll, (===))

spec :: Spec
spec = do
  describe "unmask" $ do
    it "masks byte N of a file with byte N modulo 8 of the key" $
      -- Bytes 6, 7 and 8 of the file take bytes 6, 7 and 0 of the key
      unmask (key "0102030405060708") 6 (hex "000000") `shouldBe` hex "070801"
    it "masks 20 bytes from offset 3 with the key from its byte 3, two and a half times" $
      unmask (key "0102030405060708") 3 (BS.replicate 20 0)
        `shouldBe` hex "0405060708010203040506070801020304050607"
    it "gives the bytes of the file back when it is done twice" $
      unmask (key "0102030405060708") 3 (unmask (key "0102030405060708") 3 (hex "cafe00babecafe00babe"))
        `shouldBe` hex "cafe00babecafe00babe"
    it "changes nothing with the key of a node that has no xor.dat" $
      unmask noXorKey 5 (hex "0011223344556677889900") `shouldBe` hex "0011223344556677889900"
    it "unmasks no byte" $
      unmask (key "0102030405060708") 5 "" `shouldBe` ""
    it "agrees with the plain Haskell function at each offset from 0 to 16 and each length from 0 to 24" $
      [ (offset, size)
      | offset <- [0 .. 16],
        size <- [0 .. 24],
        let bytes = BS.pack (take size [7, 20 ..]),
        unmask (key "856c628b99cedb2e") offset bytes /= BlockFiles.unmask (key "856c628b99cedb2e") offset bytes
      ]
        `shouldBe` []
    it "agrees with the plain Haskell function with the key of zeros, at each length from 0 to 24" $
      [ size
      | size <- [0 .. 24],
        let bytes = BS.pack (take size [7, 20 ..]),
        unmask noXorKey 3 bytes /= BlockFiles.unmask noXorKey 3 bytes
      ]
        `shouldBe` []
    prop "agrees with the plain Haskell function for any key, offset and bytes" $
      \keyBytes (NonNegative offset) bytes ->
        let anyKey = either error id (xorKey (BS.pack (take 8 (keyBytes <> repeat 0))))
         in unmask anyKey offset (BS.pack bytes) === BlockFiles.unmask anyKey offset (BS.pack bytes)
    it "unmasks the 49,358 bytes of blk00001.dat as the plain Haskell function does" $ do
      masked <- loadBlockFile 1
      regtestKey <- loadKey
      unmask regtestKey 0 masked `shouldBe` BlockFiles.unmask regtestKey 0 masked

  describe "unmaskInPlace" $
    it "unmasks the bytes of a buffer where they are" $ do
      -- Bytes 9 to 13 of the file take bytes 1 to 5 of the key
      unmasked <- withArrayLen [0x10, 0x20, 0x30, 0x40, 0x50] $ \size buffer ->
        unmaskInPlace (key "0102030405060708") 9 buffer size >> peekArray size buffer
      unmasked `shouldBe` [0x12, 0x23, 0x34, 0x45, 0x56]

  describe "idOfTx" $ do
    prop "is the id of any transaction, with a witness or without" $
      forAll (arbitraryTx @'Btc) $ \tx ->
        idOfTx True (encode tx) === Just (txHash tx)
    it "is the id of each transaction of chains of Bitcoin and of Bitcoin Cash, coinbases too" $ do
      let bitcoin = concat (bitcoinGolden @'BtcRegTest).trunk
          cash = concat (cashGolden @'BchRegTest).trunk
      length bitcoin + length cash `shouldSatisfy` (> 10)
      map (idOfTx True . encode) bitcoin `shouldBe` map (Just . txHash) bitcoin
      map (idOfTx False . encode) cash `shouldBe` map (Just . txHash) cash
    it "is the id of a transaction of more bytes than an unsafe call hashes" $ do
      let large = spend [(coinbase 0 1 "", 0)] [pay 1 (BS.replicate 100000 7)] :: Tx 'Btc
      idOfTx True (encode large) `shouldBe` Just (txHash large)
    it "leaves out a witness, which only a network with SegWit has" $ do
      -- One item of one byte
      let bytes = hex (witnessTx "01" "010107")
      idOfTx True bytes `shouldBe` idOfTx True (hex (plainTx "00000000"))
      idOfTx True bytes `shouldSatisfy` isJust
      idOfTx False bytes `shouldBe` Nothing
    it "refuses a transaction cut at any byte, or with a byte after it" $
      sequence_
        [ do
            [size | size <- [0 .. BS.length bytes - 1], isJust (idOfTx True (BS.take size bytes))] `shouldBe` []
            idOfTx True (bytes <> "\0") `shouldBe` Nothing
        | bytes <- [hex (plainTx "00000000"), hex (witnessTx "01" "010107")]
        ]

  describe "sizeOfTx" $ do
    prop "is the size of any transaction, with a witness or without, whatever follows it" $
      forAll (arbitraryTx @'Btc) $ \tx others ->
        sizeOfTx True (encode tx <> BS.pack others) === Right (BS.length (encode tx))
    it "cuts the transactions of chains of Bitcoin and of Bitcoin Cash, coinbases too" $ do
      let cut segWit block
            | BS.null block = []
            | otherwise = case sizeOfTx segWit block of
                Right size -> let (tx, rest) = BS.splitAt size block in tx : cut segWit rest
                Left e -> error (show e)
          bitcoin = map encode (concat (bitcoinGolden @'BtcRegTest).trunk)
          cash = map encode (concat (cashGolden @'BchRegTest).trunk)
      (cut True (BS.concat bitcoin) == bitcoin) `shouldBe` True
      (cut False (BS.concat cash) == cash) `shouldBe` True
    it "finds the end of a transaction of more bytes than an unsafe call scans, or that it is cut" $ do
      let large = encode (spend [(coinbase 0 1 "", 0)] [pay 1 (BS.replicate 100000 7)] :: Tx 'Btc)
      sizeOfTx True (large <> large) `shouldBe` Right (BS.length large)
      [sizeOfTx True (BS.take size large) | size <- [16383, 16384, 16385, 50000, BS.length large - 1]]
        `shouldBe` replicate 5 (Left Truncated)
    it "says of a transaction cut at any byte that it is cut" $
      sequence_
        [ [size | size <- [0 .. BS.length bytes - 1], sizeOfTx True (BS.take size bytes) /= Left Truncated]
            `shouldBe` []
        | bytes <- [hex (plainTx "00000000"), hex (witnessTx "01" "010107")]
        ]
    it "refuses bytes that no transaction starts with, and a witness on a network that has none" $ do
      -- No input, and flags of 0
      sizeOfTx True (hex "01000000" <> hex "0000" <> hex "00000000") `shouldBe` Left NoInput
      sizeOfTx False (hex (witnessTx "01" "010107")) `shouldBe` Left UnknownFlags
