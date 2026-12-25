{-# LANGUAGE LambdaCase #-}

-- |
-- Module      : Haskoin.Store.Cores
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Work on several cores, and how long an action took.
--
-- The import of a block has the cores to itself and splits its work over
-- all of them ('onAllCores'). A request does not: other requests are
-- answered at the same time, and with a client for each core a thread more
-- only makes them wait for each other. So a request that reads a list
-- shares the work with the cores that no other list is using, if there are
-- any ('shared'). The check of the store's chain at a start takes its blocks
-- in order, one at a time, and has other cores read them before it gets to
-- them ('ahead').
--
-- Reads that wait for the drive use no core while they wait, so they are
-- not counted in cores: a list sends many of them at once ('manyReads').
module Haskoin.Store.Cores
  ( -- * For an import
    onAllCores,

    -- * For a walk in order
    ahead,

    -- * For a request
    Fan,
    newFan,
    Grain (..),
    shared,

    -- * For reads that wait for the drive
    manyReads,
    readsAtOnce,

    -- * Pieces of a list
    chunksOf,

    -- * Time
    stopwatch,
  )
where

import Control.Concurrent (getNumCapabilities, yield)
import Control.Concurrent.Async (link, replicateConcurrently_, wait, withAsync, withAsyncOn)
import Control.Concurrent.STM
  ( atomically,
    check,
    modifyTVar',
    newTVarIO,
    readTVar,
    retry,
    writeTVar,
  )
import Control.Exception (SomeException, throwIO)
import Control.Monad (forM)
import Data.IORef (IORef, atomicModifyIORef', atomicWriteIORef, newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Void (absurd)
import GHC.Clock (getMonotonicTime)
import Haskoin.Store.Exception (bracket, tryAny)
import Sediment.CacheFirst (fromDrive, fromMemory)
import Sediment.Parallel (inParallel, pooled)

-- | Split a list in pieces, as many for each core as the first number says
-- and none shorter than the second unless it is the only one, and work on
-- the pieces at the same time. The results are in the order of the pieces.
--
-- Each piece is given to a thread that is bound to a core, the pieces in
-- turn. Left to the scheduler, new threads start on the core of the thread
-- that made them and move to idle cores only as it gets to them, which is
-- too late for work of a few milliseconds.
onAllCores :: Int -> Int -> ([a] -> IO b) -> [a] -> IO [b]
onAllCores perCore least work items = do
  cores <- getNumCapabilities
  let pieces = max 1 (cores * perCore)
      size = max least ((length items + pieces - 1) `div` pieces)
  case chunksOf size items of
    [] -> return []
    [one] -> pure <$> work one
    many -> go (zip [0 ..] many)
  where
    -- every thread is stopped if one of them fails
    go [] = return []
    go ((core, piece) : more) =
      withAsyncOn core (work piece) $ \running -> do
        others <- go more
        (: others) <$> wait running

-- | Use the items of a list in order, one at a time on the calling thread,
-- with what so many other threads made of each of them before its turn. At
-- most as many items as the window says are begun and not yet used, so a
-- long list holds no more than that in memory.
--
-- When making something of an item fails, its error is thrown at the turn of
-- the item: the ones before it are used first, as if one thread had done it
-- all. Every other thread has ended when this returns or throws.
ahead :: Int -> Int -> (a -> IO b) -> (a -> b -> IO ()) -> [a] -> IO ()
ahead workers window make use items = do
  queue <- newTVarIO numbered
  used <- newTVarIO 0
  made <- newTVarIO IntMap.empty
  let begun =
        atomically $
          readTVar queue >>= \case
            [] -> return Nothing
            next@(k, _) : more -> do
              done <- readTVar used
              check (k < done + max 1 window)
              writeTVar queue more
              return (Just next)
      work =
        begun
          >>= mapM_
            ( \(k, a) -> do
                result <- tryAny (make a)
                atomically (modifyTVar' made (IntMap.insert k result))
                work
            )
      turn (k, a) = do
        result <- atomically $ do
          results <- readTVar made
          writeTVar made (IntMap.delete k results)
          maybe retry return (IntMap.lookup k results)
        either throwIO (use a) result
        atomically (writeTVar used (k + 1))
  withAsync (replicateConcurrently_ (max 1 workers) work) $ \working ->
    link working >> mapM_ turn numbered
  where
    numbered = zip [0 :: Int ..] items

-- | How many threads work on lists for requests, of how many that may: one
-- for each core. All the requests that read one database count in the same
-- one.
data Fan = Fan
  { most :: !Int,
    atWork :: !(IORef Int)
  }

-- | A count of at most so many threads, none at work.
newFan :: Int -> IO Fan
newFan most = Fan most <$> newIORef 0

-- | How a list is cut: one shorter than @least@ is not worth a thread, and
-- a longer one is worked on in chunks of @size@.
data Grain = Grain {least :: !Int, size :: !Int}

-- | Work on the chunks of a list, with the help of as many more threads as
-- the count has left, and give the results in the order of the chunks. With
-- none left, or a short list, the calling thread works on the whole list as
-- one chunk: the cost over doing just that is two changes of the count, or
-- nothing.
--
-- = Who works on what
--
-- The chunks are in one queue. The calling thread and its helpers each take
-- the next one when they are done with the last, so a thread that starts
-- late, or that the scheduler takes from its core, delays no more than the
-- chunk that it has. The caller never waits for a helper to start.
--
-- A new thread starts on the core of the thread that made it, and an idle
-- core gets it only when that one goes through the scheduler. So the caller
-- yields once its helpers are made. A helper yields after each chunk, for a
-- request that waits for its core.
--
-- = How it ends
--
-- It returns or throws only once every helper has ended, so what the work
-- reads (a view of the database) is needed no longer than the call. When a
-- chunk fails no other is begun, and the error thrown is that of the first
-- chunk that failed in the order of the list, as if one thread had worked
-- on them all. When the calling thread is stopped, so are the helpers.
shared :: Fan -> Grain -> ([a] -> IO b) -> [a] -> IO [b]
shared _ _ _ [] = return []
shared fan grain work items
  | count < grain.least = alone
  | otherwise = bracket reserved (freed . (+ 1)) (\helpers -> if helpers == 0 then alone else together helpers)
  where
    count = length items
    chunks = chunksOf grain.size items
    alone = pure <$> work items
    -- the caller counts, and works whether or not there is room for it
    reserved = atomicModifyIORef' fan.atWork $ \working ->
      let helpers = max 0 (min (length chunks - 1) (fan.most - working - 1))
       in (working + 1 + helpers, helpers)
    freed n = atomicModifyIORef' fan.atWork (\working -> (working - n, ()))
    together helpers = do
      results <- forM chunks $ \chunk -> (chunk,) <$> newIORef Nothing
      queue <- newIORef results
      let begun = atomicModifyIORef' queue $ \case
            [] -> ([], Nothing)
            next : more -> (more, Just next)
          drain pause =
            begun
              >>= mapM_
                ( \(chunk, result) -> do
                    done <- tryAny (work chunk)
                    writeIORef result (Just done)
                    case done of
                      Left _ -> atomicWriteIORef queue []
                      Right _ -> pause >> drain pause
                )
          helpedBy 0 = yield >> drain (return ())
          helpedBy n = withAsync (drain yield) (\helper -> helpedBy (n - 1 :: Int) >> wait helper)
      helpedBy helpers
      mapM (readIORef . snd) results >>= inOrder
    inOrder :: [Maybe (Either SomeException b)] -> IO [b]
    inOrder = mapM $ \case
      Just (Right b) -> return b
      Just (Left e) -> throwIO e
      Nothing -> throwIO (userError "A chunk of a shared list was not worked on")

-- | A list in pieces of a length, the last one shorter.
chunksOf :: Int -> [a] -> [[a]]
chunksOf _ [] = []
chunksOf n xs = let (a, b) = splitAt n xs in a : chunksOf n b

-- | Run an action and say how many seconds it took.
stopwatch :: IO a -> IO (a, Double)
stopwatch action = do
  start <- getMonotonicTime
  x <- action
  end <- getMonotonicTime
  return (x, end - start)

-- | An action that reads the files of the database, for each of some items,
-- in their order: up to 'readsAtOnce' of them wait for the drive together.
-- A drive answers many reads at once in little more time than one, so the
-- count of cores is no measure for them ("Sediment.Parallel").
--
-- A few items, whose bytes are mostly in memory, are read in the thread that
-- asks, one after another, and only from the first that would wait for the
-- drive on do they get threads. More of them use the cores in memory too.
manyReads :: (a -> IO b) -> [a] -> IO [b]
manyReads action items
  | null (drop readsAtOnce items) = few items
  | otherwise = either absurd id <$> inParallel readsAtOnce (fmap Right . action) items
  where
    few [] = return []
    few [x] = (: []) <$> action x
    few (x : xs) =
      fromMemory (action x) >>= \case
        Just y -> (y :) <$> few xs
        Nothing -> fromDrive (pooled readsAtOnce (x : xs) action)

-- | The most reads of one list that wait for the drive at once. For a
-- hundred transactions of 3,000 outputs each, on a drive of flash, 128 were
-- no faster than 32, and one at a time took more than twice as long.
readsAtOnce :: Int
readsAtOnce = 32
