{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What a scan with records of the blocks of the regtest node must give,
-- whoever scans: the reference in Haskell and the kernel in C each run
-- these cases, so that neither stands on the other.
--
-- Every expected value is the node's own, from @chain.json@ and
-- @stale.json@, or is written out here from those files. The address key
-- of a script is the start of its SHA-256 by crypton, which is not the
-- hash of the kernel, and the node says which scripts have an address.
-- @test\/data\/regtest\/README.md@ says where each case is.
module Haskoin.Store.Settled.Scan.RecordCases
  ( Asked (..),
    RecordScanner,
    recordsAgainstTheNode,
    loadAsked,
    askedAt,
    referenceRecords,
    kernelRecords,
    keyOf,
    restOf,
  )
where

import Control.Monad (forM_)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (ShortByteString, toShort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Crypto.Hash (Hash256, sha256)
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), ScanError)
import Haskoin.Store.Settled.Kernel.ScanRecords (BlockJob (..), UndoPlace (..), addressKinds, scanBlockRecords)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey)
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Store.Settled.Scan.Reference (scanRecords)
import Haskoin.Network.Data (Network)
import Test.Hspec

-- | What a scan with records is asked: a block, its undo record, and what
-- the map of the chain says of the block.
data Asked = Asked
  { -- | the count of transactions that the block must have
    expectedTxs :: Int,
    blockHeight :: BlockHeight,
    -- | the number of the first transaction of the block
    firstNumber :: Int,
    -- | the hash of the block before
    parentHash :: BlockHash,
    -- | the merkle root of the header of the block
    headerRoot :: Hash256,
    -- | the bytes of the block
    blockBytes :: ByteString,
    -- | the undo data and its checksum, for a block that has an undo
    -- record
    undoRecord :: Maybe ByteString
  }
  deriving (Show)

-- | A scan with records on the regtest network, or 'Nothing' when the
-- scanner refuses the block.
type RecordScanner = Asked -> Maybe BlockRecords

-- | The scan of the reference in Haskell, on a network.
referenceRecords :: Network -> Asked -> Either String BlockRecords
referenceRecords network asked =
  scanRecords network asked.expectedTxs asked.blockHeight asked.firstNumber asked.parentHash asked.headerRoot asked.blockBytes asked.undoRecord

-- | The scan of the kernel in C, on a network: of the block and of the
-- undo record alone, each from its first byte. The undo data is the
-- record without the 32 bytes of its checksum.
kernelRecords :: Network -> Asked -> Either ScanError BlockRecords
kernelRecords network asked =
  scanBlockRecords (addressKinds network) job asked.blockBytes (fromMaybe BS.empty asked.undoRecord)
  where
    job =
      BlockJob
        { block = BlockPlace 0 (BS.length asked.blockBytes) asked.expectedTxs,
          undo = (\record -> UndoPlace 0 (BS.length record - 32)) <$> asked.undoRecord,
          height = asked.blockHeight,
          firstTx = asked.firstNumber,
          previous = asked.parentHash,
          merkleRoot = asked.headerRoot
        }

-- | The cases of the regtest data, for one scanner.
recordsAgainstTheNode :: RecordScanner -> Spec
recordsAgainstTheNode scan = do
  describe "on each of the 247 blocks of the regtest node that are, or were, in the chain" $ do
    it "starts the first transaction after the header and the count, and each other one where the one before ends" $
      everyBlock scan $ \node _ scanned ->
        -- The count of transactions takes 1 byte below 253, and 3 bytes
        -- for the 256 of block 131
        let first = 80 + (if node.txCount < 253 then 1 else 3)
         in map (.offset) (VS.toList scanned.txPlaces)
              `shouldBe` map fromIntegral (init (scanl (+) first (map (.size) node.transactions)))
    it "gives each transaction the count of the outputs of the block before it" $
      everyBlock scan $ \node _ scanned ->
        map (.firstOutput) (VS.toList scanned.txPlaces)
          `shouldBe` map fromIntegral (init (scanl (+) 0 (map (length . (.outputs)) node.transactions)))
    it "gives each transaction the first 8 bytes of the id that the node gives" $
      everyBlock scan $ \node _ scanned ->
        VS.toList scanned.txIds `shouldBe` map (idPrefix . (.txid)) node.transactions
    it "gives each input but the one of the coinbase a spend record: the output that it spends, the height that the node gives for that output, and the number of the transaction" $
      everyBlock scan $ \node asked scanned ->
        VS.toList scanned.spends
          `shouldBe` [ SpendRecord (idPrefix txid) (fromIntegral spent.height) (fromIntegral vout) number
                     | (number, tx) <- numbered asked node,
                       NodeInput {txid = Just txid, vout = Just vout, prevout = Just spent} <- tx.inputs
                     ]
    it "gives a funding record to each output that the node gives an address, and to no other, with its rank among the outputs of its block" $
      everyBlock scan $ \node asked scanned ->
        VS.toList scanned.fundings
          `shouldBe` [ FundingRecord (keyOf output.script) number position output.amount (restOf output.script)
                     | (position, (number, output)) <- zip [0 ..] [(number, output) | (number, tx) <- numbered asked node, output <- tx.outputs],
                       Just _ <- [output.address]
                     ]
    it "gives a history record to each input that spends an output that the node gives an address, and to no other" $ do
      outputs <- loadOutputs
      everyBlock scan $ \node asked scanned ->
        VS.toList scanned.histories
          `shouldBe` [ HistoryRecord (keyOf spent.script) number
                     | (number, tx) <- numbered asked node,
                       NodeInput {txid = Just txid, vout = Just vout} <- tx.inputs,
                       let spent = outputs Map.! (txid, vout),
                       Just _ <- [spent.address]
                     ]
    it "gives each block the sum of the fees that the node gives for its transactions" $
      everyBlock scan $ \node _ scanned ->
        scanned.totals.fees `shouldBe` sum [fee | NodeTx {fee = Just fee} <- node.transactions]
    it "gives each block the sum of the amounts of its outputs" $
      everyBlock scan $ \node _ scanned ->
        scanned.totals.amount `shouldBe` sum [output.amount | tx <- node.transactions, output <- tx.outputs]
    it "gives each block the weight that the node gives: three times its size without the witness, plus its size" $
      everyBlock scan $ \node asked scanned ->
        3 * scanned.totals.baseSize + BS.length asked.blockBytes `shouldBe` node.weight
    it "counts the transactions of each block, and those whose two ids differ: they have a witness" $
      everyBlock scan $ \node _ scanned ->
        (scanned.totals.txCount, scanned.totals.witnessTxCount)
          `shouldBe` (length node.transactions, length [() | tx <- node.transactions, tx.txid /= tx.wtxid])
    it "counts the inputs and the outputs of each block" $
      everyBlock scan $ \node _ scanned ->
        (scanned.totals.inputCount, scanned.totals.outputCount)
          `shouldBe` (sum (map (length . (.inputs)) node.transactions), sum (map (length . (.outputs)) node.transactions))
    it "counts the records of each kind that it gives for each block" $
      everyBlock scan $ \_ _ scanned ->
        (scanned.totals.spendCount, scanned.totals.fundingCount, scanned.totals.historyCount)
          `shouldBe` (VS.length scanned.spends, VS.length scanned.fundings, VS.length scanned.histories)

  describe "on the cases of the regtest data" $ do
    it "gives the first block of regtest, which has no undo record, one transaction and no other record: its output pays to a public key" $ do
      asked <- askedAt 0
      scan asked
        `shouldBe` Just
          BlockRecords
            { -- 80 bytes of header, 1 of count, 204 of transaction
              totals = BlockResult {amount = 5000000000, fees = 0, baseSize = 285, txCount = 1, witnessTxCount = 0, inputCount = 1, outputCount = 1, spendCount = 0, fundingCount = 0, historyCount = 0},
              txPlaces = VS.fromList [TxPlace 81 0],
              -- The id is 4a5e1e4b...4b1e5e4a as the node prints it,
              -- which is the reverse of its bytes
              txIds = VS.fromList ["3ba3edfd7a7b12b2"],
              spends = VS.empty,
              fundings = VS.empty,
              histories = VS.empty
            }
    it "gives block 121 the records of its two transactions, numbers 121 and 122 of the chain" $ do
      asked <- askedAt 121
      fmap withoutRests (scan asked)
        `shouldBe` Just
          BlockRecords
            { -- The amount is 50 coins of the coinbase, and 50 coins less
              -- a fee of 10,000. The size is 81 + 87 + 407.
              totals = BlockResult {amount = 9999990000, fees = 10000, baseSize = 575, txCount = 2, witnessTxCount = 0, inputCount = 2, outputCount = 7, spendCount = 1, fundingCount = 4, historyCount = 1},
              -- The coinbase has 87 bytes and one output
              txPlaces = VS.fromList [TxPlace 81 0, TxPlace 168 1],
              txIds = VS.fromList ["e2338321079e23a5", "81ddd31c3061f5ff"],
              -- Output 0 of the coinbase of block 1
              spends = VS.fromList [SpendRecord "a91df09c9aacb4d6" 1 0 122],
              -- Outputs 1, 2 and 3 of transaction 122 pay to a public
              -- key, to nobody and to a bare multisig script. The
              -- coinbase has one output, at position 0 of the block, so
              -- outputs 0, 4 and 5 of transaction 122 are at positions
              -- 1, 5 and 6.
              -- The rests of the hashes of their scripts are checked on
              -- every block above, and not written here.
              fundings =
                VS.fromList
                  [ funding "25789d94d149e1744e764691" 121 0 5000000000,
                    funding "046351c919a81ecf8b96ffc8" 122 1 1000000000,
                    funding "baf3e6018197507338ce2272" 122 5 200000000,
                    funding "25789d94d149e1744e764691" 122 6 3549990000
                  ],
              histories = VS.fromList [HistoryRecord "25789d94d149e1744e764691" 122]
            }
    it "gives an output that its own block made the height of that block: three of the four that block 127 spends" $ do
      -- Transactions 141 to 144 of the chain. Transaction 143 spends
      -- output 0 of transaction 142, and transaction 144 spends output 0
      -- of 143 and output 1 of 142.
      Just scanned <- scan <$> askedAt 127
      VS.toList scanned.spends
        `shouldBe` [ SpendRecord "99ffe6fd59565bfe" 21 0 142,
                     SpendRecord "f697acc97c05d5b2" 127 0 143,
                     SpendRecord "ee8f04151c41ae6b" 127 0 144,
                     SpendRecord "f697acc97c05d5b2" 127 1 144
                   ]
    it "gives no history record to the input of block 127 that spends an output that pays to a public key" $ do
      -- The first input of transaction 144
      Just scanned <- scan <$> askedAt 127
      VS.toList scanned.histories
        `shouldBe` [ HistoryRecord "208bacab984bfad4563a3242" 142,
                     HistoryRecord "81b2b2708d8abf16b0fb9ac7" 143,
                     HistoryRecord "25789d94d149e1744e764691" 144
                   ]
    it "sums the fees of the three transactions of block 127 that pay 10,000 satoshis each" $ do
      Just scanned <- scan <$> askedAt 127
      scanned.totals.fees `shouldBe` 30000
    it "gives one history record for the four inputs of tx 1 of block 204: three spend an output that pays to a public key, which the undo data has in forms 2, 4 and 5" $ do
      Just scanned <- scan <$> askedAt 204
      (VS.toList scanned.spends, VS.toList scanned.histories)
        `shouldBe` ( [ SpendRecord "f6de415fd3def450" 70 0 483,
                       SpendRecord "dfcdac8a3dd27d39" 71 0 483,
                       SpendRecord "b398b00a9f0af7af" 123 0 483,
                       SpendRecord "cd1c7d254ec0328e" 123 0 483
                     ],
                     [HistoryRecord "d348adb1a5aab5aa8c20b815" 483]
                   )
    it "gives a funding record to 11 of the first 19 outputs of tx 1 of block 126, one of each kind of script: those that have an address" $ do
      -- Transaction 140 of the chain. Outputs 4 to 7 pay to a public key,
      -- 11 and 13 are bare multisig scripts, and 12 and 16 are not
      -- standard. Output 14 is a pay-to-anchor script and output 15 a
      -- witness program of version 2: both have an address. The coinbase
      -- of the block has two outputs, so output N is at position N + 2
      -- of the block, and the first 19 outputs end before position 21.
      Just scanned <- scan <$> askedAt 126
      [unhashed f | f <- VS.toList scanned.fundings, f.tx == 140, f.position < 21]
        `shouldBe` [ funding "25789d94d149e1744e764691" 140 2 0,
                     funding "7958612b3d0f7ce16857014c" 140 3 1,
                     funding "baf3e6018197507338ce2272" 140 4 10,
                     funding "208bacab984bfad4563a3242" 140 5 100,
                     funding "81b2b2708d8abf16b0fb9ac7" 140 10 10000000,
                     funding "d348adb1a5aab5aa8c20b815" 140 11 100000000,
                     funding "5d323a2d04f7e73e5df2df98" 140 12 1000000000,
                     funding "a6fe0f77b8f1ea889782e640" 140 16 546,
                     funding "a1ef8cda689170360426a97d" 140 17 200000000,
                     funding "4a2b680cbe48804e84277348" 140 19 2500000000,
                     funding "eb0aa8f67bbe40a743e0ece8" 140 20 123456789
                   ]
    it "gives 161 history records for the 280 inputs of tx 1 of block 130, and its fee of 54,321 satoshis" $ do
      Just scanned <- scan <$> askedAt 130
      (scanned.totals.spendCount, scanned.totals.historyCount, scanned.totals.fees) `shouldBe` (280, 161, 54321)

-- | The transactions of a block with their numbers in the chain.
numbered :: Asked -> NodeBlock -> [(Word32, NodeTx)]
numbered asked node = zip [fromIntegral asked.firstNumber ..] node.transactions

-- | The first 8 bytes of an id, from the id as the node prints it: the
-- bytes of the hash in the reverse order.
idPrefix :: Text -> IdPrefix
idPrefix = IdPrefix . toShort . BS.take 8 . BS.reverse . hex

-- | The address key of a script from its hex: the first 12 bytes of its
-- SHA-256 by crypton, which shows a digest as its hex.
keyOf :: Text -> AddressKey
keyOf script = fromString (take 24 (show (hashWith SHA256 (hex script))))

-- | Bytes 12 to 31 of the SHA-256 of a script in hex: the rest of the
-- hash of a funding record.
restOf :: Text -> ShortByteString
restOf script = toShort (BS.drop 12 (encode (sha256 (hex script))))

-- | A funding record without the rest of the hash of its script: 20 bytes
-- of 0 in its place.
funding :: AddressKey -> Word32 -> Word32 -> Word64 -> FundingRecord
funding key tx position amount = FundingRecord key tx position amount (toShort (BS.replicate 20 0))

-- | A funding record with the rest of the hash of its script left out,
-- as 'funding' writes one.
unhashed :: FundingRecord -> FundingRecord
unhashed f = funding f.key f.tx f.position f.amount

-- | The records of a block with the rests of the hashes left out.
withoutRests :: BlockRecords -> BlockRecords
withoutRests records = records {fundings = VS.map unhashed records.fundings}

-- | Every output of the blocks of @chain.json@ and of @stale.json@, by
-- the id of its transaction and its index.
loadOutputs :: IO (Map (Text, Int) NodeOutput)
loadOutputs = do
  described <- loadChainAndStale
  pure (Map.fromList [((tx.txid, index), output) | node <- described, tx <- node.transactions, (index, output) <- zip [0 ..] tx.outputs])

-- | What a scan is asked for each block of the main chain, and for each
-- of the 6 stale blocks that the node connected, which have an undo
-- record: 247 blocks, each with what the node says of it.
--
-- The number of the first transaction of a block is the count of the
-- transactions of the main chain below its height.
loadAsked :: IO [(NodeBlock, Asked)]
loadAsked = do
  chain <- loadChain
  stale <- loadStale
  blocks <- loadBlocks
  undo <- loadUndoRecords
  let firstTxs = scanl (+) 0 (map (.txCount) chain)
      asked node =
        Asked
          { expectedTxs = node.txCount,
            blockHeight = fromIntegral node.height,
            firstNumber = firstTxs !! node.height,
            parentHash = blockHash (fromMaybe (T.replicate 64 "0") node.previous),
            -- The root is bytes 36 to 67 of the 80 bytes of the header
            headerRoot = fromString (T.unpack (T.take 64 (T.drop 72 node.header))),
            blockBytes = blocks Map.! node.hash,
            undoRecord = Map.lookup node.hash undo
          }
  pure [(node, asked node) | node <- chain <> [node | node <- stale, Map.member node.hash undo]]

-- | What a scan is asked for the block of the main chain at this height.
askedAt :: Int -> IO Asked
askedAt height = do
  asked <- loadAsked
  pure (snd (asked !! height))

-- | Runs a check on each block of 'loadAsked': what the node says of the
-- block, what the scan is asked, and its records.
everyBlock :: RecordScanner -> (NodeBlock -> Asked -> BlockRecords -> Expectation) -> Expectation
everyBlock scan check = do
  asked <- loadAsked
  length asked `shouldBe` 247
  forM_ asked $ \(node, one) ->
    case scan one of
      Just scanned -> check node one scanned
      Nothing -> expectationFailure ("the block " <> show node.hash <> " is refused")
