-- |
-- Module      : Haskoin.Store.Settled.Build.Tasks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The threads of a step of the first build: each takes the next job of
-- a list until none is left.
--
-- == The problem
--
-- Steps 3, 4 and 5 each have a list of jobs of the same kind: a range
-- of heights, a bucket of keys, a chunk of a file. The jobs are not of
-- one size, so a thread takes a job when it is free, and not a share of
-- the list that is cut ahead. Step 4 also needs its jobs to start in
-- their order: a bucket writes its records after the records of the
-- buckets before it, so a bucket that got its memory while an earlier
-- one waited for some would wait for that one for ever.
--
-- == The design
--
-- 'inThreads' runs the threads. A thread takes the next job and admits
-- it, with an action of the caller, before any other thread can take a
-- job: the jobs are admitted one at a time, in their order. An
-- admission that waits, such as one that waits for memory, holds the
-- jobs after it back. A step that needs no order admits with an action
-- that does nothing, and waits inside its job.
--
-- A job that throws stops the other threads, and its exception is the
-- one of the call.
--
-- 'inOrder' is for jobs whose results go to one place in the order of the
-- jobs, such as the records of a run: the jobs are made on the threads,
-- and one more thread uses each result once those before it are used.
--
-- == The memory of the jobs
--
-- The jobs of a step share the memory that the machine gives the build,
-- and a job runs when its share is free. A t'Room' counts the bytes
-- that are free. 'takeRoom' waits for bytes, and is what an admission
-- or the start of a job calls.
module Haskoin.Store.Settled.Build.Tasks
  ( -- * The threads
    inThreads,
    inOrder,

    -- * The memory that the jobs share
    Room,
    newRoom,
    takeRoom,
    giveRoom,
    withRoom,
  )
where

import Control.Concurrent.Async (concurrently_, replicateConcurrently)
import Control.Concurrent.MVar (modifyMVar, newEmptyMVar, newMVar, putMVar, takeMVar)
import Control.Concurrent.STM (TVar, atomically, check, modifyTVar', newTVarIO, readTVar, writeTVar)
import Control.Exception (bracket_)
import Data.IORef (modifyIORef', newIORef, readIORef)

-- | Runs this count of threads, one at least. Each thread gets what the
-- third action gives it for the time of its work, such as a file of its
-- own, and runs the jobs that it takes with the last action. Gives what
-- all the jobs answered, joined in no order.
--
-- The second action admits a job: it is called for one job at a time,
-- in the order of the list, by the thread that then runs the job.
inThreads ::
  (Monoid work) =>
  Int ->
  [job] ->
  (job -> IO ()) ->
  ((own -> IO work) -> IO work) ->
  (own -> job -> IO work) ->
  IO work
inThreads threads jobs admit withOwn one = do
  left <- newMVar jobs
  let next = modifyMVar left $ \case
        [] -> pure ([], Nothing)
        job : rest -> (rest, Just job) <$ admit job
      thread own = do
        work <- newIORef mempty
        let go = next >>= maybe (pure ()) (\job -> one own job >>= \done -> modifyIORef' work (<> done) >> go)
        go
        readIORef work
  mconcat <$> replicateConcurrently (max 1 threads) (withOwn thread)

-- | Makes the jobs on this count of threads, and uses what they give in
-- the order of the list, one at a time, while later jobs are made.
--
-- The first action admits a job, as in 'inThreads'. The results that wait
-- to be used are bounded by it alone: a job that takes memory there holds
-- it until its result is used. Since the jobs are admitted in their order,
-- those that hold the memory are always before the one that waits for it.
inOrder :: Int -> [job] -> (job -> IO ()) -> (job -> IO made) -> (made -> IO ()) -> IO ()
inOrder threads jobs admit make use = do
  places <- mapM (\job -> (job,) <$> newEmptyMVar) jobs
  concurrently_
    (inThreads threads places (admit . fst) ($ ()) (\() (job, place) -> make job >>= putMVar place))
    (mapM_ (\(_, place) -> takeMVar place >>= use) places)

-- | The bytes of memory that the jobs of a step may still take.
newtype Room = Room (TVar Int)

-- | A room with this count of free bytes.
newRoom :: Int -> IO Room
newRoom bytes = Room <$> newTVarIO bytes

-- | Takes this count of bytes, when the room has them: waits until
-- then. A count above what the room ever has waits for ever.
takeRoom :: Room -> Int -> IO ()
takeRoom (Room free) bytes = atomically $ do
  left <- readTVar free
  check (left >= bytes)
  writeTVar free (left - bytes)

-- | Gives this count of bytes back.
giveRoom :: Room -> Int -> IO ()
giveRoom (Room free) bytes = atomically (modifyTVar' free (+ bytes))

-- | Runs an action with this count of bytes of the room: waits for
-- them, and gives them back when the action ends, however it ends.
withRoom :: Room -> Int -> IO a -> IO a
withRoom room bytes = bracket_ (takeRoom room bytes) (giveRoom room bytes)
