-- | The indexer of xpubs: its decisions, as a pure function, and its queue,
-- its waits and its lock, with jobs run one by one on a clock that the tests
-- move by hand, and once with its own threads on the clock of the system.
module Haskoin.Store.XPub.IndexerSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, cancel, forConcurrently, link, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Monad (forM_, void)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Hashable (Hashable)
import Data.List (sort)
import Data.Maybe (fromMaybe)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Store.XPub.Indexer
import Haskoin.Store.XPub.Lock (Lock (..), Taken (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "the decision for a key that the cache does not have" $ do
    let s holder est room = Situation {expected = est, patience = 5, reach = 30, hasRoom = room, holder}
    it "takes nothing when another store holds the key, and retries from its lock" $ do
      decide (s (AnotherStore 7) 1 True) `shouldBe` RefuseNothing OtherStore 7
      decide (s (AnotherStore (-3)) 1 True) `shouldBe` RefuseNothing OtherStore 0
    it "joins the job of this store within the wait, whatever the room" $ do
      decide (s ThisStore 5 False) `shouldBe` Wait
      decide (s ThisStore 1 True) `shouldBe` Wait
    it "keeps the job of this store beyond the wait, and retries from the estimate" $ do
      decide (s ThisStore 6 True) `shouldBe` RefuseKeep 6
      decide (s ThisStore 60 False) `shouldBe` RefuseKeep 60
    it "takes nothing with a full queue, and retries at the horizon" $ do
      decide (s Nobody 1 False) `shouldBe` RefuseNothing QueueFull 30
      decide (s Nobody 60 False) `shouldBe` RefuseNothing QueueFull 30
    it "takes nothing beyond the horizon, and retries at the horizon" $
      decide (s Nobody 31 True) `shouldBe` RefuseNothing BeyondHorizon 30
    it "queues, locks and waits within the wait" $ do
      decide (s Nobody 5 True) `shouldBe` Wait
      decide (s Nobody 0 True) `shouldBe` Wait
    it "queues and locks, and retries from the estimate, within the horizon" $ do
      decide (s Nobody 6 True) `shouldBe` RefuseKeep 6
      decide (s Nobody 30 True) `shouldBe` RefuseKeep 30
    it "estimates a place in the queue from the median and the threads" $ do
      estimate 100 4 0 `shouldBe` 100
      estimate 100 4 4 `shouldBe` 200
      estimate 100 4 6 `shouldBe` 250
      estimate 100 1 3 `shouldBe` 400
    it "says Retry-After in whole seconds, at least one" $
      map retryAfter [0, 1, 999999, 1000000, 1000001, 4200000] `shouldBe` [1, 1, 1, 1, 2, 5]

  describe "the indexer" $ do
    it "runs one job for a key however many requests ask, and wakes them all when it is done" $ do
      t <- testbed settings
      answers <- withAsync (forConcurrently [1 .. 20 :: Int] (\_ -> asked t.indexer 'x')) $ \a -> do
        waiting t 20
        runNext t.indexer `shouldReturn` True
        runNext t.indexer `shouldReturn` False
        wait a
      -- each told that the cache has the key now, to read it there
      answers `shouldBe` replicate 20 Indexed
      readIORef t.ran `shouldReturn` "x"
      readIORef t.locks `shouldReturn` ["take x", "release x"]
      s <- indexerStats t.indexer
      (s.counts.done, s.counts.answered, s.waiting) `shouldBe` (1, 20, 0)

    it "goes on with a job after the requests that wait for it are refused" $ do
      t <- testbed settings
      gate <- newEmptyMVar
      writeIORef t.during (readMVar gate)
      r <- async (asked t.indexer 'x')
      waiting t 1
      job <- async (runNext t.indexer)
      waitFor (not . null <$> readIORef t.started)
      t.advance (settings.wait + 1)
      sweep t.indexer
      wait r >>= (`shouldSatisfy` refusedFor WaitedOut)
      putMVar gate ()
      wait job `shouldReturn` True
      readIORef t.ran `shouldReturn` "x"
      readIORef t.locks `shouldReturn` ["take x", "release x"]

    it "refuses a waiting request at a sweep once its time is up, by its own clock" $ do
      t <- testbed settings
      r <- async (asked t.indexer 'x')
      waiting t 1
      -- nothing is refused before its time, however often the sweeper runs
      t.advance (settings.wait - 1)
      forM_ [1 .. 3 :: Int] $ \_ -> sweep t.indexer
      threadDelay 20000
      (.waiting) <$> indexerStats t.indexer `shouldReturn` 1
      t.advance 1
      sweep t.indexer
      a <- wait r
      a `shouldSatisfy` refusedFor WaitedOut
      -- the job has not run, so it is still where the request found it
      a `shouldBe` Refused WaitedOut settings.guess
      (.counts.refused.waitedOut) <$> indexerStats t.indexer `shouldReturn` 1

    it "refuses a waiting request in time with its own threads, which set no timer" $ do
      gate <- newEmptyMVar
      let runner = (plainRunner (\_ -> readMVar gate) :: Runner Char) {ready = return True}
      withIndexer settings {wait = 300000, workers = 1} noLock runner $ \i -> do
        start <- now
        a <- asked i 'x'
        told <- now
        putMVar gate ()
        a `shouldSatisfy` refusedFor WaitedOut
        -- the sweeper sleeps until the deadline
        (told - start) `shouldSatisfy` (\d -> d >= 300000 && d < 1500000)

    it "wakes its sweeper for a deadline earlier than the one it sleeps to" $ do
      gate <- newEmptyMVar
      let runner = (plainRunner (\_ -> readMVar gate) :: Runner Char) {ready = return True}
      withIndexer settings {wait = 5000000, workers = 1} noLock runner $ \i -> do
        -- the sweeper sleeps to this one's deadline, five seconds away
        late <- async (asked i 'x')
        waitFor ((== 1) . (.waiting) <$> indexerStats i)
        start <- now
        a <- requestWithin i 300000 'x'
        told <- now
        putMVar gate ()
        void (wait late)
        a `shouldSatisfy` refusedFor WaitedOut
        (told - start) `shouldSatisfy` (\d -> d >= 300000 && d < 1500000)

    it "reads no clock while no request waits and it holds no lock" $ do
      reads' <- newIORef (0 :: Int)
      let clock = atomicModifyIORef' reads' (\n -> (n + 1, ())) >> now
          runner = plainRunner (\_ -> return ()) :: Runner Char
      i <- newIndexerWith clock settings noLock runner
      withAsync (runIndexer i) $ \_ -> do
        threadDelay 500000
        readIORef reads' `shouldReturn` 0
        -- a request that waits wakes it, and it is woken no more after
        asked i 'x' `shouldReturn` Indexed
        threadDelay 100000
        woken <- readIORef reads'
        threadDelay 500000
        readIORef reads' `shouldReturn` woken

    it "renews its locks while it holds one, and not otherwise" $ do
      renewals <- newIORef (0 :: Int)
      gate <- newEmptyMVar
      let lock = noLock {renew = \_ -> atomicModifyIORef' renewals (\n -> (n + 1, 0)), every = 100000}
          runner = (plainRunner (\_ -> readMVar gate) :: Runner Char) {ready = return True}
      withIndexer settings {workers = 1} lock runner $ \i -> do
        threadDelay 350000
        idle <- readIORef renewals
        -- a job that holds its lock while it runs
        void (prefetch i 'x')
        threadDelay 450000
        held <- readIORef renewals
        putMVar gate ()
        waitFor (indexerIdle i)
        threadDelay 150000
        done <- readIORef renewals
        threadDelay 350000
        quiet <- readIORef renewals
        (idle, held >= 3, quiet == done) `shouldBe` (0, True, True)

    it "estimates from the median time of recent jobs and the place in the queue" $ do
      t <- testbed settings {workers = 2}
      -- each job takes so long on the hand clock
      writeIORef t.takes (\k -> fromMaybe 0 (lookup k (zip "abc" [100, 300, 200])))
      forM_ ("abc" :: String) $ \k -> do
        void (prefetch t.indexer k)
        void (runNext t.indexer)
      (.median) <$> indexerStats t.indexer `shouldReturn` 200
      -- a request that does not wait is told the estimate: the median for
      -- the first in the queue, then a half more for each, two threads
      prefetch t.indexer 'd' `shouldReturn` Refused TooLong 200
      prefetch t.indexer 'e' `shouldReturn` Refused TooLong 300
      prefetch t.indexer 'f' `shouldReturn` Refused TooLong 400
      -- and a request that joins one of them, its place
      prefetch t.indexer 'e' `shouldReturn` Refused TooLong 300

    it "undoes the reservation of a request that is killed while it takes the lock" $ do
      t <- testbed settings
      entered <- newEmptyMVar
      gate <- newEmptyMVar
      writeIORef t.acquiring (putMVar entered () >> takeMVar gate)
      a <- async (asked t.indexer 'x')
      takeMVar entered
      cancel a
      writeIORef t.acquiring (return ())
      -- the lock, which it might have taken, is let go
      readIORef t.locks `shouldReturn` ["release x"]
      -- nothing of the request is left: a prefetch for the key is queued and
      -- run, where a job left reserved would have taken it and never run
      void (prefetch t.indexer 'x')
      runNext t.indexer `shouldReturn` True
      readIORef t.ran `shouldReturn` "x"

    it "takes nothing for a key that another store holds" $ do
      t <- testbed settings
      writeIORef t.other (Just 4000000)
      asked t.indexer 'x' `shouldReturn` Refused OtherStore 4000000
      runNext t.indexer `shouldReturn` False
      s <- indexerStats t.indexer
      (s.queued, s.counts.refused.otherStore) `shouldBe` (0, 1)

    it "answers a request while it lets go of a lock" $ do
      t <- testbed settings
      gate <- newEmptyMVar
      writeIORef t.onRelease (readMVar gate)
      void (prefetch t.indexer 'x')
      job <- async (runNext t.indexer)
      waitFor ((== ["take x", "release x"]) <$> readIORef t.locks)
      asked t.indexer 'x' `shouldReturn` Indexed
      writeIORef t.onRelease (return ())
      putMVar gate ()
      wait job `shouldReturn` True
      runNext t.indexer `shouldReturn` False
      readIORef t.ran `shouldReturn` "x"
      readIORef t.locks `shouldReturn` ["take x", "release x"]

    it "takes nothing with a full queue, or beyond the horizon" $ do
      t <- testbed settings {room = 1}
      prefetch t.indexer 'a' `shouldReturn` Refused TooLong settings.guess
      asked t.indexer 'b' `shouldReturn` Refused QueueFull settings.horizon
      u <- testbed settings {guess = settings.horizon + 1}
      asked u.indexer 'b' `shouldReturn` Refused BeyondHorizon settings.horizon
      readIORef u.locks `shouldReturn` []

    it "counts prefetches apart from the refusals of requests" $ do
      t <- testbed settings {room = 1}
      -- a prefetch that queues a job, and one that finds it
      prefetch t.indexer 'a' `shouldReturn` Refused TooLong settings.guess
      prefetch t.indexer 'a' `shouldReturn` Refused TooLong settings.guess
      -- one that takes nothing, the queue being full
      prefetch t.indexer 'b' `shouldReturn` Refused QueueFull settings.horizon
      c <- (.counts) <$> indexerStats t.indexer
      (c.prefetched, c.declined, c.refused) `shouldBe` (2, 1, Refusals 0 0 0 0 0 0)
      -- a request is refused, and counted so
      asked t.indexer 'b' `shouldReturn` Refused QueueFull settings.horizon
      d <- (.counts) <$> indexerStats t.indexer
      (d.prefetched, d.declined, d.refused.queueFull) `shouldBe` (2, 1, 1)

    it "takes no job while the store is not ready, and drops those it has" $ do
      t <- testbed settings
      void (prefetch t.indexer 'a')
      writeIORef t.ready' False
      asked t.indexer 'b' `shouldReturn` Refused NotInSync settings.horizon
      runNext t.indexer `shouldReturn` True
      readIORef t.ran `shouldReturn` ""
      readIORef t.locks `shouldReturn` ["take a", "release a"]

    it "answers a request whose job failed, and goes on" $ do
      t <- testbed settings
      writeIORef t.during (fail "the database is gone")
      r <- async (asked t.indexer 'x')
      waiting t 1
      runNext t.indexer `shouldReturn` True
      wait r `shouldReturn` Failed
      readIORef t.failures `shouldReturn` "x"
      readIORef t.locks `shouldReturn` ["take x", "release x"]

    it "tells a request that joins a running job what the median leaves, then the overrun, at least the median" $ do
      t <- testbed settings
      -- a job that takes a second: the median
      writeIORef t.takes (const 1000000)
      void (prefetch t.indexer 'a')
      void (runNext t.indexer)
      writeIORef t.takes (const 0)
      gate <- newEmptyMVar
      writeIORef t.during (readMVar gate)
      void (prefetch t.indexer 'b')
      job <- async (runNext t.indexer)
      waitFor (elem 'b' <$> readIORef t.started)
      -- 0.4 seconds in, 0.6 are left
      t.advance 400000
      prefetch t.indexer 'b' `shouldReturn` Refused TooLong 600000
      -- 1.3 seconds in, 0.3 over: the median, no less
      t.advance 900000
      prefetch t.indexer 'b' `shouldReturn` Refused TooLong 1000000
      -- 3 seconds in, 2 over: as long again as the overrun
      t.advance 1700000
      prefetch t.indexer 'b' `shouldReturn` Refused TooLong 2000000
      putMVar gate ()
      wait job `shouldReturn` True

    it "estimates a job that told its size at the size by the rate, less the time run" $ do
      t <- testbed settings
      -- 40000 units at the first guess of 50 microseconds a unit: two seconds
      writeIORef t.sizes (const (Just 40000))
      gate <- newEmptyMVar
      writeIORef t.during (readMVar gate)
      void (prefetch t.indexer 'a')
      job <- async (runNext t.indexer)
      -- the estimate in the lock: at the start the median, and when the
      -- job tells its size, that
      waitFor ((== [[('a', 100000)], [('a', 2000000)]]) <$> readIORef t.renewed)
      t.advance 500000
      prefetch t.indexer 'a' `shouldReturn` Refused TooLong 1500000
      putMVar gate ()
      wait job `shouldReturn` True

    it "puts the overrun of a job in its lock, beyond the wait, so that the door refuses at once" $ do
      t <- testbed settings
      -- one second expected
      writeIORef t.sizes (const (Just 20000))
      gate <- newEmptyMVar
      writeIORef t.during (readMVar gate)
      void (prefetch t.indexer 'a')
      job <- async (runNext t.indexer)
      waitFor ((== 2) . length <$> readIORef t.renewed)
      -- six seconds in, five over: as long again, which the wait of one
      -- second does not reach, whatever the median
      t.advance 6000000
      renewHeld t.indexer
      last <$> readIORef t.renewed `shouldReturn` [('a', 5000000)]
      prefetch t.indexer 'a' `shouldReturn` Refused TooLong 5000000
      -- and a waiting request is sent away with it
      w <- async (requestWithin t.indexer 1000000 'a')
      waiting t 1
      t.advance 1000000
      sweep t.indexer
      wait w >>= (`shouldBe` Refused WaitedOut 6000000)
      putMVar gate ()
      wait job `shouldReturn` True

    it "learns the rate from the jobs that told their size, and forgets a size when its job ends" $ do
      t <- testbed settings
      -- 10000 units in two seconds: 200000 microseconds a thousand units
      writeIORef t.sizes (\k -> lookup k [('a', 10000), ('b', 5000)])
      writeIORef t.takes (const 2000000)
      void (prefetch t.indexer 'a')
      void (runNext t.indexer)
      writeIORef t.takes (const 0)
      -- 5000 units are a second, while the median is two: 0.6 seconds left
      -- at 0.4 in; the job throws
      gate <- newEmptyMVar
      writeIORef t.during (readMVar gate >> fail "the database is gone")
      void (prefetch t.indexer 'b')
      job <- async (runNext t.indexer)
      waitFor (elem 'b' <$> readIORef t.started)
      waitFor ((== 4) . length <$> readIORef t.renewed)
      t.advance 400000
      prefetch t.indexer 'b' `shouldReturn` Refused TooLong 600000
      putMVar gate ()
      wait job `shouldReturn` True
      -- the same key again, telling nothing: the median, not the old size
      writeIORef t.sizes (const Nothing)
      gate' <- newEmptyMVar
      writeIORef t.during (readMVar gate')
      void (prefetch t.indexer 'b')
      job' <- async (runNext t.indexer)
      waitFor ((== "abb") <$> readIORef t.started)
      t.advance 400000
      prefetch t.indexer 'b' `shouldReturn` Refused TooLong 1600000
      putMVar gate' ()
      wait job' `shouldReturn` True

    it "puts the estimate of a job in its lock when it starts" $ do
      t <- testbed settings {workers = 1}
      void (prefetch t.indexer 'a')
      void (runNext t.indexer)
      -- the median at the start
      readIORef t.renewed `shouldReturn` [[('a', 100000)]]

    it "joins and waits for the job of this store when the door decided so, whatever its estimate" $ do
      t <- testbed settings {workers = 1}
      -- a job of five seconds before, the median
      writeIORef t.takes (const 5000000)
      void (prefetch t.indexer 'z')
      void (runNext t.indexer)
      writeIORef t.takes (const 0)
      void (prefetch t.indexer 'a')
      gate <- newEmptyMVar
      writeIORef t.during (readMVar gate)
      job <- async (runNext t.indexer)
      waitFor ((== "za") <$> readIORef t.started)
      -- this store's own estimate is beyond the wait of a second
      prefetch t.indexer 'a' `shouldReturn` Refused TooLong 5000000
      -- but the door read the estimate in the lock, and decided to wait
      waiter <- async (requestWithin t.indexer 1000000 'a')
      waitFor ((== 1) . (.waiting) <$> indexerStats t.indexer)
      putMVar gate ()
      void (wait job)
      wait waiter `shouldReturn` Indexed

    it "renews the locks of the jobs that it holds, with their estimates" $ do
      t <- testbed settings {workers = 1}
      void (prefetch t.indexer 'a')
      void (prefetch t.indexer 'b')
      renewHeld t.indexer
      readIORef t.renewed `shouldReturn` [[('a', 100000), ('b', 200000)]]
  where
    settings = defaultSettings {workers = 1, wait = 1000000, horizon = 30000000, room = 10, guess = 100000}
    refusedFor why = \case
      Refused w _ -> w == why
      _ -> False
    now = (`div` 1000) . fromIntegral <$> getMonotonicTimeNSec :: IO Int

-- | Ask for a key as a request does, waiting as long as the settings let
-- it.
asked :: (Hashable k) => Indexer k -> k -> IO Answer
asked i = requestWithin i maxBound

-- | Run an indexer while an action runs: its threads, its sweeper and the
-- renewal of its locks.
withIndexer :: (Hashable k) => Settings -> Lock k -> Runner k -> (Indexer k -> IO a) -> IO a
withIndexer s lock runner action = do
  i <- newIndexer s lock runner
  withAsync (runIndexer i) $ \a -> link a >> action i

-- | A lock that is always given, never held by another.
noLock :: Lock k
noLock =
  Lock
    { acquire = \_ _ -> return Took,
      renew = \_ -> return 0,
      release = \_ -> return (),
      holder = \_ -> return Nothing,
      every = 10000000
    }

-- | An indexer of characters, on a hand clock, with no threads of its own,
-- and what it did.
data Testbed = Testbed
  { indexer :: Indexer Char,
    advance :: Int -> IO (),
    -- | the jobs run, in order
    ran :: IORef [Char],
    -- | jobs started
    started :: IORef [Char],
    -- | what a job does before it ends
    during :: IORef (IO ()),
    -- | how far the job of a key moves the clock on
    takes :: IORef (Char -> Int),
    -- | what the lock did
    locks :: IORef [String],
    -- | what letting go of a lock does after it is noted
    onRelease :: IORef (IO ()),
    -- | what taking a lock does before it answers
    acquiring :: IORef (IO ()),
    -- | when another store holds every lock, until when
    other :: IORef (Maybe Int),
    ready' :: IORef Bool,
    failures :: IORef [Char],
    -- | the size that the job of a key tells when it starts, if any
    sizes :: IORef (Char -> Maybe Int),
    renewed :: IORef [[(Char, Int)]]
  }

testbed :: Settings -> IO Testbed
testbed s = do
  clock <- newIORef 0
  ran <- newIORef []
  started <- newIORef []
  during <- newIORef (return ())
  takes <- newIORef (const 0)
  locks <- newIORef []
  onRelease <- newIORef (return ())
  acquiring <- newIORef (return ())
  other <- newIORef Nothing
  ready' <- newIORef True
  failures <- newIORef []
  sizes <- newIORef (const Nothing)
  renewed <- newIORef []
  let note r x = atomicModifyIORef' r (\xs -> (xs <> [x], ()))
      lock =
        Lock
          { acquire = \k _ ->
              (readIORef acquiring >>= id) >> readIORef other >>= \case
                Just t -> return (Held t)
                Nothing -> note locks ("take " <> [k]) >> return Took,
            renew = \ks -> note renewed (sort ks) >> return 0,
            release = \k -> note locks ("release " <> [k]) >> (readIORef onRelease >>= id),
            holder = \_ -> return Nothing,
            every = 10000000
          }
      runner =
        Runner
          { index = \tell k -> do
              note started k
              size <- readIORef sizes
              forM_ (size k) tell
              readIORef during >>= id
              d <- readIORef takes
              modifyIORef' clock (+ d k)
              note ran k,
            ready = readIORef ready',
            failed = \k _ -> note failures k
          }
  i <- newIndexerWith (readIORef clock) s lock runner
  return
    Testbed
      { indexer = i,
        advance = \d -> modifyIORef' clock (+ d),
        ran,
        started,
        during,
        takes,
        locks,
        onRelease,
        acquiring,
        other,
        ready',
        failures,
        sizes,
        renewed
      }

-- | Wait until so many requests wait for a job.
waiting :: Testbed -> Int -> IO ()
waiting t n = waitFor ((== n) . (.waiting) <$> indexerStats t.indexer)

-- | Wait for something, for up to five seconds.
waitFor :: IO Bool -> IO ()
waitFor check = go (5000 :: Int)
  where
    go k =
      check >>= \case
        True -> return ()
        False
          | k <= 0 -> expectationFailure "timed out"
          | otherwise -> threadDelay 1000 >> go (k - 1)
