{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 2 of the first build: their names, and the bytes
-- of the totals of a block.
module Haskoin.Store.Settled.Build.ScanFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Vector.Storable qualified as VS
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..), TxPlace (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $ do
    it "puts txs.dat in the index folder, and the other files in the folder scan of the build folder" $
      map ($ folders) [txsFile, txIdsFile, totalsFile]
        `shouldBe` ["/index/txs.dat", "/build/scan/txids.dat", "/build/scan/totals.dat"]
    it "names a bucket file by its rank in 5 digits, in the folder of its kind" $
      [bucketFile folders Spends 0, bucketFile folders Txs 12345]
        `shouldBe` ["/build/scan/spends/00000.dat", "/build/scan/txs/12345.dat"]
    it "gives a spend record 24 bytes and a transaction row 40" $
      map recordSize [minBound .. maxBound :: RecordKind] `shouldBe` [24, 40]

  describe "the file of the settled undo records" $ do
    it "is settled.dat, in the folder scan of the build folder" $
      settledFile folders `shouldBe` "/build/scan/settled.dat"
    it
      "holds the name and the version of the file, then 12 bytes for each block: its height, the offset and the size \
      \of its undo data, least significant byte first"
      $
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
      decodeSettled (BS.take 35 (encodeSettled [SettledUndo 210 10049 27]))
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
    it
      "reads the totals of a block from 52 bytes: the amount, the amount of the coinbase and the fees in 8 bytes \
      \each, then 7 counts of 4 bytes, least significant byte first"
      $ storedRecords
        ( mconcat
            [ hex "e4bf0b5402000000",
              hex "00f2052a01000000",
              hex "1027000000000000",
              hex "3f020000",
              hex "02000000",
              hex "01000000",
              hex "03000000",
              hex "07000000",
              hex "02000000",
              hex "04000000"
            ]
        )
        `shouldBe` Just
          ( VS.fromList
              [ BlockResult
                  { amount = 9999990756,
                    coinbaseAmount = 5000000000,
                    fees = 10000,
                    baseSize = 575,
                    txCount = 2,
                    witnessTxCount = 1,
                    inputCount = 3,
                    outputCount = 7,
                    spendCount = 2,
                    addressCount = 4
                  }
              ]
          )
    it "reads two places of transactions from 16 bytes" $
      storedRecords (hex "5100000000000000" <> hex "a800000001000000")
        `shouldBe` Just (VS.fromList [TxPlace 81 0, TxPlace 168 1])
    it "refuses bytes that are not a whole count of records" $
      (storedRecords (hex "510000000000000000") :: Maybe (VS.Vector TxPlace)) `shouldBe` Nothing
  where
    folders = ScanFolders "/index" "/build"
