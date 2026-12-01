{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 5 of the first build: their names, and the bytes
-- of the marker.
module Haskoin.Store.Settled.Build.TxidsFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..))
import Haskoin.Store.Settled.Build.TxidsFiles
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $
    it "puts txids and its table txids.keys in the index folder, and the marker and same-starts in the folder id-file of the build folder" $
      map ($ folders) [txidsFile, txidKeysFile, txidsMarkerFile, sameStartsFile]
        `shouldBe` ["/index/txids", "/index/txids.keys", "/build/id-file/complete", "/build/id-file/same-starts"]

  describe "encodeSameStarts" $ do
    it "writes the name and the version of the file, then the count of each group and its numbers, least significant byte first" $
      -- A group of transactions 3 and 0x102, and a group of 7, 8 and 9
      encodeSameStarts [[3, 258], [7, 8, 9]]
        `shouldBe` BS.concat
          [ "haskoin-store same starts 1\n",
            hex "02000000" <> hex "03000000" <> hex "02010000",
            hex "03000000" <> hex "07000000" <> hex "08000000" <> hex "09000000"
          ]
    it "writes the name and the version alone when no transaction shares the start of its id" $
      encodeSameStarts [] `shouldBe` "haskoin-store same starts 1\n"

  describe "decodeSameStarts" $ do
    it "gives back the groups that were encoded" $
      decodeSameStarts (encodeSameStarts [[3, 258], [7, 8, 9]]) `shouldBe` Right [[3, 258], [7, 8, 9]]
    it "gives no group for the file of a chain without such transactions" $
      decodeSameStarts "haskoin-store same starts 1\n" `shouldBe` Right []
    it "refuses a file whose last group is cut" $
      -- 30 bytes of name, then 12 and 16 bytes of groups: 58 bytes
      decodeSameStarts (BS.take 55 (encodeSameStarts [[3, 258], [7, 8, 9]])) `shouldSatisfy` isLeft
    it "refuses a group of one transaction" $
      decodeSameStarts ("haskoin-store same starts 1\n" <> hex "01000000" <> hex "03000000") `shouldSatisfy` isLeft
    it "refuses the bytes of another file" $
      decodeSameStarts (encodeTxidsMarker marker) `shouldSatisfy` isLeft

  describe "encodeTxidsMarker" $
    it "writes the name and the version of the file, then the tip and each count with its least significant byte first" $
      encodeTxidsMarker marker
        `shouldBe` BS.concat
          [ "haskoin-store txids 2\n",
            -- The height of the tip, and its hash in the byte order of
            -- a header, which is the reverse of the hex
            hex "f0000000",
            hex "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201",
            -- 530 transactions, 7 buckets, a table of 98 bytes, 4
            -- transactions that share the start of their id
            hex "1202000000000000" <> hex "0700000000000000" <> hex "6200000000000000" <> hex "0400000000000000"
          ]

  describe "decodeTxidsMarker" $ do
    it "gives back the marker that was encoded" $
      decodeTxidsMarker (encodeTxidsMarker marker) `shouldBe` Right marker
    it "refuses a marker that is cut" $
      -- 24 + 4 + 32 + 4 × 8 = 92 bytes
      decodeTxidsMarker (BS.take 89 (encodeTxidsMarker marker)) `shouldSatisfy` isLeft
    it "refuses a marker of version 1, which has no count of the transactions that share the start of their id" $
      decodeTxidsMarker ("haskoin-store txids 1\n" <> BS.take 60 (BS.drop 22 (encodeTxidsMarker marker))) `shouldSatisfy` isLeft
    it "refuses bytes after the marker" $
      decodeTxidsMarker (encodeTxidsMarker marker <> "\0") `shouldSatisfy` isLeft
    it "refuses the marker of step 2" $
      decodeTxidsMarker ("haskoin-store scan 1\n" <> BS.drop 21 (encodeTxidsMarker marker))
        `shouldBe` Left "Failed reading: not a marker of step 5 of this version\nEmpty call stack\n"

  describe "readTxidsMarker" $ do
    it "gives nothing in a folder that has no marker" $
      withFolderOf [] $ \out ->
        readTxidsMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives nothing for a marker that does not decode" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "id-file")
        BS.writeFile (out </> "id-file" </> "complete") "half a mark"
        readTxidsMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives the marker of the folder" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "id-file")
        BS.writeFile (out </> "id-file" </> "complete") (encodeTxidsMarker marker)
        readTxidsMarker (ScanFolders out out) `shouldReturn` Just marker
  where
    folders = ScanFolders "/index" "/build"
    marker =
      TxidsMarker
        { tipHeight = 240,
          tipHash = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
          transactions = 530,
          buckets = 7,
          keysBytes = 98,
          sameStarts = 4
        }
