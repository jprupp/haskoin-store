-- |
-- Module      : Haskoin.Store.Bootstrap
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The bootstrap build of a store: from the blocks of a node, read where
-- the node keeps them or taken into block files of the store, to its
-- settled files and its set of coins in the database at one height,
-- checked, with every core at work and nothing that depends on the order
-- of the blocks. @docs\/bootstrap.md@ is the description for a reader;
-- this is the summary for one of the code.
--
-- = The steps
--
-- 1. __The files__: a node's folder on this machine is read in place, and
--    nothing is copied (@docs\/shared-files.md@); the REST interface of a
--    node ("Haskoin.Store.Bootstrap.Rest") fills block files of the
--    store's own.
-- 2. __The settled files__ ("Haskoin.Store.Settled.Build.FirstBuild"): the
--    map of the chain of the store's files, the scan of every block with
--    its undo record, the join of every spend with the output that it
--    spends, the file of transaction ids and the address file. The chain
--    ends at the __end height__: the best block of the files less a margin,
--    pinned by the first start.
-- 3. __The coins__ ("Haskoin.Store.Bootstrap.Coins"): the outputs that the
--    join left unspent, read from the block files, counted with their
--    amounts. They start beside the last step of the settled files, the
--    address file, when the memory holds both (@coinsBeside@).
-- 3b. __The flush__, for a node's folder read in place: the node runs
--    while the steps read its files, and a node that starts again can
--    write over records that it had not flushed. So the stamp of its block
--    index ("Haskoin.Store.Node.Watch") is kept at the first start, read
--    again after the settled files, and once more after the node was made
--    to flush: the same instance from the first to the last, and a flush
--    after the steps read the files, or the bootstrap stops. Every block
--    that the steps read is then on the drive where the node keeps it.
-- 4. __The check__: the count of the coins and their amount against what
--    the node answers to @gettxoutsetinfo@ for that height, if the caller
--    can ask it ("Haskoin.Store.Bootstrap.Node"). A difference stops the
--    bootstrap, and every file stays for a look.
-- 5. __The load__: the coins into the database, the place of every block
--    into the index of "Haskoin.Store.Database.BlockIndex", and where the
--    blocks are (a @BlockMode@ of "Haskoin.Store.Database.Types"). For files of
--    the store's own: every block of the files, with the sizes of the
--    files. For a node's folder: the blocks of the chain up to the end
--    height only; those above come to the tip layer from the node, and
--    are folded once the node flushed their places.
-- 6. __The hand-over__: one small file, written last, that says what the
--    next phase starts from, a t'HandOver'. With it, a start does nothing.
--
-- Each step ends with a marker, written when its files are on the drive,
-- and a start runs the first step that has none. The folder of the
-- temporary files is the caller's, and is removed at the end.
--
-- = What the next phase receives
--
-- The tip layer, which follows the chain from the end height, is not part
-- of this module. It starts from a t'HandOver':
--
-- * the end height and its block;
-- * the settled files of the manifest in the folder of the index;
-- * the coins after that block in the database, with their count, their
--   amount and whether the node confirmed them;
-- * for files of the store's own, every block of the files, those above
--   the end height too, in the block index, so that the blocks from there
--   to the tip of the node are read from the files; for a node's folder,
--   the blocks up to the end height. The node judged every block: the
--   store checks none.
module Haskoin.Store.Bootstrap
  ( -- * Running one
    Settings (..),
    Source (..),
    bootstrap,

    -- * What it tells
    Event (..),
    StepName (..),
    Cost (..),
    Counters (..),
    readCounters,
    costSince,

    -- * What it leaves
    HandOver (..),
    Confirmed (..),
    handOverPath,
    readHandOver,
    encodeHandOver,
    decodeHandOver,

    -- * Why it stops
    Failure (..),
    describeFailure,
  )
where

import Control.Concurrent.Async (wait, waitEither, withAsync)
import Control.Concurrent.MVar (MVar, isEmptyMVar, newEmptyMVar, newMVar, readMVar, tryPutMVar, withMVar)
import Control.Exception
  ( IOException,
    SomeAsyncException,
    SomeException,
    displayException,
    fromException,
    throwIO,
    try,
  )
import Control.Monad (forM, forM_, unless, when)
import Data.Bits (popCount)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Serialize qualified as S
import Data.Text.Encoding qualified as TE
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Database.RocksDB.Query (insertOp, insertOpCF, writeBatch)
import GHC.Conc (getNumCapabilities)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( BlockHash,
    BlockHeader (..),
    BlockHeight,
    Network (..),
    blockHashToHex,
    hexToBlockHash,
  )
import Haskoin.Store.BlockFiles (FileInfo (..))
import Haskoin.Store.Attempt (Attempt, attempt, failWith, mapFailure, orFail, runAttempt)
import Haskoin.Store.Attempt qualified as Attempt
import Haskoin.Store.Bootstrap.Coins
import Haskoin.Store.Bootstrap.Rest (RestNode, fetchToFiles, restMarker)
import Haskoin.Store.Bootstrap.Spent (Mismatch, describeMismatch, findMismatches)
import Haskoin.Store.Bootstrap.Tokens (chainTokens, tokenOps)
import Haskoin.Store.Database.BlockIndex (settleBlockMode)
import Haskoin.Store.Database.Version (checkVersion)
import Haskoin.Store.Database.Reader (DatabaseReader (..), blockCF, withLayeredReader)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockMode (..),
    FileInfoKey (..),
    LastFileKey (..),
  )
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Node.Watch
  ( IndexStamp (..),
    StampChange (..),
    compareStamps,
    describeWatchFailure,
    readIndexStamp,
  )
import Haskoin.Store.Settled.Build.Drive (removeIfThere, timed, writeDurably)
import Haskoin.Store.Settled.Build.FirstBuild qualified as Build
import Haskoin.Store.Settled.Build.Machine (giveBackFreeMemory, readMachine, residentBytes)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import Haskoin.Store.Settled.Build.Scan qualified as Scan
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..), txsFile)
import Haskoin.Store.Settled.Build.SpendersFiles
  ( SpendersMarker (..),
    blocksFile,
    readSpendersMarker,
    spendersFile,
    unspentFile,
  )
import Haskoin.Store.Settled.Build.Step (Step (..))
import Haskoin.Store.Settled.Files.Blocks (blocksTable)
import Haskoin.Store.Settled.Files.Manifest (Manifest (..))
import Haskoin.Store.Settled.Kernel.Digest (Sums (..), decodeSums, differing, rangeHeights)
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    Survey (..),
    describeSurveyError,
    fileName,
    fileNumbers,
    openBlocksFolder,
    pooled,
    surveyFolder,
    withNodeFile,
  )
import Haskoin.Store.NodeFiles
  ( BlockRecord (..),
    End (..),
    Place (..),
    UndoRecord (..),
    Walk (..),
    blockRecords,
    undoRecords,
  )
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlocks)
import System.Directory
  ( createDirectoryIfMissing,
    doesFileExist,
    removePathForcibly,
  )
import System.CPUTime (getCPUTime)
import System.FilePath ((</>))
import System.Posix.Files (createLink)
import Text.Read (readMaybe)

-- | Where the blocks come from.
data Source
  = -- | the @blocks@ folder of a node on this machine and its block index,
    -- which can be running, read in place and never written, and how to
    -- make the node flush its files to the drive: see the head of the
    -- module. The store that follows the node then reads the same files
    NodeFolder !SharedFolder !(IO (Either String ()))
  | -- | the REST interface of a node, on so many connections at once
    -- ("Haskoin.Store.Bootstrap.Rest"): for a node whose files this
    -- machine cannot read
    NodeRest !RestNode !Int
  | -- | A folder that already holds the block and undo files of the store,
    -- which another program wrote there: nothing is taken.
    OwnFiles

-- | What a bootstrap is given.
data Settings = Settings
  { net :: !Network,
    source :: !Source,
    -- | the folder of the block files of the store: not made, nor read,
    -- for a node's folder
    blocksDir :: !FilePath,
    -- | the folder of the settled files
    indexDir :: !FilePath,
    -- | The folder of the temporary files, which can be on another drive:
    -- most of the writes of a bootstrap go there. It is removed at the
    -- end.
    buildDir :: !FilePath,
    -- | the folder of the database
    dbDir :: !FilePath,
    -- | the cores to use, instead of those of the runtime
    processors :: !(Maybe Int),
    -- | the memory, in bytes, that the bootstrap may use, instead of half
    -- of what the system has available
    memory :: !(Maybe Int),
    -- | how many blocks below the best block of the files the end height
    -- is, when the bootstrap first starts
    margin :: !Int,
    -- | the best block of the node, when the caller asked it: without it,
    -- the best chain of the files
    bestBlock :: !(Maybe BlockHash),
    -- | How to ask the node for the count of its coins after the block of
    -- a height and their amount in satoshis: @gettxoutsetinfo none@ of a
    -- node with @-coinstatsindex=1@
    -- ('Haskoin.Store.Bootstrap.Node.nodeCoinsOf'). 'Nothing' when the
    -- node cannot be asked.
    nodeCoins :: !(Maybe (BlockHeight -> BlockHash -> IO (Either String (Int, Integer)))),
    -- | keep the temporary files at the end, for a look or a measure,
    -- those of the steps of the settled files too
    keepTemporary :: !Bool
  }

-- | The steps of a bootstrap, for what it tells.
data StepName
  = -- | the blocks of the REST interface of a node into block files of the
    -- store
    TakeStep
  | -- | the flush of a node whose folder is read in place
    FlushStep
  | -- | a step of the settled files
    BuildStep !Step
  | CoinsStep
  | CheckStep
  | LoadStep
  | IndexStep
  | -- | the tokens of Bitcoin Cash into their indexes
    -- ("Haskoin.Store.Bootstrap.Tokens")
    TokensStep
  deriving (Eq, Show)

-- | What a step cost.
data Cost = Cost
  { seconds :: !Double,
    -- | The seconds of processor that the threads of the process took, in
    -- the program and in the system for it, on all cores together
    -- (@getCPUTime@). Divided by 'seconds', it says how many cores the step
    -- kept busy: a step that waits for the drive is far below its cores.
    -- What the system does on its own threads is not counted: the
    -- decryption of an encrypted drive, the compression and the checksums
    -- of the file system, the writes of the pages to the drive.
    cpuSeconds :: !Double,
    -- | The bytes that the program allocated in the heap of the runtime,
    -- as the runtime counted them at its last collection; 0 when the
    -- program runs without @+RTS -T@. A step that allocates kilobytes for
    -- each small thing it handles pays for it in collections, during which
    -- every core waits.
    allocatedBytes :: !Integer,
    -- | bytes that the process read and wrote through the system
    -- (@rchar@ and @wchar@ of @\/proc\/self\/io@): the reads that the
    -- memory of the system answered are counted too
    readBytes :: !Integer,
    writtenBytes :: !Integer,
    -- | the most memory that the process held during the step, in bytes
    peakMemory :: !Integer
  }
  deriving (Eq, Show)

-- | The counters of the process at one moment, which a t'Cost' is the
-- difference of.
data Counters = Counters
  { bytesRead :: !Integer,
    bytesWritten :: !Integer,
    -- | the time of processor of the process so far, in picoseconds
    cpuTime :: !Integer,
    -- | the bytes allocated in the heap of the runtime so far, or 0
    allocated :: !Integer
  }
  deriving (Eq, Show)

-- | What a bootstrap tells its caller, in the order in which it happens,
-- by one thread at a time.
data Event
  = -- | a step did this many of its parts, of this many
    Progress !StepName !Int !Int
  | -- | a step is complete, with its cost, or found its marker
    StepDone !StepName !(Maybe Cost)
  | -- | what the settled files tell
    Building !Build.Event
  | -- | the end height and its block
    EndHeight !BlockHeight !BlockHash
  | -- | the count of the coins, and their amount in satoshis
    Counted !Int !Integer
  | -- | who confirmed the coins
    Checked !Confirmed
  | -- | the bootstrap is complete
    Finished !HandOver

-- | Who confirmed the count and the amount of the coins.
data Confirmed
  = -- | nobody: the node was not asked. The coins are those of the files
    -- and no more is known.
    Unconfirmed
  | -- | the node, asked for its own
    ByNode
  deriving (Eq, Show, Read)

-- | What a complete bootstrap leaves for the phase that follows the
-- chain: see the head of the module.
data HandOver = HandOver
  { network :: !String,
    -- | the end height: the coins of the database are the set after this
    -- block
    height :: !BlockHeight,
    hash :: !BlockHash,
    confirmed :: !Confirmed,
    -- | the coins in the database
    coins :: !Int,
    -- | the sum of their amounts, in satoshis
    amount :: !Integer,
    -- | the transactions and the outputs of the settled files
    txCount :: !Word32,
    outputCount :: !Word64
  }
  deriving (Eq, Show)

-- | The file of the hand-over, in the folder of the index.
handOverPath :: FilePath -> FilePath
handOverPath index = index </> "handover"

handOverMagic :: B.ByteString
handOverMagic = "haskoin-store handover 2"

-- | The file of a hand-over: lines of text, a name and a value each.
encodeHandOver :: HandOver -> B.ByteString
encodeHandOver h =
  C.unlines
    [ handOverMagic,
      "network " <> C.pack h.network,
      "height " <> shown h.height,
      "hash " <> TE.encodeUtf8 (blockHashToHex h.hash),
      "confirmed " <> shown h.confirmed,
      "coins " <> shown h.coins,
      "amount " <> shown h.amount,
      "transactions " <> shown h.txCount,
      "outputs " <> shown h.outputCount
    ]
  where
    shown :: (Show a) => a -> B.ByteString
    shown = C.pack . show

-- | A hand-over from its file, or why the bytes are none.
decodeHandOver :: B.ByteString -> Either String HandOver
decodeHandOver bytes = case C.lines bytes of
  first : rest | first == handOverMagic -> do
    let fields = [(name, C.drop 1 value) | line <- rest, let (name, value) = C.break (== ' ') line]
        field name = maybe (Left ("the hand-over has no " <> name)) Right (lookup (C.pack name) fields)
        number :: (Read a) => String -> Either String a
        number name =
          field name
            >>= maybe (Left ("the " <> name <> " of the hand-over is no number")) Right . readMaybe . C.unpack
    network <- C.unpack <$> field "network"
    height <- number "height"
    hash <- field "hash" >>= maybe (Left "the hash of the hand-over is no hash") Right . hexToBlockHash . TE.decodeUtf8
    confirmed <- number "confirmed"
    coins <- number "coins"
    amount <- number "amount"
    txCount <- number "transactions"
    outputCount <- number "outputs"
    pure HandOver {network, height, hash, confirmed, coins, amount, txCount, outputCount}
  _ -> Left "not a hand-over of this version"

-- | The hand-over of the folder of an index, if a bootstrap completed
-- there.
readHandOver :: FilePath -> IO (Maybe HandOver)
readHandOver index = do
  there <- doesFileExist (handOverPath index)
  if there then either (const Nothing) Just . decodeHandOver <$> B.readFile (handOverPath index) else pure Nothing

-- | Why a bootstrap stopped.
data Failure
  = -- | a file of the source or of the store could not be read or written
    FileFailed !String
  | -- | the settled files could not be built
    BuildFailed !Build.BuildFailure
  | -- | the block files of the store could not be mapped
    MapFailed !String
  | -- | a file that a step before left is not what it must be
    StepFilesDiffer !String
  | -- | the coins could not be read
    CoinsFailed !CoinsError
  | -- | Undo records do not describe the outputs that their blocks
    -- spend: the first height of each range of heights whose outputs
    -- differ, and the spends that were found there (those of the first
    -- four ranges).
    SpentDiffers ![BlockHeight] ![Mismatch]
  | -- | The coins are not those of the node: the height, the count and
    -- the amount that the node gave, and those of the coins. The files
    -- are kept.
    CoinsDiffer !BlockHeight !(Int, Integer) !(Int, Integer)
  | -- | the node did not answer the question about its coins
    NodeFailed !String
  | -- | the database could not be written
    DatabaseFailed !String
  | -- | a node's folder read in place may have changed under the steps: the
    -- node started again, or no flush of its was seen after them. Why, and
    -- the folders of the steps, which a new start must not find
    NodeFilesChanged !String ![FilePath]
  deriving (Eq, Show)

-- | A failure as a message for the one who runs the bootstrap.
describeFailure :: Failure -> String
describeFailure = \case
  FileFailed e -> "A file could not be read or written: " <> e
  BuildFailed e -> Build.describeBuildFailure e
  MapFailed e -> e
  StepFilesDiffer e -> "The files of a step that was complete are not what they must be: " <> e
  CoinsFailed e -> "The coins could not be read from the block files: " <> show e
  SpentDiffers heights [] ->
    unwords
      [ "The undo records of the block files do not describe the outputs that their blocks spend,",
        "among the outputs made from block",
        unwords (map show (take 8 heights)),
        "on: the files are damaged. The spend was not found. The temporary files are kept."
      ]
  SpentDiffers _ found ->
    unwords
      ( "An undo record of the block files does not describe the output that its block spends:"
          : map describeMismatch (take 3 found)
          <> ["The files are damaged, or are not the node's. The temporary files are kept."]
      )
  CoinsDiffer h (count, amount) (ours, ourAmount) ->
    unwords
      [ "After block",
        show h,
        "the block files hold",
        show ours,
        "coins of",
        show ourAmount,
        "satoshis, and the node says",
        show count,
        "coins of",
        show amount <> ":",
        "the block or undo files are damaged, or are not those of the node's chain.",
        "Nothing was written to the database, and the temporary files are kept."
      ]
  NodeFailed e -> "The node did not say how many coins it has: " <> e
  DatabaseFailed e -> "The database could not be written: " <> e
  NodeFilesChanged e folders ->
    unwords
      [ "The node's files may have changed while the bootstrap read them:",
        e <> ".",
        "Nothing was written to the database. What the steps built from those files must be built again:",
        "remove",
        unwords folders,
        "and run the bootstrap again."
      ]

-- | The counters of the process at the start of a step: the bytes read
-- and written and the time of processor so far. The peak of the memory is
-- set back to what the process holds now, so that 'costSince' gives the
-- peak of the step.
readCounters :: IO Counters
readCounters = do
  -- The most memory starts again from here; a system without the file
  -- keeps the peak of the whole run
  _ <- try (writeFile "/proc/self/clear_refs" "5") :: IO (Either IOException ())
  countersNow

-- | The counters of the process now, with nothing set back.
countersNow :: IO Counters
countersNow = do
  io <- either (const "") id <$> (try (readFile "/proc/self/io") :: IO (Either IOException String))
  cpuTime <- getCPUTime
  let field name = fromMaybe 0 (lookup name [(k, n) | [k, v] <- map words (lines io), Just n <- [readMaybe v]])
  counted <- getRTSStatsEnabled
  allocated <- if counted then toInteger . (.allocated_bytes) <$> getRTSStats else pure 0
  length io `seq` pure Counters {bytesRead = field "rchar:", bytesWritten = field "wchar:", cpuTime, allocated}

-- | The cost of what ran since these counters and for this many seconds.
--
-- The peak of the memory is read before anything sets it back: it was
-- once read after 'readCounters', which sets it back, and every step then
-- told what the process held at its end, not its peak.
costSince :: Counters -> Double -> IO Cost
costSince before seconds = do
  now <- countersNow
  status <- either (const "") id <$> (try (readFile "/proc/self/status") :: IO (Either IOException String))
  resident <- residentBytes
  let fields = [(k, n * 1024) | k : v : _ <- map words (lines status), Just n <- [readMaybe v]]
      peak = fromMaybe 0 (lookup "VmHWM:" fields)
  length status `seq`
    pure
      Cost
        { seconds,
          cpuSeconds = fromIntegral (now.cpuTime - before.cpuTime) / 1e12,
          allocatedBytes = now.allocated - before.allocated,
          readBytes = now.bytesRead - before.bytesRead,
          writtenBytes = now.bytesWritten - before.bytesWritten,
          peakMemory = max peak (fromIntegral resident)
        }

-- | Runs a step and tells its cost.
measured :: (Event -> IO ()) -> StepName -> Attempt Failure a -> Attempt Failure a
measured tell step action = do
  before <- Attempt.io readCounters
  (result, seconds) <- attempt (fmap (\(r, t) -> (,t) <$> r) (timed (runAttempt action)))
  cost <- Attempt.io (costSince before seconds)
  Attempt.io (tell (StepDone step (Just cost)))
  pure result

-- | An action whose exceptions are failures of files. An asynchronous
-- exception (a thread killed, an interrupt, a timeout) is no failure of
-- the action: it is thrown again, so that a stop stops the bootstrap.
guarded :: (String -> Failure) -> IO a -> Attempt Failure a
guarded failure action = attempt (try action >>= either caught (pure . Right))
  where
    caught :: SomeException -> IO (Either Failure a)
    caught e = case fromException e of
      Just (async :: SomeAsyncException) -> throwIO async
      Nothing -> pure (Left (failure (displayException e)))

-- | The bootstrap: see the head of the module. The action is called with
-- each t'Event'.
bootstrap :: Settings -> (Event -> IO ()) -> IO (Either Failure HandOver)
bootstrap settings tell =
  readHandOver settings.indexDir >>= \case
    Just done -> pure (Right done)
    Nothing -> do
      -- the tasks of a step tell their progress from their own threads
      turn <- newMVar ()
      runAttempt (steps settings (\event -> withMVar turn (\() -> tell event)))

steps :: Settings -> (Event -> IO ()) -> Attempt Failure HandOver
steps settings0 tell = do
  cores <- Attempt.io (maybe getNumCapabilities pure settings0.processors)
  -- the memory of the steps of this module: the budget of the settings, or
  -- what the settled files would take, half of what the system has free
  budget <- Attempt.io ((.memory) <$> readMachine settings0.processors settings0.memory 0)
  -- a node's folder is read in place: no folder of block files of the
  -- store's own is made
  let ownFolder = case settings0.source of
        NodeFolder _ _ -> []
        _ -> [settings0.blocksDir]
  Attempt.io (mapM_ (createDirectoryIfMissing True) (ownFolder <> [settings0.indexDir, settings0.buildDir]))
  -- 1. the files
  settings <- case settings0.source of
    OwnFiles -> pure settings0
    NodeRest node connections -> do
      Attempt.io (doesFileExist (restMarker settings0.buildDir)) >>= \case
        True -> Attempt.io (tell (StepDone TakeStep Nothing))
        False ->
          measured tell TakeStep . guarded FileFailed $
            fetchToFiles settings0.net node connections settings0.blocksDir settings0.buildDir $
              \n -> tell . Progress TakeStep n
      pure settings0
    NodeFolder shared _ -> do
      -- the instance of the node that the steps read, at the first start
      _ <- pinnedStamp settings0 shared
      pure settings0 {blocksDir = shared.blocks}
  ours <- guarded FileFailed (openBlocksFolder settings.net settings.blocksDir)
  -- 2. the settled files
  best <- guarded FileFailed (pinnedBest settings)
  -- 3. the coins need the bits of the join of the settled files, the
  -- places of the transactions and the table of the blocks: all of them
  -- are there at the end of the join. So the coins start beside the
  -- last step of the settled files, the address file, when the memory
  -- holds both ('coinsBeside'): after the file of ids, as the steps
  -- before it can scan the blocks again and write the files that the
  -- coins read. The end height and its block come from the join.
  let atOnce = extractAtOnce cores budget
      reserve = coinsMemory atOnce
      beside = coinsBeside budget reserve
  ends <- Attempt.io newEmptyMVar
  let settled = do
        manifest <- settledFiles settings {bestBlock = best} (if beside then reserve else 0) ends ours tell
        -- a build that was complete before this start told no join
        _ <- Attempt.io (tryPutMVar ends (manifest.height, manifest.hash))
        Attempt.io (tell (EndHeight manifest.height manifest.hash))
        Attempt.io giveBackFreeMemory
        pure manifest
      coins = do
        (height, hash) <- Attempt.io (readMVar ends)
        coinsOf settings atOnce ours height hash tell
  (manifest, found) <-
    if beside
      then besideCoins ends settled coins
      else do
        manifest <- settled
        (manifest,) <$> coins
  -- 3b. the flush of a node's folder read in place
  case settings.source of
    NodeFolder shared flush -> flushed settings shared flush tell
    _ -> pure ()
  -- 4. the check
  confirmed <- check settings manifest found
  Attempt.io (tell (Checked confirmed))
  Attempt.io (tell (StepDone CheckStep Nothing))
  -- 5. the load
  loaded <- Attempt.io (doesFileExist loadedMarker)
  if loaded
    then Attempt.io (tell (StepDone LoadStep Nothing))
    else load settings cores (loadAtOnce cores budget) ours manifest found tell
  -- 6. the hand-over
  let handOver =
        HandOver
          { network = settings.net.name,
            height = manifest.height,
            hash = manifest.hash,
            confirmed,
            coins = found.coins,
            amount = found.amount,
            txCount = manifest.txCount,
            outputCount = manifest.outputCount
          }
  guarded FileFailed $ do
    writeDurably (handOverPath settings.indexDir) (encodeHandOver handOver)
    unless settings.keepTemporary (removePathForcibly settings.buildDir)
  Attempt.io (tell (Finished handOver))
  pure handOver
  where
    loadedMarker = settings0.buildDir </> "loaded"

-- | The manifests of the block index of a node whose folder is read in
-- place, as the first start read them, kept in the folder of the
-- temporary files: they name the instance of the node that the steps
-- read.
pinnedStamp :: Settings -> SharedFolder -> Attempt Failure [FilePath]
pinnedStamp settings shared = do
  there <- Attempt.io (doesFileExist path)
  if there
    then Attempt.io (lines . C.unpack <$> B.readFile path)
    else do
      stamp <- stampOf settings shared
      guarded FileFailed (writeDurably path (C.pack (unlines stamp.manifests)))
      pure stamp.manifests
  where
    path = settings.buildDir </> "node-stamp"

-- | The stamp of the block index of a node, or why it cannot be read.
stampOf :: Settings -> SharedFolder -> Attempt Failure IndexStamp
stampOf settings shared =
  Attempt.io (readIndexStamp shared.index)
    >>= either (failWith . changed settings . describeWatchFailure) pure

-- | The failure of a node's folder that may have changed under the steps.
changed :: Settings -> String -> Failure
changed settings why = NodeFilesChanged why [settings.buildDir, settings.indexDir]

-- | Step 3b: the node that the first start read is still the one that
-- runs, and a flush of its follows the steps that read its files. Once
-- seen, it is not asked again.
flushed :: Settings -> SharedFolder -> IO (Either String ()) -> (Event -> IO ()) -> Attempt Failure ()
flushed settings shared flush tell = do
  done <- Attempt.io (doesFileExist marker)
  if done
    then Attempt.io (tell (StepDone FlushStep Nothing))
    else measured tell FlushStep $ do
      pinned <- pinnedStamp settings shared
      after <- stampOf settings shared
      unless (after.manifests == pinned) $
        failWith (changed settings "the node started again since the bootstrap first read its files")
      guarded NodeFailed flush >>= either (failWith . NodeFailed . ("the node did not flush its files: " <>)) pure
      later <- stampOf settings shared
      case compareStamps after later of
        Flushed -> pure ()
        Unchanged -> failWith (changed settings "the node was asked to flush, and its block index did not change")
        Reopened -> failWith (changed settings "the node started again while it was asked to flush its files")
      guarded FileFailed (writeDurably marker "haskoin-store flushed 1\n")
  where
    marker = settings.buildDir </> "node-flushed"

-- | The best block of the node as the first start was given it, kept in
-- the folder of the temporary files: a later start is given the best
-- block of that moment, which the files taken before may not hold.
pinnedBest :: Settings -> IO (Maybe BlockHash)
pinnedBest settings = do
  there <- doesFileExist path
  if there
    then hexToBlockHash . TE.decodeUtf8 . C.takeWhile (/= '\n') <$> B.readFile path
    else do
      forM_ settings.bestBlock (writeDurably path . TE.encodeUtf8 . blockHashToHex)
      pure settings.bestBlock
  where
    path = settings.buildDir </> "best"

-- | The settled files and the coins at once, each in a thread of its
-- own: both results, or the failure of the first one that fails, which
-- stops the other, but for a failure of the settled files once the
-- coins have started: then the coins end, and a difference that
-- they find in the spent outputs is the failure, as 'settledFiles'
-- would look for it with the coins after the settled files. The coins
-- start when the end height and its block are in the variable.
besideCoins ::
  MVar (BlockHeight, BlockHash) ->
  Attempt Failure a ->
  Attempt Failure Found ->
  Attempt Failure (a, Found)
besideCoins ends settled coins =
  attempt $
    withAsync (runAttempt settled) $ \one ->
      withAsync (runAttempt coins) $ \two ->
        waitEither one two >>= \case
          Right (Left failure) -> pure (Left failure)
          Right (Right found) -> fmap (,found) <$> wait one
          Left (Right a) -> fmap (a,) <$> wait two
          Left (Left failure) -> do
            started <- not <$> isEmptyMVar ends
            if not started
              then pure (Left failure)
              else
                wait two <&> \case
                  Left found@(SpentDiffers _ _) -> Left found
                  _ -> Left failure

-- | The memory, in bytes, that the coins step holds with this many tasks
-- at once: 512 MiB for each ('extractAtOnce'), and 512 MiB for the bits
-- of the outputs, the table of the blocks and the heap of the step.
coinsMemory :: Int -> Int
coinsMemory atOnce = (atOnce + 1) * 512 * 1024 * 1024

-- | Whether the coins step runs beside the address file, from the budget
-- of the bootstrap and what the coins step holds:
-- when the budget is three times that at least, so that the two steps
-- of the settled files keep most of their memory. With 13 GB and 4
-- cores, the coins take 2.5 GiB, and the address file 4 buckets of
-- Bitcoin at once in the rest. A smaller budget runs the coins after
-- the settled files.
coinsBeside :: Int -> Int -> Bool
coinsBeside budget reserve = budget >= 3 * reserve

-- | A list in pieces of so many.
chunksOf :: Int -> [a] -> [[a]]
chunksOf n xs = case splitAt n xs of
  ([], _) -> []
  (some, rest) -> some : chunksOf n rest

-- | The folders of the settled files: their temporary files have a folder
-- of their own under the one of the bootstrap, which they remove at their
-- end.
foldersOf :: Settings -> ScanFolders
foldersOf settings = ScanFolders {index = settings.indexDir, build = settings.buildDir </> "settled"}

-- | The bits of the unspent outputs, kept under a name of the bootstrap:
-- the settled files remove their own when they are complete.
bitsPath :: Settings -> FilePath
bitsPath settings = settings.buildDir </> "unspent"

-- | The sums of the digests of the outputs that the scan left, kept as
-- the bits are.
digestsPath :: Settings -> FilePath
digestsPath settings = settings.buildDir </> "digests"

-- | Step 2: the settled files, with the cost of each of their steps,
-- beside work of the caller that takes this memory from the start of
-- the address file on (0 for none), and with the variable where the end
-- height and its block go then.
settledFiles ::
  Settings ->
  Int ->
  MVar (BlockHeight, BlockHash) ->
  BlocksFolder ->
  (Event -> IO ()) ->
  Attempt Failure Manifest
settledFiles settings reserved ends ours tell = do
  started <- Attempt.io (newIORef [])
  Attempt.io (Build.firstBuild buildSettings ours (hook started)) >>= \case
    Right manifest -> pure manifest
    Left failure -> do
      -- A later step can stumble on what a false undo record said, with
      -- no word of the spend: when the join is complete, look for it.
      -- When the coins started beside the settled files, they look for
      -- it ('besideCoins').
      beside <- Attempt.io (not <$> isEmptyMVar ends)
      joined <- Attempt.io (readSpendersMarker folders)
      forM_ (if beside then Nothing else joined) $ \marker -> do
        cores <- Attempt.io (maybe getNumCapabilities pure settings.processors)
        budget <- Attempt.io ((.memory) <$> readMachine settings.processors settings.memory 0)
        let quiet _ _ = pure ()
            atOnce = extractAtOnce cores budget
        outcome <- Attempt.io (runAttempt (checkedCoins settings atOnce ours marker.tipHeight quiet))
        case outcome of
          Left found@(SpentDiffers _ _) -> failWith found
          _ -> pure ()
      failWith (BuildFailed failure)
  where
    folders = foldersOf settings
    buildSettings =
      (Build.settingsFor folders)
        { Build.processors = settings.processors,
          Build.memory = settings.memory,
          Build.unsettledBlocks = settings.margin,
          Build.bestBlock = settings.bestBlock,
          -- with --keep, the files of the steps of the build stay too, so
          -- that a step can be run again on its own, for a measure
          Build.temporaryFiles =
            if settings.keepTemporary then Build.KeepTemporaryFiles else Build.DeleteTemporaryFiles,
          Build.reserved = reserved
        }
    -- the counters at the start of each step: the coins can run beside
    -- step 4, and its steps tell from their own threads
    hook :: IORef [(Step, Counters)] -> Build.Event -> IO ()
    hook started event = do
      tell (Building event)
      case event of
        Build.Started step _ -> do
          counters <- readCounters
          atomicModifyIORef' started (\list -> ((step, counters) : list, ()))
        Build.Progress step done total -> tell (Progress (BuildStep step) done total)
        Build.Complete step seconds outcome -> do
          -- The bits outlive the folders of the steps under a second name
          when (step == SpendersStep) $ do
            removeIfThere (bitsPath settings)
            createLink (unspentFile folders) (bitsPath settings)
          -- and the coins can start beside step 4, once step 5 is complete:
          -- no step after it scans again. The coins that wait for the
          -- settled files instead start when the settled files end.
          case outcome of
            Build.TxidsDone _ | reserved > 0 ->
              readSpendersMarker folders
                >>= mapM_ (\marker -> tryPutMVar ends (marker.tipHeight, marker.tipHash))
            _ -> pure ()
          -- and so do the sums of the digests of the scan
          when (step == ScanStep) $ do
            removeIfThere (digestsPath settings)
            createLink (Scan.digestsFile folders) (digestsPath settings)
          before <- lookup step <$> readIORef started
          cost <- forM before (`costSince` seconds)
          tell (StepDone (BuildStep step) cost)
        _ -> pure ()

-- | What step 3 left: the coins in their bucket files.
data Found = Found
  { coins :: !Int,
    amount :: !Integer,
    buckets :: !Int
  }

coinsMagic :: B.ByteString
coinsMagic = "haskoin-store coins 2"

-- | The unspent outputs of the chain up to a height, read from the block
-- files into their bucket files and counted, once what the undo records
-- said of every spent output is checked against the outputs themselves
-- ("Haskoin.Store.Settled.Kernel.Digest"): a record that lies stops the
-- bootstrap here, with the spend that it lies about. It needs the files
-- of the scan and of the join only.
checkedCoins ::
  Settings ->
  Int ->
  BlocksFolder ->
  BlockHeight ->
  (Int -> Int -> IO ()) ->
  Attempt Failure (Extracted, Int)
checkedCoins settings cores ours height progress = do
  table <- guarded FileFailed (B.readFile (blocksFile folders))
  blocks <- mapFailure StepFilesDiffer (orFail (blocksTable (fromIntegral height + 1) table))
  bits <- guarded FileFailed (B.readFile (bitsPath settings))
  sums <-
    guarded FileFailed (B.readFile (digestsPath settings))
      >>= mapFailure StepFilesDiffer . orFail . decodeSums
  let unspent = B.foldl' (\n byte -> n + popCount byte) 0 bits
      buckets = bucketsFor unspent
      run = extractCoins cores ours blocks (txsFile folders) bits settings.buildDir buckets (Just sums) progress
  extracted <-
    Attempt.io (try (try run)) >>= \case
      Left e -> failWith (FileFailed (displayException (e :: IOException)))
      Right (Left e) -> failWith (CoinsFailed e)
      Right (Right extracted) -> pure extracted
  let ranges = VU.length sums.made `div` 2
  case differing sums (sumsVector ranges extracted.unspentSums) of
    [] -> pure (extracted, buckets)
    wrong -> do
      let search range = findMismatches ours blocks (spendersFile folders) (rangeHeights sums range)
      found <- guarded FileFailed (concat <$> mapM search (take 4 wrong))
      failWith (SpentDiffers [fst (rangeHeights sums range) | range <- wrong] found)
  where
    folders = foldersOf settings

-- | Step 3: the coins, from their marker or from the block files.
coinsOf :: Settings -> Int -> BlocksFolder -> BlockHeight -> BlockHash -> (Event -> IO ()) -> Attempt Failure Found
coinsOf settings cores ours height hash tell = do
  marked <- Attempt.io readMarker
  found <- case marked of
    Just found -> found <$ Attempt.io (tell (StepDone CoinsStep Nothing))
    Nothing -> measured tell CoinsStep $ do
      (extracted, buckets) <- checkedCoins settings cores ours height progress
      let found =
            Found
              { coins = extracted.coins,
                amount = extracted.amount,
                buckets
              }
      guarded FileFailed (writeDurably marker (encodeMarker found))
      pure found
  Attempt.io (tell (Counted found.coins found.amount))
  pure found
  where
    marker = settings.buildDir </> "coins-complete"
    progress done total = tell (Progress CoinsStep done total)
    encodeMarker found =
      C.unlines
        [ coinsMagic,
          TE.encodeUtf8 (blockHashToHex hash),
          C.pack (show found.coins),
          C.pack (show found.amount),
          C.pack (show found.buckets)
        ]
    readMarker = do
      there <- doesFileExist marker
      if there then decodeMarker . C.lines <$> B.readFile marker else pure Nothing
    decodeMarker = \case
      -- a marker of the coins of another end, as of a chain that a
      -- start of the settled files left since, is no marker
      [line, ofBlock, coins, amount, buckets]
        | line == coinsMagic && ofBlock == TE.encodeUtf8 (blockHashToHex hash) ->
            Found <$> number coins <*> number amount <*> number buckets
      _ -> Nothing
    number :: (Read a) => B.ByteString -> Maybe a
    number = readMaybe . C.unpack

-- | Step 4: the count of the coins and their amount against the node's
-- after the block of the end height, when the node can be asked.
--
-- A count and an amount say less than a hash of every coin would: two
-- sets with the same count and amount may differ. But the coins come from
-- the node's own files, whose every spend was checked against its undo
-- record on the way ('checkedCoins'), and a lost, doubled or mangled coin
-- shows in one of the two; a hash would need the code of MuHash3072 and
-- of the EC multiset hash of Bitcoin Cash in the store, to say what the
-- node says for itself.
check :: Settings -> Manifest -> Found -> Attempt Failure Confirmed
check settings manifest found = case settings.nodeCoins of
  Nothing -> pure Unconfirmed
  Just ask -> do
    answer <- guarded NodeFailed (ask manifest.height manifest.hash)
    expected <- mapFailure NodeFailed (orFail answer)
    let ours = (found.coins, found.amount)
    unless (expected == ours) (failWith (CoinsDiffer manifest.height expected ours))
    pure ByNode

-- | Step 5: the coins and the index of the blocks into the database.
load :: Settings -> Int -> Int -> BlocksFolder -> Manifest -> Found -> (Event -> IO ()) -> Attempt Failure ()
load settings cores atOnce ours manifest found tell = do
  let height = manifest.height
  table <- guarded FileFailed (B.readFile (blocksFile (foldersOf settings)))
  blocks <- orFail (either (Left . StepFilesDiffer) Right (blocksTable (fromIntegral height + 1) table))
  -- The map of the files again, for the blocks above the end height too
  survey <-
    mapFailure MapFailed . attempt $
      either (Left . describeSurveyError) Right <$> surveyFolder (2 * cores) ours
  let chain0 = chainBlocks (bestChain survey.tree survey.pairing)
      -- a node's folder: the blocks up to the end height, which the flush
      -- made durable; those above come from the node to the tip layer
      (chain, mode) = case settings.source of
        NodeFolder shared _ -> (take (fromIntegral height + 1) chain0, SharedFilesMode shared.blocks shared.index)
        _ -> (chain0, OwnFilesMode)
      own = mode == OwnFilesMode
  case drop (fromIntegral height) chain of
    b : _ | b.block.hash == manifest.hash -> pure ()
    _ -> failWith (StepFilesDiffer "the best chain of the block files does not hold the block of the end height")
  numbers <- if own then guarded FileFailed (fileNumbers ours BlockFile) else pure []
  sizes <- guarded FileFailed (pooled (2 * cores) numbers (fileSizes ours))
  guarded DatabaseFailed $
    opened $ \reader -> do
      checkVersion (const (pure ())) reader
      -- where the blocks are: a store that opens the database reads them
      -- there, and nowhere else
      settleBlockMode (const (pure ())) reader mode
      before <- readCounters
      (written, seconds) <-
        timed (loadCoins atOnce reader.db settings.buildDir found.buckets (\n -> tell . Progress LoadStep n))
      unless (written == found.coins) . ioError . userError $
        "the bucket files hold " <> show written <> " coins, and " <> show found.coins <> " were hashed"
      cost <- costSince before seconds
      tell (StepDone LoadStep (Just cost))
      before' <- readCounters
      ((), seconds') <- timed $ do
        let entries = sortOn fst [(S.encode b.block.hash, b) | b <- chain]
            op (_, b) =
              insertOpCF
                (blockCF reader.db)
                (BlockFileKey b.block.hash)
                BlockFileVal {block = b.block.place, undo = b.undo}
        mapM_ (writeBatch reader.db . map op) (chunksOf 20000 entries)
        -- the sizes of the files, for files of the store's own only: the
        -- store never writes a node's
        let infos = if own then fileInfos chain sizes else []
        writeBatch reader.db $
          [insertOp (FileInfoKey (fromIntegral n)) info | (n, info) <- infos]
            <> [insertOp LastFileKey (fromIntegral n :: Word32) | own, n <- take 1 (reverse numbers)]
      cost' <- costSince before' seconds'
      tell (StepDone IndexStep (Just cost'))
      -- The tokens, on Bitcoin Cash: a few million records at most, so
      -- through batches. Written again whole by a start after a stop.
      before'' <- readCounters
      ((), seconds'') <- timed $ do
        bits <- B.readFile (bitsPath settings)
        tokens <- chainTokens cores ours blocks height bits
        mapM_ (writeBatch reader.db) (chunksOf 20000 (tokenOps reader.db tokens))
      cost'' <- costSince before'' seconds''
      tell (StepDone TokensStep (Just cost''))
  guarded FileFailed (writeDurably (settings.buildDir </> "loaded") "haskoin-store loaded 1\n")
  where
    -- The database of the store, as the store opens it, with its defaults:
    -- no gap of an xpub matters here
    opened = withLayeredReader settings.net 20 20 settings.dbDir True Nothing Nothing Nothing Nothing Nothing Nothing

-- | The bytes of the whole records of a block file and of its undo file,
-- and the count of its blocks: what a walk of both finds.
fileSizes :: BlocksFolder -> Int -> IO (Int, (Int, Int, Int))
fileSizes folder number = do
  blocks <- withNodeFile folder BlockFile number (blockRecords folder.magic folder.key number 0)
  there <- doesFileExist (folder.path </> undoName)
  undo <-
    if there
      then withNodeFile folder UndoFile number (undoRecords folder.magic folder.key number 0)
      else pure (Right (Walk [] FileEnd))
  let blockEnd = maximum (0 : [r.place.offset + r.place.size | r <- either (const []) (.records) blocks])
      undoEnd = maximum (0 : [r.place.offset + r.place.size + 32 | r <- either (const []) (.records) undo])
  pure (number, (either (const 0) (length . (.records)) blocks, blockEnd, undoEnd))
  where
    undoName = fileName UndoFile number

-- | The record that the database keeps of each pair of files: its sizes
-- from the walks, and the heights and times of its blocks of the chain.
fileInfos :: [ChainBlock] -> [(Int, (Int, Int, Int))] -> [(Int, FileInfo)]
fileInfos chain sizes = map info sizes
  where
    spans =
      IntMap.fromListWith
        (\(a, b, c, d) (e, f, g, h) -> (min a e, max b f, min c g, max d h))
        [ (b.block.place.file, (b.block.height, b.block.height, time, time))
        | b <- chain,
          let time = fromIntegral b.block.header.timestamp :: Word64
        ]
    info (number, (count, blockEnd, undoEnd)) =
      let (heightFirst, heightLast, timeFirst, timeLast) = IntMap.findWithDefault (0, 0, 0, 0) number spans
       in ( number,
            FileInfo
              { blocks = fromIntegral count,
                size = fromIntegral blockEnd,
                undoSize = fromIntegral undoEnd,
                heightFirst,
                heightLast,
                timeFirst,
                timeLast
              }
          )
