-- |
-- Module      : Haskoin.Store.Coalesce
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- One run of a slow action for all the calls of a moment.
module Haskoin.Store.Coalesce
  ( Coalesce,
    newCoalesce,
    coalesced,
  )
where

import Control.Concurrent (forkIOWithUnmask)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, readMVar)
import Control.Exception (SomeException, mask_, throwIO, try)
import Control.Monad (void, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef)

-- | An action whose result the calls of the same moment share
-- ('coalesced'): the turn that it is at.
newtype Coalesce a = Coalesce (IORef (Turn a))

-- | Idle, or a run going, and maybe the run that starts when it ends, for
-- the calls that came during the first.
data Turn a
  = Idle
  | Going !(Maybe (Run a))

-- | A run that waits for its turn: its action, and its result for all the
-- calls that it is for.
data Run a = Run !(IO a) !(MVar (Either SomeException a))

newCoalesce :: IO (Coalesce a)
newCoalesce = Coalesce <$> newIORef Idle

-- | Run the action, or take the result of a run of it that started after
-- this call: a call during a run waits for the next one, which starts when
-- the run ends. So each result is of a moment within the call, and a burst
-- of calls makes one run in place of one each.
--
-- The runs are in a thread of their own, which no caller knows, and the
-- callers only wait for the result. A caller that is killed while it waits,
-- as that of a client that went away, so takes neither the turn nor the
-- result from the others. What the action throws is thrown to every caller
-- of its run.
coalesced :: Coalesce a -> IO a -> IO a
coalesced (Coalesce ref) act = do
  mine <- newEmptyMVar
  -- masked, so that a turn that was taken always has its thread
  result <- mask_ $ do
    (result, first) <- atomicModifyIORef' ref $ \case
      Idle -> (Going Nothing, (mine, True))
      Going Nothing -> (Going (Just (Run act mine)), (mine, False))
      going@(Going (Just (Run _ next))) -> (going, (next, False))
    when first . void $ forkIOWithUnmask (\unmask -> turns unmask (Run act mine))
    return result
  readMVar result >>= either throwIO return
  where
    turns unmask (Run run result) = do
      try (unmask run) >>= putMVar result
      next <- atomicModifyIORef' ref $ \case
        Going (Just waiting) -> (Going Nothing, Just waiting)
        _ -> (Idle, Nothing)
      mapM_ (turns unmask) next
