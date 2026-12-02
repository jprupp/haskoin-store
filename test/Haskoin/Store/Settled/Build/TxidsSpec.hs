{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Step 5 of the first build: on what step 2 leaves for the regtest
-- folder, compared with @chain.json@, and on starts of ids that are made
-- up, written out in hex.
--
-- The literal keys of the regtest file were computed from @chain.json@
-- with Python, with no code of the indexer: the records are
-- @sorted(bytes.fromhex(t["txid"])[::-1][:8] + n.to_bytes(4, "big"))@
-- for the transactions @t@ of all its blocks, with their numbers @n@.
-- Each comment names the record.
module Haskoin.Store.Settled.Build.TxidsSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (toShort)
import Data.Either (isRight)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.Txids
import Haskoin.Store.Settled.Build.TxidsFiles
import Haskoin.Store.Settled.Build.TxidsPlan (Plan (..))
import Haskoin.Store.Settled.Files.Sorted (FirstKeys, loadKeys)
import Haskoin.Store.Settled.Files.Txids (candidates, idPrefix, txidKeySize)
import Haskoin.Store.Settled.Hex (blockHash, hex, txHash)
import Haskoin.Validation.NodeFiles (File, bytesFile)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Build.Runs (foldersIn, scanRegtest, stepSettings, writtenFiles)
import Haskoin.Store.Settled.Build.Scan (releaseParts)
import Haskoin.Store.Settled.Build.Step (Settings)
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix (..))
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  beforeAll loadIds $ do
    regtestSpec
    plansSpec
  madeUpSpec
  markerSpec
  failureSpec

-- | The file of the regtest chain, with one bucket.
regtestSpec :: SpecWith [(Int, Text)]
regtestSpec = describe "buildTxidsWithPlan, on the 530 transactions of the regtest chain" $ do
  it "writes 6,360 bytes: for each transaction the first 8 bytes of its id and its number, sorted by their 12 bytes" $ \ids ->
    afterScan $ \out -> do
      _ <- built single out
      bytes <- BS.readFile (txidsFile (foldersIn out))
      -- 530 records of 12 bytes
      BS.length bytes `shouldBe` 6360
      bytes `shouldBe` BS.concat (sort (map record ids))
  it "writes a table of the two blocks of 341 and 189 records: the first keys 00d80ccf766eafe7 at byte 0 and a7be6d358c4b8340 at byte 4,092" $ \_ ->
    afterScan $ \out -> do
      _ <- built single out
      -- Records 0 and 341: 00d80ccf766eafe70000012c and
      -- a7be6d358c4b83400000009e. 341 × 12 = 4,092 = 0xffc
      BS.readFile (txidKeysFile (foldersIn out)) `shouldReturn` BS.concat (map hex ["00d80ccf766eafe7", "000000000000", "a7be6d358c4b8340", "000000000ffc"])
  it "finds each transaction of chain.json by its id, through Files.Txids, with its number" $ \ids ->
    afterScan $ \out -> do
      _ <- built single out
      (keys, file) <- lookupsIn out
      found <- mapM (\(_, txid) -> candidates keys file (idPrefix (txHash txid))) ids
      found `shouldBe` [Right [fromIntegral number] | (number, _) <- ids]
  it "leaves the marker of block 240, the tip, with 530 transactions, 1 bucket, a table of 28 bytes, and no two transactions with the same start of id" $ \_ ->
    afterScan $ \out -> do
      written <- built single out
      written.marker `shouldBe` TxidsMarker {tipHeight = 240, tipHash = "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", transactions = 530, buckets = 1, keysBytes = 28, sameStarts = 0}
      readTxidsMarker (foldersIn out) `shouldReturn` Just written.marker
  it "leaves a file of the transactions that share the start of their id, with no transaction in it" $ \_ ->
    afterScan $ \out -> do
      _ <- built single out
      readSameStarts (foldersIn out) `shouldReturn` Right []
  it "reads txids.dat twice and writes the file and its table, and has one bucket of 530 records" $ \_ ->
    afterScan $ \out -> do
      written <- built single out
      -- 2 × 530 × 8 = 8,480, and 6,360 + 28
      fmap (\cost -> (cost.groups, cost.smallestBucket, cost.largestBucket, cost.bytesRead, cost.bytesWritten)) written.cost
        `shouldBe` Just (1, 530, 530, 8480, 6388)
  it "leaves the files of step 2 as they were" $ \_ ->
    afterScan $ \out -> do
      scanFiles <- writtenFiles (out </> "build" </> "scan")
      _ <- built single out
      writtenFiles (out </> "build" </> "scan") `shouldReturn` scanFiles

-- | The same file with other plans.
plansSpec :: SpecWith [(Int, Text)]
plansSpec = describe "buildTxidsWithPlan, with other plans" $ do
  it "writes the same file with 7 buckets, 3 threads, chunks of 100 starts and a group for each bucket" $ \ids ->
    afterScan $ \out -> do
      written <- built many out
      BS.readFile (txidsFile (foldersIn out)) `shouldReturn` BS.concat (sort (map record ids))
      -- No two buckets fit in 90 records: Counter of the first 4 bytes
      -- times 7, divided by 2^32, gives 68, 65, 79, 85, 85, 66 and 82
      fmap (\cost -> (cost.groups, cost.smallestBucket, cost.largestBucket)) written.cost `shouldBe` Just (7, 65, 85)
  it "starts a block of the table at each of the 7 buckets, and still finds each transaction with its number" $ \ids ->
    afterScan $ \out -> do
      written <- built many out
      -- 7 entries of 14 bytes
      written.marker.keysBytes `shouldBe` 98
      (keys, file) <- lookupsIn out
      found <- mapM (\(_, txid) -> candidates keys file (idPrefix (txHash txid))) ids
      found `shouldBe` [Right [fromIntegral number] | (number, _) <- ids]
  it "starts the second block of the table at the first record of the second of 2 buckets: 80970c46c906d6e6 at byte 3,036" $ \_ ->
    afterScan $ \out -> do
      _ <- built Plan {tasks = 1, buckets = 2, chunkStarts = 4096, groupBytes = 100000} out
      -- Record 253, 80970c46c906d6e600000093, is the first whose first
      -- byte is 0x80 or more. 253 × 12 = 3,036 = 0xbdc
      BS.readFile (txidKeysFile (foldersIn out)) `shouldReturn` BS.concat (map hex ["00d80ccf766eafe7", "000000000000", "80970c46c906d6e6", "000000000bdc"])
  it "writes the same file and the same table with one thread, one chunk and one group as with 3 threads, chunks of 100 and 7 groups" $ \_ ->
    afterScan $ \out -> withFolderOf [] $ \other -> do
      _ <- scanRegtest other
      _ <- built many out
      _ <- built Plan {tasks = 1, buckets = 7, chunkStarts = 1000, groupBytes = 100000} other
      writtenFiles (out </> "index") `shouldReturnSame` writtenFiles (other </> "index")
  where
    shouldReturnSame a b = do
      x <- a
      y <- b
      x `shouldBe` y

-- | Starts of ids that are made up.
madeUpSpec :: Spec
madeUpSpec = describe "buildTxidsWithPlan, on starts that are made up" $ do
  -- Transactions 0 and 2 have the same start. With 4 buckets, 0 and 1
  -- are in bucket 1, 4 and 1 in bucket 0, none in bucket 2, and 3 in
  -- bucket 3.
  let five = ["4000000000000001", "0000000000000002", "4000000000000001", "c000000000000000", "0000000000000001"]
      fiveFile =
        BS.concat
          [ hex "000000000000000100000004",
            hex "000000000000000200000001",
            hex "400000000000000100000000",
            hex "400000000000000100000002",
            hex "c00000000000000000000003"
          ]
      -- 4 buckets, 2 threads, chunks of 2 starts, groups of 2 records
      small = Plan {tasks = 2, buckets = 4, chunkStarts = 2, groupBytes = 24}
  it "writes two transactions whose ids start with the same 8 bytes both, side by side, by their numbers" $
    withStarts five $ \out -> do
      _ <- built small out
      BS.readFile (txidsFile (foldersIn out)) `shouldReturn` fiveFile
  it "gives both transactions of the same start as candidates, newest first" $
    withStarts five $ \out -> do
      _ <- built small out
      (keys, file) <- lookupsIn out
      candidates keys file (prefix "4000000000000001") `shouldReturn` Right [2, 0]
  it "notes the two transactions of the same start for step 4, and counts them in its marker" $
    withStarts five $ \out -> do
      written <- built small out
      readSameStarts (foldersIn out) `shouldReturn` Right [[0, 2]]
      written.marker.sameStarts `shouldBe` 2
  it "notes the same transactions with one bucket and one thread" $
    withStarts five $ \out -> do
      _ <- built Plan {tasks = 1, buckets = 1, chunkStarts = 100, groupBytes = 1000} out
      readSameStarts (foldersIn out) `shouldReturn` Right [[0, 2]]
  it "notes the groups of several buckets in the order of the starts" $
    -- Transactions 0 and 3 are in the last of 4 buckets, and 1, 2 and 4
    -- in the first
    withStarts ["c000000000000007", "0000000000000009", "0000000000000009", "c000000000000007", "0000000000000009"] $ \out -> do
      written <- built small out
      readSameStarts (foldersIn out) `shouldReturn` Right [[1, 2, 4], [0, 3]]
      written.marker.sameStarts `shouldBe` 5
  it "starts a block of the table at each bucket that has records, and none at the empty one" $
    withStarts five $ \out -> do
      written <- built small out
      -- The first records of buckets 0, 1 and 3, at bytes 0, 24 and 48
      BS.readFile (txidKeysFile (foldersIn out))
        `shouldReturn` BS.concat (map hex ["0000000000000001", "000000000000", "4000000000000001", "000000000018", "c000000000000000", "000000000030"])
      -- Buckets 0 and 1 alone, then buckets 2 and 3: 0 + 1 records
      fmap (\cost -> (cost.groups, cost.smallestBucket, cost.largestBucket)) written.cost `shouldBe` Just (3, 0, 2)
  it "writes the same file with one bucket, one thread and one chunk, and a table of one block" $
    withStarts five $ \out -> do
      _ <- built Plan {tasks = 1, buckets = 1, chunkStarts = 100, groupBytes = 1000} out
      BS.readFile (txidsFile (foldersIn out)) `shouldReturn` fiveFile
      BS.readFile (txidKeysFile (foldersIn out)) `shouldReturn` BS.concat (map hex ["0000000000000001", "000000000000"])
  it "writes starts that are all in one of 4 buckets: the others are empty" $
    withStarts ["7f00000000000000", "4000000000000000", "5555555555555555"] $ \out -> do
      written <- built Plan {tasks = 2, buckets = 4, chunkStarts = 2, groupBytes = 1000} out
      BS.readFile (txidsFile (foldersIn out))
        `shouldReturn` hex "400000000000000000000001" <> hex "555555555555555500000002" <> hex "7f0000000000000000000000"
      fmap (\cost -> (cost.groups, cost.smallestBucket, cost.largestBucket)) written.cost `shouldBe` Just (1, 0, 3)
  it "keeps 400 transactions with the same start in one block of 4,800 bytes, and starts the next block after them" $
    withStarts (replicate 400 "1100000000000000" <> ["2200000000000000"]) $ \out -> do
      _ <- built Plan {tasks = 2, buckets = 4, chunkStarts = 2, groupBytes = 100000} out
      -- 400 × 12 = 4,800 = 0x12c0
      BS.readFile (txidKeysFile (foldersIn out)) `shouldReturn` BS.concat (map hex ["1100000000000000", "000000000000", "2200000000000000", "0000000012c0"])
  it "writes an empty file and an empty table for a chain of no transaction" $
    withStarts [] $ \out -> do
      written <- built small out
      mapM (BS.readFile . ($ foldersIn out)) [txidsFile, txidKeysFile] `shouldReturn` ["", ""]
      (written.marker.transactions, written.marker.keysBytes) `shouldBe` (0, 0)

-- | A run that finds a marker, and a run that finds none.
markerSpec :: Spec
markerSpec = describe "the marker of buildTxidsWithPlan" $ do
  it "does nothing when the marker of the chain is there: a file that was changed since stays changed" $
    afterScan $ \out -> do
      first <- built single out
      BS.writeFile (txidsFile (foldersIn out)) "changed"
      second <- built single out
      (second.cost, second.marker) `shouldBe` (Nothing, first.marker)
      BS.readFile (txidsFile (foldersIn out)) `shouldReturn` "changed"
  it "starts from nothing when there is no marker: the files of a run that stopped are deleted, and the new files are whole" $
    afterScan $ \out -> do
      let folders = foldersIn out
      createDirectoryIfMissing True (txidsFolder folders)
      BS.writeFile (txidsFolder folders </> "left.over") "x"
      BS.writeFile (txidsFile folders) "a few records"
      BS.writeFile (txidKeysFile folders) "a few keys"
      written <- built single out
      isJust written.cost `shouldBe` True
      doesFileExist (txidsFolder folders </> "left.over") `shouldReturn` False
      doesFileExist (sameStartsFile folders) `shouldReturn` True
      -- 530 records of 12 bytes, and 2 entries of 14
      mapM (fmap BS.length . BS.readFile . ($ folders)) [txidsFile, txidKeysFile] `shouldReturn` [6360, 28]
  it "starts from nothing when the marker is the one of another chain" $
    afterScan $ \out -> do
      first <- built single out
      BS.writeFile (txidsMarkerFile (foldersIn out)) (encodeTxidsMarker (TxidsMarker 239 first.marker.tipHash 530 1 28 0))
      second <- built single out
      (isJust second.cost, second.marker) `shouldBe` (True, first.marker)
  it "keeps txids.dat of step 2, which step 3 reads too" $
    afterScan $ \out -> do
      _ <- built single out
      doesFileExist (txIdsFile (foldersIn out)) `shouldReturn` True
  it "tells the caller each of 7 buckets once" $
    afterScan $ \out -> do
      told <- newIORef []
      result <- buildTxidsWithPlan many (settingsIn out) (\bucket -> modifyIORef' told (bucket :))
      result `shouldSatisfy` isRight
      sort <$> readIORef told `shouldReturn` [0 .. 6]

-- | A step that cannot run.
failureSpec :: Spec
failureSpec = describe "a step 5 that stops" $ do
  it "stops, and deletes nothing, when its marker is gone and the build deleted txids.dat since a complete run" $
    afterScan $ \out -> do
      let folders = foldersIn out
      _ <- built single out
      _ <- releaseParts folders [IdStarts]
      removeFile (txidsMarkerFile folders)
      written <- mapM BS.readFile [txidsFile folders, txidKeysFile folders, sameStartsFile folders]
      fmap (.marker) <$> runSingle out `shouldReturn` Left (InputDeleted IdStarts)
      mapM BS.readFile [txidsFile folders, txidKeysFile folders, sameStartsFile folders] `shouldReturn` written
  it "stops, and deletes nothing, when its marker is gone and txids.dat is cut" $
    afterScan $ \out -> do
      let folders = foldersIn out
      _ <- built single out
      removeFile (txidsMarkerFile folders)
      written <- mapM BS.readFile [txidsFile folders, txidKeysFile folders, sameStartsFile folders]
      cutFile (txIdsFile folders) 4232
      _ <- runSingle out
      mapM BS.readFile [txidsFile folders, txidKeysFile folders, sameStartsFile folders] `shouldReturn` written
  it "stops when step 2 has no marker" $
    withFolderOf [] $ \out ->
      fmap (.marker) <$> runSingle out `shouldReturn` Left NoScan
  it "stops when txids.dat has fewer bytes than the transactions of the marker of step 2 need" $
    afterScan $ \out -> do
      -- 529 starts of 8 bytes, where 530 are needed
      cutFile (txIdsFile (foldersIn out)) 4232
      fmap (.marker) <$> runSingle out `shouldReturn` Left (StartsDiffer (txIdsFile (foldersIn out)) 4232 530)
  it "stops when txids.dat is not there" $
    afterScan $ \out -> do
      removeFile (txIdsFile (foldersIn out))
      fmap (.marker) <$> runSingle out `shouldReturn` Left (NoStarts (txIdsFile (foldersIn out)))
  it "stops when the marker of step 2 has more transactions than 4 bytes number" $
    withMarker 4294967297 "" $ \out ->
      fmap (.marker) <$> runSingle out `shouldReturn` Left (TooManyTransactions 4294967297)
  it "says how many bytes txids.dat has and needs" $
    describeTxidsFailure (StartsDiffer "build/scan/txids.dat" 4232 530)
      `shouldBe` "build/scan/txids.dat has 4232 bytes, where the 530 transactions of the marker of step 2 need 4240. Delete the folder of the build to start the first build again."
  it "says that the build deleted txids.dat" $
    describeTxidsFailure (InputDeleted IdStarts)
      `shouldBe` "The build deleted the starts of the transaction ids of the scan when the steps that read them were complete. The build must start again from the scan of the blocks."
  it "says that step 2 is not complete" $
    describeTxidsFailure NoScan `shouldBe` "The file of transaction ids needs step 2 of the first build, which is not complete."

-- | The number and the id of each transaction of @chain.json@.
loadIds :: IO [(Int, Text)]
loadIds = do
  chain <- loadChain
  pure (zip [0 ..] [tx.txid | node <- chain, tx <- node.transactions])

-- | The record of a transaction of @chain.json@: the node prints an id
-- as the reverse of its bytes.
record :: (Int, Text) -> ByteString
record (number, txid) = BS.take 8 (BS.reverse (hex txid)) <> BL.toStrict (toLazyByteString (word32BE (fromIntegral number)))

-- | The start of an id from its hex.
prefix :: Text -> IdPrefix
prefix = IdPrefix . toShort . hex

-- | One thread, one bucket and one chunk.
single :: Plan
single = Plan {tasks = 1, buckets = 1, chunkStarts = 4096, groupBytes = 100000}

-- | 7 buckets, 3 threads, chunks of 100 starts, and groups of 90 records
-- at most.
many :: Plan
many = Plan {tasks = 3, buckets = 7, chunkStarts = 100, groupBytes = 12 * 90}

-- | The settings of a test: the machine is not read with a plan.
settingsIn :: FilePath -> Settings
settingsIn out = stepSettings out 4 (1024 * 1024 * 1024)

-- | Step 5 with a plan in the folders of a test, which must succeed.
built :: Plan -> FilePath -> IO Written
built plan out = buildTxidsWithPlan plan (settingsIn out) (\_ -> pure ()) >>= either (fail . describeTxidsFailure) pure

-- | Step 5 with the plan 'single' in the folders of a test.
runSingle :: FilePath -> IO (Either TxidsFailure Written)
runSingle out = buildTxidsWithPlan single (settingsIn out) (\_ -> pure ())

-- | Step 2 on the regtest folder into a new temporary folder, then the
-- action with that folder.
afterScan :: (FilePath -> IO a) -> IO a
afterScan action = withFolderOf [] $ \out -> scanRegtest out >> action out

-- | A new temporary folder where step 2 left these starts of ids, one for
-- each transaction, in hex, and a marker that counts them.
withStarts :: [Text] -> (FilePath -> IO a) -> IO a
withStarts starts = withMarker (length starts) (BS.concat (map hex starts))

-- | A new temporary folder where step 2 left these bytes of txids.dat,
-- and a marker of this count of transactions.
withMarker :: Int -> ByteString -> (FilePath -> IO a) -> IO a
withMarker transactions starts action =
  withFolderOf [] $ \out -> do
    let folders = foldersIn out
    createDirectoryIfMissing True (scanFolder folders)
    BS.writeFile (txIdsFile folders) starts
    BS.writeFile (markerFile folders) . encodeMarker $
      Marker
        { tipHeight = 7,
          tipHash = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
          places = BS.replicate 32 0,
          transactions,
          inputs = 0,
          outputs = 0,
          heightRanges = VU.fromList [0],
          spendCounts = VU.fromList [0],
          fundingCounts = VU.fromList [0],
          historyCounts = VU.fromList [0],
          idBuckets = 1,
          released = []
        }
    action out

-- | The table of the file of a test, and the file, for lookups.
lookupsIn :: FilePath -> IO (FirstKeys, File IO)
lookupsIn out = do
  bytes <- BS.readFile (txidsFile (foldersIn out))
  stored <- BS.readFile (txidKeysFile (foldersIn out))
  keys <- either fail pure (loadKeys txidKeySize (BS.length bytes) stored)
  pure (keys, bytesFile bytes)
