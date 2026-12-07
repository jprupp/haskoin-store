{-# LANGUAGE OverloadedStrings #-}

-- | The mask of the files, taken off by the kernel in C, against the plain
-- Haskell function.
module Haskoin.Store.Settled.Kernel.ScanSpec (spec) where

import Data.ByteString qualified as BS
import Foreign.Marshal.Array (peekArray, withArrayLen)
import Haskoin.Store.Settled.Hex (hex, key)
import Haskoin.Store.Settled.Kernel.Scan
import Haskoin.Store.NodeFiles (noXorKey, xorKey)
import Haskoin.Store.NodeFiles qualified as BlockFiles
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads (loadKey)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (NonNegative (..), (===))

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
