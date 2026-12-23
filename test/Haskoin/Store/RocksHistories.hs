-- | Databases in RocksDB for tests, and blocks to put in them: what the tests
-- of the RocksDB database share, and those that compare it with the sediment
-- folder. Those of the store use "Haskoin.Store.Histories".
--
-- The database holds no transaction: it reads them in the node's files
-- ("Haskoin.Store.Database.Rocks.Bodies"). So a database of 'openLayered' comes
-- with a folder of block files of a made-up node, and 'mine' writes each
-- block there before it imports it with its places, as the follower
-- imports a node's blocks. The genesis block of 'startChain' is not
-- written: the store reads its one transaction from the constants.
module Haskoin.Store.RocksHistories
  ( -- * Databases
    openLayered,
    openOlder,
    dump,
    allFamilies,

    -- * Blocks
    run,
    startChain,
    mine,
    importWritten,
    revert,

    -- * Blocks in block files
    startChainIn,
    mineIn,
  )
where

import Control.Exception (SomeException, finally, throwIO, try)
import Control.Monad (void)
import Data.ByteString (ByteString)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Database.RocksDB
  ( ColumnFamily,
    Config (..),
    columnFamilies,
    iterEntry,
    iterFirst,
    iterNext,
    withIter,
    withIterCF,
  )
import Haskoin (Block (..), BlockHash, KnownNetwork, Network, Tx, genesisBlock, headerHash)
import Haskoin.Store.BlockFiles (BlockReader (..), closeBlockReader, openNodeReader)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Rocks.Logic (importBlock, importBlockAt, initBest, revertBlock)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader
  ( DatabaseReader (..),
    layeredFamilyConfig,
    mergeGuardFamily,
    tokenFamilyConfig,
    withLayeredReader,
    withReader,
  )
import Haskoin.Store.Database.Rocks.Writer (Writer, runWriterReport)
import Haskoin.Store.Integration.BlockWriter
  ( ChainWriter,
    maxBlockFileSize,
    newChainWriter,
    writeChainBlock,
    writeRecords,
  )
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Prepared (ImportException)
import Haskoin.Store.TestBlocks (nextBlock)
import System.Directory (removePathForcibly)
import System.IO.Unsafe (unsafePerformIO)

-- | Open a database as the store does, with a folder of block files of a
-- made-up node beside it, which 'mine' writes and the database reads,
-- and which is removed when the action ends.
openLayered :: Network n -> FilePath -> (DatabaseReader n -> IO a) -> IO a
openLayered net dir action =
  withLayeredReader net 32 dir Nothing Nothing $ \db -> do
    let folder = dir <> "-blocks"
    writer <- newChainWriter net folder maxBlockFileSize
    files <- openNodeReader net folder >>= either throwIO return
    atomicModifyIORef' writers (\known -> (Map.insert folder writer known, ()))
    -- the folder is beside the database's, which its caller removes: it
    -- goes with the database
    action db {blockFiles = Just files}
      `finally` ( closeBlockReader files
                    >> atomicModifyIORef' writers (\known -> (Map.delete folder known, ()))
                    >> removePathForcibly folder
                )

-- | The writers of the block files of the databases that 'openLayered'
-- opened, by folder: how 'mine' finds where to write a block of a
-- database, which knows only the reader of its files. Changed
-- atomically: the tests that open databases run side by side.
{-# NOINLINE writers #-}
writers :: IORef (Map FilePath ChainWriter)
writers = unsafePerformIO (newIORef Map.empty)

-- | Import a block on the best block: written to the block files of the
-- database first, if 'openLayered' gave it some, and imported with its
-- places. A block that spends a coin that the files do not have, which a
-- test of a refused block makes, is written without undo data.
importWritten ::
  (KnownNetwork n) =>
  Network n ->
  DatabaseReader n ->
  Block n ->
  BlockNode ->
  IO (Either ImportException ())
importWritten net db block node = do
  known <- readIORef writers
  case (\bf -> Map.lookup bf.path known) =<< db.blockFiles of
    Nothing -> runAs net db (\w -> void (importBlock w block node))
    Just w -> do
      places <-
        try (writeChainBlock w node.height block) >>= \case
          Right places -> return places
          Left (_ :: SomeException) -> writeRecords w block Nothing
      runAs net db (\wr -> void (importBlockAt wr block node places))

-- | Open a database as an older store did: without merge operators, without
-- the column family that keeps such a store out, and without those of the
-- tokens. It is how the tests make a database that such a store left, and how
-- they try what such a store would do to a newer one.
openOlder :: Network n -> FilePath -> (DatabaseReader n -> IO a) -> IO a
openOlder net dir =
  withReader older (\_ -> return ()) net 32 dir Nothing Nothing
  where
    older cached =
      [ (name, config {mergeOperator = Nothing})
      | (name, config) <- layeredFamilyConfig cached,
        name /= mergeGuardFamily,
        name `notElem` map fst (tokenFamilyConfig cached)
      ]

-- | Run a batch of writes, and give what it returned, or the reason why it
-- wrote nothing.
run :: (KnownNetwork n) => DatabaseReader n -> (Writer n -> IO a) -> IO (Either ImportException a)
run db = runAs db.net db

-- | Give a new database its genesis block.
startChain :: (KnownNetwork n) => DatabaseReader n -> IO ()
startChain db = run db initBest >>= either (fail . show) return

-- | 'run' with the rules of the chain run with other constants of the
-- network of the database (the type is the same): the blocks are those of
-- the database, and the scripts are read with the constants given.
runAs ::
  forall n a.
  (KnownNetwork n) =>
  Network n ->
  DatabaseReader n ->
  (Writer n -> IO a) ->
  IO (Either ImportException a)
runAs net db = try . fmap fst . runWriterReport net (db :: DatabaseReader n) {net = net} quiet
  where
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

-- | Import a block with these transactions on the best block, and give its
-- hash.
mine :: (KnownNetwork n) => DatabaseReader n -> [Tx n] -> IO BlockHash
mine db txs = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  parent <- Q.getBlock db best >>= maybe (fail "no data for the best block") return
  let (block, node) = nextBlock parent.height parent.header txs
  importWritten db.net db block node >>= either (fail . show) return
  return (headerHash block.header)

-- | Revert the best block.
revert :: (KnownNetwork n) => DatabaseReader n -> IO ()
revert db = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  run db (`revertBlock` best) >>= either (fail . show) return

-- | 'startChain' for a database that reads block files: the genesis block
-- is written to the files of a made-up node first
-- ("Haskoin.Store.Integration.BlockWriter"), and imported with its places,
-- as the follower imports the blocks of a node's files.
startChainIn :: forall n. (KnownNetwork n) => ChainWriter -> DatabaseReader n -> IO ()
startChainIn w db = do
  let genesis = genesisBlock @n
  places <- writeChainBlock w 0 genesis
  run db (\wr -> importBlockAt wr genesis (genesisNode db.net) places) >>= either (fail . show) (void . return)

-- | 'mine' for a database that reads block files, as 'startChainIn'.
mineIn :: (KnownNetwork n) => ChainWriter -> DatabaseReader n -> [Tx n] -> IO BlockHash
mineIn w db txs = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  parent <- Q.getBlock db best >>= maybe (fail "no data for the best block") return
  let (block, node) = nextBlock parent.height parent.header txs
  places <- writeChainBlock w node.height block
  run db (\wr -> importBlockAt wr block node places) >>= either (fail . show) (void . return)
  return (headerHash block.header)

-- | Every key and value of a column family.
dump :: DatabaseReader n -> ColumnFamily -> IO [(ByteString, ByteString)]
dump db cf = withIterCF db.db cf $ \iter -> iterFirst iter >> go iter
  where
    go iter =
      iterEntry iter >>= \case
        Nothing -> return []
        Just e -> iterNext iter >> (e :) <$> go iter

-- | Every key and value of every column family, the default one too, with
-- the name of each family.
allFamilies :: DatabaseReader n -> IO [(Text, [(ByteString, ByteString)])]
allFamilies db = do
  defaults <- withIter db.db (\iter -> iterFirst iter >> go iter)
  named <- mapM (\(name, cf) -> (name,) <$> dump db cf) (zip db.familyNames (columnFamilies db.db))
  return (("default", defaults) : named)
  where
    go iter =
      iterEntry iter >>= \case
        Nothing -> return []
        Just e -> iterNext iter >> (e :) <$> go iter
