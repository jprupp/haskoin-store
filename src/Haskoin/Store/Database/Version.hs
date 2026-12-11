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
-- = Why no database is converted yet
--
-- No release converts a database of another version yet, not even one of
-- 2.2.0. The owner's rule (@CLAUDE.md@, "Database migrations"): a release
-- of Store 3 that changes the layout will convert the databases of the
-- earlier releases of Store 3; no database of Store 2, nor of any layout
-- older than that of 3.0.0, is ever converted: it is built again from the
-- node's files.
--
-- = The decision ('versionStep')
--
-- Pure, and tested whole. A store reads the version of the database
-- ('storedVersion') before anything else opens it, and then:
--
-- * __No database, or one of the current version__: it opens it. A new
--   database is given the current version ('checkVersion').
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
-- A conversion, once one exists, is chosen in 'versionStep' before the
-- replacement: convert if a migration exists, else replace if the
-- setting is on, else refuse.
--
-- = Reading the version without opening the database
--
-- A store opens its database with the column families of its own layout
-- ("Haskoin.Store.Database.Reader"). RocksDB refuses to open a database
-- that has families that it is not given, such as the @mempool@ of 2.2.0,
-- and an open adds the families that are missing: the point of no return
-- of an upgrade. So 'storedVersion' asks RocksDB for the names of the
-- families of the database, opens it read-only with all of them, whatever
-- they are, and reads the one key of the default family. Nothing of the
-- data is written.
--
-- The families that have a merge operator in the store's layout
-- ('Haskoin.Store.Database.Reader.layeredFamilyConfig') are opened with
-- it. A read-only open still reads the write-ahead log, into memory, and
-- a store that stops leaves the merge records of its last blocks there,
-- often in several log files, when other families were written to table
-- files since. Without the operator, RocksDB stops at the first merge
-- record, and refuses the database, since a family is ahead of where it
-- stopped (\"SST file is ahead of WALs\"), and the store did not
-- start. RocksDB may still start its own log of what it did
-- (@LOG@) again, and delete the table files that it had dropped from the
-- database before, as at any open.
--
-- 'checkVersion' still runs where the store opens its database
-- ("Haskoin.Store.Manager.Fleet", "Haskoin.Store.Bootstrap"): it gives a
-- new database its version, and refuses any other there too.
--
-- = Version 33
--
-- Version 33 differs from 32 in one record: a balance has seven numbers,
-- not five (56 bytes). The last two, @newest@ and @second@, are the places
-- of the two newest transactions of the address, so that a reader finds
-- the head of its history without a seek. The merge operator of balances
-- is named @haskoin-store-balance-2@ (it keeps the two largest distinct
-- places among its operands), so a store of version 32 cannot open a
-- database of 33, nor the reverse. There is no migration: a database of
-- version 32 is built again.
--
-- = Version 32
--
-- 2.2.0 wrote version 24: the chain alone, merge records, the tokens of
-- Bitcoin Cash. Version 32 keeps those, and differs from it so:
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
-- * The row of a block holds no ids of transactions: they are in chunks
--   under keys of their own (prefix @0x1e@), read a
--   page at a time. Version 31 had them in the row of the block; no
--   release wrote it, and a database of version 31 is built again.
module Haskoin.Store.Database.Version
  ( -- * The version
    currentVersion,
    storedVersion,

    -- * The decision
    VersionStep (..),
    versionStep,
    VersionRefused (..),
    versionRefusal,

    -- * Where the store opens its database
    checkVersion,
  )
where

import Control.Exception (Exception (..), bracket, throwIO)
import Control.Monad (unless)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Serialize (decode, encode)
import Data.Text (Text)
import Data.Word (Word32)
import Database.RocksDB (Config (..), FullMerge, MergeOperator (..), PartialMerge)
import Database.RocksDB.Query (insertOp, retrieve, writeBatch)
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt (..), CSize (..), CUChar (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Array (allocaArray, peekArray, withArray, withArrayLen)
import Foreign.Ptr (FunPtr, Ptr, nullPtr)
import Foreign.Storable (peek, poke)
import Haskoin.Store.Database.Reader (DatabaseReader (..), layeredFamilyConfig)
import Haskoin.Store.Database.Types (VersionKey (..))
import System.Directory (doesFileExist)
import System.FilePath ((</>))

-- | The version that the store runs on: see the head of the module.
currentVersion :: Word32
currentVersion = 33

-- | What a store does with the database that it finds at its start: see
-- the head of the module.
data VersionStep
  = -- | open it: there is none, it has no version yet, or it is of the
    -- current version
    KeepDatabase
  | -- | delete it and build it again from the node's files: it is of this
    -- older version, and the store was told to replace such a database
    ReplaceDatabase !Word32
  | -- | stop, and change nothing: it is of this version, newer, or older
    -- without the setting
    RefuseDatabase !Word32
  deriving (Eq, Show)

-- | The decision, from whether the store was told to replace a database
-- of an older version (@--replace-old-database@) and the version that the
-- database records, if any ('storedVersion'). Pure: see the head of the
-- module.
versionStep :: Bool -> Maybe Word32 -> VersionStep
versionStep replaceOld = \case
  Nothing -> KeepDatabase
  Just v
    | v == currentVersion -> KeepDatabase
    -- a migration from v, once one exists, is chosen here, before the
    -- replacement (CLAUDE.md, "Database migrations")
    | v < currentVersion && replaceOld -> ReplaceDatabase v
    | otherwise -> RefuseDatabase v

-- | A database of another version than 'currentVersion': its version.
newtype VersionRefused = VersionRefused Word32
  deriving (Eq, Show)

-- | In words, for whoever reads the last line of a store that did not
-- start: what to do ('versionRefusal', for a store without
-- @--replace-old-database@).
instance Exception VersionRefused where
  displayException (VersionRefused v) = versionRefusal False v

-- | Why a store refuses a database of this version, and what to do, given
-- whether it runs with @--replace-old-database@: an older database can be
-- replaced with it, and a newer one is never deleted, which the text says
-- when the setting is on.
versionRefusal :: Bool -> Word32 -> String
versionRefusal replaceOld v
  | v < currentVersion =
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
        [ "The database is of version",
          show v <> ",",
          which,
          "than version",
          show currentVersion,
          "that this haskoin-store runs on:"
        ]

-- | The version that the database in this folder records, read without
-- writing anything to its data and whatever its column families: see the
-- head of the module. 'Nothing' when there is no database there (no
-- @CURRENT@ file, which RocksDB writes first) or it records no version. A
-- database that RocksDB cannot open throws, with what RocksDB said.
--
-- Every column family of the database is opened, as RocksDB lists them,
-- though only the default one is read: a read-only open of some of them
-- deletes the table files of the others when it closes, which a test saw
-- with RocksDB 11.1 (@StartSpec@, a database of an older version). Those
-- of the store's layout have its merge operators, which the open needs to
-- read the merge records in the write-ahead log: see the head of the
-- module.
storedVersion :: FilePath -> IO (Maybe Word32)
storedVersion dir = do
  exists <- doesFileExist (dir </> "CURRENT")
  if not exists
    then pure Nothing
    else
      bracket c_options_create c_options_destroy $ \opts ->
        withCString dir $ \path ->
          withFamilies opts path $ \names ->
            withArrayLen names $ \n namesPtr ->
              withFamilyOptions opts names $ \famOpts ->
                withArray famOpts $ \optsPtr ->
                  allocaArray n $ \handles ->
                    bracket
                      (failing "open" (c_open_read_only opts path (fromIntegral n) namesPtr optsPtr handles 0))
                      (\db -> peekArray n handles >>= mapM_ c_family_destroy >> c_close db)
                      readVersion
  where
    -- the names of the column families, as RocksDB lists them
    withFamilies opts path act =
      alloca $ \countPtr ->
        bracket
          (failing "list the column families of" (c_list_families opts path countPtr))
          (\list -> peek countPtr >>= c_list_families_destroy list)
          (\list -> peek countPtr >>= \count -> peekArray (fromIntegral count) list >>= act)
    -- the options of each family: the database's own, with the merge
    -- operator of the family in the store's layout, if it has one
    withFamilyOptions opts names act = go [] names
      where
        go acc [] = act (reverse acc)
        go acc (name : rest) = do
          family <- peekCString name
          case lookup family (layeredFamilyConfig False) >>= (.mergeOperator) of
            Nothing -> go (opts : acc) rest
            Just op ->
              bracket c_options_create c_options_destroy $ \o -> do
                setMergeOperator o op
                go (o : acc) rest
    setMergeOperator o = \case
      UInt64Add -> c_set_uint64add_merge_operator o
      MergeFunctions {mergeName, fullMerge, partialMerge} ->
        withCString mergeName $ \name -> do
          status <- c_set_merge_operator o name fullMerge partialMerge
          unless (status == 0) $
            throwIO (userError (about "set the merge operator " <> mergeName <> " to read the version of"))
    readVersion db =
      bracket c_readoptions_create c_readoptions_destroy $ \ro ->
        unsafeUseAsCStringLen (encode VersionKey) $ \(key, keyLen) ->
          alloca $ \lenPtr -> do
            value <- failing "read the version of" $ c_get db ro key (fromIntegral keyLen) lenPtr
            if value == nullPtr
              then pure Nothing
              else do
                len <- peek lenPtr
                bytes <- B.packCStringLen (value, fromIntegral len)
                c_free value
                either (\e -> throwIO (userError (about "decode the version of" <> ": " <> e))) (pure . Just) $
                  decode bytes
    about what = "RocksDB could not " <> what <> " the database in " <> dir
    -- a call that reports an error through its last argument
    failing :: String -> (Ptr CString -> IO a) -> IO a
    failing what call =
      alloca $ \errPtr -> do
        poke errPtr nullPtr
        r <- call errPtr
        err <- peek errPtr
        unless (err == nullPtr) $ do
          msg <- peekCString err
          c_free err
          throwIO (userError (about what <> ": " <> msg))
        pure r

-- | Give a new database the current version, accept one of it, and throw
-- t'VersionRefused', writing nothing, for any other. It must run before
-- anything else reads or writes the database, and before its block files
-- are opened. The function given is told of a new database. The start of
-- the program has decided before ('versionStep'), so a refusal here is for
-- a store that opens a database by another path, such as a test.
checkVersion :: (Text -> IO ()) -> DatabaseReader -> IO ()
checkVersion report r =
  retrieve r.db VersionKey >>= \case
    Nothing -> do
      report "A new database, of the current version"
      writeBatch r.db [insertOp VersionKey currentVersion]
    Just v
      | v == currentVersion -> return ()
      | otherwise -> throwIO (VersionRefused v)

-- The few calls of RocksDB's C API that 'storedVersion' needs, which the
-- binding (rocksdb-haskell-jprupp) does not offer: it opens a database
-- read-write only. They are in every RocksDB that the store builds with.

data RocksOptions

data RocksDb

data RocksReadOptions

data RocksFamily

foreign import ccall unsafe "rocksdb/c.h rocksdb_options_create"
  c_options_create :: IO (Ptr RocksOptions)

foreign import ccall unsafe "rocksdb/c.h rocksdb_options_destroy"
  c_options_destroy :: Ptr RocksOptions -> IO ()

foreign import ccall unsafe "rocksdb/c.h rocksdb_options_set_uint64add_merge_operator"
  c_set_uint64add_merge_operator :: Ptr RocksOptions -> IO ()

-- the binding's own, in its C files, with which it sets the merge
-- operators that the store gives it ('Database.RocksDB.mergeOperator')
foreign import ccall unsafe "rocksdb_haskell_options_set_merge_operator"
  c_set_merge_operator :: Ptr RocksOptions -> CString -> FunPtr FullMerge -> FunPtr PartialMerge -> IO CInt

foreign import ccall safe "rocksdb/c.h rocksdb_list_column_families"
  c_list_families :: Ptr RocksOptions -> CString -> Ptr CSize -> Ptr CString -> IO (Ptr CString)

foreign import ccall unsafe "rocksdb/c.h rocksdb_list_column_families_destroy"
  c_list_families_destroy :: Ptr CString -> CSize -> IO ()

foreign import ccall safe "rocksdb/c.h rocksdb_open_for_read_only_column_families"
  c_open_read_only ::
    Ptr RocksOptions ->
    CString ->
    CInt ->
    Ptr CString ->
    Ptr (Ptr RocksOptions) ->
    Ptr (Ptr RocksFamily) ->
    CUChar ->
    Ptr CString ->
    IO (Ptr RocksDb)

foreign import ccall unsafe "rocksdb/c.h rocksdb_column_family_handle_destroy"
  c_family_destroy :: Ptr RocksFamily -> IO ()

foreign import ccall safe "rocksdb/c.h rocksdb_close"
  c_close :: Ptr RocksDb -> IO ()

foreign import ccall unsafe "rocksdb/c.h rocksdb_readoptions_create"
  c_readoptions_create :: IO (Ptr RocksReadOptions)

foreign import ccall unsafe "rocksdb/c.h rocksdb_readoptions_destroy"
  c_readoptions_destroy :: Ptr RocksReadOptions -> IO ()

foreign import ccall safe "rocksdb/c.h rocksdb_get"
  c_get :: Ptr RocksDb -> Ptr RocksReadOptions -> CString -> CSize -> Ptr CSize -> Ptr CString -> IO CString

foreign import ccall unsafe "rocksdb/c.h rocksdb_free"
  c_free :: Ptr a -> IO ()
