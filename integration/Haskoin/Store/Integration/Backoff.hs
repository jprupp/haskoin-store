-- |
-- Module      : Haskoin.Store.Integration.Backoff
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Waiting for a condition that nothing signals: the last resort of a test.
--
-- A test waits for what it can hear first: a message of the node's ZeroMQ
-- socket, an RPC of the node that blocks until the node is done
-- (@syncwithvalidationinterfacequeue@, @waitforblockheight@), a variable
-- of the store that changes (an STM transaction that retries), or the
-- answer of a container. Some conditions have no such sign, such as the
-- answer of the store's web server, whose cache fills in the background,
-- or a node that has not bound its RPC yet. These look at the condition
-- again and again, soon after each look, until it holds or a deadline
-- passes.
--
-- The deadline bounds a failure, never a success: a condition that holds
-- is seen soon, however generous the deadline. The pause between two looks
-- starts at 20 ms and doubles up to 200 ms, each drawn at random between
-- half and all of that, so that tests that look at once do not look in
-- step: a condition that holds soon is seen soon, and a long wait costs
-- little.
module Haskoin.Store.Integration.Backoff
  ( holdsWithin,
    pollWithin,
    blockedWithin,
    sleepForever,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (forever)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (BlockReason, ThreadId, ThreadStatus (..), threadStatus)
import System.Random (randomRIO)

-- | Look at a condition until it holds, for so many seconds at most:
-- whether it held. The last look is after the deadline, so that a
-- condition that holds at the end is never reported as failed.
holdsWithin :: Double -> IO Bool -> IO Bool
holdsWithin seconds check = (== Just ()) <$> pollWithin seconds (\ok -> if ok then Just () else Nothing) check

-- | Look until a look gives an answer that a function accepts, for so many
-- seconds at most: the answer accepted, or 'Nothing' at the deadline.
pollWithin :: Double -> (a -> Maybe b) -> IO a -> IO (Maybe b)
pollWithin seconds accept look = do
  start <- getMonotonicTime
  let go pause = do
        answer <- accept <$> look
        after <- getMonotonicTime
        case answer of
          Just b -> return (Just b)
          Nothing
            | after - start > seconds -> return Nothing
            | otherwise -> do
                randomRIO (pause `div` 2, pause) >>= threadDelay
                go (min 200000 (2 * pause))
  go (20000 :: Int)

-- | Look at a thread until it is blocked for one of these reasons, or has
-- ended, for so many seconds at most: its state then, or 'Nothing' at the
-- deadline. A thread blocked in an STM transaction or on an @MVar@ waits
-- for another to change something: the sign that it has gone as far as it
-- can, without a clock.
blockedWithin :: Double -> [BlockReason] -> ThreadId -> IO (Maybe ThreadStatus)
blockedWithin seconds reasons t = pollWithin seconds settled (threadStatus t)
  where
    settled s = case s of
      ThreadBlocked r | r `elem` reasons -> Just s
      ThreadFinished -> Just s
      ThreadDied -> Just s
      _ -> Nothing

-- | Sleep until stopped: a thread that a test stops, by an exception, at
-- a moment of its choosing. The one place where tests may name
-- 'threadDelay' is a module whose name ends in Backoff.
sleepForever :: IO a
sleepForever = forever (threadDelay maxBound)
