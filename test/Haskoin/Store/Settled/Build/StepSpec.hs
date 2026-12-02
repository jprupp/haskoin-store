{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the steps of the first build share: which markers a step that
-- starts over deletes, and which steps read the parts of the files of
-- step 2 that the build deletes.
module Haskoin.Store.Settled.Build.StepSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Haskoin.Store.Settled.Build.Runs (foldersIn)
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..), ScanPart (..))
import Haskoin.Store.Settled.Build.Step
import Haskoin.Store.Settled.Files.Manifest (manifestPath)
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeDirectory)
import Test.Hspec

spec :: Spec
spec = do
  describe "startOver" $ do
    it "deletes, for step 2, the manifest and the marker of every step" $
      afterStartOver ScanStep `shouldReturn` (False, [False, False, False, False])
    it "deletes, for step 3, the manifest and the markers of steps 3 and 4, and keeps those of steps 2 and 5" $
      afterStartOver SpendersStep `shouldReturn` (False, [True, False, True, False])
    it "deletes, for step 5, the manifest and the markers of steps 5 and 4, and keeps those of steps 2 and 3" $
      afterStartOver TxidsStep `shouldReturn` (False, [True, True, False, False])
    it "deletes, for step 4, the manifest and its own marker, and keeps those of the steps before" $
      afterStartOver AddressesStep `shouldReturn` (False, [True, True, True, False])
    it "deletes the files that the step writes to the index, and no other" $
      withFolderOf [] $ \out -> do
        let folders = foldersIn out
        createDirectoryIfMissing True folders.index
        forM_ (concatMap (indexFiles folders) [minBound .. maxBound]) (`BS.writeFile` "x")
        startOver folders TxidsStep
        mapM (doesFileExist . (folders.index <>)) ["/txs.dat", "/spenders.dat", "/blocks.dat", "/txids", "/txids.keys", "/addresses", "/addresses.keys"]
          `shouldReturn` [True, True, True, False, False, True, True]

  describe "readersOf" $
    it "says that step 3 reads the spend records, and steps 3 and 5 read txids.dat" $
      map readersOf [SpendRecords, IdStarts] `shouldBe` [[SpendersStep], [SpendersStep, TxidsStep]]

  describe "stepNumber" $
    it "numbers the steps as the design does, in the order of the build: 2, 3, 5, 4" $
      map stepNumber [minBound .. maxBound] `shouldBe` [2, 3, 5, 4]
  where
    -- A folder with the manifest and the marker of every step, after a
    -- step starts over: whether the manifest is still there, and each
    -- marker, in the order of the build
    afterStartOver step =
      withFolderOf [] $ \out -> do
        let folders = foldersIn out
            markers = map (stepMarker folders) [minBound .. maxBound]
        forM_ (manifestPath folders.index : markers) $ \path -> do
          createDirectoryIfMissing True (takeDirectory path)
          BS.writeFile path "complete"
        startOver folders step
        (,) <$> doesFileExist (manifestPath folders.index) <*> mapM doesFileExist markers
