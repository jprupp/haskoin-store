{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Database.Reader
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The RocksDB database of the store: opening it ('withLayeredReader'), which
-- also creates it, its column families, its metrics, and the
-- memo of the addresses of extended public keys. The queries are in
-- "Haskoin.Store.Database.Query".
--
-- The column families of the balances are opened with a merge operator
-- ("Haskoin.Store.Database.Merge"): what a reader gets from them is always
-- a value, which RocksDB may have worked out from merge records on the
-- way.
--
-- Data is split across column families by kind; see 'addrTxCF' and the other
-- column family accessors. The keys stored in each are described in
-- "Haskoin.Store.Database.Types".
--
-- = Why column families
--
-- Each kind of record lives in its own column family. Their keys and access
-- patterns differ: balances are small point lookups, address transactions are
-- scans, transactions are large values. Separate column families let each have
-- its own key prefix length for filters and seeks, and keep scans over one kind
-- of data from wading through another.
--
-- The mempool is the pool that the fleet shares in Redis, not a part of
-- the database: it has no column family.
--
-- = Why addresses of xpubs are cached
--
-- Deriving an address from an extended public key costs an elliptic curve
-- operation and two hashes, and an xpub query may need hundreds of them before it
-- reads a single balance. Addresses depend only on the xpub, so the derivations
-- of recently queried xpubs are kept and shared. The cache never goes stale.
module Haskoin.Store.Database.Reader
  ( -- * RocksDB Database Access
    DatabaseReader (..),
    DataMetrics (..),
    Derived (..),
    DerivedCache,
    derivedAddrs,
    createDataMetrics,
    withLayeredReader,
    withReader,
    columnFamilyConfig,
    layeredFamilyConfig,
    tokenFamilyConfig,
    mergeGuardFamily,
    readDbStats,
    xpubGapInit,
    addrTxCF,
    addrOutCF,
    txCF,
    spenderCF,
    unspentCF,
    blockCF,
    heightCF,
    balanceCF,
    tokBalCF,
    holderCF,
    catTxCF,
    catOutCF,
    numberCF,
    productionSpanBits,

    -- * Snapshots
    snapshotReader,
    withSnapshotReader,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Database.RocksDB hiding (withDB)
import GHC.Conc (getNumProcessors)
import Haskoin
import Haskoin.Store.BlockFiles (BlockReader)
import Haskoin.Store.Common
import Haskoin.Store.Data
import Haskoin.Store.Database.BlockTable (BlockTable)
import Haskoin.Store.Database.Merge (balanceOperator, historyOperator, tokenOperator)
import Haskoin.Store.Database.Properties (Properties (..), properties, summed)
import Haskoin.Store.Database.Stalls (defaultBackgroundJobs)
import Haskoin.Store.Database.TxSlots (TxSlots, closeTxSlots, openTxSlots, slotsFile)
import Haskoin.Store.Database.Types (BlockFileVal)
import System.Metrics.StatsD

-- | Open database and its settings.
data DatabaseReader (n :: Net) = DatabaseReader
  { -- | RocksDB handle, with the column families of the store
    db :: !DB,
    -- | consecutive unused addresses after which xpub derivation stops
    maxGap :: !Word32,
    -- | unused addresses to look at for an xpub with no transactions
    initGap :: !Word32,
    -- | the most addresses of an xpub that a request reads, of both chains,
    -- used and unused; 0 for no limit ('Haskoin.Store.Common.scanXPubBals').
    -- The reader opens with none; the store sets its own
    -- ('Haskoin.Store.Manager.Config.StoreConfig')
    maxAddrs :: !Word32,
    -- | network constants
    net :: !(Network n),
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe DataMetrics),
    -- | addresses derived from recently queried xpubs
    derived :: !(IORef (DerivedCache n)),
    -- | where raw blocks and undo records are read, once opened: the
    -- node's block files, which the store only reads
    -- ("Haskoin.Store.BlockFiles", @docs\/shared-files.md@); 'Nothing'
    -- before, and for the tests and benchmarks that do without them
    blockFiles :: !(Maybe (BlockReader n)),
    -- | where a block is now, asked when the bytes at the places that the
    -- database recorded for it are not the block: the node's files may
    -- have changed under the store (@docs\/shared-files.md@).
    -- A store that follows its node puts the question to the follower
    -- here ("Haskoin.Store.Follower.followerRelocate"), which also checks
    -- its chain at once; until then, and for block files of the
    -- store's own, which nothing moves, the answer is that the block is
    -- not in the files
    relocate :: !(IORef (BlockHash -> IO (Maybe BlockFileVal))),
    -- | the names of the column families after @default@, in the order of
    -- 'columnFamilies' of 'db', for 'readDbStats'
    familyNames :: ![Text],
    -- | the bytes of the block cache that every column family shares;
    -- 'Nothing' when the store set none, and each column family has a
    -- cache of RocksDB's default size of its own
    blockCacheSize :: !(Maybe Int),
    -- | bits of the number of a transaction that its row of the history
    -- of an address leaves out: a row holds the entries of @2^spanBits@
    -- numbers, its span ('Haskoin.Store.Database.Types.AddrTxKey').
    -- 'productionSpanBits' wherever the store opens a database; the
    -- tests set fewer, so that a few blocks cross spans
    spanBits :: !Int,
    -- | the main chain of the snapshot that this reader reads, in memory
    -- ("Haskoin.Store.Database.BlockTable"): set by
    -- 'Haskoin.Store.Database.Views.withViewAt' to the table of its view.
    -- 'Nothing' for a reader of the live database, whose chain may move
    -- under it; its reads look the blocks up in the database
    table :: !(Maybe BlockTable),
    -- | the file of the slots of the transactions, @txs.dat@ in the folder
    -- of the database ("Haskoin.Store.Database.TxSlots"): where each
    -- transaction starts in the node's files, and its id
    slots :: !TxSlots
  }

-- | Addresses of an xpub, external then change, in order of index. Each
-- list is infinite and lazy: it is derived as far as queries have needed,
-- and shared by later queries of the same xpub. Deriving an address costs
-- an elliptic curve operation and two hashes, which made up most of the
-- time of an xpub query.
data Derived (n :: Net) = Derived ![(Word32, Address n)] ![(Word32, Address n)]

-- | Recently used xpubs and their addresses. When the newer generation is
-- full it becomes the older one, so the cache holds at most twice
-- @derivedCacheSize@ (512) xpubs, and an xpub stays while it is in use.
data DerivedCache (n :: Net) = DerivedCache
  { newer :: !(HashMap XPubSpec (Derived n)),
    older :: !(HashMap XPubSpec (Derived n))
  }

-- | Number of xpubs in each generation of the cache of derived addresses.
derivedCacheSize :: Int
derivedCacheSize = 512

-- | Addresses of an xpub, from the cache or a new lazy derivation.
derivedAddrs :: (KnownChain n) => DatabaseReader n -> XPubSpec -> IO (Derived n)
derivedAddrs r xpub = do
  let ref = r.derived
      -- none for a key that cannot derive its addresses, which the
      -- requests refuse first ('xPubDerivable')
      fresh =
        let addrs m =
              maybe [] (\c -> deriveAddresses (deriveFunction r.net xpub.deriv) c 0) $
                childKey xpub.key m
         in Derived (addrs 0) (addrs 1)
  atomicModifyIORef' ref $ \c ->
    case HashMap.lookup xpub c.newer of
      Just d -> (c, d)
      Nothing ->
        let d = fromMaybe fresh (HashMap.lookup xpub c.older)
            c'
              | HashMap.size c.newer >= derivedCacheSize =
                  DerivedCache {newer = HashMap.singleton xpub d, older = c.newer}
              | otherwise = c {newer = HashMap.insert xpub d c.newer}
         in (c', d)

-- | StatsD metrics of database reads. Counters count the items read.
data DataMetrics = DataMetrics
  { -- | best block reads (@db.best_block@)
    dataBestCount :: !StatCounter,
    -- | blocks read (@db.blocks@)
    dataBlockCount :: !StatCounter,
    -- | transactions read (@db.txs@)
    dataTxCount :: !StatCounter,
    -- | balances read (@db.balances@)
    dataBalanceCount :: !StatCounter,
    -- | unspent outputs read (@db.unspents@)
    dataUnspentCount :: !StatCounter,
    -- | open iterators (@db.iterators@)
    dataIters :: !StatGauge
  }

-- | Register the database metrics with a StatsD client. Samples are sent at a rate of one in ten.
createDataMetrics :: Stats -> IO DataMetrics
createDataMetrics s = do
  dataBestCount <- newStatCounter s "db.best_block" n
  dataBlockCount <- newStatCounter s "db.blocks" n
  dataTxCount <- newStatCounter s "db.txs" n
  dataBalanceCount <- newStatCounter s "db.balances" n
  dataUnspentCount <- newStatCounter s "db.unspents" n
  dataIters <- newStatGauge s "db.iterators" 0
  return DataMetrics {..}
  where
    n = 10

-- | Open the database and run an action with it. Creates the database and
-- its column families if missing ('layeredFamilyConfig').
--
-- Arguments, in order: network, maximum xpub gap, directory, block cache
-- size in bytes ('Nothing' for RocksDB's own cache of each column family),
-- and metrics. The rest of the tuning of RocksDB is fixed: Bloom filters
-- ('columnFamilyConfig'), every table file kept open, @writeBufferBytes@,
-- @maxWalBytes@ and the background jobs
-- ('Haskoin.Store.Database.Stalls.defaultBackgroundJobs'); a builder who
-- wants other values changes them here.
--
-- It neither checks nor sets the version of the database:
-- 'Haskoin.Store.Database.Version.checkVersion' does, and has to be
-- called before anything reads the database. Nor does it open the block
-- files: "Haskoin.Store.Database.BlockIndex" does, after the version.
-- The store opens its database with the three ("Haskoin.Store.Manager").
--
-- Opening a database this way adds the column families of the layout to
-- it. RocksDB only opens a database when given all its column families, so
-- a store that does not know them cannot open the database afterwards.
withLayeredReader ::
  Network n ->
  Word32 ->
  FilePath ->
  Maybe Int ->
  Maybe DataMetrics ->
  (DatabaseReader n -> IO a) ->
  IO a
withLayeredReader = withReader layeredFamilyConfig (\_ -> return ())

-- | Open a database with these column families, given whether there is a
-- shared block cache, and run a check on it
-- before anything else. The other arguments are those of
-- 'withLayeredReader'.
--
-- The store opens its database with 'withLayeredReader'. This is for the
-- tests and the benchmarks, which open one with the column families of
-- 'layeredFamilyConfig' changed: without the empty one, or with RocksDB
-- kept from compacting. The families must be those of 'columnFamilyConfig' or of
-- 'layeredFamilyConfig' in their order, since the column families are
-- found by their place ('balanceCF' and the others).
withReader ::
  (Bool -> [(String, Config)]) ->
  (DatabaseReader n -> IO ()) ->
  Network n ->
  Word32 ->
  FilePath ->
  Maybe Int ->
  Maybe DataMetrics ->
  (DatabaseReader n -> IO a) ->
  IO a
withReader families check net gap dir blockCache stats m = do
  jobs <- defaultBackgroundJobs <$> getNumProcessors
  withDBCF dir (cfg jobs) (families False) $ \db -> bracket (openTxSlots (slotsFile dir)) closeTxSlots $ \slots -> do
    derived <- newIORef (DerivedCache HashMap.empty HashMap.empty)
    relocate <- newIORef (\_ -> return Nothing)
    let bdb =
          DatabaseReader
            { db = db,
              maxGap = gap,
              net = net,
              initGap = xpubGapInit,
              maxAddrs = 0,
              metrics = stats,
              derived = derived,
              blockFiles = Nothing,
              relocate,
              familyNames = map (T.pack . fst) (families False),
              blockCacheSize = blockCache,
              spanBits = productionSpanBits,
              table = Nothing,
              slots
            }
    check bdb
    m bdb
  where
    cfg jobs =
      defaultConfig
        { createIfMissing = True,
          createMissingColumnFamilies = True,
          -- every table file stays open: a lookup in a file that is not open
          -- reads its footer and properties again
          maxFiles = Nothing,
          dbWriteBufferSize = Just writeBufferBytes,
          maxTotalWalSize = Just maxWalBytes,
          maxBackgroundJobs = Just jobs,
          blockCacheSize = blockCache,
          -- index and filter blocks stay with their open tables, outside the
          -- block cache, where data blocks cannot push them out: about 0.9%
          -- of the data, held for as long as a table is open
          cacheIndexAndFilterBlocks = False,
          partitionIndexAndFilters = False
        }

-- | The bits of a number that a row of a history leaves out where the
-- store runs: a row holds the entries of 65536 numbers.
productionSpanBits :: Int
productionSpanBits = 16

-- | The bytes of the memtables of all the column families together, 256
-- MiB: with the block cache, what the memory of RocksDB fills up to and
-- then stays at (docs\/monitoring.md, Memory).
writeBufferBytes :: Int
writeBufferBytes = 256 * 1024 * 1024

-- | The bytes of write-ahead log, 1 GiB, past which RocksDB flushes the
-- column families that hold the oldest log files, so that those files can
-- be deleted.
maxWalBytes :: Int
maxWalBytes = 1024 * 1024 * 1024

-- | The addresses of each chain of an xpub looked at when it has no
-- transactions, 20: an xpub with none used among them counts as unused
-- (docs\/architecture.md, Extended public keys).
xpubGapInit :: Word32
xpubGapInit = 20

-- | The state of the database, for @\/dbstats@, as a t'DbStats': its
-- memory, its size on disk, the work that it waits for, and its limit of
-- open files, read from RocksDB's properties.
--
-- = What a call costs
--
-- The endpoint is polled by monitoring, so every property read here is
-- one that RocksDB answers from what it keeps up to date, or by a walk of
-- the list of the table files that the database reads now, in memory.
-- The documentation of the properties (@rocksdb\/db.h@ of RocksDB 11)
-- warns of the cost of one only, which is left out; the rest is how
-- RocksDB computes them (its @db\/internal_stats.cc@):
--
-- * __At once,__ from counters: the sizes and counts of the memtables, the
--   bytes to compact, the bytes of the table files
--   (@rocksdb.live-sst-files-size@), the estimated keys, the files at a
--   level, the compactions and flushes running, the state of writes, the
--   background errors, and the capacity, use and pinned bytes of the block
--   cache (summed over the shards of the cache).
-- * __By a walk of the table files of the present version__, with no read
--   of a file: the memory of the table readers
--   (@rocksdb.estimate-table-readers-mem@) and the live data
--   (@rocksdb.estimate-live-data-size@), a cost in proportion to the
--   number of files.
--
-- Left out: @rocksdb.total-sst-files-size@, which walks the files of every
-- version that an iterator or a compaction still holds, and which RocksDB
-- warns may slow queries down when there are many files (the live size is
-- the same while no old version is held), and @rocksdb.stats@ and the
-- other reports in text, which format tables and histograms.
--
-- A property that RocksDB does not give, or gives as something other than
-- a whole number, is 'Nothing': not known, never 0
-- ("Haskoin.Store.Database.Properties", which the check of the database in
-- @\/health@ reads through too).
--
-- The block cache is read from the @default@ column family when the store
-- set one that every column family shares (@blockCacheSize@ of the
-- reader). Without one, each column family has its own, and the caches
-- are added up.
readDbStats :: DatabaseReader n -> IO DbStats
readDbStats r = do
  families <- forM cfs $ \(name, cf) -> do
    memtableBytes <- number cf "rocksdb.size-all-mem-tables"
    tableReaderBytes <- number cf "rocksdb.estimate-table-readers-mem"
    immutableMemtables <- number cf "rocksdb.num-immutable-mem-table"
    pendingCompactionBytes <- number cf "rocksdb.estimate-pending-compaction-bytes"
    liveDataBytes <- number cf "rocksdb.estimate-live-data-size"
    sstFileBytes <- number cf "rocksdb.live-sst-files-size"
    filesPerLevel <- levels cf
    estimatedKeys <- number cf "rocksdb.estimate-num-keys"
    return DbFamilyStats {..}
  capacityBytes <- cache "rocksdb.block-cache-capacity"
  usageBytes <- cache "rocksdb.block-cache-usage"
  pinnedBytes <- cache "rocksdb.block-cache-pinned-usage"
  runningCompactions <- number Nothing "rocksdb.num-running-compactions"
  runningFlushes <- number Nothing "rocksdb.num-running-flushes"
  writeStopped <- fmap (/= 0) <$> number Nothing "rocksdb.is-write-stopped"
  delayedWriteRate <- number Nothing "rocksdb.actual-delayed-write-rate"
  backgroundErrors <- number Nothing "rocksdb.background-errors"
  return
    DbStats
      { blockCache = DbBlockCache {..},
        openFilesLimit = OpenFilesUnlimited,
        ..
      }
  where
    cfs = ("default", Nothing) : zip r.familyNames (map Just (columnFamilies r.db))
    ps = properties r.db
    cache name = case r.blockCacheSize of
      Just _ -> number Nothing name
      Nothing -> summed ps (PropertyName name)
    number :: Maybe ColumnFamily -> String -> IO (Maybe Word64)
    number cf = ps.number cf . PropertyName
    -- the files at each level, from level 0 to the last that RocksDB
    -- answers for: it refuses a level past its @num_levels@ (7 unless set,
    -- and the store does not set it). 'Nothing' when it does not answer
    -- for level 0. At most 'maxLevels', so that the walk ends whatever
    -- RocksDB answers
    levels cf = do
      counts <- walk 0
      return (if null counts then Nothing else Just counts)
      where
        walk n
          | n >= maxLevels = return []
          | otherwise = do
              v <- ps.number cf (NumFilesAtLevel n)
              case v of
                Nothing -> return []
                Just k -> (k :) <$> walk (n + 1)
    maxLevels = 100 :: Int

-- | Column families, with their index and filter blocks in the block cache
-- or not. Those that are read by key have Bloom filters, always: they let
-- RocksDB skip the table files that cannot have a key, which is most of
-- what a lookup of a transaction, an output or a balance would otherwise
-- read, for about 1.25 bytes of memory a key (docs\/configuration.md, RocksDB).
--
-- = Why the indices by address never have filters
--
-- A filter lets RocksDB skip a table file that cannot have a key, or, for a
-- scan, a key prefix. That is safe for column families that are read by
-- key. It is not for the two that are scanned by address, as long as the
-- iterators of the binding have no bound: a scan asks RocksDB for the first
-- key at or after an address and stops when the key is of another address.
-- With filters, the files that hold the keys of the addresses that follow
-- are skipped, as they should be, but the keys that were deleted lately are
-- not in a file yet, and RocksDB steps over every one of them looking for a
-- key to give back, since it can no longer see that most still have
-- neighbours that are alive.
--
-- A scan of an address that has nothing is far slower with filters on
-- these indices than without. Filters are on for everything else.
--
-- = The ones that merge
--
-- The column families of the balances and of the histories have merge
-- operators ("Haskoin.Store.Database.Merge"): the import
-- of a block writes merge records to them, and RocksDB works out the values.
-- It is set here, in the one place that every way of opening the database
-- goes through, because a database with merge records must never be
-- opened without it.
--
-- The prefix of a family is what its scans share: the address of a
-- history, the place of a transaction (ten bytes) for its spenders.
columnFamilyConfig :: Bool -> [(String, Config)]
columnFamilyConfig cached =
  [ ("addr-tx", (scanned (Just 22)) {mergeOperator = Just historyOperator}),
    ("addr-out", scanned (Just 22)),
    ("tx", c (Just 33)),
    ("spender", c (Just 10)),
    ("unspent", c (Just 37)),
    ("block", c (Just 33)),
    ("height", c Nothing),
    ("balance", (c (Just 22)) {mergeOperator = Just balanceOperator})
  ]
  where
    c p =
      defaultConfig
        { prefixLength = p,
          bloomFilter = True,
          cacheIndexAndFilterBlocks = cached,
          partitionIndexAndFilters = cached
        }
    scanned p = (c p) {bloomFilter = False}

-- | Column families of the layout that the store runs on: those of
-- 'columnFamilyConfig', one that is empty and keeps older versions out,
-- and those of the tokens.
--
-- = The empty one
--
-- The balances have merge records, which only RocksDB's merge operators can
-- read. A store of an older version does not set them, and RocksDB opens
-- the database for it all the same: it then drops, without a word, the
-- merge records that are still in the write-ahead log, which is the
-- balances of the last blocks, and the store finds out about the version
-- afterwards.
--
-- RocksDB does refuse to open a database when it is not given all of its
-- column families, and it does so before it reads the write-ahead log. So
-- the layout has a column family that those versions do not know of,
-- 'mergeGuardFamily', with nothing in it. They fail to open the database,
-- with an error that names it, and leave the database as it was.
--
-- = The last one
--
-- @number@ comes after all the others, since the families are found by
-- their place ('numberCF'): the block of each number
-- (see t'Haskoin.Store.Database.Types.NumberKey'). Its keys are read by a seek
-- to the nearest one, never by a whole key or a prefix, so it has neither
-- a prefix nor a Bloom filter.
layeredFamilyConfig :: Bool -> [(String, Config)]
layeredFamilyConfig cached =
  columnFamilyConfig cached
    <> [(mergeGuardFamily, defaultConfig)]
    <> tokenFamilyConfig cached
    <> [ ( "number",
           defaultConfig
             { prefixLength = Nothing,
               bloomFilter = False,
               cacheIndexAndFilterBlocks = cached,
               partitionIndexAndFilters = cached
             }
         )
       ]

-- | The column families of the tokens of Bitcoin Cash (@docs\/cashtokens.md@): token balances by address and by
-- category, with a merge operator of the format of the balances, since their
-- values are five numbers too, whose amount received stops at 2^64 - 1
-- ('tokenOperator'); and the transactions and the unspent outputs of each
-- category. Every network has them, empty where there are no tokens, so
-- that a database has one layout. Like 'mergeGuardFamily', they keep a
-- store that does not know them from opening a database that has them.
tokenFamilyConfig :: Bool -> [(String, Config)]
tokenFamilyConfig cached =
  [ ("tok-bal", (c (Just 22)) {mergeOperator = Just tokenOperator}),
    ("holder", (c (Just 33)) {mergeOperator = Just tokenOperator}),
    ("cat-tx", scanned (Just 33)),
    ("cat-out", scanned (Just 33))
  ]
  where
    -- the balances are read one key at a time too, when a block is taken
    -- out, as the balances of the addresses are
    c p =
      defaultConfig
        { prefixLength = p,
          bloomFilter = True,
          cacheIndexAndFilterBlocks = cached,
          partitionIndexAndFilters = cached
        }
    scanned p = (c p) {bloomFilter = False}

-- | The name of the column family that has nothing in it, and is there so
-- that an older store cannot open the database:
-- see 'layeredFamilyConfig'. The name is what the error of such a store
-- says is missing.
mergeGuardFamily :: String
mergeGuardFamily = "layout-27"

-- | Column family for transactions by address, keyed by
-- t'Haskoin.Store.Database.Types.AddrTxKey'.
addrTxCF :: DB -> ColumnFamily
addrTxCF db = columnFamilies db !! 0

-- | Column family for unspent outputs by address, keyed by
-- t'Haskoin.Store.Database.Types.AddrOutKey'.
addrOutCF :: DB -> ColumnFamily
addrOutCF db = columnFamilies db !! 1

-- | Column family for transactions, keyed by
-- t'Haskoin.Store.Database.Types.TxKey'.
txCF :: DB -> ColumnFamily
txCF db = columnFamilies db !! 2

-- | Column family for unspent outputs, keyed by
-- t'Haskoin.Store.Database.Types.UnspentKey'.
unspentCF :: DB -> ColumnFamily
unspentCF db = columnFamilies db !! 4

-- | Column family for the inputs of blocks that spend outputs
-- as t'Haskoin.Store.Database.Types.SpenderKey' says.
spenderCF :: DB -> ColumnFamily
spenderCF db = columnFamilies db !! 3

-- | Column family for blocks, keyed by
-- t'Haskoin.Store.Database.Types.BlockKey'.
blockCF :: DB -> ColumnFamily
blockCF db = columnFamilies db !! 5

-- | Column family for block hashes by height, keyed by
-- t'Haskoin.Store.Database.Types.HeightKey'.
heightCF :: DB -> ColumnFamily
heightCF db = columnFamilies db !! 6

-- | Column family for address balances, keyed by
-- t'Haskoin.Store.Database.Types.BalKey'.
balanceCF :: DB -> ColumnFamily
balanceCF db = columnFamilies db !! 7

-- | Column family of the token balances by address, keyed by
-- t'Haskoin.Store.Database.Types.TokBalKey'.
tokBalCF :: DB -> ColumnFamily
tokBalCF db = columnFamilies db !! 9

-- | Column family of the token balances by category, keyed by
-- t'Haskoin.Store.Database.Types.HolderKey'.
holderCF :: DB -> ColumnFamily
holderCF db = columnFamilies db !! 10

-- | Column family of the transactions of each category, keyed by
-- t'Haskoin.Store.Database.Types.CatTxKey'.
catTxCF :: DB -> ColumnFamily
catTxCF db = columnFamilies db !! 11

-- | Column family of the unspent outputs of each category, keyed by
-- t'Haskoin.Store.Database.Types.CatOutKey'.
catOutCF :: DB -> ColumnFamily
catOutCF db = columnFamilies db !! 12

-- | Column family of the block of each number, keyed by
-- t'Haskoin.Store.Database.Types.NumberKey': the last of
-- 'layeredFamilyConfig'.
numberCF :: DB -> ColumnFamily
numberCF db = columnFamilies db !! 13

-- | A reader of a snapshot of the database of another reader: the same
-- in everything, but that it reads the snapshot.
snapshotReader :: DatabaseReader n -> DB -> IO (DatabaseReader n)
snapshotReader r snapshot = return r {db = snapshot, table = Nothing}

-- | Run an action with a reader of a snapshot of the database as it is now,
-- for reads that must see one moment. The reader must not be used after
-- the action returns: the snapshot is released then.
withSnapshotReader :: DatabaseReader n -> (DatabaseReader n -> IO a) -> IO a
withSnapshotReader r action = withSnapshot r.db $ \snapshot -> snapshotReader r snapshot >>= action
