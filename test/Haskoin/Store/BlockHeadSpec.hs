{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The row of a block without its ids, and the chunks of 256 ids that
-- hold them, held to the block that they come from: what is written reads
-- back, and the head with the ids of its chunks is the block.
module Haskoin.Store.BlockHeadSpec (spec) where

import Data.ByteString qualified as B
import Data.Bytewise (decode, encode)
import Haskoin (Net (..), Satoshi (..))
import Haskoin.Store.BlockHead (headOf, txIdChunk, withTxIds)
import Haskoin.Store.Data
import Haskoin.Store.Database.Types (TxIdChunk (..), chunkTxIds, chunkTxIdsIn, txIdChunks)
import Haskoin.Util.Arbitrary
import Test.Hspec
import Test.QuickCheck
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

spec :: Spec
spec = describe "the row of a block" $ do
  it "reads back, and is the block with the ids of its chunks" $
    forAll arbitraryBlockData $ \b -> do
      decode (encode (headOf 7 b)) `shouldBe` Right (headOf 7 b)
      let chunks = txIdChunks b.txs
      ids <- either fail (return . concat) (mapM (chunkTxIds . snd) chunks)
      withTxIds (headOf 7 b) ids `shouldBe` b
  it "has its ids in chunks of 256, numbered from 0, the last one shorter" $ do
    let ids n = take n (unGen (infiniteListOf arbitraryTxHash) (mkQCGen 8) 30)
    [length (txIdChunks (ids n)) | n <- [0, 1, 255, 256, 257, 600]] `shouldBe` [0, 1, 1, 1, 2, 3]
    map fst (txIdChunks (ids 600)) `shouldBe` [0, 1, 2]
    [B.length bytes `div` 32 | (_, TxIdChunk bytes) <- txIdChunks (ids 600)] `shouldBe` [txIdChunk, txIdChunk, 88]
  it "reads any span of a chunk as the whole chunk has it, and refuses one past its end" $ do
    let ids = take 300 (unGen (infiniteListOf arbitraryTxHash) (mkQCGen 9) 30)
    c <- case txIdChunks ids of
      (_, c) : _ -> return c
      [] -> fail "no chunk of 300 ids"
    sequence_
      [ chunkTxIdsIn from n c `shouldBe` Right (take n (drop from ids))
      | (from, n) <- [(0, 0), (0, 1), (0, 256), (5, 10), (255, 1), (100, 156)]
      ]
    chunkTxIdsIn 250 7 c `shouldSatisfy` either (const True) (const False)
  it "refuses a chunk whose bytes are not whole ids" $
    chunkTxIds (TxIdChunk (B.replicate 33 0)) `shouldSatisfy` either (const True) (const False)

arbitraryBlockData :: Gen (BlockData 'BtcRegTest)
arbitraryBlockData =
  BlockData
    <$> arbitrary
    <*> arbitrary
    <*> oneof [choose (0, 2 ^ (31 :: Int)), choose (2 ^ (31 :: Int), 2 ^ (100 :: Int))]
    <*> arbitraryBlockHeader
    <*> arbitrary
    <*> arbitrary
    <*> oneof [listOf arbitraryTxHash, vectorOf 300 arbitraryTxHash]
    <*> (Satoshi <$> arbitrary)
    <*> (Satoshi <$> arbitrary)
    <*> (Satoshi <$> arbitrary)
