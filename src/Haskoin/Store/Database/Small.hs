{-# OPTIONS_GHC -Wno-redundant-constraints #-}

-- | Reads of the database with keys serialised cheaply
-- ("Haskoin.Store.Codec", whose functions this module gives again).
--
-- The warning of redundant constraints is off for 'retrieve' and
-- 'retrieveCF': their @KeyValue@ has no methods, and is there so that a
-- key is read only as the type of value that belongs to it.
module Haskoin.Store.Database.Small
  ( encodeSmall,
    runPutSmall,
    decodeSmall,
    runGetSmall,
    retrieve,
    retrieveCF,
  )
where

import Data.ByteString (ByteString)
import Data.Persist (Persist)
import Database.RocksDB (ColumnFamily, DB, get, getCF)
import Database.RocksDB.Query (KeyValue)
import Haskoin.Store.Codec (decodeSmall, encodeSmall, runGetSmall, runPutSmall)

-- | The value of a key outside the column families, if the database has
-- it: what 'Database.RocksDB.Query.retrieve' does, with the key
-- serialised cheaply ('encodeSmall'). A value that does not decode is an
-- error: the database contradicts itself.
retrieve :: (KeyValue key value, Persist key, Persist value) => DB -> key -> IO (Maybe value)
retrieve db key = get db (encodeSmall key) >>= mapM decoded

-- | The value of a key of a column family, as 'retrieve' reads it.
retrieveCF :: (KeyValue key value, Persist key, Persist value) => DB -> ColumnFamily -> key -> IO (Maybe value)
retrieveCF db cf key = getCF db cf (encodeSmall key) >>= mapM decoded

-- | A value from its bytes in the database.
decoded :: (Persist value) => ByteString -> IO value
decoded = either error return . decodeSmall
