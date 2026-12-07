-- |
-- Module      : Haskoin.Store.Database.Version
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The version of the database, and the refusal of any other.
--
-- = Why no database is converted
--
-- This store converts no database of another version, not even one of
-- 2.2.0. Its data model is going to change a lot, and a
-- new store is made by a sync from its node. A conversion would be code
-- that runs once, on the one database of each user, tested on databases
-- made for its test, for a saving of that sync; and each change of the layout
-- would need one more. So a store gives a new database the current
-- version, accepts one of that version, and refuses every other, older or
-- newer, with what to do: remove the database, or point the store at a
-- new folder, and make it again.
--
-- The refusal changes nothing in the database, and comes before anything
-- else reads it or opens its block files ("Haskoin.Store.Manager.Fleet",
-- "Haskoin.Store.Bootstrap"). A store of the version that wrote it can
-- still open it.
--
-- = Version 31
--
-- 2.2.0 wrote version 24: the chain alone, merge records, the tokens of
-- Bitcoin Cash. Version 31 keeps those, and differs from it so:
--
-- * It records the places of the blocks in the node's block files
--   (the key t'Haskoin.Store.Database.Types.BlockModeKey', @docs\/shared-files.md@).
-- * It has no column family for the mempool, and an empty one under a
--   new name that keeps older stores out
--   ('Haskoin.Store.Database.Reader.mergeGuardFamily').
-- * It keeps no record of the mempool: the node keeps its mempool, and
--   the pool in Redis mirrors it.
-- * It keeps no transaction: the record of one says where it is in the
--   chain, and its body is read in the node's files
--   ("Haskoin.Store.Database.Bodies").
-- * It keeps no copy of the newest blocks: a block is taken back from the
--   node's files alone, at any depth ("Haskoin.Store.Follow").
module Haskoin.Store.Database.Version
  ( checkVersion,
    currentVersion,
    VersionRefused (..),
  )
where

import Control.Exception (Exception (..), throwIO)
import Data.Text (Text)
import Data.Word (Word32)
import Database.RocksDB.Query (insertOp, retrieve, writeBatch)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (VersionKey (..))

-- | The version that the store runs on: see the head of the module.
currentVersion :: Word32
currentVersion = 31

-- | A database of another version than 'currentVersion': its version.
newtype VersionRefused = VersionRefused Word32
  deriving (Eq, Show)

-- | In words, for whoever reads the last line of a store that did not
-- start: what to do.
instance Exception VersionRefused where
  displayException (VersionRefused v) =
    unwords
      [ "The database is of version",
        show v <> ",",
        "and this haskoin-store runs on version",
        show currentVersion,
        "and converts no database of another version. Nothing was changed.",
        "Remove the database folder, or point the store at a new data directory (--dir),",
        "and let the store sync again."
      ]

-- | Give a new database the current version, accept one of it, and throw
-- t'VersionRefused', writing nothing, for any other. It must run before
-- anything else reads or writes the database, and before its block files
-- are opened. The function given is told of a new database.
checkVersion :: (Text -> IO ()) -> DatabaseReader -> IO ()
checkVersion report r =
  retrieve r.db VersionKey >>= \case
    Nothing -> do
      report "A new database, of the current version"
      writeBatch r.db [insertOp VersionKey currentVersion]
    Just v
      | v == currentVersion -> return ()
      | otherwise -> throwIO (VersionRefused v)
