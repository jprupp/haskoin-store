{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The chain of a first build, in the map of the regtest folder, whose
-- best chain has 241 blocks. Block 127 is the last block of the first
-- block file.
--
-- The digests of the places were computed from @files.json@ and
-- @chain.json@ with Python, with no code of the indexer: for each block
-- from height 0, the number of its block file, its offset and its size,
-- then the same for its undo record, or three zeros for block 0, each
-- in 4 bytes, least significant byte first, and the SHA-256 of it all.
module Haskoin.Store.Settled.Build.TipSpec (spec) where

import Data.ByteString (ByteString)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Block.Common (BlockHash)
import Haskoin.Store.Settled.Build.ScanFiles (Marker (..))
import Haskoin.Store.Settled.Build.Tip
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.Node.BlocksFolder (Survey (..))
import Haskoin.Validation.NodeFiles.ChainMap (ChainBlock (..), ChainMap, LinkedBlock (..), MapError (..), chainLength, chainTip)
import Haskoin.Store.Settled.RegtestData (blocksFolder)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Settled.RegtestReads (surveyOf)
import Haskoin.Store.Settled.Scan.Plan (chainEnd)
import Test.Hspec

spec :: Spec
spec = beforeAll (surveyOf blocksFolder) $ do
  describe "markedChain" $ do
    it "gives the chain that ends with the block of the marker, block 127, and not the best chain of the files" $ \survey ->
      fmap ends (markedChain (markerOf 127 block127 places127) survey.tree survey.pairing)
        `shouldBe` Right (128, 127, block127)
    it "gives the best chain of the files when the marker names its tip" $ \survey ->
      fmap ends (markedChain (markerOf 240 block240 places240) survey.tree survey.pairing)
        `shouldBe` Right (241, 240, block240)
    it "gives no chain for a marker whose block is not in the files" $ \survey ->
      fmap ends (markedChain (markerOf 240 unknown places240) survey.tree survey.pairing)
        `shouldBe` Left (TipGone (UnknownTip unknown))
    it "gives no chain for a marker whose places are not those of the files, as after a reindex" $ \survey ->
      fmap ends (markedChain (markerOf 240 block240 places127) survey.tree survey.pairing)
        `shouldBe` Left PlacesMoved

  describe "chainPlaces" $ do
    it "gives the digest of the places of the 241 blocks of the best chain" $ \survey ->
      chainPlaces (buildChain Nothing survey.tree survey.pairing) `shouldBe` places240
    it "gives the digest of the places of the 128 blocks to block 127" $ \survey ->
      fmap chainPlaces (markedChain (markerOf 127 block127 places127) survey.tree survey.pairing) `shouldBe` Right places127

  describe "buildChain" $ do
    it "is the chain of the marker when there is one: the build goes on to block 127, whatever the node has since" $ \survey ->
      ends (buildChain (Just (markerOf 127 block127 places127)) survey.tree survey.pairing) `shouldBe` (128, 127, block127)
    it "is the best chain of the files when there is no marker: the build starts" $ \survey ->
      ends (buildChain Nothing survey.tree survey.pairing) `shouldBe` (241, 240, block240)
    it "is the best chain of the files when the block of the marker is not in the files any more" $ \survey ->
      ends (buildChain (Just (markerOf 240 unknown places240)) survey.tree survey.pairing) `shouldBe` (241, 240, block240)

  describe "settledChain" $ do
    it "leaves out the last 100 blocks of the best chain: 141 blocks, to block 140" $ \survey ->
      fmap ends (settledChain 100 Nothing survey.tree survey.pairing) `shouldBe` Right (141, 140, block140)
    it "leaves out nothing for no unsettled block" $ \survey ->
      fmap ends (settledChain 0 Nothing survey.tree survey.pairing) `shouldBe` Right (241, 240, block240)
    it "counts from the best block that the node gives: 100 below block 127 is block 27" $ \survey ->
      fmap ends (settledChain 100 (Just block127) survey.tree survey.pairing) `shouldBe` Right (28, 27, block27)
    it "gives the first block alone when the chain has fewer blocks than it leaves out" $ \survey ->
      fmap ends (settledChain 1000 Nothing survey.tree survey.pairing) `shouldBe` Right (1, 0, block0)
    it "gives no chain for a best block that is not in the files" $ \survey ->
      fmap ends (settledChain 100 (Just unknown) survey.tree survey.pairing) `shouldBe` Left (UnknownTip unknown)
  where
    -- The count of the blocks of a chain, and the height and the hash
    -- of its last block
    ends :: ChainMap -> (Int, Int, BlockHash)
    ends chain = let (height, hash) = chainEnd btcRegTest chain in (chainLength chain, fromIntegral height, hash)
    block0 = blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
    block27 = blockHash "4720f83d1e6402e960ba85e8f5a08c12150d1327a93cc76648118854911a7fcb"
    block127 = blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1"
    block140 = blockHash "552032575edbf9d7f55b82b7143340b1c1ef41540ddf0ae0216c6243365e71ec"
    block240 = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"
    unknown = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    places127 = hex "bfefe3f141ed5b793bb8b73b3be35d7722f637c2d283517a7678f170432ea6a1"
    places240 = hex "e83b7554dfca510e713f3051255cf24105e7f2aece6a6b755ee3bb0f6edd7496"
    -- A marker of a step 2 that ended with this block: only its tip and
    -- its places are read
    markerOf :: Int -> BlockHash -> ByteString -> Marker
    markerOf height hash places =
      Marker
        { tipHeight = fromIntegral height,
          tipHash = hash,
          places,
          transactions = 0,
          inputs = 0,
          outputs = 0,
          heightRanges = VU.fromList [0],
          spendCounts = VU.fromList [0],
          fundingCounts = VU.fromList [0],
          historyCounts = VU.fromList [0],
          idBuckets = 1,
          released = []
        }
