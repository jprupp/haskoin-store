-- | Databases for tests, and blocks to put in them: what the tests of the
-- database, of the block import and of the views share. The database holds
-- the chain alone; the mempool is the pool of the fleet, in Redis.
--
-- The database holds no transaction: it reads them in the node's files
-- ("Haskoin.Store.Database.Bodies"). So a database of 'openLayered' comes
-- with a folder of block files of a made-up node, and 'mine' writes each
-- block there before it imports it with its places, as the follower
-- imports a node's blocks. The genesis block of 'startChain' is not
-- written: the store reads its one transaction from the constants.
module Haskoin.Store.Histories
  ( -- * Databases
    openLayered,
    openOlder,
    dump,
    allFamilies,

    -- * Blocks
    run,
    startChain,
    startChainAs,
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
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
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
import Haskoin (Block (..), BlockHash, Network, Tx, genesisBlock, headerHash)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    layeredFamilyConfig,
    mergeGuardFamily,
    tokenFamilyConfig,
    withLayeredReader,
    withReader,
  )
import Haskoin.Store.Database.Writer (Writer, runWriterReport)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.BlockFiles (BlockReader (..), closeBlockReader, openNodeReader)
import Haskoin.Store.Integration.BlockWriter
  ( ChainWriter,
    maxBlockFileSize,
    newChainWriter,
    writeChainBlock,
    writeRecords,
  )
import Haskoin.Store.Logic (ImportException, importBlock, importBlockAt, initBest, revertBlock)
import Haskoin.Store.TestBlocks (nextBlock)
import System.Directory (removePathForcibly)
import System.IO.Unsafe (unsafePerformIO)

-- | Open a database as the store does, with a folder of block files of a
-- made-up node beside it, which 'mine' writes and the database reads,
-- and which is removed when the action ends.
openLayered :: Network -> FilePath -> (DatabaseReader -> IO a) -> IO a
openLayered net dir action =
  withLayeredReader net 32 dir Nothing Nothing $ \db -> do
    let folder = dir <> "-blocks"
    writer <- newChainWriter net folder maxBlockFileSize
    files <- openNodeReader net folder >>= either throwIO return
    modifyIORef' writers (Map.insert folder writer)
    -- the folder is beside the database's, which its caller removes: it
    -- goes with the database
    action db {blockFiles = Just files}
      `finally` (closeBlockReader files >> modifyIORef' writers (Map.delete folder) >> removePathForcibly folder)

-- | The writers of the block files of the databases that 'openLayered'
-- opened, by folder: how 'mine' finds where to write a block of a
-- database, which knows only the reader of its files.
{-# NOINLINE writers #-}
writers :: IORef (Map FilePath ChainWriter)
writers = unsafePerformIO (newIORef Map.empty)

-- | Import a block on the best block: written to the block files of the
-- database first, if 'openLayered' gave it some, and imported with its
-- places. A block that spends a coin that the files do not have, which a
-- test of a refused block makes, is written without undo data.
importWritten :: Network -> DatabaseReader -> Block -> BlockNode -> IO (Either ImportException ())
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

-- | Open a database as a store of database version 22 did: without merge
-- operators, without the column family that is there since version 23 to
-- keep such a store out, and without those of the tokens, since version
-- 24. It is how the tests make a database that such a store left, and how
-- they try what such a store would do to a newer one.
openOlder :: Network -> FilePath -> (DatabaseReader -> IO a) -> IO a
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
run :: DatabaseReader -> (Writer -> IO a) -> IO (Either ImportException a)
run db = try . fmap fst . runWriterReport db.net db quiet
  where
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

-- | Give a new database its genesis block.
startChain :: DatabaseReader -> IO ()
startChain db = startChainAs db.net db

-- | 'startChain' with the rules of the chain run as on another network.
startChainAs :: Network -> DatabaseReader -> IO ()
startChainAs net db = runAs net db initBest >>= either (fail . show) return

-- | 'run' with the rules of the chain run as on another network: the
-- blocks are those of the network of the database, and the scripts are
-- read as on the other. With Bitcoin Cash without its CashAddr prefix, an
-- output that holds tokens has no address and no tokens, as in a store of
-- database version 23, which read scripts with haskoin-core 2.0.
runAs :: Network -> DatabaseReader -> (Writer -> IO a) -> IO (Either ImportException a)
runAs net db = try . fmap fst . runWriterReport net (db :: DatabaseReader) {net = net} quiet
  where
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

-- | Import a block with these transactions on the best block, and give its
-- hash.
mine :: DatabaseReader -> [Tx] -> IO BlockHash
mine db txs = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  parent <- Q.getBlock db best >>= maybe (fail "no data for the best block") return
  let (block, node) = nextBlock parent.height parent.header txs
  importWritten db.net db block node >>= either (fail . show) return
  return (headerHash block.header)

-- | Revert the best block.
revert :: DatabaseReader -> IO ()
revert db = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  run db (`revertBlock` best) >>= either (fail . show) return

-- | 'startChain' for a database that reads block files: the genesis block
-- is written to the files of a made-up node first
-- ("Haskoin.Store.Integration.BlockWriter"), and imported with its places,
-- as the follower imports the blocks of a node's files.
startChainIn :: ChainWriter -> DatabaseReader -> IO ()
startChainIn w db = do
  let genesis = genesisBlock db.net
  places <- writeChainBlock w 0 genesis
  run db (\wr -> importBlockAt wr genesis (genesisNode db.net) places) >>= either (fail . show) (void . return)

-- | 'mine' for a database that reads block files, as 'startChainIn'.
mineIn :: ChainWriter -> DatabaseReader -> [Tx] -> IO BlockHash
mineIn w db txs = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  parent <- Q.getBlock db best >>= maybe (fail "no data for the best block") return
  let (block, node) = nextBlock parent.height parent.header txs
  places <- writeChainBlock w node.height block
  run db (\wr -> importBlockAt wr block node places) >>= either (fail . show) (void . return)
  return (headerHash block.header)

-- | Every key and value of a column family.
dump :: DatabaseReader -> ColumnFamily -> IO [(ByteString, ByteString)]
dump db cf = withIterCF db.db cf $ \iter -> iterFirst iter >> go iter
  where
    go iter =
      iterEntry iter >>= \case
        Nothing -> return []
        Just e -> iterNext iter >> (e :) <$> go iter

-- | Every key and value of every column family, the default one too, with
-- the name of each family.
allFamilies :: DatabaseReader -> IO [(Text, [(ByteString, ByteString)])]
allFamilies db = do
  defaults <- withIter db.db (\iter -> iterFirst iter >> go iter)
  named <- mapM (\(name, cf) -> (name,) <$> dump db cf) (zip db.familyNames (columnFamilies db.db))
  return (("default", defaults) : named)
  where
    go iter =
      iterEntry iter >>= \case
        Nothing -> return []
        Just e -> iterNext iter >> (e :) <$> go iter
