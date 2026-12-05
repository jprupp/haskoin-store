{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Step 2 of the first build on the regtest folder, into a temporary
-- folder: every file is read back and compared with @chain.json@ and with
-- the records of the reference in Haskell, which
-- "Haskoin.Store.Settled.Scan.RecordCases" compares with @chain.json@.
--
-- The counts were computed from @chain.json@ with Python, with no code of
-- the indexer: for @txs@ the transactions of all its blocks, @ins@ their
-- inputs that are not of a coinbase, and @outs@ every output by the id of
-- its transaction and its index. Each comment names the expression.
module Haskoin.Store.Settled.Build.ScanSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString qualified as BS
import Data.Char (digitToInt)
import Data.Either (isRight)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Maybe (isJust)
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Foreign.Storable (Storable)
import Haskoin.Store.Settled.Build.Runs
import Haskoin.Store.Settled.Build.Scan
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.Kernel.Scan (Refusal (..), ScanError (..))
import Haskoin.Store.Settled.Kernel.ScanRecords (UndoPlace (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.Settled.Node.BlocksFolder (Survey (..), openBlocksFolder)
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), Doubt (..), Pairing (..), bestChain, chainBlock)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey)
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Store.Settled.Scan.RecordCases (loadAsked, referenceRecords)
import Haskoin.Store.Settled.Scan.Totals (FailedBlock (..), Failure (..))
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  beforeAll loadReference $ do
    flatFilesSpec
    bucketsSpec
  markerSpec
  oneBlockSpec
  failureSpec
  doubtSpec

-- | The two flat files, the totals and the marker.
flatFilesSpec :: SpecWith Reference
flatFilesSpec = describe "scanWithPlan, on the 241 blocks of the regtest chain" $ do
  it "leaves a marker with block 240, the tip, the 530 transactions, the 1,077 inputs and the 1,343 outputs of chain.json" $ \_ ->
    scanned plain blocksFolder $ \_ done ->
      -- len(txs), sum(len(t["inputs"]) for t in txs),
      -- sum(len(t["outputs"]) for t in txs)
      (done.marker.tipHeight, done.marker.tipHash, done.marker.transactions, done.marker.inputs, done.marker.outputs)
        `shouldBe` (240, "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", 530, 1077, 1343)
  it "writes to txs.dat, at 8 times its number, where each transaction of chain.json starts in its block and the count of the outputs of the block before it" $ \reference ->
    scanned plain blocksFolder $ \folders _ -> do
      -- The count of transactions takes 1 byte below 253, and 3 bytes
      -- for the 256 of block 131
      let places node =
            zipWith
              TxPlace
              (map fromIntegral (init (scanl (+) (80 + (if node.txCount < 253 then 1 else 3)) [tx.size | tx <- node.transactions])))
              (map fromIntegral (init (scanl (+) 0 [length tx.outputs | tx <- node.transactions])))
      recordsOf (txsFile folders) `shouldReturn` concatMap places reference.nodes
  it "writes to txids.dat, at 8 times its number, the first 8 bytes of the id of each transaction of chain.json" $ \reference ->
    scanned plain blocksFolder $ \folders _ ->
      -- The node prints an id as the reverse of its bytes
      BS.readFile (txIdsFile folders)
        `shouldReturn` BS.concat [BS.take 8 (BS.reverse (hex tx.txid)) | node <- reference.nodes, tx <- node.transactions]
  it "writes to totals.dat, at 48 times its height, what chain.json gives each block: its transactions, its weight, its fees, the amount of its outputs, its inputs and its outputs" $ \reference ->
    scanned plain blocksFolder $ \folders _ -> do
      totals <- recordsOf (totalsFile folders) :: IO [BlockResult]
      -- The weight of a block is three times its size without the
      -- witness data, plus its size
      [(block.txCount, 3 * block.baseSize + node.size, block.fees, block.amount, block.inputCount, block.outputCount) | (node, block) <- zip reference.nodes totals]
        `shouldBe` [ (node.txCount, node.weight, sum [fee | NodeTx {fee = Just fee} <- node.transactions], sum [output.amount | tx <- node.transactions, output <- tx.outputs], sum [length tx.inputs | tx <- node.transactions], sum [length tx.outputs | tx <- node.transactions])
                   | node <- reference.nodes
                   ]
  it "writes to totals.dat the totals that the reference gives each block, with the counts of its records" $ \reference ->
    scanned plain blocksFolder $ \folders _ ->
      recordsOf (totalsFile folders) `shouldReturn` map (.totals) reference.records
  it
    "reads the 239,090 bytes of the block files and the 39,525 of the undo files, and writes 72,256 bytes of records \
    \and 20,048 of flat files"
    $ \_ ->
    scanned plain blocksFolder $ \_ done ->
      -- Records: 836 × 20 + 922 × 48 + 705 × 16 = 16,720 + 44,256 +
      -- 11,280. Flat files: 2 × 530 × 8 + 241 × 48 = 8,480 + 11,568.
      fmap (\cost -> (cost.blocksRead, cost.undoRead, cost.bucketsWritten, cost.flatWritten)) done.cost
        `shouldBe` Just (239090, 39525, 72256, 20048)
  it "tells the caller each of the five block files once" $ \_ ->
    withFolderOf [] $ \out -> do
      (folder, survey) <- surveyed blocksFolder
      told <- newIORef []
      result <- scanWithPlan plain (foldersIn out) folder (bestChain survey.tree survey.pairing) [] (\file -> modifyIORef' told (file :))
      result `shouldSatisfy` isRight
      sort <$> readIORef told `shouldReturn` [0, 1, 2, 3, 4]

-- | The bucket files.
bucketsSpec :: SpecWith Reference
bucketsSpec = describe "the bucket files of scanWithPlan" $ do
  it "puts each spend record in the file of the range of the height of the output that it spends, and no other record: 24 below 100, 806 from 100 to 199, 6 from 200" $ \reference ->
    scanned plain blocksFolder $ \folders done -> do
      -- Counter(0 if i["prevout"]["height"] < 100 else 1 if
      -- i["prevout"]["height"] < 200 else 2 for i in ins)
      VU.toList done.marker.spendCounts `shouldBe` [24, 806, 6]
      forM_ [(0, 0, 99), (1, 100, 199), (2, 200, 240)] $ \(range, from, to) ->
        bucketFile folders Spends range
          `shouldHold` [spend | block <- reference.records, spend <- VS.toList block.spends, spend.height >= from, spend.height <= to]
  it "puts each funding record in the file of the quarter of the keys that its key is in, and no other record: 507, 95, 250 and 70" $ \reference ->
    scanned plain blocksFolder $ \folders done -> do
      -- Counter(sha256(bytes.fromhex(o["script"])).digest()[0] >> 6 for t
      -- in txs for o in t["outputs"] if o["address"] is not None)
      VU.toList done.marker.fundingCounts `shouldBe` [507, 95, 250, 70]
      forM_ [0 .. 3] $ \quarter ->
        bucketFile folders Fundings quarter
          `shouldHold` [funding | block <- reference.records, funding <- VS.toList block.fundings, firstByte funding.key `div` 64 == quarter]
  it "puts each history record in the file of the quarter of the keys that its key is in, and no other record: 422, 49, 200 and 34" $ \reference ->
    scanned plain blocksFolder $ \folders done -> do
      -- Counter(sha256(bytes.fromhex(outs[i["txid"], i["vout"]]["script"])).digest()[0] >> 6
      -- for i in ins if outs[i["txid"], i["vout"]]["address"] is not None)
      VU.toList done.marker.historyCounts `shouldBe` [422, 49, 200, 34]
      forM_ [0 .. 3] $ \quarter ->
        bucketFile folders Histories quarter
          `shouldHold` [history | block <- reference.records, history <- VS.toList block.histories, firstByte history.key `div` 64 == quarter]
  it "writes the records of the reference, and no other, with one bucket of each kind" $ \reference ->
    scanned (planWith 1 [0] 4096) blocksFolder $ \folders done -> do
      (VU.toList done.marker.spendCounts, VU.toList done.marker.fundingCounts, VU.toList done.marker.historyCounts) `shouldBe` ([836], [922], [705])
      everyRecord folders done.marker `shouldReturn` recordsOfReference reference
  it "writes the same records with 64 buckets of keys, 25 ranges of 10 heights and buffers of one record" $ \reference ->
    -- A buffer of 48 bytes holds one record of any kind: each record is
    -- a write of its own
    scanned (planWith 64 [0, 10 .. 240] 48) blocksFolder $ \folders done -> do
      (VU.length done.marker.spendCounts, VU.length done.marker.fundingCounts, VU.length done.marker.historyCounts) `shouldBe` (25, 64, 64)
      everyRecord folders done.marker `shouldReturn` recordsOfReference reference
  it "puts in each of 64 buckets of keys only keys whose first byte, divided by 4, is the rank of the bucket" $ \_ ->
    scanned (planWith 64 [0, 10 .. 240] 48) blocksFolder $ \folders _ ->
      forM_ [0 .. 63] $ \bucket -> do
        fundings <- recordsOf (bucketFile folders Fundings bucket) :: IO [FundingRecord]
        histories <- recordsOf (bucketFile folders Histories bucket) :: IO [HistoryRecord]
        [firstByte key `div` 4 | key <- map (.key) fundings <> map (.key) histories] `shouldSatisfy` all (== bucket)
  it "puts in each of 25 ranges of 10 heights only the spends of outputs of these heights" $ \_ ->
    scanned (planWith 64 [0, 10 .. 240] 48) blocksFolder $ \folders _ ->
      forM_ [0 .. 24] $ \range -> do
        spends <- recordsOf (bucketFile folders Spends range) :: IO [SpendRecord]
        [fromIntegral spend.height `div` 10 | spend <- spends] `shouldSatisfy` all (== range)

-- | A run that finds a marker, and a run that finds none.
markerSpec :: Spec
markerSpec = describe "the marker of scanWithPlan" $ do
  it "does nothing when the marker of the chain is there: a file that was changed since stays changed" $
    withFolderOf [] $ \out -> do
      first <- scanInto out plain blocksFolder
      BS.writeFile (txIdsFile (foldersIn out)) "changed"
      second <- scanInto out plain blocksFolder
      (fmap (.cost) second, fmap (.marker) second) `shouldBe` (Right Nothing, fmap (.marker) first)
      BS.readFile (txIdsFile (foldersIn out)) `shouldReturn` "changed"
  it "starts from nothing when there is no marker: the files of a run that stopped are deleted, and the new files are whole" $
    withFolderOf [] $ \out -> do
      let folders = foldersIn out
      -- What a run that stopped can leave: flat files, a bucket file
      -- that the new plan does not have, and a file of no known name
      createDirectoryIfMissing True (kindFolder folders Fundings)
      createDirectoryIfMissing True folders.index
      BS.writeFile (bucketFile folders Fundings 0) "half a record"
      BS.writeFile (bucketFile folders Fundings 9) "half a record"
      BS.writeFile (scanFolder folders </> "left.over") "x"
      BS.writeFile (txsFile folders) "a few places"
      BS.writeFile (txIdsFile folders) "a few ids"
      result <- scanInto out plain blocksFolder
      fmap (isJust . (.cost)) result `shouldBe` Right True
      mapM doesFileExist [bucketFile folders Fundings 9, scanFolder folders </> "left.over"] `shouldReturn` [False, False]
      -- 530 transactions of 8 bytes, and 507 funding records of 48
      mapM (fmap BS.length . BS.readFile) [txsFile folders, txIdsFile folders, bucketFile folders Fundings 0]
        `shouldReturn` [4240, 4240, 24336]
  it "starts from nothing when the marker is the one of another chain" $
    withFolderOf [] $ \out -> do
      -- The chain of the first file alone ends at block 127: the file is
      -- cut after it, at byte 55,567
      withFolderOf ["xor.dat", "blk00000.dat", "rev00000.dat"] $ \short -> do
        first <- scanInto out plain short
        fmap (.marker.tipHeight) first `shouldBe` Right 127
      second <- scanInto out plain blocksFolder
      (fmap (isJust . (.cost)) second, fmap (.marker.tipHeight) second) `shouldBe` (Right True, Right 240)
      readMarker (foldersIn out) `shouldReturn` either (const Nothing) (Just . (.marker)) second

-- | A chain with no undo record.
oneBlockSpec :: Spec
oneBlockSpec = describe "a chain of one block" $
  it "is scanned in a folder that has no undo file: one transaction at byte 81 of its block, and no record" $
    -- The first block of the chain has no undo record, and its output
    -- pays to a public key. It is 285 bytes at offset 8 of
    -- blk00000.dat: the file is cut after it, at 293.
    withFolderOf ["xor.dat", "blk00000.dat"] $ \copy -> do
      cutFile (copy </> "blk00000.dat") 293
      scanned inOrder copy $ \folders done -> do
        (done.marker.tipHeight, done.marker.transactions, done.marker.inputs, done.marker.outputs) `shouldBe` (0, 1, 1, 1)
        (VU.toList done.marker.spendCounts, VU.toList done.marker.fundingCounts, VU.toList done.marker.historyCounts) `shouldBe` ([0], [0], [0])
        recordsOf (txsFile folders) `shouldReturn` [TxPlace 81 0]
        -- The id is 4a5e1e4b...4b1e5e4a as the node prints it, which is
        -- the reverse of its bytes
        BS.readFile (txIdsFile folders) `shouldReturn` hex "3ba3edfd7a7b12b2"

-- | A block that the scanner refuses.
failureSpec :: Spec
failureSpec = describe "a failed block" $ do
  it "stops the build with block 121, whose input has a byte changed, and its refusal, and leaves no marker" $
    withFolderOf regtestFiles $ \copy -> do
      -- The byte of the test of scanChain: byte 33,208 of blk00000.dat,
      -- in the first outpoint of tx 1 of block 121
      changeByte (copy </> "blk00000.dat") 33208
      withFolderOf [] $ \out -> do
        result <- scanInto out plain copy
        fmap (const ()) result `shouldBe` Left (BlockFailed (failedBlock121 (Refused (ScanError WrongRoot 575))))
        readMarker (foldersIn out) `shouldReturn` Nothing
  it "stops the build with block 121, whose undo record has a byte changed since the map was made" $
    withFolderOf regtestFiles $ \copy -> do
      (_, survey) <- surveyed copy
      -- The undo data of block 121 is 26 bytes at offset 5,010 of
      -- rev00000.dat (files.json)
      changeByte (copy </> "rev00000.dat") 5020
      folder <- openBlocksFolder btcRegTest copy
      withFolderOf [] $ \out -> do
        result <- scanWithPlan plain (foldersIn out) folder (bestChain survey.tree survey.pairing) [] (\_ -> pure ())
        fmap (const ()) result `shouldBe` Left (BlockFailed (failedBlock121 (Refused (ScanError UndoChecksum 0))))
  it "names the block, its file and the refusal in the message of a refused block" $
    describeFailure (BlockFailed (failedBlock121 (Refused (ScanError WrongRoot 575))))
      `shouldBe` "Block 121 (31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac), at byte 33035 of blk00000.dat, was refused: WrongRoot at byte 575 of the block."
  it "names the undo file in the message of a refused undo record" $
    describeFailure (BlockFailed (failedBlock121 (Refused (ScanError UndoChecksum 0))))
      `shouldBe` "The undo record of block 121 (31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac), in rev00000.dat, was refused: UndoChecksum at byte 0 of its undo data. The block is at byte 33035 of blk00000.dat."
  it "says that the node must be reindexed when undo data has no height" $
    describeFailure (BlockFailed (failedBlock121 (Refused (ScanError UndoNoHeight 2))))
      `shouldBe` "Block 121 (31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac) spends an output for which rev00000.dat gives no height: Bitcoin Core wrote this undo data before version 0.15. The indexer needs the height of every spent output. Run the node once with -reindex, which writes its block and undo files again, then start the indexer again."

-- | Block 210 and its rival, stale block 210, have the same parent and
-- two transactions each, and their undo records are the same 27 bytes:
-- each spends output 3 of the same transaction of block 204, of 40
-- coins. The record of the rival is at offset 10,049 of rev00003.dat and
-- the one of block 210 at 10,116 (files.json). A record that is changed
-- here gets the checksum of its new bytes after the hash of block 209,
-- by Python's hashlib, so the two records differ and both have a right
-- checksum: a doubt, in which the map gives block 210 the second record.
-- In the first two cases the record of block 210 is then the one of its
-- rival, which has the bytes that its own record had.
doubtSpec :: Spec
doubtSpec = describe "a block of a doubt" $ do
  it "gets the other record of the doubt when the scanner refuses the one that the map gave it" $
    withFolderOf regtestFiles $ \copy -> do
      -- The record of block 210 says that the output is of block 300
      putBytes copy "rev00003.dat" 10116 (hex "0101835800280049f6432bcd4b9ea228756810bd715be312731056" <> hex "e0cdba39bbc04adcc29ffee29307446a317c5b6c256e7363897b2e9c4931163c")
      (_, survey) <- surveyed copy
      survey.pairing.doubts `shouldBe` [Doubt [blockHash stale210, blockHash block210] [Place 3 10049 27, Place 3 10116 27]]
      fmap (.undo) (chainBlock (bestChain survey.tree survey.pairing) 210) `shouldBe` Just (Just (Place 3 10116 27))
      sameFilesAsThePlainFolder copy
  it "gets the record that the chain holds when the scanner accepts both: the other one says 50 coins for an output of 40" $
    withFolderOf regtestFiles $ \copy -> do
      putBytes copy "rev00003.dat" 10116 (hex "0101821800320049f6432bcd4b9ea228756810bd715be312731056" <> hex "55785b07fd9bf610d65c66b7ffed1d9d5eb576dd8682e82869a21aee6d9a56ff")
      sameFilesAsThePlainFolder copy
  it "stops the build when the scanner accepts both records and the chain holds neither: they say 60 and 50 coins for an output of 40" $
    withFolderOf regtestFiles $ \copy -> do
      putBytes copy "rev00003.dat" 10049 (hex "01018218003c0049f6432bcd4b9ea228756810bd715be312731056" <> hex "08aea907848b06cec9a2a5a5789e5339e33d9ae16e2b25a245dc130f8a3eee52")
      putBytes copy "rev00003.dat" 10116 (hex "0101821800320049f6432bcd4b9ea228756810bd715be312731056" <> hex "55785b07fd9bf610d65c66b7ffed1d9d5eb576dd8682e82869a21aee6d9a56ff")
      withFolderOf [] $ \out -> do
        result <- scanInto out inOrder copy
        -- The record of the map first, then the other one of the doubt
        fmap (const ()) result `shouldBe` Left (DoubtUnsettled 210 (blockHash block210) 3 [UndoPlace 10116 27, UndoPlace 10049 27])
  it "says in its message which block has a rival, and in which undo file" $
    describeFailure (DoubtUnsettled 210 (blockHash block210) 3 [UndoPlace 10116 27, UndoPlace 10049 27])
      `shouldBe` "Block 210 (19d8e4857c950efbddb7e9cd95f09baf53fcbcda2983f73547798d315817b6a7) has a rival block with the same parent, and 2 undo records of rev00003.dat fit it. The indexer cannot tell which one is its own."
  where
    -- One scan and one bucket of each kind, so that two runs write the
    -- same bytes
    sameFilesAsThePlainFolder copy =
      withFolderOf [] $ \out -> withFolderOf [] $ \plainOut -> do
        changed <- scanInto out inOrder copy
        unchanged <- scanInto plainOut inOrder blocksFolder
        fmap (.marker) changed `shouldBe` fmap (.marker) unchanged
        written <- writtenFiles out
        map fst written `shouldBe` ["build/scan/complete", "build/scan/digests", "build/scan/fundings/00000.dat", "build/scan/histories/00000.dat", "build/scan/settled.dat", "build/scan/spends/00000.dat", "build/scan/totals.dat", "build/scan/txids.dat", "index/txs.dat"]
        -- One file more than the plain folder, which has no doubt: it
        -- names the record of block 210, height d2, at offset 10,049 =
        -- 2741, of 27 = 1b bytes
        lookup "build/scan/settled.dat" written `shouldBe` Just ("haskoin-store settled 1\n" <> hex "d2000000" <> hex "41270000" <> hex "1b000000")
        -- but for the digests, which each run keys at random
        unmarked <- writtenFiles plainOut
        let same = (`notElem` ["build/scan/settled.dat", "build/scan/digests"]) . fst
        (map fst (filter same unmarked), filter same unmarked == filter same written)
          `shouldBe` (map fst (filter same written), True)

-- | What the node and the reference say of each of the 241 blocks of the
-- main chain, by height.
data Reference = Reference
  { nodes :: [NodeBlock],
    records :: [BlockRecords]
  }

loadReference :: IO Reference
loadReference = do
  asked <- take 241 <$> loadAsked
  records <- mapM (either fail pure . referenceRecords btcRegTest . snd) asked
  pure (Reference (map fst asked) records)

-- | Every spend, funding and history record of the reference, each kind
-- in a fixed order.
recordsOfReference :: Reference -> ([String], [String], [String])
recordsOfReference reference =
  ( inFixedOrder (concatMap (VS.toList . (.spends)) reference.records),
    inFixedOrder (concatMap (VS.toList . (.fundings)) reference.records),
    inFixedOrder (concatMap (VS.toList . (.histories)) reference.records)
  )

-- | Every record of the bucket files of each kind, in a fixed order: the
-- files are those that the marker counts.
everyRecord :: ScanFolders -> Marker -> IO ([String], [String], [String])
everyRecord folders marker = do
  spends <- forM [0 .. VU.length marker.spendCounts - 1] (\range -> recordsOf (bucketFile folders Spends range) :: IO [SpendRecord])
  fundings <- forM [0 .. VU.length marker.fundingCounts - 1] (\bucket -> recordsOf (bucketFile folders Fundings bucket) :: IO [FundingRecord])
  histories <- forM [0 .. VU.length marker.historyCounts - 1] (\bucket -> recordsOf (bucketFile folders Histories bucket) :: IO [HistoryRecord])
  pure (inFixedOrder (concat spends), inFixedOrder (concat fundings), inFixedOrder (concat histories))

-- | Records as text, sorted: the order of the records of a bucket file
-- depends on which scan wrote first.
inFixedOrder :: (Show a) => [a] -> [String]
inFixedOrder = sort . map show

-- | The file holds these records and no other, in any order.
shouldHold :: forall a. (Storable a, Show a) => FilePath -> [a] -> Expectation
shouldHold path expected = (inFixedOrder <$> (recordsOf path :: IO [a])) `shouldReturn` inFixedOrder expected

-- | The first byte of an address key, from its hex.
firstByte :: AddressKey -> Int
firstByte addressKey = case filter (/= '"') (show addressKey) of
  high : low : _ -> 16 * digitToInt high + digitToInt low
  _ -> error "an address key with no byte"

-- | Block 121 as a failed block: 575 bytes at offset 33,035 of
-- blk00000.dat (files.json).
failedBlock121 :: Failure -> FailedBlock
failedBlock121 = FailedBlock 121 "31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac" (Place 0 33035 575)
