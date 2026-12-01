{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The scan of the whole main chain of the regtest folder, and of copies
-- of the folder with damaged blocks, against the totals of @chain.json@.
--
-- The totals were computed from @chain.json@ with Python, with no code of
-- the indexer: for @c = json.load(open("chain.json"))@ and @txs@ the
-- transactions of all its blocks, each comment names the expression.
module Haskoin.Store.Settled.Scan.ChainSpec (spec) where

import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Vector.Storable qualified as VS
import Haskoin.Store.Settled.Kernel.Scan (Refusal (..), ScanError (..))
import Haskoin.Store.Settled.Kernel.ScanRecords (Batch (..))
import Haskoin.Validation.NodeFiles (Place (..))
import Haskoin.Store.Settled.Node.BlocksFolder
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads
import Haskoin.Store.Settled.Scan.Chain
import Haskoin.Store.Settled.Scan.Plan
import Haskoin.Store.Settled.Scan.Totals
import Haskoin.Network.Constants (btcRegTest)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  idsSpec
  recordsSpec

-- | The scan with records: the totals of "scanChain", and what the undo
-- records add. For @ins@ the inputs of @txs@ that are not of a coinbase,
-- and @outs@ every output of @txs@ by the id of its transaction and its
-- index.
recordsSpec :: Spec
recordsSpec = describe "scanChainRecords" $ do
  it "gives the totals of chain.json, its fees and the counts of its records, with one worker" $ do
    scan <- scanRecordsOf 1 blocksFolder (\_ _ -> pure ()) =<< filesOf blocksFolder
    scan.totals `shouldBe` chainRecordTotals
  it "gives the same totals with eight workers" $ do
    scan <- scanRecordsOf 8 blocksFolder (\_ _ -> pure ()) =<< filesOf blocksFolder
    scan.totals `shouldBe` chainRecordTotals
  it "reads the 239,090 bytes of the five block files and the 39,525 bytes of the five undo files, up to their last record of the chain" $ do
    scan <- scanRecordsOf 4 blocksFolder (\_ _ -> pure ()) =<< filesOf blocksFolder
    -- files.json: 6,253 + 7,689 + 14,000 + 11,050 + 533
    (scan.cost.bytesRead, scan.cost.undoBytesRead) `shouldBe` (239090, 39525)
  it "gives the action every record of the chain, in the batches of the five files" $ do
    seen <- newIORef (0, 0, 0, 0, 0)
    let count _ batch =
          atomicModifyIORef' seen $ \(places, ids, spends, fundings, histories) ->
            ((places + VS.length batch.txPlaces, ids + VS.length batch.txIds, spends + VS.length batch.spends, fundings + VS.length batch.fundings, histories + VS.length batch.histories), ())
    _ <- scanRecordsOf 4 blocksFolder count =<< filesOf blocksFolder
    readIORef seen `shouldReturn` (530, 530, 836, 922, 705)
  it "reports block 121, whose undo record has a byte changed since the map was made, as refused for its checksum, and counts the others" $ do
    -- The map of the whole folder: a survey of the damaged copy would
    -- find no undo record for block 121, and end the chain below it
    files <- filesOf blocksFolder
    withFolderOf regtestFiles $ \copy -> do
      -- The undo data of block 121 is 26 bytes at offset 5,010 of
      -- rev00000.dat (files.json)
      changeByte (copy </> "rev00000.dat") 5020
      scan <- scanRecordsOf 4 copy (\_ _ -> pure ()) files
      scan.totals
        `shouldBe` RecordTotals
          { scanned = withoutBlock121 {failed = [failedBlock121 (Refused (ScanError UndoChecksum 0))]},
            -- Block 121 has a fee of 10,000, one input that spends, four
            -- outputs with an address and one history record
            fees = 845784,
            spends = 835,
            fundings = 918,
            histories = 704
          }
  it "scans a chain of one block in a folder that has no undo file" $
    -- The first block of the chain has no undo record. It is 285 bytes
    -- at offset 8 of blk00000.dat: the file is cut after it, at 293.
    withFolderOf ["xor.dat", "blk00000.dat"] $ \copy -> do
      cutFile (copy </> "blk00000.dat") 293
      scan <- scanRecordsOf 1 copy (\_ _ -> pure ()) =<< filesOf copy
      (scan.totals.scanned.blocks, scan.totals.scanned.txs, scan.totals.scanned.failed, scan.cost.undoBytesRead) `shouldBe` (1, 1, [], 0)
  it "reports block 121, whose input has a byte changed, as refused for its merkle root, and counts the others" $
    withFolderOf regtestFiles $ \copy -> do
      -- The byte of the test of scanChain. The refusal is at the end of
      -- the 575 bytes of the block.
      changeByte (copy </> "blk00000.dat") 33208
      scan <- scanRecordsOf 4 copy (\_ _ -> pure ()) =<< filesOf copy
      scan.totals.scanned `shouldBe` withoutBlock121 {failed = [failedBlock121 (Refused (ScanError WrongRoot 575))]}

-- | The scan of the ids.
idsSpec :: Spec
idsSpec = describe "scanChain" $ do
  it "gives the totals of chain.json with one worker" $ do
    scan <- scanFolder 1 blocksFolder =<< filesOf blocksFolder
    scan.totals `shouldBe` chainTotals
  it "gives the totals of chain.json with eight workers" $ do
    scan <- scanFolder 8 blocksFolder =<< filesOf blocksFolder
    scan.totals `shouldBe` chainTotals
  it "reads the 239,090 bytes of the five files up to the end of their last block of the chain" $ do
    scan <- scanFolder 4 blocksFolder =<< filesOf blocksFolder
    -- files.json: 55,567 + 49,358 + 65,451 + 65,288 + 3,426
    scan.cost.bytesRead `shouldBe` 239090
  it "tells each of the five files once, as it is done" $ do
    files <- filesOf blocksFolder
    folder <- openBlocksFolder btcRegTest blocksFolder
    told <- newIORef []
    _ <- scanChain 4 folder files (\number _ -> atomicModifyIORef' told (\numbers -> (number : numbers, ())))
    sort <$> readIORef told `shouldReturn` [0, 1, 2, 3, 4]

  it "reports block 121, whose input has a byte changed, as a block whose merkle root differs, and counts the others" $
    withFolderOf regtestFiles $ \copy -> do
      -- Block 121 is 575 bytes at offset 33,035 of blk00000.dat
      -- (files.json). Its coinbase has 87 bytes (chain.json), so tx 1
      -- starts at byte 80 + 1 + 87 = 168 of the block, and its first
      -- outpoint after the version and the count of inputs, at byte 168
      -- + 4 + 1 = 173: byte 33,035 + 173 = 33,208 of the file.
      changeByte (copy </> "blk00000.dat") 33208
      scan <- scanFolder 4 copy =<< filesOf copy
      -- With Python's hashlib: the double SHA-256 of the ids of the
      -- coinbase and of tx 1 with the byte changed, in the byte order of
      -- the hash
      scan.totals `shouldBe` withoutBlock121 {failed = [failedBlock121 (RootDiffers "9b166b3542581427b18490f3241e00972a5403813a3a3d9d0e8a238080bb171f")]}

  it "reports block 240, cut short at the end of blk00004.dat, as refused, and counts the others" $ do
    -- The map of the whole folder, and a copy of the folder in which
    -- blk00004.dat ends at byte 3,300, inside block 240: 252 bytes at
    -- offset 3,174 (files.json)
    files <- filesOf blocksFolder
    withFolderOf regtestFiles $ \copy -> do
      cutFile (copy </> "blk00004.dat") 3300
      scan <- scanFolder 4 copy files
      scan.totals
        `shouldBe` withoutBlock240
          { failed =
              [ FailedBlock
                  { height = 240,
                    hash = "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0",
                    place = Place 4 3174 252,
                    failure = Refused (ScanError OutsideBuffer 0)
                  }
              ]
          }

  it "reports block 240, whose last 126 bytes the node has not written yet, as failed, and counts the others" $
    -- The node reserves space ahead with zero bytes, which it does not
    -- mask: so bytes 3,300 to 3,425 of blk00004.dat are set to zero
    withFolderOf regtestFiles $ \copy -> do
      zeroBytes (copy </> "blk00004.dat") 3300 3426
      scan <- scanFolder 4 copy =<< filesOf copy
      (scan.totals {failed = []}, map (.height) scan.totals.failed) `shouldBe` (withoutBlock240, [240])

-- | The totals of the 241 blocks of @chain.json@, heights 0 to 240.
chainTotals :: Totals
chainTotals =
  Totals
    { files = 5,
      -- len(c)
      blocks = 241,
      -- len(txs)
      txs = 530,
      -- sum(t["txid"] != t["wtxid"] for t in txs), and as many with
      -- t["weight"] != 4 * t["size"]
      witnessTxs = 386,
      -- sum(len(t["inputs"]) for t in txs): 836, and the 241 of the
      -- coinbases
      inputs = 1077,
      -- sum(len(t["outputs"]) for t in txs)
      outputs = 1343,
      -- sum(b["size"] for b in c)
      bytes = 232973,
      -- sum((b["weight"] - b["size"]) // 3 for b in c)
      baseBytes = 190608,
      -- sum(o["amount"] for t in txs for o in t["outputs"])
      amount = 1213453426824,
      failed = []
    }

-- | What the scan with records gives for the 241 blocks of @chain.json@.
chainRecordTotals :: RecordTotals
chainRecordTotals =
  RecordTotals
    { scanned = chainTotals,
      -- sum(t["fee"] or 0 for t in txs)
      fees = 855784,
      -- len(ins)
      spends = 836,
      -- sum(o["address"] is not None for t in txs for o in t["outputs"])
      fundings = 922,
      -- sum(outs[i["txid"], i["vout"]]["address"] is not None for i in ins)
      histories = 705
    }

-- | The totals of @chain.json@ without block 121: two transactions with
-- no witness, of two inputs and seven outputs, in 575 bytes, which pay
-- 9,999,990,000 satoshis.
withoutBlock121 :: Totals
withoutBlock121 =
  Totals
    { files = 5,
      -- 241 - 1
      blocks = 240,
      -- 530 - 2
      txs = 528,
      -- Block 121 has no witness: 386
      witnessTxs = 386,
      -- 1,077 - 2
      inputs = 1075,
      -- 1,343 - 7
      outputs = 1336,
      -- 232,973 - 575
      bytes = 232398,
      -- 190,608 - 575
      baseBytes = 190033,
      -- 1,213,453,426,824 - 9,999,990,000
      amount = 1203453436824,
      failed = []
    }

-- | Block 121 as a failed block: 575 bytes at offset 33,035 of
-- blk00000.dat (files.json).
failedBlock121 :: Failure -> FailedBlock
failedBlock121 = FailedBlock 121 "31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac" (Place 0 33035 575)

-- | The totals of @chain.json@ without block 240: a coinbase with a
-- witness, one input and two outputs, of 252 bytes and a weight of 900,
-- which pays 2,500,000,000 satoshis.
withoutBlock240 :: Totals
withoutBlock240 =
  Totals
    { files = 5,
      blocks = 240,
      txs = 529,
      witnessTxs = 385,
      inputs = 1076,
      outputs = 1341,
      -- 232,973 - 252
      bytes = 232721,
      -- 190,608 - (900 - 252) / 3 = 190,608 - 216
      baseBytes = 190392,
      -- 1,213,453,426,824 - 2,500,000,000
      amount = 1210953426824,
      failed = []
    }

-- | The scan of these files of a folder of the regtest network.
scanFolder :: Int -> FilePath -> [FileBlocks] -> IO (FileScan Totals)
scanFolder workers path files = do
  folder <- openBlocksFolder btcRegTest path
  scanChain workers folder files (\_ _ -> pure ())

-- | The scan with records of these files of a folder of the regtest
-- network, with an action for the batches of each file. The numbers of
-- the transactions are those of the chain of the regtest data.
scanRecordsOf :: Int -> FilePath -> (Int -> Batch -> IO ()) -> [FileBlocks] -> IO (FileScan RecordTotals)
scanRecordsOf workers path sink files = do
  folder <- openBlocksFolder btcRegTest path
  numbers <- firstTxNumbers <$> chainOf blocksFolder
  scanChainRecords workers folder numbers files sink (\_ _ -> pure ())
