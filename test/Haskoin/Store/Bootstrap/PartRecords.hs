-- | The records of the parts of a run, for the tests of what makes them.
module Haskoin.Store.Bootstrap.PartRecords (partRecords) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Sediment.Build (RunPart (..))
import Sediment.RunRecord (runRecordAt)

-- | The keys and the values of some parts, whose keys have this size, in
-- their order.
partRecords :: Int -> [RunPart] -> IO [(ByteString, ByteString)]
partRecords keySize parts = do
  given <- newIORef []
  -- a copy: the memory of a string is used again when the action returns
  mapM_ (\part -> part.records (\bytes -> let !own = B.copy bytes in modifyIORef' given (own :))) parts
  concatMap split . reverse <$> readIORef given
  where
    split bytes = go 0
      where
        go at
          | at >= B.length bytes = []
          | otherwise =
              runRecordAt keySize bytes at (error "a string ends inside a record") $
                \key value size -> (key, value) : go (at + size)
