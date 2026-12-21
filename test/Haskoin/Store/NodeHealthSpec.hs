module Haskoin.Store.NodeHealthSpec (spec) where

import Control.Monad (forM_)
import Data.Int (Int64)
import Data.Maybe (maybeToList)
import Data.Word (Word32)
import Haskoin (SomeNetwork (..), bch, bchRegTest, btc, btcRegTest)
import Haskoin.Store.NodeHealth (ageSince, headerSince, isRegtest, nodeSynced)
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = ageSpec >> nodeSyncedSpec

ageSpec :: Spec
ageSpec = describe "The age of the best block in the health of a store" $ do
  -- a block of testnet4 dated two hours ahead of the clock, as its miners
  -- date them, heard of at the time 'heard'
  let heard = 1700000000 :: Int64
      ahead = fromIntegral heard + 7200 :: Word32
      timeout = 7200 :: Int64
      age now = ageSince now (headerSince now ahead (Just heard))
  it "is nought when the store first hears of a block dated two hours ahead" $
    age heard `shouldBe` 0
  it "fails the timeout of a block that long after the store heard of it, not two hours later" $ do
    age (heard + timeout) `shouldBe` timeout
    age (heard + timeout + 1) `shouldSatisfy` (> timeout)
  -- after a restart the store first hears of its node's best block when it
  -- starts: the block's own time keeps an old tip old
  it "of an old tip, after a restart, is the tip's age, not the time since the start" $ do
    let tip = 1700000000 :: Word32
        start = fromIntegral tip + 86400
    ageSince start (headerSince start tip (Just start)) `shouldBe` 86400
    ageSince (start + 60) (headerSince (start + 60) tip (Just start)) `shouldBe` 86460
  it "counts from the block's time, before the store has heard its node's best block" $
    ageSince (heard + 30) (headerSince (heard + 30) (fromIntegral heard) Nothing) `shouldBe` 30
  -- the larger of the two ages: never younger than the block by its own
  -- time, so that a stale tip stays stale, and never younger than the
  -- time since the store heard of it, so that the checks fail on time
  it "is never negative, and the larger of the age by the block's time and the age since first sight" $
    property $ \(Positive now') (Positive time') (seen' :: Maybe (Positive Int64)) ->
      let now = now' :: Int64
          time = fromIntegral (time' :: Int64) :: Word32
          seen = fmap (\(Positive s) -> s) seen'
          a = ageSince now (headerSince now time seen)
       in a === maximum (0 : now - fromIntegral time : map (now -) (maybeToList seen))

nodeSyncedSpec :: Spec
nodeSyncedSpec = describe "Whether the node is synced, from its network and its download flag" $ do
  it "is always true on regtest, in a download or not" $
    forM_ [SomeNetwork btcRegTest, SomeNetwork bchRegTest] $ \(SomeNetwork net) ->
      forM_ [False, True] $ \ibd -> nodeSynced net ibd `shouldBe` True
  it "is out of the download on any other network" $
    forM_ [SomeNetwork btc, SomeNetwork bch] $ \(SomeNetwork net) -> do
      nodeSynced net True `shouldBe` False
      nodeSynced net False `shouldBe` True
  it "takes the two regtest networks and no other for regtest" $
    map
      (\(SomeNetwork net) -> isRegtest net)
      [SomeNetwork btcRegTest, SomeNetwork bchRegTest, SomeNetwork btc, SomeNetwork bch]
      `shouldBe` [True, True, False, False]
