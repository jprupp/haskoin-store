-- | The decision of a store that starts on a database: follow it, or wait
-- for the node ("Haskoin.Store.Prepare"), and
-- what @\/health@ says meanwhile ("Haskoin.Store.Web.Preparing"). Pure:
-- the runs against a node are in "Haskoin.Store.StartSpec".
module Haskoin.Store.PrepareSpec (spec) where

import Control.Monad (forM_)
import Data.Text qualified as T
import Haskoin (btcRegTest)
import Haskoin.Store.Data (BlockHealth (..), HealthCheck (..), NodeHealth (..), isOK)
import Haskoin.Store.Prepare
  ( DatabaseState (..),
    NodeState (..),
    PrepareStep (..),
    Preparing (..),
    prepareStep,
  )
import Haskoin.Store.Web.Preparing (PreparingWeb (..), preparingHealth)
import Test.Hspec

spec :: Spec
spec = describe "Haskoin.Store.Prepare" $ do
  describe "prepareStep" $ do
    it "follows a database that has data, whatever its node does" $
      forM_ [(d, h) | d <- [False, True], h <- heights] $ \(download, h) ->
        prepareStep HasData (NodeState download h) `shouldBe` FollowData
    it "waits for a node in its initial download, with an empty database, whatever its height" $
      forM_ heights $ \h ->
        prepareStep EmptyDatabase (NodeState True h) `shouldBe` WaitForNode
    it "follows from the genesis block with an empty database, whatever the height of its node" $
      forM_ heights $ \h ->
        prepareStep EmptyDatabase (NodeState False h) `shouldBe` FollowFromGenesis
  describe "preparingHealth" $
    it "fails, and says what the store does and how far its node is" $ do
      let web =
            PreparingWeb
              { net = btcRegTest,
                version = "test",
                embedded = True,
                maxLaggingBlocks = 3,
                blockTimeout = 7200,
                txTimeout = 600,
                maxPendingTxs = 100,
                tls = Nothing
              }
          p = Preparing {doing = "waiting for its node", rpc = True, synced = False, headers = Just 812}
          health = preparingHealth web 2000000000 p
      isOK health `shouldBe` False
      health.blocks.headers `shouldBe` Just 812
      fmap (\n -> (n.rpc, n.zmq, n.synced, n.embedded)) health.node `shouldBe` Just (True, False, False, True)
      (health.node >>= (.stop)) `shouldSatisfy` maybe False ("waiting for its node" `T.isSuffixOf`)
  where
    heights = [0, 1, 144, 925301, maxBound]
