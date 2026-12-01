{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Steps 2 and 3 of the first build on the regtest folder, into a
-- temporary folder: the file of spenders, the bits of the unspent
-- outputs and the table of blocks are read back and compared with
-- @chain.json@ and @files.json@.
--
-- The numbers were computed from @chain.json@ with Python, with no code
-- of the indexer. The transactions and the outputs are numbered in the
-- order of the chain, from 0. The chain has 530 transactions and 1,343
-- outputs, and 836 inputs that are not of a coinbase, each of another
-- output: 507 outputs are unspent.
module Haskoin.Store.Settled.Build.SpendersSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32LE)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isRight)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (elemIndex, isPrefixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Word (Word32)
import Haskoin.Store.Settled.Build.Runs
import Haskoin.Store.Settled.Build.Scan (describeFailure, releaseParts)
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..), Plan (..))
import Haskoin.Store.Settled.Build.SpendJoin (SpendRefusal (..))
import Haskoin.Store.Settled.Build.Spenders
import Haskoin.Store.Settled.Build.SpendersFiles
import Haskoin.Store.Settled.Build.Step (Settings (..))
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), decodeEntry)
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Validation.NodeFiles (Place (..))
import Haskoin.Store.Settled.Node.BlocksFolder (Survey (..))
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads (loadPlacedBlocks, loadPlacedUndo)
import Haskoin.Store.Settled.Scan.BuildRecord (SpendRecord (..))
import System.Directory (removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  beforeAll loadChain $ do
    spendersSpec
    bitsSpec
    blocksSpec
    tasksSpec
    tipSpec
  markerSpec
  refusedSpec
  twinsSpec
  messagesSpec

-- | A memory that holds every task of the regtest chain at once.
ample :: Int
ample = 1000000000

-- | The number of the transaction that spends each output of blocks of
-- @chain.json@, in the order of the outputs: each input that is not of
-- a coinbase names the id and the index of the output that it spends.
spendersOf :: [NodeBlock] -> [Maybe Word32]
spendersOf nodes = [Map.lookup (tx.txid, index) spenders | tx <- txs, index <- [0 .. length tx.outputs - 1]]
  where
    txs = concatMap (.transactions) nodes
    spenders = Map.fromList [((txid, index), number) | (number, tx) <- zip [0 ..] txs, NodeInput {txid = Just txid, vout = Just index} <- tx.inputs]

-- | The bytes of a file of spenders: 4 bytes for each output, least
-- significant first, and ffffffff for an output with no spender.
spenderBytes :: [Maybe Word32] -> ByteString
spenderBytes = BL.toStrict . toLazyByteString . foldMap (word32LE . maybe 0xffffffff id)

-- | The spenders of a file of spenders, by output number.
readWords :: FilePath -> IO [Word32]
readWords path = do
  bytes <- BS.readFile path
  pure [BS.foldr' (\byte number -> number * 256 + fromIntegral byte) 0 (BS.take 4 (BS.drop at bytes)) | at <- [0, 4 .. BS.length bytes - 1]]

-- | The records of a table of blocks, by height.
readEntries :: FilePath -> IO [BlockEntry]
readEntries path = do
  bytes <- BS.readFile path
  either fail pure (mapM decodeEntry [BS.take 180 (BS.drop at bytes) | at <- [0, 180 .. BS.length bytes - 1]])

none :: Word32
none = 0xffffffff

spendersSpec :: SpecWith [NodeBlock]
spendersSpec = describe "spenders.dat of spendersToFiles" $ do
  it "holds, at 4 times the number of each output of chain.json, the number of the transaction whose input spends it, and ffffffff for an output that no input spends" $ \nodes ->
    spent plain 2 ample $ \folders _ ->
      BS.readFile (spendersFile folders) `shouldReturn` spenderBytes (spendersOf nodes)
  it "has 5,372 bytes: 4 for each of the 1,343 outputs" $ \_ ->
    spent plain 2 ample $ \folders _ ->
      BS.length <$> BS.readFile (spendersFile folders) `shouldReturn` 5372
  it "gives the first output of the coinbases of blocks 1 to 5 the transactions that spend them in blocks 121 to 123, and no spender to the others of the first 10 outputs" $ \_ ->
    -- Output 0 is the one of block 0. Each block from 1 has a coinbase
    -- of 2 outputs: 1 and 2, 3 and 4, and so on. The first of each is
    -- spent by transactions 122, 124, 125, 126 and 128, and its second
    -- output, which holds the witness commitment, by nothing.
    spent plain 2 ample $ \folders _ ->
      take 10 <$> readWords (spendersFile folders) `shouldReturn` [none, 122, none, 124, none, 125, none, 126, none, 128]
  it "gives the 7 outputs of block 127, numbers 574 to 580, their spenders in the same block: transaction 143 for output 576, and 144 for 577 and 578" $ \_ ->
    -- Block 127 has transactions 141 to 144. 142 has outputs 576 and
    -- 577, and 143 has outputs 578 and 579.
    spent plain 2 ample $ \folders _ ->
      take 7 . drop 574 <$> readWords (spendersFile folders) `shouldReturn` [none, none, 143, 144, 144, none, none]

bitsSpec :: SpecWith [NodeBlock]
bitsSpec = describe "the bits of the unspent outputs of spendersToFiles" $ do
  it "say unspent for each output of chain.json that no input spends, and for no other" $ \nodes ->
    spent plain 2 ample $ \folders _ -> do
      bits <- BS.readFile (unspentFile folders)
      filter (isUnspent bits) [0 .. 1342] `shouldBe` [number | (number, Nothing) <- zip [0 ..] (spendersOf nodes)]
  it "are 168 bytes for 1,343 outputs, and no bit is set after the last output" $ \_ ->
    -- 167 bytes for 1,336 outputs, and one byte for the last 7: 7f
    spent plain 2 ample $ \folders _ -> do
      bits <- BS.readFile (unspentFile folders)
      (BS.length bits, BS.last bits) `shouldBe` (168, 0x7f)
  it "start with 55 55 55 55 55 f5: of the first 40 outputs, each second one is spent, and the first 4 outputs of the next 8 are too" $ \_ ->
    -- 55 = 01010101: outputs 0, 2, 4 and 6 of 8 are unspent. f5 =
    -- 11110101: outputs 40, 42 and 44 to 47.
    spent plain 2 ample $ \folders _ ->
      BS.take 6 <$> BS.readFile (unspentFile folders) `shouldReturn` hex "5555555555f5"
  it "are counted in the marker: 507 unspent outputs, and 836 with a spender, of 1,343" $ \_ ->
    spent plain 2 ample $ \_ done ->
      -- 1,343 − 836 = 507
      done.marker `shouldBe` SpendersMarker {tipHeight = 240, tipHash = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", outputs = 1343, spent = 836, unspent = 507}

blocksSpec :: SpecWith [NodeBlock]
blocksSpec = describe "blocks.dat of spendersToFiles" $ do
  it "has 43,380 bytes: 180 for each of the 241 blocks" $ \_ ->
    spent plain 2 ample $ \folders _ ->
      BS.length <$> BS.readFile (blocksFile folders) `shouldReturn` 43380
  it "holds the header of each block of chain.json, and the places of the block and of its undo data that files.json gives" $ \nodes ->
    spent plain 2 ample $ \folders _ -> do
      entries <- readEntries (blocksFile folders)
      blocks <- loadPlacedBlocks
      undo <- loadPlacedUndo
      [(encode entry.header, Just entry.block, entry.undo) | entry <- entries]
        `shouldBe` [(hex node.header, Map.lookup (blockHash node.hash) blocks, Map.lookup (blockHash node.hash) undo) | node <- nodes]
  it "holds what chain.json gives each block: its transactions, its inputs, its outputs, its weight, its fees and the amount of its outputs" $ \nodes ->
    spent plain 2 ample $ \folders _ -> do
      entries <- readEntries (blocksFile folders)
      [(fromIntegral entry.txCount, fromIntegral entry.inputCount, fromIntegral entry.outputCount, fromIntegral entry.weight, entry.fees, entry.outputValue) | entry <- entries]
        `shouldBe` [ (node.txCount, sum [length tx.inputs | tx <- node.transactions], sum [length tx.outputs | tx <- node.transactions], node.weight, sum [fee | NodeTx {fee = Just fee} <- node.transactions], sum [output.amount | tx <- node.transactions, output <- tx.outputs])
                   | node <- nodes
                   ]
  it "gives each block the count of the transactions and of the outputs of the blocks of chain.json before it" $ \nodes ->
    spent plain 2 ample $ \folders _ -> do
      entries <- readEntries (blocksFile folders)
      [(fromIntegral entry.firstTx, fromIntegral entry.firstOutput) | entry <- entries]
        `shouldBe` zip (init (scanl (+) 0 [node.txCount | node <- nodes])) (init (scanl (+) 0 [sum [length tx.outputs | tx <- node.transactions] | node <- nodes]))
  it "numbers the 4 transactions of block 127 from 141 and its 7 outputs from 574, and the transaction of block 240 as 529, with outputs 1,341 and 1,342" $ \_ ->
    spent plain 2 ample $ \folders _ -> do
      entries <- readEntries (blocksFile folders)
      [(entry.firstTx, entry.txCount, entry.firstOutput, entry.outputCount) | entry <- [entries !! 127, entries !! 240]]
        `shouldBe` [(141, 4, 574, 7), (529, 1, 1341, 2)]
  it "sums the work of the chain: 2 for each block of the regtest network, so 2 at block 0 and 482 at block 240" $ \_ ->
    -- A header of the regtest network has the target 7fffff followed
    -- by zeros, which is half of 2^256: its work is 2. 241 × 2 = 482.
    spent plain 2 ample $ \folders _ -> do
      entries <- readEntries (blocksFile folders)
      map (.work) entries `shouldBe` [2, 4 .. 482]
  it "names the undo record that the scan chose for a block of a doubt, and not the one of the map: the one at offset 10,049 for block 210" $ \_ ->
    -- The doubt of Haskoin.Store.Settled.Build.ScanSpec: the record of block
    -- 210, at 10,116, says that the output is of block 300, and the one
    -- of its rival, at 10,049, has the bytes that block 210 needs
    withFolderOf regtestFiles $ \copy -> do
      putBytes copy "rev00003.dat" 10116 (hex "0101835800280049f6432bcd4b9ea228756810bd715be312731056" <> hex "e0cdba39bbc04adcc29ffee29307446a317c5b6c256e7363897b2e9c4931163c")
      withFolderOf [] $ \out -> do
        _ <- scanInto out inOrder copy >>= either (fail . describeFailure) pure
        _ <- spendersInto out 1 ample copy >>= either (fail . describeSpendersFailure) pure
        entries <- readEntries (blocksFile (foldersIn out))
        (entries !! 210).undo `shouldBe` Just (Place 3 10049 27)

-- | The files of the index and the bits that step 3 wrote.
results :: ScanFolders -> IO [ByteString]
results folders = mapM BS.readFile [spendersFile folders, unspentFile folders, blocksFile folders]

tasksSpec :: SpecWith [NodeBlock]
tasksSpec = describe "the ranges and the tasks of spendersToFiles" $ do
  it "writes the same three files with one range and one task, with 3 ranges and 3 tasks, and with 25 ranges of 10 heights and 4 tasks" $ \_ -> do
    one <- spent (planWith 4 [0] 64) 1 ample (\folders _ -> results folders)
    three <- spent plain 3 ample (\folders _ -> results folders)
    many <- spent (planWith 4 [0, 10 .. 240] 64) 4 ample (\folders _ -> results folders)
    (three, many) `shouldBe` (one, one)
  it "writes the spenders of chain.json with 25 ranges and 4 tasks: an output of a range is spent from any range after it" $ \nodes ->
    spent (planWith 4 [0, 10 .. 240] 64) 4 ample $ \folders _ ->
      BS.readFile (spendersFile folders) `shouldReturn` spenderBytes (spendersOf nodes)
  it "sets the bits of chain.json with 25 ranges and 4 tasks, where most ranges start and end inside a byte" $ \nodes ->
    spent (planWith 4 [0, 10 .. 240] 64) 4 ample $ \folders _ -> do
      bits <- BS.readFile (unspentFile folders)
      filter (isUnspent bits) [0 .. 1342] `shouldBe` [number | (number, Nothing) <- zip [0 ..] (spendersOf nodes)]
  it "runs one task at a time, and writes the same files, with a memory of 1 byte, which holds no task" $ \_ -> do
    plenty <- spent (planWith 4 [0, 10 .. 240] 64) 4 ample (\folders _ -> results folders)
    spent (planWith 4 [0, 10 .. 240] 64) 4 1 $ \folders done -> do
      fmap (\cost -> (cost.ranges, cost.mostAtOnce)) done.cost `shouldBe` Just (25, 1)
      results folders `shouldReturn` plenty
  it "tells the caller each of the 3 ranges once" $ \_ ->
    scanned plain blocksFolder $ \folders _ -> do
      (folder, survey) <- surveyed blocksFolder
      told <- newIORef []
      let settings = Settings {folders, machine = Machine {processors = 3, memory = ample, openFiles = 1024}}
      result <- spendersToFiles settings folder survey.tree survey.pairing (\range -> modifyIORef' told (range :))
      result `shouldSatisfy` isRight
      sort <$> readIORef told `shouldReturn` [0, 1, 2]
  it "reads 25,200 bytes of the files of step 2 and writes 48,920" $ \_ ->
    -- Read: the ids and the places, 2 × 8 × 530 = 8,480, and the spend
    -- records, 20 × 836 = 16,720. Written: 43,380 of blocks.dat, 5,372
    -- of spenders.dat and 168 of bits.
    spent plain 2 ample $ \_ done ->
      fmap (\cost -> (cost.bytesRead, cost.bytesWritten)) done.cost `shouldBe` Just (25200, 48920)
  it "finds no twins in the regtest chain" $ \_ ->
    spent plain 2 ample $ \_ done ->
      fmap (\cost -> (cost.twins, cost.twinSpends)) done.cost `shouldBe` Just (0, 0)

-- | The chain that step 3 works on. Block 127 is the last block of
-- blk00000.dat: step 2 on that file alone is a build that started when
-- the node had 128 blocks.
tipSpec :: SpecWith [NodeBlock]
tipSpec = describe "the chain of spendersToFiles" $ do
  it "is the chain of the marker of step 2 when the node has more blocks since: the 128 blocks of the scan, and not the 241 of the files" $ \nodes ->
    withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \short ->
      withFolderOf [] $ \out -> do
        _ <- scanInto out plain short >>= either (fail . describeFailure) pure
        done <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
        -- Blocks 0 to 127 of chain.json have 145 transactions and 581
        -- outputs, of which they spend 24: 581 − 24 = 557
        done.marker `shouldBe` SpendersMarker {tipHeight = 127, tipHash = blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1", outputs = 581, spent = 24, unspent = 557}
        BS.readFile (spendersFile (foldersIn out)) `shouldReturn` spenderBytes (spendersOf (take 128 nodes))
        -- 128 × 180
        BS.length <$> BS.readFile (blocksFile (foldersIn out)) `shouldReturn` 23040
  it "leaves the files of step 2 as they are when the node has more blocks since" $ \_ ->
    withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \short ->
      withFolderOf [] $ \out -> do
        _ <- scanInto out plain short >>= either (fail . describeFailure) pure
        scanFiles <- writtenFiles out
        _ <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
        filter (not . ofStep3 . fst) <$> writtenFiles out `shouldReturn` scanFiles
  it "stops when the files of the node do not hold the block of the marker of step 2 any more" $ \_ ->
    withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \short ->
      withFolderOf [] $ \out -> do
        _ <- scanInto out plain blocksFolder >>= either (fail . describeFailure) pure
        result <- spendersInto out 2 ample short
        fmap (const ()) result `shouldBe` Left (TipNotInFiles 240 (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"))
  it "stops when the files of the node hold the blocks of the marker of step 2 at other places, as after a reindex" $ \_ ->
    withFolderOf regtestFiles $ \copy ->
      withFolderOf [] $ \out -> do
        _ <- scanInto out plain copy >>= either (fail . describeFailure) pure
        reindexed copy
        result <- spendersInto out 2 ample copy
        fmap (const ()) result `shouldBe` Left (BlocksMoved 240 (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"))
  it "stops when step 2 left no marker" $ \_ ->
    withFolderOf [] $ \out -> do
      result <- spendersInto out 2 ample blocksFolder
      fmap (const ()) result `shouldBe` Left ScanNotComplete

-- | Whether a file, by its path from the folder of a test, is one that
-- step 3 writes.
ofStep3 :: FilePath -> Bool
ofStep3 path = "build/spenders/" `isPrefixOf` path || path `elem` ["index/blocks.dat", "index/spenders.dat"]

markerSpec :: Spec
markerSpec = describe "the marker of spendersToFiles" $ do
  it "is written to the build folder, with the tip of the marker of step 2" $
    spent plain 2 ample $ \folders done ->
      readSpendersMarker folders `shouldReturn` Just done.marker
  it "makes a second run do nothing: a file that was changed since stays changed" $
    withFolderOf [] $ \out -> do
      _ <- scanInto out plain blocksFolder >>= either (fail . describeFailure) pure
      first <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
      BS.writeFile (spendersFile (foldersIn out)) "changed"
      second <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
      (second.marker, second.cost) `shouldBe` (first.marker, Nothing)
      BS.readFile (spendersFile (foldersIn out)) `shouldReturn` "changed"
  it "is the only thing that a run trusts: without it, the step writes its files again, and deletes what it finds in its folder" $
    withFolderOf [] $ \out -> do
      let folders = foldersIn out
      _ <- scanInto out plain blocksFolder >>= either (fail . describeFailure) pure
      _ <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
      complete <- writtenFiles out
      removeFile (spendersMarkerFile folders)
      forM_ [spendersFile folders, blocksFile folders, unspentFile folders, spendersFolder folders </> "stray"] (`BS.writeFile` "half")
      again <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
      fmap (.ranges) again.cost `shouldBe` Just 3
      writtenFiles out `shouldReturn` complete
  it "adds four files to those of step 2, and changes none of them" $
    withFolderOf [] $ \out -> do
      _ <- scanInto out plain blocksFolder >>= either (fail . describeFailure) pure
      scanFiles <- writtenFiles out
      _ <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
      allFiles <- writtenFiles out
      filter (ofStep3 . fst) allFiles `shouldSatisfy` ((== ["build/spenders/complete", "build/spenders/unspent", "index/blocks.dat", "index/spenders.dat"]) . map fst)
      filter (not . ofStep3 . fst) allFiles `shouldBe` scanFiles
  it "stops, and deletes nothing, when its marker is gone and the build deleted the spend records since a complete run" $
    afterRelease SpendRecords `shouldReturn` (Left (InputDeleted SpendRecords), True)
  it "stops, and deletes nothing, when its marker is gone and the build deleted txids.dat since a complete run" $
    afterRelease IdStarts `shouldReturn` (Left (InputDeleted IdStarts), True)

-- | Steps 2 and 3 into a new folder, then the removal of a part of the
-- files of step 2, as the first build does, and of the marker of step 3,
-- as a new version of it would: what a third run of step 3 gives, and
-- whether every file that step 3 wrote is still there as it was.
afterRelease :: ScanPart -> IO (Either SpendersFailure (), Bool)
afterRelease part =
  withFolderOf [] $ \out -> do
    let folders = foldersIn out
    _ <- scanInto out plain blocksFolder >>= either (fail . describeFailure) pure
    _ <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
    _ <- releaseParts folders [part]
    removeFile (spendersMarkerFile folders)
    written <- filter (ofStep3 . fst) <$> writtenFiles out
    result <- spendersInto out 2 ample blocksFolder
    left <- filter (ofStep3 . fst) <$> writtenFiles out
    pure (fmap (const ()) result, left == written)

-- | One scan of one file at a time, so that the spend records are in
-- their files in the order of the chain, with these ranges of heights.
ordered :: [Word32] -> Plan
ordered ranges = planWith 1 ranges 4096 `scannedBy` 1
  where
    scannedBy plan scanners = Plan {scanners, readers = 1, filesInMemory = 1, keyBuckets = plan.keyBuckets, heightRanges = plan.heightRanges, idBuckets = plan.idBuckets, bufferBytes = plan.bufferBytes}

-- | Step 2 with a plan into a new folder, a change of its files, then
-- step 3: what step 3 gives, and whether it left a marker.
afterChange :: Plan -> (ScanFolders -> IO ()) -> IO (Either SpendersFailure (), Bool)
afterChange plan change =
  withFolderOf [] $ \out -> do
    _ <- scanInto out plan blocksFolder >>= either (fail . describeFailure) pure
    change (foldersIn out)
    result <- spendersInto out 2 ample blocksFolder
    marked <- readSpendersMarker (foldersIn out)
    pure (fmap (const ()) result, marked /= Nothing)

-- | The first spend records of the chain, in the file of a scan in the
-- order of the chain. A record is 20 bytes, each number with its most
-- significant byte first: the height at byte 0, the start of the id at
-- byte 4, the index of the output at byte 12, the spender at byte 16.
--
-- The first one is the input of transaction 1 of block 121, number 122,
-- which spends output 0 of the coinbase of block 1. The second one is
-- the input of transaction 1 of block 122, number 124, which spends
-- output 0 of the coinbase of block 2.
refusedSpec :: Spec
refusedSpec = describe "a spend record that spendersToFiles refuses" $ do
  it "is not one of the scan of the regtest chain, whose first two records are those of transactions 122 and 124" $
    scanned (ordered [0]) blocksFolder $ \folders _ ->
      take 2 <$> recordsOf (bucketFile folders Spends 0)
        `shouldReturn` [SpendRecord "a91df09c9aacb4d6" 1 0 122, SpendRecord "22488efb894b3fa9" 2 0 124]
  it "is one that names, in block 2, the coinbase of block 1: the build stops, and names the spend and its spender" $
    afterChange (ordered [0]) (\folders -> overwriteAt (bucketFile folders Spends 0) 0 (hex "00000002"))
      `shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 2 0 122) NoTransaction (Just (TxPosition 121 1)) Nothing)), False)
  it "is one that names output 2 of the coinbase of block 1, which has 2 outputs" $
    afterChange (ordered [0]) (\folders -> overwriteAt (bucketFile folders Spends 0) 12 (hex "00000002"))
      `shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 1 2 122) NoOutput (Just (TxPosition 121 1)) Nothing)), False)
  it "is the second record of an output: the one of transaction 124, for the output that transaction 122 spends" $
    -- The height and the start of id of the second record become those
    -- of the first
    afterChange (ordered [0]) (\folders -> overwriteAt (bucketFile folders Spends 0) 20 (hex "00000001" <> hex "a91df09c9aacb4d6"))
      `shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 1 0 124) (SpentTwice 122) (Just (TxPosition 122 1)) (Just (TxPosition 121 1)))), False)
  it "is one of an output of block 100 in the file of the heights below 100" $
    -- 100 = 64
    afterChange (ordered [0, 100, 200]) (\folders -> overwriteAt (bucketFile folders Spends 0) 0 (hex "00000064"))
      `shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 100 0 122) HeightOutside (Just (TxPosition 121 1)) Nothing)), False)
  it "is one whose spender is transaction number 530 of a chain of 530 transactions, which are numbered from 0" $
    -- 530 = 0212
    afterChange (ordered [0]) (\folders -> overwriteAt (bucketFile folders Spends 0) 16 (hex "00000212"))
      `shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 1 0 530) UnknownSpender Nothing Nothing)), False)
  it "stops the build also when it is missing: a file of 835 records where the marker of the scan counts 836" $
    withFolderOf [] $ \out -> do
      let file = bucketFile (foldersIn out) Spends 0
      _ <- scanInto out (ordered [0]) blocksFolder >>= either (fail . describeFailure) pure
      -- 835 × 20, where 836 × 20 = 16,720
      cutFile file 16700
      result <- spendersInto out 2 ample blocksFolder
      fmap (const ()) result `shouldBe` Left (ScanFilesDiffer (file <> " has 16700 bytes, and the markers of the build say 16720"))

-- | Two transactions of block 127 with the same start of id: the file
-- of the starts of the ids is changed after step 2, so that the
-- coinbase of block 127, transaction 141, has the start of id of
-- transaction 142, f697acc97c05d5b2. Two records name that start of id
-- in block 127: output 0, spent by transaction 143, and output 1, spent
-- by transaction 144. The node's files say which of the two
-- transactions each of them spends from.
twinsSpec :: Spec
twinsSpec = describe "two transactions of a block with the same start of id, for spendersToFiles" $ do
  it "are told apart by the whole ids of the node's files: the files are those of the chain without twins, and 2 records were settled this way" $ do
    plainFiles <- spent (ordered [0]) 2 ample (\folders _ -> results folders)
    withFolderOf [] $ \out -> do
      let folders = foldersIn out
      _ <- scanInto out (ordered [0]) blocksFolder >>= either (fail . describeFailure) pure
      makeTwins folders
      done <- spendersInto out 2 ample blocksFolder >>= either (fail . describeSpendersFailure) pure
      fmap (\cost -> (cost.twins, cost.twinSpends)) done.cost `shouldBe` Just (1, 2)
      results folders `shouldReturn` plainFiles
  it "stop the build for a second record of one of their outputs" $
    -- The record of output 1 becomes a copy of the record of output 0
    (`shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "f697acc97c05d5b2" 127 0 143) (SpentTwice 143) (Just (TxPosition 127 2)) (Just (TxPosition 127 2)))), False)) . afterChange (ordered [0]) $ \folders -> do
      makeTwins folders
      rank <- rankOf folders (SpendRecord "f697acc97c05d5b2" 127 1 144)
      overwriteAt (bucketFile folders Spends 0) (20 * rank + 12) (hex "00000000" <> hex "0000008f")
  it "stop the build for a record that no input of its spender names: output 0, for transaction 144, which spends output 1" $
    (`shouldReturn` (Left (SpendRefused (RefusedSpend (SpendRecord "f697acc97c05d5b2" 127 0 144) NoTransaction (Just (TxPosition 127 3)) Nothing)), False)) . afterChange (ordered [0]) $ \folders -> do
      makeTwins folders
      rank <- rankOf folders (SpendRecord "f697acc97c05d5b2" 127 1 144)
      overwriteAt (bucketFile folders Spends 0) (20 * rank + 12) (hex "00000000")
  where
    -- Transaction 141 gets the start of id of transaction 142
    makeTwins folders = overwriteAt (txIdsFile folders) (8 * 141) (hex "f697acc97c05d5b2")
    rankOf folders record =
      maybe (fail "the scan did not write the record") pure . elemIndex record =<< recordsOf (bucketFile folders Spends 0)

messagesSpec :: Spec
messagesSpec = describe "describeSpendersFailure" $ do
  it "says that the scan is not complete" $
    describeSpendersFailure ScanNotComplete `shouldBe` "The scan of the blocks is not complete: its marker is not in the build folder."
  it "says which chain the files of the build describe, when the node does not have it any more" $
    describeSpendersFailure (TipNotInFiles 240 (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"))
      `shouldBe` "The files of the build describe the chain that ends with block 240 (612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0), and the files of the node do not hold that chain any more. The build must start again from the scan of the blocks."
  it "says that the node's files hold the chain at other places, as after a reindex" $
    describeSpendersFailure (BlocksMoved 240 (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"))
      `shouldBe` "The files of the build describe the chain that ends with block 240 (612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0), and the node's files hold its blocks or their undo data at other places now: the node was reindexed. The build must start again from the scan of the blocks."
  it "says which part of the files of the scan the build deleted" $
    describeSpendersFailure (InputDeleted SpendRecords)
      `shouldBe` "The build deleted the spend records of the scan when the steps that read them were complete. The build must start again from the scan of the blocks."
  it "says what differs in the files of the scan" $
    describeSpendersFailure (ScanFilesDiffer "the totals of the blocks have 5 outputs, and the marker of the scan 6")
      `shouldBe` "The files of the build are not what the scan of the blocks left: the totals of the blocks have 5 outputs, and the marker of the scan 6"
  it "says which block could not be read again, and why" $
    describeSpendersFailure (BlockNotRead 127 "the node's file holds another block at its place")
      `shouldBe` "Block 127 could not be read again from the files of the node: the node's file holds another block at its place"
  it "names the spender, the output and the block of a spend whose block has no such transaction, with the end of the id as the node prints it" $
    -- The node prints an id as the reverse of its bytes: the start
    -- a91df09c9aacb4d6 is the end d6b4ac9a9cf01da9
    describeSpendersFailure (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 2 0 122) NoTransaction (Just (TxPosition 121 1)) Nothing))
      `shouldBe` "The transaction at index 1 of block 121 spends output 0 of a transaction of block 2 whose id ends with d6b4ac9a9cf01da9, and block 2 has no such transaction. The undo data of the node does not fit its blocks: run the node once with -reindex, which writes its undo files again, then start the indexer again."
  it "names the output that a transaction does not have" $
    describeSpendersFailure (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 1 2 122) NoOutput (Just (TxPosition 121 1)) Nothing))
      `shouldBe` "The transaction at index 1 of block 121 spends output 2 of the transaction of block 1 whose id ends with d6b4ac9a9cf01da9, and that transaction has no output 2. The undo data of the node does not fit its blocks: run the node once with -reindex, which writes its undo files again, then start the indexer again."
  it "names the two transactions that spend one output" $
    describeSpendersFailure (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 1 0 124) (SpentTwice 122) (Just (TxPosition 122 1)) (Just (TxPosition 121 1))))
      `shouldBe` "The transaction at index 1 of block 122 spends output 0 of the transaction of block 1 whose id ends with d6b4ac9a9cf01da9, which the transaction at index 1 of block 121 spends too. The undo data of the node does not fit its blocks: run the node once with -reindex, which writes its undo files again, then start the indexer again."
  it "says that a record is in the file of another range of heights" $
    describeSpendersFailure (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 100 0 122) HeightOutside (Just (TxPosition 121 1)) Nothing))
      `shouldBe` "A spend record of an output of block 100 is in the file of another range of heights. The files of the build are not what the scan of the blocks left."
  it "says that a record names a spender that the chain does not have" $
    describeSpendersFailure (SpendRefused (RefusedSpend (SpendRecord "a91df09c9aacb4d6" 1 0 530) UnknownSpender Nothing Nothing))
      `shouldBe` "A spend record of an output of block 1 names transaction number 530 as its spender, and the chain has fewer transactions. The files of the build are not what the scan of the blocks left."
