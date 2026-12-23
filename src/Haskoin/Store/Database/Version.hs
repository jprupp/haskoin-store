-- |
-- Module      : Haskoin.Store.Database.Version
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The version of the database: what a store does with the database that
-- it finds at its start, by the version that the database records.
--
-- = Where the version is
--
-- The database is a sediment folder ("Haskoin.Store.Database.Folder"), and
-- its manifest, a small text file, holds the version as the tag
-- @store-version@. It is read without opening the folder: nothing is
-- locked, and nothing is written ('storedVersion', 'settledData').
--
-- Earlier releases kept a RocksDB database, whose folder
-- has a file @CURRENT@ and no manifest. The store does not read the version
-- of such a database: whatever it is, it is older.
--
-- = The decision ('versionStep')
--
-- Pure, and tested whole. A store reads the version of the database before
-- anything else opens it, and then:
--
-- * __No database, or one of the current version__: it opens it. A new
--   database is given the current version, by its first fold.
-- * __An older version, and @--replace-old-database@__: the store deletes
--   the database and builds it again from the node's files, as on a first
--   start ("Haskoin.Store.Prepare"). This is for a store that is updated
--   unattended, such as the one of the Podman pod: without it, an update
--   that changes the layout would leave a store that restarts for ever.
-- * __Any other version__: the store stops and changes nothing, with what
--   to do. A database of a newer version than the store's is always
--   refused, with the setting too: a newer release wrote it, and an older
--   one never deletes it.
--
-- No database of another version is converted: it is built again from the
-- node's files.
--
-- The folder is asked its version once more where it is opened
-- ('Haskoin.Store.Database.Folder.withFolder'), which refuses another.
module Haskoin.Store.Database.Version
  ( -- * The version
    storeVersion,
    FoundVersion (..),
    storedVersion,

    -- * The data
    settledData,

    -- * The decision
    VersionStep (..),
    versionStep,
    versionRefusal,
    describeFound,
  )
where

import Control.Exception (throwIO)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Maybe (isJust)
import Data.Word (Word32)
import Haskoin.Store.Database.Folder (FolderFailure (..))
import Haskoin.Store.Database.Schema (storeVersion, versionTag)
import Sediment (OpenFailure (..))
import Sediment.Manifest qualified as Lines
import Sediment.Manifest.Typed (Manifest (..), decodeManifest)
import Sediment.Names (manifestName)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | What a store finds in the folder of its database.
data FoundVersion
  = -- | a RocksDB database, of an earlier release
    RocksDatabase
  | -- | a sediment folder of this version
    FolderVersion !Word32
  deriving (Eq, Show)

-- | What a store does with the database that it finds at its start: see
-- the head of the module.
data VersionStep
  = -- | open it: there is none, it has no version yet, or it is of the
    -- current version
    KeepDatabase
  | -- | delete it and build it again from the node's files: it is of an
    -- older version, and the store was told to replace such a database
    ReplaceDatabase !FoundVersion
  | -- | stop, and change nothing: it is newer, or older without the
    -- setting
    RefuseDatabase !FoundVersion
  deriving (Eq, Show)

-- | The decision, from whether the store was told to replace a database
-- of an older version (@--replace-old-database@) and the version of the
-- database, if any ('storedVersion'). Pure: see the head of the module.
versionStep :: Bool -> Maybe FoundVersion -> VersionStep
versionStep replaceOld = \case
  Nothing -> KeepDatabase
  Just found
    | found == FolderVersion storeVersion -> KeepDatabase
    | older found && replaceOld -> ReplaceDatabase found
    | otherwise -> RefuseDatabase found

-- | Whether a database is of an older version than the store's.
older :: FoundVersion -> Bool
older = \case
  RocksDatabase -> True
  FolderVersion v -> v < storeVersion

-- | A database, in the words of the log: of which version it is.
describeFound :: FoundVersion -> String
describeFound = \case
  RocksDatabase -> "a RocksDB database, of an earlier release"
  FolderVersion v -> "of version " <> show v

-- | Why a store refuses a database of this version, and what to do, given
-- whether it runs with @--replace-old-database@: an older database can be
-- replaced with it, and a newer one is never deleted, which the text says
-- when the setting is on.
versionRefusal :: Bool -> FoundVersion -> String
versionRefusal replaceOld v
  | older v =
      unwords
        [ found "older",
          "and no migration converts it. Nothing was changed.",
          "Start the store with --replace-old-database (REPLACE_OLD_DATABASE=true) to delete it and build it",
          "again from the node's files (a full resync), which takes as long as a first start;",
          "or remove the database folder, or point the store at a new data directory (--dir)."
        ]
  | otherwise =
      unwords $
        [ found "newer",
          "a later release of haskoin-store wrote it. Nothing was changed.",
          "Run that release, or remove the database folder, or point the store at a new data directory",
          "(--dir), and let the store build it again."
        ]
          <> [ unwords
                 [ "--replace-old-database deletes only a database of an older version,",
                   "never one that a newer release wrote."
                 ]
             | replaceOld
             ]
  where
    found which =
      unwords
        [ "The database is",
          describeFound v <> ",",
          which,
          "than version",
          show storeVersion,
          "that this haskoin-store runs on:"
        ]

-- | The version of the database in this folder. 'Nothing' when there is no
-- database there, or it is a folder that no fold has written a block to
-- yet, which records none. A manifest that cannot be read, or a version
-- that is not a number, is thrown as a t'FolderFailure'.
storedVersion :: FilePath -> IO (Maybe FoundVersion)
storedVersion dir =
  storedManifest dir >>= \case
    Just manifest -> case lookup versionTag manifest.tags of
      Nothing -> pure Nothing
      Just text -> case readMaybe (B8.unpack text) of
        Just v -> pure (Just (FolderVersion v))
        Nothing -> throwIO (OtherStoreVersion dir text)
    Nothing -> do
      rocks <- doesFileExist (dir </> "CURRENT")
      pure (if rocks then Just RocksDatabase else Nothing)

-- | Whether the folder of a database has data on the drive: its manifest
-- names a settled step. A folder that no fold has written a block to yet has
-- none: what its layer held went with the process.
settledData :: FilePath -> IO Bool
settledData dir = maybe False (isJust . (.step)) <$> storedManifest dir

-- | The manifest of a folder, if it has one.
storedManifest :: FilePath -> IO (Maybe Manifest)
storedManifest dir = do
  there <- doesFileExist path
  if not there
    then pure Nothing
    else
      decodeManifest <$> B.readFile path >>= \case
        Right manifest -> pure (Just manifest)
        Left (Lines.OtherVersion v) -> refused (OtherVersion v)
        Left (Lines.Malformed e) -> refused (BadManifest e)
  where
    path = dir </> manifestName
    refused = throwIO . FolderNotOpened dir
