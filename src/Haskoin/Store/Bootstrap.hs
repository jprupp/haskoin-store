-- |
-- Module      : Haskoin.Store.Bootstrap
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The steps of a bootstrap build that follow the scan of the blocks and
-- the join of the spends ("Haskoin.Store.Settled.Build.Scan",
-- "Haskoin.Store.Settled.Build.Spenders"): from what those two steps left,
-- the set of coins in the database at one height, checked.
-- @docs\/bootstrap.md@ is the description for a reader.
--
-- Nothing in the store runs a bootstrap now: the store builds its
-- database from the genesis block. These steps are kept, with the scan,
-- the join and their kernels, for a bootstrap that writes the tables of
-- the database. No step writes a marker: a bootstrap that stops starts
-- again from nothing.
--
-- = The steps
--
-- * __The coins__ ('coinsOf'): the outputs that the join left unspent,
--   read from the block files, counted with their amounts, once what the
--   undo records said of every spent output is checked against the
--   outputs themselves.
-- * __The flush__ ('flushed'), for the folder of a node that runs: the
--   node runs while the steps read its files, and a node that starts
--   again can write over records that it had not flushed. So the stamp of
--   its block index ("Haskoin.Store.Node.Watch") read before the steps is
--   read again after them, and once more after the node was made to
--   flush: the same instance from the first to the last, and a flush
--   after the steps read the files, or the bootstrap stops.
-- * __The check__ ('check'): the count of the coins and their amount
--   against what the node answers to @gettxoutsetinfo@ for that height,
--   if the caller can ask it ("Haskoin.Store.Bootstrap.Node").
-- * __The load__ ('load'): the coins into the database, the place of
--   every block into the index of "Haskoin.Store.Database.BlockIndex",
--   and where the blocks are (a @BlockMode@ of
--   "Haskoin.Store.Database.Types").
module Haskoin.Store.Bootstrap
  ( -- * Running one
    Settings (..),
    Source (..),
    sourceFolder,

    -- * The steps
    Found (..),
    coinsOf,
    flushed,
    check,
    load,

    -- * What it tells
    Event (..),
    StepName (..),
    Cost (..),
    Counters (..),
    readCounters,
    costSince,

    -- * What the check says
    Confirmed (..),

    -- * Why it stops
    Failure (..),
    describeFailure,
  )
where

import Control.Exception
  ( IOException,
    SomeAsyncException,
    SomeException,
    displayException,
    fromException,
    throwIO,
    try,
  )
import Control.Monad (unless)
import Data.Bits (popCount)
import Data.ByteString qualified as B
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Serialize qualified as S
import Data.Vector.Unboxed qualified as VU
import Database.RocksDB.Query (insertOpCF, writeBatch)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( BlockHash,
    BlockHeight,
    Network (..),
  )
import Haskoin.Store.Attempt (Attempt, attempt, failWith, mapFailure, orFail, runAttempt)
import Haskoin.Store.Attempt qualified as Attempt
import Haskoin.Store.Bootstrap.Coins
import Haskoin.Store.Bootstrap.Spent (Mismatch, describeMismatch, findMismatches)
import Haskoin.Store.Bootstrap.Tokens (chainTokens, tokenOps)
import Haskoin.Store.Database.BlockIndex (settleBlockMode)
import Haskoin.Store.Database.Version (checkVersion)
import Haskoin.Store.Database.Reader (DatabaseReader (..), blockCF, withLayeredReader)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockMode (..),
  )
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Node.Watch
  ( IndexStamp (..),
    StampChange (..),
    compareStamps,
    describeWatchFailure,
    readIndexStamp,
  )
import Haskoin.Store.Settled.Build.Drive (timed)
import Haskoin.Store.Settled.Build.Machine (residentBytes)
import Haskoin.Store.Settled.Build.Scan qualified as Scan
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..), txsFile)
import Haskoin.Store.Settled.Build.SpendersFiles
  ( blocksFile,
    spendersFile,
    unspentFile,
  )
import Haskoin.Store.Settled.Build.Step (Step (..))
import Haskoin.Store.Settled.Files.Blocks (blocksTable)
import Haskoin.Store.Settled.Kernel.Digest (Sums (..), decodeSums, differing, rangeHeights)
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Survey (..),
    describeSurveyError,
    surveyFolder,
  )
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlocks)
import System.CPUTime (getCPUTime)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | Where the blocks come from: the blocks folder of a node and its block
-- index, read in place and never written. The store that follows the node
-- then reads the same files.
data Source
  = -- | the folder of a node on this machine, which can be running, and
    -- how to make the node flush its files to the drive: see the head of
    -- the module
    NodeFolder !SharedFolder !(IO (Either String ()))
  | -- | the folder of a node that does not run while the bootstrap does,
    -- or a copy of one, for a test: its files do not change under the
    -- steps, so its block index is neither pinned nor flushed
    StillFolder !SharedFolder

-- | The folder of a source.
sourceFolder :: Source -> SharedFolder
sourceFolder = \case
  NodeFolder shared _ -> shared
  StillFolder shared -> shared

-- | What a bootstrap is given.
data Settings = Settings
  { net :: !Network,
    source :: !Source,
    -- | The folder of the temporary files, which can be on another drive:
    -- most of the writes of a bootstrap go there.
    buildDir :: !FilePath,
    -- | the folder of the database
    dbDir :: !FilePath,
    -- | the cores to use, instead of those of the runtime
    processors :: !(Maybe Int),
    -- | the memory, in bytes, that the bootstrap may use, instead of half
    -- of what the system has available
    memory :: !(Maybe Int),
    -- | How to ask the node for the count of its coins after the block of
    -- a height and their amount in satoshis: @gettxoutsetinfo none@ of a
    -- node with @-coinstatsindex=1@
    -- ('Haskoin.Store.Bootstrap.Node.nodeCoinsOf'). 'Nothing' when the
    -- node cannot be asked.
    nodeCoins :: !(Maybe (BlockHeight -> BlockHash -> IO (Either String (Int, Integer))))
  }

-- | The steps of a bootstrap, for what it tells.
data StepName
  = -- | the flush of a node whose folder is read in place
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
  | -- | a step is complete, with its cost
    StepDone !StepName !(Maybe Cost)
  | -- | the count of the coins, and their amount in satoshis
    Counted !Int !Integer
  | -- | who confirmed the coins
    Checked !Confirmed

-- | Who confirmed the count and the amount of the coins.
data Confirmed
  = -- | nobody: the node was not asked. The coins are those of the files
    -- and no more is known.
    Unconfirmed
  | -- | the node, asked for its own
    ByNode
  deriving (Eq, Show, Read)

-- | Why a bootstrap stopped.
data Failure
  = -- | a file of the source or of the store could not be read or written
    FileFailed !String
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

-- | The stamp of the block index of a node, or why it cannot be read.
stampOf :: Settings -> SharedFolder -> Attempt Failure IndexStamp
stampOf settings shared =
  Attempt.io (readIndexStamp shared.index)
    >>= either (failWith . changed settings . describeWatchFailure) pure

-- | The failure of a node's folder that may have changed under the steps.
changed :: Settings -> String -> Failure
changed settings why = NodeFilesChanged why [settings.buildDir]

-- | The flush: the node whose block index had this stamp before the
-- steps read its files is still the one that runs, and a flush of its
-- follows the steps.
flushed :: Settings -> SharedFolder -> IndexStamp -> IO (Either String ()) -> (Event -> IO ()) -> Attempt Failure ()
flushed settings shared pinned flush tell =
  measured tell FlushStep $ do
    after <- stampOf settings shared
    unless (after.manifests == pinned.manifests) $
      failWith (changed settings "the node started again since the bootstrap first read its files")
    guarded NodeFailed flush >>= either (failWith . NodeFailed . ("the node did not flush its files: " <>)) pure
    later <- stampOf settings shared
    case compareStamps after later of
      Flushed -> pure ()
      Unchanged -> failWith (changed settings "the node was asked to flush, and its block index did not change")
      Reopened -> failWith (changed settings "the node started again while it was asked to flush its files")

-- | A list in pieces of so many.
chunksOf :: Int -> [a] -> [[a]]
chunksOf n xs = case splitAt n xs of
  ([], _) -> []
  (some, rest) -> some : chunksOf n rest

-- | The folders of the scan and of the join, both in the folder of the
-- temporary files.
foldersOf :: Settings -> ScanFolders
foldersOf settings = ScanFolders {index = settings.buildDir, build = settings.buildDir </> "steps"}

-- | The bits of the unspent outputs that the join left.
bitsPath :: Settings -> FilePath
bitsPath settings = unspentFile (foldersOf settings)

-- | The sums of the digests of the outputs that the scan left.
digestsPath :: Settings -> FilePath
digestsPath settings = Scan.digestsFile (foldersOf settings)

-- | What the coins step left: the coins in their bucket files.
data Found = Found
  { coins :: !Int,
    amount :: !Integer,
    buckets :: !Int
  }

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

-- | The coins step: the coins of the chain up to a height, from the block
-- files.
coinsOf :: Settings -> Int -> BlocksFolder -> BlockHeight -> (Event -> IO ()) -> Attempt Failure Found
coinsOf settings cores ours height tell = do
  found <- measured tell CoinsStep $ do
    (extracted, buckets) <- checkedCoins settings cores ours height progress
    pure
      Found
        { coins = extracted.coins,
          amount = extracted.amount,
          buckets
        }
  Attempt.io (tell (Counted found.coins found.amount))
  pure found
  where
    progress done total = tell (Progress CoinsStep done total)
-- | The check: the count of the coins and their amount against the node's
-- after the block of the end height, when the node can be asked.
--
-- A count and an amount say less than a hash of every coin would: two
-- sets with the same count and amount may differ. But the coins come from
-- the node's own files, whose every spend was checked against its undo
-- record on the way (@checkedCoins@), and a lost, doubled or mangled coin
-- shows in one of the two; a hash would need the code of MuHash3072 and
-- of the EC multiset hash of Bitcoin Cash in the store, to say what the
-- node says for itself.
check :: Settings -> BlockHeight -> BlockHash -> Found -> Attempt Failure Confirmed
check settings height hash found = case settings.nodeCoins of
  Nothing -> pure Unconfirmed
  Just ask -> do
    answer <- guarded NodeFailed (ask height hash)
    expected <- mapFailure NodeFailed (orFail answer)
    let ours = (found.coins, found.amount)
    unless (expected == ours) (failWith (CoinsDiffer height expected ours))
    pure ByNode

-- | The load: the coins and the index of the blocks up to a height, with
-- its block, into the database.
load ::
  Settings ->
  Int ->
  Int ->
  BlocksFolder ->
  BlockHeight ->
  BlockHash ->
  Found ->
  (Event -> IO ()) ->
  Attempt Failure ()
load settings cores atOnce ours height hash found tell = do
  table <- guarded FileFailed (B.readFile (blocksFile (foldersOf settings)))
  blocks <- orFail (either (Left . StepFilesDiffer) Right (blocksTable (fromIntegral height + 1) table))
  -- The map of the files again, for the blocks above the end height too
  survey <-
    mapFailure MapFailed . attempt $
      either (Left . describeSurveyError) Right <$> surveyFolder (2 * cores) ours
  let chain0 = chainBlocks (bestChain survey.tree survey.pairing)
      -- the blocks up to the end height, which the flush made durable
      chain = take (fromIntegral height + 1) chain0
      shared = sourceFolder settings.source
      mode = SharedFilesMode shared.blocks shared.index
  case drop (fromIntegral height) chain of
    b : _ | b.block.hash == hash -> pure ()
    _ -> failWith (StepFilesDiffer "the best chain of the block files does not hold the block of the end height")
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
      cost' <- costSince before' seconds'
      tell (StepDone IndexStep (Just cost'))
      -- The tokens, on Bitcoin Cash: a few million records at most, so
      -- through batches.
      before'' <- readCounters
      ((), seconds'') <- timed $ do
        bits <- B.readFile (bitsPath settings)
        tokens <- chainTokens cores ours blocks height bits
        mapM_ (writeBatch reader.db) (chunksOf 20000 (tokenOps reader.db tokens))
      cost'' <- costSince before'' seconds''
      tell (StepDone TokensStep (Just cost''))
  where
    -- The database of the store, as the store opens it, with its defaults:
    -- no gap of an xpub matters here
    opened = withLayeredReader settings.net 20 20 settings.dbDir True Nothing Nothing Nothing Nothing Nothing Nothing
