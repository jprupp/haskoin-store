-- |
-- Module      : Haskoin.Store.Heap
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The memory that the start of the store leaves behind.
--
-- The start reads and checks far more than the store holds afterwards. GHC
-- finds that garbage at its next major collection, which comes when the
-- heap has grown by its factor: on a quiet store, not for a long time.
module Haskoin.Store.Heap
  ( settleHeap,
  )
where

import Control.Monad (replicateM_)
import System.Mem (performMajorGC)

-- | Collect the garbage of the start and give its memory back to the
-- system. The first collection frees it; GHC then keeps room for the heap
-- to grow in, and gives up a part of that at each major collection that a
-- full heap did not force: half of it with @+RTS -Fd1@, which the
-- executable of the store turns on. Hence three.
--
-- Each collection stops every thread, one that answers a request too, for
-- as long as it takes to copy what is live. The other threads run between
-- them.
settleHeap :: IO ()
settleHeap = replicateM_ 3 performMajorGC
