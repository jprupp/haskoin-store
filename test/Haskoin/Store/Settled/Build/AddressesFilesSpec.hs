{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 4 of the first build: their names, and the bytes
-- of the marker.
module Haskoin.Store.Settled.Build.AddressesFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Haskoin.Store.Settled.Build.AddressesFiles
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..))
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $
    it "puts addresses and its table addresses.keys in the index folder, and the marker in the folder address-file of the build folder" $
      map ($ folders) [addressesFile, addressKeysFile, addressesMarkerFile]
        `shouldBe` ["/index/addresses", "/index/addresses.keys", "/build/address-file/complete"]

  describe "encodeAddressesMarker" $
    it "writes the name and the version of the file, then the tip and each number with its least significant byte first" $
      encodeAddressesMarker marker
        `shouldBe` BS.concat
          [ "haskoin-store addresses 2\n",
            -- The height of the tip, and its hash in the byte order of
            -- a header, which is the reverse of the hex
            hex "f0000000",
            hex "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201",
            -- 13 addresses, a file of 4,647 bytes and a table of 36
            hex "0d00000000000000" <> hex "2712000000000000" <> hex "2400000000000000",
            -- 795 transactions and 217 unspent outputs
            hex "1b03000000000000" <> hex "d900000000000000",
            -- 989,755,030,360 = 0xe671ff3b58 satoshis received, and
            -- 818,748,409,273 = 0xbea13545b9 held
            hex "583bff71e6000000" <> hex "b94535a1be000000",
            -- 2 outputs replaced
            hex "0200000000000000",
            -- 2 keys of the exact path, of 12 bytes each
            hex "0200000000000000",
            hex "0102030405060708090a0b0c",
            hex "f0f1f2f3f4f5f6f7f8f9fafb"
          ]

  describe "decodeAddressesMarker" $ do
    it "gives back the marker that was encoded" $
      decodeAddressesMarker (encodeAddressesMarker marker) `shouldBe` Right marker
    it "refuses a marker that is cut" $
      -- 26 + 4 + 32 + 9 × 8 + 2 × 12 = 158 bytes
      decodeAddressesMarker (BS.take 155 (encodeAddressesMarker marker)) `shouldSatisfy` isLeft
    it "refuses bytes after the marker" $
      decodeAddressesMarker (encodeAddressesMarker marker <> "\0") `shouldSatisfy` isLeft
    it "refuses a marker of another version" $
      decodeAddressesMarker ("haskoin-store addresses 1\n" <> BS.drop 26 (encodeAddressesMarker marker))
        `shouldBe` Left "Failed reading: not a marker of step 4 of this version\nEmpty call stack\n"

  describe "readAddressesMarker" $ do
    it "gives nothing in a folder that has no marker" $
      withFolderOf [] $ \out ->
        readAddressesMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives nothing for a marker that does not decode" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "address-file")
        BS.writeFile (out </> "address-file" </> "complete") "half a mark"
        readAddressesMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives the marker of the folder" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "address-file")
        BS.writeFile (out </> "address-file" </> "complete") (encodeAddressesMarker marker)
        readAddressesMarker (ScanFolders out out) `shouldReturn` Just marker
  where
    folders = ScanFolders "/index" "/build"
    marker =
      AddressesMarker
        { tipHeight = 240,
          tipHash = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
          addresses = 13,
          bytes = 4647,
          keysBytes = 36,
          transactions = 795,
          unspent = 217,
          received = 989755030360,
          balance = 818748409273,
          replaced = 2,
          exactKeys = ["0102030405060708090a0b0c", "f0f1f2f3f4f5f6f7f8f9fafb"]
        }
