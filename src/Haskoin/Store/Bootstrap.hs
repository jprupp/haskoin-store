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
-- would leave, key for key ("Haskoin.Store.Database.Rocks.Logic"), up to the node's best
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

    -- * Into a sediment folder
    Folder (..),
    addressSeedTag,
    bootstrapFolder,
    buildFolder,
  )
where

import Control.Concurrent.MVar (newMVar, withMVar)
import Control.Exception (Exception (..), bracket, onException, throwIO)
import Control.Monad (forM, forM_, unless, when)
import Data.Bits (popCount)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Bytewise (encode)
import Data.Either (isRight)
import Data.Foldable (toList)
import Data.IntMap.Strict qualified as IntMap
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Database.RocksDB (columnFamilies, ingestFilesCF)
import Database.RocksDB.Query (insertOp, writeBatch)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeight,
    ChainFamily (..),
    KnownNetwork,
    Net,
    Network,
    Tx (..),
    TxOut (..),
    genesisBlock,
    scriptToAddressBS,
  )
import Haskoin.Bitcoind.Rpc (ChainInfo (..), RpcConfig, call, getBlockHash, getBlockchainInfo)
import Haskoin.Store.BlockFiles (BlockReader, closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap.Blocks (BlockArrays (..), blockArrays, blockTables)
import Haskoin.Store.Bootstrap.Coins
  ( Extracted (..),
    bucketsFor,
    coinRecordsOf,
    coinTables,
    extractCoins,
    isBip30Unspendable,
    loadAtOnce,
  )
import Haskoin.Store.Bootstrap.Node (nodeCoinsOf, nodeFlush)
import Haskoin.Store.Bootstrap.Rows
  ( addressRecordsOf,
    addressTablesOf,
    drainKeyBuckets,
    newKeyBuckets,
    putKeyed,
    spreadFile,
    txTables,
  )
import Haskoin.Store.Bootstrap.Survey (Survey (..), describeSurveyError, pooled, surveyFolder)
import Haskoin.Store.Bootstrap.Table (Spread (..), TableOptions, familyTable, spenderTable)
import Haskoin.Store.Bootstrap.Tokens (chainTokens, tokenOps, tokenRecords)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Rocks.BlockIndex (leftForGoodOps, settleBlockMode)
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), productionSpanBits, withLayeredReader)
import Haskoin.Store.Database.Rocks.TxSlots (slotsFile)
import Haskoin.Store.Database.Rocks.Version (checkVersion, currentVersion)
import Haskoin.Store.Database.Schema
  ( addressesName,
    blockModeTag,
    blocksName,
    coinsName,
    idsName,
    leftForGoodTag,
    spendersName,
    tokensName,
    txidsName,
    txsName,
    versionTag,
  )
import Haskoin.Store.Database.Schema qualified as Schema
import Haskoin.Store.Database.Types (BestKey (..), BlockMode (..))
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
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blocksTable)
import Sediment.Build (Finish (..), abandon, addIndex, addRun, commit, create, pathOf)
import Sediment.Schema (StepId (..))
import Sediment.Seeded (Seed, keyed128, newSeed, seedHex)
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode, WriteMode), hClose, hFileSize, openBinaryFile, withBinaryFile)
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | What the store gives a bootstrap.
data Settings (n :: Net) = Settings
  { net :: !(Network n),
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
bootstrap :: (KnownNetwork n) => Settings n -> (Text -> IO ()) -> IO Bootstrapped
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
        memory = machine.memory,
        checkCoins = \h at ours -> (>>= agreesWithNode h ours) <$> nodeCoinsOf s.rpc at,
        tell
      }
    -- The build has let go of its tables and its files: what malloc holds
    -- free goes back to the system before the store follows its node
    <* giveBackFreeMemory

-- | What the build is given: what the bootstrap gives it, or a test that
-- has no node.
data Build (n :: Net) = Build
  { net :: !(Network n),
    shared :: !SharedFolder,
    -- | the last block to build, which the node's files must hold
    end :: !BlockHash,
    dbDir :: !FilePath,
    buildDir :: !FilePath,
    cached :: !Bool,
    -- | the bits of a number that a row of a history leaves out
    -- ('Haskoin.Store.Database.Rocks.Reader.spanBits'): those of the store that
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
build :: (KnownNetwork n) => Build n -> IO Bootstrapped
build b = bracket open closeBlockReader (buildWith b)
  where
    open = openNodeReader b.net b.shared.blocks >>= either (failed . displayException) pure

-- | What the scan and the join of a build give the tables.
data Front (n :: Net) = Front
  { -- | the tasks that hold a bucket or a block file each, at once
    atOnce :: !Int,
    cores :: !Int,
    memory :: !Int,
    -- | the buckets of the addresses
    keyBuckets :: !Int,
    marker :: !Marker,
    top :: !BlockHeight,
    blocks :: !Blocks,
    -- | the number of the first output and the first transaction of each
    -- height, then the counts of the chain
    firstOutputs :: !(VS.Vector Word64),
    firstTxs :: !(VS.Vector Word64),
    -- | the chain, with the undo record that the scan settled for a block
    -- of a doubt
    chain :: !(V.Vector ChainBlock),
    endHash :: !BlockHash
  }

-- | Maps the node's files, scans the chain up to the end into files, and
-- joins every spend with its output.
scanFront :: forall n. (KnownNetwork n) => Build n -> BlockReader n -> IO (Front n)
scanFront b node = do
  when genesisPaysAddress $
    failed "the genesis block of this network pays an address, which the bootstrap does not index"
  removePathForcibly b.buildDir
  createDirectoryIfMissing True (tablesOf b)
  machine <- readMachine b.processors (Just b.memory)
  let settings = ScanSettings {folders = foldersOf b, machine}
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
  blocks <- either failed pure . blocksTable (fromIntegral top + 1) =<< B.readFile (blocksFile (foldersOf b))
  entries <- forM [0 .. top] $ \h -> maybe (failed ("no entry for block " <> show h)) pure (blockAt blocks h)
  let chain = V.fromList [ChainBlock {block = c.block, undo = e.undo} | (c, e) <- zip (chainBlocks chainMap) entries]
  pure
    Front
      { atOnce,
        cores,
        memory = machine.memory,
        keyBuckets = plan.keyBuckets,
        marker,
        top,
        blocks,
        firstOutputs = VS.fromList (map (.firstOutput) entries <> [fromIntegral marker.outputs]),
        firstTxs = VS.fromList (map (fromIntegral . (.firstTx)) entries <> [fromIntegral marker.transactions]),
        chain,
        endHash = (V.last chain :: ChainBlock).block.hash
      }
  where
    -- The import writes an output of the genesis block that has an
    -- address under its address ('Haskoin.Store.Database.Rocks.Logic.addChainTx'), and
    -- the coins leave out the genesis block, which no node counts. No
    -- network has one: their genesis blocks pay to a public key.
    genesisPaysAddress =
      or [isRight (scriptToAddressBS @n o.script) | tx <- (genesisBlock @n).txs, o <- tx.outputs]

-- | The work of @build@, once the node's folder is open.
buildWith :: forall n. (KnownNetwork n) => Build n -> BlockReader n -> IO Bootstrapped
buildWith b node = do
  Front {atOnce, cores, memory, keyBuckets, marker, top, blocks, firstOutputs, firstTxs, chain, endHash} <- scanFront b node
  b.tell "writing the transactions"
  txFiles <-
    txTables atOnce (options "tx") tables [bucketFile folders Txs n | n <- [0 .. VU.length marker.txCounts - 1]]
  b.tell "writing the history and the balance of each address"
  addressBuckets <- spreadAddresses b atOnce keyBuckets chain firstOutputs firstTxs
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
      (loadAtOnce cores memory)
      b.net
      (options "unspent", options "addr-out")
      b.buildDir
      (buckets, keyBuckets)
      (\_ _ -> pure ())
  unless (coins == found.coins) . failed $ printf "%d coins were counted, and %d written" found.coins coins
  b.tell "writing the blocks"
  blockFiles <-
    createDirectoryIfMissing True b.dbDir
      >> blockTables b.net options tables (slotsFile b.dbDir) chain (map (factsFile folders) (fileNumbers chain))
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
    writeBatch db.db [insertOp BestKey endHash, leftForGoodOps (leftForGood chain)]
  removePathForcibly b.buildDir
  pure Bootstrapped {height = top, hash = endHash, coins}
  where
    folders = foldersOf b
    tables = tablesOf b
    options :: String -> TableOptions
    options name = maybe (error ("no column family " <> name)) id (familyTable b.cached name)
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

-- | The folders of the scan of a build.
foldersOf :: Build n -> ScanFolders
foldersOf b = ScanFolders {index = b.buildDir, build = b.buildDir </> "steps"}

-- | The folder of the tables and buckets of a build.
tablesOf :: Build n -> FilePath
tablesOf b = b.buildDir </> "tables"

-- | The numbers of the block files that hold the chain.
fileNumbers :: V.Vector ChainBlock -> [Int]
fileNumbers chain = IntMap.keys (byFile chain)

-- | The heights of the chain in each block file.
byFile :: V.Vector ChainBlock -> IntMap.IntMap [BlockHeight]
byFile chain = IntMap.fromListWith (<>) [(c.block.place.file, [c.block.height]) | c <- toList chain]

-- | The first block file that holds a block of the download window of
-- the node below the end: the files below it hold none, and the
-- follower never reads them.
leftForGood :: V.Vector ChainBlock -> Int
leftForGood chain = minimum [c.block.place.file | c :: ChainBlock <- toList (V.drop (V.length chain - 1025) chain)]

-- | The fundings of each block file, each with its spender, into the
-- buckets of the addresses. The spenders of the outputs of the blocks of
-- a file are one range of the file of spenders, read from start to end.
-- Gives the paths of the buckets.
spreadAddresses :: Build n -> Int -> Int -> V.Vector ChainBlock -> VS.Vector Word64 -> VS.Vector Word64 -> IO [FilePath]
spreadAddresses b atOnce count chain firstOutputs firstTxs = do
  let paths = [tablesOf b </> printf "addresses-%05d.dat" n | n <- [0 .. count - 1 :: Int]]
      folders = foldersOf b
      -- the earlier of two coinbases with one id, which the later one
      -- replaced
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

-------------------------------------------------------------------------------
-- Into a sediment folder
-------------------------------------------------------------------------------

-- | What the build of a sediment folder takes beyond a t'Build', whose
-- @dbDir@ is the folder.
data Folder = Folder
  { -- | the seed of the address keys, kept in the tag 'addressSeedTag'
    seed :: !Seed,
    -- | the steps that a fold leaves in the recent layer: the @keep@ of
    -- the options that the store opens the folder with
    keep :: !Int
  }

-- | The tag of the manifest that holds the seed of the address keys, in
-- hex ('Sediment.Seeded.seedHex'). The bootstrap makes a seed of its own:
-- the builder of the folder does not tell the seed that it made.
addressSeedTag :: ByteString
addressSeedTag = "address-seed"

-- | Like 'bootstrap', into a sediment folder (@dbDir@, which has no
-- manifest), up to 100 blocks below the node's best block, so that the
-- follower takes the last ones as steps that it can take back, with a
-- new seed.
bootstrapFolder :: (KnownNetwork n) => Int -> Settings n -> (Text -> IO ()) -> IO Bootstrapped
bootstrapFolder keep s tell = do
  best <- (.blocks) <$> (call s.rpc getBlockchainInfo >>= either (failed . ("getblockchaininfo: " <>) . show) pure)
  when (best <= 100) $ failed "the node's chain has 100 blocks or fewer, and gives a bootstrap nothing to build"
  hash <- call s.rpc (getBlockHash (best - 100)) >>= either (failed . ("getblockhash: " <>) . show) pure
  nodeFlush s.rpc >>= either (failed . ("the node did not flush its files: " <>)) pure
  machine <- readMachine s.processors Nothing
  seed <- newSeed
  buildFolder
    Folder {seed, keep}
    Build
      { net = s.net,
        shared = s.shared,
        end = hash,
        dbDir = s.dbDir,
        buildDir = s.buildDir,
        cached = s.cached,
        spanBits = productionSpanBits,
        processors = machine.processors,
        memory = machine.memory,
        checkCoins = \h at ours -> (>>= agreesWithNode h ours) <$> nodeCoinsOf s.rpc at,
        tell
      }
    <* giveBackFreeMemory

-- | Builds a sediment folder ("Haskoin.Store.Database.Schema") as the
-- steps of the blocks up to the end leave it, folded: the arrays of the
-- blocks, the transactions and their ids, the index of the ids, the
-- spenders, and the runs of the addresses, the coins and, on Bitcoin
-- Cash, the tokens. The coins are checked before the commit, which
-- writes the manifest of generation 0 at the end block; a build that
-- fails leaves no manifest.
buildFolder :: (KnownNetwork n) => Folder -> Build n -> IO Bootstrapped
buildFolder f b = bracket open closeBlockReader (folderWith f b)
  where
    open = openNodeReader b.net b.shared.blocks >>= either (failed . displayException) pure

-- | The work of 'buildFolder', once the node's folder is open.
folderWith :: forall n. (KnownNetwork n) => Folder -> Build n -> BlockReader n -> IO Bootstrapped
folderWith f b node = do
  Front {atOnce, keyBuckets, marker, top, blocks, firstOutputs, firstTxs, chain, endHash} <- scanFront b node
  let txCount = fromIntegral marker.transactions :: Word64
      outputCount = fromIntegral marker.outputs :: Word64
      cashTokens = b.net.chain == BitcoinCash
  createDirectoryIfMissing True b.dbDir
  builder <- create b.dbDir (Schema.tables cashTokens) >>= either (failed . ("the folder: " <>) . show) pure
  flip onException (abandon builder) $ do
    b.tell "writing the blocks"
    let txidsPath = tables </> "txids.dat"
    blockArrays
      b.net
      BlockArrays
        { blocks = pathOf builder blocksName,
          txs = pathOf builder txsName,
          ids = pathOf builder idsName,
          txids = txidsPath
        }
      chain
      firstOutputs
      (map (factsFile folders) (fileNumbers chain))
    addIndex builder txidsName [txidsPath]
    b.tell "writing the spender of each output"
    spenderSlots (spendersFile folders) (pathOf builder spendersName) outputCount
    b.tell "writing the history and the balance of each address"
    addressBuckets <- spreadAddresses b atOnce keyBuckets chain firstOutputs firstTxs
    fees <- B.readFile (feesFile folders)
    addresses <- newKeyBuckets tables "address-records"
    addressRecordsOf atOnce keyed fees firstTxs b.spanBits addresses addressBuckets
    _ <- intoRun builder addressesName (drainKeyBuckets addresses)
    b.tell "reading the coins"
    bits <- B.readFile (unspentFile folders)
    let buckets = bucketsFor (B.foldl' (\n byte -> n + popCount byte) 0 bits)
    found <- extractCoins atOnce node blocks (txsFile folders) bits b.buildDir buckets (\_ _ -> pure ())
    b.tell "writing the coins"
    coinRecords <- newKeyBuckets tables "coin-records"
    coins <- coinRecordsOf atOnce b.net keyed firstTxs b.buildDir buckets (putKeyed coinRecords)
    unless (coins == found.coins) . failed $ printf "%d coins were counted, and %d written" found.coins coins
    _ <- intoRun builder coinsName (drainKeyBuckets coinRecords)
    when cashTokens $ do
      b.tell "writing the tokens"
      tokens <- chainTokens atOnce node blocks top bits
      records <- either failed pure (tokenRecords keyed firstTxs tokens)
      _ <- intoRun builder tokensName (\put -> mapM_ (uncurry put) records >> pure (length records))
      pure ()
    b.tell "checking the coins with the node"
    b.checkCoins top endHash (found.coins, found.amount) >>= either failed pure
    b.tell "writing the manifest"
    commit
      builder
      Finish
        { step = StepId {height = top, hash = encode endHash},
          keep = f.keep,
          counts =
            [ (blocksName, fromIntegral top + 1),
              (txsName, txCount),
              (idsName, txCount),
              (spendersName, outputCount)
            ],
          bounds = [(spendersName, txCount)],
          tags =
            [ (versionTag, B8.pack (show currentVersion)),
              (blockModeTag, hexOf (encode (SharedFilesMode b.shared.blocks b.shared.index))),
              (leftForGoodTag, B8.pack (show (leftForGood chain))),
              (addressSeedTag, seedHex f.seed)
            ]
        }
      >>= either (failed . ("the folder: " <>) . show) pure
    removePathForcibly b.buildDir
    pure Bootstrapped {height = top, hash = endHash, coins}
  where
    folders = foldersOf b
    tables = tablesOf b
    keyed = keyed128 f.seed
    hexOf = B8.pack . concatMap (printf "%02x") . B.unpack
    -- the records of a run, given in the order of their keys
    intoRun builder name fill = do
      (put, end) <- addRun builder name
      fill put <* end

-- | The table of the spenders of a folder from the file of the join: each
-- record with its numbers most significant byte first
-- ('Haskoin.Store.Database.Records.encodeSpender'), and an output that
-- nothing spends an empty slot, all @ff@. A million records at a time.
spenderSlots :: FilePath -> FilePath -> Word64 -> IO ()
spenderSlots from to count =
  withBinaryFile from ReadMode $ \input -> withBinaryFile to WriteMode $ \output -> do
    size <- hFileSize input
    unless (size == 8 * fromIntegral count) $
      failed ("the file of the spenders has " <> show size <> " bytes, for " <> show count <> " outputs")
    let go = do
          chunk <- B.hGet input (8 * 1024 * 1024)
          unless (B.null chunk) $ do
            B.hPut output (B.concat [turn (B.take 8 (B.drop at chunk)) | at <- [0, 8 .. B.length chunk - 8]])
            go
    go
  where
    turn r
      | B.take 4 r == B.replicate 4 0xff = B.replicate 8 0xff
      | otherwise = B.reverse (B.take 4 r) <> B.reverse (B.drop 4 r)

-- | Whether the coins of the block files are the node's.
agreesWithNode :: BlockHeight -> (Int, Integer) -> (Int, Integer) -> Either String ()
agreesWithNode h ours theirs
  | ours == theirs = Right ()
  | otherwise =
      Left $
        unwords
          [ "after block " <> show h <> " the block files hold " <> shown ours <> ", and the node says",
            shown theirs <> ": the files are damaged, or are not those of the node's chain"
          ]
  where
    shown (count, amount) = show count <> " coins of " <> show amount <> " satoshis"

-- | A list in pieces of so many.
chunksOf :: Int -> [a] -> [[a]]
chunksOf n xs = case splitAt n xs of
  ([], _) -> []
  (some, rest) -> some : chunksOf n rest
