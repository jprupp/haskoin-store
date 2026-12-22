{-# LANGUAGE MagicHash #-}
{-# LANGUAGE UnboxedTuples #-}

-- | A count that many threads add to at once: one word in memory, added to
-- with the processor's atomic add. An 'Data.IORef.IORef' added to with
-- 'Data.IORef.atomicModifyIORef'' holds, for a moment, a thunk of the new
-- count, which another thread that adds or reads then waits on; when
-- many threads add on every transaction they read, those waits, not the
-- adds, cost the most.
module Haskoin.Store.Counter
  ( Counter,
    newCounter,
    addCounter,
    readCounter,
  )
where

import Data.Word (Word64)
import GHC.Exts
  ( MutableByteArray#,
    RealWorld,
    atomicReadIntArray#,
    fetchAddIntArray#,
    int2Word#,
    newByteArray#,
    word2Int#,
    word64ToWord#,
    wordToWord64#,
    writeIntArray#,
  )
import GHC.IO (IO (..))
import GHC.Word (Word64 (..))

-- | A count, from zero.
data Counter = Counter (MutableByteArray# RealWorld)

-- | A count of zero.
newCounter :: IO Counter
newCounter = IO $ \s -> case newByteArray# 8# s of
  (# s1, a #) -> case writeIntArray# a 0# 0# s1 of
    s2 -> (# s2, Counter a #)

-- | Add to a count.
addCounter :: Counter -> Word64 -> IO ()
addCounter (Counter a) (W64# n) = IO $ \s -> case fetchAddIntArray# a 0# (word2Int# (word64ToWord# n)) s of
  (# s1, _ #) -> (# s1, () #)

-- | What a count is now.
readCounter :: Counter -> IO Word64
readCounter (Counter a) = IO $ \s -> case atomicReadIntArray# a 0# s of
  (# s1, w #) -> (# s1, W64# (wordToWord64# (int2Word# w)) #)
