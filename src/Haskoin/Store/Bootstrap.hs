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
-- The folder that the import of every block from the genesis block would
-- leave, folded ("Haskoin.Store.Database.Schema"), up to the block that it
-- is given as its end. The store then imports the blocks above it, as it
-- imports every new block. A property test compares the two folders
-- (@Haskoin.Store.Bootstrap.EqualSpec@ of the tests).
--
-- What the bootstrap writes is what an import writes, the places of each
-- block in the node's files too. But all of it is in the files of the
-- database, and the follower takes back only blocks whose steps are in
-- memory, 100 at most ("Haskoin.Store.Database.Folder"). So a bootstrapped
-- block is never taken back, and "Haskoin.Store.Prepare" ends the bootstrap
-- 100 blocks below the node's best block: the import of those makes the
-- steps. The check of the coins asks the node for the block by its hash,
-- which the node answers for a block that it has left too
-- ('Haskoin.Store.Bootstrap.Node.nodeCoinsOf'): a reorganisation while the
-- bootstrap runs does not stop it.
--
-- = How
--
-- No block is imported. Every block is read with its undo record, in no
-- order, on every core, and what it says goes to temporary files that are
-- sorted afterwards. Every file of the folder is then written whole, from
-- start to end:
--
-- 1. __The map__ of the node's files, up to the block where the
--    bootstrap ends ("Haskoin.Store.Bootstrap.Survey").
-- 2. __The scan__ ("Haskoin.Store.Settled.Build.Scan"): the rows of the
--    transactions in buckets by id, the spends in files by height, and,
--    for each block file, the outputs that pay an address (the fundings),
--    what the coins need besides (the kept outputs), and the facts of each
--    block.
-- 3. __The join__ ("Haskoin.Store.Settled.Build.Spenders"): the spender
--    of each output, in a flat file that becomes the table of the spenders
--    of the folder as it is, and a bit for each unspent output.
-- 4. __The files__: the arrays of the blocks and the transactions, and the
--    index of the ids ("Haskoin.Store.Bootstrap.Blocks"); the
--    fundings, each with its spender, spread to the buckets of their
--    addresses, and those that nothing spends made coins
--    ("Haskoin.Store.Bootstrap.Coins"); the history and the balance of each
--    address ("Haskoin.Store.Bootstrap.Rows"); the coins; the tokens of
--    Bitcoin Cash ("Haskoin.Store.Bootstrap.Tokens").
-- 5. __The check__ of the count and the amount of the coins against what
--    the node says of its own ('checkCoins').
-- 6. __The manifest__, which makes the files a folder: the end block, and
--    the first block file that the follower watches.
--
-- The import indexes an output of the genesis block that pays an address;
-- the bootstrap does not, since no network has one (their genesis blocks
-- pay to a public key, which has no address here). A network whose
-- genesis block paid an address would stop the bootstrap at once, rather
-- than give a database that differs from the import's.
--
-- = The memory of the build
--
-- Every phase plans within a budget @M@: the memory that the machine
-- gives, and at most 1 GiB and 320 MiB for each processor
-- ('folderMemory'). With @P@ processors, @B@ bytes of bits of the unspent
-- outputs (an eighth of a byte for each output of the chain), and 1 MiB
-- = 2^20 bytes, the phases hold:
--
-- * The scan: 256 MiB, 60 bytes for each block, and the files in memory
--   with the buffers of each scan
--   ("Haskoin.Store.Settled.Build.ScanPlan"): up to @M@.
-- * The join: @B@, 16 bytes for each block, and the ranges sorted at once
--   ("Haskoin.Store.Settled.Build.SpendersPlan"): up to @M@.
-- * The blocks and the transactions: a task holds a file of facts, about
--   10 MB on Bitcoin, and as much again; @P@ tasks at most, up to @M@.
-- * The index of the ids: 4 × 64 MiB (@I@). One thread builds it, beside the
--   spread, the addresses and the coins, which share @M - I@.
-- * The spread of the addresses: each task holds a block file's fundings,
--   packed and unpacked, with 64 bytes more for each output of the file, its kept outputs, and
--   8 MiB of coins that wait to be written. The tasks are @P@ at most, and
--   one waits for its room.
-- * The addresses: the buckets at work share @M - I@, and are @P@ at most. One
--   takes 160 bytes for each record of 28, and 6 MiB: 189 MiB for a
--   bucket of 32 MiB. A larger bucket, of an address with millions of
--   outputs, waits for its room; one that needs more than that runs alone,
--   above the plan. The run compresses 4 MiB for each besides.
-- * The coins: the same, with 80 MiB for a bucket of 32 MiB.
--
-- So the peak is that of the scan and the join: at most
-- @min M (1 GiB + P × 320 MiB)@. For Bitcoin, estimated at 1.4 billion
-- transactions, 3.5 billion outputs (@B@ = 440 MB; the disk estimate of
-- docs\/bootstrap.md is a higher one) and 2.5 billion history rows, on 24 processors:
--
-- +-----------------+-------------+-----------+--------+
-- | allowed, @I@ in | scan, join  | addresses | coins  |
-- +=================+=============+===========+========+
-- | 4 GB            | 4.0 GB      | 4.0 GB    | 2.3 GB |
-- +-----------------+-------------+-----------+--------+
-- | 8 GB            | 8.0 GB      | 5.1 GB    | 2.3 GB |
-- +-----------------+-------------+-----------+--------+
-- | 16 GB           | 9.1 GB      | 5.1 GB    | 2.3 GB |
-- +-----------------+-------------+-----------+--------+
--
-- The tokens of Bitcoin Cash are the exception: they are in memory whole
-- ("Haskoin.Store.Bootstrap.Tokens").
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
    bootstrapFolder,

    -- * The build itself
    Build (..),
    Folder (..),
    buildFolder,

    -- * Memory
    folderMemory,
  )
where

import Control.Concurrent.Async (concurrently)
import Control.Concurrent.MVar (newMVar)
import Control.Exception (Exception (..), bracket, finally, onException, throwIO)
import Control.Monad (forM, when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Bytewise (encode)
import Data.Either (isRight)
import Data.Foldable (toList)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word64)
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
import Haskoin.Store.Bootstrap.Blocks (BlockArrays (..), blockArrays)
import Haskoin.Store.Bootstrap.Coins (CoinFiles (..), Coins (..), fileCoins, plainCoinSize)
import Haskoin.Store.Bootstrap.KeyBuckets
  ( KeyBuckets,
    keyBucketParts,
    keyBucketsFor,
    keyWriterMemory,
    newKeyBuckets,
    withKeyWriter,
  )
import Haskoin.Store.Bootstrap.Node (nodeCoinsOf, nodeFlush)
import Haskoin.Store.Bootstrap.Rows
  ( addressBucketBytes,
    addressBucketsFor,
    addressParts,
    spreadFile,
  )
import Haskoin.Store.Bootstrap.Spread (Spread (..), addressRecordSize, fundingSize)
import Haskoin.Store.Bootstrap.Survey (Survey (..), describeSurveyError, surveyFolder)
import Haskoin.Store.Bootstrap.Tokens (chainTokens, tokenRecords)
import Haskoin.Store.Database.Reader (productionSpanBits)
import Haskoin.Store.Database.Records (txNumber32, txRecordSize)
import Haskoin.Store.Database.Schema
  ( addressesName,
    blockModeTag,
    blocksName,
    coinsKeySize,
    coinsName,
    leftForGoodTag,
    spendersName,
    tokensName,
    txidsName,
    txsName,
    versionTag,
  )
import Haskoin.Store.Database.Schema qualified as Schema
import Haskoin.Store.Database.Types (BlockMode (..))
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
import Haskoin.Store.Settled.Build.Scan (Scanned (..), describeCost, describePlan, planOf, scanToFiles)
import Haskoin.Store.Settled.Build.Scan qualified as Scan
import Haskoin.Store.Settled.Build.ScanFiles
  ( Marker (..),
    ScanFolders (..),
    ScanSettings (..),
    factsFile,
    fundingsFile,
    keptFile,
    scriptsFile,
    spendsFile,
    txIdsFile,
    txsFile,
  )
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..), reservedFiles)
import Haskoin.Store.Settled.Build.Spenders (describeSpendersFailure, spendersToFiles)
import Haskoin.Store.Settled.Build.SpendersFiles
  ( blocksFile,
    spendersFile,
    unspentFile,
  )
import Haskoin.Store.Settled.Build.Tasks (inThreads, newRoom, withRoom)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blocksTable)
import Haskoin.Store.Settled.Files.Spenders (spenderSize)
import Sediment.Build (Finish (..), abandon, addIndexWith, addRun, addRunParts, commit, create, pathOf, seedOf)
import Sediment.Schema (StepId (..))
import Sediment.Seeded (keyed128)
import System.Directory (createDirectoryIfMissing, getFileSize, removeFile, removePathForcibly, renameFile)
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), hClose, openBinaryFile)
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
    -- | the folder of the database, which has no manifest
    dbDir :: !FilePath,
    -- | the folder of the temporary files, on the drive of the database,
    -- deleted at the end
    buildDir :: !FilePath,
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

-- | What the build is given: what the bootstrap gives it, or a test that
-- has no node.
data Build (n :: Net) = Build
  { net :: !(Network n),
    shared :: !SharedFolder,
    -- | the last block to build, which the node's files must hold
    end :: !BlockHash,
    dbDir :: !FilePath,
    -- | the folder of the temporary files, on the drive of @dbDir@
    buildDir :: !FilePath,
    -- | the bits of a number that a row of a history leaves out
    -- ("Haskoin.Store.Database.Schema"): those of the store that opens the
    -- folder
    spanBits :: !Int,
    processors :: !Int,
    -- | the memory, in bytes, that the build may hold
    memory :: !Int,
    -- | The check of the count and the amount of the coins after the
    -- block of a height: 'Left' says why they are not the node's.
    checkCoins :: !(BlockHeight -> BlockHash -> (Int, Integer) -> IO (Either String ())),
    tell :: !(Text -> IO ())
  }

-- | What the scan and the join of a build give the files of the folder.
data Front (n :: Net) = Front
  { cores :: !Int,
    memory :: !Int,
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
  b.tell "mapping the node's files"
  survey <- surveyFolder (2 * cores) node >>= either (failed . describeSurveyError) pure
  chainMap <- either (failed . describeMapError) pure (chainTo b.end survey.tree survey.pairing)
  b.tell ("scanning the blocks: " <> describePlan (planOf settings chainMap))
  scanned <-
    scanToFiles settings node chainMap survey.pairing.doubts (\_ -> pure ())
      >>= either (failed . Scan.describeFailure) pure
  mapM_ (b.tell . describeCost) scanned.cost
  let marker = scanned.marker
      top = marker.tipHeight
  b.tell "joining every spend with its output"
  -- A file that no step reads again is deleted, so that the system has its
  -- pages and the drive its room for the files that follow
  let joined range = removeFile (spendsFile settings.folders range)
  _ <- spendersToFiles settings node marker chainMap joined >>= either (failed . describeSpendersFailure) pure
  mapM_ removeFile [txIdsFile settings.folders, txsFile settings.folders]
  blocks <- either failed pure . blocksTable (fromIntegral top + 1) =<< B.readFile (blocksFile (foldersOf b))
  entries <- forM [0 .. top] $ \h -> maybe (failed ("no entry for block " <> show h)) pure (blockAt blocks h)
  let chain = V.fromList [ChainBlock {block = c.block, undo = e.undo} | (c, e) <- zip (chainBlocks chainMap) entries]
  pure
    Front
      { cores,
        memory = machine.memory,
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
    -- address under its address ("Haskoin.Store.Database.Step"), and
    -- the coins leave out the genesis block, which no node counts. No
    -- network has one: their genesis blocks pay to a public key.
    genesisPaysAddress =
      or [isRight (scriptToAddressBS @n o.script) | tx <- (genesisBlock @n).txs, o <- tx.outputs]

-- | The folders of the scan of a build.
foldersOf :: Build n -> ScanFolders
foldersOf b = ScanFolders {index = b.buildDir, build = b.buildDir </> "steps"}

-- | The folder of the buckets of a build.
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
-- buckets of the addresses, and those that nothing spends into the buckets
-- of the coins. The spenders of the outputs of the blocks of a file are one
-- range of the table of the spenders, read from start to end. Gives the paths
-- of the buckets of the addresses, and the count and the amount of the
-- coins, with those that have no address.
spreadAddresses ::
  Build n ->
  -- | the keyed hash of the folder's seed
  (B.ByteString -> B.ByteString) ->
  -- | the block files at once
  Int ->
  -- | the memory, in bytes, that they share
  Int ->
  -- | the buckets
  Int ->
  V.Vector ChainBlock ->
  VS.Vector Word64 ->
  VS.Vector Word64 ->
  -- | the @txs@ table and the @spenders@ table
  FilePath ->
  FilePath ->
  KeyBuckets ->
  IO ([FilePath], Coins)
spreadAddresses b keyed cores memory count chain firstOutputs firstTxs txs spenders coinBuckets = do
  let paths = [tablesOf b </> printf "addresses-%05d.dat" n | n <- [0 .. count - 1 :: Int]]
      folders = foldersOf b
      largestBlock = VS.foldl' max 0 (VS.zipWith (\from to -> fromIntegral (to - from)) firstTxs (VS.drop 1 firstTxs))
  -- the handles are closed on every exit, an exception too
  opened <- newIORef []
  let open p = do
        h <- openBinaryFile p WriteMode
        modifyIORef' opened (h :)
        newMVar h
      closeAll = readIORef opened >>= mapM_ hClose
  handles <- forM paths open `onException` closeAll
  room <- newRoom memory
  found <-
    inThreads
      cores
      (IntMap.toList (byFile chain))
      (const (pure ()))
      ($ ())
      ( \() (file, heights) -> do
          let first = firstOutputs VS.! fromIntegral (minimum heights)
              from height = firstOutputs VS.! fromIntegral height
              outputs = fromIntegral (from (maximum heights + 1) - first)
              -- the range also has the outputs of blocks in other files
              own = fromIntegral (sum [from (height + 1) - from height | height <- heights])
          sizes <- mapM getFileSize [fundingsFile folders file, keptFile folders file, scriptsFile folders file]
          -- An output pays an address at most once: its funding and the
          -- address record in its two orders. Then the files that are read
          -- whole, and the coins that wait to be written
          let held =
                spenderSize * outputs
                  + (fundingSize + 2 * addressRecordSize) * own
                  + fromIntegral (sum sizes)
                  + txRecordSize * largestBlock
                  + keyWriterMemory
          withRoom room (min memory held) . withMemory (spenderSize * outputs) $ \part -> do
            withFd spenders ReadOnly $ \fd ->
              readAt spenders fd (spenderSize * fromIntegral first) part (spenderSize * outputs)
            let it =
                  Spread
                    { partFirst = first,
                      part,
                      partOutputs = fromIntegral outputs,
                      firstOutputs,
                      firstTxs,
                      keyed
                    }
                files =
                  CoinFiles
                    { txs,
                      kept = keptFile folders file,
                      scripts = scriptsFile folders file,
                      largestBlock,
                      hashOf = \height -> (chain V.! fromIntegral height).block.hash
                    }
            withKeyWriter coinBuckets $ \put ->
              spreadFile it handles (fundingsFile folders file) (fileCoins it files put)
      )
      `finally` closeAll
  pure (paths, found)

-- | What the build of a sediment folder takes beyond a t'Build', whose
-- @dbDir@ is the folder.
data Folder = Folder
  { -- | the steps that a fold leaves in the recent layer: the @keep@ of
    -- the options that the store opens the folder with
    keep :: !Int
  }

-- | Builds the folder of a store from the files of its node, up to 100
-- blocks below the node's best block, so that the follower takes the last
-- ones as steps that it can take back, after the node flushed its files.
-- It plans with a part of the memory that the system has available
-- ('folderMemory'). The action is told each step. At its end it gives back
-- to the system the memory that @malloc@ holds free ('giveBackFreeMemory'),
-- so that the store does not keep it as long as it serves. The address
-- keys use the seed of the folder's manifest ('seedOf'). Throws
-- t'BootstrapFailed'.
bootstrapFolder :: (KnownNetwork n) => Int -> Settings n -> (Text -> IO ()) -> IO Bootstrapped
bootstrapFolder keep s tell = do
  best <- (.blocks) <$> (call s.rpc getBlockchainInfo >>= either (failed . ("getblockchaininfo: " <>) . show) pure)
  when (best <= 100) $ failed "the node's chain has 100 blocks or fewer, and gives a bootstrap nothing to build"
  hash <- call s.rpc (getBlockHash (best - 100)) >>= either (failed . ("getblockhash: " <>) . show) pure
  nodeFlush s.rpc >>= either (failed . ("the node did not flush its files: " <>)) pure
  machine <- readMachine s.processors Nothing
  buildFolder
    Folder {keep}
    Build
      { net = s.net,
        shared = s.shared,
        end = hash,
        dbDir = s.dbDir,
        buildDir = s.buildDir,
        spanBits = productionSpanBits,
        processors = machine.processors,
        memory = folderMemory machine,
        checkCoins = \h at ours -> (>>= agreesWithNode h ours) <$> nodeCoinsOf s.rpc at,
        tell
      }
    <* giveBackFreeMemory

-- | The memory, in bytes, that the build of a sediment folder plans with:
-- what the machine gives it, and no more than 1 GiB and 320 MiB for each
-- processor. With that each processor still scans a file, and some files
-- are read ahead; more would only hold more files that wait and larger
-- buffers ("Haskoin.Store.Settled.Build.ScanPlan"). On 24 processors it is 8.5 GiB.
folderMemory :: Machine -> Int
folderMemory machine = min machine.memory (1024 * mebibyte + 320 * mebibyte * machine.processors)

-- | The records of an index that are sorted in memory at once, in bytes.
-- The library takes about three times that.
indexPart :: Int
indexPart = 64 * mebibyte

-- | The memory, in bytes, that the build of the index of the ids takes:
-- that of a part, and the buffers of its files.
indexMemory :: Int
indexMemory = 4 * indexPart

-- | The most files that the build of the index has open for a chain of so many
-- transactions: one for each part, whose records take 12 bytes each, and the
-- parts are a power of two.
indexFiles :: Word64 -> Int
indexFiles transactions = 1 + 2 * 12 * fromIntegral transactions `div` indexPart

mebibyte :: Int
mebibyte = 1024 * 1024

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
  Front {cores, memory, marker, top, blocks, firstOutputs, firstTxs, chain, endHash} <- scanFront b node
  let txCount = fromIntegral marker.transactions :: Word64
      outputCount = fromIntegral marker.outputs :: Word64
      cashTokens = b.net.chain == BitcoinCash
  -- Refused before anything is written: the last number is the largest
  either failed (const (pure ())) (txNumber32 (txCount - 1))
  createDirectoryIfMissing True b.dbDir
  builder <- create b.dbDir (Schema.tables cashTokens) >>= either (failed . ("the folder: " <>) . show) pure
  flip onException (abandon builder) $ do
    let keyed = keyed128 (seedOf builder)
    -- The join wrote the table of the spenders as it is, on the same drive
    renameFile (spendersFile folders) (pathOf builder spendersName)
    b.tell "writing the blocks"
    let txidsPath = tables </> "txids.dat"
        facts = [(factsFile folders file, sum (map txsAt heights)) | (file, heights) <- IntMap.toList (byFile chain)]
        txsAt height = (chain V.! fromIntegral height).block.txCount
    blockArrays
      cores
      memory
      b.net
      BlockArrays
        { blocks = pathOf builder blocksName,
          txs = pathOf builder txsName,
          txids = txidsPath
        }
      chain
      firstOutputs
      facts
    mapM_ (removeFile . fst) facts
    b.tell "writing the history and the balance of each address"
    machine <- readMachine cores (Just memory)
    let recordBytes = addressRecordSize * marker.fundings
        addressBucketCount = addressBucketsFor bucketFiles recordBytes
        bucketFiles = machine.openFiles - reservedFiles cores - indexFiles txCount
        -- What the tasks share while the index is built beside them
        beside = max 1 (memory - indexMemory)
    -- Every input spends an output, but those of the coinbases. At most: an
    -- output with no address has no record
    let unspent = marker.outputs - (marker.inputs - (fromIntegral top + 1))
    scriptBytes <- sum <$> mapM (fmap fromIntegral . getFileSize . scriptsFile folders) (fileNumbers chain)
    coinBuckets <-
      newKeyBuckets
        tables
        "coins"
        (coinsKeySize, plainCoinSize)
        (keyBucketsFor addressBucketBytes (plainCoinSize * unspent + scriptBytes))
    -- The index takes one thread for long, and nothing before the commit
    -- needs it
    (found, ()) <-
      concurrently
        ( do
            (addressBuckets, found) <-
              spreadAddresses
                b
                keyed
                cores
                beside
                addressBucketCount
                chain
                firstOutputs
                firstTxs
                (pathOf builder txsName)
                (pathOf builder spendersName)
                coinBuckets
            addressParts b.spanBits addressBuckets >>= addRunParts builder addressesName cores beside
            b.tell "writing the coins"
            keyBucketParts coinBuckets >>= addRunParts builder coinsName cores beside
            pure found
        )
        (addIndexWith indexPart builder txidsName [txidsPath] <* removeFile txidsPath)
    when cashTokens $ do
      b.tell "writing the tokens"
      bits <- B.readFile (unspentFile folders)
      -- A task holds a block with its undo record as values: 256 MiB each
      tokens <- chainTokens (max 1 (min cores (memory `div` (256 * mebibyte)))) node blocks top bits
      records <- either failed pure (tokenRecords keyed firstTxs tokens)
      (put, end) <- addRun builder tokensName
      mapM_ (uncurry put) records <* end
    b.tell "checking the coins with the node"
    b.checkCoins top endHash (found.count, toInteger found.amount) >>= either failed pure
    b.tell "writing the manifest"
    commit
      builder
      Finish
        { step = StepId {height = top, hash = encode endHash},
          keep = f.keep,
          counts =
            [ (blocksName, fromIntegral top + 1),
              (txsName, txCount),
              (spendersName, outputCount)
            ],
          bounds = [(spendersName, txCount)],
          tags =
            [ (versionTag, B8.pack (show Schema.storeVersion)),
              (blockModeTag, hexOf (encode (SharedFilesMode b.shared.blocks b.shared.index))),
              (leftForGoodTag, B8.pack (show (leftForGood chain)))
            ]
        }
      >>= either (failed . ("the folder: " <>) . show) pure
    removePathForcibly b.buildDir
    pure Bootstrapped {height = top, hash = endHash, coins = found.count}
  where
    folders = foldersOf b
    tables = tablesOf b
    hexOf = B8.pack . concatMap (printf "%02x") . B.unpack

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
