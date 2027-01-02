-- | The limit on the requests answered at once: how many run, who waits, in
-- what order, and who is refused, and why. The clock is one that the tests
-- move by hand, so that CoDel and the limit of a wait are tested without
-- waiting, and without depending on how fast the machine is; the tests wait
-- only for the threads of the requests to get where they are going.
module Haskoin.Store.Web.AdmissionSpec (spec) where

import Control.Concurrent (myThreadId, threadCapability)
import Control.Concurrent.Async (Async, async, asyncThreadId, cancel, forConcurrently, wait, withAsync, withAsyncOn)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, readMVar, takeMVar, tryTakeMVar)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, orElse, readTVar, readTVarIO, writeTVar)
import Control.Exception (ErrorCall (..), finally, throwIO, try)
import Control.Monad (forM, forM_, replicateM, replicateM_)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import GHC.Conc (BlockReason (..), ThreadStatus (..), threadStatus)
import Haskoin.Store.Integration.Backoff (blockedWithin, pollWithin, sleepForever)
import Haskoin.Store.Web (admissionSettings)
import Haskoin.Store.Web.Admission
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "the limit on the requests answered at once" $ do
  it "runs no more than its slots at once, and everything in the end" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 3 100)
    now <- newTVarIO (0 :: Int)
    most <- newTVarIO (0 :: Int)
    -- each request runs until the test lets them go: three run, the
    -- others wait in line
    go <- newEmptyMVar
    requests <- async . forConcurrently [1 :: Int .. 40] $ \_ ->
      admitted a (const (return False)) $ do
        atomically $ do
          n <- (+ 1) <$> readTVar now
          writeTVar now n
          modifyTVar' most (max n)
        readMVar go
        atomically $ modifyTVar' now (subtract 1)
        return True
    settle a 3 37
    timeout 60000000 (atomically (readTVar now >>= check . (== 3))) `shouldReturn` Just ()
    putMVar go ()
    done <- wait requests
    done `shouldSatisfy` and
    readTVarIO most `shouldReturn` 3
    l <- load a
    (l.busy, l.waiting, l.refused) `shouldBe` (0, 0, Refusals 0 0 0)

  it "answers those that wait in the order that they came" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 1 10)
    gate <- newEmptyMVar
    order <- newIORef []
    first <- async (admitted a (const (return ())) (takeMVar gate))
    settle a 1 0
    rest <- forM [1 :: Int .. 5] $ \i -> do
      t <- async (admitted a (const (return ())) (atomicModifyIORef' order (\xs -> (xs <> [i], ()))))
      settle a 1 i
      return t
    putMVar gate ()
    mapM_ wait (first : rest)
    readIORef order `shouldReturn` [1 .. 5]

  it "refuses a request that finds the line full, without making it wait" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 1 2)
    gate <- newEmptyMVar
    held <- async (admitted a (return . Left) (Right "answered" <$ takeMVar gate))
    settle a 1 0
    queued <- replicateM 2 (async (admitted a (return . Left) (return (Right "answered"))))
    settle a 1 2
    admitted a (return . Left) (return (Right ("answered" :: String))) `shouldReturn` Left LineFull
    (.refused) <$> load a `shouldReturn` Refusals {full = 1, waited = 0, shed = 0}
    putMVar gate ()
    mapM wait (held : queued) `shouldReturn` replicate 3 (Right ("answered" :: String))

  it "refuses a request that has waited too long, and lets the next ones in" $ do
    (clock, move) <- handClock
    a <- newAdmissionWith clock (fixed 1 5) {patience = 1000000}
    gate <- newEmptyMVar
    held <- async (admitted a (return . Left) (Right () <$ takeMVar gate))
    settle a 1 0
    late <- async (admitted a (return . Left) (return (Right ())))
    settle a 1 1
    -- not long enough yet
    move 999 >> sweep a
    settle a 1 1
    move 1 >> sweep a
    wait late `shouldReturn` Left WaitedTooLong
    l <- load a
    (l.busy, l.waiting, l.refused) `shouldBe` (1, 0, Refusals 0 1 0)
    putMVar gate ()
    wait held `shouldReturn` Right ()
    admitted a (return . Left) (return (Right ())) `shouldReturn` Right ()

  it "gives the slot back when the request fails" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 1 0)
    r <- try (admitted a (const (return ())) (throwIO (ErrorCall "broken")))
    r `shouldBe` Left (ErrorCall "broken")
    admitted a (const (return False)) (return True) `shouldReturn` True

  it "takes a request that is stopped while it waits out of the line" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 1 5)
    gate <- newEmptyMVar
    held <- async (admitted a (const (return ())) (takeMVar gate))
    settle a 1 0
    stopped <- async (admitted a (const (return ())) (return ()))
    settle a 1 1
    behind <- async (admitted a (const (return False)) (return True))
    settle a 1 2
    cancel stopped
    settle a 1 1
    putMVar gate ()
    wait held
    -- the one behind it is not stuck behind a request that is gone
    wait behind `shouldReturn` True

  it "is no limit at all without a ceiling" $ do
    a <- newAdmission (fixed 0 0)
    -- each waits until all twenty run at once
    running <- newTVarIO (0 :: Int)
    rs <- timeout 60000000 . forConcurrently [1 :: Int .. 20] $ \_ ->
      admitted a (const (return False)) $ do
        atomically (modifyTVar' running (+ 1))
        atomically (readTVar running >>= check . (== 20))
        return True
    rs `shouldSatisfy` maybe False and

  it "gives a slot that the limit gains to the first in line at once" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 3 10) {floor = 1}
    (.limit) <$> load a `shouldReturn` 1
    gate <- newEmptyMVar
    gates <- replicateM 3 newEmptyMVar
    held <- async (admitted a (const (return ())) (takeMVar gate))
    settle a 1 0
    waiting <- forM (zip [1 :: Int ..] gates) $ \(i, g) -> do
      t <- async (admitted a (const (return ())) (takeMVar g))
      settle a 1 i
      return t
    setLimit a 3
    settle a 3 1
    -- above the ceiling is the ceiling
    setLimit a 10
    (.limit) <$> load a `shouldReturn` 3
    mapM_ (`putMVar` ()) (gate : gates)
    mapM_ wait (held : waiting)

  it "lets the requests over a limit that was cut end before handing on a slot" $ do
    (clock, _) <- handClock
    a <- newAdmissionWith clock (fixed 3 10) {floor = 1}
    setLimit a 3
    gates <- replicateM 3 newEmptyMVar
    held <- forM (zip [1 ..] gates) $ \(i, g) -> do
      t <- async (admitted a (const (return ())) (takeMVar g))
      settle a i 0
      return t
    -- below the floor is the floor
    setLimit a 0
    (.limit) <$> load a `shouldReturn` 1
    behind <- async (admitted a (const (return False)) (return True))
    settle a 3 1
    let end (g, t) = putMVar g () >> wait t
    -- the slots of the first two come free, and the third one's goes on
    mapM_ (\(k, x) -> end x >> settle a (3 - k) 1) (zip [1 ..] (take 2 (zip gates held)))
    mapM_ end (drop 2 (zip gates held))
    wait behind `shouldReturn` True

  describe "the controller" $
    -- it steps only while long requests run or wait, and wakes at the
    -- event of the next one, with no timer while the store is idle; each
    -- step waits in its report until the test lets it go on
    it "steps while a long request runs, stops after it, and steps again at the next" $ do
      a <- newAdmission (fixed 2 10)
      stepped <- newEmptyMVar
      resume <- newEmptyMVar
      gate <- newEmptyMVar
      withAsync (regulate a (const (putMVar stepped () >> takeMVar resume))) $ \c -> do
        let waits = nextStep True c stepped
            steps = nextStep False c stepped
            goOn = putMVar resume ()
            untilIdle n = waits >>= \s -> if s == Stepped then goOn >> untilIdle (n + 1) else return (n :: Int)
        -- no request yet: it waits for one, with no step
        idle <- waits
        held <- async (admitted a (const (return ())) (takeMVar gate))
        settle a 1 0
        first <- steps
        goOn
        second <- steps
        -- the request ends while the controller holds its second step
        putMVar gate () >> wait held
        goOn
        ended <- untilIdle 0
        again <- async (admitted a (const (return ())) (takeMVar gate))
        settle a 1 0
        woken <- steps
        goOn
        putMVar gate () >> wait again
        (idle, first, second, ended >= 1, woken) `shouldBe` (Idle, Stepped, Stepped, True, Stepped)
  describe "CoDel" $ do
    it "refuses at once, and sheds those that waited, while the line stands" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (fixed 1 10)
      let ask g = async (admitted a (return . Left) (Right () <$ takeMVar g))
      gate1 <- newEmptyMVar
      gate2 <- newEmptyMVar
      gate3 <- newEmptyMVar
      -- the first interval: one request goes in at once, three wait
      first <- ask gate1
      settle a 1 0
      second <- ask gate2
      settle a 1 1
      thirds <- replicateM 2 (async (admitted a (return . Left) (return (Right ()))))
      settle a 1 3
      -- the first ends after the interval, which let a request in at once:
      -- the line worked, and the second has its slot after 110 ms
      move 110
      (putMVar gate1 () >> wait first) `shouldReturn` Right ()
      settle a 1 2
      (.overloaded) <$> load a `shouldReturn` False
      -- in the second interval the only one let in had waited 110 ms: the
      -- line stood, the two that waited 220 ms are refused, and the slot
      -- comes free
      move 110
      (putMVar gate2 () >> wait second) `shouldReturn` Right ()
      mapM wait thirds `shouldReturn` replicate 2 (Left Overloaded)
      l <- load a
      (l.busy, l.waiting, l.overloaded) `shouldBe` (0, 0, True)
      -- a free slot is taken; with none free, a request is refused at once
      third <- ask gate3
      settle a 1 0
      admitted a (return . Left) (return (Right ())) `shouldReturn` Left Overloaded
      -- the third went in at once: in the next interval the line works
      move 110
      (putMVar gate3 () >> wait third) `shouldReturn` Right ()
      (.overloaded) <$> load a `shouldReturn` False
      (.refused) <$> load a `shouldReturn` Refusals {full = 0, waited = 0, shed = 3}

    it "takes a line whose slots nobody leaves for one that stands" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (fixed 1 10)
      gate <- newEmptyMVar
      held <- async (admitted a (return . Left) (Right () <$ takeMVar gate))
      settle a 1 0
      waiting <- async (admitted a (return . Left) (return (Right ())))
      settle a 1 1
      -- the first interval let a request in at once
      move 150
      behind <- async (admitted a (return . Left) (return (Right ())))
      settle a 1 2
      (.overloaded) <$> load a `shouldReturn` False
      -- in the second nobody was let in, and the first in line had waited
      -- 260 ms by its end
      move 110
      admitted a (return . Left) (return (Right ())) `shouldReturn` Left Overloaded
      (.overloaded) <$> load a `shouldReturn` True
      putMVar gate ()
      wait held `shouldReturn` Right ()
      mapM wait [waiting, behind] `shouldReturn` replicate 2 (Left Overloaded)

    it "lets the line stand while the limit is free to rise" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (fixed 1 10)
      setClimbing a True
      gate <- newEmptyMVar
      held <- async (admitted a (return . Left) (Right () <$ takeMVar gate))
      settle a 1 0
      waiting <- async (admitted a (return . Left) (return (Right ())))
      settle a 1 1
      -- two intervals in which nobody was let in: the line stood, but the
      -- limit is about to grow, so the request waits for it
      move 150
      sweep a
      move 110
      sweep a
      (.overloaded) <$> load a `shouldReturn` False
      putMVar gate ()
      mapM wait [held, waiting] `shouldReturn` replicate 2 (Right ())
      (.refused) <$> load a `shouldReturn` Refusals 0 0 0

    it "absorbs a burst that the slots clear within an interval" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (fixed 1 100)
      gates <- replicateM 20 newEmptyMVar
      ts <- forM (zip [0 :: Int ..] gates) $ \(i, g) -> do
        t <- async (admitted a (return . Left) (Right () <$ takeMVar g))
        settle a 1 i
        return t
      -- one ends every 4 ms: the last one waits 76 ms, and the line is
      -- empty again before the end of the interval
      mapM_ (\(g, t) -> move 4 >> putMVar g () >> wait t) (zip gates ts)
      (.refused) <$> load a `shouldReturn` Refusals 0 0 0

  describe "the turns of the huge lists" $ do
    it "answers no more huge lists at once than there are turns, in the order that they came" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 2 4 10)
      gates <- replicateM 6 newEmptyMVar
      begun <- newTVarIO ([] :: [Int])
      let hasBegun is = timeout 60000000 (atomically (readTVar begun >>= check . (== is))) `shouldReturn` Just ()
      ts <- forM (zip [1 ..] gates) $ \(i, g) -> do
        t <- async (turned a (return . Left) (Right () <$ (atomically (modifyTVar' begun (<> [i])) >> takeMVar g)))
        settleTurns a (min 2 i) 0 (max 0 (i - 2))
        hasBegun [1 .. min 2 i]
        return t
      -- each that ends lets the first in line in, and no other
      forM_ (zip3 [1 :: Int ..] gates ts) $ \(i, g, t) -> do
        putMVar g ()
        wait t `shouldReturn` Right ()
        settleTurns a (min 2 (6 - i)) 0 (max 0 (4 - i))
        hasBegun [1 .. min 6 (i + 2)]
      (.refused) <$> load a `shouldReturn` Refusals 0 0 0

    it "keeps the turns and the slots apart" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 1 4 10)
      gate <- newEmptyMVar
      huge <- replicateM 2 (async (turned a (return . Left) (Right () <$ readMVar gate)))
      settleTurns a 1 0 1
      -- the one slot is free while the turn is taken and a request waits
      admitted a (return . Left) (return (Right ())) `shouldReturn` Right ()
      slot <- async (admitted a (return . Left) (Right () <$ readMVar gate))
      settle a 1 0
      settleTurns a 1 0 1
      putMVar gate ()
      mapM wait (slot : huge) `shouldReturn` replicate 3 (Right ())

    it "lets a request wait for a turn longer than for a slot, and not for ever" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (lists 1 0 10)
      gate <- newEmptyMVar
      held <- async (turned a (return . Left) (Right () <$ takeMVar gate))
      settleTurns a 1 0 0
      late <- async (turned a (return . Left) (return (Right ())))
      settleTurns a 1 0 1
      -- a slot is waited for ten seconds, a turn thirty
      move 29999 >> sweep a
      settleTurns a 1 0 1
      move 1 >> sweep a
      wait late `shouldReturn` Left WaitedTooLong
      settleTurns a 1 0 0
      (.refused) <$> load a `shouldReturn` Refusals {full = 0, waited = 1, shed = 0}
      putMVar gate ()
      wait held `shouldReturn` Right ()

    it "refuses a huge list that finds the line for a turn full" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 1 4 1)
      gate <- newEmptyMVar
      ts <- replicateM 2 (async (turned a (return . Left) (Right () <$ readMVar gate)))
      settleTurns a 1 0 1
      turned a (return . Left) (return (Right ())) `shouldReturn` Left LineFull
      (.refused) <$> load a `shouldReturn` Refusals {full = 1, waited = 0, shed = 0}
      putMVar gate ()
      mapM wait ts `shouldReturn` replicate 2 (Right ())

    it "passes the turn of a slow reader on once it is old, and lets its answer go on" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (lists 1 4 10)
      slowGate <- newEmptyMVar
      gate <- newEmptyMVar
      slow <- async (turned a (return . Left) (Right "slow" <$ takeMVar slowGate))
      settleTurns a 1 0 0
      -- as long as nobody waits, the turn is kept, however old
      move 20000 >> sweep a
      settleTurns a 1 0 0
      next <- async (turned a (return . Left) (Right ("next" :: String) <$ takeMVar gate))
      settleTurns a 1 0 1
      sweep a
      settleTurns a 1 1 0
      third <- async (turned a (return . Left) (return (Right "third")))
      settleTurns a 1 1 1
      -- a turn is counted from when it was given
      move 4999 >> sweep a
      settleTurns a 1 1 1
      -- the end of the slow answer gives back its place, and no turn
      putMVar slowGate ()
      wait slow `shouldReturn` Right ("slow" :: String)
      settleTurns a 1 0 1
      putMVar gate ()
      mapM wait [next, third] `shouldReturn` [Right "next", Right "third"]
      settleTurns a 0 0 0

    it "passes no turn on while every place is taken" $ do
      (clock, move) <- handClock
      a <- newAdmissionWith clock (lists 1 1 10)
      firstGate <- newEmptyMVar
      gate <- newEmptyMVar
      first <- async (turned a (return . Left) (Right () <$ takeMVar firstGate))
      settleTurns a 1 0 0
      behind <- forM [1, 2] $ \i -> do
        t <- async (turned a (return . Left) (Right () <$ readMVar gate))
        settleTurns a 1 0 i
        return t
      move 5000 >> sweep a
      settleTurns a 1 1 1
      -- the second is old too, and the only place is the first's
      move 5000 >> sweep a
      settleTurns a 1 1 1
      -- which it gives back
      putMVar firstGate ()
      wait first `shouldReturn` Right ()
      sweep a
      settleTurns a 1 1 0
      putMVar gate ()
      mapM wait behind `shouldReturn` replicate 2 (Right ())
      settleTurns a 0 0 0

    it "passes a young turn on to one that has waited its longest, if there is a place" $ do
      (clock, move) <- handClock
      let s = lists 1 1 10
      a <- newAdmissionWith clock s {huge = s.huge {keep = 3600000000}}
      gate <- newEmptyMVar
      let slow = async (turned a (return . Left) (Right () <$ readMVar gate))
      first <- slow
      settleTurns a 1 0 0
      second <- slow
      settleTurns a 1 0 1
      move 29999 >> sweep a
      settleTurns a 1 0 1
      move 1 >> sweep a
      settleTurns a 1 1 0
      -- the only place is taken
      third <- slow
      settleTurns a 1 1 1
      move 30000 >> sweep a
      wait third `shouldReturn` Left WaitedTooLong
      putMVar gate ()
      mapM wait [first, second] `shouldReturn` replicate 2 (Right ())
      (.refused) <$> load a `shouldReturn` Refusals {full = 0, waited = 1, shed = 0}

    it "gives the turn back when the request fails, and the line forgets one that is stopped" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 1 4 10)
      r <- try (turned a (const (return ())) (throwIO (ErrorCall "broken")))
      r `shouldBe` Left (ErrorCall "broken")
      settleTurns a 0 0 0
      gate <- newEmptyMVar
      held <- async (turned a (const (return ())) (takeMVar gate))
      settleTurns a 1 0 0
      stopped <- async (turned a (const (return ())) (return ()))
      settleTurns a 1 0 1
      behind <- async (turned a (const (return False)) (return True))
      settleTurns a 1 0 2
      cancel stopped
      settleTurns a 1 0 1
      -- one that is stopped in its turn passes it on
      cancel held
      wait behind `shouldReturn` True
      settleTurns a 0 0 0

    it "answers a request that needs a turn again, once its slot is given back" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 1 4 10)
      tries <- newIORef []
      let answer turn = do
            l <- load a
            modifyIORef' tries (<> [(turn, l.busy, l.turns)])
            if turn then return "answered" else throwIO NeedsTurn
          enter turn = (if turn then turned a else admitted a) (return . show)
      orTurned a (\turn -> enter turn (answer turn)) `shouldReturn` "answered"
      readIORef tries `shouldReturn` [(False, 1, 0), (True, 0, 1)]
      -- any other exception is the request's own
      r <- try (orTurned a (\_ -> throwIO (ErrorCall "broken")))
      r `shouldBe` (Left (ErrorCall "broken") :: Either ErrorCall ())

    it "takes no turns without a ceiling, and answers once" $ do
      a <- newAdmission (lists 1 0 0) {ceiling = 0}
      tries <- newIORef []
      orTurned a $ \turn -> do
        modifyIORef' tries (<> [turn])
        turned a (const (return ())) ((.turns) <$> load a >>= (`shouldBe` 0))
      readIORef tries `shouldReturn` [True]

    it "keeps the controller awake while a request waits for a turn" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 1 4 10)
      let awake = atomically ((True <$ awaitLong a) `orElse` return False)
      gate <- newEmptyMVar
      held <- async (turned a (const (return ())) (takeMVar gate))
      settleTurns a 1 0 0
      awake `shouldReturn` False
      next <- async (turned a (const (return ())) (return ()))
      settleTurns a 1 0 1
      awake `shouldReturn` True
      putMVar gate ()
      mapM_ wait [held, next]
      awake `shouldReturn` False

  describe "work apart from the thread that waits for it" $ do
    it "runs in another thread, which no core holds" $ do
      let here = (,) <$> myThreadId <*> (snd <$> (threadCapability =<< myThreadId))
      ((caller, callerHeld), (worker, workerHeld)) <- withAsyncOn 0 ((,) <$> here <*> apart here) wait
      (callerHeld, workerHeld) `shouldBe` (True, False)
      worker `shouldNotBe` caller

    it "has a request that needs a turn answered again" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (lists 1 4 10)
      orTurned a (\turn -> apart (if turn then return "answered" else throwIO NeedsTurn))
        `shouldReturn` ("answered" :: String)

    it "is stopped with its request, whose slot is free only once it has ended" $ do
      (clock, _) <- handClock
      a <- newAdmissionWith clock (fixed 1 10)
      asking <- newEmptyMVar
      working <- newEmptyMVar
      busy <- newEmptyMVar
      let -- the work ends once the request that was stopped waits for it, or
          -- has ended without
          ending = do
            request <- takeMVar asking
            waits <- blockedWithin 60 [BlockedOnSTM] request
            l <- load a
            putMVar busy (waits, l.busy)
      request <- async (admitted a (const (return ())) (apart ((putMVar working () >> sleepForever) `finally` ending)))
      takeMVar working
      putMVar asking (asyncThreadId request)
      cancel request
      timeout 60000000 (takeMVar busy) `shouldReturn` Just (Just (ThreadBlocked BlockedOnSTM), 1)
      (.busy) <$> load a `shouldReturn` 0

  describe "the settings of a server" $ do
    it "end every wait before a silent connection is closed" $
      -- a request waits for a slot, and then for a turn
      [ idle
      | idle <-
          [5, 10, 30, 60],
        let s = admissionSettings 4 64 idle,
        s.patience + s.huge.longest >= idle * 1000000
      ]
        `shouldBe` []

    it "refuse no slow reader of a huge list while fewer than the ceiling are answered" $ do
      (clock, move) <- handClock
      let s = admissionSettings 4 64 30
      a <- newAdmissionWith clock s
      gate <- newEmptyMVar
      let slow = async (turned a (return . Left) (Right () <$ readMVar gate))
          -- ten sweeps a second for as long as a request may wait
          longest = replicateM_ (s.huge.longest `div` 100000) (move 100 >> sweep a)
      readers <- replicateM 64 slow
      settleTurns a 4 0 60
      longest
      settleTurns a 4 60 0
      -- one more than the ceiling
      late <- slow
      settleTurns a 4 60 1
      longest
      wait late `shouldReturn` Left WaitedTooLong
      putMVar gate ()
      mapM wait readers `shouldReturn` replicate 64 (Right ())

-- | One slot, and so many turns, places for answers whose turn lapsed, and
-- requests in line for a turn, who may wait 30 seconds; a turn is kept five
-- seconds from the others.
lists :: Int -> Int -> Int -> Settings
lists turns places askers =
  (fixed 1 10)
    { huge = Turns {atOnce = turns, places = places, askers = askers, longest = 30000000, keep = 5000000}
    }

-- | Wait until so many huge lists hold a turn, so many go on after theirs
-- lapsed, and so many wait for one.
settleTurns :: Admission -> Int -> Int -> Int -> IO ()
settleTurns a turns lapsed asking =
  timeout 60000000 (atomically (loadNow a >>= check . (== (turns, lapsed, asking)) . now)) >>= \case
    Just () -> return ()
    Nothing -> load a >>= \l -> expectationFailure ("the turns did not settle: " <> show (now l))
  where
    now l = (l.turns, l.lapsed, l.asking)

-- | A fixed limit of so many slots, with room for so many in line, who may
-- wait ten seconds.
fixed :: Int -> Int -> Settings
fixed n room =
  Settings
    { ceiling = n,
      floor = n,
      target = 25000,
      room = room,
      patience = 10000000,
      huge = Turns {atOnce = 1, places = 0, askers = 0, longest = 0, keep = 0}
    }

-- | A clock that moves only when told to, by so many milliseconds.
handClock :: IO (IO Int, Int -> IO ())
handClock = do
  v <- newIORef 0
  return (readIORef v, \ms -> atomicModifyIORef' v (\t -> (t + ms * 1000000, ())))

-- | Wait until so many requests run and so many wait.
settle :: Admission -> Int -> Int -> IO ()
settle a busy waiting =
  timeout 60000000 (atomically (loadNow a >>= \l -> check (l.busy == busy && l.waiting == waiting))) >>= \case
    Just () -> return ()
    Nothing -> load a >>= \l -> expectationFailure ("the requests did not settle: " <> show (l.busy, l.waiting))

-- | What the controller did next.
data Next = Stepped | Idle
  deriving (Eq, Show)

-- | Wait for the controller's next step, which then waits in its report
-- until the test lets it go on; or, if the first argument says so, see it
-- wait for a long request instead: blocked in a transaction, with no step
-- reported. A controller that kept stepping would never block in a
-- transaction, as it waits for the test outside one. Just after a request
-- starts, the controller may not have run since it woke, and still look
-- blocked: then wait for a step only.
nextStep :: Bool -> Async () -> MVar () -> IO Next
nextStep idleCounts c stepped =
  pollWithin 120 next ((,) <$> tryTakeMVar stepped <*> threadStatus (asyncThreadId c)) >>= \case
    Just n -> return n
    Nothing -> expectationFailure "the controller neither stepped nor waited" >> return Idle
  where
    next = \case
      (Just (), _) -> Just Stepped
      (Nothing, ThreadBlocked BlockedOnSTM) | idleCounts -> Just Idle
      _ -> Nothing
