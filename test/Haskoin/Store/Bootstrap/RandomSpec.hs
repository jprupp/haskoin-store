-- | The bootstrap on made-up chains against the model: random blocks with
-- spends of earlier blocks and of their own block, outputs that can never
-- be spent, scripts of every form that an undo record stores, in several
-- block files. What the join and the coins step find with no order must be
-- what a replay in order finds.
module Haskoin.Store.Bootstrap.RandomSpec (spec) where

import Control.Monad (forM)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Haskoin (btcRegTest)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Chains (chain, script, writeChain)
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck hiding (replay)
import Test.QuickCheck.Monadic (assert, monadicIO, monitor, run)

spec :: Spec
spec = describe "bootstrap of made-up chains" . modifyMaxSuccess (const 12) $
  it "leaves the coins of a replay in order, whatever the blocks spend" $
    -- blind: a chain that fails is not printed, only what differs
    property . forAllBlind (choose (1, 40) >>= chain script) $ \made -> monadicIO $ do
      (expected, found) <- run . withFolderOf [] $ \node -> withFolderOf [] $ \out -> do
        writeChain node made
        let settings =
              Settings
                { net = btcRegTest,
                  -- a folder written here, as a node writes it
                  source = stillFolder node,
                  indexDir = out </> "index",
                  buildDir = out </> "build",
                  dbDir = out </> "db",
                  processors = Just 2,
                  memory = Nothing,
                  margin = 0,
                  bestBlock = Nothing,
                  nodeCoins = Nothing,
                  keepTemporary = False
                }
        handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
        blocks <- forM (zip [1 ..] made) (\(h, (b, _)) -> pure (h, b))
        model <- either fail pure (replay btcRegTest handOver.height blocks)
        inDb <- coinsOfDb btcRegTest settings.dbDir
        pure
          ( (fromIntegral (length made), countOf model, True),
            (handOver.height, (handOver.coins, handOver.amount), sort inDb == Map.toAscList model)
          )
      monitor (counterexample (show (found, expected)))
      assert (found == expected)
