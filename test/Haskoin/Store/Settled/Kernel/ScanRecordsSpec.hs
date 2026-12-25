-- | The scan with records of the scanner kernel in C: against what the
-- regtest node says of its blocks, on small blocks and undo records
-- written out here byte by byte, and against the reference in Haskell on
-- generated and on damaged blocks and undo records. Also the compact
-- address of the kernel against haskoin-core, on scripts of every kind,
-- and its route against the table of the classes.
module Haskoin.Store.Settled.Kernel.ScanRecordsSpec (spec) where

import Control.Monad (forM, forM_)
import Data.Bits (shiftR, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (decode, encode)
import Data.Either (isLeft, isRight)
import Data.List (sort)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Haskoin.Block.Common (Block (..), BlockHash, BlockHeight)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Network.Common (VarInt (..))
import Haskoin.Network.Constants (SomeNetwork, bch, btc, btcRegTest, someNetwork, withNetwork)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.NodeFiles (undoChecksum)
import Haskoin.Store.NodeFiles.ChainMap (ChainMap)
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), Refusal (..), ScanError (..))
import Haskoin.Store.Settled.Kernel.ScanRecords
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads (chainOf, filesOf)
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Store.Settled.Scan.ByHand (block, plainTx, printf2, txWith, witnessTx)
import Haskoin.Store.Settled.Scan.ByHand qualified as ByHand
import Haskoin.Store.Settled.Scan.CompactCases
import Haskoin.Store.Settled.Scan.Plan (FileBlocks (..), fileJobs, firstTxNumbers)
import Haskoin.Store.Settled.Scan.RecordCases
import Haskoin.Store.Settled.Scan.Reference (compactOf, routeOf)
import Haskoin.Transaction.Common
  ( LockTime (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    txHash,
  )
import Haskoin.Util (eitherToMaybe)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
  ( Gen,
    Positive (..),
    arbitrary,
    choose,
    chooseInt,
    counterexample,
    discard,
    elements,
    forAll,
    frequency,
    oneof,
    property,
    vectorOf,
    (.&&.),
    (===),
  )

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
                      coinbaseAmount = 5000000000,
                      -- 50 coins less 30 coins
                      fees = 2000000000,
                      -- 80 + 1 + 60 + 83
                      baseSize = 224,
                      txCount = 2,
                      witnessTxCount = 0,
                      inputCount = 2,
                      outputCount = 2,
                      spendCount = 1,
                      addressCount = 1,
                      keptCount = 1
                    },
                -- The first transaction has 60 bytes and one output
                txPlaces = VS.fromList [TxPlace 81 0, TxPlace 141 1],
                -- The double SHA-256 of the 60 and of the 83 bytes, from
                -- Python's hashlib
                txIds = VS.fromList ["eb12242ee6d807b6", "9e6a0638b86a3635"],
                -- The same ids whole, as a node prints them: the reverse
                -- of their bytes. The block has height 5.
                txs =
                  VS.fromList
                    [ TxRow "12d9670a57d494ef1c68731357868862b4ed5871b71942e5b607d8e62e2412eb" 5 0,
                      TxRow "f5deeac27cd6e24a75201b73119eabfa649732ce73d48be035366ab838066a9e" 5 1
                    ],
                -- The list of the second transaction follows the count of
                -- lists, at offset 1
                undoOffsets = VS.fromList [UndoOffset 1, UndoOffset 1],
                -- The block is given transaction number 10 for its first
                spends = VS.fromList [SpendRecord "1122334455667788" 3 2 11 0],
                -- The script hash bb...bb, in the class of script hashes
                -- of Bitcoin. The first transaction has the output at
                -- position 0 of the block, so this one is at position 1.
                addresses = VS.fromList [AddressRecord 1918418687 bbAddress 5 1 3000000000 1],
                -- The first output has an empty script, which has no
                -- address and which anyone can spend
                kept = VS.fromList [KeptOutput 5 0 5000000000 0 0 0]
              }
      it "writes the place of each transaction as two numbers of 4 bytes, least significant byte first" $
        -- Offsets 81 and 141 are 51 and 8d in hex, and the first outputs
        -- are 0 and 1
        fmap (bytesOf . (.txPlaces)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("51000000" <> "00000000" <> "8d000000" <> "01000000"))
      it
        "writes the row of a transaction as 40 bytes: the id, then the height and the position each taken from \
        \ffffffff, most significant byte first"
        $
        -- Height 5 and position 1 of the second transaction
        fmap (BS.drop 40 . bytesOf . (.txs)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right
            ( hex
                ( "9e6a0638b86a3635e08bd473ce329764"
                    <> "faab9e11731b20754ae2d67cc2eadef5"
                    <> "fffffffa"
                    <> "fffffffe"
                )
            )
      it
        "writes a kept output as 28 bytes: the height, the position, the amount, the output, and where its script is, \
        \each number most significant byte first"
        $
        -- Height 5, position 0, 5,000,000,000 satoshis, output 0, and no
        -- script
        fmap (bytesOf . (.kept)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right
            (hex ("00000005" <> "00000000" <> "000000012a05f200" <> "00000000" <> "00000000" <> "00000000"))
      it "writes the offsets of the undo data as 4 bytes each, least significant byte first" $
        fmap (bytesOf . (.undoOffsets)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("01000000" <> "01000000"))
      it
        "writes a spend record as 24 bytes: the height, the start of the id, the index of the output, the spender \
        \and the index of its input, each number most significant byte first"
        $
        -- Height 3, output 2, transaction 11, which is 0b in hex, and input 0
        fmap (bytesOf . (.spends)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("00000003" <> "1122334455667788" <> "00000002" <> "0000000b" <> "00000000"))
      it
        "writes an address record as 68 bytes: the route, the compact address, the height and the position \
        \taken from ffffffff, the amount and the output, each number most significant byte first"
        $
        -- Height 5, position 1, 3,000,000,000 satoshis, which is b2d05e00
        -- in hex, and output 1
        fmap (bytesOf . (.addresses)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right
            ( hex
                ( "7258beff"
                    <> "01"
                    <> T.replicate 40 "b"
                    <> T.replicate 46 "0"
                    <> "fffffffa"
                    <> "fffffffe"
                    <> "00000000b2d05e00"
                    <> "00000001"
                )
            )
      forM_ storedForms $ \(what, stored) ->
        it ("steps over " <> what <> ", and gives the height and the amount that follow it") $
          fmap
            (\scanned -> (VS.toList scanned.spends, scanned.totals.fees))
            (kernelRecords btc (spending ("06" <> "00" <> "32" <> stored)))
            `shouldBe` Right ([SpendRecord "1122334455667788" 3 2 11 0], 2000000000)
      it "takes an output of the block itself: height 5 for a block of height 5" $
        -- 5 × 2 = 10
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending ("0a" <> "00" <> "32" <> keyHash)))
          `shouldBe` Right [SpendRecord "1122334455667788" 5 2 11 0]
      it "leaves the mark of an output of a coinbase out of the height: 7 is height 3" $
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending ("07" <> "00" <> "32" <> keyHash)))
          `shouldBe` Right [SpendRecord "1122334455667788" 3 2 11 0]
      it "gives a fee of 0 to a transaction that pays all the 30 coins that it spends" $
        -- 30 coins are 3 and nine zeros, compressed as 1 + 2 × 10 + 9 = 30
        fmap (.totals.fees) (kernelRecords btc (spending ("06" <> "00" <> "1e" <> keyHash))) `shouldBe` Right 0
      it "gives the last two transactions that fit in 32 bits the numbers 4,294,967,293 and 4,294,967,294" $
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending spentOutput) {firstNumber = 4294967293})
          `shouldBe` Right [SpendRecord "1122334455667788" 3 2 4294967294 0]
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
        scanBlockRecords
          (addressKinds btc)
          (handJob (Just (UndoPlace 0 27)))
          handBlock
          (withChecksum parent (hex ("0101" <> spentOutput)))
          `shouldBe` Left (ScanError UndoOutsideBuffer 0)
      it "an undo record at a negative offset, before any read" $
        scanBlockRecords
          (addressKinds btc)
          (handJob (Just (UndoPlace (-1) 26)))
          handBlock
          (withChecksum parent (hex ("0101" <> spentOutput)))
          `shouldBe` Left (ScanError UndoOutsideBuffer 0)

    describe "against the reference" $ do
      it "gives each of the 247 blocks of the regtest node the records of the reference" $ do
        asked <- loadAsked
        [ node.height
          | (node, one) <- asked,
            eitherToMaybe (kernelRecords btcRegTest one) /= eitherToMaybe (referenceRecords btcRegTest one)
          ]
          `shouldBe` []
      it "refuses each block that the tests above refuse, as the reference does" $
        [what | (what, asked, _) <- refusals, not (isLeft (referenceRecords btc asked))] `shouldBe` []
      -- the edges are those of the examples above, the blocks of the node
      -- damaged at every byte, and the shapes below; these are a few more
      prop "gives generated blocks with generated undo records the records of the reference, and refuses none" $
        forAll (madeBlock True) $ \made ->
          let scanned = kernelRecords btc made.asked
           in (eitherToMaybe scanned === eitherToMaybe (referenceRecords btc made.asked))
                .&&. property (isRight scanned)
      prop
        "gives generated blocks whose undo records have any height and any amount the answer of the reference: a \
        \refusal, or the same records"
        $ forAll (madeBlock False)
        $ \made ->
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
      it
        "gives blocks 121, 127 and 204 with any one byte of their undo data changed the answer of the reference: a \
        \refusal, or the same records"
        $ do
          asked <- loadAsked
          [ (height, at, change)
            | height <- [121, 127, 204],
              let one = snd (asked !! height),
              Just record <- [one.undoRecord],
              at <- [0 .. BS.length record - 33],
              change <- [0x01, 0x80, 0xff],
              let damaged =
                    one {undoRecord = Just (withChecksum one.parentHash (changed at change (BS.dropEnd 32 record)))},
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
      it
        "refuses each block of the regtest node that spends an output when it is given the undo record of block 121"
        $ do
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

    describe "on bytes that are not a block, alone in their bytes, with undo data that fits them" $ do
      -- In a block of one plain transaction, the transaction is at offset
      -- 81: its version at 81, the count of inputs at 85, the outpoint at
      -- 86, the size of the input script at 122, the sequence at 123, the
      -- count of outputs at 127, the amount at 128, the size of the output
      -- script at 136 and the lock time at 137. The block ends at 141.
      forM_ blockRefusals $ \(what, txCount, given, refusal) ->
        it ("refuses " <> what) $ kernelRecords btc (alone txCount given) `shouldBe` Left refusal
      forM_
        [(0, "no transaction"), (-1, "a negative count of transactions"), (maxBound, "the largest count there is")]
        $ \(txCount, what) ->
          it ("refuses a count of " <> what <> ", before any read and with no memory for its records") $
            kernelRecords btc (alone txCount (block [plainTx "00000000"])) `shouldBe` Left (ScanError WrongTxCount 0)
      it "refuses each block that the tests above refuse, as the reference does" $
        [what | (what, txCount, given, _) <- blockRefusals, isRight (referenceRecords btc (alone txCount given))]
          `shouldBe` []
      it "takes the merkle root of two ids, and of three ids with the third hashed with itself" $
        -- The roots are the double SHA-256 of the ids, from Python's hashlib
        map
          (isRight . kernelRecords btc)
          [ (alone 2 (block [plainTx "00000000", plainTx "01000000"]))
              { headerRoot = "b7b445ff849ddd4cd97891261e2bfd1e2e1cf971baf5362c27b2ed499594ddff"
              },
            (alone 3 (block [plainTx "00000000", plainTx "01000000", plainTx "02000000"]))
              { headerRoot = "0840d61bfcf084a14221d9c8b98012c9a2faac816dceb4eda68203b97251c098"
              }
          ]
          `shouldBe` [True, True]
      it "gives a transaction with a witness the id without it" $
        fmap (map (.txid) . VS.toList . (.txs)) (kernelRecords btc (alone 1 (block [witnessTx "01" "0101aa"])))
          `shouldBe` Right ["12d9670a57d494ef1c68731357868862b4ed5871b71942e5b607d8e62e2412eb"]
      it "sums amounts up to the largest number of 64 bits" $
        -- ffffffffffffffff is 18,446,744,073,709,551,615
        fmap
          (.totals.amount)
          ( kernelRecords btc . alone 1 $
              block [txWith ("01" <> ByHand.input) ("02" <> "ffffffffffffffff00" <> "000000000000000000") "00000000"]
          )
          `shouldBe` Right 18446744073709551615
      it "keeps an output with no address whose script is of 10,000 bytes, and none whose script is of 10,001" $
        fmap
          (map (.output) . VS.toList . (.kept))
          (kernelRecords btc (fairly [txOf 0 [inputOf 0] (map outputOf [10001, 10000]) []]))
          `shouldBe` Right [1]
      forM_ shapes $ \(what, txs) ->
        it ("gives the records of the reference to " <> what) $
          let asked = fairly txs
              scanned = kernelRecords btc asked
           in (eitherToMaybe scanned === eitherToMaybe (referenceRecords btc asked)) .&&. property (isRight scanned)
      it
        "refuses blocks 121, 124 and 207 cut at any byte: as cut, or for their count when what is left cannot \
        \hold their transactions"
        $ do
          asked <- loadAsked
          [ (height, cut)
            | height <- [121, 124, 207],
              let one = snd (asked !! height),
              cut <- [0 .. BS.length one.blockBytes - 1],
              not (isCut one.expectedTxs cut (kernelRecords btcRegTest one {blockBytes = BS.take cut one.blockBytes}))
            ]
            `shouldBe` []
      -- The large blocks, whose counts take three bytes: every byte of
      -- those counts and the bytes beside them changed, and the block cut
      -- inside them and at its end; and a few bytes anywhere, at random
      forM_ largeCounts $ \(height, counts) -> beforeAll (askedAt height) $ do
        it
          ( "gives block "
              <> show height
              <> " with a byte of a count of three bytes changed the answer of the \
                 \reference"
          )
          $ \one ->
            [ (at, change)
            | at <- countBytes counts one,
              change <- [0x01, 0x80, 0xff],
              let damaged = one {blockBytes = changed at change one.blockBytes},
              eitherToMaybe (kernelRecords btcRegTest damaged) /= eitherToMaybe (referenceRecords btcRegTest damaged)
            ]
              `shouldBe` []
        it ("refuses block " <> show height <> " cut inside a count of three bytes or at its end, as cut") $ \one ->
          [ cut
          | cut <- countBytes counts one <> [BS.length one.blockBytes - 1],
            not (isCut one.expectedTxs cut (kernelRecords btcRegTest one {blockBytes = BS.take cut one.blockBytes}))
          ]
            `shouldBe` []
        it ("gives block " <> show height <> " with one byte changed the answer of the reference") $ \one ->
          forAll ((,) <$> choose (0, BS.length one.blockBytes - 1) <*> choose (1, 255)) $ \(at, change) ->
            let damaged = one {blockBytes = changed at change one.blockBytes}
             in eitherToMaybe (kernelRecords btcRegTest damaged)
                  === eitherToMaybe (referenceRecords btcRegTest damaged)
        it ("refuses block " <> show height <> " cut at a byte: as cut, or for its count") $ \one ->
          forAll (choose (0, BS.length one.blockBytes - 1)) $ \cut ->
            isCut one.expectedTxs cut (kernelRecords btcRegTest one {blockBytes = BS.take cut one.blockBytes})
      prop "gives any bytes the answer of the reference" $ \garbage (Positive txCount) ->
        let asked = alone txCount (BS.pack garbage)
         in eitherToMaybe (kernelRecords btc asked) === eitherToMaybe (referenceRecords btc asked)
      prop "gives a header and a count followed by any bytes the answer of the reference" $ \garbage ->
        let asked = alone 1 (block [T.pack (concatMap (printf2 . fromIntegral) (garbage :: [Word8]))])
         in eitherToMaybe (kernelRecords btc asked) === eitherToMaybe (referenceRecords btc asked)

  describe "withRecordScans" $ do
    it
      "gives each block of the main chain in each regtest file, scanned with its whole files, the records of the \
      \block scanned alone"
      $ forEachFile_ largestBlock
      $ \_ expected batches ->
        concat batches `shouldBe` expected
    it
      "scans the 128 blocks of blk00000.dat in several calls when the arrays have the room of its largest block only, \
      \and in one call when they have the room of a block of 4,000,000 bytes"
      $ do
        few <- forEachFile largestBlock (\file _ batches -> pure (file, length batches))
        many <- forEachFile (const (roomFor 4000000)) (\file _ batches -> pure (file, length batches))
        (lookup 0 few > Just 1, lookup 0 many) `shouldBe` (True, Just 1)
    it "leaves no record of a block that it refuses, and scans the blocks after it" $ do
      (chain, files) <- loadPlan
      blockBytes <- loadUnmaskedBlockFile 3
      undoBytes <- loadUnmaskedUndoFile 3
      let jobs = fileJobs (firstTxNumbers chain) (files !! 3)
          -- Block 204, the 55th block of the 78 of the file, with the
          -- hash of another block before it
          wrong =
            [ if job.height == 204
                then BlockJob job.block job.undo job.height job.firstTx parent job.merkleRoot
                else job
            | job <- jobs
            ]
      let scanAll these =
            concat
              <$> withScanArrays
                (largestBlock these)
                ( \arrays ->
                    withRecordScans
                      (addressKinds btcRegTest)
                      arrays
                      blockBytes
                      undoBytes
                      these
                      (mapM (traverse copyRecords) . batchBlocks)
                )
      right <- scanAll jobs
      scanned <- scanAll wrong
      scanned
        `shouldBe` [ if job.height == 204 then Left (ScanError UndoChecksum 0) else one
                   | (job, one) <- zip jobs right
                   ]
    it "gives the counts of the arrays of a batch as the sums of the counts of its blocks" $ do
      (chain, files) <- loadPlan
      blockBytes <- loadUnmaskedBlockFile 2
      undoBytes <- loadUnmaskedUndoFile 2
      sizes <-
        withScanArrays (roomFor 4000000) $ \arrays -> withRecordScans
          (addressKinds btcRegTest)
          arrays
          blockBytes
          undoBytes
          (fileJobs (firstTxNumbers chain) (files !! 2))
          $ \batch ->
            pure
              ( [VS.length batch.txPlaces, VS.length batch.txIds, VS.length batch.txs, VS.length batch.undoOffsets]
                  <> [VS.length batch.spends, VS.length batch.addresses, VS.length batch.kept],
                let totals = [one | Right one <- batch.blocks]
                    txs = sum (map (.txCount) totals)
                 in [txs, txs, txs, txs]
                      <> [sum (map count totals) | count <- [(.spendCount), (.addressCount), (.keptCount)]]
              )
      map fst sizes `shouldBe` map snd sizes

  describe "roomFor" $ do
    it
      "gives a block of 4,000,000 bytes room for 66,666 transactions of 60 bytes, 97,560 inputs of 41 bytes, \
      \307,692 outputs of 13 bytes and 444,444 of 9"
      $ roomFor 4000000 `shouldBe` Capacity {txs = 66666, spends = 97560, addresses = 307692, kept = 444444}
    it "gives a block of 59 bytes room for no transaction" $
      (roomFor 59).txs `shouldBe` 0

  describe "capacityBytes" $
    it "counts 60 bytes for a transaction, 24 for a spend record, 68 for an address record and 28 for a kept output" $
      -- 60 × 1 + 24 × 10 + 68 × 100 + 28 × 1,000 = 60 + 240 + 6,800 + 28,000
      capacityBytes (Capacity 1 10 100 1000) `shouldBe` 35100

  describe "compactAddress" $ do
    compactsOfExamples (compactAddress . addressKinds)
    it "answers as haskoin-core on Bitcoin, on every script one step away from one of every kind" $
      [script | script <- nearScripts, compactAddress (addressKinds btc) script /= compactOf btc script]
        `shouldBe` []
    it
      "answers as haskoin-core on Bitcoin Cash, on every script one step away from one of every kind, and with \
      \token prefixes"
      $ [ script
        | script <- nearScripts <> tokenScripts,
          compactAddress (addressKinds bch) script /= compactOf bch script
        ]
        `shouldBe` []
    prop
      "answers as haskoin-core on Bitcoin, on scripts of every kind and on scripts that are one byte away from one"
      $ forAll anyScript
      $ \script ->
        counterexample (show (BS.unpack script)) $
          compactAddress (addressKinds btc) script === compactOf btc script
    prop "answers as haskoin-core on Bitcoin Cash, on scripts of every kind, with and without a token prefix" $
      forAll (anyScript >>= withToken) $ \script ->
        counterexample (show (BS.unpack script)) $
          compactAddress (addressKinds bch) script === compactOf bch script

  describe "addressRoute" $ do
    forM_ routeExamples $ \(what, chain, compact, route) ->
      it ("gives " <> what) $ addressRoute (withNetwork chain addressKinds) compact `shouldBe` route
    it
      "gives the route of the table of the classes to the compact address of every script one step away from one \
      \of every kind, on both chains"
      $ concat
        [ withNetwork chain $ \network ->
            [ (network.name, compact)
            | script <- nearScripts <> tokenScripts,
              Just compact <- [compactOf network script],
              addressRoute (addressKinds network) compact /= routeOf network compact
            ]
        | chain <- bothChains
        ]
        `shouldBe` []
    it "gives the sorted compact addresses of all those scripts routes that never fall, on both chains" $
      [ chain.name
      | chain <- bothChains,
        let kinds = withNetwork chain addressKinds
            compacts = [c | script <- nearScripts <> tokenScripts, Just c <- [compactAddress kinds script]],
        not (isSorted (map (addressRoute kinds) (sort compacts)))
      ]
        `shouldBe` []
    prop
      "gives the route of the table of the classes on Bitcoin and on Bitcoin Cash, to the compact address of any \
      \script"
      $ forAll anyScript
      $ \script ->
        counterexample (show (BS.unpack script)) $
          -- The route of the kernel and the one of the table, for the
          -- compact address that the script has on each chain
          let routes =
                concat
                  [ withNetwork chain $ \network ->
                      [ (addressRoute (addressKinds network) compact, routeOf network compact)
                      | Just compact <- [compactOf network script]
                      ]
                  | chain <- bothChains
                  ]
           in map fst routes === map snd routes
    prop "gives sorted compact addresses routes that never fall, on Bitcoin and on Bitcoin Cash" $
      forAll (vectorOf 50 (anyScript >>= withToken)) $ \scripts ->
        let rising kinds = isSorted (map (addressRoute kinds) (sort (concatMap (compactsOn kinds) scripts)))
            compactsOn kinds script = [compact | Just compact <- [compactAddress kinds script]]
         in rising (addressKinds btc) .&&. rising (addressKinds bch)

-- | Bitcoin and Bitcoin Cash, for a test of both chains.
bothChains :: [SomeNetwork]
bothChains = [someNetwork btc, someNetwork bch]

-- | The bytes of an array of records, as the kernel wrote them.
bytesOf :: (VS.Storable a) => VS.Vector a -> ByteString
bytesOf records = BS.pack (VS.toList (VS.unsafeCast records))

-- | The hash of the block before the block written by hand: any hash.
parent :: BlockHash
parent = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"

-- | An undo record: undo data, then its checksum for the block before.
-- The checksum is an input of the scan, which a test does not check.
withChecksum :: BlockHash -> ByteString -> ByteString
withChecksum previous undo = undo <> encode (undoChecksum previous undo)

-- | An input of 41 bytes that spends output 2 of the transaction whose id
-- starts with this byte, then 22 33 ... ff 00 and 16 zero bytes.
spendingInput :: Text -> Text
spendingInput first =
  first <> "2233445566778899aabbccddeeff00" <> T.replicate 32 "0" <> "02000000" <> "00" <> "ffffffff"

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

-- | A spent output of the undo data, 24 bytes: height 3, 50 coins, and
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

-- | Scripts as the undo data stores them, each of which the scan steps
-- over to the next spent output.
storedForms :: [(String, Text)]
storedForms =
  [ ("form 1, a script hash", "01" <> T.replicate 40 "a"),
    ("form 2, a public key of 33 bytes", "02" <> T.replicate 64 "a"),
    ("form 3, a public key of 33 bytes", "03" <> T.replicate 64 "a"),
    ("form 4, a public key of 65 bytes, with an x that is on the curve or not", "04" <> T.replicate 64 "0"),
    ("form 5, a public key of 65 bytes", "05" <> T.replicate 64 "a"),
    -- 22 bytes: form 22 + 6 = 28, 1c in hex
    ("a witness program of version 0 and 20 bytes, stored as it is", "1c" <> "0014" <> T.replicate 40 "a"),
    -- 1 byte: form 7
    ("the script OP_1, stored as it is", "07" <> "51"),
    -- No byte: form 6
    ("an empty script", "06"),
    -- 25 bytes: form 31, 1f in hex. The node never stores this script as
    -- it is, but a reader of the format must take it.
    ("a key hash script that is stored as it is", "1f" <> "76a914" <> T.replicate 40 "a" <> "88ac")
  ]

-- | Compact addresses with the route that each must have.
routeExamples :: [(String, SomeNetwork, CompactAddress, Word32)]
routeExamples =
  [ ("0 to the lowest key hash on Bitcoin", someNetwork btc, "00", 0),
    ( "the end of its range less a step of 77 to the highest key hash on Bitcoin, where key hashes have 30 %",
      someNetwork btc,
      fromString ("00" <> replicate 40 'f'),
      1288490111
    ),
    ("the start of its range, 30 % of 2^32, to the lowest script hash on Bitcoin", someNetwork btc, "01", 1288490188),
    ( "the start of the class of tag 04 below Taproot, 78 % of 2^32, to the pay-to-anchor script on Bitcoin",
      someNetwork btc,
      "0401024e73",
      3350074490
    ),
    ( "the same route to every address of the class below Taproot: version 0 of 40 bytes",
      someNetwork btc,
      fromString ("040028" <> replicate 80 'f'),
      3350074490
    ),
    ( "a route spread from 79 % of 2^32 by the first 3 bytes of its program to a Taproot address",
      someNetwork btc,
      fromString ("040120" <> replicate 64 'a'),
      3937053321
    ),
    ( "the start of the class above Taproot, 98 % of 2^32, to a witness program of version 2",
      someNetwork btc,
      fromString ("040220" <> replicate 64 'a'),
      4209067950
    ),
    ( "a route spread from 97 % of 2^32 to a script hash of 256 bits on Bitcoin Cash",
      someNetwork bch,
      fromString ("05" <> replicate 64 'a'),
      4252017617
    ),
    ( "a route spread over 80 % of 2^32 to a key hash on Bitcoin Cash",
      someNetwork bch,
      fromString ("00" <> replicate 40 'a'),
      2290649087
    ),
    ( "a route in the range of 0.4 % that a witness program of 20 bytes keeps on Bitcoin Cash",
      someNetwork bch,
      fromString ("02" <> replicate 40 'a'),
      4091672176
    )
  ]

-- | Whether numbers never fall.
isSorted :: [Word32] -> Bool
isSorted numbers = and (zipWith (<=) numbers (drop 1 numbers))

-- | The large blocks of the regtest node, with the three bytes that start
-- each of their counts that takes three: 302 outputs (@fd2e01@) and a
-- script of 301 bytes (@fd2d01@) in block 126, 280 inputs (@fd1801@) in
-- block 130, and 256 transactions (@fd0001@) in block 131.
largeCounts :: [(Int, [ByteString])]
largeCounts =
  [ (126, [BS.pack [0xfd, 0x2e, 0x01], BS.pack [0xfd, 0x2d, 0x01]]),
    (130, [BS.pack [0xfd, 0x18, 0x01]]),
    (131, [BS.pack [0xfd, 0x00, 0x01]])
  ]

-- | The places of the bytes of each of these counts in a block, after its
-- header, and of a byte on each side: where the first such bytes are.
countBytes :: [ByteString] -> Asked -> [Int]
countBytes counts one =
  [ at
  | count <- counts,
    let (ahead, from) = BS.breakSubstring count (BS.drop 80 one.blockBytes),
    not (BS.null from),
    let start = 80 + BS.length ahead,
    at <- [start - 1 .. start + 3]
  ]

-- | Every script one step away from a script of each kind that has an
-- address on Bitcoin or on Bitcoin Cash ('withAddress'): itself, each byte
-- changed in its low bit, its high bit or all bits, each byte taken off,
-- a byte of zeros or of ones put in at each place; and a witness program
-- of every size from 0 to 75 bytes after each byte that pushes a small
-- number or is beside one. What 'nearly' draws from at random.
nearScripts :: [ByteString]
nearScripts =
  concatMap near kinds
    <> [ BS.pack [version, fromIntegral size] <> BS.pack (take size (cycle [1 .. 255]))
       | version <- [0x00, 0x4f, 0x50, 0x51, 0x52, 0x60, 0x61],
         size <- [0 .. 75]
       ]
  where
    hash n = BS.pack (take n [0x11 ..])
    program version pushed = BS.pack [version, fromIntegral (BS.length pushed)] <> pushed
    kinds =
      [ BS.pack [0x76, 0xa9, 20] <> hash 20 <> BS.pack [0x88, 0xac],
        BS.pack [0xa9, 20] <> hash 20 <> BS.singleton 0x87,
        BS.pack [0xaa, 32] <> hash 32 <> BS.singleton 0x87,
        program 0x00 (hash 20),
        program 0x00 (hash 32),
        BS.pack [0x51, 0x02, 0x4e, 0x73]
      ]
        <> [program version (hash size) | version <- [0x51 .. 0x60], size <- [2, 32, 40]]
    near script =
      script
        : [changed at change script | at <- [0 .. BS.length script - 1], change <- [0x01, 0x80, 0xff]]
          <> [BS.take at script <> BS.drop (at + 1) script | at <- [0 .. BS.length script - 1]]
          <> [ BS.take at script <> BS.singleton byte <> BS.drop at script
             | at <- [0 .. BS.length script],
               byte <- [0x00, 0xff]
             ]

-- | The scripts of each kind of 'nearScripts' after each token prefix that
-- 'withToken' draws from: flags of an amount, of none, or of a wrong kind,
-- and an amount of 1, 0 or 252.
tokenScripts :: [ByteString]
tokenScripts =
  [ BS.singleton 0xef <> BS.replicate 32 0x22 <> BS.pack [flags, amount] <> script
  | script <- take 6 nearScripts',
    flags <- [0x10, 0x00, 0x80],
    amount <- [1, 0, 252]
  ]
  where
    nearScripts' =
      [ BS.pack [0x76, 0xa9, 20] <> BS.replicate 20 0x11 <> BS.pack [0x88, 0xac],
        BS.pack [0xa9, 20] <> BS.replicate 20 0x11 <> BS.singleton 0x87,
        BS.pack [0xaa, 32] <> BS.replicate 32 0x11 <> BS.singleton 0x87,
        BS.pack [0x00, 20] <> BS.replicate 20 0x11,
        BS.pack [0x51, 32] <> BS.replicate 32 0x11,
        BS.pack [0x6a, 1, 1]
      ]

-- | A script, or the same script after a token prefix of Bitcoin Cash: a
-- category and flags that say there is an amount, sometimes wrong.
withToken :: ByteString -> Gen ByteString
withToken script =
  frequency
    [ (3, pure script),
      ( 1,
        do
          category <- bytes 32
          flags <- elements [0x10, 0x10, 0x00, 0x80]
          amount <- elements [1, 0, 252]
          pure (BS.singleton 0xef <> category <> BS.pack [flags, amount] <> script)
      )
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
      (spending spentOutput)
        { parentHash = blockHash "00000000000000000000000000000000000000000000000000000000000000ab"
        },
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
    ( "a transaction whose two inputs spend 10,000,000,000,000,000,000 satoshis each, which do not sum in 64 \
      \bits, at the second output",
      -- 1 and nineteen zeros, compressed as 1 + (10^10 - 1) × 10 + 9 =
      -- 100,000,000,000, which is 81f3c2dacf00 as a VARINT
      (withUndo ("01" <> "02" <> huge <> huge))
        { blockBytes =
            block
              [ plainTx "00000000",
                txWith ("02" <> spendingInput "11" <> spendingInput "12") ("01" <> payment) "00000000"
              ],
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
    ( "a first transaction number of 4,294,967,294 for two transactions: the second would have the largest \
      \number of 32 bits, which is kept free",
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
    ( "a block with a byte after its last transaction",
      (spending spentOutput) {blockBytes = handBlock <> BS.singleton 0},
      ScanError TrailingBytes 224
    ),
    ( "a block that ends one byte before the end of its lock time",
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
  txs <- vectorOf count (arbitraryTx @'Btc)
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
    paying :: Tx 'Btc -> [StoredOutput] -> [StoredOutput]
    paying tx = \case
      first : rest ->
        StoredOutput
          first.height
          first.coinbase
          (first.amount + sum [output.value.get | output <- tx.outputs])
          first.script
          : rest
      [] -> []

-- | A spent output of the undo data of a block of this height, with a
-- script in any of its stored forms.
storedOutput :: Bool -> BlockHeight -> Gen StoredOutput
storedOutput fair height = do
  made <-
    if fair
      then choose (1, height)
      else frequency [(8, choose (1, height)), (1, pure 0), (1, choose (height + 1, height + 10))]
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
      (1, (.script) <$> (arbitraryTx @'Btc >>= elements . (.outputs))),
      (1, chooseInt (0, 50) >>= bytes),
      -- A first byte that starts a kind of script, then random bytes
      ( 1,
        BS.cons
          <$> elements [0x00, 0x51, 0x60, 0x76, 0xa9, 0xaa, 0xef]
          <*> (elements [1, 3, 21, 22, 24, 33, 34] >>= bytes)
      )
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
forEachFile_ ::
  ([BlockJob] -> Capacity) ->
  (Int -> [Either ScanError BlockRecords] -> [[Either ScanError BlockRecords]] -> IO ()) ->
  IO ()
forEachFile_ capacity check = () <$ forEachFile capacity check

-- | Runs a check on each regtest file: its number, the records of each
-- block of the main chain in it as the scan of the block alone gives
-- them, in the order of the file, and the blocks of each batch of the
-- scan of the whole file with arrays of the capacity for its jobs.
forEachFile ::
  ([BlockJob] -> Capacity) ->
  (Int -> [Either ScanError BlockRecords] -> [[Either ScanError BlockRecords]] -> IO a) ->
  IO [a]
forEachFile capacity check = do
  (chain, files) <- loadPlan
  asked <- map snd <$> loadAsked
  forM files $ \file -> do
    blockBytes <- loadUnmaskedBlockFile file.file
    undoBytes <- loadUnmaskedUndoFile file.file
    let jobs = fileJobs (firstTxNumbers chain) file
    batches <-
      withScanArrays (capacity jobs) $ \arrays ->
        withRecordScans
          (addressKinds btcRegTest)
          arrays
          blockBytes
          undoBytes
          jobs
          (mapM (traverse copyRecords) . batchBlocks)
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

-- | The compact address of the script hash bb...bb.
bbAddress :: CompactAddress
bbAddress = fromString ("01" <> replicate 40 'b')

-- | What a scan is asked for these bytes alone, said to hold this count
-- of transactions, at height 5 after 'parent'. A block of 2 to 10
-- transactions has undo data in which each transaction but the first
-- spends one 'spentOutput' of 50 coins, as a 'plainTx' does; other
-- blocks have no undo record. The root of the header is the one of the
-- transactions that haskoin-core reads in the bytes, or zeros when it
-- reads none.
alone :: Int -> ByteString -> Asked
alone txCount given =
  Asked
    { expectedTxs = txCount,
      blockHeight = 5,
      firstNumber = 10,
      parentHash = parent,
      headerRoot = either (const zeros) id (decodeBlock given >>= \made -> buildMerkleRoot (map txHash made.txs)),
      blockBytes = given,
      undoRecord =
        if txCount >= 2 && txCount <= 10
          then
            Just
              ( withChecksum
                  parent
                  (hex (T.pack (printf2 (txCount - 1)) <> T.replicate (txCount - 1) ("01" <> spentOutput)))
              )
          else Nothing
    }
  where
    zeros = fromString (replicate 64 '0')
    decodeBlock = decode @(Block 'Btc)

-- | What a scan is asked for a block of these transactions at height 5,
-- with undo data in which each input of each transaction but the first
-- spends an output of height 1 to the key hash aa...aa, the first input
-- with what the transaction pays.
fairly :: [Tx 'Btc] -> Asked
fairly txs = (alone (length txs) made) {undoRecord = Just (withChecksum parent (undoData spent))}
  where
    made = BS.replicate 80 0 <> encode (VarInt (fromIntegral (length txs))) <> foldMap encode txs
    spent =
      [ [ StoredOutput 1 False (if first then sum [out.value.get | out <- tx.outputs] else 0) (KeyHashForm aa)
        | first <- take (length tx.inputs) (True : repeat False)
        ]
      | tx <- drop 1 txs
      ]
    aa = BS.replicate 20 0xaa

-- | The refusal of a block of this count of transactions that was cut at
-- this size. When what is left cannot hold that many transactions of 60
-- bytes, the smallest there is, the count is refused before any read.
-- Else the block ends inside a field, which starts in what is left.
isCut :: Int -> Int -> Either ScanError BlockRecords -> Bool
isCut txCount size (Left refusal)
  | size < 60 * txCount = refusal == ScanError WrongTxCount 0
  | otherwise = refusal.refusal == Truncated && refusal.offset <= size
isCut _ _ _ = False

-- | Bytes that are not a block, each with the count of transactions that
-- is asked, and the refusal that the kernel must give.
blockRefusals :: [(String, Int, ByteString, ScanError)]
blockRefusals =
  [ ( "a block that ends one byte before the end of its lock time",
      1,
      BS.dropEnd 1 (block [plainTx "00000000"]),
      ScanError Truncated 137
    ),
    ( "a block that ends inside its header",
      1,
      BS.take 70 (block [plainTx "00000000"]),
      ScanError Truncated 0
    ),
    ( "a count of inputs of 1 written in 3 bytes, which is not its shortest form",
      1,
      block [txWith ("fd0100" <> ByHand.input) ("01" <> ByHand.output) "00000000"],
      ScanError BadCompactSize 85
    ),
    ( "a script of 33,554,433 bytes, one more than the largest size of Bitcoin Core",
      1,
      block
        [ txWith
            ("01" <> T.replicate 64 "0" <> "ffffffff" <> "fe01000002" <> "ffffffff")
            ("01" <> ByHand.output)
            "00000000"
        ],
      ScanError BadCompactSize 122
    ),
    ( "a script of 33,554,432 bytes, the largest size of Bitcoin Core, in a block that has not that many bytes",
      1,
      block
        [ txWith
            ("01" <> T.replicate 64 "0" <> "ffffffff" <> "fe00000002" <> "ffffffff")
            ("01" <> ByHand.output)
            "00000000"
        ],
      -- The script would start after the 5 bytes of its size
      ScanError Truncated 127
    ),
    ( "a script of 300 bytes whose size is written in 5 bytes",
      1,
      block
        [ txWith
            ("01" <> T.replicate 64 "0" <> "ffffffff" <> "fe2c010000" <> T.replicate 600 "0" <> "ffffffff")
            ("01" <> ByHand.output)
            "00000000"
        ],
      ScanError BadCompactSize 122
    ),
    ( "a script of 1 byte whose size is written in 9 bytes",
      1,
      block
        [ txWith
            ("01" <> T.replicate 64 "0" <> "ffffffff" <> "ff0100000000000000" <> "51" <> "ffffffff")
            ("01" <> ByHand.output)
            "00000000"
        ],
      ScanError BadCompactSize 122
    ),
    ( "a count of transactions of 1 written in 3 bytes",
      1,
      hex (T.replicate 160 "0" <> "fd0100" <> plainTx "00000000"),
      ScanError BadCompactSize 80
    ),
    ( "a count of witness items of 1 written in 3 bytes",
      1,
      block [witnessTx "01" "fd010001aa"],
      ScanError BadCompactSize 139
    ),
    ( "a block of one transaction when two are expected",
      2,
      block [plainTx "00000000"] <> BS.replicate 60 0,
      ScanError WrongTxCount 80
    ),
    ( "a block whose count of transactions is 0",
      1,
      block [] <> BS.replicate 60 0,
      ScanError WrongTxCount 80
    ),
    ( "a transaction with no input and flags of 0, which Bitcoin Core reads as a transaction with no input and \
      \no output",
      1,
      -- 60 bytes follow, so that the count of 1 is possible
      block ["01000000" <> "00" <> "00" <> "00000000"] <> BS.replicate 50 0,
      ScanError NoInput 81
    ),
    ( "a transaction with the witness flag and no input after it, which Bitcoin Core refuses for its witness",
      1,
      -- 60 bytes follow the count, so that the count of 1 is possible
      block ["01000000" <> "00" <> "01" <> "00" <> "01" <> ByHand.output <> "00000000"] <> BS.replicate 39 0,
      ScanError NoInput 81
    ),
    ( "a transaction with no output",
      1,
      block [txWith ("01" <> ByHand.input) "00" "00000000"] <> BS.replicate 9 0,
      ScanError NoOutput 81
    ),
    ( "a transaction with the witness flag and an empty witness: \"Superfluous witness record\" in Bitcoin Core",
      1,
      -- The witness follows the marker, the flags and the 52 bytes of
      -- the input and the output: 81 + 4 + 2 + 52
      block [witnessTx "01" "00"],
      ScanError NoWitness 139
    ),
    ( "a transaction with flags of 2: \"Unknown transaction optional data\" in Bitcoin Core",
      1,
      block [witnessTx "02" ""],
      ScanError UnknownFlags 86
    ),
    ( "a transaction with flags of 3 and a witness, for the flag that is not known",
      1,
      block [witnessTx "03" "0101aa"],
      ScanError UnknownFlags 86
    ),
    ( "a byte after the last transaction",
      1,
      block [plainTx "00000000"] <> BS.singleton 0,
      ScanError TrailingBytes 141
    ),
    ( "a block with the same transaction twice, whose merkle tree has two equal ids side by side",
      2,
      block [plainTx "00000000", plainTx "00000000"],
      -- 81 + 60 + 60
      ScanError Mutated 201
    ),
    ( "a block of four transactions whose last two pairs are equal: two equal nodes side by side above the ids",
      4,
      block [plainTx "00000000", plainTx "01000000", plainTx "00000000", plainTx "01000000"],
      -- 81 + 4 × 60
      ScanError Mutated 321
    ),
    ( "amounts that sum to more than 64 bits hold, at the output that passes them",
      1,
      -- The second output follows the 9 bytes of the first: 128 + 9
      block [txWith ("01" <> ByHand.input) ("02" <> "ffffffffffffffff00" <> "010000000000000000") "00000000"],
      ScanError AmountOverflow 137
    )
  ]

-- | A transaction of haskoin-core from its inputs, its outputs and its
-- witness. The lock time tells two transactions of a block apart.
txOf :: Int -> [TxIn] -> [TxOut] -> [[ByteString]] -> Tx 'Btc
txOf lockTime inputs outputs witness =
  Tx {version = 2, inputs, outputs, witness, locktime = LockTime (fromIntegral lockTime)}

-- | An input with a script of this size.
inputOf :: Int -> TxIn
inputOf size =
  TxIn
    { outpoint = OutPoint "12d9670a57d494ef1c68731357868862b4ed5871b71942e5b607d8e62e2412eb" 7,
      script = BS.replicate size 0x51,
      sequence = Sequence 0xfffffffe
    }

-- | An output of 1,000 satoshis with a script of this size.
outputOf :: Int -> TxOut
outputOf size = TxOut {value = Satoshi 1000, script = BS.replicate size 0x51}

-- | The shapes that the generators of haskoin-core do not make: counts
-- and sizes that take 3 and 5 bytes.
shapes :: [(String, [Tx 'Btc])]
shapes =
  [ ("a transaction of 300 inputs, whose count takes 3 bytes", [txOf 0 (replicate 300 (inputOf 0)) [outputOf 0] []]),
    ( "a transaction of 70,000 outputs, whose count takes 5 bytes",
      [txOf 0 [inputOf 0] (replicate 70000 (outputOf 0)) []]
    ),
    ("scripts of 252, 253, 65,535 and 65,536 bytes", [txOf 0 (map inputOf sizes) (map outputOf sizes) []]),
    ( "witness items of 252, 253, 65,535 and 65,536 bytes",
      [txOf 0 [inputOf 0] [outputOf 0] [[BS.replicate size 1 | size <- sizes]]]
    ),
    ( "a witness of 300 items on one input and of 70,000 empty items on another",
      [txOf 0 [inputOf 0, inputOf 1] [outputOf 0] [replicate 300 (BS.singleton 1), replicate 70000 BS.empty]]
    ),
    ( "a transaction whose first input has no witness and whose last has one",
      [txOf 0 [inputOf 0, inputOf 1, inputOf 2] [outputOf 0] [[], [], [BS.pack [1, 2]]]]
    ),
    ( "a block of 300 transactions, whose count takes 3 bytes",
      [txOf lockTime [inputOf 0] [outputOf 0] [] | lockTime <- [1 .. 300]]
    ),
    ( "a block of 65,536 transactions, whose count takes 5 bytes",
      [txOf lockTime [inputOf 0] [outputOf 0] [] | lockTime <- [1 .. 65536]]
    ),
    ( "a block of 7 transactions, some with a witness, whose merkle tree has an odd count of nodes at two levels",
      [txOf lockTime [inputOf 0] [outputOf 0] [[BS.singleton 1 | odd lockTime]] | lockTime <- [1 .. 7]]
    )
  ]
  where
    sizes = [252, 253, 65535, 65536]

-- | The room of the largest block of these jobs: the least that arrays
-- must have to scan them.
largestBlock :: [BlockJob] -> Capacity
largestBlock jobs = roomFor (maximum (0 : [job.block.size | job <- jobs]))
