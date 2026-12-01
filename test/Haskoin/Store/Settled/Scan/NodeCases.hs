{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What a scan of the blocks of the regtest node must give, whoever
-- scans: the reference in Haskell and the kernel in C each run these
-- cases, so that neither stands on the other.
--
-- Every expected value is the node's own, from @chain.json@ and
-- @stale.json@, or is written out here from those files.
-- @test\/data\/regtest\/README.md@ says where each case is.
module Haskoin.Store.Settled.Scan.NodeCases
  ( Scanner,
    againstTheNode,
  )
where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import Data.String (fromString)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.Record
import Haskoin.Transaction.Common (txHashToHex)
import Test.Hspec

-- | A scan of the bytes of a block that must have this count of
-- transactions, or 'Nothing' when the scanner refuses them.
type Scanner = Int -> ByteString -> Maybe BlockScan

-- | The cases of the regtest data, for one scanner.
againstTheNode :: Scanner -> Spec
againstTheNode scan = do
  describe "on each of the 250 blocks of the regtest node" $ do
    it "gives each transaction the id that the node gives" $
      everyBlock scan $ \node _ scanned ->
        map (txHashToHex . (.txid)) (VS.toList scanned.txs) `shouldBe` map (.txid) node.transactions
    it "gives each transaction the size that the node gives" $
      everyBlock scan $ \node _ scanned ->
        map (.size) (VS.toList scanned.txs) `shouldBe` map (.size) node.transactions
    it "gives each transaction the weight that the node gives: three times its size without the witness, plus its size" $
      everyBlock scan $ \node _ scanned ->
        map txWeight (VS.toList scanned.txs) `shouldBe` map (.weight) node.transactions
    it "gives each transaction the counts of inputs and outputs that the node lists" $
      everyBlock scan $ \node _ scanned ->
        [(tx.inputCount, tx.outputCount) | tx <- VS.toList scanned.txs]
          `shouldBe` [(length tx.inputs, length tx.outputs) | tx <- node.transactions]
    it "starts the first transaction after the header and the count, and each other one where the one before ends" $
      everyBlock scan $ \node _ scanned ->
        -- The count of transactions takes 1 byte below 253, and 3 bytes
        -- for the 256 of block 131
        let first = 80 + (if node.txCount < 253 then 1 else 3)
         in map (.offset) (VS.toList scanned.txs)
              `shouldBe` init (scanl (+) first (map (.size) node.transactions))
    it "gives each block the merkle root of its header" $
      everyBlock scan $ \node _ scanned ->
        -- The root is bytes 36 to 67 of the 80 bytes of the header
        scanned.merkleRoot `shouldBe` fromString (T.unpack (T.take 64 (T.drop 72 node.header)))
    it "gives each block the weight that the node gives" $
      everyBlock scan $ \node bytes scanned ->
        blockWeight (BS.length bytes) scanned `shouldBe` node.weight
    it "gives each block the sum of the amounts of its outputs" $
      everyBlock scan $ \node _ scanned ->
        scanned.amount `shouldBe` sum [output.amount | tx <- node.transactions, output <- tx.outputs]
    it "gives each block the counts of its inputs and of its outputs" $
      everyBlock scan $ \node _ scanned ->
        (scanned.inputCount, scanned.outputCount)
          `shouldBe` (sum (map (length . (.inputs)) node.transactions), sum (map (length . (.outputs)) node.transactions))

  describe "on the cases of the regtest data" $ do
    it "scans the first block of regtest: one transaction of 204 bytes at offset 81" $
      scanAt scan 0
        `shouldReturn` Just
          BlockScan
            { txs = VS.fromList [TxRecord "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b" 81 204 204 1 1],
              merkleRoot = "3ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a",
              amount = 5000000000,
              -- 80 bytes of header, 1 of count, 204 of transaction
              baseSize = 285,
              inputCount = 1,
              outputCount = 1
            }
    it "scans block 22, which has a coinbase only and no witness data: the sizes with and without the witness are equal" $
      scanAt scan 22
        `shouldReturn` Just
          BlockScan
            { txs = VS.fromList [TxRecord "6e36cec89f96d006bfc9d1b09de84a044e76a3c8f3d90bd11752d773410c2995" 81 87 87 1 1],
              merkleRoot = "95290c4173d75217d10bd9f3c8a3764e044ae89db0d1c9bf06d0969fc8ce366e",
              amount = 5000000000,
              -- 81 + 87
              baseSize = 168,
              inputCount = 1,
              outputCount = 1
            }
    it "scans block 121, which has two transactions and no witness data" $
      scanAt scan 121
        `shouldReturn` Just
          BlockScan
            { txs =
                VS.fromList
                  [ TxRecord "7ac5da973ad196d907d850065195b7164c1153c127486c78a5239e07218333e2" 81 87 87 1 1,
                    -- 81 + 87 = 168
                    TxRecord "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81" 168 407 407 1 6
                  ],
              merkleRoot = "db0e7d9a045fe561dc18efcd07e28af5c95577987bb605ae45f7f3781df78446",
              -- 50 coins of the coinbase, and 50 coins less a fee of 10,000
              amount = 9999990000,
              -- 81 + 87 + 407
              baseSize = 575,
              inputCount = 2,
              outputCount = 7
            }
    it "scans block 129, a coinbase only, with a witness: 180 bytes, of which 144 without the witness" $
      scanAt scan 129
        `shouldReturn` Just
          BlockScan
            { -- The node gives a weight of 612: 3 × 144 + 180
              txs = VS.fromList [TxRecord "7712d2c101fbcc20428059cbfaed43f2495c1fb75d3bc76fe6d606c9460c9780" 81 180 144 1 2],
              merkleRoot = "80970c46c906d6e66fc73b5db71f5c49f243edfacb59804220ccfb01c1d21277",
              amount = 5000000000,
              -- 81 + 144
              baseSize = 225,
              inputCount = 1,
              outputCount = 2
            }
    it "gives a transaction with a witness, tx 1 of block 124, the id that leaves the witness out" $ do
      -- The node gives a weight of 573: 3 × 116 + 225. Offset 260 is 81
      -- and the 179 bytes of the coinbase.
      Just block <- scanAt scan 124
      block.txs VS.! 1 `shouldBe` TxRecord "a200c3dd84d1af881b998f8fa11eb1aec402896e0bcfecfdca929a19a3d2ee0c" 260 225 116 1 2
    it "counts the 302 outputs of tx 1 of block 126" $ do
      -- Weight 65,808: 3 × 16,408 + 16,584. Offset 251 is 81 + 170.
      Just block <- scanAt scan 126
      block.txs VS.! 1 `shouldBe` TxRecord "fd2fe5522568e58e8d0501216eb8def539846a7a7d264a7f125165738fd87402" 251 16584 16408 3 302
    it "counts the 256 outputs of tx 1 of block 128, which has no witness" $ do
      Just block <- scanAt scan 128
      block.txs VS.! 1 `shouldBe` TxRecord "ac1093a1dd6dfdde3fc6e1d4126d5004a2186d5e865eff5f470926598092b742" 261 8479 8479 1 256
    it "counts the 280 inputs of tx 1 of block 130, some with a witness and some without" $ do
      -- Weight 152,869: 3 × 34,106 + 50,551. Offset 261 is 81 + 180.
      Just block <- scanAt scan 130
      block.txs VS.! 1 `shouldBe` TxRecord "b62d9f667acec3a5545c1b11c87a9d16bf83a7dc6677faa97ca9dfbb22b6129b" 261 50551 34106 280 1
    it "counts the 255 inputs of tx 1 of block 209, which has no witness" $ do
      Just block <- scanAt scan 209
      block.txs VS.! 1 `shouldBe` TxRecord "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1" 262 37616 37616 255 2
    it "scans the 256 transactions of block 131, whose count takes 3 bytes: the first starts at offset 83" $ do
      Just block <- scanAt scan 131
      VS.length block.txs `shouldBe` 256
      -- Tx 1 spends P2WPKH, tx 2 spends pay to public key hash. Offsets:
      -- 83 + 181 = 264, 264 + 194 = 458. The last one ends with the
      -- block: 49,156 + 194 = 49,350.
      map (block.txs VS.!) [0, 1, 2, 255]
        `shouldBe` [ TxRecord "f1dff16fcc01e93fc1e13e21985fb62e820c6744ae8f5cb3307413f7dc430c05" 83 181 145 1 2,
                     TxRecord "9935900bfd268a0a01162f7034065cc754aff4c93baa669ac7f0d1cad22122b4" 264 194 85 1 1,
                     TxRecord "6788ed037df99ff17951f1ce8dce7e0d4329ea3d4303928fe2adf4ab9227fa13" 458 191 191 1 1,
                     TxRecord "51f3ed90b49cbdf79b589ef5297a2f6e9c7e6c4c532e5b8c908a9795c8ee3833" 49156 194 85 1 1
                   ]
    it "gives block 131 the totals of its 256 transactions" $ do
      Just block <- scanAt scan 131
      -- The node gives a weight of 155,445: 3 × 35,365 + 49,350
      (block.merkleRoot, block.amount, block.baseSize, block.inputCount, block.outputCount)
        `shouldBe` ("912fbf8ac0b898e93fe6c29fa54041547790d31153b3123c8cb3cbaf8c7a1e54", 7549872500, 35365, 256, 257)

-- | Runs a check on each block of @chain.json@ and of @stale.json@: what
-- the node says of the block, its bytes, and its scan.
everyBlock :: Scanner -> (NodeBlock -> ByteString -> BlockScan -> Expectation) -> Expectation
everyBlock scan check = do
  described <- loadChainAndStale
  blocks <- loadBlocks
  length described `shouldBe` 250
  forM_ described $ \node -> do
    let bytes = blocks Map.! node.hash
    case scan node.txCount bytes of
      Just scanned -> check node bytes scanned
      Nothing -> expectationFailure ("the block " <> show node.hash <> " is refused")

-- | The scan of the block of the main chain at this height.
scanAt :: Scanner -> Int -> IO (Maybe BlockScan)
scanAt scan height = uncurry scan <$> loadBlockAt height
