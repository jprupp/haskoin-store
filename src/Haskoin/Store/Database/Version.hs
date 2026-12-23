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
-- The first line of the manifest names the version of its format, which is
-- sediment's, not the store's. A manifest of an older format than this
-- release reads ('manifestFormat') is that of an older database: an earlier
-- release wrote it. The store does not read the tag of such a manifest. One
-- of a newer format was written by a later release, and is refused
-- ('folderRefusal').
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
    manifestFormat,
    FoundVersion (..),
    storedVersion,
    folderRefusal,

    -- * The data
    settledData,

    -- * The decision
    VersionStep (..),
    versionStep,
    versionRefusal,
    describeFound,
  )
where

import Control.Exception (displayException, throwIO)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Maybe (isJust)
import Data.Word (Word32)
import Haskoin.Store.Database.Folder (FolderFailure (..))
import Haskoin.Store.Database.Schema (storeVersion, versionTag)
import Sediment (FoldFailure (..), OpenFailure (..))
import Sediment.Manifest qualified as Lines
import Sediment.Manifest.Typed (Manifest (..), decodeManifest)
import Sediment.Names (manifestName)
import System.Directory (doesDirectoryExist, doesFileExist, doesPathExist, listDirectory)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | The version of the format of the manifests that this release writes and
-- reads: that of the pinned sediment, which does not export it. A test holds
-- the number to the manifest that sediment writes.
manifestFormat :: Int
manifestFormat = 3

-- | What a store finds in the folder of its database.
data FoundVersion
  = -- | a RocksDB database, of an earlier release
    RocksDatabase
  | -- | a sediment folder of an earlier release, whose manifest is of this
    -- format, older than 'manifestFormat'
    OlderFormat !Int
  | -- | a sediment folder of this version
    FolderVersion !Word32
  | -- | files that this store did not write: the folder is not empty, and
    -- has no manifest and none of RocksDB's files
    UnknownFolder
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
  OlderFormat _ -> True
  UnknownFolder -> True
  FolderVersion v -> v < storeVersion

-- | A database, in the words of the log: of which version it is.
describeFound :: FoundVersion -> String
describeFound = \case
  RocksDatabase -> "a RocksDB database, of an earlier release"
  OlderFormat v -> "of an earlier release, with a manifest of format " <> show v
  FolderVersion v -> "of version " <> show v
  UnknownFolder -> "a folder of files that this store does not know, with no manifest"

-- | Why a store refuses a database of this version, and what to do, given
-- whether it runs with @--replace-old-database@: an older database can be
-- replaced with it, and a newer one is never deleted, which the text says
-- when the setting is on.
versionRefusal :: Bool -> FoundVersion -> String
versionRefusal _ UnknownFolder =
  unwords
    [ "The database folder holds files that this haskoin-store did not write, and no manifest.",
      "Nothing was changed.",
      "Look at what is there: if it is wanted, point the store at a new data directory (--dir);",
      "if it is not, remove the database folder, or start the store with --replace-old-database",
      "(REPLACE_OLD_DATABASE=true), which deletes the folder"
        <> " and builds the database again from the node's files (a full resync)."
    ]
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
-- yet, which records none. A manifest that cannot be read or is of a newer
-- format, or a version that is not a number, is thrown as a
-- t'FolderFailure'.
storedVersion :: FilePath -> IO (Maybe FoundVersion)
storedVersion dir =
  storedManifest dir >>= \case
    Just (Left (Lines.OtherVersion v)) | v < manifestFormat -> pure (Just (OlderFormat v))
    Just (Left failure) -> unreadable dir failure
    Just (Right manifest) -> case lookup versionTag manifest.tags of
      Nothing -> pure Nothing
      Just text -> case readMaybe (B8.unpack text) of
        Just v -> pure (Just (FolderVersion v))
        Nothing -> throwIO (OtherStoreVersion dir text)
    Nothing -> do
      rocks <- doesFileExist (dir </> "CURRENT")
      if rocks
        then pure (Just RocksDatabase)
        else do
          foreign' <- holdsUnknown dir
          pure (if foreign' then Just UnknownFolder else Nothing)

-- | Whether a path that is not a database holds something: a file, or a
-- folder with an entry. Only the names of the entries are asked.
holdsUnknown :: FilePath -> IO Bool
holdsUnknown dir =
  doesDirectoryExist dir >>= \case
    True -> not . null <$> listDirectory dir
    False -> doesPathExist dir

-- | Whether the folder of a database has data on the drive: its manifest
-- names a settled step. A folder that no fold has written a block to yet has
-- none: what its layer held went with the process.
settledData :: FilePath -> IO Bool
settledData dir =
  storedManifest dir >>= \case
    Nothing -> pure False
    Just (Left failure) -> unreadable dir failure
    Just (Right manifest) -> pure (isJust manifest.step)

-- | The manifest of a folder, if it has one, or why it cannot be read.
storedManifest :: FilePath -> IO (Maybe (Either Lines.LinesFailure Manifest))
storedManifest dir = do
  there <- doesFileExist path
  if there then Just . decodeManifest <$> B.readFile path else pure Nothing
  where
    path = dir </> manifestName

-- | Throw that the manifest of a folder cannot be read, as the opening of
-- the folder says it.
unreadable :: FilePath -> Lines.LinesFailure -> IO a
unreadable dir =
  throwIO . FolderNotOpened dir . \case
    Lines.OtherVersion v -> OtherVersion v
    Lines.Malformed e -> BadManifest e

-- | What to tell the operator when the folder cannot be opened by this
-- store, now or at any later start, unless the operator changes
-- something: the manifest is of another format or unreadable, the folder
-- is of another version, schema or count of steps, or it holds the files
-- of a table and no manifest, or its tag of moved blocks does not decode.
-- 'Nothing' for what can pass by itself, or is
-- not about the folder's contents: the lock is held, the lock file or the
-- folder cannot be made (permissions, the drive), files that the manifest
-- names cannot be read, or the schema of the program is itself wrong.
folderRefusal :: FolderFailure -> Maybe String
folderRefusal = \case
  FolderNotOpened dir failure -> case failure of
    LockHeld _ -> Nothing
    LockFailed _ _ -> Nothing
    BadSchema _ -> Nothing
    BadFiles _ -> Nothing
    NoManifest names ->
      Just . refuse dir $
        "it has no manifest, and it holds files of tables ("
          <> unwords (take 5 names)
          <> (if length names > 5 then ", ..." else "")
          <> "):"
          <> " a database that lost its manifest, or one that was being made when its process was killed."
    OtherVersion v
      | v < manifestFormat -> Just (versionRefusal False (OlderFormat v))
      | otherwise ->
          Just . refuse dir $
            "its manifest is of the format " <> show v <> ", which this release cannot read: a later release wrote it."
    BadManifest why ->
      Just . refuse dir $ "its manifest cannot be read (" <> why <> ")."
    OtherKeep kept wanted ->
      Just . refuse dir $
        "it keeps " <> show kept <> " steps to take back, and this store was told to keep " <> show wanted <> "."
    OtherSchema why ->
      Just . refuse dir $ "its tables are not those of this release: " <> why <> "."
  e@(OtherStoreVersion _ _) -> Just (displayException e <> " " <> action)
  e@(BrokenMended _) -> Just (displayException e <> " Nothing was changed. " <> action)
  BrokenBlocks _ -> Nothing
  e@(FoldFailed (FileDamaged _)) ->
    Just . unwords $
      [ displayException e <> ".",
        "Nothing was changed. The database must be built again:",
        "check the drive and the memory of this computer, delete the database folder, and start the store.",
        "haskoin-store --check-database lists every damaged file."
      ]
  FoldFailed (FoldFailure _) -> Nothing
  where
    refuse dir what =
      unwords ["The database in", dir, "cannot be opened by this haskoin-store:", what, "Nothing was changed.", action]
    action =
      unwords
        [ "Run the release that wrote it, or restore the database from a backup,",
          "or remove the database folder or point the store at a new data directory (--dir)",
          "and let the store build it again."
        ]
