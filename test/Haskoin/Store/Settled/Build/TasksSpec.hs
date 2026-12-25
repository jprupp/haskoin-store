-- | The threads and the shared memory of the steps of the first build:
-- the order in which jobs are admitted, what the jobs answer, and a
-- room that is waited for, borrowed from and given back to.
module Haskoin.Store.Settled.Build.TasksSpec (spec) where

import Control.Concurrent.Async (async, asyncThreadId, poll, wait)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (ErrorCall (..), throwIO, try)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Monoid (Sum (..))
import GHC.Conc (BlockReason (..), ThreadStatus (..))
import Haskoin.Store.Integration.Backoff (blockedWithin)
import Haskoin.Store.Settled.Build.Tasks
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  describe "inThreads" $ do
    it "admits the jobs one at a time, in the order of the list, with 4 threads" $ do
      admitted <- newIORef []
      _ <-
        inThreads
          4
          [1 .. 200 :: Int]
          (\job -> atomicModifyIORef' admitted (\jobs -> (job : jobs, ())))
          ($ ())
          (\() _ -> pure ())
      reverse <$> readIORef admitted `shouldReturn` [1 .. 200]
    it "runs each job once, and joins what the jobs answer" $ do
      (ran, Sum total) <- inThreads 3 [1 .. 100 :: Int] (const (pure ())) ($ ()) (\() job -> pure ([job], Sum job))
      -- 100 × 101 / 2
      (sort ran, total) `shouldBe` ([1 .. 100], 5050)
    it "gives each thread what the action of its own gives, for all its jobs" $ do
      owners <-
        inThreads
          2
          [1 .. 50 :: Int]
          (const (pure ()))
          (\thread -> thread ("own" :: String))
          (\own _ -> pure [own])
      owners `shouldBe` replicate 50 "own"
    it "answers nothing for no job" $
      inThreads 4 ([] :: [Int]) (const (pure ())) ($ ()) (\() job -> pure [job]) `shouldReturn` []
    it "runs with one thread when it is asked for none" $
      inThreads 0 [1, 2, 3 :: Int] (const (pure ())) ($ ()) (\() job -> pure [job]) `shouldReturn` [1, 2, 3]
    it "ends with the exception of a job that throws" $ do
      result <-
        try
          ( inThreads
              3
              [1 .. 20 :: Int]
              (const (pure ()))
              ($ ())
              (\() job -> if job == 7 then throwIO (ErrorCall "job 7") else pure [job])
          )
      result `shouldBe` Left (ErrorCall "job 7")

  describe "inOrder" $ do
    it "uses what the jobs give in the order of the list, whichever job ends first" $ do
      used <- newIORef []
      later <- newEmptyMVar
      -- the first job ends after the second one has
      let make job = case job :: Int of
            1 -> job <$ takeMVar later
            2 -> job <$ putMVar later ()
            _ -> pure job
      inOrder 2 [1 .. 50] (const (pure ())) make (\job -> atomicModifyIORef' used (\jobs -> (job : jobs, ())))
      reverse <$> readIORef used `shouldReturn` [1 .. 50]
    it "ends when each result holds memory until it is used, and the room has the memory of one" $ do
      room <- newRoom 10
      timeout ending (inOrder 4 [1 .. 50 :: Int] (const (takeRoom room 10)) pure (const (giveRoom room 10)))
        `shouldReturn` Just ()
    it "ends with the exception of a job that throws" $ do
      let make job = if job == 7 then throwIO (ErrorCall "job 7") else pure job
      result <- try (inOrder 2 [1 .. 20 :: Int] (const (pure ())) make (const (pure ())))
      result `shouldBe` Left (ErrorCall "job 7")

  describe "a room" $ do
    it "gives bytes at once when it has them" $ do
      room <- newRoom 10
      timeout ending (takeRoom room 4 >> takeRoom room 6) `shouldReturn` Just ()
    it "makes the one who takes more bytes than it has wait, and gives them when they are given back" $ do
      room <- newRoom 10
      takeRoom room 4
      taker <- async (takeRoom room 7)
      -- it waits in its transaction, not having taken
      blocked <- blockedWithin 60 [BlockedOnSTM] (asyncThreadId taker)
      early <- fmap (const ()) <$> poll taker
      (blocked, early) `shouldBe` (Just (ThreadBlocked BlockedOnSTM), Nothing)
      giveRoom room 1
      timeout ending (wait taker) `shouldReturn` Just ()
    it "has its bytes back after withRoom, also when the action throws" $ do
      room <- newRoom 10
      result <- try (withRoom room 10 (throwIO (ErrorCall "stop")))
      result `shouldBe` (Left (ErrorCall "stop") :: Either ErrorCall ())
      timeout ending (takeRoom room 10) `shouldReturn` Just ()
  where
    -- Ten seconds: the time within which a take that must not wait for
    -- ever ends, on a slow machine too, or during a pause of the
    -- collector. A take that waits for ever does not end in it either.
    ending = 10000000
