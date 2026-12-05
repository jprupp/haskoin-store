{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The whole first build on the regtest folder, into a temporary
-- folder: its index, its temporary files, a build that is stopped at
-- each step and starts again, and the memory that it may use.
--
-- The chain has 241 blocks, 530 transactions and 1,343 outputs. Its
-- files have the sizes that the specs of the steps check against
-- @chain.json@: @txids@ 530 × 12 = 6,360 bytes and @addresses@ 4,647.
-- Block 127 is the last block of @blk00000.dat@.
module Haskoin.Store.Settled.Build.FirstBuildSpec (spec) where

import Control.Monad (forM_)
import Data.List (sort)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Haskoin.Store.Settled.Build.FirstBuild
import Haskoin.Store.Settled.Build.Runs
import Haskoin.Store.Settled.Build.ScanFiles (RecordKind (..), ScanFolders (..), ScanPart (..), kindFolder, txIdsFile)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (Machine))
import Haskoin.Store.Settled.Build.SpendersFiles (spendersMarkerFile, unspentFile)
import Haskoin.Store.Settled.Build.Step (Step (..))
import Haskoin.Store.Settled.Files.Manifest (manifestPath)
import Haskoin.Store.Settled.Hex (blockHash)
import Haskoin.Store.Settled.Node.BlocksFolder (SurveyError (..))
import Haskoin.Store.NodeFiles.ChainMap (MapError (..))
import Haskoin.Store.Settled.RegtestData
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  indexSpec
  temporarySpec
  stopSpec
  chainSpec
  memorySpec

-- | The manifest of the index of the 241 blocks, as the file holds it.
manifest240 :: ByteString
manifest240 =
  "haskoin-store-manifest 2\n\
  \height 240\n\
  \block 612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\n\
  \transactions 530\n\
  \outputs 1343\n\
  \blocks blocks.dat\n\
  \txs txs.dat\n\
  \spenders spenders.dat\n\
  \txids-base txids txids.keys 6360\n\
  \addresses-base addresses addresses.keys 4647\n\
  \exact-keys\n\
  \end\n"

indexSpec :: Spec
indexSpec = describe "firstBuild" $ do
  it "writes the manifest of block 240, with its 530 transactions and 1,343 outputs, last" $
    builtIndex id blocksFolder $ \out _ ->
      BS.readFile (manifestPath (out </> "index")) `shouldReturn` manifest240
  it "writes the files of the index with their sizes" $
    builtIndex id blocksFolder $ \out _ ->
      -- 241 × 180 of blocks.dat, 530 × 8 of txs.dat, 1,343 × 4 of
      -- spenders.dat, 530 × 12 of txids, and the tables of first keys
      sizes (out </> "index")
        `shouldReturn` [ ("addresses", 4647),
                         ("addresses.keys", 36),
                         ("blocks.dat", 43380),
                         ("manifest", 282),
                         ("spenders.dat", 5372),
                         ("txids", 6360),
                         ("txids.keys", 28),
                         ("txs.dat", 4240)
                       ]
  it "runs steps 2, 3, 5 and 4 in that order, and deletes the spend records after step 3 and txids.dat after step 5" $
    builtIndex id blocksFolder $ \_ events ->
      milestones events `shouldBe` [Done ScanStep True, Done SpendersStep True, Gone SpendRecords, Done TxidsStep True, Gone IdStarts, Done AddressesStep True]
  it "tells each part of each step once, from 1 to the count of the parts that it tells" $
    builtIndex (\settings -> settings {processors = Just 1}) blocksFolder $ \_ events ->
      [(step, done == [1 .. length done] && parts == [length done]) | (step, done, parts) <- progress events]
        `shouldBe` [(ScanStep, True), (SpendersStep, True), (TxidsStep, True), (AddressesStep, True)]
  it "counts a part of step 2 for each of the 5 block files" $
    builtIndex id blocksFolder $ \_ events ->
      [parts | (ScanStep, _, parts) <- progress events] `shouldBe` [[5]]
  it "gives each of the 4 steps the 2 processors of the settings, and no more memory than the build read" $
    builtIndex id blocksFolder $ \_ events ->
      [(cores, bytes <= budget) | MachineRead (Machine _ budget _) <- events, Started _ (Machine cores bytes _) <- events]
        `shouldBe` replicate 4 (2, True)
  it "does nothing when the manifest is there" $
    builtIndex id blocksFolder $ \out _ -> do
      (result, events) <- wholeBuild (buildSettings out) blocksFolder
      (fmap (const ()) result, milestones events) `shouldBe` (Right (), [])
  it "writes the same index into the folder of the index as its build folder" $
    withFolderOf [] $ \out -> do
      (result, _) <- wholeBuild (buildSettings out) {folders = ScanFolders out out} blocksFolder
      fmap (const ()) result `shouldBe` Right ()
      BS.readFile (manifestPath out) `shouldReturn` manifest240
  it "leaves only the files of the index in the folder of the index, when it is the build folder too" $
    withFolderOf [] $ \out -> do
      _ <- wholeBuild (buildSettings out) {folders = ScanFolders out out} blocksFolder
      map fst <$> sizes out `shouldReturn` ["addresses", "addresses.keys", "blocks.dat", "manifest", "spenders.dat", "txids", "txids.keys", "txs.dat"]
  where
    sizes folder = mapM (\name -> (name,) . BS.length <$> BS.readFile (folder </> name)) . sort =<< listDirectory folder

-- | The memory that a build may use, from its setting.
memorySpec :: Spec
memorySpec = describe "the memory of firstBuild" $ do
  it "is enough at 256 MiB for the index of block 240, in a process that held 320 MiB of other memory before the build" $
    -- What the process held before the build is not the build's: a test
    -- process holds what the specs before it left
    holding (320 * mebibyte) . builtIndex (\settings -> settings {memory = Just (256 * mebibyte)}) blocksFolder $ \out _ ->
      BS.readFile (manifestPath (out </> "index")) `shouldReturn` manifest240
  it "is enough at 256 MiB for step 4, when the process grew by 320 MiB before it, as by what the steps before left" $
    -- Step 4 needs a few kilobytes here, and the build has them
    withFolderOf [] $ \out ->
      fmap (const ()) <$> grownAt (releaseOf IdStarts) (320 * mebibyte) (buildSettings out) {memory = Just (256 * mebibyte)} blocksFolder
        `shouldReturn` Right ()
  it "gives step 4 the budget less the memory that the caller reserved beside it, and the steps before it all of it" $
    builtIndex (\settings -> settings {reserved = 1024 * mebibyte}) blocksFolder $ \_ events ->
      [ (step, bytes <= budget - 1024 * mebibyte)
      | MachineRead (Machine _ budget _) <- events,
        Started step (Machine _ bytes _) <- events
      ]
        `shouldBe` [(ScanStep, False), (SpendersStep, False), (TxidsStep, False), (AddressesStep, True)]
  it "stops the build before any step when the setting is no more than what the map took: a setting of no memory" $
    withFolderOf [] $ \out -> do
      (result, events) <- wholeBuild (buildSettings out) {memory = Just 0} blocksFolder
      (either settingTaken (const Nothing) result, [step | Started step _ <- events]) `shouldBe` (Just 0, [])
  it "says what the build may use and what its map took, when the map leaves nothing to the steps" $
    -- 400 MiB and 530 MiB
    describeBuildFailure (MemoryTaken 419430400 555745280)
      `shouldBe` "The build may use 419430400 bytes of memory, and the map of the node's files took 555745280 bytes of them, which leaves nothing to the steps. Give the build more memory."
  it "says that block files without the first block are those of a pruned node or of another network" $
    describeBuildFailure (SurveyFailed (Unmapped NoFirstBlock))
      `shouldBe` "The node's block files do not hold the first block of the network: the node is pruned, or the files are those of another network."
  describe "stepMemory" $ do
    it "gives a step the budget less what the process grew by since the build read the machine" $
      -- 5,000 − 1,200
      stepMemory 5000 1200 0 `shouldBe` 3800
    it "gives a step the whole budget when the process gave memory back since" $
      stepMemory 5000 (-300) 0 `shouldBe` 5000
    it "gives a step no less than it needs at least, when the budget holds that" $
      -- 5,000 − 4,500 = 500 is less than 1,000
      stepMemory 5000 4500 1000 `shouldBe` 1000
    it "gives a step that needs more than the budget the whole budget" $
      stepMemory 5000 4500 6000 `shouldBe` 5000
    it "gives no memory to a step that needs none at least, when the process grew by more than the budget" $
      stepMemory 5000 6000 0 `shouldBe` 0
  where
    mebibyte = 1024 * 1024
    settingTaken = \case
      MemoryTaken setting _ -> Just setting
      _ -> Nothing

temporarySpec :: Spec
temporarySpec = describe "the temporary files of firstBuild" $ do
  it "are all deleted, with the build folder, when the index is complete" $
    builtIndex id blocksFolder $ \out _ ->
      doesDirectoryExist (out </> "build") `shouldReturn` False
  it "are all kept when the settings say so" $
    builtIndex (\settings -> settings {temporaryFiles = KeepTemporaryFiles}) blocksFolder $ \out _ -> do
      let folders = foldersIn out
      (,) <$> mapM (doesDirectoryExist . kindFolder folders) [Spends, Fundings, Histories] <*> mapM doesFileExist [txIdsFile folders, unspentFile folders]
        `shouldReturn` ([True, True, True], [True, True])
  it "are not deleted when kept: the build tells no part as deleted" $
    builtIndex (\settings -> settings {temporaryFiles = KeepTemporaryFiles}) blocksFolder $ \_ events ->
      [milestone | milestone@(Gone _) <- milestones events] `shouldBe` []
  it "that a complete build kept are deleted by a later run that is told to delete them, which does nothing else" $
    builtIndex (\settings -> settings {temporaryFiles = KeepTemporaryFiles}) blocksFolder $ \out _ -> do
      (_, events) <- wholeBuild (buildSettings out) blocksFolder
      milestones events `shouldBe` []
      doesDirectoryExist (out </> "build") `shouldReturn` False

-- | Where a build can stop: at the start of each step, inside it, at its
-- end, and after a part of the files of step 2 is deleted.
stopSpec :: Spec
stopSpec = describe "a firstBuild that stops and starts again" $ do
  it "runs again only the steps after the last that was complete, and the step that stopped" $
    forM_ stops $ \(name, matches, again) ->
      withFolderOf [] $ \out -> do
        stoppedAt matches (buildSettings out) blocksFolder
        (_, events) <- wholeBuild (buildSettings out) blocksFolder
        (name, worked events) `shouldBe` (name, again)
  it "ends with the same index as a build that did not stop, wherever it stopped" $
    builtIndex id blocksFolder $ \reference _ -> do
      expected <- mapM (\name -> BS.readFile (reference </> "index" </> name)) indexNames
      forM_ stops $ \(name, matches, _) ->
        withFolderOf [] $ \out -> do
          stoppedAt matches (buildSettings out) blocksFolder
          _ <- wholeBuild (buildSettings out) blocksFolder
          files <- mapM (\file -> BS.readFile (out </> "index" </> file)) indexNames
          (name, files == expected) `shouldBe` (name, True)
  it "scans again, and builds everything again, when a step that is not complete needs the spend records that the build deleted" $
    withFolderOf [] $ \out -> do
      stoppedAt (releaseOf SpendRecords) (buildSettings out) blocksFolder
      -- A new version of step 3 has a marker of another version
      removeFile (spendersMarkerFile (foldersIn out))
      (result, events) <- wholeBuild (buildSettings out) blocksFolder
      fmap (const ()) result `shouldBe` Right ()
      milestones events
        `shouldBe` [Done ScanStep False, Again (InputGone SpendersStep SpendRecords), Done ScanStep True, Done SpendersStep True, Gone SpendRecords, Done TxidsStep True, Gone IdStarts, Done AddressesStep True]
  where
    stops :: [(String, Event -> Bool, [Step])]
    stops =
      [ ("at the start of step 2", startOf ScanStep, [ScanStep, SpendersStep, TxidsStep, AddressesStep]),
        ("inside step 2", firstPartOf ScanStep, [ScanStep, SpendersStep, TxidsStep, AddressesStep]),
        ("at the end of step 2", endOf ScanStep, [SpendersStep, TxidsStep, AddressesStep]),
        ("inside step 3", firstPartOf SpendersStep, [SpendersStep, TxidsStep, AddressesStep]),
        ("at the end of step 3", endOf SpendersStep, [TxidsStep, AddressesStep]),
        ("after the spend records are deleted", releaseOf SpendRecords, [TxidsStep, AddressesStep]),
        ("inside step 5", firstPartOf TxidsStep, [TxidsStep, AddressesStep]),
        ("at the end of step 5", endOf TxidsStep, [AddressesStep]),
        ("after txids.dat is deleted", releaseOf IdStarts, [AddressesStep]),
        ("inside step 4", firstPartOf AddressesStep, [AddressesStep]),
        ("at the end of step 4", endOf AddressesStep, [])
      ]
    indexNames = ["addresses", "addresses.keys", "blocks.dat", "manifest", "spenders.dat", "txids", "txids.keys", "txs.dat"]

-- | The chain that a build keeps when it starts again.
chainSpec :: Spec
chainSpec = describe "the chain of a firstBuild that starts again" $ do
  it "is the chain of the first start when the node has more blocks since, even after a stop inside step 2" $
    forM_ [firstPartOf ScanStep, endOf ScanStep, endOf SpendersStep] $ \matches ->
      withFolderOf [] $ \out -> do
        -- The first start sees block 127 as the best block of the node
        stoppedAt matches (buildSettings out) {bestBlock = Just block127} blocksFolder
        _ <- wholeBuild (buildSettings out) blocksFolder
        BS.take 35 <$> BS.readFile (manifestPath (out </> "index"))
          `shouldReturn` "haskoin-store-manifest 2\nheight 127"
  it "leaves out the last blocks of the chain of the node when it starts: 100 below block 240 is block 140" $
    builtIndex (\settings -> settings {unsettledBlocks = 100}) blocksFolder $ \out _ ->
      BS.take 35 <$> BS.readFile (manifestPath (out </> "index"))
        `shouldReturn` "haskoin-store-manifest 2\nheight 140"
  it "is the chain of now, and every step runs again, when the node's files do not hold the chain of the marker of step 2" $
    withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \short ->
      withFolderOf [] $ \out -> do
        stoppedAt (endOf ScanStep) (buildSettings out) blocksFolder
        (_, events) <- wholeBuild (buildSettings out) short
        take 2 (milestones events) `shouldBe` [Again ChainLeft, Done ScanStep True]
  it "is the same chain, scanned again, when the node's files hold its blocks at other places, as after a reindex" $
    withFolderOf regtestFiles $ \copy ->
      withFolderOf [] $ \out -> do
        stoppedAt (endOf SpendersStep) (buildSettings out) copy
        reindexed copy
        (result, events) <- wholeBuild (buildSettings out) copy
        (milestones events, fmap (const ()) result)
          `shouldBe` ([Again BlocksMoved, Done ScanStep True, Done SpendersStep True, Gone SpendRecords, Done TxidsStep True, Gone IdStarts, Done AddressesStep True], Right ())
  where
    block127 = blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1"
