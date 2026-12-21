{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The tool @haskoin-node-files@ ("NodeFilesTool", in
-- @tools\/node-files\/lib@) on the files of the regtest node of
-- @test\/data\/regtest@: its map against the node's own description of
-- the chain. Only small projections are compared: a hash, a count.
module Haskoin.Store.NodeFiles.ToolSpec (spec) where

import Control.Exception (SomeException, try)
import Data.Aeson (FromJSON (..), eitherDecodeFileStrict, withObject, (.:))
import Data.Either (isLeft)
import Data.Text (Text)
import Haskoin.Block.Common (BlockHash, hexToBlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.NodeFiles.ChainMap
import NodeFilesTool
import Test.Hspec

folder :: FilePath
folder = "test/data/regtest/blocks"

-- | A block of @chain.json@: its height and hash only.
data NodeBlock = NodeBlock {height :: Int, hash :: Text}

instance FromJSON NodeBlock where
  parseJSON = withObject "block" $ \o -> NodeBlock <$> o .: "height" <*> o .: "hash"

nodeChain :: IO [NodeBlock]
nodeChain = either fail pure =<< eitherDecodeFileStrict "test/data/regtest/chain.json"

-- | The hash of the node's best block.
nodeTip :: IO BlockHash
nodeTip = do
  chain <- nodeChain
  case reverse chain of
    b : _ -> maybe (fail "bad hash") pure (hexToBlockHash b.hash)
    [] -> fail "empty chain"

mapOf :: FilePath -> Maybe BlockHash -> IO (Folder 'BtcRegTest, Mapped)
mapOf dir tip = do
  f <- openFolder btcRegTest dir
  m <- buildMap f tip
  pure (f, m)

spec :: Spec
spec = describe "haskoin-node-files" $ do
  describe "map" $ do
    it "finds the node's chain, its stale blocks and every undo record" $ do
      (_, m) <- mapOf folder Nothing
      chain <- nodeChain
      tip <- nodeTip
      chainLength m.chain `shouldBe` length chain
      fmap (.block.hash) (chainTip m.chain) `shouldBe` Just tip
      length (staleBlocks m.chain) `shouldBe` 9
      length (aheadBlocks m.chain) `shouldBe` 0
      (m.counts.blockFiles, m.counts.undoFiles) `shouldBe` (5, 5)
      (m.counts.blockRecords, m.counts.undoRecords) `shouldBe` (250, 246)
      m.counts.recordsByOrder + m.counts.recordsByChecksum `shouldBe` 246
      (m.counts.doubts, m.counts.unmatched) `shouldBe` (0, 0)
    it "takes the chain to the tip it is given" $ do
      chain <- nodeChain
      let at40 = [b | b <- chain, b.height == 39]
      tip <- case at40 of
        b : _ -> maybe (fail "bad hash") pure (hexToBlockHash b.hash)
        [] -> fail "no block 39"
      (_, m) <- mapOf folder (Just tip)
      fmap (.block.hash) (chainTip m.chain) `shouldBe` Just tip
      chainLength m.chain `shouldBe` 40
      chainLength m.best `shouldBe` length chain
    it "refuses a tip that is not in the files" $ do
      tip <- maybe (fail "bad hash") pure (hexToBlockHash (mconcat (replicate 8 "00000001")))
      found <- try (mapOf folder (Just tip)) :: IO (Either SomeException (Folder 'BtcRegTest, Mapped))
      isLeft found `shouldBe` True
