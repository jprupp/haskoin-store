module Haskoin.Store.LogicSpec (spec) where

import Control.Monad (forM)
import Data.ByteString qualified as B
import Data.Maybe (fromJust)
import Data.Serialize (encode)
import Database.RocksDB (columnFamilies)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    NFToken (..),
    Network (..),
    OutPoint (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    eitherToMaybe,
    nullOutPoint,
    encodeTokenPrefix,
    scriptToAddressBS,
    sha256,
    txHash,
  )
import Haskoin.Store.Common (sortTxs)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), catOutCF, catTxCF, holderCF, tokBalCF)
import Haskoin.Store.Database.Types (TokBalVal (..))
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Store.Logic (PreparedBlock (..), PreparedTx (..), UndoMismatch (..), blockUndoChanges, prepareBlock)
import Haskoin.Validation.Common (CoinChanges (..), Utxo (..))
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (Gen, choose, forAll, ioProperty, property, vectorOf)

spec :: Spec
spec = describe "the rules of the chain" $ do
  it "take out with a revert exactly what the import of a block put in" $
    withSystemTempDirectory "haskoin-store-logic-" $ \dir ->
      openLayered btcRegTest dir $ \db -> do
        startChain db
        first <- mine db []
        coinbase <-
          Q.getBlock db first >>= \case
            Just bd | h : _ <- bd.txs -> return h
            _ -> fail "no coinbase"
        kept <- chainFamilies db
        let spend =
              Tx
                1
                [TxIn (OutPoint coinbase 0) "" maxBound]
                [TxOut 1000 script, TxOut 2000 ("\x00\x14" <> B.replicate 20 0x22)]
                []
                0
        second <- mine db [spend]
        Q.getTxData db (txHash spend) >>= (`shouldSatisfy` maybe False (const True))
        Q.getUnspent db (OutPoint coinbase 0) >>= (`shouldBe` Nothing) . fmap (const ())
        revert db
        Q.getBestBlock db `shouldReturn` Just first
        fmap (.main) <$> Q.getBlock db second `shouldReturn` Just False
        Q.getTxData db (txHash spend) >>= (`shouldBe` Nothing) . fmap (const ())
        chainFamilies db `shouldReturn` kept

  it "index the tokens of Bitcoin Cash, and take out with a revert exactly what they put in" $
    withSystemTempDirectory "haskoin-store-tokens-" $ \dir ->
      openLayered bchRegTest dir $ \db -> do
        startChain db
        first <- mine db []
        coinbase <-
          Q.getBlock db first >>= \case
            Just bd | h : _ <- bd.txs -> return h
            _ -> fail "no coinbase"
        kept <- tokenFamilies db
        familiesBefore <- chainFamilies db
        -- the first input spends output 0 of the coinbase, so the category
        -- is the coinbase's id: 1000 tokens and a minting token to one
        -- address, the coins to another
        let category = coinbase
            minted = TokenData category 1000 (Just (NFToken MintingCapability "\x01"))
            alice = "\x76\xa9\x14" <> B.replicate 20 0x11 <> "\x88\xac"
            bob = "\x76\xa9\x14" <> B.replicate 20 0x22 <> "\x88\xac"
            holding t lock = fromJust (encodeTokenPrefix t) <> lock
            genesis =
              Tx
                1
                [TxIn (OutPoint coinbase 0) "" maxBound]
                [TxOut 1000 (holding minted alice), TxOut 2000 bob]
                []
                0
            -- 400 tokens go to bob, the rest and the minting token stay
            move =
              Tx
                1
                [TxIn (OutPoint (txHash genesis) 0) "" maxBound]
                [ TxOut 600 (holding (TokenData category 400 Nothing) bob),
                  TxOut 400 (holding (TokenData category 600 minted.nft) alice)
                ]
                []
                0
            addressOf = eitherToMaybe . scriptToAddressBS bchRegTest
        (a, b) <- maybe (fail "no address") return ((,) <$> addressOf alice <*> addressOf bob)
        second <- mine db [genesis]
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal 1000 1 1 1 1000)
        _ <- mine db [move]
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal 600 1 1 2 1600)
        Q.getTokBal db b category `shouldReturn` Just (TokBalVal 400 0 1 1 400)
        -- under the category too, the two holders, two transactions and two
        -- unspent outputs
        [holders, txs, outs] <- mapM (fmap length . dump db) [holderCF db.db, catTxCF db.db, catOutCF db.db]
        (holders, txs, outs) `shouldBe` (2, 2, 2)
        revert db
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal 1000 1 1 1 1000)
        Q.getTokBal db b category `shouldReturn` Nothing
        revert db
        Q.getBestBlock db `shouldReturn` Just first
        fmap (.main) <$> Q.getBlock db second `shouldReturn` Just False
        tokenFamilies db `shouldReturn` kept
        chainFamilies db `shouldReturn` familiesBefore

  describe "blockUndoChanges" $
    it "refuses undo data of another shape than the block, and coins without height" $ do
      let output = TxOut 70000 ("\x76\xa9\x14" <> B.replicate 20 3 <> "\x88\xac")
          coin = Utxo output 7 True
          undo = [[coin, Utxo (TxOut 5000 "\x51") 10 True]]
      blockUndoChanges btcRegTest 10 spender [] `shouldBe` Left (UndoTxCountMismatch 1 0)
      blockUndoChanges btcRegTest 10 spender [[coin]] `shouldBe` Left (UndoInputCountMismatch 1)
      blockUndoChanges btcRegTest 10 spender [[Utxo output 0 True, coin]] `shouldBe` Left (HeightUnknown 1 0)
      blockUndoChanges btcRegTest 10 spender undo
        `shouldBe` Right
          CoinChanges
            { spent = [(earlier, coin)],
              created = [(OutPoint (txHash spending) 0, Utxo (TxOut 100 "\x52") 10 False)]
            }

  describe "prepareBlock" $
    modifyMaxSuccess (const 50) $
      it "gives the hash of each transaction, the order of sortTxs, and the size and weight of the block" $
        property . forAll payments $ \txs -> ioProperty $ do
          let block = Block btcRegTest.genesisHeader (coinbaseTx 1 : txs)
              stripped = Block block.header (map (\tx -> Tx tx.version tx.inputs tx.outputs [] tx.locktime) block.txs)
          pb <- prepareBlock btcRegTest block
          map (.txid) pb.txs `shouldBe` map txHash block.txs
          map (.tx) pb.txs `shouldBe` block.txs
          [(i, p.tx) | (i, p) <- pb.ordered] `shouldBe` sortTxs block.txs
          pb.size `shouldBe` B.length (encode block)
          pb.weight `shouldBe` 3 * B.length (encode stripped) + B.length (encode block)
  where
    -- the column families of the chain whose keys a block adds and a revert
    -- takes out: addresses, outputs, transactions, unspent outputs,
    -- spenders and balances
    chainFamilies db = forM [0, 1, 2, 3, 4, 7] $ \i -> dump db (columnFamilies db.db !! i)
    -- the column families of the tokens: balances by address and by
    -- category, transactions and unspent outputs of the categories
    tokenFamilies db = mapM (dump db . ($ db.db)) [tokBalCF, holderCF, catTxCF, catOutCF]

-- | Transactions that spend one another and some coins, some with a
-- witness, in a random order.
payments :: Gen [Tx]
payments = do
  n <- choose (0, 20)
  seeds <- vectorOf n (choose (0, 3 :: Int))
  let coin i = OutPoint (TxHash (sha256 (encode i))) 0
      -- one of kind 0 spends the one before it, and one of kind 2 has a
      -- witness
      tx prev (i, kind) =
        Tx
          1
          [TxIn (maybe (coin i) (\p -> if kind == 0 then OutPoint (txHash p) 0 else coin i) prev) "" maxBound]
          [TxOut (fromIntegral (1000 + i)) script]
          (if kind == 2 then [["\x01\x02"]] else [])
          0
      chained _ [] = []
      chained prev (x : xs) = let t = tx prev x in t : chained (Just t) xs
  return (reverse (chained Nothing (zip [0 :: Int ..] seeds)))

-- | A block of a coinbase and one transaction that spends two coins, the
-- second of which the coinbase made.
spender :: Block
spender = Block header [spenderCoinbase, spending]
  where
    root =
      either (const (sha256 ("no root" :: B.ByteString))) id $
        buildMerkleRoot (map txHash [spenderCoinbase, spending])
    header = BlockHeader 1 "0000000000000000000000000000000000000000000000000000000000000001" root 0 0 0

-- | The coinbase of 'spender'.
spenderCoinbase :: Tx
spenderCoinbase = Tx 1 [TxIn nullOutPoint "\x01\x05" 0xffffffff] [TxOut 5000 "\x51"] [] 0

-- | The transaction of 'spender' that spends a coin of an earlier block
-- and one of the coinbase.
spending :: Tx
spending = Tx 2 [TxIn earlier "" 0, TxIn (OutPoint (txHash spenderCoinbase) 0) "" 0] [TxOut 100 "\x52"] [] 0

-- | The coin of an earlier block that 'spending' spends.
earlier :: OutPoint
earlier = OutPoint (TxHash (sha256 ("earlier" :: B.ByteString))) 3
