{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The scan with records of the scanner kernel in C: against what the
-- regtest node says of its blocks, on small blocks and undo records
-- written out here byte by byte, and against the reference in Haskell on
-- generated and on damaged blocks and undo records. Also the address key
-- of the kernel against haskoin-core, on scripts of every kind.
module Haskoin.Store.Settled.Kernel.ScanRecordsSpec (spec) where

import Control.Monad (forM, forM_)
import Data.Bits (shiftR, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (ShortByteString, toShort)
import Data.Either (isLeft, isRight)
import Data.Serialize (encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Data.Serialize qualified as S
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), Refusal (..), ScanError (..))
import Haskoin.Store.Settled.Kernel.ScanRecords
import Haskoin.Store.NodeFiles.ChainMap (ChainMap)
import Haskoin.Store.NodeFiles (undoChecksum)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads (chainOf, filesOf)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey)
import Haskoin.Store.Settled.Scan.AddressKey qualified as AddressKey
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Store.Settled.Scan.ByHand (block, plainTx, txWith)
import Haskoin.Store.Settled.Scan.KeyCases
import Haskoin.Store.Settled.Scan.Plan (FileBlocks (..), fileJobs, firstTxNumbers)
import Haskoin.Store.Settled.Scan.RecordCases
import Haskoin.Network.Common (VarInt (..))
import Haskoin.Network.Constants (bch, btc, btcRegTest)
import Haskoin.Transaction.Common (Tx (..), TxOut (..), txHash)
import Haskoin.Util (eitherToMaybe)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (Gen, arbitrary, choose, chooseInt, counterexample, discard, elements, forAll, frequency, oneof, property, vectorOf, (.&&.), (===))

spec :: Spec
spec = do
  describe "scanBlockRecords" $ do
    recordsAgainstTheNode (eitherToMaybe . kernelRecords btcRegTest)

    describe "on a block of two transactions and its undo record, written out byte by byte" $ do
      it "gives the records of a transaction that spends 50 coins of a key hash and pays 30 coins to a script hash" $
        kernelRecords btc (spending spentOutput)
          `shouldBe` Right
            BlockRecords
              { totals =
                  BlockResult
                    { -- 50 coins of the first transaction and 30 of the
                      -- second, in satoshis
                      amount = 8000000000,
                      -- 50 coins less 30 coins
                      fees = 2000000000,
                      -- 80 + 1 + 60 + 83
                      baseSize = 224,
                      txCount = 2,
                      witnessTxCount = 0,
                      inputCount = 2,
                      outputCount = 2,
                      spendCount = 1,
                      fundingCount = 1,
                      historyCount = 1
                    },
                -- The first transaction has 60 bytes and one output
                txPlaces = VS.fromList [TxPlace 81 0, TxPlace 141 1],
                -- The double SHA-256 of the 60 and of the 83 bytes, from
                -- Python's hashlib
                txIds = VS.fromList ["eb12242ee6d807b6", "9e6a0638b86a3635"],
                -- The block is given transaction number 10 for its first
                spends = VS.fromList [SpendRecord "1122334455667788" 3 2 11],
                -- The SHA-256 of a914 bb...bb 87. The first transaction
                -- has the output at position 0 of the block, so this one
                -- is at position 1.
                -- The rest of that hash is the rest of the record.
                fundings = VS.fromList [FundingRecord "bf6a7cd8fa4429337460836d" 11 1 3000000000 bbRest],
                -- The SHA-256 of 76a914 aa...aa 88ac, which the undo data
                -- has as form 0 and 20 bytes
                histories = VS.fromList [HistoryRecord "0ea5aa996d9cffea9ddd4202" 11]
              }
      it "writes the place of each transaction as two numbers of 4 bytes, least significant byte first" $
        -- Offsets 81 and 141 are 51 and 8d in hex, and the first outputs
        -- are 0 and 1
        fmap (bytesOf . (.txPlaces)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("51000000" <> "00000000" <> "8d000000" <> "01000000"))
      it "writes a spend record as 20 bytes: the height, the start of the id, the index of the output and the spender, each number most significant byte first" $
        -- Height 3, output 2, and transaction 11, which is 0b in hex
        fmap (bytesOf . (.spends)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("00000003" <> "1122334455667788" <> "00000002" <> "0000000b"))
      it
        "writes a funding record as 48 bytes: the address key, the transaction, the position in the block, the \
        \amount, each number most significant byte first, and the rest of the hash of the script" $
        -- Transaction 11, position 1, and 3,000,000,000 satoshis, which
        -- is b2d05e00 in hex
        fmap (bytesOf . (.fundings)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right
            ( hex
                ( "bf6a7cd8fa4429337460836d" <> "0000000b" <> "00000001" <> "00000000b2d05e00"
                    <> "fa0546e68c1e30bcac64177bd363097c6694b034"
                )
            )
      it "writes a history record as 16 bytes: the address key, then the transaction, most significant byte first" $
        fmap (bytesOf . (.histories)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("0ea5aa996d9cffea9ddd4202" <> "0000000b"))
      forM_ storedForms $ \(what, stored, keys) ->
        it ("gives " <> what) $
          fmap (map (.key) . VS.toList . (.histories)) (kernelRecords btc (spending ("06" <> "00" <> "32" <> stored)))
            `shouldBe` Right keys
      it "takes an output of the block itself: height 5 for a block of height 5" $
        -- 5 × 2 = 10
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending ("0a" <> "00" <> "32" <> keyHash)))
          `shouldBe` Right [SpendRecord "1122334455667788" 5 2 11]
      it "leaves the mark of an output of a coinbase out of the height: 7 is height 3" $
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending ("07" <> "00" <> "32" <> keyHash)))
          `shouldBe` Right [SpendRecord "1122334455667788" 3 2 11]
      it "gives a fee of 0 to a transaction that pays all the 30 coins that it spends" $
        -- 30 coins are 3 and nine zeros, compressed as 1 + 2 × 10 + 9 = 30
        fmap (.totals.fees) (kernelRecords btc (spending ("06" <> "00" <> "1e" <> keyHash))) `shouldBe` Right 0
      it "gives the last two transactions that fit in 32 bits the numbers 4,294,967,293 and 4,294,967,294" $
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending spentOutput) {firstNumber = 4294967293})
          `shouldBe` Right [SpendRecord "1122334455667788" 3 2 4294967294]
      it "scans a block of one transaction with no undo record" $
        fmap (.totals.txCount) (kernelRecords btc coinbaseOnly {undoRecord = Nothing}) `shouldBe` Right 1
      it "scans a block of one transaction with an undo record of one byte, 00: no entry" $
        fmap (.totals.txCount) (kernelRecords btc coinbaseOnly) `shouldBe` Right 1

    describe "refuses, with the place of what is wrong" $ do
      -- The block has 224 bytes: the second transaction is at offset 141.
      -- The undo data has 26 bytes: the count of entries at 0, the count
      -- of outputs of the entry at 1, the height at 2, a byte that means
      -- nothing at 3, the amount at 4, the form of the script at 5, and
      -- its 20 bytes at 6.
      forM_ refusals $ \(what, asked, refusal) ->
        it what $ kernelRecords btc asked `shouldBe` Left refusal
      it "an undo record that does not fit in the bytes that are given, before any read" $
        -- 26 bytes of undo data and 32 of checksum are given: 27 bytes of
        -- undo data would leave 31 for the checksum
        scanBlockRecords (addressKinds btc) (handJob (Just (UndoPlace 0 27))) handBlock (withChecksum parent (hex ("0101" <> spentOutput)))
          `shouldBe` Left (ScanError UndoOutsideBuffer 0)
      it "an undo record at a negative offset, before any read" $
        scanBlockRecords (addressKinds btc) (handJob (Just (UndoPlace (-1) 26))) handBlock (withChecksum parent (hex ("0101" <> spentOutput)))
          `shouldBe` Left (ScanError UndoOutsideBuffer 0)

    describe "against the reference" $ do
      it "gives each of the 247 blocks of the regtest node the records of the reference" $ do
        asked <- loadAsked
        [node.height | (node, one) <- asked, eitherToMaybe (kernelRecords btcRegTest one) /= eitherToMaybe (referenceRecords btcRegTest one)] `shouldBe` []
      it "refuses each block that the tests above refuse, as the reference does" $
        [what | (what, asked, _) <- refusals, not (isLeft (referenceRecords btc asked))] `shouldBe` []
      modifyMaxSuccess (const 300) $ do
        prop "gives generated blocks with generated undo records the records of the reference, and refuses none" $
          forAll (madeBlock True) $ \made ->
            let scanned = kernelRecords btc made.asked
             in (eitherToMaybe scanned === eitherToMaybe (referenceRecords btc made.asked)) .&&. property (isRight scanned)
        prop "gives generated blocks whose undo records have any height and any amount the answer of the reference: a refusal, or the same records" $
          forAll (madeBlock False) $ \made ->
            eitherToMaybe (kernelRecords btc made.asked) === eitherToMaybe (referenceRecords btc made.asked)

    describe "on damaged undo records, each with the checksum of its damaged bytes" $ do
      it "refuses the undo data of blocks 121, 127 and 204 cut at any byte, as the reference does" $ do
        asked <- loadAsked
        [ (height, cut)
          | height <- [121, 127, 204],
            let one = snd (asked !! height),
            Just record <- [one.undoRecord],
            cut <- [0 .. BS.length record - 33],
            let damaged = one {undoRecord = Just (withChecksum one.parentHash (BS.take cut record))},
            not (refusesTheUndo (kernelRecords btcRegTest damaged) && isLeft (referenceRecords btcRegTest damaged))
          ]
          `shouldBe` []
      it "gives blocks 121, 127 and 204 with any one byte of their undo data changed the answer of the reference: a refusal, or the same records" $ do
        asked <- loadAsked
        [ (height, at, change)
          | height <- [121, 127, 204],
            let one = snd (asked !! height),
            Just record <- [one.undoRecord],
            at <- [0 .. BS.length record - 33],
            change <- [0x01, 0x80, 0xff],
            let damaged = one {undoRecord = Just (withChecksum one.parentHash (changed at change (BS.dropEnd 32 record)))},
            eitherToMaybe (kernelRecords btcRegTest damaged) /= eitherToMaybe (referenceRecords btcRegTest damaged)
          ]
          `shouldBe` []
      it "gives blocks 121, 124 and 127 with any one byte of the block changed the answer of the reference" $ do
        asked <- loadAsked
        [ (height, at, change)
          | height <- [121, 124, 127],
            let one = snd (asked !! height),
            at <- [0 .. BS.length one.blockBytes - 1],
            change <- [0x01, 0x80, 0xff],
            let damaged = one {blockBytes = changed at change one.blockBytes},
            eitherToMaybe (kernelRecords btcRegTest damaged) /= eitherToMaybe (referenceRecords btcRegTest damaged)
          ]
          `shouldBe` []
      it "refuses each block of the regtest node that spends an output when it is given the undo record of block 121" $ do
        -- The checksum of a record covers the hash of the block before
        asked <- loadAsked
        let other = (snd (asked !! 121)).undoRecord
        [ node.height
          | (node, one) <- asked,
            node.height /= 121,
            node.txCount > 1,
            kernelRecords btcRegTest one {undoRecord = other} /= Left (ScanError UndoChecksum 0)
          ]
          `shouldBe` []

  describe "withRecordScans" $ do
    it "gives each block of the main chain in each regtest file, scanned with its whole files, the records of the block scanned alone" $
      forEachFile_ (Capacity 0 0 0 0) $ \_ expected batches ->
        concat batches `shouldBe` expected
    it "scans the 128 blocks of blk00000.dat in several calls when the arrays have the room of its largest block only, and in one call when they have the room of a block of 4,000,000 bytes" $ do
      few <- forEachFile (Capacity 0 0 0 0) (\file _ batches -> pure (file, length batches))
      many <- forEachFile (roomFor 4000000) (\file _ batches -> pure (file, length batches))
      (lookup 0 few > Just 1, lookup 0 many) `shouldBe` (True, Just 1)
    it "leaves no record of a block that it refuses, and scans the blocks after it" $ do
      (chain, files) <- loadPlan
      blockBytes <- loadUnmaskedBlockFile 3
      undoBytes <- loadUnmaskedUndoFile 3
      let jobs = fileJobs (firstTxNumbers chain) (files !! 3)
          -- Block 204, the 55th block of the 78 of the file, with the
          -- hash of another block before it
          wrong = [if job.height == 204 then BlockJob job.block job.undo job.height job.firstTx parent job.merkleRoot else job | job <- jobs]
      right <- concat <$> withRecordScans (addressKinds btcRegTest) (Capacity 0 0 0 0) blockBytes undoBytes jobs (mapM (traverse copyRecords) . batchBlocks)
      scanned <- concat <$> withRecordScans (addressKinds btcRegTest) (Capacity 0 0 0 0) blockBytes undoBytes wrong (mapM (traverse copyRecords) . batchBlocks)
      scanned `shouldBe` [if job.height == 204 then Left (ScanError UndoChecksum 0) else one | (job, one) <- zip jobs right]
    it "gives the counts of the arrays of a batch as the sums of the counts of its blocks" $ do
      (chain, files) <- loadPlan
      blockBytes <- loadUnmaskedBlockFile 2
      undoBytes <- loadUnmaskedUndoFile 2
      sizes <- withRecordScans (addressKinds btcRegTest) (roomFor 4000000) blockBytes undoBytes (fileJobs (firstTxNumbers chain) (files !! 2)) $ \batch ->
        pure
          ( (VS.length batch.txPlaces, VS.length batch.txIds, VS.length batch.spends, VS.length batch.fundings, VS.length batch.histories),
            let totals = [one | Right one <- batch.blocks]
             in (sum (map (.txCount) totals), sum (map (.txCount) totals), sum (map (.spendCount) totals), sum (map (.fundingCount) totals), sum (map (.historyCount) totals))
          )
      map fst sizes `shouldBe` map snd sizes

  describe "roomFor" $ do
    it "gives a block of 4,000,000 bytes room for 66,666 transactions of 60 bytes, 97,560 inputs of 41 bytes and 307,692 outputs of 13 bytes" $
      roomFor 4000000 `shouldBe` Capacity {txs = 66666, spends = 97560, fundings = 307692, histories = 97560}
    it "gives a block of 59 bytes room for no transaction" $
      (roomFor 59).txs `shouldBe` 0

  describe "capacityBytes" $
    it
      "counts 16 bytes for a transaction, 20 for a spend record, 48 for a funding record \
      \and 16 for a history record" $
      -- 16 × 1 + 20 × 10 + 48 × 100 + 16 × 1,000 = 16 + 200 + 4,800 + 16,000
      capacityBytes (Capacity 1 10 100 1000) `shouldBe` 21016

  describe "addressKey" $ do
    keysOfExamples (addressKey . addressKinds)
    modifyMaxSuccess (const 3000) $ do
      prop "answers as haskoin-core on Bitcoin, on scripts of every kind and on scripts that are one byte away from one" $
        forAll anyScript $ \script ->
          counterexample (show (BS.unpack script)) $
            addressKey (addressKinds btc) script === AddressKey.addressKey btc script
      prop "answers as haskoin-core on Bitcoin Cash, on scripts that do not start with the token prefix ef" $
        forAll anyScript $ \script ->
          counterexample (show (BS.unpack script)) $
            BS.take 1 script == BS.singleton 0xef
              || addressKey (addressKinds bch) script == AddressKey.addressKey bch script

-- | The bytes of an array of records, as the kernel wrote them.
bytesOf :: (VS.Storable a) => VS.Vector a -> ByteString
bytesOf records = BS.pack (VS.toList (VS.unsafeCast records))

-- | The hash of the block before the block written by hand: any hash.
parent :: BlockHash
parent = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"

-- | An undo record: undo data, then its checksum for the block before.
-- The checksum is an input of the scan, which a test does not check.
withChecksum :: BlockHash -> ByteString -> ByteString
withChecksum previous undo = undo <> S.encode (undoChecksum previous undo)

-- | An input of 41 bytes that spends output 2 of the transaction whose id
-- starts with this byte, then 22 33 ... ff 00 and 16 zero bytes.
spendingInput :: Text -> Text
spendingInput first = first <> "2233445566778899aabbccddeeff00" <> T.replicate 32 "0" <> "02000000" <> "00" <> "ffffffff"

-- | An output of 32 bytes: 30 coins, 3,000,000,000 satoshis, to the
-- script hash bb...bb.
payment :: Text
payment = "005ed0b200000000" <> "17" <> "a914" <> T.replicate 40 "b" <> "87"

-- | A transaction of 83 bytes: one 'spendingInput' and one 'payment'.
spender :: Text -> Text
spender first = txWith ("01" <> spendingInput first) ("01" <> payment) "00000000"

-- | The block of 224 bytes of these tests: the smallest transaction, of
-- 60 bytes, then a 'spender' at offset 141. Its version is at 141, its
-- count of inputs at 145, the outpoint at 146, the count of outputs at
-- 187 and the lock time at 220.
handBlock :: ByteString
handBlock = block [plainTx "00000000", spender "11"]

-- | A spent output of the undo data, 25 bytes: height 3, 50 coins, and
-- the key hash aa...aa. The height is doubled: 06. A byte follows that
-- means nothing. 50 coins are 5 and nine zeros, which Bitcoin Core
-- compresses as 1 + 4 × 10 + 9 = 50, 32 in hex.
spentOutput :: Text
spentOutput = "06" <> "00" <> "32" <> keyHash

-- | The key hash aa...aa as the undo data has it: form 0 and 20 bytes.
keyHash :: Text
keyHash = "00" <> T.replicate 40 "a"

-- | The block of these tests with undo data of one entry of one spent
-- output: what a scan of it is asked. The block has height 5, and its
-- first transaction the number 10.
spending :: Text -> Asked
spending stored = withUndo ("01" <> "01" <> stored)

-- | The block of these tests with this undo data.
withUndo :: Text -> Asked
withUndo undo =
  Asked
    { expectedTxs = 2,
      blockHeight = 5,
      firstNumber = 10,
      parentHash = parent,
      -- The double SHA-256 of the two ids, from Python's hashlib
      headerRoot = "217fec13248a9f8f423ab8a6c8348c7a98d77ccc6e1b97b514ec47b7f3b0b76a",
      blockBytes = handBlock,
      undoRecord = Just (withChecksum parent (hex undo))
    }

-- | A block of the smallest transaction alone, with an undo record of no
-- entry. With one transaction, the root is its id.
coinbaseOnly :: Asked
coinbaseOnly =
  (withUndo "00")
    { expectedTxs = 1,
      headerRoot = "eb12242ee6d807b6e54219b77158edb4628886571373681cef94d4570a67d912",
      blockBytes = block [plainTx "00000000"]
    }

-- | The job of the block of these tests, alone in its bytes, with undo
-- data at this place.
handJob :: Maybe UndoPlace -> BlockJob
handJob undo =
  BlockJob
    { block = BlockPlace 0 224 2,
      undo,
      height = 5,
      firstTx = 10,
      previous = parent,
      merkleRoot = "217fec13248a9f8f423ab8a6c8348c7a98d77ccc6e1b97b514ec47b7f3b0b76a"
    }

-- | Scripts as the undo data stores them, each with the address keys of
-- the history records that the input which spends it must get. The keys
-- are from Python's hashlib.
storedForms :: [(String, Text, [AddressKey])]
storedForms =
  [ ("the key of a914 aa...aa 87 to an input that spends form 1, a script hash", "01" <> T.replicate 40 "a", ["e14c56d77eab7b13407e51a4"]),
    ("no history record to an input that spends form 2, a public key of 33 bytes", "02" <> T.replicate 64 "a", []),
    ("no history record to an input that spends form 3, a public key of 33 bytes", "03" <> T.replicate 64 "a", []),
    ("no history record to an input that spends form 4, a public key of 65 bytes, with an x that is on the curve or not", "04" <> T.replicate 64 "0", []),
    ("no history record to an input that spends form 5, a public key of 65 bytes", "05" <> T.replicate 64 "a", []),
    -- 22 bytes: form 22 + 6 = 28, 1c in hex
    ("the key of the script to an input that spends a witness program of version 0 and 20 bytes, stored as it is", "1c" <> "0014" <> T.replicate 40 "a", ["8532ec6785e391b2af968b57"]),
    -- 34 bytes: form 40, 28 in hex
    ("the key of the script to an input that spends a witness program of version 1 and 32 bytes, stored as it is", "28" <> "5120" <> T.replicate 64 "a", ["9b1cb86b55d1af04b8024a46"]),
    -- 1 byte: form 7
    ("no history record to an input that spends the script OP_1, stored as it is", "07" <> "51", []),
    -- No byte: form 6
    ("no history record to an input that spends an empty script", "06", []),
    -- 25 bytes: form 31, 1f in hex. The node never stores this script as
    -- it is, but a reader of the format must take it.
    ("the key of the script to an input that spends a key hash script that is stored as it is", "1f" <> "76a914" <> T.replicate 40 "a" <> "88ac", ["0ea5aa996d9cffea9ddd4202"])
  ]

-- | Blocks and undo records that the kernel must refuse, each with its
-- refusal.
refusals :: [(String, Asked, ScanError)]
refusals =
  [ ( "an undo record whose checksum has one bit wrong, before any read",
      let asked = spending spentOutput in asked {undoRecord = changed 57 0x01 <$> asked.undoRecord},
      ScanError UndoChecksum 0
    ),
    ( "an undo record whose checksum is right for another block before, before any read",
      (spending spentOutput) {parentHash = blockHash "00000000000000000000000000000000000000000000000000000000000000ab"},
      ScanError UndoChecksum 0
    ),
    ( "a block of two transactions with no undo record",
      (spending spentOutput) {undoRecord = Nothing},
      ScanError UndoTxCount 0
    ),
    ( "undo data of no entry for a block of two transactions",
      withUndo "00",
      ScanError UndoTxCount 0
    ),
    ( "undo data of two entries for a block of two transactions, which needs one",
      withUndo ("02" <> "01" <> spentOutput <> "01" <> spentOutput),
      ScanError UndoTxCount 0
    ),
    ( "undo data of one entry for a block of one transaction, which needs none",
      coinbaseOnly {undoRecord = Just (withChecksum parent (hex ("0101" <> spentOutput)))},
      ScanError UndoTxCount 0
    ),
    ( "an entry of two outputs for a transaction of one input",
      withUndo ("01" <> "02" <> spentOutput <> spentOutput),
      ScanError UndoInputCount 1
    ),
    ( "an entry of no output for a transaction of one input",
      withUndo ("01" <> "00"),
      ScanError UndoInputCount 1
    ),
    ( "undo data that ends one byte before the end of its last script",
      spending (T.dropEnd 2 spentOutput),
      -- The 20 bytes of the hash would start at 6
      ScanError UndoTruncated 6
    ),
    ( "undo data that ends after its count of entries",
      withUndo "01",
      ScanError UndoTruncated 1
    ),
    ( "an undo record of no byte but its checksum",
      withUndo "",
      ScanError UndoTruncated 0
    ),
    ( "an undo record of no byte but its checksum, for a block of one transaction",
      coinbaseOnly {undoRecord = Just (withChecksum parent BS.empty)},
      ScanError UndoTruncated 0
    ),
    ( "a byte after the last script of the undo data",
      spending (spentOutput <> "00"),
      ScanError UndoTrailingBytes 26
    ),
    ( "a count of entries of 1 written in 3 bytes, which is not its shortest form",
      withUndo ("fd0100" <> "01" <> spentOutput),
      ScanError UndoBadNumber 0
    ),
    ( "a height that does not fit in 32 bits with its mark: 4,294,967,296",
      spending ("8efefeff00" <> "00" <> "32" <> keyHash),
      ScanError UndoBadNumber 2
    ),
    ( "an amount that does not fit in 64 bits",
      spending ("06" <> "00" <> T.replicate 20 "f" <> "00" <> keyHash),
      ScanError UndoBadNumber 4
    ),
    ( "a spent output with no height, as Bitcoin Core wrote them before version 0.15",
      -- No byte follows a height of 0
      spending ("00" <> "32" <> keyHash),
      ScanError UndoNoHeight 2
    ),
    ( "a spent output of a coinbase with no height",
      spending ("01" <> "32" <> keyHash),
      ScanError UndoNoHeight 2
    ),
    ( "a spent output of height 6 in a block of height 5",
      -- 6 × 2 = 12
      spending ("0c" <> "00" <> "32" <> keyHash),
      ScanError UndoHeightAbove 2
    ),
    ( "a transaction whose two inputs spend 10,000,000,000,000,000,000 satoshis each, which do not sum in 64 bits, at the second output",
      -- 1 and nineteen zeros, compressed as 1 + (10^10 - 1) × 10 + 9 =
      -- 100,000,000,000, which is 81f3c2dacf00 as a VARINT
      (withUndo ("01" <> "02" <> huge <> huge))
        { blockBytes = block [plainTx "00000000", txWith ("02" <> spendingInput "11" <> spendingInput "12") ("01" <> payment) "00000000"],
          headerRoot = "431946bda5cac802787a9ee85a97ef2ca9b84ed4f87bffea5468b37cc8ce5f03"
        },
      -- The second output follows the 29 bytes of the first, which has
      -- an amount of 6 bytes: 2 + 29
      ScanError UndoAmountOverflow 31
    ),
    ( "a transaction that pays 30 coins and spends 20, at the transaction",
      -- 20 coins are 2 and nine zeros, compressed as 1 + 1 × 10 + 9 = 20
      spending ("06" <> "00" <> "14" <> keyHash),
      ScanError NegativeFee 141
    ),
    ( "fees that do not sum in 64 bits, at the transaction that passes them",
      (withUndo ("02" <> "01" <> huge <> "01" <> huge))
        { expectedTxs = 3,
          blockBytes = block [plainTx "00000000", spender "11", spender "12"],
          headerRoot = "01d238fffe5cd8f8bf4eaa09e16935373e597f387d32c9b47f7c97b7533fcafd"
        },
      -- 141 + 83
      ScanError AmountOverflow 224
    ),
    ( "a first transaction number of 4,294,967,294 for two transactions: the second would have the largest number of 32 bits, which is kept free",
      (spending spentOutput) {firstNumber = 4294967294},
      ScanError TxNumberOverflow 0
    ),
    ( "a first transaction number of 4,294,967,296, which does not fit in 32 bits",
      (spending spentOutput) {firstNumber = 4294967296},
      ScanError TxNumberOverflow 0
    ),
    ( "a negative first transaction number",
      (spending spentOutput) {firstNumber = -1},
      ScanError TxNumberOverflow 0
    ),
    ( "a block whose ids do not have the merkle root that is given, at the end of the block",
      (spending spentOutput) {headerRoot = "217fec13248a9f8f423ab8a6c8348c7a98d77ccc6e1b97b514ec47b7f3b0b76b"},
      ScanError WrongRoot 224
    ),
    ( "a block with a byte after its last transaction, as the scan of the ids does",
      (spending spentOutput) {blockBytes = handBlock <> BS.singleton 0},
      ScanError TrailingBytes 224
    ),
    ( "a block that ends one byte before the end of its lock time, as the scan of the ids does",
      (spending spentOutput) {blockBytes = BS.dropEnd 1 handBlock},
      ScanError Truncated 220
    ),
    ( "a count of transactions that no block of this size can have, before any read",
      -- 224 bytes cannot hold four transactions of 60 bytes
      (spending spentOutput) {expectedTxs = 4},
      ScanError WrongTxCount 0
    )
  ]
  where
    huge = "06" <> "00" <> "81f3c2dacf00" <> keyHash

-- | Whether a scan is refused for its undo record.
refusesTheUndo :: Either ScanError BlockRecords -> Bool
refusesTheUndo = \case
  Left refused -> refused.refusal `elem` [UndoTruncated, UndoTxCount, UndoInputCount, UndoBadNumber]
  Right _ -> False

-- | Bytes with the byte at this place combined by exclusive or with a
-- change.
changed :: Int -> Word8 -> ByteString -> ByteString
changed at change whole = BS.take at whole <> BS.singleton (BS.index whole at `xor` change) <> BS.drop (at + 1) whole

-- | A generated block with its undo record: what a scan is asked, and the
-- outputs that the undo data was written from.
data Made = Made
  { asked :: Asked,
    spent :: [[StoredOutput]]
  }
  deriving (Show)

-- | A block of 1 to 10 transactions of the generators of haskoin-core,
-- with and without a witness, and undo data with a spent output for each
-- input of each transaction but the first.
--
-- A fair block is one that a scan must take: each spent output has a
-- height from 1 to the height of the block, and each transaction spends
-- at least what it pays. Else the heights start at 0 and pass the height
-- of the block, and the amounts are any.
madeBlock :: Bool -> Gen Made
madeBlock fair = do
  count <- choose (1, 10)
  txs <- vectorOf count (arbitraryTx btc)
  blockHeight <- choose (1, 1000000)
  firstNumber <- choose (0, 4000000000)
  parentHash <- arbitraryBlockHash
  spent <- forM (drop 1 txs) $ \tx -> do
    outputs <- vectorOf (length tx.inputs) (storedOutput fair blockHeight)
    pure (if fair then paying tx outputs else outputs)
  -- Two equal transactions make a tree that is refused: another case
  headerRoot <- either (const discard) pure (buildMerkleRoot (map txHash txs))
  let asked =
        Asked
          { expectedTxs = count,
            blockHeight,
            firstNumber,
            parentHash,
            headerRoot,
            blockBytes = BS.replicate 80 0 <> encode (VarInt (fromIntegral count)) <> foldMap encode txs,
            undoRecord = Just (withChecksum parentHash (undoData spent))
          }
  pure Made {asked, spent}
  where
    -- The first output gets what the transaction pays on top of its own
    -- amount, so the fee is never negative
    paying :: Tx -> [StoredOutput] -> [StoredOutput]
    paying tx = \case
      first : rest -> StoredOutput first.height first.coinbase (first.amount + sum [output.value | output <- tx.outputs]) first.script : rest
      [] -> []

-- | A spent output of the undo data of a block of this height, with a
-- script in any of its stored forms.
storedOutput :: Bool -> BlockHeight -> Gen StoredOutput
storedOutput fair height = do
  made <- if fair then choose (1, height) else frequency [(8, choose (1, height)), (1, pure 0), (1, choose (height + 1, height + 10))]
  coinbase <- arbitrary
  -- 21 million coins at most, as an amount of the chain
  amount <- if fair then choose (0, 2100000000000000) else oneof [choose (0, 2100000000000000), arbitrary]
  script <-
    oneof
      [ KeyHashForm <$> bytes 20,
        ScriptHashForm <$> bytes 20,
        PublicKeyForm <$> elements [2, 3, 4, 5] <*> bytes 32,
        WholeScript <$> anyScript
      ]
  pure StoredOutput {height = made, coinbase, amount, script}

-- | This count of random bytes.
bytes :: Int -> Gen ByteString
bytes count = BS.pack <$> vectorOf count arbitrary

-- | Undo data as Bitcoin Core writes it, from the outputs that each
-- transaction but the first spends: the count of entries, then for each
-- entry the count of its outputs and the outputs.
undoData :: [[StoredOutput]] -> ByteString
undoData entries = compactSize (length entries) <> foldMap entry entries
  where
    entry outputs = compactSize (length outputs) <> foldMap output outputs
    output :: StoredOutput -> ByteString
    output stored =
      varIntBytes (2 * fromIntegral stored.height + (if stored.coinbase then 1 else 0))
        -- A byte that means nothing follows a height that is not 0
        <> (if stored.height > 0 then BS.singleton 0 else BS.empty)
        <> varIntBytes (compressAmount stored.amount)
        <> script stored.script
    script = \case
      KeyHashForm hash -> BS.singleton 0 <> hash
      ScriptHashForm hash -> BS.singleton 1 <> hash
      PublicKeyForm form x -> BS.singleton form <> x
      WholeScript whole -> varIntBytes (fromIntegral (BS.length whole) + 6) <> whole
    compactSize :: Int -> ByteString
    compactSize = encode . VarInt . fromIntegral

-- | A number as a VARINT of Bitcoin Core: WriteVarInt of serialize.h.
-- Base 128, the most significant byte first, each byte but the last with
-- its high bit set, and one taken off before each byte but the last.
varIntBytes :: Word64 -> ByteString
varIntBytes number = BS.pack (go (number `shiftR` 7) [fromIntegral (number .&. 0x7f)])
  where
    go 0 written = written
    go left written = go ((left - 1) `shiftR` 7) ((fromIntegral ((left - 1) .&. 0x7f) .|. 0x80) : written)

-- | An amount in the compressed form of Bitcoin Core: CompressAmount of
-- compressor.cpp.
compressAmount :: Word64 -> Word64
compressAmount 0 = 0
compressAmount amount
  | zeros < 9 = 1 + (digits `div` 10 * 9 + digits `mod` 10 - 1) * 10 + zeros
  | otherwise = 1 + (digits - 1) * 10 + 9
  where
    (digits, zeros) = strip amount 0
    -- The amount without the zeros at its end, 9 at most, and their count
    strip left count
      | left `mod` 10 == 0 && count < 9 = strip (left `div` 10) (count + 1)
      | otherwise = (left, count)

-- | A script of any kind: one that has an address on some network, one
-- that is one step away from such a script, a script of an output of the
-- generators of haskoin-core, or random bytes.
anyScript :: Gen ByteString
anyScript =
  frequency
    [ (3, withAddress),
      (6, withAddress >>= nearly),
      (1, (.script) <$> (arbitraryTx btc >>= elements . (.outputs))),
      (1, chooseInt (0, 50) >>= bytes),
      -- A first byte that starts a kind of script, then random bytes
      (1, BS.cons <$> elements [0x00, 0x51, 0x60, 0x76, 0xa9, 0xaa, 0xef] <*> (elements [1, 3, 21, 22, 24, 33, 34] >>= bytes))
    ]

-- | A script that has an address on Bitcoin or on Bitcoin Cash: a key
-- hash, a script hash of 20 or of 32 bytes, or a witness program of
-- version 0 to 16.
withAddress :: Gen ByteString
withAddress =
  oneof
    [ (\hash -> BS.pack [0x76, 0xa9, 20] <> hash <> BS.pack [0x88, 0xac]) <$> bytes 20,
      (\hash -> BS.pack [0xa9, 20] <> hash <> BS.singleton 0x87) <$> bytes 20,
      (\hash -> BS.pack [0xaa, 32] <> hash <> BS.singleton 0x87) <$> bytes 32,
      program 0x00 <$> (elements [20, 32] >>= bytes),
      program <$> choose (0x51, 0x60) <*> (chooseInt (2, 40) >>= bytes),
      pure (BS.pack [0x51, 0x02, 0x4e, 0x73])
    ]
  where
    program version pushed = BS.pack [version, fromIntegral (BS.length pushed)] <> pushed

-- | A script that is one step away from this one: a byte changed, a byte
-- taken off or put in at any place, a program of another size or of
-- another version, or the same script.
nearly :: ByteString -> Gen ByteString
nearly script =
  oneof
    [ do
        at <- chooseInt (0, BS.length script - 1)
        change <- oneof [elements [0x01, 0x80, 0xff], choose (1, 255)]
        pure (changed at change script),
      do
        at <- chooseInt (0, BS.length script - 1)
        pure (BS.take at script <> BS.drop (at + 1) script),
      do
        at <- chooseInt (0, BS.length script)
        byte <- arbitrary
        pure (BS.take at script <> BS.singleton byte <> BS.drop at script),
      -- A witness program of any size from 0 to 75 bytes, after any byte
      -- that pushes a small number or is beside one
      do
        version <- elements [0x00, 0x4f, 0x50, 0x51, 0x52, 0x60, 0x61]
        size <- chooseInt (0, 75)
        pushed <- bytes size
        pure (BS.pack [version, fromIntegral size] <> pushed),
      pure script
    ]

-- | The map of the regtest chain and the blocks of each of its files.
loadPlan :: IO (ChainMap, [FileBlocks])
loadPlan = (,) <$> chainOf blocksFolder <*> filesOf blocksFolder

-- | 'forEachFile' for a check that gives nothing.
forEachFile_ :: Capacity -> (Int -> [Either ScanError BlockRecords] -> [[Either ScanError BlockRecords]] -> IO ()) -> IO ()
forEachFile_ capacity check = () <$ forEachFile capacity check

-- | Runs a check on each regtest file: its number, the records of each
-- block of the main chain in it as the scan of the block alone gives
-- them, in the order of the file, and the blocks of each batch of the
-- scan of the whole file with arrays of this capacity.
forEachFile :: Capacity -> (Int -> [Either ScanError BlockRecords] -> [[Either ScanError BlockRecords]] -> IO a) -> IO [a]
forEachFile capacity check = do
  (chain, files) <- loadPlan
  asked <- map snd <$> loadAsked
  forM files $ \file -> do
    blockBytes <- loadUnmaskedBlockFile file.file
    undoBytes <- loadUnmaskedUndoFile file.file
    let jobs = fileJobs (firstTxNumbers chain) file
    batches <- withRecordScans (addressKinds btcRegTest) capacity blockBytes undoBytes jobs (mapM (traverse copyRecords) . batchBlocks)
    check file.file [kernelRecords btcRegTest (asked !! fromIntegral job.height) | job <- jobs] batches

-- | An output that a block spends, as the undo data stores it: the
-- generator of this spec writes the short forms of a script itself, which
-- haskoin-core restores to whole scripts when it reads them.
data StoredOutput = StoredOutput
  { height :: !Word32,
    coinbase :: !Bool,
    amount :: !Word64,
    script :: !StoredScript
  }
  deriving (Eq, Show)

-- | An output script as the undo data stores it: @ScriptCompression@ of
-- Bitcoin Core.
data StoredScript
  = -- | form 0: the 20 bytes of the hash of a public key
    KeyHashForm !ByteString
  | -- | form 1: the 20 bytes of the hash of a script
    ScriptHashForm !ByteString
  | -- | forms 2 to 5, with the form: the 32 bytes of the x of a public key
    PublicKeyForm !Word8 !ByteString
  | -- | any other script, as it is
    WholeScript !ByteString
  deriving (Eq, Show)

-- | Bytes 12 to 31 of the SHA-256 of a914 bb...bb 87, from Python's
-- hashlib: the rest of the hash of the script of its funding record.
bbRest :: ShortByteString
bbRest = toShort (hex "fa0546e68c1e30bcac64177bd363097c6694b034")

