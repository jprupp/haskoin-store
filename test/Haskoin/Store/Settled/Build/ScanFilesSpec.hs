-- | The files of step 2 of the first build: their names, and the bytes
-- of the totals of a block.
module Haskoin.Store.Settled.Build.ScanFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.IntMap.Strict qualified as IntMap
import Data.Vector.Storable qualified as VS
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..), TxFee (..), TxPlace (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $ do
    it "puts txs.dat in the index folder, and the other files in the folder scan of the build folder" $
      map ($ folders) [txsFile, txIdsFile, totalsFile]
        `shouldBe` ["/index/txs.dat", "/build/scan/txids.dat", "/build/scan/totals.dat"]
    it "names the file of the spends of a range by its rank in 5 digits, in the folder spends" $
      map (spendsFile folders) [0, 12345]
        `shouldBe` ["/build/scan/spends/00000.dat", "/build/scan/spends/12345.dat"]

  describe "the files of the fees" $ do
    let most = 2 ^ (32 :: Int) - 1
        given = [0, 1, 0x01020304, most - 1, most, most + 1, 2_100_000_000_000_000, maxBound]
        (short, large) = shortFees 100 (VS.fromList (map TxFee given))
    it "are in the folder scan of the build folder" $
      map ($ folders) [feesFile, largeFeesFile] `shouldBe` ["/build/scan/fees.dat", "/build/scan/fees-large.dat"]
    it "hold a fee in 4 bytes, least significant byte first, and ffffffff for one of 2^32 - 1 or more" $
      BS.pack (VS.toList (VS.unsafeCast short))
        `shouldBe` hex "00000000" <> hex "01000000" <> hex "04030201" <> hex "feffffff" <> BS.replicate 16 0xff
    it "list the fees of 2^32 - 1 or more by the numbers of their transactions" $
      large `shouldBe` IntMap.fromList (zip [104 ..] (drop 4 given))
    it "give back every fee, and none for a large one that is not listed" $ do
      zipWith (feeFrom large) [100 ..] (VS.toList short) `shouldBe` map Just given
      zipWith (feeFrom mempty) [100 ..] (VS.toList short) `shouldBe` map Just (take 4 given) <> replicate 4 Nothing
    it "hold the list as the name and the version of the file, then 12 bytes for each fee: the number and the fee" $
      encodeLargeFees (IntMap.fromList [(70000, most), (210, most + 1)])
        `shouldBe` "haskoin-store large fees 1\n"
          <> (hex "d2000000" <> hex "0000000001000000")
          <> (hex "70110100" <> hex "ffffffff00000000")
    it "are read back as they were written, and refused when cut or of another version" $ do
      let bytes = encodeLargeFees large
      decodeLargeFees bytes `shouldBe` Right large
      decodeLargeFees (BS.dropEnd 1 bytes) `shouldBe` Left "the file of the large fees is cut"
      decodeLargeFees ("haskoin-store large fees 2\n") `shouldBe` Left "not a file of large fees of this version"
    it "are refused when the list is not there" $
      withFolderOf [] $ \out ->
        readLargeFees (ScanFolders out out) >>= (`shouldSatisfy` isLeft)

  describe "the file of the settled undo records" $ do
    it "is settled.dat, in the folder scan of the build folder" $
      settledFile folders `shouldBe` "/build/scan/settled.dat"
    it
      "holds the name and the version of the file, then 12 bytes for each block: its height, the offset and the size \
      \of its undo data, least significant byte first"
      $ encodeSettled [SettledUndo 210 10049 27, SettledUndo 70000 16777216 5]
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
