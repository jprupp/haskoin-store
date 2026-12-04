-- |
-- Module      : Haskoin.Store.Database.Migrate
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The version of the database, and what the store does with a database of
-- another version: nothing, but say so.
--
-- = Version 25: the blocks in files of the store
--
-- From version 25 the store keeps every block that it imports, and its undo
-- data, in block files of its own, in the format of the full nodes
-- ("Haskoin.Store.BlockFiles", @docs\/block-files.md@), and the database
-- says where each is. A database of an older version has no such places,
-- and its blocks are in no file. Making them would mean writing out every
-- block of the chain again from the transactions that the database keeps,
-- with the coins each spent: a sync of its own, which a new sync from the
-- peers does as well and checks better. So there is no migration: a store
-- of this version refuses an older database, and says to start with an
-- empty one. The migrations of the older versions (from version 18 to 24)
-- went with it.
--
-- The refusal changes nothing in the database: the store opens it with
-- the column families of version 24, and the block files are opened only
-- after the version is known ("Haskoin.Store.Manager"). An older store can
-- still open it.
--
-- = Version 26: the block files of the node
--
-- From version 26 a store on the machine of its node reads the node's
-- block files where they are, and keeps none of its own
-- (@docs\/shared-files.md@). The database says which, under
-- t'BlockModeKey', and its places of blocks are in that folder. A store of
-- version 25 must not open such a database: it would read the places as
-- its own files. So the version moves.
--
-- A database of version 25 is brought to 26 in one batch: every store of
-- version 25 kept its own files, so its mode is
-- 'Haskoin.Store.Database.Types.OwnFilesMode', and nothing else changes.
-- A store of version 25 then refuses it as newer.
module Haskoin.Store.Database.Migrate
  ( upgradeDatabase,
    currentVersion,
    MigrationError (..),
  )
where

import Control.Exception (Exception (..), throwIO)
import Data.Text (Text)
import Data.Word (Word32)
import Database.RocksDB.Query (insertOp, retrieve, writeBatch)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockMode (..), BlockModeKey (..), VersionKey (..))

-- | Version that the store runs on: that of 24 (the layout of the chain
-- alone, merge records, the tokens of Bitcoin Cash), with the places of
-- the blocks in block files, the store's own (25) or its node's (26).
currentVersion :: Word32
currentVersion = 26

-- | Why the store refused a database.
newtype MigrationError
  = -- | the database is of another version than 'currentVersion'
    UnknownVersion Word32
  deriving (Eq, Show)

-- | In words, for whoever reads the last line of a store that did not
-- start.
instance Exception MigrationError where
  displayException (UnknownVersion v)
    | v > currentVersion =
        unwords
          [ "The database is of version",
            show v <> ",",
            "written by a newer haskoin-store: this one runs on version",
            show currentVersion,
            "and cannot read it. Nothing was changed."
          ]
    | otherwise =
        unwords
          [ "The database is of version",
            show v <> ",",
            "from haskoin-store 3.0.0 or older. This haskoin-store keeps the",
            "blocks in block files of its own, and runs on version",
            show currentVersion <> ",",
            "to which an older database cannot be brought: start it with an",
            "empty database folder and an empty folder of block files, and",
            "it syncs the chain again. Nothing was changed."
          ]

-- | Give a new database the current version, accept one of it, and bring
-- one of version 25 to it (see the head of the module). Throws a
-- 'MigrationError', and writes nothing, for a database of any other
-- version. It must run before anything else reads or writes the database,
-- and before the block files are opened. The function given is told what
-- is done.
upgradeDatabase :: (Text -> IO ()) -> DatabaseReader -> IO ()
upgradeDatabase report r =
  retrieve r.db VersionKey >>= \case
    Nothing -> do
      report "A new database, of the current version"
      writeBatch r.db [insertOp VersionKey currentVersion]
    Just v
      | v == currentVersion -> return ()
      | v == 25 -> do
          report "Brought the database from version 25 to 26: its blocks are in block files of its own"
          writeBatch r.db [insertOp BlockModeKey OwnFilesMode, insertOp VersionKey currentVersion]
      | otherwise -> throwIO (UnknownVersion v)
