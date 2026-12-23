-- | The runs of an action that calls share ("Haskoin.Store.Web.Config"),
-- when a caller is killed. Every wait is for an event: a run says that it
-- started and ends when told to, and a caller waits when its thread is
-- blocked.
module Haskoin.Store.Web.ConfigSpec (spec) where

import Control.Concurrent (forkIO, killThread)
import Control.Concurrent.Async (Async, asyncThreadId, wait, waitCatch, withAsync)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (ErrorCall (..), throwIO)
import Control.Monad (join, void)
import Data.Either (isLeft)
import Data.IORef (atomicModifyIORef', newIORef)
import GHC.Conc (BlockReason (..), ThreadStatus (..))
import Haskoin.Store.Integration.Backoff (blockedWithin)
import Haskoin.Store.Web.Config (coalesced, newCoalesce)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "coalesced" . around_ bounded $ do
  it "gives the calls that come during a run the result of one next run" $ do
    runs <- newRuns
    withAsync runs.call $ \lead -> do
      runs.started `shouldReturn` 1
      withAsync runs.call $ \next -> withAsync runs.call $ \joined -> do
        mapM_ waiting [next, joined]
        runs.end (return ())
        wait lead `shouldReturn` 1
        runs.started `shouldReturn` 2
        runs.end (return ())
        mapM wait [next, joined] `shouldReturn` [2, 2]
  it "keeps the turn of a caller that is killed while it waits" $ do
    runs <- newRuns
    withAsync runs.call $ \lead -> do
      runs.started `shouldReturn` 1
      withAsync runs.call $ \next -> do
        waiting next
        withAsync runs.call $ \joined -> do
          waiting joined
          kill next
          runs.end (return ())
          wait lead `shouldReturn` 1
          runs.started `shouldReturn` 2
          runs.end (return ())
          wait joined `shouldReturn` 2
          isLeft <$> waitCatch next `shouldReturn` True
    runs.nextIs 3
  it "ends the run of a caller that is killed during it, for the others" $ do
    runs <- newRuns
    withAsync runs.call $ \lead -> do
      runs.started `shouldReturn` 1
      withAsync runs.call $ \next -> do
        waiting next
        withAsync runs.call $ \joined -> do
          waiting joined
          runs.end (return ())
          wait lead `shouldReturn` 1
          runs.started `shouldReturn` 2
          kill next
          runs.end (return ())
          wait joined `shouldReturn` 2
          isLeft <$> waitCatch next `shouldReturn` True
    runs.nextIs 3
  it "goes on after its first caller is killed during its run" $ do
    runs <- newRuns
    withAsync runs.call $ \lead -> do
      runs.started `shouldReturn` 1
      withAsync runs.call $ \next -> do
        waiting next
        kill lead
        runs.end (return ())
        isLeft <$> waitCatch lead `shouldReturn` True
        runs.started `shouldReturn` 2
        runs.end (return ())
        wait next `shouldReturn` 2
    runs.nextIs 3
  it "throws what a run throws to each of its callers, and goes on" $ do
    runs <- newRuns
    withAsync runs.call $ \lead -> do
      runs.started `shouldReturn` 1
      withAsync runs.call $ \next -> withAsync runs.call $ \joined -> do
        mapM_ waiting [next, joined]
        runs.end (return ())
        wait lead `shouldReturn` 1
        runs.started `shouldReturn` 2
        runs.end (throwIO (ErrorCall "the check failed"))
        wait next `shouldThrow` errorCall "the check failed"
        wait joined `shouldThrow` errorCall "the check failed"
    runs.nextIs 3
  where
    -- the events never fail to come: this bounds a hang
    bounded test = timeout 60000000 test >>= maybe (expectationFailure "the calls hang") return

-- | An action whose runs the test follows.
data Runs = Runs
  { -- | call the action, coalesced: the number of the run that answered
    call :: IO Int,
    -- | wait for a run to start: its number
    started :: IO Int,
    -- | let the run that is going end, with this
    end :: IO () -> IO (),
    -- | a call made now returns, from the run of this number
    nextIs :: Int -> Expectation
  }

newRuns :: IO Runs
newRuns = do
  once <- newCoalesce
  count <- newIORef 0
  starts <- newEmptyMVar
  gate <- newEmptyMVar :: IO (MVar (IO ()))
  let call = coalesced once $ do
        n <- atomicModifyIORef' count (\k -> (k + 1, k + 1))
        putMVar starts n
        join (takeMVar gate)
        return n
      started = takeMVar starts
      end = putMVar gate
      nextIs n = withAsync call $ \later -> do
        started `shouldReturn` n
        end (return ())
        wait later `shouldReturn` n
  return (Runs call started end nextIs)

-- | Wait until a call waits for a run.
waiting :: Async a -> Expectation
waiting a = blockedWithin 30 [BlockedOnMVar] (asyncThreadId a) `shouldReturn` Just (ThreadBlocked BlockedOnMVar)

-- | Throw to the thread of a call, as the web server does to that of a
-- client that went away, and wait until the call ended or the exception
-- waits for it.
kill :: Async a -> IO ()
kill a = do
  killer <- forkIO (killThread (asyncThreadId a))
  void (blockedWithin 30 [BlockedOnException] killer)
