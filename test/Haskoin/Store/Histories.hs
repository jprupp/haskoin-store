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
    openWith,
    openSettling,
    foldAll,
    tablesOf,

    -- * Folders as a start finds them
    settledFolder,
    stampVersion,
    stampTag,
    stampFormat,
    manifestWord,
    rocksFolder,

    -- * Blocks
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
import Control.Monad (forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Bytewise (BigEndian (..), encode)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Word (Word32, Word64)
import Haskoin (Block (..), BlockHash, ChainFamily (..), KnownNetwork, Network, Tx, btcRegTest, genesisBlock, headerHash)
import Haskoin.Store.BlockFiles (BlockReader (..), closeBlockReader, openNodeReader)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Folder (Folder (..), FolderOptions (..), Held (..), storeOptions, withHeld)
import Haskoin.Store.Database.Logic (genesisPlaces, importBlockAt, initBest, takeBack, writerFolder)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), withStoreReader)
import Haskoin.Store.Database.Schema (addressesName, coinsName, spendersName, tokensName, txsName, versionTag)
import Haskoin.Store.Integration.BlockWriter
  ( ChainWriter,
    maxBlockFileSize,
    newChainWriter,
    writeChainBlock,
    writeRecords,
  )
import Haskoin.Store.Prepared (ImportException)
import Haskoin.Store.TestBlocks (nextBlock)
import Sediment qualified as S
import Sediment.Manifest (versionOf)
import Sediment.Manifest.Typed (Manifest (..), decodeManifest, encodeManifest)
import Sediment.Names (manifestName)
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec (shouldSatisfy)

-- | 'openWith' the settings of the store.
openLayered :: Network n -> FilePath -> (DatabaseReader n -> IO a) -> IO a
openLayered = openWith storeOptions

-- | Open a database as the store does, with these settings and a folder of
-- block files of a made-up node beside it, which 'mine' writes and the
-- database reads, and which is removed when the action ends.
openWith :: FolderOptions -> Network n -> FilePath -> (DatabaseReader n -> IO a) -> IO a
openWith opts net dir action =
  withStoreReader net (net.chain == BitcoinCash) 32 dir opts Nothing $ \db -> do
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

-- | 'openWith' settings that write each block to the files but the newest
-- one, when 'foldAll' is run.
openSettling :: Network n -> FilePath -> (DatabaseReader n -> IO a) -> IO a
openSettling = openWith FolderOptions {keep = 1, foldEvery = 1, joinAbove = 1024 * 1024}

-- | Write the blocks past those kept to the files of the folder, until
-- there are none.
foldAll :: DatabaseReader n -> IO ()
foldAll db =
  S.maintain (writerFolder db).sediment >>= \case
    Left e -> fail (show e)
    Right S.Idle -> return ()
    Right _ -> foldAll db

-- | Make a folder of the store with a few blocks of regtest in its files.
settledFolder :: FilePath -> IO ()
settledFolder dir =
  openSettling btcRegTest dir $ \db -> do
    startChain db
    mapM_ (\_ -> mine db []) [1 .. 3 :: Int]
    foldAll db

-- | Write another version of the store in the manifest of a folder that has
-- one, as a release of that version leaves it.
stampVersion :: FilePath -> Word32 -> IO ()
stampVersion dir v = stampTag dir (B8.pack (show v))

-- | Write this text as the version of the store in the manifest of a
-- folder that has one: a number as a release leaves it, or what no release
-- writes.
stampTag :: FilePath -> ByteString -> IO ()
stampTag dir text = do
  manifest <- B.readFile path >>= either (fail . show) return . decodeManifest
  lookup versionTag manifest.tags `shouldSatisfy` isJust
  let tags = [(k, if k == versionTag then text else t) | (k, t) <- manifest.tags]
  either fail (B.writeFile path) (encodeManifest manifest {tags = tags})
  where
    path = dir </> manifestName

-- | Write another version of the format in the first line of the manifest
-- of a folder that has one, as a release with another sediment leaves it.
stampFormat :: FilePath -> Int -> IO ()
stampFormat dir v = do
  bytes <- B.readFile path
  versionOf manifestWord bytes `shouldSatisfy` isJust
  B.writeFile path (manifestWord <> " " <> B8.pack (show v) <> B8.dropWhile (/= '\n') bytes)
  where
    path = dir </> manifestName

-- | The word that starts a manifest of sediment, before the version of its
-- format.
manifestWord :: ByteString
manifestWord = "sediment-manifest"

-- | A folder with files of the names that a RocksDB database has.
rocksFolder :: FilePath -> IO ()
rocksFolder dir = do
  createDirectoryIfMissing True dir
  B.writeFile (dir </> "CURRENT") "MANIFEST-000005\n"
  forM_ ["MANIFEST-000005", "000004.log", "000009.sst", "IDENTITY", "LOCK", "OPTIONS-000007"] $ \name ->
    B.writeFile (dir </> name) "of RocksDB"

-- | The writers of the block files of the databases that 'openWith'
-- opened, by folder: how 'mine' finds where to write a block of a
-- database, which knows only the reader of its files. Changed
-- atomically: the tests that open databases run side by side.
{-# NOINLINE writers #-}
writers :: IORef (Map FilePath ChainWriter)
writers = unsafePerformIO (newIORef Map.empty)

-- | Import a block on the best block, with the rules of the network given:
-- written to the block files of the database first, if 'openWith' gave it
-- some, and imported with its places. A block that spends a coin that the
-- files do not have, which a test of a refused block makes, is written
-- without undo data.
importWritten ::
  (KnownNetwork n) =>
  Network n ->
  DatabaseReader n ->
  Block n ->
  BlockNode ->
  IO (Either ImportException ())
importWritten net db block node = do
  known <- readIORef writers
  places <- case (\bf -> Map.lookup bf.path known) =<< db.blockFiles of
    Nothing -> return (genesisPlaces net)
    Just w ->
      try (writeChainBlock w node.height block) >>= \case
        Right places -> return places
        Left (_ :: SomeException) -> writeRecords w block Nothing
  void <$> importBlockAt db {net = net} block node places

-- | Give a new database its genesis block.
startChain :: (KnownNetwork n) => DatabaseReader n -> IO ()
startChain db = initBest db >>= either (fail . show) return

-- | Import a block with these transactions on the best block, and give its
-- hash.
mine :: (KnownNetwork n) => DatabaseReader n -> [Tx n] -> IO BlockHash
mine db txs = do
  (block, node) <- blockOnBest db txs
  importWritten db.net db block node >>= either (fail . show) return
  return (headerHash block.header)

-- | The next block, with these transactions.
blockOnBest :: DatabaseReader n -> [Tx n] -> IO (Block n, BlockNode)
blockOnBest db txs = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  parent <- Q.getBlock db best >>= maybe (fail "no data for the best block") return
  return (nextBlock parent.height parent.header txs)

-- | Take the best block back.
revert :: DatabaseReader n -> IO ()
revert db = do
  best <- Q.getBestBlock db >>= maybe (fail "no best block") return
  takeBack db best >>= either (fail . show) (const (return ()))

-- | 'startChain' for a database that reads block files: the genesis block
-- is written to the files of a made-up node first
-- ("Haskoin.Store.Integration.BlockWriter"), and imported with its places,
-- as the follower imports the blocks of a node's files.
startChainIn :: forall n. (KnownNetwork n) => ChainWriter -> DatabaseReader n -> IO ()
startChainIn w db = do
  let genesis = genesisBlock @n
  places <- writeChainBlock w 0 genesis
  importBlockAt db genesis (genesisNode db.net) places >>= either (fail . show) (void . return)

-- | 'mine' for a database that reads block files, as 'startChainIn'.
mineIn :: (KnownNetwork n) => ChainWriter -> DatabaseReader n -> [Tx n] -> IO BlockHash
mineIn w db txs = do
  (block, node) <- blockOnBest db txs
  places <- writeChainBlock w node.height block
  importBlockAt db block node places >>= either (fail . show) (void . return)
  return (headerHash block.header)

-- | The records of the tables of the folder, by table, in its newest view:
-- what the import of a block adds and a revert takes out. Not the records
-- of the blocks, which hold where the node's files have them, nor the
-- index of the txids, whose order is not one of its keys.
tablesOf :: DatabaseReader n -> IO [(ByteString, [(ByteString, ByteString)])]
tablesOf db = withHeld folder db.net db.spanBits db.metrics $ \held -> do
  let v = held.view
      made = maybe (fail "no such table") return
      array name = do
        t <- made (S.arrayTable folder.sediment name)
        rows <- mapM (\i -> S.element v t i 1) (upTo (S.count v t))
        return (name, zip (map numbered [0 ..]) rows)
      slotted name = do
        t <- made (S.slotsTable folder.sediment name)
        rows <- S.slot v t 0 (fromIntegral (S.slotCount v t))
        return (name, [(numbered i, r) | (i, Just r) <- zip [0 ..] rows])
      sorted name = do
        next <- made (S.runTable folder.sediment name) >>= \t -> S.range v t ""
        let go = next >>= maybe (return []) (\row -> (row :) <$> go)
        (name,) <$> go
  (<>)
    <$> sequence [array txsName, slotted spendersName]
    <*> mapM sorted ([addressesName, coinsName] <> [tokensName | folder.cashTokens])
  where
    folder = writerFolder db
    upTo n = if n == 0 then [] else [0 .. n - 1]
    numbered :: Word64 -> ByteString
    numbered = encode . BigEndian
