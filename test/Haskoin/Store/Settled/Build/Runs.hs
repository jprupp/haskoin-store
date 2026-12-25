-- | Steps 2 and 3 of the first build on a folder of the regtest network,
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
    packedRecordsOf,
    packed,
    unpacked,
    writtenFiles,
    overwriteAt,
    overwritePacked,

    -- * Step 2
    planWith,
    plain,
    inOrder,
    scanInto,
    scanned,

    -- * Step 3
    spendersInto,
    spent,
  )
where

import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BSI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sortOn)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import Foreign.Storable (Storable)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.BlockFiles (BlockReader)
import Haskoin.Store.Bootstrap.Survey (Survey (..))
import Haskoin.Store.NodeFiles.ChainMap (Pairing (..), bestChain)
import Haskoin.Store.Settled.Build.Packed
import Haskoin.Store.Settled.Build.Scan
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..), Plan (..))
import Haskoin.Store.Settled.Build.Spenders qualified as Spenders
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))

-- | The records of a file that holds whole records of one type.
recordsOf :: (Storable a) => FilePath -> IO [a]
recordsOf path =
  maybe (fail (path <> " does not hold whole records")) (pure . VS.toList) . storedRecords =<< BS.readFile path

-- | The blocks that the records are packed in.
packed :: Form -> ByteString -> IO [ByteString]
packed form records = do
  blocks <- newIORef []
  allocaBytes packBufferBytes $ \buffer ->
    unsafeUseAsCStringLen records $ \(from, size) ->
      packBlocks form buffer (castPtr from) (size `div` form.recordBytes) $ \block bytes -> do
        copied <- BS.packCStringLen (castPtr block, bytes)
        modifyIORef' blocks (copied :)
  reverse <$> readIORef blocks

-- | The records of a file of packed records, or 'Nothing' if it is cut.
unpacked :: Form -> ByteString -> IO (Maybe ByteString)
unpacked form file =
  unsafeUseAsCStringLen file $ \(from, size) ->
    countRecords (castPtr from) size
      >>= traverse (\count -> BSI.create (count * form.recordBytes) (unpackAll form (castPtr from) size))

-- | The bytes of the records of a file that a step wrote.
unpackedFile :: Form -> FilePath -> IO ByteString
unpackedFile form path =
  BS.readFile path >>= unpacked form >>= maybe (fail (path <> " does not end with a whole block")) pure

-- | The records of a file of packed records.
packedRecordsOf :: (Storable a) => Form -> FilePath -> IO [a]
packedRecordsOf form path =
  maybe (fail (path <> " does not hold whole records")) (pure . VS.toList) . storedRecords =<< unpackedFile form path

-- | 'overwriteAt' for a file of packed records: the offset is one in the
-- records as they are in memory.
overwritePacked :: Form -> FilePath -> Int -> ByteString -> IO ()
overwritePacked form path at bytes = do
  records <- unpackedFile form path
  BS.writeFile path . BS.concat =<< packed form (replacedAt at bytes records)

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
  BS.writeFile path (replacedAt at bytes file)

replacedAt :: Int -> ByteString -> ByteString -> ByteString
replacedAt at bytes file = BS.take at file <> bytes <> BS.drop (at + BS.length bytes) file

-- | A plan of three scans, with these ranges of heights and these bytes
-- for each buffer.
planWith :: [BlockHeight] -> Int -> Plan
planWith ranges bufferBytes =
  Plan
    { scanners = 3,
      readers = 2,
      filesInMemory = 4,
      heightRanges = VU.fromList ranges,
      bufferBytes
    }

-- | Three ranges of heights, and buffers of 136 bytes: four spend
-- records.
plain :: Plan
plain = planWith [0, 100, 200] 136

-- | One scan of one file at a time and one range of heights: the
-- records are in the files in the order of the scan.
inOrder :: Plan
inOrder =
  Plan
    { scanners = 1,
      readers = 1,
      filesInMemory = 1,
      heightRanges = VU.fromList [0],
      bufferBytes = 4096
    }

-- | The index folder and the build folder of a test, in its temporary
-- folder.
foldersIn :: FilePath -> ScanFolders
foldersIn out = ScanFolders (out </> "index") (out </> "build")

-- | A folder of the regtest network, open, with its survey.
surveyed :: FilePath -> IO (BlockReader 'BtcRegTest, Survey)
surveyed path = (,) <$> openRegtest path <*> surveyOf path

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

-- | What a step is given in the folders of a test, for this count of
-- processors and this memory in bytes.
stepSettings :: FilePath -> Int -> Int -> ScanSettings
stepSettings out processors memory =
  ScanSettings {folders = foldersIn out, machine = Machine {processors, memory, openFiles = 1024}}

-- | Step 3 on what step 2 left in the folders of a test, with what step
-- 2 gave and the best chain of a folder of the regtest network, for this
-- count of processors and this memory in bytes.
spendersInto :: FilePath -> Int -> Int -> FilePath -> Marker -> IO (Either Spenders.SpendersFailure Spenders.Spent)
spendersInto out processors memory path marker = do
  (folder, survey) <- surveyed path
  let chain = bestChain survey.tree survey.pairing
  Spenders.spendersToFiles (stepSettings out processors memory) folder marker chain (\_ -> pure ())

-- | Steps 2 and 3 on the regtest folder into a new temporary folder,
-- with a plan of step 2, and this count of processors and this memory
-- for step 3. Both must succeed: the action gets the folders and what
-- step 3 gives.
spent :: Plan -> Int -> Int -> (ScanFolders -> Spenders.Spent -> IO a) -> IO a
spent plan processors memory action =
  withFolderOf [] $ \out -> do
    scan <- scanInto out plan blocksFolder >>= either (fail . describeFailure) pure
    spendersInto out processors memory blocksFolder scan.marker
      >>= either (fail . Spenders.describeSpendersFailure) (action (foldersIn out))
