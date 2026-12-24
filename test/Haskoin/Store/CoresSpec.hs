-- | The sharing of a list among the threads of a request
-- ("Haskoin.Store.Cores"): who works on it, in what order it comes back,
-- and that nothing of it runs on after it.
module Haskoin.Store.CoresSpec (spec) where

import Control.Concurrent (ThreadId, myThreadId)
import Control.Concurrent.Async (Async, async, cancel, waitCatch)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (ErrorCall (..), evaluate, throwIO, try)
import Control.Monad (replicateM_, void)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (nub, sort)
import GHC.Conc (BlockReason (..))
import Haskoin.Store.Cores
import Haskoin.Store.Exception (bracket_, finally)
import Haskoin.Store.Integration.Backoff (blockedWithin, sleepForever)
import Test.Hspec
import Test.QuickCheck (NonNegative (..), Positive (..), property)

spec :: Spec
spec = describe "a list shared among cores" $ do
  it "comes back in its order, whatever its length and the grain" $
    property $ \(NonNegative n) (Positive least) (Positive size) (Positive most) -> do
      let items = take n [0 :: Int ..]
      fan <- newFan most
      concat <$> shared fan Grain {least, size} (mapM evaluate) items `shouldReturn` items

  it "is worked on by the caller and by another thread at once" $ do
    fan <- newFan 4
    caller <- myThreadId
    threads <- meeting fan
    threads `shouldContain` [caller]
    length (nub threads) `shouldBe` 2

  it "is worked on whole by the caller when it is short" $ do
    fan <- newFan 4
    caller <- myThreadId
    shared fan Grain {least = 4, size = 1} withThread [1, 2, 3]
      `shouldReturn` [(caller, [1, 2, 3])]

  it "is worked on whole by the caller when no core is left" $ do
    fan <- newFan 2
    let inner _ = do
          me <- myThreadId
          (== [(me, [1, 2, 3])]) <$> shared fan ones withThread [1, 2, 3]
    -- the outer list has both threads for as long as it is worked on
    shared fan ones inner [1 :: Int, 2] `shouldReturn` [True, True]

  it "throws the error of the first chunk that failed, and begins no other" $ do
    fan <- newFan 2
    begun <- newIORef []
    second <- newEmptyMVar
    let work xs = do
          atomicModifyIORef' begun (\earlier -> (xs <> earlier, ()))
          case xs of
            -- fails once the thread that failed at the second chunk has
            -- ended, or waits for this one
            [1] -> do
              other <- takeMVar second
              void (blockedWithin 60 [BlockedOnSTM] other)
              throwIO (ErrorCall "first")
            [2] -> (myThreadId >>= putMVar second) >> throwIO (ErrorCall "second")
            _ -> return ()
    try (shared fan ones work [1 :: Int .. 100]) `shouldReturn` Left (ErrorCall "first")
    sort <$> readIORef begun `shouldReturn` [1, 2]
    -- the threads are given back
    length . nub <$> meeting fan `shouldReturn` 2

  it "has stopped its helpers when the caller, stopped, leaves it" $ do
    fan <- newFan 4
    started <- newEmptyMVar
    running <- newIORef (0 :: Int)
    atTheEnd <- newEmptyMVar
    let count n = atomicModifyIORef' running (\k -> (k + n, ()))
        work _ = bracket_ (count 1) (count (-1)) (putMVar started () >> sleepForever)
    a <-
      async $
        shared fan ones work [1 :: Int .. 8]
          `finally` (readIORef running >>= putMVar atTheEnd)
    replicateM_ 4 (takeMVar started)
    cancel a
    takeMVar atTheEnd `shouldReturn` 0
    void (waitCatch (a :: Async [()]))
    length . nub <$> meeting fan `shouldReturn` 2

  describe "read ahead of a walk in order" $ do
    it "is used in its order, each item with what was made of it" $
      property $ \(NonNegative n) (Positive workers) (Positive window) -> do
        let items = take n [0 :: Int ..]
        used <- newIORef []
        ahead workers window (evaluate . (* 2)) (\a b -> modifyIORef' used ((a, b) :)) items
        reverse <$> readIORef used `shouldReturn` [(a, a * 2) | a <- items]

    it "is made on several threads at once" $ do
      one <- newEmptyMVar
      two <- newEmptyMVar
      -- each waits for the other to be at work: one thread would not end it
      let make = \case
            1 -> putMVar one () >> readMVar two
            _ -> putMVar two () >> readMVar one
      ahead 2 2 make (\_ _ -> return ()) [1 :: Int, 2]

    it "holds no more items than its window" $ do
      held <- newIORef (0 :: Int)
      most <- newIORef 0
      let make _ = do
            n <- atomicModifyIORef' held (\n -> (n + 1, n + 1))
            atomicModifyIORef' most (\m -> (max m n, ()))
          use _ _ = atomicModifyIORef' held (\n -> (n - 1, ()))
      ahead 4 3 make use [1 :: Int .. 1000]
      readIORef most >>= (`shouldSatisfy` (<= 3))

    it "throws the error of an item at its turn, once the ones before it are used" $ do
      failed <- newEmptyMVar
      used <- newIORef []
      let make = \case
            -- the first is made only after the third has failed
            1 -> readMVar failed
            3 -> putMVar failed () >> throwIO (ErrorCall "third")
            _ -> return ()
      try (ahead 3 3 make (\a _ -> modifyIORef' used (a :)) [1 :: Int .. 100])
        `shouldReturn` Left (ErrorCall "third")
      reverse <$> readIORef used `shouldReturn` [1, 2]
  where
    withThread xs = (,xs :: [Int]) <$> myThreadId

-- | Every list is long enough to share, in chunks of one item.
ones :: Grain
ones = Grain {least = 1, size = 1}

-- | The threads that worked on a list of two, each of which waits for the
-- other to be at work: one thread alone would not end it.
meeting :: Fan -> IO [ThreadId]
meeting fan = do
  one <- newEmptyMVar
  two <- newEmptyMVar
  let work = \case
        [1 :: Int] -> putMVar one () >> readMVar two
        _ -> putMVar two () >> readMVar one
  shared fan ones (\xs -> work xs >> myThreadId) [1, 2]
