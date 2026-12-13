{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 3 of the first build: their names and the bits of
-- the unspent outputs.
module Haskoin.Store.Settled.Build.SpendersFilesSpec (spec) where

import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..))
import Haskoin.Store.Settled.Build.SpendersFiles
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $ do
    it "puts blocks.dat and spenders.dat in the index folder" $
      map ($ folders) [blocksFile, spendersFile] `shouldBe` ["/index/blocks.dat", "/index/spenders.dat"]
    it "puts the bits in the folder spenders of the build folder" $
      map ($ folders) [spendersFolder, unspentFile]
        `shouldBe` ["/build/spenders", "/build/spenders/unspent"]

  describe "unspentBytes" $ do
    it "gives no byte for no output" $
      unspentBytes 0 `shouldBe` 0
    it "gives one byte for 1 to 8 outputs, and two for 9" $
      map unspentBytes [1, 8, 9] `shouldBe` [1, 1, 2]
    it "gives 168 bytes for the 1,343 outputs of the regtest chain" $
      -- 167 × 8 = 1,336, and 7 outputs are left for one more byte
      unspentBytes 1343 `shouldBe` 168

  describe "isUnspent" $ do
    it
      "reads output N from bit N modulo 8 of byte N divided by 8, the least significant bit first: 05 82 says \
      \that outputs 0, 2, 9 and 15 are unspent"
      $
      -- 05 = 00000101 and 82 = 10000010
      filter (isUnspent (hex "0582")) [0 .. 15] `shouldBe` [0, 2, 9, 15]
    it "says that an output past the last byte is not unspent" $
      isUnspent (hex "ffff") 16 `shouldBe` False
  where
    folders = ScanFolders "/index" "/build"
