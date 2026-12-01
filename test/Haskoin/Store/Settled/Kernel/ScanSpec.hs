{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The scanner kernel in C: against what the regtest node says of its
-- blocks, against the reference in Haskell on generated and on damaged
-- blocks, and on small blocks written out here byte by byte. Also the mask
-- of the files against the plain Haskell function.
module Haskoin.Store.Settled.Kernel.ScanSpec (spec) where

import Control.Monad (forM_)
import Data.Bits (xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word8)
import Foreign.Marshal.Array (peekArray, withArrayLen)
import Haskoin.Block.Common (Block (..))
import Haskoin.Store.Settled.Hex (hex, key)
import Haskoin.Store.Settled.Kernel.Scan
import Haskoin.Validation.NodeFiles (noXorKey, xorKey)
import Haskoin.Validation.NodeFiles qualified as BlockFiles
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.RegtestReads (loadKey)
import Haskoin.Store.Settled.Scan.ByHand
import Haskoin.Store.Settled.Scan.NodeCases
import Haskoin.Store.Settled.Scan.Record
import Haskoin.Store.Settled.Scan.Reference qualified as Reference
import Haskoin.Network.Common (VarInt (..))
import Haskoin.Network.Constants (btc)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..))
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHeader)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (Gen, NonNegative (..), Positive (..), Property, choose, forAll, property, vectorOf, (.&&.), (===))

spec :: Spec
spec = do
  describe "scanBlock" $ do
    againstTheNode (\txCount -> either (const Nothing) Just . scanBlock txCount)

    describe "on a block of one transaction of 60 bytes, written out byte by byte" $ do
      it "gives the place, the sizes, the counts and the id of the transaction" $
        scanBlock 1 (block [plainTx "00000000"])
          `shouldBe` Right
            BlockScan
              { -- The id is the double SHA-256 of the 60 bytes, from
                -- Python's hashlib, shown reversed
                txs = VS.fromList [TxRecord "12d9670a57d494ef1c68731357868862b4ed5871b71942e5b607d8e62e2412eb" 81 60 60 1 1],
                -- With one transaction, the root is its id
                merkleRoot = "eb12242ee6d807b6e54219b77158edb4628886571373681cef94d4570a67d912",
                amount = 5000000000,
                -- 80 + 1 + 60
                baseSize = 141,
                inputCount = 1,
                outputCount = 1
              }
      it "gives the same transaction with a witness the same id, and 5 bytes more: the marker, the flags and 3 bytes of witness" $
        fmap (VS.toList . (.txs)) (scanBlock 1 (block [witnessTx "01" "0101aa"]))
          `shouldBe` Right [TxRecord "12d9670a57d494ef1c68731357868862b4ed5871b71942e5b607d8e62e2412eb" 81 65 60 1 1]
      it "hashes the two ids of a block of two transactions into its merkle root" $
        fmap (.merkleRoot) (scanBlock 2 (block [plainTx "00000000", plainTx "01000000"]))
          `shouldBe` Right "b7b445ff849ddd4cd97891261e2bfd1e2e1cf971baf5362c27b2ed499594ddff"
      it "hashes the third id of a block of three transactions with itself in the merkle root" $
        fmap (.merkleRoot) (scanBlock 3 (block [plainTx "00000000", plainTx "01000000", plainTx "02000000"]))
          `shouldBe` Right "0840d61bfcf084a14221d9c8b98012c9a2faac816dceb4eda68203b97251c098"
      it "sums amounts up to the largest number of 64 bits" $
        -- ffffffffffffffff is 18,446,744,073,709,551,615
        fmap (.amount) (scanBlock 1 (block [txWith ("01" <> input) ("02" <> "ffffffffffffffff00" <> "000000000000000000") "00000000"]))
          `shouldBe` Right 18446744073709551615

    describe "refuses, with the place of what is wrong" $ do
      -- In a block of one plain transaction, the transaction is at offset
      -- 81: its version at 81, the count of inputs at 85, the outpoint at
      -- 86, the size of the input script at 122, the sequence at 123, the
      -- count of outputs at 127, the amount at 128, the size of the output
      -- script at 136 and the lock time at 137. The block ends at 141.
      forM_ refusals $ \(what, txCount, bytes, refusal) ->
        it what $ scanBlock txCount bytes `shouldBe` Left refusal
      it "a count of transactions that no block of this size can have, before any read" $
        -- 141 bytes cannot hold three transactions of 60 bytes, the
        -- smallest that a transaction can be
        scanBlock 3 (block [plainTx "00000000"]) `shouldBe` Left (ScanError WrongTxCount 0)
      it "a count of no transaction, before any read" $
        scanBlock 0 (block [plainTx "00000000"]) `shouldBe` Left (ScanError WrongTxCount 0)
      it "a negative count of transactions, before any read" $
        scanBlock (-1) (block [plainTx "00000000"]) `shouldBe` Left (ScanError WrongTxCount 0)
      it "the largest count there is, before any read and with no memory for its records" $
        scanBlock maxBound (block [plainTx "00000000"]) `shouldBe` Left (ScanError WrongTxCount 0)

    describe "against the reference" $ do
      it "refuses each block that the tests above refuse, as the reference does" $
        [what | (what, txCount, bytes, _) <- refusals, not (isLeft (Reference.scanBlock txCount bytes))] `shouldBe` []
      modifyMaxSuccess (const 300) $
        prop "gives generated blocks the scan of the reference" $
          forAll generatedBlock $ \generated ->
            let bytes = encode generated
                count = length generated.txs
                scanned = scanBlock count bytes
             in (scanned `agreesWith` Reference.scanBlock count bytes) .&&. property (not (isLeft scanned))
      forM_ shapes $ \(what, txs) ->
        it ("gives the scan of the reference to " <> what) $
          let bytes = blockOf txs
              scanned = scanBlock (length txs) bytes
           in (scanned `agreesWith` Reference.scanBlock (length txs) bytes) .&&. property (not (isLeft scanned))

    describe "on damaged blocks" $ do
      it "refuses blocks 121, 124 and 207 cut at any byte: as cut, or for their count when what is left cannot hold their transactions" $
        forM_ [121, 124, 207] $ \height -> do
          (txCount, bytes) <- loadBlockAt height
          [ cut
            | cut <- [0 .. BS.length bytes - 1],
              not (isCut txCount cut (scanBlock txCount (BS.take cut bytes)))
            ]
            `shouldBe` []
      it "gives blocks 121, 124 and 207 with any one byte changed the answer of the reference: a refusal, or the same scan" $
        forM_ [121, 124, 207] $ \height -> do
          (txCount, bytes) <- loadBlockAt height
          [ (at, change)
            | at <- [0 .. BS.length bytes - 1],
              change <- [0x01, 0x80, 0xff],
              let damaged = changed at change bytes,
              plain (scanBlock txCount damaged) /= plain (Reference.scanBlock txCount damaged)
            ]
            `shouldBe` []
      -- The large blocks: any one byte and any change, drawn at random
      forM_ [126, 130, 131] $ \height -> beforeAll (loadBlockAt height) $ do
        modifyMaxSuccess (const 300) $
          it ("gives block " <> show height <> " with one byte changed the answer of the reference") $ \(txCount, bytes) ->
            forAll ((,) <$> choose (0, BS.length bytes - 1) <*> choose (1, 255)) $ \(at, change) ->
              let damaged = changed at change bytes
               in scanBlock txCount damaged `agreesWith` Reference.scanBlock txCount damaged
        modifyMaxSuccess (const 300) $
          it ("refuses block " <> show height <> " cut at a byte: as cut, or for its count") $ \(txCount, bytes) ->
            forAll (choose (0, BS.length bytes - 1)) $ \cut ->
              isCut txCount cut (scanBlock txCount (BS.take cut bytes))
      modifyMaxSuccess (const 1000) $
        prop "gives any bytes the answer of the reference" $ \bytes (Positive txCount) ->
          let garbage = BS.pack bytes
           in scanBlock txCount garbage `agreesWith` Reference.scanBlock txCount garbage
      modifyMaxSuccess (const 1000) $
        prop "gives a header and a count followed by any bytes the answer of the reference" $ \bytes ->
          let garbage = block [T.pack (concatMap (printf2 . fromIntegral) (bytes :: [Word8]))]
           in scanBlock 1 garbage `agreesWith` Reference.scanBlock 1 garbage

  describe "scanBlocks" $ do
    it "gives the 132 blocks of blk00000.dat, which are not in height order, the scans of each block alone" $ do
      (bytes, places, alone) <- fileAndPlaces 0
      length places `shouldBe` 132
      scanBlocks bytes places `shouldBe` alone
    it "gives the 13 blocks of blk00004.dat, which ends with bytes that are no block, the scans of each block alone" $ do
      (bytes, places, alone) <- fileAndPlaces 4
      length places `shouldBe` 13
      scanBlocks bytes places `shouldBe` alone
    it "gives the results in the order of the places, whatever their order in the file" $ do
      (bytes, places, alone) <- fileAndPlaces 3
      let backwards = reverse (sortOn ((.offset) . fst) (zip places alone))
      scanBlocks bytes (map fst backwards) `shouldBe` map snd backwards
    it "scans the same block twice when it is asked twice" $ do
      (bytes, places, alone) <- fileAndPlaces 1
      scanBlocks bytes (places <> places) `shouldBe` alone <> alone
    it "refuses the one block whose place is one byte short, and scans the others" $ do
      (bytes, places, alone) <- fileAndPlaces 2
      -- The first block of blk00002.dat is block 130: 50,812 bytes at
      -- offset 8. One byte short, it is cut inside the lock time of its
      -- last transaction, which starts 4 bytes before its end.
      take 1 places `shouldBe` [BlockPlace 8 50812 2]
      scanBlocks bytes (BlockPlace 8 50811 2 : drop 1 places) `shouldBe` Left (ScanError Truncated 50808) : drop 1 alone
    it "refuses a block that passes the end of the bytes" $
      scanBlocks (block [plainTx "00000000"]) [BlockPlace 1 141 1] `shouldBe` [Left (ScanError OutsideBuffer 0)]
    it "refuses a block that starts after the end of the bytes" $
      scanBlocks (block [plainTx "00000000"]) [BlockPlace 142 0 1] `shouldBe` [Left (ScanError OutsideBuffer 0)]
    it "refuses a block at a negative offset" $
      scanBlocks (block [plainTx "00000000"]) [BlockPlace (-1) 141 1] `shouldBe` [Left (ScanError OutsideBuffer 0)]
    it "refuses a block of no bytes, which cannot hold a transaction" $
      scanBlocks "" [BlockPlace 0 0 1] `shouldBe` [Left (ScanError WrongTxCount 0)]
    it "scans nothing when it is given no place" $
      scanBlocks (block [plainTx "00000000"]) [] `shouldBe` []

  describe "withBlockScans" $
    it "gives the 132 blocks of blk00000.dat the scans of each block alone, as scanBlocks does" $ do
      (bytes, places, alone) <- fileAndPlaces 0
      withBlockScans bytes places (`shouldBe` alone)

  describe "unmask" $ do
    it "masks byte N of a file with byte N modulo 8 of the key" $
      -- Bytes 6, 7 and 8 of the file take bytes 6, 7 and 0 of the key
      unmask (key "0102030405060708") 6 (hex "000000") `shouldBe` hex "070801"
    it "masks 20 bytes from offset 3 with the key from its byte 3, two and a half times" $
      unmask (key "0102030405060708") 3 (BS.replicate 20 0)
        `shouldBe` hex "0405060708010203040506070801020304050607"
    it "gives the bytes of the file back when it is done twice" $
      unmask (key "0102030405060708") 3 (unmask (key "0102030405060708") 3 (hex "cafe00babecafe00babe"))
        `shouldBe` hex "cafe00babecafe00babe"
    it "changes nothing with the key of a node that has no xor.dat" $
      unmask noXorKey 5 (hex "0011223344556677889900") `shouldBe` hex "0011223344556677889900"
    it "unmasks no byte" $
      unmask (key "0102030405060708") 5 "" `shouldBe` ""
    it "agrees with the plain Haskell function at each offset from 0 to 16 and each length from 0 to 24" $
      [ (offset, size)
      | offset <- [0 .. 16],
        size <- [0 .. 24],
        let bytes = BS.pack (take size [7, 20 ..]),
        unmask (key "856c628b99cedb2e") offset bytes /= BlockFiles.unmask (key "856c628b99cedb2e") offset bytes
      ]
        `shouldBe` []
    it "agrees with the plain Haskell function with the key of zeros, at each length from 0 to 24" $
      [size | size <- [0 .. 24], let bytes = BS.pack (take size [7, 20 ..]), unmask noXorKey 3 bytes /= BlockFiles.unmask noXorKey 3 bytes]
        `shouldBe` []
    prop "agrees with the plain Haskell function for any key, offset and bytes" $ \keyBytes (NonNegative offset) bytes ->
      let anyKey = either error id (xorKey (BS.pack (take 8 (keyBytes <> repeat 0))))
       in unmask anyKey offset (BS.pack bytes) === BlockFiles.unmask anyKey offset (BS.pack bytes)
    it "unmasks the 49,358 bytes of blk00001.dat as the plain Haskell function does" $ do
      masked <- loadBlockFile 1
      regtestKey <- loadKey
      unmask regtestKey 0 masked `shouldBe` BlockFiles.unmask regtestKey 0 masked

  describe "unmaskInPlace" $
    it "unmasks the bytes of a buffer where they are" $ do
      -- Bytes 9 to 13 of the file take bytes 1 to 5 of the key
      unmasked <- withArrayLen [0x10, 0x20, 0x30, 0x40, 0x50] $ \size buffer ->
        unmaskInPlace (key "0102030405060708") 9 buffer size >> peekArray size buffer
      unmasked `shouldBe` [0x12, 0x23, 0x34, 0x45, 0x56]

-- | Both scanners refuse, or both give the same scan.
agreesWith :: Either ScanError BlockScan -> Either String BlockScan -> Property
agreesWith kernel reference = plain kernel === plain reference

-- | The scan, without the reason of a refusal: the two scanners give
-- their reasons in different words.
plain :: Either e BlockScan -> Maybe BlockScan
plain = either (const Nothing) Just

-- | The refusal of a block of this count of transactions that was cut at
-- this size. When what is left cannot hold that many transactions of 60
-- bytes, the smallest there is, the count is refused before any read.
-- Else the block ends inside a field, which starts in what is left.
isCut :: Int -> Int -> Either ScanError BlockScan -> Bool
isCut txCount size (Left refusal)
  | size < 60 * txCount = refusal == ScanError WrongTxCount 0
  | otherwise = refusal.refusal == Truncated && refusal.offset <= size
isCut _ _ _ = False

-- | The bytes with the byte at this place combined by exclusive or with a
-- change.
changed :: Int -> Word8 -> ByteString -> ByteString
changed at change bytes = BS.take at bytes <> BS.singleton (BS.index bytes at `xor` change) <> BS.drop (at + 1) bytes

-- | A regtest block file, unmasked, the place of each of its blocks with
-- the count of transactions that the node gives, and the scan of each
-- block from its bytes alone.
fileAndPlaces :: Int -> IO (ByteString, [BlockPlace], [Either ScanError BlockScan])
fileAndPlaces number = do
  bytes <- loadUnmaskedBlockFile number
  files <- loadFiles
  described <- loadChainAndStale
  blocks <- loadBlocks
  let txCounts = Map.fromList [(node.hash, node.txCount) | node <- described]
      placed = (files.blockFiles !! number).blocks
  pure
    ( bytes,
      [BlockPlace b.offset b.size (txCounts Map.! b.hash) | b <- placed],
      [scanBlock (txCounts Map.! b.hash) (blocks Map.! b.hash) | b <- placed]
    )

-- | Bytes that are not a block, each with the count of transactions that
-- is asked, and the refusal that the kernel must give.
refusals :: [(String, Int, ByteString, ScanError)]
refusals =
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
      block [txWith ("fd0100" <> input) ("01" <> output) "00000000"],
      ScanError BadCompactSize 85
    ),
    ( "a script of 33,554,433 bytes, one more than the largest size of Bitcoin Core",
      1,
      block [txWith ("01" <> T.replicate 64 "0" <> "ffffffff" <> "fe01000002" <> "ffffffff") ("01" <> output) "00000000"],
      ScanError BadCompactSize 122
    ),
    ( "a script of 33,554,432 bytes, the largest size of Bitcoin Core, in a block that has not that many bytes",
      1,
      block [txWith ("01" <> T.replicate 64 "0" <> "ffffffff" <> "fe00000002" <> "ffffffff") ("01" <> output) "00000000"],
      -- The script would start after the 5 bytes of its size
      ScanError Truncated 127
    ),
    ( "a script of 300 bytes whose size is written in 5 bytes",
      1,
      block [txWith ("01" <> T.replicate 64 "0" <> "ffffffff" <> "fe2c010000" <> T.replicate 600 "0" <> "ffffffff") ("01" <> output) "00000000"],
      ScanError BadCompactSize 122
    ),
    ( "a script of 1 byte whose size is written in 9 bytes",
      1,
      block [txWith ("01" <> T.replicate 64 "0" <> "ffffffff" <> "ff0100000000000000" <> "51" <> "ffffffff") ("01" <> output) "00000000"],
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
    ( "a transaction with no input and flags of 0, which Bitcoin Core reads as a transaction with no input and no output",
      1,
      -- 60 bytes follow, so that the count of 1 is possible
      block ["01000000" <> "00" <> "00" <> "00000000"] <> BS.replicate 50 0,
      ScanError NoInput 81
    ),
    ( "a transaction with the witness flag and no input after it, which Bitcoin Core refuses for its witness",
      1,
      -- 60 bytes follow the count, so that the count of 1 is possible
      block ["01000000" <> "00" <> "01" <> "00" <> "01" <> output <> "00000000"] <> BS.replicate 39 0,
      ScanError NoInput 81
    ),
    ( "a transaction with no output",
      1,
      block [txWith ("01" <> input) "00" "00000000"] <> BS.replicate 9 0,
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
      block [txWith ("01" <> input) ("02" <> "ffffffffffffffff00" <> "010000000000000000") "00000000"],
      ScanError AmountOverflow 137
    )
  ]

-- | A block of 1 to 10 transactions of the generators of haskoin-core,
-- with and without a witness. Its header is random: a scan does not read
-- it.
generatedBlock :: Gen Block
generatedBlock = Block <$> arbitraryBlockHeader <*> listOf1' (arbitraryTx btc)
  where
    listOf1' gen = choose (1, 10) >>= (`vectorOf` gen)

-- | The bytes of a block of these transactions, after a header of 80
-- zero bytes.
blockOf :: [Tx] -> ByteString
blockOf txs = BS.replicate 80 0 <> encode (VarInt (fromIntegral (length txs))) <> foldMap encode txs

-- | A transaction of haskoin-core from its inputs, its outputs and its
-- witness. The lock time tells two transactions of a block apart.
txOf :: Int -> [TxIn] -> [TxOut] -> [[ByteString]] -> Tx
txOf lockTime inputs outputs witness = Tx {version = 2, inputs, outputs, witness, locktime = fromIntegral lockTime}

-- | An input with a script of this size.
inputOf :: Int -> TxIn
inputOf size = TxIn {outpoint = OutPoint "12d9670a57d494ef1c68731357868862b4ed5871b71942e5b607d8e62e2412eb" 7, script = BS.replicate size 0x51, sequence = 0xfffffffe}

-- | An output of 1,000 satoshis with a script of this size.
outputOf :: Int -> TxOut
outputOf size = TxOut {value = 1000, script = BS.replicate size 0x51}

-- | The shapes that the generators of haskoin-core do not make: counts
-- and sizes that take 3 and 5 bytes.
shapes :: [(String, [Tx])]
shapes =
  [ ("a transaction of 300 inputs, whose count takes 3 bytes", [txOf 0 (replicate 300 (inputOf 0)) [outputOf 0] []]),
    ("a transaction of 70,000 outputs, whose count takes 5 bytes", [txOf 0 [inputOf 0] (replicate 70000 (outputOf 0)) []]),
    ("scripts of 252, 253, 65,535 and 65,536 bytes", [txOf 0 (map inputOf sizes) (map outputOf sizes) []]),
    ("witness items of 252, 253, 65,535 and 65,536 bytes", [txOf 0 [inputOf 0] [outputOf 0] [[BS.replicate size 1 | size <- sizes]]]),
    ("a witness of 300 items on one input and of 70,000 empty items on another", [txOf 0 [inputOf 0, inputOf 1] [outputOf 0] [replicate 300 (BS.singleton 1), replicate 70000 BS.empty]]),
    ("a transaction whose first input has no witness and whose last has one", [txOf 0 [inputOf 0, inputOf 1, inputOf 2] [outputOf 0] [[], [], [BS.pack [1, 2]]]]),
    ("a block of 300 transactions, whose count takes 3 bytes", [txOf lockTime [inputOf 0] [outputOf 0] [] | lockTime <- [1 .. 300]]),
    ("a block of 65,536 transactions, whose count takes 5 bytes", [txOf lockTime [inputOf 0] [outputOf 0] [] | lockTime <- [1 .. 65536]]),
    ("a block of 7 transactions, some with a witness, whose merkle tree has an odd count of nodes at two levels", [txOf lockTime [inputOf 0] [outputOf 0] [[BS.singleton 1 | odd lockTime]] | lockTime <- [1 .. 7]])
  ]
  where
    sizes = [252, 253, 65535, 65536]
