-- | The tokens of Bitcoin Cash in a bootstrap: what the outputs of a chain
-- that hold tokens, and the transactions that spend them, leave in the run
-- of the tokens. That it is what the steps of the blocks leave is in
-- "Haskoin.Store.Bootstrap.EqualSpec".
module Haskoin.Store.Bootstrap.TokensSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, putByteString, runPut)
import Data.IntSet qualified as IntSet
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isNothing)
import Data.Word (Word32, Word64)
import Haskoin
  ( Address,
    KnownNetwork,
    NFToken (..),
    Net (..),
    Network,
    TokenAmount (..),
    TokenCapability (..),
    TokenData (..),
    TxHash,
    bch,
    bchRegTest,
    btcRegTest,
    encodeTokenPrefix,
    scriptToAddressBS,
  )
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Tokens
import Haskoin.Store.Database.Records (TokBalVal (..))
import Haskoin.Store.Database.Types (OutVal (..))
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.FilePath ((</>))
import Test.Hspec

category :: TxHash
category = "1111111111111111111111111111111111111111111111111111111111111111"

-- | A script that pays to a key hash of 20 bytes of this value.
payTo :: Int -> ByteString
payTo n = B.pack ([0x76, 0xa9, 0x14] <> replicate 20 (fromIntegral n) <> [0x88, 0xac])

addressOf :: Int -> Address 'BchRegTest
addressOf n = either error id (scriptToAddressBS (payTo n))

-- | A script with these tokens before it.
withTokens :: TokenData -> ByteString -> ByteString
withTokens t script = fromMaybe (error "invalid tokens") (encodeTokenPrefix t) <> script

fungible :: Word64 -> TokenData
fungible n = TokenData {category, amount = TokenAmount n, nft = Nothing}

minting :: TokenData
minting = TokenData {category, amount = TokenAmount 0, nft = Just (NFToken MintingCapability "")}

-- | The outputs of a transaction: the script of each and the number of the
-- transaction that spends it.
type Made = [(ByteString, Maybe Word32)]

-- | The tokens of a chain of one block at a height, from the outputs of its
-- transactions, of 1,000 satoshis each.
tokensAt :: (KnownNetwork n) => Network n -> Word32 -> [Made] -> IO (Tokens n)
tokensAt net height txs = tokensWith net height txs [spender | (_, spender) <- concat txs]

-- | The same with a table of spenders of its own.
tokensWith :: (KnownNetwork n) => Network n -> Word32 -> [Made] -> [Maybe Word32] -> IO (Tokens n)
tokensWith net height txs spenders =
  withSystemTempDirectory "haskoin-store-tokens" $ \dir -> do
    let tables = Tables {txs = dir </> "txs", spenders = dir </> "spenders"}
        firsts = scanl (+) 0 (map (fromIntegral . length) txs) :: [Word32]
        outputs =
          [ tokenOutput net height tx (fromIntegral at) at (isNothing spender) 1000 script
          | (at, (tx, (script, spender))) <- zip [0 ..] [(n, o) | (n, os) <- zip [0 ..] txs, o <- os]
          ]
    B.writeFile tables.txs $
      B.concat [runPut (putByteString (B.replicate 40 7) >> putBE first) | first <- zipWith const firsts txs]
    B.writeFile tables.spenders (runPut (mapM_ (\s -> putBE (fromMaybe maxBound s) >> putBE @Word32 0) spenders))
    -- in any order
    chainTokens 2 tables (reverse (catMaybes outputs))

-- | The transactions of the category, its unspent outputs, and the
-- addresses with their balances, whose count is that of the transactions.
seen :: Tokens n -> ([Int], [(Word32, Word32)], [(Address n, TokBalVal)])
seen tokens = case Map.toList tokens of
  [] -> ([], [], [])
  [(c, one)]
    | c == category ->
        ( IntSet.toList one.txs,
          Map.keys one.outputs,
          [(a, h.balance {count = fromIntegral (IntSet.size h.txs)}) | (a, h) <- Map.toList one.holders]
        )
  _ -> error "another category"

spec :: Spec
spec = do
  describe "chainTokens" $ do
    it "counts a transaction once for its category and its address, and the tokens that are left" $ do
      tokens <-
        tokensAt
          bchRegTest
          5
          [ [(payTo 9, Nothing)],
            [ (payTo 2, Nothing),
              (withTokens (fungible 100) (payTo 1), Nothing),
              (withTokens minting (payTo 1), Just 7)
            ]
          ]
      seen tokens
        `shouldBe` ( [1, 7],
                     [(1, 1)],
                     [(addressOf 1, TokBalVal {amount = 100, nfts = 0, outputs = 1, count = 2, received = 100})]
                   )
      [Map.elems c.outputs | c <- Map.elems tokens]
        `shouldBe` [[OutVal 1000 (withTokens (fungible 100) (payTo 1))]]
    it "counts what a transfer spends and pays, once for each address" $ do
      tokens <-
        tokensAt
          bchRegTest
          5
          [ [(withTokens (fungible 100) (payTo 1), Just 1)],
            [(withTokens (fungible 30) (payTo 2), Nothing), (withTokens (fungible 70) (payTo 1), Nothing)]
          ]
      seen tokens
        `shouldBe` ( [0, 1],
                     [(1, 0), (1, 1)],
                     [ (addressOf 1, TokBalVal {amount = 70, nfts = 0, outputs = 1, count = 2, received = 170}),
                       (addressOf 2, TokBalVal {amount = 30, nfts = 0, outputs = 1, count = 1, received = 30})
                     ]
                   )
    it "counts a non-fungible token that is unspent" $ do
      tokens <- tokensAt bchRegTest 5 [[(withTokens minting (payTo 1), Nothing)]]
      seen tokens
        `shouldBe` ( [0],
                     [(0, 0)],
                     [(addressOf 1, TokBalVal {amount = 0, nfts = 1, outputs = 1, count = 1, received = 0})]
                   )
    it "keeps an unspent output with tokens and no address among those of its category only" $ do
      tokens <- tokensAt bchRegTest 5 [[(withTokens (fungible 5) "\x6a", Nothing)]]
      seen tokens `shouldBe` ([0], [(0, 0)], [])
    it "stops the amount received at 2^64 - 1 when the whole supply comes in three times" $ do
      let supply = 2 ^ (63 :: Int) - 1
          receipts n = replicate n [(withTokens (fungible supply) (payTo 1), Just 9)]
          received (_, _, holders) = [b.received | (_, b) <- holders]
      received . seen <$> tokensAt bchRegTest 5 (receipts 2) `shouldReturn` [2 * supply]
      received . seen <$> tokensAt bchRegTest 5 (receipts 3) `shouldReturn` [maxBound]
    it "leaves out outputs without tokens, those of Bitcoin, and those of blocks where none may hold tokens" $ do
      let some = [[(withTokens (fungible 5) (payTo 1), Nothing)]]
      seen <$> tokensAt bchRegTest 5 [[(payTo 1, Nothing)], [("\xef", Nothing)]] `shouldReturn` ([], [], [])
      Map.size <$> tokensAt btcRegTest 5 some `shouldReturn` 0
      mapM (\height -> Map.size <$> tokensAt bch height some) [792772, 792773] `shouldReturn` [0, 1]
    it "refuses a table that does not have the spender of a spent output" $
      tokensWith bchRegTest 5 [[(withTokens (fungible 5) (payTo 1), Just 1)]] [Nothing]
        `shouldThrow` \(FileError _ why) -> why == "a spent output has no spender"
