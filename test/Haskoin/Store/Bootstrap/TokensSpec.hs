-- | The tokens of Bitcoin Cash in a bootstrap: what the transactions of
-- the chain leave in the four token indexes, as the import of the blocks
-- leaves it ("Haskoin.Store.Database.Step").
module Haskoin.Store.Bootstrap.TokensSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (toLazyByteString, word8)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin
  ( Address,
    Block (..),
    LockTime (..),
    NFToken (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    TokenAmount (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    encodeTokenPrefix,
    genesisBlock,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.Bootstrap.Tokens
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Store.Database.Types (OutVal (..), TokBalVal (..))
import Haskoin.Store.Integration.NodeFilesWriter (putCoin)
import Haskoin.Store.NodeFiles (Utxo (..))
import Test.Hspec

category :: TxHash
category = "1111111111111111111111111111111111111111111111111111111111111111"

-- | A script that pays to a key hash of 20 bytes of this value.
payTo :: Int -> ByteString
payTo n = B.pack ([0x76, 0xa9, 0x14] <> replicate 20 (fromIntegral n) <> [0x88, 0xac])

addressOf :: Int -> Address 'BchRegTest
addressOf n = either error id (scriptToAddressBS (payTo n))

-- | An output of 1,000 satoshis with these tokens, to this script.
withTokens :: TokenData -> ByteString -> TxOut
withTokens t script = TxOut (Satoshi 1000) (fromMaybe (error "invalid tokens") (encodeTokenPrefix t) <> script)

fungible :: Word -> TokenData
fungible n = TokenData {category, amount = TokenAmount (fromIntegral n), nft = Nothing}

fungible' :: Word64 -> TokenData
fungible' n = TokenData {category, amount = TokenAmount n, nft = Nothing}

minting :: TokenData
minting = TokenData {category, amount = TokenAmount 0, nft = Just (NFToken MintingCapability "")}

txOf :: Int -> [TxOut] -> Tx n
txOf n outputs =
  Tx
    { version = 2,
      inputs = [TxIn (OutPoint category (fromIntegral n)) "" (Sequence 0)],
      outputs,
      witness = [],
      locktime = LockTime 0
    }

ref :: Tx n -> TxRef
ref tx = TxRef {block = BlockRef 5 1, txid = txHash tx}

balance :: Address n -> Tokens n -> Maybe TokBalVal
balance a tokens = Map.lookup (a, category) tokens.balances

spec :: Spec
spec = do
  describe "txTokens" $ do
    let genesis =
          txOf
            0
            [ withTokens (fungible 100) (payTo 1),
              withTokens minting (payTo 1),
              TxOut (Satoshi 5) (payTo 2)
            ]
        -- the first output is still unspent, the second was spent later
        made = txTokens bchRegTest (== 0) (BlockRef 5 1) genesis [] noTokens
    it "indexes an output that makes tokens, and counts the transaction once for its address" $ do
      Set.toList made.txs `shouldBe` [(category, ref genesis)]
      made.outputs
        `shouldBe` [(category, BlockRef 5 1, OutPoint (txHash genesis) 0, OutVal 1000 (outScript genesis 0))]
      balance (addressOf 1) made
        `shouldBe` Just TokBalVal {amount = 100, nfts = 0, outputs = 1, count = 1, received = 100}
      balance (addressOf 2) made `shouldBe` Nothing
    it "counts what a transfer spends and pays, once for each address" $ do
      let transfer = txOf 1 [withTokens (fungible 30) (payTo 2), withTokens (fungible 70) (payTo 1)]
          spent = [withTokens (fungible 100) (payTo 1)]
          later = txTokens bchRegTest (const True) (BlockRef 6 2) transfer spent made
      Set.size later.txs `shouldBe` 2
      balance (addressOf 1) later
        `shouldBe` Just TokBalVal {amount = 170, nfts = 0, outputs = 2, count = 2, received = 170}
      balance (addressOf 2) later
        `shouldBe` Just TokBalVal {amount = 30, nfts = 0, outputs = 1, count = 1, received = 30}
      length later.outputs `shouldBe` 3
    it "counts a non-fungible token that is unspent" $ do
      let held = txTokens bchRegTest (const True) (BlockRef 5 1) genesis [] noTokens
      fmap (.nfts) (balance (addressOf 1) held) `shouldBe` Just 1
    it "keeps an unspent output with tokens and no address in cat-out only" $ do
      let burn = txOf 2 [withTokens (fungible 5) (B.pack [0x6a])]
          burnt = txTokens bchRegTest (const True) (BlockRef 7 1) burn [] noTokens
      (Set.size burnt.txs, length burnt.outputs, Map.size burnt.balances) `shouldBe` (1, 1, 0)
    it "stops the amount received at 2^64 - 1 when the whole supply comes in three times, however it is joined" $ do
      let supply = 2 ^ (63 :: Int) - 1
          receipt n = txOf (10 + n) [withTokens (fungible' supply) (payTo 1)]
          one n = txTokens bchRegTest (const False) (BlockRef (10 + fromIntegral n) 1) (receipt n) []
          folded = foldr one noTokens [0 .. 2]
          joined = joinTokens (one 0 noTokens) (joinTokens (one 1 noTokens) (one 2 noTokens))
          twice = joinTokens (one 0 noTokens) (one 1 noTokens)
      fmap (.received) (balance (addressOf 1) twice) `shouldBe` Just (2 * supply)
      fmap (.received) (balance (addressOf 1) folded) `shouldBe` Just maxBound
      fmap (.received) (balance (addressOf 1) joined) `shouldBe` Just maxBound
    it "leaves a transaction without tokens, and every transaction of Bitcoin, out" $ do
      let plain = txOf 3 [TxOut (Satoshi 5) (payTo 1)]
          none = txTokens bchRegTest (const True) (BlockRef 8 1) plain [TxOut (Satoshi 5) (payTo 2)] made
          bitcoin = txTokens btcRegTest (const True) (BlockRef 5 1) genesis [] noTokens
      (Set.size none.txs, length none.outputs, Map.size none.balances) `shouldBe` (1, 1, 1)
      (Set.size bitcoin.txs, length bitcoin.outputs, Map.size bitcoin.balances) `shouldBe` (0, 0, 0)
  describe "blockSpends" $ do
    let spending n count =
          (txOf n [])
            { inputs =
                [TxIn (OutPoint category i) "" (Sequence 0) | i <- [1 .. count]]
            } ::
            Tx 'BchRegTest
        coinbase = (txOf 0 [TxOut (Satoshi 5) (payTo 1)]) {inputs = [TxIn nullOutPoint "" (Sequence 0)]}
        blockOf = Block (genesisBlock @'BchRegTest).header
        coin n = Utxo {output = TxOut (Satoshi n) (payTo 3), height = 0, coinbase = False}
        undoOf :: [[Utxo]] -> ByteString
        undoOf records =
          BL.toStrict . toLazyByteString $
            word8 (fromIntegral (length records))
              <> mconcat [word8 (fromIntegral (length coins)) <> foldMap putCoin coins | coins <- records]
        spends txs = blockSpends bchRegTest (blockOf txs)
        two = [coinbase, spending 1 2, spending 2 1]
        lists = [[coin 1, coin 2], [coin 3]]
    it "gives each transaction the outputs that it spends, and none to the coinbase" $ do
      spends two (Just (undoOf lists)) `shouldBe` Right ([] : lists)
      spends [coinbase] (Just (undoOf [])) `shouldBe` Right [[]]
    it "needs no undo record for a block that spends nothing, and refuses to do without one for another" $ do
      spends [coinbase] Nothing `shouldBe` Right [[]]
      spends two Nothing `shouldSatisfy` isLeft
    it "refuses an undo record with a transaction or a coin more or less"
      $ forM_
        [[], take 1 lists, lists <> [[]], [[coin 1], [coin 3]], [[coin 1, coin 2], [coin 3, coin 4]], reverse lists]
      $ \wrong ->
        spends two (Just (undoOf wrong)) `shouldSatisfy` isLeft
    it "refuses an undo record that is cut" $
      spends two (Just (B.dropEnd 1 (undoOf lists))) `shouldSatisfy` isLeft
  where
    outScript tx i = (tx.outputs !! i).script
