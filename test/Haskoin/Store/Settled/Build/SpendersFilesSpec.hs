{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 3 of the first build: their names, the bits of
-- the unspent outputs and the bytes of the marker.
module Haskoin.Store.Settled.Build.SpendersFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..))
import Haskoin.Store.Settled.Build.SpendersFiles
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $ do
    it "puts blocks.dat and spenders.dat in the index folder" $
      map ($ folders) [blocksFile, spendersFile] `shouldBe` ["/index/blocks.dat", "/index/spenders.dat"]
    it "puts the bits and the marker in the folder spenders of the build folder" $
      map ($ folders) [spendersFolder, unspentFile, spendersMarkerFile]
        `shouldBe` ["/build/spenders", "/build/spenders/unspent", "/build/spenders/complete"]

  describe "unspentBytes" $ do
    it "gives no byte for no output" $
      unspentBytes 0 `shouldBe` 0
    it "gives one byte for 1 to 8 outputs, and two for 9" $
      map unspentBytes [1, 8, 9] `shouldBe` [1, 1, 2]
    it "gives 168 bytes for the 1,343 outputs of the regtest chain" $
      -- 167 × 8 = 1,336, and 7 outputs are left for one more byte
      unspentBytes 1343 `shouldBe` 168

  describe "isUnspent" $ do
    it "reads output N from bit N modulo 8 of byte N divided by 8, the least significant bit first: 05 82 says that outputs 0, 2, 9 and 15 are unspent" $
      -- 05 = 00000101 and 82 = 10000010
      filter (isUnspent (hex "0582")) [0 .. 15] `shouldBe` [0, 2, 9, 15]
    it "says that an output past the last byte is not unspent" $
      isUnspent (hex "ffff") 16 `shouldBe` False

  describe "encodeSpendersMarker" $
    it "writes the name and the version of the file, then the height, the hash and the three counts, least significant byte first" $
      encodeSpendersMarker marker
        `shouldBe` BS.concat
          [ "haskoin-store spenders 1\n",
            -- Height 240, and the hash in the byte order of a header,
            -- which is the reverse of the hex
            hex "f0000000",
            hex "b0fe6f13b708631f13a4a81e942145fb2ab1ed5ee8d23cb643badaa6b6ba2c61",
            -- 1,343 = 053f, 836 = 0344, 507 = 01fb
            hex "3f05000000000000" <> hex "4403000000000000" <> hex "fb01000000000000"
          ]

  describe "decodeSpendersMarker" $ do
    it "gives back the marker that was encoded" $
      decodeSpendersMarker (encodeSpendersMarker marker) `shouldBe` Right marker
    it "refuses a marker that is cut" $
      -- 27 + 4 + 32 + 3 × 8 = 87 bytes
      decodeSpendersMarker (BS.take 84 (encodeSpendersMarker marker)) `shouldSatisfy` isLeft
    it "refuses bytes after the marker" $
      decodeSpendersMarker (encodeSpendersMarker marker <> "\0") `shouldSatisfy` isLeft
    it "refuses a file of another version" $
      decodeSpendersMarker ("haskoin-store spenders 2\n" <> BS.drop 25 (encodeSpendersMarker marker))
        `shouldBe` Left "Failed reading: not a marker of step 3 of this version\nEmpty call stack\n"

  describe "readSpendersMarker" $ do
    it "gives nothing in a folder that has no marker" $
      withFolderOf [] $ \out ->
        readSpendersMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives nothing for a marker that does not decode" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "spenders")
        BS.writeFile (out </> "spenders" </> "complete") "half a mark"
        readSpendersMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives the marker of the folder" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "spenders")
        BS.writeFile (out </> "spenders" </> "complete") (encodeSpendersMarker marker)
        readSpendersMarker (ScanFolders out out) `shouldReturn` Just marker
  where
    folders = ScanFolders "/index" "/build"
    marker =
      SpendersMarker
        { tipHeight = 240,
          tipHash = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0",
          outputs = 1343,
          spent = 836,
          unspent = 507
        }
