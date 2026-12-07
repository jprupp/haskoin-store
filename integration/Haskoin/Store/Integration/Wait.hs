-- |
-- Module      : Haskoin.Store.Integration.Wait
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
-- is seen within a few tens of milliseconds, however generous the deadline.
-- The tests looked four times a second before, and each wait cost an
-- eighth of a second on average for nothing, hundreds of times in a run.
-- The pause between two looks is 25 ms, or twice as long as the last look
-- took if that is longer, so that a look that is costly, such as reading
-- the answers of a web server, takes at most a third of the time of a
-- processor, and does not slow down the store that it waits for: twenty
-- tests run at once.
module Haskoin.Store.Integration.Wait
  ( holdsWithin,
    pollWithin,
  )
where

import Control.Concurrent (threadDelay)
import GHC.Clock (getMonotonicTime)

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
  let go = do
        before <- getMonotonicTime
        answer <- accept <$> look
        after <- getMonotonicTime
        case answer of
          Just b -> return (Just b)
          Nothing
            | after - start > seconds -> return Nothing
            | otherwise -> do
                -- 25 ms at least, and twice as long as the look took
                threadDelay (max 25000 (round ((after - before) * 2000000)))
                go
  go
