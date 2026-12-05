-- | The alarm: a sleep in the system that a ring cuts short, with no ring
-- lost before the sleep, and that an exception ends at once.
module Haskoin.Store.AlarmSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, cancel, wait, waitCatch)
import Data.Either (isLeft)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Store.Alarm (newAlarm, ring, sleepFor)
import Test.Hspec

spec :: Spec
spec = describe "the alarm" $ do
  it "sleeps its time when nothing rings it" $ do
    a <- newAlarm
    (woke, took) <- timed (sleepFor a 200000)
    (woke, took >= 200000, took < 1000000) `shouldBe` (False, True, True)

  it "ends a sleep at the ring of another thread" $ do
    a <- newAlarm
    sleeper <- async (timed (sleepFor a 5000000))
    threadDelay 100000
    ring a
    (woke, took) <- wait sleeper
    (woke, took < 2000000) `shouldBe` (True, True)

  it "keeps a ring that comes before the sleep, and rings before one are one" $ do
    a <- newAlarm
    ring a
    ring a
    (woke, took) <- timed (sleepFor a 5000000)
    (woke, took < 1000000) `shouldBe` (True, True)
    -- the ring was taken: the next sleep runs its time
    timed (sleepFor a 100000) >>= (`shouldBe` False) . fst

  it "ends a sleep at once when its thread is cancelled" $ do
    a <- newAlarm
    sleeper <- async (sleepFor a 10000000)
    threadDelay 100000
    (r, took) <- timed (cancel sleeper >> waitCatch sleeper)
    (isLeft r, took < 2000000) `shouldBe` (True, True)

-- | What an action gave, and the microseconds that it took.
timed :: IO a -> IO (a, Int)
timed act = do
  t0 <- getMonotonicTimeNSec
  x <- act
  t1 <- getMonotonicTimeNSec
  return (x, fromIntegral ((t1 - t0) `div` 1000))
