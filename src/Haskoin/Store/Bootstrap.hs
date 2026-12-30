-- |
-- Module      : Haskoin.Store.Bootstrap
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The bootstrap: the database of a new store, built from the block and
-- undo files of its node, much faster than the import of every block.
-- @docs\/bootstrap.md@ is the description
-- for a reader; "Haskoin.Store.Prepare" decides when it runs.
--
-- = What it builds
--
-- The database that the import of every block from the genesis block
-- would leave, key for key ("Haskoin.Store.Logic"), up to the node's best
-- block when the bootstrap starts. The store then imports the blocks that
-- the node found meanwhile, as it imports every new block. A property test
-- compares the two databases (@Haskoin.Store.Bootstrap.EqualSpec@ of the
-- tests).
--
-- What the bootstrap writes is what an import writes, the places of each
-- block in the node's files too: the follower takes back a bootstrapped
-- block as it takes back one that it imported, from those files, however
-- deep ("Haskoin.Store.Follow"). So the bootstrap needs no margin below
-- the node's best block. Its check of the coins asks the node for the
-- block by its hash, which the node answers for a block that it has left
-- too ('Haskoin.Store.Bootstrap.Node.nodeCoinsOf'): a reorganisation
-- while the bootstrap runs does not stop it.
--
-- = How
--
-- No block is imported. Every block is read with its undo record, in no
-- order, on every core, and what it says goes to temporary files that are
-- sorted afterwards. Every table file of the database is then written
-- whole, from start to end, and the database takes the files in with no
-- compaction ("Haskoin.Store.Bootstrap.Table"):
--
-- 1. __The map__ of the node's files, up to the block where the
--    bootstrap ends ("Haskoin.Store.Bootstrap.Survey").
-- 2. __The scan__ ("Haskoin.Store.Settled.Build.Scan"): the rows of the
--    transactions in buckets by id, the spends in files by height, and,
--    for each block file, the outputs that pay an address (the fundings)
--    and the facts of each block.
-- 3. __The join__ ("Haskoin.Store.Settled.Build.Spenders"): the spender
--    of each output, in a flat file, and a bit for each unspent output.
-- 4. __The tables__: the transactions; the fundings, each with its
--    spender, spread to the buckets of their addresses, then the history
--    and the balance of each address ("Haskoin.Store.Bootstrap.Rows");
--    the spenders; the coins and the unspent outputs of each address,
--    read again from the block files ("Haskoin.Store.Bootstrap.Coins");
--    the blocks ("Haskoin.Store.Bootstrap.Blocks").
-- 5. __The check__ of the count and the amount of the coins against what
--    the node says of its own ('checkCoins'), before anything is written
--    to the database.
-- 6. __The load__: the table files into the database, then the tokens of
--    Bitcoin Cash ("Haskoin.Store.Bootstrap.Tokens"), the best block, and
--    the first block file that the follower watches.
--
-- The import indexes an output of the genesis block that pays an address;
-- the bootstrap does not, since no network has one (their genesis blocks
-- pay to a public key, which has no address here). A network whose
-- genesis block paid an address would stop the bootstrap at once, rather
-- than give a database that differs from the import's.
--
-- = What it assumes
--
-- The node keeps running. The blocks up to the end are on the drive once
-- the node has flushed its files, which it is asked to do before anything
-- is read ('Haskoin.Store.Bootstrap.Node.nodeFlush'); a node writes later
-- blocks after them, never over them. The store trusts the node for the
-- rules of the chain: what is checked is that the files are whole and
-- agree with each other, and that the coins are the node's.
--
-- A bootstrap is never resumed: one that stops leaves a marker, and the
-- next start deletes what it wrote ("Haskoin.Store.Prepare").
module Haskoin.Store.Bootstrap
  ( -- * For the store
    Settings (..),
    Bootstrapped (..),
    BootstrapFailed (..),
    bootstrap,

    -- * The build itself
    Build (..),
    build,

    -- * Memory
    bootstrapMemory,
  )
where

import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Exception (Exception (..), bracket, throwIO)
import Control.Monad (forM, forM_, unless, when)
import Data.Bits (popCount)
import Data.ByteString qualified as B
import Data.Either (isRight)
import Data.Foldable (toList)
import Data.IntMap.Strict qualified as IntMap
import Data.Serialize (encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Database.RocksDB (columnFamilies, ingestFilesCF)
import Database.RocksDB.Query (insertOp, writeBatch)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeight,
    Network (..),
    Tx (..),
    TxOut (..),
    genesisBlock,
    scriptToAddressBS,
  )
import Haskoin.Bitcoind.Rpc (ChainInfo (..), RpcConfig, call, getBlockHash, getBlockchainInfo)
import Haskoin.Store.BlockFiles (BlockReader, closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap.Blocks (blockTables)
import Haskoin.Store.Bootstrap.Coins
  ( Extracted (..),
    bucketsFor,
    coinTables,
    extractCoins,
    isBip30Unspendable,
  )
import Haskoin.Store.Bootstrap.Node (nodeCoinsOf, nodeFlush)
import Haskoin.Store.Bootstrap.Rows (addressTablesOf, spreadFile, txTables)
import Haskoin.Store.Bootstrap.Survey (Survey (..), describeSurveyError, pooled, surveyFolder)
import Haskoin.Store.Bootstrap.Table (Spread (..), TableOptions, familyTable, spenderTable)
import Haskoin.Store.Bootstrap.Tokens (chainTokens, tokenOps)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.BlockIndex (leftForGoodOps, settleBlockMode)
import Haskoin.Store.Database.Reader (DatabaseReader (..), productionSpanBits, withLayeredReader)
import Haskoin.Store.Database.Types (BestKey (..), BlockMode (..))
import Haskoin.Store.Database.Version (checkVersion)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap
  ( ChainBlock (..),
    LinkedBlock (..),
    Pairing (..),
    chainBlocks,
    chainTo,
    describeMapError,
  )
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Machine (giveBackFreeMemory, readMachine)
import Haskoin.Store.Settled.Build.Scan (Scanned (..), planOf, scanToFiles)
import Haskoin.Store.Settled.Build.Scan qualified as Scan
import Haskoin.Store.Settled.Build.ScanFiles
  ( Marker (..),
    RecordKind (..),
    ScanFolders (..),
    ScanSettings (..),
    bucketFile,
    factsFile,
    feesFile,
    fundingsFile,
    txsFile,
  )
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..), Plan (..))
import Haskoin.Store.Settled.Build.Spenders (describeSpendersFailure, spendersToFiles)
import Haskoin.Store.Settled.Build.SpendersFiles (blocksFile, spendersFile, unspentFile)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), blockAt, blocksTable)
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), hClose, openBinaryFile)
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | What the store gives a bootstrap.
data Settings = Settings
  { net :: !Network,
    -- | the node's folder, read in place
    shared :: !SharedFolder,
    -- | the node's RPC: its best block, the flush of its files, and its
    -- coins
    rpc :: !RpcConfig,
    -- | the folder of the database, which must be empty
    dbDir :: !FilePath,
    -- | the folder of the temporary files, deleted at the end
    buildDir :: !FilePath,
    -- | the options of the database, as the store opens it
    cached :: !Bool,
    processors :: !Int,
    logger :: !Logger
  }

-- | What a bootstrap built: its last block, and the count of its coins.
data Bootstrapped = Bootstrapped
  { height :: !BlockHeight,
    hash :: !BlockHash,
    coins :: !Int
  }
  deriving (Eq, Show)

-- | Why a bootstrap stopped, in words for the one who runs the store.
newtype BootstrapFailed = BootstrapFailed Text
  deriving (Show)

instance Exception BootstrapFailed

-- | Stops the bootstrap.
failed :: String -> IO a
failed = throwIO . BootstrapFailed . T.pack

-- | Builds the database of a store from the files of its node, up to its
-- best block, after the node flushed its files, with half the memory that
-- the system has available. The action is told each step. At its end it
-- gives back to the system the memory that @malloc@ holds free
-- ('giveBackFreeMemory'), so that the store does not keep it as long as it
-- serves. Throws t'BootstrapFailed'.
bootstrap :: Settings -> (Text -> IO ()) -> IO Bootstrapped
bootstrap s tell = do
  height <- (.blocks) <$> (call s.rpc getBlockchainInfo >>= either (failed . ("getblockchaininfo: " <>) . show) pure)
  when (height == 0) $ failed "the node's chain has the genesis block alone, and gives a bootstrap nothing to build"
  hash <- call s.rpc (getBlockHash height) >>= either (failed . ("getblockhash: " <>) . show) pure
  nodeFlush s.rpc >>= either (failed . ("the node did not flush its files: " <>)) pure
  machine <- readMachine s.processors Nothing
  build
    Build
      { net = s.net,
        shared = s.shared,
        end = hash,
        dbDir = s.dbDir,
        buildDir = s.buildDir,
        cached = s.cached,
        spanBits = productionSpanBits,
        processors = machine.processors,
        memory = bootstrapMemory machine,
        checkCoins = \h at ours -> (>>= agrees h ours) <$> nodeCoinsOf s.rpc at,
        tell
      }
    -- The build has let go of its tables and its files: what malloc holds
    -- free goes back to the system before the store follows its node
    <* giveBackFreeMemory
  where
    agrees h ours theirs
      | ours == theirs = Right ()
      | otherwise =
          Left $
            unwords
              [ "after block " <> show h <> " the block files hold " <> shown ours <> ", and the node says",
                shown theirs <> ": the files are damaged, or are not those of the node's chain"
              ]
    shown (count, amount) = show count <> " coins of " <> show amount <> " satoshis"

-- | The memory, in bytes, that the bootstrap plans with: what the machine
-- gives it, and no more than 1 GiB and 320 MiB for each processor, or
-- 4 GiB with fewer than 10 processors. With that each processor still
-- scans a file and reads ahead; more would only make fewer, larger
-- buckets ("Haskoin.Store.Settled.Build.ScanPlan").
bootstrapMemory :: Machine -> Int
bootstrapMemory machine =
  min machine.memory (max (4096 * mebibyte) (1024 * mebibyte + 320 * mebibyte * machine.processors))
  where
    mebibyte = 1024 * 1024

-- | What the build is given: what the bootstrap gives it, or a test that
-- has no node.
data Build = Build
  { net :: !Network,
    shared :: !SharedFolder,
    -- | the last block to build, which the node's files must hold
    end :: !BlockHash,
    dbDir :: !FilePath,
    buildDir :: !FilePath,
    cached :: !Bool,
    -- | the bits of a number that a row of a history leaves out
    -- ('Haskoin.Store.Database.Reader.spanBits'): those of the store that
    -- opens the database
    spanBits :: !Int,
    processors :: !Int,
    -- | the memory, in bytes, that the build may hold
    memory :: !Int,
    -- | The check of the count and the amount of the coins after the
    -- block of a height: 'Left' says why they are not the node's.
    checkCoins :: !(BlockHeight -> BlockHash -> (Int, Integer) -> IO (Either String ())),
    tell :: !(Text -> IO ())
  }

-- | Builds the database, as the head of the module says, with the node's
-- folder open for the time of the build.
build :: Build -> IO Bootstrapped
build b = bracket open closeBlockReader (buildWith b)
  where
    open = openNodeReader b.net b.shared.blocks >>= either (failed . displayException) pure

-- | The work of @build@, once the node's folder is open.
buildWith :: Build -> BlockReader -> IO Bootstrapped
buildWith b node = do
  when genesisPaysAddress $
    failed "the genesis block of this network pays an address, which the bootstrap does not index"
  removePathForcibly b.buildDir
  createDirectoryIfMissing True tables
  machine <- readMachine b.processors (Just b.memory)
  let settings = ScanSettings {folders, machine}
      cores = machine.processors
      -- The tasks that hold a bucket or a block file each, at once: the
      -- plan of the scan makes a bucket a share of the memory of one core
      atOnce = max 1 (min cores (machine.memory `div` (256 * 1024 * 1024)))
  b.tell "mapping the node's files"
  survey <- surveyFolder (2 * cores) node >>= either (failed . describeSurveyError) pure
  chainMap <- either (failed . describeMapError) pure (chainTo b.end survey.tree survey.pairing)
  let plan = planOf settings chainMap
  b.tell "scanning the blocks"
  scanned <-
    scanToFiles settings node chainMap survey.pairing.doubts (\_ -> pure ())
      >>= either (failed . Scan.describeFailure) pure
  let marker = scanned.marker
      top = marker.tipHeight
  b.tell "joining every spend with its output"
  _ <- spendersToFiles settings node marker chainMap (\_ -> pure ()) >>= either (failed . describeSpendersFailure) pure
  blocks <- either failed pure . blocksTable (fromIntegral top + 1) =<< B.readFile (blocksFile folders)
  entries <- forM [0 .. top] $ \h -> maybe (failed ("no entry for block " <> show h)) pure (blockAt blocks h)
  let firstOutputs = VS.fromList (map (.firstOutput) entries <> [fromIntegral marker.outputs])
      firstTxs = VS.fromList (map (fromIntegral . (.firstTx)) entries <> [fromIntegral marker.transactions])
      -- the chain, with the undo record that the scan settled for a block
      -- of a doubt
      chain = V.fromList [ChainBlock {block = c.block, undo = e.undo} | (c, e) <- zip (chainBlocks chainMap) entries]
      endHash = (V.last chain :: ChainBlock).block.hash
  b.tell "writing the transactions"
  txFiles <-
    txTables atOnce (options "tx") tables [bucketFile folders Txs n | n <- [0 .. VU.length marker.txCounts - 1]]
  b.tell "writing the history and the balance of each address"
  addressBuckets <- spread atOnce plan.keyBuckets chain firstOutputs firstTxs
  (addrTxFiles, balanceFiles) <-
    addressTablesOf
      atOnce
      (options "addr-tx", options "balance")
      (feesFile folders)
      firstTxs
      b.spanBits
      tables
      addressBuckets
  b.tell "writing the spender of each output"
  spenderFiles <- spenders atOnce marker firstOutputs firstTxs
  b.tell "reading the coins"
  bits <- B.readFile (unspentFile folders)
  let buckets = bucketsFor (B.foldl' (\n byte -> n + popCount byte) 0 bits)
  found <- extractCoins atOnce node blocks (txsFile folders) bits b.buildDir buckets (\_ _ -> pure ())
  b.tell "checking the coins with the node"
  b.checkCoins top endHash (found.coins, found.amount) >>= either failed pure
  b.tell "writing the coins and the unspent outputs of each address"
  (coins, unspentFiles, addrOutFiles) <-
    coinTables
      (cores, machine.memory)
      b.net
      (options "unspent", options "addr-out")
      b.buildDir
      (buckets, plan.keyBuckets)
      (\_ _ -> pure ())
  unless (coins == found.coins) . failed $ printf "%d coins were counted, and %d written" found.coins coins
  b.tell "writing the blocks"
  blockFiles <-
    blockTables b.net options tables chain (map (factsFile folders) (fileNumbers chain))
  b.tell "loading the tables into the database"
  let files =
        [("tx", f) | f <- txFiles]
          <> [("addr-tx", f) | f <- addrTxFiles]
          <> [("balance", f) | f <- balanceFiles]
          <> [("spender", f) | f <- spenderFiles]
          <> [("unspent", f) | f <- unspentFiles]
          <> [("addr-out", f) | f <- addrOutFiles]
          <> blockFiles
  withLayeredReader b.net 20 b.dbDir Nothing Nothing $ \db -> do
    checkVersion (const (pure ())) db
    settleBlockMode (const (pure ())) db (SharedFilesMode b.shared.blocks b.shared.index)
    let families = zip (map T.unpack db.familyNames) (columnFamilies db.db)
    unless (all ((`elem` map fst families) . fst) files) $ failed "a table file has no column family"
    forM_ families $ \(name, cf) -> do
      let these = [f | (n, f) <- files, n == name]
      unless (null these) (ingestFilesCF db.db cf True these)
    tokens <- chainTokens atOnce node blocks top bits
    mapM_ (writeBatch db.db) (chunksOf 20000 (tokenOps db.db tokens))
    writeBatch
      db.db
      [ insertOp BestKey endHash,
        -- the files that hold no block of the download window of the
        -- node below the end: the follower never reads them
        leftForGoodOps $
          minimum [c.block.place.file | c :: ChainBlock <- toList (V.drop (V.length chain - 1025) chain)]
      ]
  removePathForcibly b.buildDir
  pure Bootstrapped {height = top, hash = endHash, coins}
  where
    folders = ScanFolders {index = b.buildDir, build = b.buildDir </> "steps"}
    tables = b.buildDir </> "tables"
    options :: String -> TableOptions
    options name = maybe (error ("no column family " <> name)) id (familyTable b.cached name)
    fileNumbers :: V.Vector ChainBlock -> [Int]
    fileNumbers chain = IntMap.keys (byFile chain)
    byFile :: V.Vector ChainBlock -> IntMap.IntMap [BlockHeight]
    byFile chain = IntMap.fromListWith (<>) [(c.block.place.file, [c.block.height]) | c <- toList chain]
    -- The import writes an output of the genesis block that has an
    -- address under its address ('Haskoin.Store.Logic.addChainTx'), and
    -- the coins leave out the genesis block, which no node counts. No
    -- network has one: their genesis blocks pay to a public key.
    genesisPaysAddress =
      or [isRight (scriptToAddressBS b.net o.script) | tx <- (genesisBlock b.net).txs, o <- tx.outputs]
    -- The fundings of each block file, each with its spender, into the
    -- buckets of the addresses. The spenders of the outputs of the blocks
    -- of a file are one range of the file of spenders, read from start to
    -- end. Gives the paths of the buckets.
    spread atOnce count chain firstOutputs firstTxs = do
      let paths = [tables </> printf "addresses-%05d.dat" n | n <- [0 .. count - 1 :: Int]]
          -- the earlier of two coinbases with one id, which the later
          -- one replaced
          dropped =
            B.concat
              [ B.drop 1 (encode (BlockRef c.block.height 0))
              | c :: ChainBlock <- toList chain,
                isBip30Unspendable c.block.height c.block.hash
              ]
      handles <- forM paths $ \p -> openBinaryFile p WriteMode >>= newMVar
      _ <- pooled atOnce (IntMap.toList (byFile chain)) $ \(file, heights) -> do
        let first = firstOutputs VS.! fromIntegral (minimum heights)
            outputs = fromIntegral (firstOutputs VS.! (fromIntegral (maximum heights) + 1) - first)
        withFd (spendersFile folders) ReadOnly $ \fd -> withMemory (8 * outputs) $ \part -> do
          readAt (spendersFile folders) fd (8 * fromIntegral first) part (8 * outputs)
          let it =
                Spread
                  { partFirst = first,
                    part,
                    partOutputs = fromIntegral outputs,
                    firstOutputs,
                    firstTxs,
                    dropped,
                    buckets = fromIntegral count
                  }
          spreadFile it handles (fundingsFile folders file)
      forM_ handles (`withMVar` hClose)
      pure paths
    -- The spenders of each range of heights of the scan, from the part of
    -- the range in the file of spenders and the places of its
    -- transactions.
    spenders atOnce marker firstOutputs firstTxs = do
      let starts = VU.toList marker.heightRanges
          ranges = zip starts (drop 1 starts <> [marker.tipHeight + 1])
      fmap concat . pooled atOnce (zip [0 :: Int ..] ranges) $ \(n, (low, high)) -> do
        let slice v =
              VS.map (subtract (v VS.! fromIntegral low)) $
                VS.slice (fromIntegral low) (fromIntegral (high - low) + 1) v
            outputs = slice firstOutputs
            txs = slice firstTxs
            path = tables </> printf "spender-%05d.sst" n
            outputCount = fromIntegral (VS.last outputs)
            txCount = fromIntegral (VS.last txs)
        rows <-
          withFd (spendersFile folders) ReadOnly $ \fd -> withMemory (8 * outputCount) $ \part ->
            withFd (txsFile folders) ReadOnly $ \tfd -> withMemory (8 * txCount) $ \places -> do
              readAt
                (spendersFile folders)
                fd
                (8 * fromIntegral (firstOutputs VS.! fromIntegral low))
                part
                (8 * outputCount)
              readAt (txsFile folders) tfd (8 * fromIntegral (firstTxs VS.! fromIntegral low)) places (8 * txCount)
              spenderTable (options "spender") path part low txs outputs places firstTxs
        pure [path | rows > 0]

-- | A list in pieces of so many.
chunksOf :: Int -> [a] -> [[a]]
chunksOf n xs = case splitAt n xs of
  ([], _) -> []
  (some, rest) -> some : chunksOf n rest
