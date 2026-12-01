{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Database.Migrate
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Migration of a database of version 20 to the layout that holds the chain
-- alone, version 21 and after: the column families of the chain are left
-- with nothing from the mempool. The mempool is the pool that the fleet
-- shares in Redis (@docs\/one-fleet.md@), so the transactions are dropped:
-- the pool hears of them again from peers.
--
-- The store runs it when it opens a database ('upgradeDatabase'). It is
-- what makes the change of layout possible without syncing the chain again.
--
-- = What it does
--
-- In version 20 a mempool transaction is written into the indices of the
-- chain: its body, the entries of its addresses, its outputs as unspent, the
-- outputs it spends as spent, with itself as their spender in the bodies of
-- the transactions that created them, and all of it in the balances. The
-- migration takes each mempool transaction out of those indices, exactly as
-- deleting it does in version 20. When it is done, the chain's column
-- families hold what they would hold if the mempool had been wiped. The
-- list of the mempool, in its own column family, is read and left there:
-- nothing reads it afterwards.
--
-- It reads and writes only what the mempool touches, so it takes a time in
-- proportion to the mempool, not to the chain: about what wiping the
-- mempool takes in version 20.
--
-- = Why its own rules
--
-- Taking a transaction out of the indices of version 20 is what the rules
-- of version 20 did when they deleted one. Those rules are gone, and a
-- migration has to go on reading version 20 as it was, so it carries the
-- few rules it needs.
--
-- = Safe to interrupt
--
-- A mempool can hold hundreds of thousands of transactions, too many for one
-- write, so the migration works in batches. Each batch is one atomic write
-- that takes out whole transactions, descendants before the transactions
-- they spend. After any batch the database is a valid mix: the transactions
-- already taken out are gone, and the others are still in the chain's
-- indices, as a database of version 20 with a smaller mempool. The
-- migration can stop there and carry on later.
--
-- The first write sets the new version and a marker, t'MigrationKey', so
-- that a store of version 20 refuses the database from then on and a store
-- that knows the new layout carries the migration on. The last write
-- removes the marker. Before the first write everything is read once, so
-- that a database that the migration cannot handle is refused untouched.
--
-- = Version 22: records of transactions that are written once
--
-- Version 21 still had two things in the record of a confirmed
-- transaction that were not settled by the block that confirmed it:
--
-- * __its time__, which was the time at which the store first saw it in
--   its mempool, if it had, and so another on each store;
--
-- * __the spenders of its outputs__, which were written into the record
--   as later blocks spent them, and taken out when such a block was
--   reverted: the same on every store, but a record that was read and
--   written whole again for each of its outputs, for as long as it had
--   one unspent.
--
-- From version 22 a confirmed transaction has the time of its block, the
-- spenders of its outputs are under keys of their own
-- as t'Haskoin.Store.Database.Types.SpenderKey' says, and its record is written
-- when a block confirms it and deleted if that block is reverted, and
-- nothing else ('Haskoin.Store.Logic.importBlock').
-- 'migrateRecords' brings the records that are there already to that: it
-- gives each the time of its block, and moves its spenders to their keys.
-- It reads every transaction, and writes nearly every one, since most
-- have an output that was spent, so it takes a time in proportion to the
-- chain: 'upgradeDatabase' says how far it is as it goes. Each write does
-- whole transactions, the keys with the record that they come out of, and
-- running it again skips what is done, so it can be interrupted and
-- started over.
--
-- = Version 23: merge records for balances and spenders
--
-- From version 23 the import of a block does not read the balances of its
-- addresses or the groups of spenders of the outputs that it spends: it
-- writes how they change, as merge records, which RocksDB combines with
-- the values when they are read ("Haskoin.Store.Database.Merge"). What a
-- database of version 22 holds is what version 23 reads, so there is
-- nothing to migrate: 'upgradeDatabase' writes the version.
--
-- It cannot go back. A store that does not know the merge operators could
-- not read the merge records, and RocksDB would drop those of its
-- write-ahead log when it opened the database for such a store. So a
-- database that this version has opened has a column family that older
-- versions do not know of, and RocksDB refuses to open it for them
-- ('Haskoin.Store.Database.Reader.layeredFamilyConfig').
module Haskoin.Store.Database.Migrate
  ( upgradeDatabase,
    currentVersion,
    migrateRecords,
    layeredVersion,
    recordsVersion,
    mergesVersion,
    Migration (..),
    MigrationError (..),
    MigrationOptions (..),
    defaultMigrationOptions,
    migrateLayered,
    migrateLayeredWith,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (forM_, unless, when)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (isJust, isNothing, mapMaybe)
import Data.Serialize (decode, encode)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Database.RocksDB
  ( BatchOp,
    IterConfig (..),
    getCF,
    iterEntry,
    iterFirst,
    iterGetError,
    iterNext,
    withIterConfig,
  )
import Database.RocksDB qualified as RocksDB
import Database.RocksDB.Query
  ( deleteOp,
    deleteOpCF,
    insertOp,
    insertOpCF,
    matchingAsListCF,
    retrieve,
    retrieveCF,
    writeBatch,
  )
import Haskoin
  ( Address,
    BlockHeader (..),
    Chain (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    eitherToMaybe,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.Common (nub')
import Haskoin.Store.Data
  ( BlockData (..),
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    TxRef (..),
    UnixTime,
    confirmed,
  )
import Haskoin.Store.Database.Migrate.Tokens (migrateTokens, tokenActivation)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    addrOutCF,
    addrTxCF,
    balanceCF,
    mempoolCF,
    spenderCF,
    txCF,
    unspentCF,
  )
import Haskoin.Store.Database.Types
  ( AddrOutKey (..),
    AddrTxKey (..),
    BalKey (..),
    BalVal (..),
    MemTxKey (..),
    MigrationKey (..),
    OutVal (..),
    SpenderKey (..),
    SpenderVal (..),
    TxKey (..),
    UnspentKey (..),
    UnspentVal (..),
    VersionKey (..),
    spenderGroup,
  )

-- | Version of the layered layout as it was first written, with the time
-- at which a store first saw a transaction kept in the chain.
layeredVersion :: Word32
layeredVersion = 21

-- | Version of the layered layout with the time of its block for every
-- confirmed transaction, and the spenders of its outputs under keys of
-- their own: what 'migrateRecords' brings a database of 'layeredVersion'
-- to.
recordsVersion :: Word32
recordsVersion = 22

-- | Version of 'recordsVersion' in which the import of a block writes merge
-- records for balances and spenders ("Haskoin.Store.Database.Merge").
mergesVersion :: Word32
mergesVersion = 23

-- | Version that the store runs on: that of 'mergesVersion', with the
-- outputs that hold tokens of Bitcoin Cash under their addresses, and the
-- token balances and categories indexed (@docs\/cashtokens.md@).
currentVersion :: Word32
currentVersion = 24

-- | Version that the migration starts from.
mixedVersion :: Word32
mixedVersion = 20

-- | What a migration did.
data Migration = Migration
  { -- | mempool transactions taken out of the chain's indices by this run
    moved :: !Int,
    -- | writes to the database that took them out
    batches :: !Int,
    -- | mempool transactions checked at the end, taken out by this run or
    -- by an earlier one that was interrupted
    checked :: !Int,
    -- | records of confirmed transactions that this run wrote again, with
    -- the time of their block and without the spenders of their outputs
    rewritten :: !Int
  }
  deriving (Eq, Show)

-- | Why a migration refused a database, or stopped.
data MigrationError
  = -- | the database is of a version that this migration does not start
    -- from, or has none
    UnknownVersion !(Maybe Word32)
  | -- | the database is not as its version says it should be; nothing was
    -- written for the transaction that showed it
    Inconsistent !Text
  deriving (Eq, Show)

-- | In words, for whoever reads the last line of a store that did not
-- start: a version above 'currentVersion' is that of a newer store.
instance Exception MigrationError where
  displayException = \case
    UnknownVersion (Just v)
      | v > currentVersion ->
          unwords
            [ "The database is of version",
              show v <> ",",
              "written by a newer haskoin-store: this one runs on version",
              show currentVersion,
              "and cannot read it. Nothing was changed."
            ]
      | otherwise ->
          unwords
            [ "The database is of version",
              show v <> ",",
              "which this haskoin-store cannot bring to version",
              show currentVersion <> ".",
              "Nothing was changed."
            ]
    UnknownVersion Nothing -> "The database has no version where one was expected. Nothing was changed."
    Inconsistent what -> "The database is not as its version says: " <> cs what

-- | How to run a migration.
data MigrationOptions = MigrationOptions
  { -- | mempool transactions to take out in each write
    chunk :: !Int,
    -- | called after each write with the number of transactions taken out
    -- so far; the tests interrupt the migration from here
    afterBatch :: Int -> IO (),
    -- | where to say what is going on
    report :: Text -> IO ()
  }

-- | A thousand transactions in each write, the size of the batches that
-- wipe the mempool in version 20, and nothing said.
defaultMigrationOptions :: MigrationOptions
defaultMigrationOptions =
  MigrationOptions
    { chunk = 1000,
      afterBatch = \_ -> return (),
      report = \_ -> return ()
    }

-- | Bring a database opened with
-- 'Haskoin.Store.Database.Reader.withLayeredReader' to the layout that the
-- store runs on, whatever it was, telling a function what is being done:
-- a new database gets the current version, one of version 18, 19 or 20
-- is migrated to the layout of the chain alone ('migrateLayered'), with
-- its unconfirmed transactions taken out of the chain, one of version 21
-- gets the time of its block for every confirmed transaction
-- ('migrateRecords'), and one of version 22 gets the current version, each
-- from the start or after an earlier run that was interrupted. Throws a
-- 'MigrationError' for any other version, that of a newer store among
-- them, without writing anything.
--
-- This is the point of no return for a database of an older version: a
-- store older than the layout refuses it afterwards.
--
-- = From version 22 to 23
--
-- Nothing that a database of version 22 holds changes: its balances and
-- its groups of spenders are the values that version 23 reads, and what
-- is new is the merge records that blocks will write from now on. So the
-- step is one write, of the version, made last: every state that an
-- earlier migration can be interrupted in is one of the versions before,
-- as it was, and is carried on from as it was.
--
-- What keeps an older store away from the merge records is not the
-- version, which it would only read after RocksDB had opened the database
-- for it and dropped the merge records of its write-ahead log. It is the
-- column family that 'Haskoin.Store.Database.Reader.withLayeredReader'
-- adds, which makes RocksDB refuse to open the database for a store that
-- does not know it ('Haskoin.Store.Database.Reader.layeredFamilyConfig').
-- That happens when the database is opened, before this function runs.
upgradeDatabase :: (Text -> IO ()) -> DatabaseReader -> IO Migration
upgradeDatabase report r = do
  version <- retrieve r.db VersionKey
  marker <- retrieve r.db MigrationKey :: IO (Maybe Word32)
  case version of
    Nothing -> do
      writeBatch r.db [insertOp VersionKey currentVersion]
      return nothing
    Just v
      | v == currentVersion && marker == Nothing -> return nothing
      -- no migration leaves its marker with this version
      | v >= currentVersion -> throwIO (UnknownVersion version)
      | v == mergesVersion && marker == Nothing -> tokens nothing
      -- the tokens were being indexed when the store last stopped
      | v == mergesVersion && r.net.chain == BitcoinCash -> tokens nothing
      | v == mergesVersion -> throwIO (UnknownVersion version)
      | v == recordsVersion && marker == Nothing -> merges nothing >>= tokens
      -- the times were being set when the store last stopped
      | v == recordsVersion && marker == Just layeredVersion -> times nothing >>= merges >>= tokens
      | v == recordsVersion -> throwIO (UnknownVersion version)
      -- versions 18 and 19 have the chain of version 20, and a mempool that
      -- the migration to the layered layout reads where it is
      | v == 18 || v == 19 -> do
          report $ "Upgrading the database from version " <> cs (show v)
          writeBatch r.db [insertOp VersionKey mixedVersion]
          layered >>= times >>= merges >>= tokens
    Just (_ :: Word32) -> layered >>= times >>= merges >>= tokens
  where
    nothing = Migration {moved = 0, batches = 0, checked = 0, rewritten = 0}
    layered = migrateLayeredWith defaultMigrationOptions {report = report} r
    times done = do
      rewritten <- migrateRecords report r
      return (done :: Migration) {rewritten}
    -- from 'recordsVersion', with no migration under way
    merges done = do
      report $
        "Upgrading the database from version "
          <> cs (show recordsVersion)
          <> " to "
          <> cs (show mergesVersion)
          <> ": blocks will write merge records, which no older haskoin-store can read"
      writeBatch r.db [insertOp VersionKey mergesVersion]
      return done
    -- from 'mergesVersion': a network without tokens has nothing to add;
    -- one of Bitcoin Cash indexes them, or carries that on
    -- ("Haskoin.Store.Database.Migrate.Tokens")
    tokens done
      | r.net.chain == BitcoinCash = do
          marker <- retrieve r.db MigrationKey :: IO (Maybe Word32)
          start <- maybe (tokenActivation r) return marker
          _ <- migrateTokens report start r
          writeBatch r.db [insertOp VersionKey currentVersion, deleteOp MigrationKey]
          report $ "The tokens are indexed: the database is now of version " <> cs (show currentVersion)
          return done
      | otherwise = do
          report $
            "Upgrading the database from version "
              <> cs (show mergesVersion)
              <> " to "
              <> cs (show currentVersion)
              <> ": this network has no tokens, so nothing else changes"
          writeBatch r.db [insertOp VersionKey currentVersion]
          return done

-- | Bring the records of the confirmed transactions of a database of
-- version 21 to what version 22 writes, and make the database one of that
-- version; or carry that on in a database where it was interrupted. Each
-- record gets the time of its block, and the spenders of its outputs go
-- from the record to keys of their own. Says how many records it wrote.
-- Does nothing to a database that is past it, of version 22 or of the
-- current one. Throws a 'MigrationError' for a database of another
-- version, and for one with a confirmed transaction at a height where the
-- main chain has no block.
--
-- The spenders are written as whole values, not as merge records: a
-- record is read here, and a transaction is taken once.
--
-- Every record is read, and nearly every one is written: the whole of the
-- largest column family, which on a database of Bitcoin is many hours,
-- and room on the disk for a second copy of it until RocksDB has
-- compacted the first away. A function is told how far it is, every
-- million transactions.
--
-- The first write sets the new version and the marker of a migration under
-- way; the last removes the marker. In between each write does some
-- thousand transactions, each with its keys, and a database that is half
-- done is a valid mix of both kinds of record. Starting again reads from
-- the beginning and skips what is done.
migrateRecords :: (Text -> IO ()) -> DatabaseReader -> IO Int
migrateRecords report r = do
  version <- retrieve db VersionKey
  marker <- retrieve db MigrationKey :: IO (Maybe Word32)
  if
    | version == Just layeredVersion && marker == Nothing -> do
        report "Making the record of every confirmed transaction one that is written once: this reads them all"
        writeBatch db [insertOp VersionKey recordsVersion, insertOp MigrationKey layeredVersion]
        run
    | version == Just recordsVersion && marker == Just layeredVersion -> do
        report "Carrying on with the records of confirmed transactions, from the first"
        run
    | version == Just recordsVersion && marker == Nothing -> return 0
    | version == Just currentVersion && marker == Nothing -> return 0
    | otherwise -> throwIO (UnknownVersion version)
  where
    db = r.db
    run = do
      times <- newIORef IntMap.empty
      pending <- newIORef []
      scanned <- newIORef (0 :: Int)
      changed <- newIORef (0 :: Int)
      let write = do
            ops <- readIORef pending
            unless (null ops) (writeBatch db ops)
            writeIORef pending []
          -- the time of the block of the main chain at a height
          timeAt :: Word32 -> IO Word64
          timeAt height =
            IntMap.lookup (fromIntegral height) <$> readIORef times >>= \case
              Just t -> return t
              Nothing -> do
                blocks <- Q.getBlocksAtHeight r height >>= mapM (Q.getBlock r)
                case [b | Just b <- blocks, b.main] of
                  [b] -> do
                    let t = fromIntegral b.header.timestamp
                    t <$ modifyIORef' times (IntMap.insert (fromIntegral height) t)
                  _ -> throwIO (Inconsistent ("No block of the main chain at height " <> cs (show height)))
          one (key, value) = case (decode key, decode value) of
            (Right (TxKey h), Right (td :: TxData)) -> do
              case td.block of
                BlockRef {height} | not td.deleted -> do
                  t <- timeAt height
                  -- the spenders of its outputs get keys of their own,
                  -- in the write that takes them out of the record
                  let grouped =
                        IntMap.fromListWith
                          IntMap.union
                          [ (i `div` fromIntegral spenderGroup, IntMap.singleton i s)
                          | (i, s) <- IntMap.toList td.spenders
                          ]
                      keys =
                        [ insertOpCF (spenderCF db) (SpenderKey h (fromIntegral g)) (SpenderVal m)
                        | (g, m) <- IntMap.toList grouped
                        ]
                      -- a confirmed transaction cannot be replaced, and the
                      -- rules write it so: one that says otherwise is put right
                      record = (td :: TxData) {timestamp = t, spenders = IntMap.empty, rbf = False}
                  when (td.timestamp /= t || td.rbf || not (null keys)) $ do
                    modifyIORef' pending ((insertOpCF (txCF db) (TxKey h) record : keys) <>)
                    modifyIORef' changed (+ 1)
                    n <- length <$> readIORef pending
                    when (n >= 4000) write
                _ -> return ()
              n <- readIORef scanned
              writeIORef scanned (n + 1)
              when ((n + 1) `mod` 1000000 == 0) $ do
                c <- readIORef changed
                report $ cs (show (n + 1)) <> " transactions read, " <> cs (show c) <> " written again"
            -- the short keys of the column family are not transactions
            _ -> return ()
          go it =
            iterEntry it >>= \case
              Nothing -> iterGetError it >>= mapM_ (throwIO . Inconsistent . cs . show)
              Just row -> one row >> iterNext it >> go it
      -- every transaction, whatever its prefix: the column family has a
      -- prefix for its filters, and an iterator there promises the keys of
      -- one prefix only unless it is asked for the order of them all
      withIterConfig db (Just (txCF db)) def {totalOrderSeek = True} (\it -> iterFirst it >> go it)
      write
      writeBatch db [deleteOp MigrationKey]
      c <- readIORef changed
      n <- readIORef scanned
      report $ cs (show c) <> " of " <> cs (show n) <> " records of transactions written again"
      return c

-- | Migrate a database of version 20, opened with
-- 'Haskoin.Store.Database.Reader.withLayeredReader', to the layered layout,
-- or carry on a migration that was interrupted. Does nothing to a database
-- that is already there. Throws a 'MigrationError' otherwise.
migrateLayered :: DatabaseReader -> IO Migration
migrateLayered = migrateLayeredWith defaultMigrationOptions

-- | 'migrateLayered' with options.
migrateLayeredWith :: MigrationOptions -> DatabaseReader -> IO Migration
migrateLayeredWith opts r = do
  version <- retrieve db VersionKey
  marker <- retrieve db MigrationKey :: IO (Maybe Word32)
  if
    -- a database that is past this migration, whatever came after it
    | version == Just layeredVersion && marker == Nothing ->
        return Migration {moved = 0, batches = 0, checked = 0, rewritten = 0}
    | version == Just recordsVersion || version == Just currentVersion ->
        return Migration {moved = 0, batches = 0, checked = 0, rewritten = 0}
    | version == Just layeredVersion && marker == Just mixedVersion -> do
        opts.report "Carrying on with the migration to the layered layout"
        run
    | version == Just mixedVersion -> do
        listed <- mempoolList
        mapM_ (preflight r) listed
        opts.report $
          "Taking "
            <> cs (show (length listed))
            <> " mempool transactions out of the chain: the mempool is the pool that the fleet shares"
        -- from here on a store of version 20 refuses the database
        writeBatch db [insertOp VersionKey layeredVersion, insertOp MigrationKey mixedVersion]
        run
    | otherwise -> throwIO (UnknownVersion version)
  where
    db = r.db
    -- the keys of versions 19 and 20, one for each transaction, and the
    -- list of version 18 under one key of its own (@MemKey@, 0x07), both
    -- left where they are: read again after an interruption, they list the
    -- same transactions, and those already taken out are skipped
    mempoolList = do
      rows <- matchingAsListCF db (mempoolCF db) MemTxKeyS
      legacy <- RocksDB.get db (B.singleton 0x07)
      let listed = maybe [] (either (const []) id . decode) legacy :: [(UnixTime, TxHash)]
      return (nub' ([h | (MemTxKey h, _ :: UnixTime) <- rows] <> map snd listed))
    run = do
      env <- newEnv opts r
      listed <- mempoolList
      mapM_ (moveTx env) listed
      flush env
      mapM_ (verify r) listed
      writeBatch db [deleteOp MigrationKey]
      moved <- readIORef env.total
      batches <- readIORef env.written
      opts.report $ "Took " <> cs (show moved) <> " mempool transactions out of the chain"
      return Migration {moved, batches, checked = length listed, rewritten = 0}

-------------------------------------------------------------------------------
-- A batch
-------------------------------------------------------------------------------

-- | A migration under way, and the batch that it is building: what it will
-- write, with the last value of everything that is read again before the
-- write.
data Env = Env
  { reader :: !DatabaseReader,
    options :: !MigrationOptions,
    -- | bodies in the chain's column family that the batch changes;
    -- 'Nothing' for one that it removes
    bodies :: !(IORef (HashMap TxHash (Maybe TxData))),
    -- | balances in the chain's column family that the batch changes
    balances :: !(IORef (HashMap Address BalVal)),
    -- | everything else that the batch writes, newest first: each of these
    -- keys is written without being read, and in this order
    ops :: !(IORef [BatchOp]),
    -- | transactions that the batch takes out
    moving :: !(IORef (HashSet TxHash)),
    -- | transactions taken out by this run
    total :: !(IORef Int),
    -- | batches written by this run
    written :: !(IORef Int)
  }

-- | A migration that has taken nothing out yet, with an empty batch.
newEnv :: MigrationOptions -> DatabaseReader -> IO Env
newEnv options reader = do
  bodies <- newIORef HashMap.empty
  balances <- newIORef HashMap.empty
  ops <- newIORef []
  moving <- newIORef HashSet.empty
  total <- newIORef 0
  written <- newIORef 0
  return Env {reader, options, bodies, balances, ops, moving, total, written}

-- | Body of a transaction in the chain's column family, as the batch leaves
-- it.
chainBody :: Env -> TxHash -> IO (Maybe TxData)
chainBody env h =
  HashMap.lookup h <$> readIORef env.bodies >>= \case
    Just changed -> return changed
    Nothing -> retrieveCF db (txCF db) (TxKey h)
  where
    db = env.reader.db

-- | Change the balance of an address in the chain's column family, or stop
-- if the change cannot be made.
change :: Env -> Address -> (BalVal -> Either Text BalVal) -> IO ()
change env a f = do
  current <-
    HashMap.lookup a <$> readIORef env.balances >>= \case
      Just b -> return b
      Nothing -> maybe def id <$> retrieveCF db (balanceCF db) (BalKey a)
  new <- either (throwIO . Inconsistent) return (f current)
  modifyIORef' env.balances (HashMap.insert a new)
  where
    db = env.reader.db

-- | Add an operation to the batch.
op :: Env -> BatchOp -> IO ()
op env o = modifyIORef' env.ops (o :)

-- | Write the batch, and start another.
flush :: Env -> IO ()
flush env = do
  count <- HashSet.size <$> readIORef env.moving
  unless (count == 0) $ do
    others <- reverse <$> readIORef env.ops
    bodies <- HashMap.toList <$> readIORef env.bodies
    balances <- HashMap.toList <$> readIORef env.balances
    writeBatch db $
      others
        <> [maybe (deleteOpCF (txCF db) (TxKey h)) (insertOpCF (txCF db) (TxKey h)) b | (h, b) <- bodies]
        <> [balanceOp a b | (a, b) <- balances]
    writeIORef env.ops []
    writeIORef env.bodies HashMap.empty
    writeIORef env.balances HashMap.empty
    writeIORef env.moving HashSet.empty
    modifyIORef' env.written (+ 1)
    readIORef env.total >>= env.options.afterBatch
  where
    db = env.reader.db
    -- an address that only the mempool used has no balance in the chain
    balanceOp a b
      | b == def = deleteOpCF (balanceCF db) (BalKey a)
      | otherwise = insertOpCF (balanceCF db) (BalKey a) b

-------------------------------------------------------------------------------
-- Taking a transaction out
-------------------------------------------------------------------------------

-- | Whether a transaction is out of the chain's indices already: in this
-- batch, or in an earlier write, which left it no body.
isMoved :: Env -> TxHash -> IO Bool
isMoved env h = do
  now <- HashSet.member h <$> readIORef env.moving
  if now then return True else isNothing <$> chainBody env h

-- | Take a mempool transaction out of the chain's indices, and first the
-- mempool transactions that spend its outputs: taking those out is what
-- makes its outputs unspent again, as they must be for its own turn.
moveTx :: Env -> TxHash -> IO ()
moveTx env h = do
  done <- isMoved env h
  unless done $ do
    td <- mempoolBody
    forM_ (nub' (map (.txid) (IntMap.elems td.spenders))) (moveTx env)
    -- read again: moving the spenders removed them from the body
    td' <- mempoolBody
    unless (IntMap.null td'.spenders) . stop $ "still has spenders after they were moved"
    case td'.block of
      MemRef _ -> return ()
      BlockRef {} -> stop "is confirmed"
    takeOut env td'
    modifyIORef' env.moving (HashSet.insert h)
    modifyIORef' env.total (+ 1)
    count <- HashSet.size <$> readIORef env.moving
    when (count >= env.options.chunk) (flush env)
  where
    stop :: Text -> IO a
    stop why = throwIO . Inconsistent $ "Mempool transaction " <> txHashToHex h <> " " <> why
    mempoolBody =
      chainBody env h >>= \case
        Just td | not td.deleted, not (confirmed td.block) -> return td
        Just td | td.deleted -> stop "is marked as deleted"
        Just _ -> stop "is confirmed"
        Nothing -> stop "has no body"

-- | Take a mempool transaction that nothing spends out of the indices of
-- the chain, as deleting it does in version 20, except that its body is
-- removed and not kept as deleted.
takeOut :: Env -> TxData -> IO ()
takeOut env td = do
  -- the entries of its addresses, and their counts of transactions
  forM_ touched $ \a -> do
    op env (deleteOpCF (addrTxCF db) (AddrTxKey a TxRef {block = td.block, txid = h}))
    change env a $ \b -> do
      n <- less "transactions" b.txs 1
      return (b :: BalVal) {txs = n}
  -- its outputs, all of them unspent by now
  forM_ (zip [0 ..] td.tx.outputs) $ \(i, o) -> do
    let p = OutPoint h i
    op env (deleteOpCF (unspentCF db) (UnspentKey p))
    forM_ (address o.script) $ \a -> do
      op env (deleteOpCF (addrOutCF db) (AddrOutKey a td.block p))
      change env a $ \b -> do
        u <- less "unconfirmed balance" b.unconfirmed o.value
        n <- less "unspent outputs" b.utxo 1
        rx <- less "amount received" b.received o.value
        return (b :: BalVal) {unconfirmed = u, utxo = n, received = rx}
  -- the outputs it spends are unspent again, as before it came
  forM_ [i.outpoint | i <- td.tx.inputs, i.outpoint /= nullOutPoint] $ \p -> do
    parent <-
      chainBody env p.hash >>= \case
        Just t | not t.deleted -> return t
        _ -> stop $ "spends an output of " <> txHashToHex p.hash <> ", which is not there"
    o <- case drop (fromIntegral p.index) parent.tx.outputs of
      o : _ -> return o
      [] -> stop $ "spends an output that " <> txHashToHex p.hash <> " does not have"
    modifyIORef' env.bodies . HashMap.insert p.hash . Just $
      (parent :: TxData) {spenders = IntMap.delete (fromIntegral p.index) parent.spenders}
    op env . insertOpCF (unspentCF db) (UnspentKey p) $
      UnspentVal {block = parent.block, value = o.value, script = o.script}
    forM_ (address o.script) $ \a -> do
      op env (insertOpCF (addrOutCF db) (AddrOutKey a parent.block p) (OutVal o.value o.script))
      change env a $ \b ->
        return $
          if confirmed parent.block
            then (b :: BalVal) {confirmed = b.confirmed + o.value, utxo = b.utxo + 1}
            else (b :: BalVal) {unconfirmed = b.unconfirmed + o.value, utxo = b.utxo + 1}
  -- its body leaves the chain's column family
  modifyIORef' env.bodies (HashMap.insert h Nothing)
  where
    db = env.reader.db
    h = txHash td.tx
    address = eitherToMaybe . scriptToAddressBS env.reader.net
    touched =
      nub' $
        mapMaybe (address . (.script)) (IntMap.elems td.prevs)
          <> mapMaybe (address . (.script)) td.tx.outputs
    stop :: Text -> IO a
    stop why = throwIO . Inconsistent $ "Mempool transaction " <> txHashToHex h <> " " <> why
    -- a balance never goes below zero in a database that is in order
    less :: Text -> Word64 -> Word64 -> Either Text Word64
    less what x y
      | y > x = Left $ "Taking out " <> txHashToHex h <> " would make the " <> what <> " of an address negative"
      | otherwise = Right (x - y)

-------------------------------------------------------------------------------
-- Checks
-------------------------------------------------------------------------------

-- | Before anything is written: a transaction that the mempool lists must
-- have the body of a mempool transaction.
preflight :: DatabaseReader -> TxHash -> IO ()
preflight r h =
  (retrieveCF r.db (txCF r.db) (TxKey h) :: IO (Maybe TxData)) >>= \case
    Just td | not td.deleted, not (confirmed td.block) -> return ()
    _ ->
      throwIO . Inconsistent $
        "The mempool lists " <> txHashToHex h <> ", which is not an unconfirmed transaction"

-- | After everything is taken out: a mempool transaction has left no body
-- in the chain's column families. Its outputs went with its body, in the
-- same batch.
verify :: DatabaseReader -> TxHash -> IO ()
verify r h = do
  inChain <- isJust <$> getCF db (txCF db) (encode (TxKey h))
  when inChain $ stop "still has a body in the chain"
  where
    db = r.db
    stop :: Text -> IO a
    stop why = throwIO . Inconsistent $ "After the migration, mempool transaction " <> txHashToHex h <> " " <> why
