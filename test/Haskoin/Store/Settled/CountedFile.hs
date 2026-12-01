{-# LANGUAGE OverloadedRecordDot #-}

-- | A file that notes each read, for the tests that say how many reads of
-- the disk a lookup costs, and which bytes it asks for.
module Haskoin.Store.Settled.CountedFile
  ( countedFile,
    countedReads,
  )
where

import Data.ByteString (ByteString)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Haskoin.Validation.NodeFiles (File (..), bytesFile)

-- | A file with these bytes, and the action that gives its reads so far,
-- in their order: the offset and the count of bytes that each asked for.
countedFile :: ByteString -> IO (File IO, IO [(Int, Int)])
countedFile = countedReads . bytesFile

-- | A file that reads another, and the action that gives its reads so
-- far, in their order, as 'countedFile' gives them. Reads from several
-- threads at once are all noted.
countedReads :: File IO -> IO (File IO, IO [(Int, Int)])
countedReads plain = do
  asked <- newIORef []
  let counted = File {size = plain.size, range = \offset count -> atomicModifyIORef' asked (\earlier -> ((offset, count) : earlier, ())) >> plain.range offset count}
  pure (counted, reverse <$> readIORef asked)
