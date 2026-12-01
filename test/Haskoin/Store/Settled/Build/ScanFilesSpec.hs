{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 2 of the first build: their names, the bytes of
-- the marker and of the totals of a block.
module Haskoin.Store.Settled.Build.ScanFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..), TxPlace (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $ do
    it "puts txs.dat in the index folder, and the other files in the folder scan of the build folder" $
      map ($ folders) [txsFile, txIdsFile, totalsFile, markerFile]
        `shouldBe` ["/index/txs.dat", "/build/scan/txids.dat", "/build/scan/totals.dat", "/build/scan/complete"]
    it "names a bucket file by its rank in 5 digits, in the folder of its kind" $
      [bucketFile folders Spends 0, bucketFile folders Fundings 7, bucketFile folders Histories 12345]
        `shouldBe` ["/build/scan/spends/00000.dat", "/build/scan/fundings/00007.dat", "/build/scan/histories/12345.dat"]
    it "gives a spend record 20 bytes, a funding record 28 and a history record 16" $
      map recordSize kinds `shouldBe` [20, 28, 16]
    it "puts the spend records of the parts that the build deletes in their folder, and the starts of the ids in txids.dat" $
      map (partPaths folders) [SpendRecords, IdStarts] `shouldBe` [["/build/scan/spends"], ["/build/scan/txids.dat"]]
    it "gives each file of a part the size that the marker counts: 20 bytes a spend record, 8 bytes a start of id" $
      -- 6 × 20 and 7 × 20; 3 × 8
      map (partFiles folders marker) [SpendRecords, IdStarts]
        `shouldBe` [[("/build/scan/spends/00000.dat", 120), ("/build/scan/spends/00001.dat", 140)], [("/build/scan/txids.dat", 24)]]

  describe "encodeMarker" $
    it "writes the name and the version of the file, then each number with its least significant byte first, and each list after its count" $
      encodeMarker marker
        `shouldBe` BS.concat
          [ "haskoin-store scan 2\n",
            -- The height of the tip, and its hash in the byte order of
            -- a header, which is the reverse of the hex
            hex "02000000",
            hex "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201",
            -- The 32 bytes of the digest of the places, as they are
            hex "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            -- 3 transactions, 4 inputs, 5 outputs
            hex "0300000000000000" <> hex "0400000000000000" <> hex "0500000000000000",
            -- 2 ranges, from heights 0 and 1, with 6 and 7 records
            hex "02000000" <> hex "00000000" <> hex "01000000",
            hex "02000000" <> hex "0600000000000000" <> hex "0700000000000000",
            -- 1 bucket of keys, with 8 funding and 9 history records
            hex "01000000" <> hex "0800000000000000",
            hex "01000000" <> hex "0900000000000000",
            -- 10 buckets of ids
            hex "0a00000000000000",
            -- 2 parts deleted: the spend records, then txids.dat
            hex "02000000" <> hex "00" <> hex "01"
          ]

  describe "decodeMarker" $ do
    it "gives back the marker that was encoded" $
      decodeMarker (encodeMarker marker) `shouldBe` Right marker
    it "refuses a marker that is cut" $
      decodeMarker (BS.take 146 (encodeMarker marker)) `shouldSatisfy` isLeft
    it "refuses bytes after the marker" $
      decodeMarker (encodeMarker marker <> "\0") `shouldSatisfy` isLeft
    it "refuses a file of another version" $
      decodeMarker ("haskoin-store scan 1\n" <> BS.drop 23 (encodeMarker marker))
        `shouldBe` Left "Failed reading: not a marker of step 2 of this version\nEmpty call stack\n"
    it "refuses a part of the files that is not one" $
      -- The last byte names the part: 2 is none
      decodeMarker (BS.dropEnd 1 (encodeMarker marker) <> hex "02")
        `shouldBe` Left "Failed reading: the marker names a part of the files that is not one\nEmpty call stack\n"

  describe "readMarker" $ do
    it "gives nothing in a folder that has no marker" $
      withFolderOf [] $ \out ->
        readMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives nothing for a marker that does not decode" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "scan")
        BS.writeFile (out </> "scan" </> "complete") "half a mark"
        readMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives the marker of the folder" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "scan")
        BS.writeFile (out </> "scan" </> "complete") (encodeMarker marker)
        readMarker (ScanFolders out out) `shouldReturn` Just marker

  describe "the file of the settled undo records" $ do
    it "is settled.dat, in the folder scan of the build folder" $
      settledFile folders `shouldBe` "/build/scan/settled.dat"
    it "holds the name and the version of the file, then 12 bytes for each block: its height, the offset and the size of its undo data, least significant byte first" $
      encodeSettled [SettledUndo 210 10049 27, SettledUndo 70000 16777216 5]
        `shouldBe` BS.concat
          [ "haskoin-store settled 1\n",
            -- 210 = d2, 10,049 = 2741, 27 = 1b
            hex "d2000000" <> hex "41270000" <> hex "1b000000",
            -- 70,000 = 011170, 16,777,216 = 01000000
            hex "70110100" <> hex "00000001" <> hex "05000000"
          ]
    it "is read back as it was written" $
      decodeSettled (encodeSettled [SettledUndo 210 10049 27, SettledUndo 70000 16777216 5])
        `shouldBe` Right [SettledUndo 210 10049 27, SettledUndo 70000 16777216 5]
    it "is refused when a record is cut" $
      decodeSettled (BS.take 37 (encodeSettled [SettledUndo 210 10049 27]))
        `shouldBe` Left "the file of the settled undo records is cut"
    it "is refused when it is of another version" $
      decodeSettled ("haskoin-store settled 2\n" <> hex "d2000000412700001b000000")
        `shouldBe` Left "not a file of settled undo records of this version"
    it "names no block when step 2 wrote no file" $
      withFolderOf [] $ \out ->
        readSettled (ScanFolders out out) `shouldReturn` Right []
    it "names the blocks of the file of the folder" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "scan")
        BS.writeFile (out </> "scan" </> "settled.dat") (encodeSettled [SettledUndo 210 10049 27])
        readSettled (ScanFolders out out) `shouldReturn` Right [SettledUndo 210 10049 27]
    it "is refused when the file of the folder is not one" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "scan")
        BS.writeFile (out </> "scan" </> "settled.dat") "half a file"
        readSettled (ScanFolders out out) `shouldReturn` Left "not a file of settled undo records of this version"

  describe "storedRecords" $ do
    it "reads the totals of a block from 48 bytes: the amount and the fees in 8 bytes each, then 8 counts of 4 bytes, least significant byte first" $
      storedRecords (hex "00f2052a01000000" <> hex "1027000000000000" <> hex "3f020000" <> hex "02000000" <> hex "01000000" <> hex "03000000" <> hex "07000000" <> hex "02000000" <> hex "04000000" <> hex "01000000")
        `shouldBe` Just (VS.fromList [BlockResult {amount = 5000000000, fees = 10000, baseSize = 575, txCount = 2, witnessTxCount = 1, inputCount = 3, outputCount = 7, spendCount = 2, fundingCount = 4, historyCount = 1}])
    it "reads two places of transactions from 16 bytes" $
      storedRecords (hex "5100000000000000" <> hex "a800000001000000") `shouldBe` Just (VS.fromList [TxPlace 81 0, TxPlace 168 1])
    it "refuses bytes that are not a whole count of records" $
      (storedRecords (hex "510000000000000000") :: Maybe (VS.Vector TxPlace)) `shouldBe` Nothing
  where
    folders = ScanFolders "/index" "/build"
    marker =
      Marker
        { tipHeight = 2,
          tipHash = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
          places = hex "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          transactions = 3,
          inputs = 4,
          outputs = 5,
          heightRanges = VU.fromList [0, 1],
          spendCounts = VU.fromList [6, 7],
          fundingCounts = VU.fromList [8],
          historyCounts = VU.fromList [9],
          idBuckets = 10,
          released = [SpendRecords, IdStarts]
        }
