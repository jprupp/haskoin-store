-- | The handlers and cleanups of "Haskoin.Store.Exception": what stops a
-- thread from outside is not taken for an error, and a cleanup is not cut
-- short.
module Haskoin.Store.ExceptionSpec (spec) where

import Control.Concurrent (throwTo)
import Control.Concurrent.Async (AsyncCancelled (..), async, asyncThreadId, cancel, wait, waitCatch)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (ErrorCall (..), SomeException, fromException, throwIO, try)
import Control.Exception qualified as E
import Control.Monad (forM_, void)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import GHC.Conc (BlockReason (..), ThreadStatus (..))
import Haskoin.Store.Exception
import Haskoin.Store.Integration.Backoff (blockedWithin, sleepForever)
import System.Timeout (Timeout, timeout)
import Test.Hspec

spec :: Spec
spec = describe "exceptions" $ do
  describe "a handler for any error" $ do
    it "catches the errors of the code that it guards" $ do
      (broken `catchAny` \e -> return (show e)) `shouldReturn` "broken"
      handleAny (\e -> return (show e)) broken `shouldReturn` "broken"
      (either show id <$> tryAny broken) `shouldReturn` "broken"
      (either show id <$> tryAny (return "fine")) `shouldReturn` "fine"

    it "does not take a cancellation for an error" $
      forM_ guards $ \(name, guard) -> do
        started <- newEmptyMVar
        survived <- newIORef False
        a <- async $ do
          guard (putMVar started () >> asleep)
          writeIORef survived True
        takeMVar started
        cancel a
        ended <- waitCatch a
        (name, either fromException (const Nothing) ended) `shouldBe` (name, Just AsyncCancelled)
        (name,) <$> readIORef survived `shouldReturn` (name, False)

    it "does not take a timeout for an error" $ do
      expired <- timeoutException
      forM_ guards $ \(name, guard) -> do
        started <- newEmptyMVar
        caught <- newIORef (0 :: Int)
        -- what a loop that goes on after any error does, as those of the
        -- store do: were the timeout caught, this would go on
        a <- async (guard (putMVar started () >> asleep) >> modifyIORef' caught (+ 1))
        takeMVar started
        throwTo (asyncThreadId a) expired
        ended <- waitCatch a
        (name, either (fmap show . fromException @Timeout) (const Nothing) ended)
          `shouldBe` (name, Just (show expired))
        (name,) <$> readIORef caught `shouldReturn` (name, 0)

  describe "a cleanup" $ do
    it "runs to its end when the thread is stopped during it" $
      forM_ cleanups $ \(name, with) -> do
        cleaning <- newEmptyMVar
        go <- newEmptyMVar
        finished <- newIORef False
        -- the cleanup waits, which is where an exception would get in
        let cleanup = putMVar cleaning () >> takeMVar go >> writeIORef finished True
        a <- async (void (try @ErrorCall (with cleanup)))
        takeMVar cleaning
        -- the stop waits for the cleanup to end; a cleanup that the stop
        -- cuts short has ended the thread instead
        stopping <- async (cancel a)
        held <- blockedWithin 10 [BlockedOnException] (asyncThreadId stopping)
        putMVar go ()
        wait stopping
        (name, held) `shouldBe` (name, Just (ThreadBlocked BlockedOnException))
        (name,) <$> readIORef finished `shouldReturn` (name, True)

    it "runs when the thread is stopped during the action" $ do
      let stopped with = do
            started <- newEmptyMVar
            cleaned <- newIORef False
            a <- async (with (putMVar started () >> asleep) (writeIORef cleaned True))
            takeMVar started
            cancel a
            ended <- waitCatch a
            either fromException (const Nothing) ended `shouldBe` Just AsyncCancelled
            readIORef cleaned `shouldReturn` True
      stopped (\action cleanup -> bracket (return ()) (const cleanup) (const action))
      stopped (\action cleanup -> bracket_ (return ()) cleanup action)
      stopped finally
      stopped onException

    it "runs after an action that worked, unless it is only for failures" $ do
      ran <- newIORef (0 :: Int)
      let cleanup = modifyIORef' ran (+ 1)
      bracket (return 'a') (const cleanup) return `shouldReturn` 'a'
      bracket_ (return ()) cleanup (return 'b') `shouldReturn` 'b'
      (return 'c' `finally` cleanup) `shouldReturn` 'c'
      readIORef ran `shouldReturn` 3
      (return 'd' `onException` cleanup) `shouldReturn` 'd'
      readIORef ran `shouldReturn` 3

    it "leaves the error of the action to be thrown when it fails too" $ do
      let failing = throwIO (ErrorCall "cleanup") :: IO ()
      try (bracket (return ()) (const failing) (const broken)) `shouldReturn` Left (ErrorCall "broken")
      try (bracket_ (return ()) failing broken) `shouldReturn` Left (ErrorCall "broken")
      try (broken `finally` failing) `shouldReturn` Left (ErrorCall "broken")
      try (broken `onException` failing) `shouldReturn` Left (ErrorCall "broken")
      -- with nothing else to say, its own error is thrown
      try (return () `finally` failing) `shouldReturn` Left (ErrorCall "cleanup")
      try (bracket_ (return ()) failing (return ())) `shouldReturn` Left (ErrorCall "cleanup")
  where
    broken = throwIO (ErrorCall "broken") :: IO String
    -- a wait that only an exception ends
    asleep = sleepForever
    -- the exception that a 'timeout' throws, kept as it passes, to throw
    -- when the test says so
    timeoutException = do
      kept <- newEmptyMVar
      -- masked, so that the timeout gets in only at the wait, with the
      -- handler in place, however short it is
      _ <- E.mask_ (timeout 1 (asleep `catchAll` \e -> putMVar kept e >> throwIO e))
      e <- takeMVar kept
      maybe (fail ("not a timeout: " <> show e)) return (fromException @Timeout e)
    -- every exception, also those from outside, which 'catchAny' leaves
    catchAll :: IO a -> (SomeException -> IO a) -> IO a
    catchAll = E.catch
    -- each way of going on after any error
    guards :: [(String, IO () -> IO ())]
    guards =
      [ ("catchAny", \action -> action `catchAny` \_ -> return ()),
        ("handleAny", handleAny (\_ -> return ())),
        ("tryAny", void . tryAny)
      ]
    -- each way of running a cleanup, reached without the thread being
    -- stopped: after an action that worked, or one that failed
    cleanups :: [(String, IO () -> IO ())]
    cleanups =
      [ ("bracket", \cleanup -> bracket (return ()) (const cleanup) return),
        ("bracket_", \cleanup -> bracket_ (return ()) cleanup (return ())),
        ("finally", \cleanup -> return () `finally` cleanup),
        ("onException", \cleanup -> void broken `onException` cleanup)
      ]
