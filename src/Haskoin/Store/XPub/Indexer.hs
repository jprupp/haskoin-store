{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.XPub.Indexer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The indexer of xpubs: threads that read xpubs from the database into a
-- cache in the background, so that no request reads an xpub itself
-- (@docs\/xpub-indexing.md@, The indexer).
--
-- A request for an xpub that the cache does not have hands it to the
-- indexer ('requestWithin'), and either waits for the job to be done, up to a
-- set time, or is told when to come back. The work goes on either way, so
-- the client that comes back finds the xpub in the cache. A move of the
-- fleet tip updates the cache in Redis itself ("Haskoin.Store.Fleet.Member"),
-- so the indexer only builds what a request asked for.
--
-- = The queue
--
-- First in, first out, with no key in it twice. A request for a key that is
-- already queued or running joins that job. A key never runs in two
-- threads at once, so two jobs of one xpub never race to write it.
--
-- = Deciding
--
-- When a request does not find its key in the queue, the store estimates
-- when a new job would be done ('estimate'): (place ÷ threads + 1) × the
-- median time of recent jobs. That is rough, since the size of an xpub is
-- not known until it is read, but it only has to tell soon from later.
-- A job that runs knows more: once it has read what it has to do, it tells
-- its size, and the indexer expects it to take that size at the rate of the
-- latest jobs that told theirs (@joinEstimate@).
-- 'decide' then picks one of three, a pure function of the estimate, the
-- wait, the horizon, the room in the queue and the lock:
--
-- * __wait__: queue and lock the key, or join its job, and wait for it;
-- * __refuse and keep the job__: queue and lock it, and answer 429 with
--   @Retry-After@ from the estimate;
-- * __refuse and take nothing__: beyond the horizon, with a full queue, or
--   with the key locked by another store of the fleet, which says when it
--   expects to be done.
--
-- The lock ("Haskoin.Store.XPub.Lock") is taken when the key is queued,
-- not when the job starts, renewed while the store holds the job, and let
-- go when the job is done. A store that loses the race for it takes
-- nothing.
--
-- = Waiting without timers
--
-- A request that waits sets no timer: it waits on a variable of its own,
-- which the job sets when it is done, and a sweeper thread refuses the
-- requests whose time is up ('sweep'). Every timer of a program,
-- @threadDelay@, @registerDelay@ and @timeout@ included, goes through one
-- thread of GHC, its timer manager, which was seen stuck for seconds under
-- load ("Haskoin.Store.Web.Admission" says how). The sweeper sleeps in the
-- system instead ("Haskoin.Store.Alarm"), which does not depend on it.
--
-- __Nothing wakes while nothing is due.__ The sweeper sleeps until the
-- earliest deadline of a waiting request, and not at all while none waits:
-- it waits then for the first to come, in STM. A request whose deadline is
-- earlier than all the others rings its alarm, and the sweeper looks again.
-- The renewer of the locks sleeps a renewal's time only while this store
-- holds a lock, and waits in STM for one to be taken otherwise. A wake
-- on a period would keep GHC from collecting an idle store as an idle
-- program (README, Memory).
--
-- = Estimating a job that runs
--
-- A request that joins a running job is told when it will be done, by one
-- rule. The job is expected to take @total@ in all: its size times the
-- rate of recent jobs if it told its size, the median if not. With @e@ the
-- time it has run:
--
-- * while @e < total@, what is left is @total - e@;
-- * past it, a job that has overrun its estimate by @e - total@ is
--   expected to need as long again as the overrun, and never less than the
--   median.
--
-- The estimate so grows with an overrun, and only by that: a job that
-- takes ten times its estimate is asked about every few overruns, not
-- every few seconds. The size of a job is kept while it runs, and forgotten
-- when it ends, whatever came of it. Telling it sets no timer and wakes
-- nothing: the estimate in the lock is put there once, as when the job
-- starts.
--
-- = What is a parameter
--
-- The job itself, a t'Runner': reading an xpub and writing it to Redis
-- ("Haskoin.Store.Fleet.XPub").
module Haskoin.Store.XPub.Indexer
  ( -- * Settings
    Settings (..),
    defaultSettings,

    -- * The jobs
    Runner (..),
    plainRunner,

    -- * The indexer
    Indexer,
    newIndexer,
    newIndexerWith,
    runIndexer,

    -- * Asking for keys
    Answer (..),
    Refusal (..),
    Unservable (..),
    requestWithin,
    prefetch,
    retryAfter,

    -- * Deciding
    Holder (..),
    Situation (..),
    Decision (..),
    decide,
    estimate,
    median,

    -- * Watching
    IndexerStats (..),
    Counts (..),
    Refusals (..),
    indexerStats,
    indexerIdle,
    indexerRest,

    -- * Steps
    sweep,
    renewHeld,
    runNext,
    awaitWaiter,
    awaitHeld,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (link, replicateConcurrently_, withAsync)
import Control.Concurrent.STM
  ( STM,
    TVar,
    check,
    atomically,
    modifyTVar',
    newTVar,
    newTVarIO,
    readTVar,
    retry,
    writeTVar,
  )
import Control.Exception (Exception, SomeException, fromException, mask)
import Control.Monad (forM_, unless, void, when)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Hashable (Hashable)
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, maybeToList)
import Data.Sequence (Seq, ViewL (..), (|>))
import Data.Sequence qualified as Seq
import Data.Text (Text)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Store.Alarm (Alarm, newAlarm, ring, sleepFor)
import Haskoin.Store.Common (loopForever)
import Haskoin.Store.Exception (catchAny, finally, onException, tryAny)
import Haskoin.Store.XPub.Lock (Lock (..), Taken (..))

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

-- | Settings of the indexer. Times are in microseconds.
data Settings = Settings
  { -- | threads that run jobs; zero or less for one per core. They spend
    -- much of their time waiting for RocksDB, so one per core keeps the
    -- disk busy
    workers :: !Int,
    -- | how long a request may wait for its job
    wait :: !Int,
    -- | beyond this estimate, the store takes no new job
    horizon :: !Int,
    -- | most jobs in the queue
    room :: !Int,
    -- | the median time of a job before any has been timed
    guess :: !Int
  }
  deriving (Eq, Show)

-- | One thread per core, a wait of ten seconds, a horizon of thirty, room
-- for a thousand jobs, and a first guess of a tenth of a second a job.
--
-- These are the settings of every store: none is an option of the
-- program, and a builder who wants others changes them here. The record
-- is for the tests, which set fewer threads or a shorter wait.
defaultSettings :: Settings
defaultSettings =
  Settings
    { workers = 0,
      wait = 10000000,
      horizon = 30000000,
      room = 1000,
      guess = 100000
    }

-- | How many of the latest jobs that requests asked for make the median.
recentJobs :: Int
recentJobs = 31

-------------------------------------------------------------------------------
-- The jobs
-------------------------------------------------------------------------------

-- | What the indexer does with a key.
--
-- The fields are lazy, so that a cache can make a runner of itself before
-- it is built ('System.IO.fixIO').
data Runner k = Runner
  { -- | read the key and write it to the cache; it throws if it fails.
    -- The requests that wait read the cache once it is done, as every
    -- request does: nothing goes from the job to them. It is given a
    -- callback to tell how large the job is, in the units of
    -- 'Haskoin.Store.XPub.indexCost', as soon as it knows, so that a
    -- request that joins the job is told what is left of it rather than
    -- the median; a job that never tells is estimated at the median
    index :: (Int -> IO ()) -> k -> IO (),
    -- | whether the store may take jobs: a store that is not in sync with
    -- its node takes none, since it would write what knows less than the
    -- others
    ready :: IO Bool,
    -- | a job threw
    failed :: k -> SomeException -> IO ()
  }

-- | A runner that only runs the job: it never tells a size, it is always
-- ready, and does nothing when a job fails.
plainRunner :: (k -> IO ()) -> Runner k
plainRunner f =
  Runner
    { index = const f,
      ready = return True,
      failed = \_ _ -> return ()
    }

-- | Where a job is.
data Stage
  = -- | a request reserved it, and is taking its lock
    Pending
  | -- | in the queue
    Queued
  | -- | being run, since a time if known
    Running !(Maybe Int)
  | -- | done, with what came of it, while its lock is let go
    Finishing !Answer

-- | A job of the indexer.
data Job = Job
  { -- | the requests that wait for it
    waiters :: ![TVar Verdict],
    stage :: !Stage
  }

-- | The queue: the keys in line, in order, and every job, queued, pending
-- or running.
data Queue k = Queue
  { line :: !(Seq k),
    jobs :: !(HashMap k Job)
  }

-- | What a waiting request was told, if anything yet.
data Verdict = Waiting | Answered !Answer

-------------------------------------------------------------------------------
-- Answers and decisions
-------------------------------------------------------------------------------

-- | What became of a request for a key.
data Answer
  = -- | the job wrote the key to the cache: the request reads it there
    Indexed
  | -- | refused, with how many microseconds to wait before asking again
    Refused !Refusal !Int
  | -- | the job failed
    Failed
  | -- | the job found that this server cannot serve the key, and will not
    -- for as long as its settings stay: why, in words for the client
    Unserved !Text
  deriving (Eq, Show)

-- | What a job throws to say that this server cannot serve its key, and
-- why, in words for the client: a limit of its settings, which asking
-- again does not lift, as against a failure ('Failed'), which may pass.
-- Its requests are answered 'Unserved'.
newtype Unservable = Unservable Text
  deriving (Show)

instance Exception Unservable

-- | Why a request was refused.
data Refusal
  = -- | another store of the fleet holds the lock of the key
    OtherStore
  | -- | the queue has no room for another job
    QueueFull
  | -- | a new job would be done later than the horizon
    BeyondHorizon
  | -- | the job would be done later than the request may wait; it goes on
    TooLong
  | -- | the request waited as long as it may; the job goes on
    WaitedOut
  | -- | the store is not in sync with its node, and takes no job
    NotInSync
  deriving (Eq, Show, Enum, Bounded)

-- | Seconds for @Retry-After@ from microseconds: rounded up, at least one.
retryAfter :: Int -> Int
retryAfter us = max 1 ((us + 999999) `div` 1000000)

-- | Who has the job of a key.
data Holder
  = -- | nobody
    Nobody
  | -- | this store, queued or running
    ThisStore
  | -- | another store of the fleet, which expects to be done in so many
    -- microseconds
    AnotherStore !Int
  deriving (Eq, Show)

-- | What a decision is made from. Times are in microseconds. The fields
-- are named apart from those of t'Settings', so that an update of either is
-- never ambiguous.
data Situation = Situation
  { -- | when the job would be done: a new one, or the one of this store
    expected :: !Int,
    -- | how long the request may wait: the wait of the settings, or none
    patience :: !Int,
    -- | the horizon: beyond this estimate, take no new job
    reach :: !Int,
    -- | whether the queue has room for a new job
    hasRoom :: !Bool,
    holder :: !Holder
  }
  deriving (Eq, Show)

-- | What to do with a request for a key that the cache does not have.
data Decision
  = -- | queue and lock a new job, or join the job of this store, and wait
    Wait
  | -- | queue and lock a new job, or keep the one of this store, and
    -- refuse with this @Retry-After@ in microseconds: the estimate
    RefuseKeep !Int
  | -- | take nothing, and refuse with this @Retry-After@: from the lock of
    -- another store, or the horizon
    RefuseNothing !Refusal !Int
  deriving (Eq, Show)

-- | The decision of @docs\/xpub-indexing.md@ (The door):
--
-- +------------------------+---------------------------+------------------------------------+
-- | Holder                 | Estimate                  | Decision                           |
-- +========================+===========================+====================================+
-- | another store          | any                       | take nothing, retry from its lock  |
-- +------------------------+---------------------------+------------------------------------+
-- | this store             | within the wait           | join and wait                      |
-- +------------------------+---------------------------+------------------------------------+
-- | this store             | beyond the wait           | keep the job, retry from estimate  |
-- +------------------------+---------------------------+------------------------------------+
-- | nobody, no room        | any                       | take nothing, retry at the horizon |
-- +------------------------+---------------------------+------------------------------------+
-- | nobody                 | beyond the horizon        | take nothing, retry at the horizon |
-- +------------------------+---------------------------+------------------------------------+
-- | nobody                 | within the wait           | queue, lock and wait               |
-- +------------------------+---------------------------+------------------------------------+
-- | nobody                 | within the horizon        | queue, lock, retry from estimate   |
-- +------------------------+---------------------------+------------------------------------+
--
-- A store that takes nothing tells its client to come back at the horizon:
-- by then this store, or another store of the fleet, may have room. In a
-- fleet the estimate of a job that a store holds is the one in its lock in
-- Redis, which every store reads, and the door decides from it before it
-- asks ('Haskoin.Store.XPub.Service.xpubAsk', 'requestWithin').
decide :: Situation -> Decision
decide s = case s.holder of
  AnotherStore t -> RefuseNothing OtherStore (max 0 t)
  ThisStore
    | s.expected <= s.patience -> Wait
    | otherwise -> RefuseKeep s.expected
  Nobody
    | not s.hasRoom -> RefuseNothing QueueFull s.reach
    | s.expected > s.reach -> RefuseNothing BeyondHorizon s.reach
    | s.expected <= s.patience -> Wait
    | otherwise -> RefuseKeep s.expected

-- | When a job at this place in the queue should be done, in the unit of
-- the median: the jobs ahead of it, shared between the threads, and then
-- its own, @(place ÷ threads + 1) × median@.
estimate :: Int -> Int -> Int -> Int
estimate med threads place = med + place * med `div` max 1 threads

-- | The median of some times, or the guess if there are none.
median :: Int -> Seq Int -> Int
median guess xs
  | Seq.null xs = guess
  | otherwise = sort (foldr (:) [] xs) !! (Seq.length xs `div` 2)

-------------------------------------------------------------------------------
-- The indexer
-------------------------------------------------------------------------------

-- | Requests refused since the start, by why.
data Refusals = Refusals
  { otherStore :: !Int,
    queueFull :: !Int,
    beyondHorizon :: !Int,
    tooLong :: !Int,
    waitedOut :: !Int,
    notInSync :: !Int
  }
  deriving (Eq, Show)

-- | What the indexer has done since the start.
data Counts = Counts
  { -- | jobs done
    done :: !Int,
    -- | jobs that threw
    errors :: !Int,
    -- | jobs dropped because the store was not ready
    dropped :: !Int,
    -- | requests answered after waiting
    answered :: !Int,
    -- | locks found taken by another store when they were renewed
    lost :: !Int,
    -- | requests refused, by why
    refused :: !Refusals,
    -- | prefetches that queued a job or found one: they are not refusals,
    -- since nobody waits for them
    prefetched :: !Int,
    -- | prefetches that took nothing: beyond the horizon, with a full queue,
    -- with the key locked by another store, or with the store not ready
    declined :: !Int
  }
  deriving (Eq, Show)

-- | The indexer of keys of type @k@.
data Indexer k = Indexer
  { settings :: !Settings,
    -- | microseconds of a monotonic clock; the tests have one that they
    -- move by hand
    clock :: !(IO Int),
    lock :: !(Lock k),
    runner :: Runner k,
    queue :: !(TVar (Queue k)),
    -- | the requests that wait, by when their time is up and a serial
    -- number, with their keys
    deadlines :: !(TVar (Map (Int, Int) (k, TVar Verdict))),
    serial :: !(TVar Int),
    -- | microseconds of the latest jobs that requests asked for
    times :: !(TVar (Seq Int)),
    -- | the size of each running job that told it
    sizes :: !(TVar (HashMap k Int)),
    -- | microseconds per thousand units of size of the latest jobs that
    -- told their size
    rates :: !(TVar (Seq Int)),
    counts :: !(TVar Counts),
    -- | what the sweeper sleeps on: a request rings it when its deadline
    -- is the earliest ('waiter', 'runIndexer')
    alarm :: !Alarm
  }

-- | An indexer on the monotonic clock of the system. Nothing runs until
-- 'runIndexer' does.
newIndexer :: Settings -> Lock k -> Runner k -> IO (Indexer k)
newIndexer = newIndexerWith ((`div` 1000) . fromIntegral <$> getMonotonicTimeNSec)

-- | An indexer on this clock, which gives microseconds.
newIndexerWith :: IO Int -> Settings -> Lock k -> Runner k -> IO (Indexer k)
newIndexerWith clock s lock runner = do
  n <- if s.workers > 0 then return s.workers else getNumCapabilities
  Indexer s {workers = n, room = max 0 s.room, wait = max 0 s.wait} clock lock runner
    <$> newTVarIO (Queue Seq.empty HashMap.empty)
    <*> newTVarIO Map.empty
    <*> newTVarIO 0
    <*> newTVarIO Seq.empty
    <*> newTVarIO HashMap.empty
    <*> newTVarIO Seq.empty
    <*> newTVarIO (Counts 0 0 0 0 0 (Refusals 0 0 0 0 0 0) 0 0)
    <*> newAlarm

-- | Run the threads of an indexer, its sweeper and the renewal of its
-- locks, forever.
--
-- __The sweeper__ waits for a request to wait ('awaitWaiter'), then sleeps
-- in the system until the earliest deadline ("Haskoin.Store.Alarm"), and
-- refuses those that are due ('sweep'). What wakes it: the first waiter,
-- in STM; the earliest deadline; and the ring of a request whose deadline
-- is earlier than the one it sleeps to (@ask@). No wake is lost: a request
-- that comes after the sweeper read the deadlines rings the alarm, and the
-- ring of a request that comes before the sleep ends the sleep at once. A
-- deadline that is not the earliest needs no ring: the sweeper wakes
-- before it, and looks again.
--
-- __The renewer__ waits for this store to hold a lock ('awaitHeld'), then
-- sleeps a renewal's time ('every' of the lock) and renews what it holds
-- ('renewHeld'). A lock taken while it sleeps is renewed at the end of
-- that sleep, sooner than its renewal's time after it was taken.
runIndexer :: (Hashable k) => Indexer k -> IO ()
runIndexer i = do
  -- the renewer's own alarm, which nothing rings: two threads that slept
  -- on one alarm would take each other's rings
  pause <- newAlarm
  withAsync sweeper $ \a1 ->
    withAsync (renewer pause) $ \a2 -> do
      link a1
      link a2
      replicateConcurrently_ i.settings.workers (loopForever (next i >>= run i))
  where
    sweeper = loopForever $ do
      due <- atomically (awaitWaiter i)
      now <- i.clock
      if due <= now then sweep i else void (sleepFor i.alarm (due - now))
    renewer pause = loopForever $ do
      atomically (awaitHeld i)
      due <- (+ i.lock.every) <$> i.clock
      let sleep = do
            now <- i.clock
            when (now < due) (sleepFor pause (due - now) >> sleep)
      sleep
      renewHeld i

-- | Wait until a request waits for a job, and give the earliest deadline
-- of those that wait.
awaitWaiter :: Indexer k -> STM Int
awaitWaiter i = maybe retry (return . fst . fst) . Map.lookupMin =<< readTVar i.deadlines

-- | Wait until this store holds the lock of a job, queued or running.
awaitHeld :: Indexer k -> STM ()
awaitHeld i = do
  q <- readTVar i.queue
  unless (any (holding . (.stage)) (HashMap.elems q.jobs)) retry

-------------------------------------------------------------------------------
-- Asking
-------------------------------------------------------------------------------

-- | What a request does after it has looked at the queue.
data Step
  = -- | it has its answer
    Done !Answer
  | -- | it waits for a job
    Await !(Int, Int) !(TVar Verdict)
  | -- | it reserved a new job, and takes its lock, then waits, or answers
    Take !Decision !(Maybe ((Int, Int), TVar Verdict)) !Int

-- | Ask for a key that the cache does not have, as a request does, for a
-- door that decided from the estimate in the lock of the key, which every
-- store of a fleet reads, that the request waits: it joins a job of this
-- store and waits, whatever this store's own estimate, so that every store
-- gives the same answer from the one estimate. It waits at most so many
-- microseconds, and no longer than the wait of the settings, as for a
-- request that waited for another store already and takes the job over
-- when that store let go of it. A new job is queued, or refused
-- ('decide'). 'Indexed' means that the cache has the key now, and the
-- request reads it there, as every request does. Each refusal is counted
-- by why, in a t'Refusals'.
requestWithin :: (Hashable k) => Indexer k -> Int -> k -> IO Answer
requestWithin i wait k = do
  a <- ask i (max 0 (min wait i.settings.wait)) k
  case a of
    Refused why _ -> atomically (refuse i why)
    _ -> return ()
  return a

-- | Ask for a key without waiting: queue it if a request could, and answer
-- at once. For a request that was answered from elsewhere and wants the key
-- in the cache for next time. Nobody waits for the answer, so it is not a
-- refusal when it says to come back: it counts as 'prefetched' if a job is
-- queued for the key, and as 'declined' if not.
prefetch :: (Hashable k) => Indexer k -> k -> IO Answer
prefetch i k = do
  a <- ask i 0 k
  atomically . modifyTVar' i.counts $ \c -> case a of
    Refused TooLong _ -> c {prefetched = c.prefetched + 1}
    Refused _ _ -> c {declined = c.declined + 1}
    _ -> c
  return a

-- | Ask for a key, waiting so many microseconds at most: a request that
-- may wait joins a job of this store, whatever its estimate. It counts
-- nothing: 'requestWithin' and 'prefetch' count what they were told.
--
-- The reservation of a new job ('Pending') and the attempt to take its lock
-- run masked, and an exception that comes while the lock is being taken
-- undoes the reservation ('abandonReserved'): it answers the requests that
-- joined the job, and lets go of the lock if it was taken. Only waiting and
-- the call to Redis can be interrupted. A request killed between the two,
-- by its client going away or by a sibling of @mapConcurrently@ that
-- failed, once left the job 'Pending' for good, and every later request
-- for the key waited on it in vain.
ask :: (Hashable k) => Indexer k -> Int -> k -> IO Answer
ask i wait k =
  i.runner.ready >>= \case
    False -> return (Refused NotInSync i.settings.horizon)
    True -> mask $ \restore -> do
      now <- i.clock
      step <- atomically $ do
        q <- readTVar i.queue
        med <- median i.settings.guess <$> readTVar i.times
        expected <- expectedOf i k
        case HashMap.lookup k q.jobs of
          Just Job {stage = Finishing a} -> return (Done a)
          Just job -> do
            let est = joinEstimate i.settings.workers q med expected now k job
            case if wait > 0 then Wait else decision est True ThisStore of
              Wait -> do
                (key, v) <- waiter i k (now + wait)
                joinJob i k v
                return (Await key v)
              RefuseKeep e -> return (Done (Refused TooLong e))
              RefuseNothing why e -> return (Done (Refused why e))
          Nothing -> do
            let place = Seq.length q.line
                est = estimate med i.settings.workers place
            case decision est (place < i.settings.room) Nobody of
              RefuseNothing why e -> return (Done (Refused why e))
              d -> do
                w <- if d == Wait then Just <$> waiter i k (now + wait) else return Nothing
                let job = Job {waiters = maybeToList (snd <$> w), stage = Pending}
                writeTVar i.queue q {jobs = HashMap.insert k job q.jobs}
                return (Take d w est)
      -- a waiter that is due before all the others wakes the sweeper,
      -- which may sleep to a later deadline
      forM_ (case step of Await key _ -> Just key; Take _ w _ -> fst <$> w; Done _ -> Nothing) $ \key ->
        atomically (firstDue i key) >>= \first -> when first (ring i.alarm)
      case step of
        Done a -> return a
        Await key v -> restore (await i key v)
        Take d w est ->
          (restore (acquireFor i k est) `onException` abandonReserved i k) >>= \case
            Just a -> do
              forM_ w (unwait i . fst)
              return a
            Nothing -> case (d, w) of
              (Wait, Just (key, v)) -> restore (await i key v)
              (RefuseKeep e, _) -> return (Refused TooLong e)
              _ -> return Failed
  where
    -- a request that may not wait does not, even for a job due at once
    decision est room holder =
      case decide Situation {expected = est, patience = wait, reach = i.settings.horizon, hasRoom = room, holder} of
        Wait | wait <= 0 -> RefuseKeep est
        d -> d

-- | Take the lock of a reserved job and queue it; or, if another store
-- holds the lock, drop the reservation and answer the requests that
-- joined it. 'Nothing' once the job is queued. A lock
-- that cannot be taken, as when Redis is gone, throws ('abandonReserved'
-- undoes the reservation).
acquireFor :: (Hashable k) => Indexer k -> k -> Int -> IO (Maybe Answer)
acquireFor i k est =
  i.lock.acquire k est >>= \case
    Took -> do
      atomically . modifyTVar' i.queue $ \q -> case HashMap.lookup k q.jobs of
        Just job@Job {stage = Pending} ->
          q {line = q.line |> k, jobs = HashMap.insert k job {stage = Queued} q.jobs}
        _ -> q
      return Nothing
    Held t -> do
      let a = case decide (Situation 0 0 0 False (AnotherStore t)) of
            RefuseNothing why e -> Refused why e
            _ -> Refused OtherStore (max 0 t)
      void (atomically (unreserve i k a))
      return (Just a)

-- | Drop the reservation of a key, if its job is still 'Pending', and
-- answer the requests that joined it.
unreserve :: (Hashable k) => Indexer k -> k -> Answer -> STM (Maybe Job)
unreserve i k a = do
  q <- readTVar i.queue
  case HashMap.lookup k q.jobs of
    Just job@Job {stage = Pending} -> do
      writeTVar i.queue q {jobs = HashMap.delete k q.jobs}
      mapM_ (answer a) job.waiters
      return (Just job)
    _ -> return Nothing

-- | Undo the reservation of a key after an exception: drop the job if it is
-- still 'Pending', answering its requests 'Failed', and let go of the lock,
-- which the store may hold if the exception came after it was taken. A job
-- already queued is left: a worker runs it.
abandonReserved :: (Hashable k) => Indexer k -> k -> IO ()
abandonReserved i k = do
  gone <- atomically (unreserve i k Failed)
  forM_ gone $ \_ -> i.lock.release k

-- | A request waits for the job of a key.
joinJob :: (Hashable k) => Indexer k -> k -> TVar Verdict -> STM ()
joinJob i k v = do
  q <- readTVar i.queue
  forM_ (HashMap.lookup k q.jobs) $ \job ->
    writeTVar i.queue q {jobs = HashMap.insert k job {waiters = v : job.waiters} q.jobs}

-- | When the job of a key that a request joins should be done: a queued
-- one from its place; a running one from what it has left.
--
-- A running job is expected to take @total@ in all: the time that its size
-- says, if it told one ('expectedOf'), the median if not. With @e@ the time
-- it has run, it has @total - e@ left; and once it has run longer than
-- @total@, as long again as it has overrun, and never less than the median:
-- @max med (e - total)@. An estimate that held at the median while a job
-- ran on sent the clients of a large wallet back every few seconds for as
-- long as it took. One that grew with the whole time run sent them back at
-- about twice its length. This one grows with the overrun, and only by
-- that: a job that proves larger than it said is asked about again at
-- longer and longer gaps.
joinEstimate :: (Hashable k) => Int -> Queue k -> Int -> Maybe Int -> Int -> k -> Job -> Int
joinEstimate threads q med expected now k job = case job.stage of
  Running (Just t) ->
    let e = max 0 (now - t)
        total = fromMaybe med expected
     in if total > e then total - e else max med (e - total)
  Running Nothing -> fromMaybe med expected
  Finishing {} -> 0
  Queued -> estimate med threads (fromMaybe (Seq.length q.line) (Seq.elemIndexL k q.line))
  Pending -> estimate med threads (Seq.length q.line)

-- | What the running job of a key is expected to take in all, from the
-- size that it told and the rate of the latest jobs that told theirs; or
-- 'Nothing' if it told none.
expectedOf :: (Hashable k) => Indexer k -> k -> STM (Maybe Int)
expectedOf i k = ($ k) <$> expectations i

-- | 'expectedOf' for every key at once.
expectations :: (Hashable k) => Indexer k -> STM (k -> Maybe Int)
expectations i = do
  known <- readTVar i.sizes
  rate <- median rateGuess <$> readTVar i.rates
  return $ \k -> (\n -> n * rate `div` 1000) <$> HashMap.lookup k known

-- | Microseconds per thousand units of size of a job, before any job has
-- told its size: 50 microseconds a unit, that is 100 a transaction, at the
-- two units that 'Haskoin.Store.XPub.indexCost' prices a transaction.
rateGuess :: Int
rateGuess = 50000

-- | A new waiter, whose time is up at the given time. The serial number
-- makes the key of each waiter its own, and orders those of one deadline
-- as they came.
waiter :: Indexer k -> k -> Int -> STM ((Int, Int), TVar Verdict)
waiter i k deadline = do
  n <- readTVar i.serial
  writeTVar i.serial (n + 1)
  v <- newTVar Waiting
  modifyTVar' i.deadlines (Map.insert (deadline, n) (k, v))
  return ((deadline, n), v)

-- | Whether a waiter is the first due of those that wait: then the sweeper,
-- which may sleep to a later deadline, has to be woken ('runIndexer').
firstDue :: Indexer k -> (Int, Int) -> STM Bool
firstDue i key = maybe False ((== key) . fst) . Map.lookupMin <$> readTVar i.deadlines

-- | Forget a waiter.
unwait :: Indexer k -> (Int, Int) -> IO ()
unwait i key = atomically (modifyTVar' i.deadlines (Map.delete key))

-- | Wait for a verdict.
await :: Indexer k -> (Int, Int) -> TVar Verdict -> IO Answer
await i key v = do
  a <-
    atomically
      ( readTVar v >>= \case
          Waiting -> retry
          Answered a -> return a
      )
      `finally` unwait i key
  case a of
    Indexed -> atomically (modifyTVar' i.counts (\c -> c {answered = c.answered + 1}))
    _ -> return ()
  return a

-- | Tell a waiting request, unless it was told already.
answer :: Answer -> TVar Verdict -> STM ()
answer a v =
  readTVar v >>= \case
    Waiting -> writeTVar v (Answered a)
    _ -> return ()

-- | Count a refusal.
refuse :: Indexer k -> Refusal -> STM ()
refuse i why = modifyTVar' i.counts $ \c ->
  let r = c.refused
   in c
        { refused = case why of
            OtherStore -> r {otherStore = r.otherStore + 1}
            QueueFull -> r {queueFull = r.queueFull + 1}
            BeyondHorizon -> r {beyondHorizon = r.beyondHorizon + 1}
            TooLong -> r {tooLong = r.tooLong + 1}
            WaitedOut -> r {waitedOut = r.waitedOut + 1}
            NotInSync -> r {notInSync = r.notInSync + 1}
        }

-------------------------------------------------------------------------------
-- Running
-------------------------------------------------------------------------------

-- | Take the next job in line. It blocks while there is none.
next :: (Hashable k) => Indexer k -> IO (k, Job)
next i = atomically (readTVar i.queue >>= pick)
  where
    pick q = do
      (k, q') <- case Seq.viewl q.line of
        k :< rest -> return (k, q {line = rest})
        EmptyL -> retry
      case HashMap.lookup k q'.jobs of
        Just job -> do
          writeTVar i.queue q' {jobs = HashMap.insert k job {stage = Running Nothing} q'.jobs}
          return (k, job)
        -- not possible: every key of the queue has a job
        Nothing -> pick q'

-- | Run the next job in this thread, if there is one: for tests, which run
-- jobs one by one without the threads of 'runIndexer'. Returns whether
-- there was one.
runNext :: (Hashable k) => Indexer k -> IO Bool
runNext i = do
  q <- atomically (readTVar i.queue)
  if Seq.null q.line
    then return False
    else next i >>= run i >> return True

-- | Run a job, then let go of its lock and tell the requests that wait.
run :: (Hashable k) => Indexer k -> (k, Job) -> IO ()
run i (k, _) =
  i.runner.ready >>= \case
    False -> do
      atomically (modifyTVar' i.counts (\c -> c {dropped = c.dropped + 1}))
      finish i k (Refused NotInSync i.settings.horizon)
    True -> do
      t0 <- i.clock
      atomically . modifyTVar' i.queue $ \q ->
        q {jobs = HashMap.adjust (\j -> j {stage = started t0 j.stage}) k q.jobs}
      -- the estimate in the lock, which the other stores read, from now
      -- that the job runs, and again once it tells its size
      publish i k
      let told n = do
            atomically (modifyTVar' i.sizes (HashMap.insert k (max 0 n)))
            -- the estimate is advice: a lock that cannot be renewed
            -- does not fail the job
            publish i k `catchAny` \_ -> return ()
          forget = atomically $ do
            size <- HashMap.lookup k <$> readTVar i.sizes
            modifyTVar' i.sizes (HashMap.delete k)
            return size
      -- the size is forgotten when the job ends, whatever came of it
      r <- tryAny (i.runner.index told k) `onException` forget
      t1 <- i.clock
      size <- forget
      case r of
        Right () -> do
          atomically $ do
            modifyTVar' i.counts (\c -> c {done = c.done + 1})
            modifyTVar' i.times (\ts -> Seq.take recentJobs ((t1 - t0) Seq.<| ts))
            forM_ size $ \n ->
              when (n > 0) $
                modifyTVar' i.rates (\rs -> Seq.take recentJobs (((t1 - t0) * 1000 `div` n) Seq.<| rs))
          finish i k Indexed
        Left e -> do
          atomically (modifyTVar' i.counts (\c -> c {errors = c.errors + 1}))
          i.runner.failed k e `catchAny` \_ -> return ()
          finish i k (maybe Failed (\(Unservable why) -> Unserved why) (fromException e))
  where
    started t = \case
      Running _ -> Running (Just t)
      s -> s

-- | A job is done: tell the requests that wait, at once; then let go of
-- its lock, then of the job.
--
-- The job stays, finishing, while its lock is let go, which is a call to
-- Redis: a request that comes meanwhile has its answer at once. Without
-- that, it would have found the lock of this store, and taken it for that
-- of another. The requests that waited do not wait for that call: what they
-- read was written before it.
finish :: (Hashable k) => Indexer k -> k -> Answer -> IO ()
finish i k a = do
  known <- atomically $ do
    q <- readTVar i.queue
    case HashMap.lookup k q.jobs of
      Nothing -> return False
      Just job -> do
        mapM_ (answer a) job.waiters
        writeTVar i.queue q {jobs = HashMap.insert k job {waiters = [], stage = Finishing a} q.jobs}
        return True
  when known $ do
    i.lock.release k
    atomically $ do
      q <- readTVar i.queue
      forM_ (HashMap.lookup k q.jobs) $ \job -> do
        mapM_ (answer a) job.waiters
        writeTVar i.queue q {jobs = HashMap.delete k q.jobs}

-- | Refuse the requests whose time is up, with the estimate of their jobs:
-- what the sweeper does at each deadline ('runIndexer'). Each request
-- counts its own refusal ('requestWithin').
sweep :: (Hashable k) => Indexer k -> IO ()
sweep i = do
  now <- i.clock
  atomically $ do
    ds <- readTVar i.deadlines
    let (due, rest) = Map.spanAntitone (\(t, _) -> t <= now) ds
    unless (Map.null due) $ do
      writeTVar i.deadlines rest
      q <- readTVar i.queue
      med <- median i.settings.guess <$> readTVar i.times
      forM_ due $ \(k, v) ->
        readTVar v >>= \case
          Waiting -> do
            expected <- expectedOf i k
            let e = maybe med (joinEstimate i.settings.workers q med expected now k) (HashMap.lookup k q.jobs)
            writeTVar v (Answered (Refused WaitedOut e))
          Answered _ -> return ()

-- | Put the estimate of the job of a key in its lock now, rather than at
-- the next renewal: when it starts to run, and when it tells its size. Every store of a fleet decides
-- from the estimate in the lock, and gives the same @Retry-After@ from it.
publish :: (Hashable k) => Indexer k -> k -> IO ()
publish i k = do
  now <- i.clock
  est <- atomically $ do
    q <- readTVar i.queue
    med <- median i.settings.guess <$> readTVar i.times
    expected <- expectedOf i k
    return (joinEstimate i.settings.workers q med expected now k <$> HashMap.lookup k q.jobs)
  forM_ est $ \e -> void (i.lock.renew [(k, e)])

-- | Renew the locks of the jobs that this store holds, queued or running,
-- each with its estimate: what the indexer does every so often ('every' of the lock), while it holds one.
renewHeld :: (Hashable k) => Indexer k -> IO ()
renewHeld i = do
  now <- i.clock
  held <- atomically $ do
    q <- readTVar i.queue
    med <- median i.settings.guess <$> readTVar i.times
    expecting <- expectations i
    let threads = i.settings.workers
        places = HashMap.fromList (zip (foldr (:) [] q.line) [0 :: Int ..])
        estimateOf k job = case job.stage of
          Running {} -> joinEstimate threads q med (expecting k) now k job
          _ -> estimate med threads (HashMap.findWithDefault 0 k places)
        mine = [(k, job) | (k, job) <- HashMap.toList q.jobs, holding job.stage]
    return [(k, estimateOf k job) | (k, job) <- mine]
  -- nothing to renew when the job that woke the renewer ended meanwhile
  n <- if null held then return 0 else i.lock.renew held
  when (n > 0) $ atomically (modifyTVar' i.counts (\c -> c {lost = c.lost + n}))

-- | Whether the store holds the lock of a job at this stage: a pending job
-- has not taken its lock yet, and a finishing one is letting go of it.
holding :: Stage -> Bool
holding = \case
  Pending -> False
  Finishing {} -> False
  _ -> True

-------------------------------------------------------------------------------
-- Watching
-------------------------------------------------------------------------------

-- | What the indexer holds and has done.
data IndexerStats = IndexerStats
  { -- | jobs in the queue
    queued :: !Int,
    -- | jobs running
    running :: !Int,
    -- | requests waiting for a job
    waiting :: !Int,
    -- | what it has done since the start
    counts :: !Counts,
    -- | the median time of the latest jobs that requests asked for, in
    -- microseconds
    median :: !Int
  }
  deriving (Eq, Show)

-- | Whether the indexer has nothing to do: no job queued, waiting for its
-- lock, running or letting go of its lock. For tests.
indexerIdle :: Indexer k -> IO Bool
indexerIdle i = HashMap.null . (.jobs) <$> atomically (readTVar i.queue)

-- | Wait until the indexer has nothing to do ('indexerIdle'). A job
-- answers before it lets go of its lock, so the indexer is still at work
-- for a moment after its answer: a test that counts jobs waits for this
-- first. For tests.
indexerRest :: Indexer k -> IO ()
indexerRest i = atomically (readTVar i.queue >>= check . HashMap.null . (.jobs))

-- | What the indexer holds and has done now.
indexerStats :: Indexer k -> IO IndexerStats
indexerStats i = atomically $ do
  q <- readTVar i.queue
  ds <- readTVar i.deadlines
  ts <- readTVar i.times
  c <- readTVar i.counts
  return
    IndexerStats
      { queued = Seq.length q.line,
        running = length [() | Job {stage = Running {}} <- HashMap.elems q.jobs],
        waiting = Map.size ds,
        counts = c,
        median = median i.settings.guess ts
      }
