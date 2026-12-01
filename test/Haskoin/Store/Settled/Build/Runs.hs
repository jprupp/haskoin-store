{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The steps of the first build on a folder of the regtest network,
-- into the temporary folder of a test: for the specs of the steps. A
-- spec of a later step runs the steps before it through here, and does
-- not have its own copy of a run.
--
-- This module runs the code under test, as
-- "Haskoin.Store.Settled.RegtestReads" does: what a step wrote is compared
-- with "Haskoin.Store.Settled.RegtestData" by the spec.
module Haskoin.Store.Settled.Build.Runs
  ( -- * The folders of a test
    foldersIn,
    surveyed,
    recordsOf,
    writtenFiles,
    overwriteAt,

    -- * Step 2
    planWith,
    plain,
    inOrder,
    scanInto,
    scanRegtest,
    scanned,

    -- * Step 3
    spendersInto,
    spent,

    -- * Step 5
    txidsInto,

    -- * Step 4
    beforeAddresses,
    addressesWith,
    addressesInto,
    addressed,

    -- * The steps
    stepSettings,

    -- * The whole build
    buildSettings,
    wholeBuild,
    builtIndex,
    holding,
    grownAt,
    stoppedAt,
    Stopped (..),
    startOf,
    firstPartOf,
    endOf,
    releaseOf,
    Milestone (..),
    milestones,
    worked,
    progress,
  )
where

import Control.Exception (Exception, bracket, finally, throwIO, try)
import Control.Monad (forM, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sortOn)
import Data.Maybe (isJust)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word8)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Marshal.Utils (fillBytes)
import Foreign.Ptr (Ptr)
import Foreign.Storable (Storable)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Settled.Build.Addresses qualified as Addresses
import Haskoin.Store.Settled.Build.FirstBuild qualified as FirstBuild
import Haskoin.Store.Settled.Build.Scan
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..), Plan (..))
import Haskoin.Store.Settled.Build.Spenders qualified as Spenders
import Haskoin.Store.Settled.Build.Step (Settings (..), Step)
import Haskoin.Store.Settled.Build.Txids qualified as Txids
import Haskoin.Store.Settled.Files.Manifest (Manifest)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder, Survey (..), openBlocksFolder)
import Haskoin.Validation.NodeFiles.ChainMap (Pairing (..), bestChain)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))

-- | The records of a file that holds whole records of one type.
recordsOf :: (Storable a) => FilePath -> IO [a]
recordsOf path = maybe (fail (path <> " does not hold whole records")) (pure . VS.toList) . storedRecords =<< BS.readFile path

-- | Every file under a folder, by its path from the folder, with its
-- bytes.
writtenFiles :: FilePath -> IO [(FilePath, ByteString)]
writtenFiles root = sortOn fst <$> go ""
  where
    go at = do
      names <- listDirectory (root </> at)
      fmap concat . forM names $ \name -> do
        let path = if null at then name else at <> "/" <> name
        folder <- doesDirectoryExist (root </> path)
        if folder then go path else (\bytes -> [(path, bytes)]) <$> BS.readFile (root </> path)

-- | Puts these bytes at an offset of a file that a step wrote, in the
-- place of the bytes that are there: for a test of the step after it on
-- a file that is not what it should be.
overwriteAt :: FilePath -> Int -> ByteString -> IO ()
overwriteAt path at bytes = do
  file <- BS.readFile path
  BS.writeFile path (BS.take at file <> bytes <> BS.drop (at + BS.length bytes) file)

-- | A plan of three scans, with this count of buckets of keys, these
-- ranges of heights and these bytes for each buffer.
planWith :: Int -> [BlockHeight] -> Int -> Plan
planWith keyBuckets ranges bufferBytes =
  Plan {scanners = 3, readers = 2, filesInMemory = 4, keyBuckets, heightRanges = VU.fromList ranges, idBuckets = 1, bufferBytes}

-- | Four buckets of keys, three ranges of heights, and buffers of 64
-- bytes: two funding records, three spend records or four history
-- records.
plain :: Plan
plain = planWith 4 [0, 100, 200] 64

-- | One scan of one file at a time and one bucket of each kind: the
-- records are in the files in the order of the scan.
inOrder :: Plan
inOrder = Plan {scanners = 1, readers = 1, filesInMemory = 1, keyBuckets = 1, heightRanges = VU.fromList [0], idBuckets = 1, bufferBytes = 4096}

-- | The index folder and the build folder of a test, in its temporary
-- folder.
foldersIn :: FilePath -> ScanFolders
foldersIn out = ScanFolders (out </> "index") (out </> "build")

-- | A folder of the regtest network, open, with its survey.
surveyed :: FilePath -> IO (BlocksFolder, Survey)
surveyed path = (,) <$> openBlocksFolder btcRegTest path <*> surveyOf path

-- | Step 2 with a plan on the main chain of a folder of the regtest
-- network, with the doubts of its survey, into the folders of a test.
scanInto :: FilePath -> Plan -> FilePath -> IO (Either ScanFailure Scanned)
scanInto out plan path = do
  (folder, survey) <- surveyed path
  scanWithPlan plan (foldersIn out) folder (bestChain survey.tree survey.pairing) survey.pairing.doubts (\_ -> pure ())

-- | Step 2 into a new temporary folder, which must succeed: the action
-- gets the folders and what the step gives.
scanned :: Plan -> FilePath -> (ScanFolders -> Scanned -> IO a) -> IO a
scanned plan path action =
  withFolderOf [] $ \out ->
    scanInto out plan path >>= either (fail . describeFailure) (action (foldersIn out))

-- | Step 2 on the main chain of the regtest folder, into the folders of
-- a test: its marker. One bucket of each kind and one range of heights,
-- which is the least that a later step reads. A step that fails stops
-- the test.
scanRegtest :: FilePath -> IO Marker
scanRegtest out = scanInto out inOrder blocksFolder >>= either (fail . describeFailure) (pure . (.marker))

-- | The settings of a whole build in the folders of a test: two
-- processors, 2 GiB for the build, whatever the test process holds, and
-- every block of the chain of the node, which the regtest files have to
-- block 240.
buildSettings :: FilePath -> FirstBuild.Settings
buildSettings out = (FirstBuild.settingsFor (foldersIn out)) {FirstBuild.processors = Just 2, FirstBuild.memory = Just (2 * 1024 * 1024 * 1024), FirstBuild.unsettledBlocks = 0}

-- | A whole build on a folder of the regtest network: what it gives, and
-- what it told, in its order.
wholeBuild :: FirstBuild.Settings -> FilePath -> IO (Either FirstBuild.BuildFailure Manifest, [FirstBuild.Event])
wholeBuild settings path = do
  node <- openBlocksFolder btcRegTest path
  told <- newIORef []
  result <- FirstBuild.firstBuild settings node (\event -> modifyIORef' told (event :))
  (result,) . reverse <$> readIORef told

-- | A whole build that must succeed, into a new temporary folder, with
-- changed settings: the action gets the folder and what the build told.
-- The index is in its folder @index@.
builtIndex :: (FirstBuild.Settings -> FirstBuild.Settings) -> FilePath -> (FilePath -> [FirstBuild.Event] -> IO a) -> IO a
builtIndex change path action =
  withFolderOf [] $ \out -> do
    (result, events) <- wholeBuild (change (buildSettings out)) path
    either (fail . FirstBuild.describeBuildFailure) (const (action out events)) result

-- | Runs an action while the process holds this count of bytes more
-- ('held'), and frees them after it. For a build in a process that
-- holds memory of its own, as a test process holds what the specs
-- before it left.
holding :: Int -> IO a -> IO a
holding bytes action = bracket (held bytes) free (const action)

-- | A whole build during which the process takes this count of bytes
-- more ('held') at the first event that matches, until the build ends:
-- for a step that starts in a process that grew since the build read
-- the machine, as the steps before it can leave memory in it.
grownAt :: (FirstBuild.Event -> Bool) -> Int -> FirstBuild.Settings -> FilePath -> IO (Either FirstBuild.BuildFailure Manifest)
grownAt matches bytes settings path = do
  node <- openBlocksFolder btcRegTest path
  taken <- newIORef Nothing
  let grow event = when (matches event) (readIORef taken >>= maybe (held bytes >>= writeIORef taken . Just) (const (pure ())))
  FirstBuild.firstBuild settings node grow `finally` (readIORef taken >>= mapM_ free)

-- | This count of bytes of the C heap, every byte of it written, so
-- that the system gives them pages: memory that the process holds.
held :: Int -> IO (Ptr Word8)
held bytes = do
  memory <- mallocBytes bytes
  fillBytes memory 1 bytes
  pure memory

-- | A whole build that is stopped, as by a signal, at the first event
-- that matches: from inside a step when the event is in one. Fails the
-- test when no event matches.
stoppedAt :: (FirstBuild.Event -> Bool) -> FirstBuild.Settings -> FilePath -> IO ()
stoppedAt matches settings path = do
  node <- openBlocksFolder btcRegTest path
  result <- try (FirstBuild.firstBuild settings node (\event -> when (matches event) (throwIO Stopped)))
  case result of
    Left Stopped -> pure ()
    Right _ -> fail "the build ended before the event where it should stop"

-- | Whether an event is the start of a step.
startOf :: Step -> FirstBuild.Event -> Bool
startOf step = \case
  FirstBuild.Started started _ -> started == step
  _ -> False

-- | Whether an event is the first part that a step did: an event from
-- inside the step.
firstPartOf :: Step -> FirstBuild.Event -> Bool
firstPartOf step = \case
  FirstBuild.Progress working 1 _ -> working == step
  _ -> False

-- | Whether an event is the end of a step.
endOf :: Step -> FirstBuild.Event -> Bool
endOf step = \case
  FirstBuild.Complete complete _ _ -> complete == step
  _ -> False

-- | Whether an event is the removal of a part of the files of step 2.
releaseOf :: ScanPart -> FirstBuild.Event -> Bool
releaseOf part = \case
  FirstBuild.Released released -> released == part
  _ -> False

-- | The exception that stops a build in a test.
data Stopped = Stopped
  deriving (Show)

instance Exception Stopped

-- | What a build did with its files, without the times and the counts.
data Milestone
  = -- | a step is complete, and whether it did any work
    Done Step Bool
  | -- | a part of the files of step 2 was deleted
    Gone ScanPart
  | -- | step 2 runs again, for this reason
    Again FirstBuild.Rescan
  deriving (Eq, Show)

-- | The milestones of the events of a build, in their order.
milestones :: [FirstBuild.Event] -> [Milestone]
milestones events = [milestone | Just milestone <- map of_ events]
  where
    of_ = \case
      FirstBuild.Complete step _ outcome -> Just (Done step (didWork outcome))
      FirstBuild.Released part -> Just (Gone part)
      FirstBuild.ScanAgain reason -> Just (Again reason)
      _ -> Nothing
    didWork = \case
      FirstBuild.ScanDone done -> isJust done.cost
      FirstBuild.SpendersDone done -> isJust done.cost
      FirstBuild.TxidsDone done -> isJust done.cost
      FirstBuild.AddressesDone done -> isJust done.cost

-- | The steps that did work, in their order.
worked :: [FirstBuild.Event] -> [Step]
worked events = [step | Done step True <- milestones events]

-- | For each step, in the order of its first report, the counts that it
-- reported as done and the count of its parts.
progress :: [FirstBuild.Event] -> [(Step, [Int], [Int])]
progress events = [(step, [done | (s, done, _) <- reports, s == step], nub [parts | (s, _, parts) <- reports, s == step]) | step <- nub [s | (s, _, _) <- reports]]
  where
    reports = [(step, done, parts) | FirstBuild.Progress step done parts <- events]

-- | What a step is given in the folders of a test, for this count of
-- processors and this memory in bytes.
stepSettings :: FilePath -> Int -> Int -> Settings
stepSettings out processors memory = Settings {folders = foldersIn out, machine = Machine {processors, memory, openFiles = 1024}}

-- | Step 3 on what step 2 left in the folders of a test, with the
-- survey of a folder of the regtest network, for this count of
-- processors and this memory in bytes.
spendersInto :: FilePath -> Int -> Int -> FilePath -> IO (Either Spenders.SpendersFailure Spenders.Spent)
spendersInto out processors memory path = do
  (folder, survey) <- surveyed path
  Spenders.spendersToFiles (stepSettings out processors memory) folder survey.tree survey.pairing (\_ -> pure ())

-- | Steps 2 and 3 on the regtest folder into a new temporary folder,
-- with a plan of step 2, and this count of processors and this memory
-- for step 3. Both must succeed: the action gets the folders and what
-- step 3 gives.
spent :: Plan -> Int -> Int -> (ScanFolders -> Spenders.Spent -> IO a) -> IO a
spent plan processors memory action =
  withFolderOf [] $ \out -> do
    _ <- scanInto out plan blocksFolder >>= either (fail . describeFailure) pure
    spendersInto out processors memory blocksFolder >>= either (fail . Spenders.describeSpendersFailure) (action (foldersIn out))

-- | Step 5 on what step 2 left in the folders of a test, which must
-- succeed: what it gives.
txidsInto :: FilePath -> IO Txids.Written
txidsInto out =
  Txids.buildTxids (stepSettings out 2 (1024 * 1024 * 1024)) (\_ -> pure ())
    >>= either (fail . Txids.describeTxidsFailure) pure

-- | The steps before step 4 on the regtest folder, into the folders of
-- a test, with a plan of step 2: steps 2, 3 and 5, which must succeed.
beforeAddresses :: Plan -> FilePath -> IO ()
beforeAddresses plan out = do
  _ <- scanInto out plan blocksFolder >>= either (fail . describeFailure) pure
  _ <- spendersInto out 2 (1024 * 1024 * 1024) blocksFolder >>= either (fail . Spenders.describeSpendersFailure) pure
  _ <- txidsInto out
  pure ()

-- | Step 4 on what the steps before left in the folders of a test,
-- with a folder of the regtest network, for this count of processors
-- and this memory in bytes, with parts of the test in the place of the
-- usual ones. The ranks of the buckets that the step reports are left
-- out.
addressesWith :: (Addresses.Custom -> Addresses.Custom) -> FilePath -> Int -> Int -> FilePath -> IO (Either Addresses.AddressesFailure Addresses.Written)
addressesWith change out processors memory path = do
  (folder, _) <- surveyed path
  Addresses.addressesWith (change (Addresses.usual folder)) (stepSettings out processors memory) folder (\_ -> pure ())

-- | The same on the regtest folder, as the indexer runs the step.
addressesInto :: FilePath -> Int -> Int -> IO (Either Addresses.AddressesFailure Addresses.Written)
addressesInto out processors memory = addressesWith id out processors memory blocksFolder

-- | Steps 2, 3, 5 and 4 on the regtest folder into a new temporary
-- folder, with a plan of step 2, and this count of processors and this
-- memory for step 4. All must succeed: the action gets the temporary
-- folder and what step 4 gives.
addressed :: Plan -> Int -> Int -> (FilePath -> Addresses.Written -> IO a) -> IO a
addressed plan processors memory action =
  withFolderOf [] $ \out -> do
    beforeAddresses plan out
    addressesInto out processors memory >>= either (fail . Addresses.describeAddressesFailure) (action out)
