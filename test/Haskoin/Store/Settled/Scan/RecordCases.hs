-- | What a scan with records of the blocks of the regtest node must give,
-- whoever scans: the reference in Haskell and the kernel in C each run
-- these cases, so that neither stands on the other.
--
-- Every expected value is the node's own, from @chain.json@ and
-- @stale.json@, or is written out here from those files. The key of an
-- output is the one of the address that the node names for it, which
-- haskoin-core reads and serializes, or of the bytes of that address as
-- they are written out here, and
-- the offsets of the undo data are those of 'Haskoin.Store.Database.Places.blockTxPlaces'.
-- @test\/data\/regtest\/README.md@ says where each case is.
module Haskoin.Store.Settled.Scan.RecordCases
  ( Asked (..),
    RecordScanner,
    recordsAgainstTheNode,
    loadAsked,
    askedAt,
    referenceRecords,
    kernelRecords,
    testSeed,
    keyNamed,
    keyOfBytes,
  )
where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (ShortByteString, toShort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Address (textToAddr)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Network.Constants (KnownNetwork, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Store.Database.Places (blockTxPlaces)
import Haskoin.Store.Database.Records (addressKeySize)
import Haskoin.Store.Database.Types (txPlace)
import Haskoin.Store.Settled.Hex (blockHash, hex)
import Haskoin.Store.Settled.Kernel.Scan (BlockPlace (..), ScanError)
import Haskoin.Store.Settled.Kernel.ScanRecords (BlockJob (..), UndoPlace (..), addressKeys, scanBlockRecords)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Store.Settled.Scan.Reference (keyOfAddress, scanRecords)
import Sediment.Seeded (Seed, keyed128, seedFromBytes)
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
referenceRecords :: (KnownNetwork n) => Network n -> Asked -> Either String BlockRecords
referenceRecords network asked =
  scanRecords
    network
    testSeed
    asked.expectedTxs
    asked.blockHeight
    asked.firstNumber
    asked.parentHash
    asked.headerRoot
    asked.blockBytes
    asked.undoRecord

-- | The scan of the kernel in C, on a network: of the block and of the
-- undo record alone, each from its first byte. The undo data is the
-- record without the 32 bytes of its checksum.
kernelRecords :: Network n -> Asked -> Either ScanError BlockRecords
kernelRecords network asked =
  scanBlockRecords (addressKeys network testSeed) job asked.blockBytes (fromMaybe BS.empty asked.undoRecord)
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
    it "gives each transaction a row: the id that the node gives, the height of its block and its position there" $
      everyBlock scan $ \node asked scanned ->
        VS.toList scanned.txs
          `shouldBe` [ TxRow (fromString (T.unpack tx.txid)) asked.blockHeight position
                     | (position, tx) <- zip [0 ..] node.transactions
                     ]
    it "gives each transaction the offset of its coins in the undo data that blockTxPlaces of the database gives" $
      everyBlock scan $ \node asked scanned -> do
        let undoData = (\record -> BS.take (BS.length record - 32) record) <$> asked.undoRecord
        places <-
          either (fail . ("blockTxPlaces refuses the block: " <>)) pure $
            blockTxPlaces btcRegTest 0 (map (.size) node.transactions) undoData
        [offset | UndoOffset offset <- VS.toList scanned.undoOffsets]
          `shouldBe` [coins | i <- [0 .. node.txCount - 1], Just (_, coins) <- [txPlace places i]]
    it
      "gives each input but the one of the coinbase a spend record: the output that it spends, the height that the \
      \node gives for that output, the number of the transaction and the index of the input"
      $ everyBlock scan
      $ \node asked scanned ->
        VS.toList scanned.spends
          `shouldBe` [ SpendRecord (idPrefix txid) (fromIntegral spent.height) (fromIntegral vout) number index
                     | (number, tx) <- numbered asked node,
                       (index, input) <- zip [0 ..] tx.inputs,
                       NodeInput {txid = Just txid, vout = Just vout, prevout = Just spent} <- [input]
                     ]
    it
      "gives an address record to each input that spends an output with an address and then to each output with one, \
      \transaction by transaction: the key of the address that the node gives, the number of the transaction, the \
      \amount, and for an output its rank among those of its block"
      $ do
        addresses <- addressesOfScripts
        everyBlock scan $ \node asked scanned ->
          let -- Each transaction with the ranks of its outputs
              ranks = scanl (+) 0 (map (fromIntegral . length . (.outputs)) node.transactions)
           in VS.toList scanned.addresses
                `shouldBe` concat
                  [ [ AddressRecord (keyNamed name) number spent.amount Nothing
                    | NodeInput {prevout = Just spent} <- tx.inputs,
                      Just name <- [addresses Map.! spent.script]
                    ]
                      <> [ AddressRecord (keyNamed name) number output.amount (Just rank)
                         | (rank, output) <- zip [first ..] tx.outputs,
                           Just name <- [output.address]
                         ]
                  | ((number, tx), first) <- zip (numbered asked node) ranks
                  ]
    it "gives each block the sum of the fees that the node gives for its transactions" $
      everyBlock scan $ \node _ scanned ->
        scanned.totals.fees `shouldBe` sum [fee | NodeTx {fee = Just fee} <- node.transactions]
    it "gives each block the sum of the amounts of its outputs, and of those of its coinbase" $
      everyBlock scan $ \node _ scanned ->
        (scanned.totals.amount, scanned.totals.coinbaseAmount)
          `shouldBe` ( sum [output.amount | tx <- node.transactions, output <- tx.outputs],
                       sum [output.amount | tx <- take 1 node.transactions, output <- tx.outputs]
                     )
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
          `shouldBe` ( sum (map (length . (.inputs)) node.transactions),
                       sum (map (length . (.outputs)) node.transactions)
                     )
    it "counts the records of each kind that it gives for each block" $
      everyBlock scan $ \_ _ scanned ->
        (scanned.totals.spendCount, scanned.totals.addressCount, scanned.totals.keptCount)
          `shouldBe` (VS.length scanned.spends, VS.length scanned.addresses, VS.length scanned.kept)

  describe "on the cases of the regtest data" $ do
    it
      "gives the first block of regtest, which has no undo record, one transaction and one kept output, which \
      \pays to a public key"
      $ do
        asked <- askedAt 0
        scan asked
          `shouldBe` Just
            BlockRecords
              { -- 80 bytes of header, 1 of count, 204 of transaction
                totals =
                  BlockResult
                    { amount = 5000000000,
                      coinbaseAmount = 5000000000,
                      fees = 0,
                      baseSize = 285,
                      txCount = 1,
                      witnessTxCount = 0,
                      inputCount = 1,
                      outputCount = 1,
                      spendCount = 0,
                      addressCount = 0,
                      keptCount = 1
                    },
                txPlaces = VS.fromList [TxPlace 81 0],
                -- The id is 4a5e1e4b...a33b as the node prints it,
                -- which is the reverse of its bytes
                txIds = VS.fromList ["3ba3edfd7a7b12b2"],
                txs = VS.fromList [TxRow "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b" 0 0],
                -- No undo record: the coinbase has 0
                undoOffsets = VS.fromList [UndoOffset 0],
                spends = VS.empty,
                addresses = VS.empty,
                kept = VS.fromList [KeptOutput 0 0 5000000000 0 0 0]
              }
    it "gives block 121 the records of its two transactions, numbers 121 and 122 of the chain" $ do
      asked <- askedAt 121
      scan asked
        `shouldBe` Just
          BlockRecords
            { -- The amount is 50 coins of the coinbase, and 50 coins less
              -- a fee of 10,000. The size is 81 + 87 + 407.
              totals =
                BlockResult
                  { amount = 9999990000,
                    coinbaseAmount = 5000000000,
                    fees = 10000,
                    baseSize = 575,
                    txCount = 2,
                    witnessTxCount = 0,
                    inputCount = 2,
                    outputCount = 7,
                    spendCount = 1,
                    addressCount = 5,
                    keptCount = 2
                  },
              -- The coinbase has 87 bytes and one output
              txPlaces = VS.fromList [TxPlace 81 0, TxPlace 168 1],
              txIds = VS.fromList ["e2338321079e23a5", "81ddd31c3061f5ff"],
              txs =
                VS.fromList
                  [ TxRow "7ac5da973ad196d907d850065195b7164c1153c127486c78a5239e07218333e2" 121 0,
                    TxRow "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81" 121 1
                  ],
              -- The undo data starts with the count of its lists, 1, in
              -- one byte: the list of transaction 1 is at offset 1, and
              -- the coinbase gets the same offset
              undoOffsets = VS.fromList [UndoOffset 1, UndoOffset 1],
              -- Output 0 of the coinbase of block 1, by input 0
              spends = VS.fromList [SpendRecord "a91df09c9aacb4d6" 1 0 122 0],
              -- Outputs 1, 2 and 3 of transaction 122 pay to a public
              -- key, to nobody and to a bare multisig script. The
              -- coinbase has one output, at position 0 of the block, so
              -- outputs 0, 4 and 5 of transaction 122 are at positions
              -- 1, 5 and 6. Its input spends the 50 coins of the coinbase
              -- of block 1. Those to a public key and to the multisig
              -- script, at 2 and 4, can be spent and are kept.
              addresses =
                VS.fromList
                  [ AddressRecord (keyOfBytes keyHash) 121 5000000000 (Just 0),
                    AddressRecord (keyOfBytes keyHash) 122 5000000000 Nothing,
                    AddressRecord (keyOfBytes "007290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb3") 122 1000000000 (Just 1),
                    AddressRecord (keyOfBytes "01fb55c4bfcbb961950a137289074e28d2e847d70e") 122 200000000 (Just 5),
                    AddressRecord (keyOfBytes keyHash) 122 3549990000 (Just 6)
                  ],
              kept = VS.fromList [KeptOutput 121 1 100000000 2 0 0, KeptOutput 121 1 150000000 4 0 0]
            }
    it "gives an output that its own block made the height of that block: three of the four that block 127 spends" $ do
      -- Transactions 141 to 144 of the chain. Transaction 143 spends
      -- output 0 of transaction 142, and transaction 144 spends output 0
      -- of 143 and output 1 of 142, by its inputs 0 and 1.
      Just scanned <- scan <$> askedAt 127
      VS.toList scanned.spends
        `shouldBe` [ SpendRecord "99ffe6fd59565bfe" 21 0 142 0,
                     SpendRecord "f697acc97c05d5b2" 127 0 143 0,
                     SpendRecord "ee8f04151c41ae6b" 127 0 144 0,
                     SpendRecord "f697acc97c05d5b2" 127 1 144 1
                   ]
    it "sums the fees of the three transactions of block 127 that pay 10,000 satoshis each" $ do
      Just scanned <- scan <$> askedAt 127
      scanned.totals.fees `shouldBe` 30000
    it
      "steps over the spent scripts of the four inputs of tx 1 of block 204: three pay to a public key, which the \
      \undo data has in forms 2, 4 and 5"
      $ do
        Just scanned <- scan <$> askedAt 204
        VS.toList scanned.spends
          `shouldBe` [ SpendRecord "f6de415fd3def450" 70 0 483 0,
                       SpendRecord "dfcdac8a3dd27d39" 71 0 483 1,
                       SpendRecord "b398b00a9f0af7af" 123 0 483 2,
                       SpendRecord "cd1c7d254ec0328e" 123 0 483 3
                     ]
    it
      "gives an address record to 11 of the first 19 outputs of tx 1 of block 126, one of each kind of script: those \
      \that have an address"
      $ do
        -- Transaction 140 of the chain. Outputs 4 to 7 pay to a public key,
        -- 11 and 13 are bare multisig scripts, and 12 and 16 are not
        -- standard. Output 14 is a pay-to-anchor script and output 15 a
        -- witness program of version 2: both have an address. The coinbase
        -- of the block has two outputs, so output N is at position N + 2
        -- of the block, and the first 19 outputs end before position 21.
        Just scanned <- scan <$> askedAt 126
        [(a.key, a.amount, rank) | a <- VS.toList scanned.addresses, a.tx == 140, Just rank <- [a.output], rank < 21]
          `shouldBe` [ (keyOfBytes address, amount, rank)
                     | (address, amount, rank) <-
                         [ (keyHash, 0, 2),
                           ("0046903d2c15130139e932206efe0166a62d573b37", 1, 3),
                           ("01fb55c4bfcbb961950a137289074e28d2e847d70e", 10, 4),
                           ("01daa141d86e8d979784657ab0f19a4509b43d02d2", 100, 5),
                           -- A witness program of version 0 and 20 bytes: tag 02
                           ("0249f6432bcd4b9ea228756810bd715be312731056", 10000000, 10),
                           -- Of 32 bytes: tag 03
                           ("0305ff8a2108da650bc0a6bd1c0bc1e658a4b19be119fe6884de6b46ba4b5e325c", 100000000, 11),
                           -- Taproot: tag 04, version 1, 32 bytes
                           ( "0401"
                               <> "0000000000000020"
                               <> "98a4637449d7e3cd71324d78b6823241b94eb167d8fb06f34ca0ea7e09432c44",
                             1000000000,
                             12
                           ),
                           -- Pay-to-anchor: version 1, 2 bytes
                           ("0401" <> "0000000000000002" <> "4e73", 546, 16),
                           -- Version 2, 32 bytes
                           ( "0402"
                               <> "0000000000000020"
                               <> "55b989d7501347a6f67c6d02cb4fb7aedf5eb95e3c3d0b52c8decff37864ab8b",
                             200000000,
                             17
                           ),
                           ("01ec0cbea2ffd924dddb6ccf4abde6e217e794a44e", 2500000000, 19),
                           ("0394a6fc47739c500633ae72bda964d8e4adaff8210588f512a56aa6a933ceae1b", 123456789, 20)
                         ]
                     ]
    it
      "gives tx 1 of block 126 an address record for each of its three inputs: a key hash, a witness key hash and a \
      \taproot output of 50 coins each"
      $ do
        Just scanned <- scan <$> askedAt 126
        [a | a <- VS.toList scanned.addresses, a.tx == 140, a.output == Nothing]
          `shouldBe` [ AddressRecord (keyOfBytes address) 140 5000000000 Nothing
                     | address <-
                         [ keyHash,
                           "0249f6432bcd4b9ea228756810bd715be312731056",
                           "0401"
                             <> "0000000000000020"
                             <> "98a4637449d7e3cd71324d78b6823241b94eb167d8fb06f34ca0ea7e09432c44"
                         ]
                     ]
    it
      "gives 280 spend records for the 280 inputs of tx 1 of block 130, its fee of 54,321 satoshis, and 163 \
      \address records: 161 of its inputs spend an output with an address, and 2 outputs of the block have one"
      $ do
        Just scanned <- scan <$> askedAt 130
        (scanned.totals.spendCount, scanned.totals.fees, scanned.totals.addressCount) `shouldBe` (280, 54321, 163)
  where
    -- The key hash of the address of the coinbases, mnG2dfiJ...
    keyHash = "0049f6432bcd4b9ea228756810bd715be312731056"

-- | The seed of the keys of these cases.
testSeed :: Seed
testSeed = fromMaybe (error "a seed has 16 bytes") (seedFromBytes "seed of my tests")

-- | The key, under 'testSeed', of an address of regtest, from the name
-- that the node gives it.
keyNamed :: Text -> ShortByteString
keyNamed name =
  maybe (error ("not an address of regtest: " <> T.unpack name)) (keyOfAddress testSeed) $
    textToAddr @'BtcRegTest name

-- | The key, under 'testSeed', of the address that haskoin-core serializes
-- as these bytes, in hex: a tag and the hash, or tag 04, the version, the
-- length of the program in 8 bytes and the program.
keyOfBytes :: Text -> ShortByteString
keyOfBytes = toShort . BS.take addressKeySize . keyed128 testSeed . hex

-- | The address that the node gives each script that is the script of an
-- output, by the script in hex: no spent output comes with its address.
addressesOfScripts :: IO (Map.Map Text (Maybe Text))
addressesOfScripts = do
  described <- loadChainAndStale
  pure
    ( Map.fromList
        [ (output.script, output.address)
        | node <- described,
          tx <- node.transactions,
          output <- tx.outputs
        ]
    )

-- | The transactions of a block with their numbers in the chain.
numbered :: Asked -> NodeBlock -> [(Word32, NodeTx)]
numbered asked node = zip [fromIntegral asked.firstNumber ..] node.transactions

-- | The first 8 bytes of an id, from the id as the node prints it: the
-- bytes of the hash in the reverse order.
idPrefix :: Text -> IdPrefix
idPrefix = IdPrefix . toShort . BS.take 8 . BS.reverse . hex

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
