-- | The records of the coins, the file of the hand-over, and the answer
-- of a node about its coins: what a bootstrap writes and reads back.
module Haskoin.Store.Bootstrap.CoinsSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.ByteString qualified as B
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as BL
import Data.List (sort)
import Data.Serialize qualified as S
import Data.Text (Text)
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Haskoin
  ( Tx (..),
    bch,
    bchRegTest,
    btc,
    btcRegTest,
    txHash,
  )
import Haskoin.Util.Arbitrary (arbitraryTx)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Coins
import Haskoin.Store.Bootstrap.Node (coinsAnswer)
import Haskoin.Bitcoind.Rpc (CoinSetHash (..), RpcError (..), readCoinSetInfo)
import Data.Bifunctor (first)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Types (UnspentVal (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

-- | A coin with a key of 36 bytes and a script of up to 300.
coin :: Gen CoinRecord
coin = do
  key <- B.pack <$> vectorOf 36 arbitrary
  script <- B.pack <$> (choose (0, 300) >>= (`vectorOf` arbitrary))
  CoinRecord key <$> arbitrary <*> arbitrary <*> arbitrary <*> pure script

encoded :: [CoinRecord] -> B.ByteString
encoded = BL.toStrict . toLazyByteString . foldMap encodeCoin

spec :: Spec
spec = do
  describe "the records of the coins" $ do
    prop "read back as they were written" $
      forAll (listOf coin) $ \coins -> decodeCoins (encoded coins) === Just coins
    prop "are refused when the bytes end inside a record" $
      forAll (listOf1 coin) $ \coins ->
        forAll (choose (1, 55)) $ \cut ->
          let bytes = encoded coins in decodeCoins (B.take (B.length bytes - cut) bytes) === Nothing
    prop "go to buckets in the order of their keys" $
      forAll (choose (1, 4096)) $ \buckets ->
        forAll (listOf (B.pack <$> vectorOf 36 arbitrary)) $ \keys ->
          let placed = map (bucketOf buckets) (sort keys)
           in conjoin [placed === sort placed, property (all (\b -> b >= 0 && b < buckets) placed)]
    it "plans a bucket for each 400,000 coins, and 4,096 at most" $
      map bucketsFor [0, 399999, 400000, 160000000, maxBound `div` 2] `shouldBe` [1, 1, 2, 401, 4096]
    it "plans the tasks of a step from its memory, one at least" $ do
      map (extractAtOnce 24) [0, 512 * 1024 * 1024, 6 * 1024 * 1024 * 1024, 64 * 1024 * 1024 * 1024]
        `shouldBe` [1, 1, 12, 24]
      map (loadAtOnce 24) [0, 6 * 1024 * 1024 * 1024, 64 * 1024 * 1024 * 1024] `shouldBe` [1, 12, 24]
  describe "the bytes of a coin, written with no builder" $ do
    prop "are those of encodeCoin in a bucket file" $
      forAll coin $ \c -> coinRecordBytes c === encoded [c]
    prop "are those of the value of the coin in the database" $
      forAll coin $ \c ->
        unspentValBytes c
          === S.encode
            UnspentVal
              { block = BlockRef {height = c.height, position = c.position},
                value = c.value,
                script = c.script
              }
  describe "rawTx" $ do
    prop "gives the id and the outputs that haskoin-core decodes, with a witness or without" $
      forAll (oneof [arbitraryTx btc, arbitraryTx bch]) $ \tx ->
        rawTx (runPutS (serialize tx)) === Just (txHash tx, tx.outputs)
    prop "refuses a transaction that is cut, or has bytes after it" $
      forAll (arbitraryTx btc) $ \tx ->
        let bytes = runPutS (serialize tx)
         in conjoin [rawTx (B.init bytes) === Nothing, rawTx (bytes <> "\0") === Nothing]
  describe "isCoin" $ do
    it "leaves out what can never be spent, as the nodes do" $ do
      isCoin btcRegTest "\x6a\x04test" `shouldBe` False
      isCoin btcRegTest (B.replicate 10001 0x51) `shouldBe` False
      isCoin btcRegTest (B.replicate 10000 0x51) `shouldBe` True
      isCoin btcRegTest "" `shouldBe` True
    it "looks at the script after a valid token prefix on Bitcoin Cash, and nowhere else" $ do
      -- ef, a category of 32 bytes, flags 0x10 (an amount), the amount 1
      let prefix = B.singleton 0xef <> B.replicate 32 7 <> B.pack [0x10, 1]
      isCoin bchRegTest (prefix <> "\x6a") `shouldBe` False
      isCoin bchRegTest (prefix <> "\x51") `shouldBe` True
      isCoin btcRegTest (prefix <> "\x6a") `shouldBe` True
      -- no valid prefix: the bytes are the script, which starts with ef
      isCoin bchRegTest (B.singleton 0xef <> "\x6a") `shouldBe` True
  describe "the hand-over" $ do
    let handOver =
          HandOver
            { network = "btcreg",
              height = 140,
              hash = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206",
              confirmed = ByNode,
              coins = 236,
              amount = 1234567890123456789,
              txCount = 500,
              outputCount = 5000000000
            }
    it "reads back as it was written" $
      decodeHandOver (encodeHandOver handOver) `shouldBe` Right handOver
    it "is refused when a line is missing, or the version is another" $ do
      let bytes = encodeHandOver handOver
      decodeHandOver (C.unlines (filter (not . C.isPrefixOf "outputs") (C.lines bytes)))
        `shouldBe` Left "the hand-over has no outputs"
      decodeHandOver (encodeHandOver handOver {confirmed = Unconfirmed})
        `shouldBe` Right handOver {confirmed = Unconfirmed}
      decodeHandOver ("haskoin-store handover 1" <> B.drop 24 bytes) `shouldBe` Left "not a hand-over of this version"
  describe "the answer of a node about its coins" $ do
    let hash = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
        block = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206" :: Text
        -- the answer as the node writes it, read by the reader of
        -- haskoin-core, as the bootstrap reads it
        answer fields =
          first RpcMalformed (readCoinSetInfo NoCoinSetHash (object (("height" .= (140 :: Int)) : fields)))
    it "gives the count of the coins and their amount in satoshis, exactly" $ do
      coinsAnswer hash (answer ["bestblock" .= block, "txouts" .= (236 :: Int), "total_amount" .= Number 12.3456789])
        `shouldBe` Right (236, 1234567890)
      coinsAnswer hash (answer ["bestblock" .= block, "txouts" .= (0 :: Int), "total_amount" .= Number 0])
        `shouldBe` Right (0, 0)
      -- the largest amount there can be, 21 million coins
      coinsAnswer hash (answer ["bestblock" .= block, "txouts" .= (1 :: Int), "total_amount" .= Number 21000000])
        `shouldBe` Right (1, 2100000000000000)
    it "refuses the answer for another block, one without the count, a part of a satoshi, and an error" $ do
      let other = "000000000000000000f64dbed68370486f945097ba90b17e30d7bf5c43df7a60" :: Text
          isLeft = either (const True) (const False)
          counted b n a = answer ["bestblock" .= (b :: Text), "txouts" .= (n :: Int), "total_amount" .= Number a]
      coinsAnswer hash (counted other 1 1) `shouldSatisfy` isLeft
      coinsAnswer hash (answer ["bestblock" .= block, "total_amount" .= Number 1]) `shouldSatisfy` isLeft
      coinsAnswer hash (counted block 1 0.000000001) `shouldSatisfy` isLeft
      coinsAnswer hash (counted block (-1) 1) `shouldSatisfy` isLeft
      coinsAnswer hash (Left (RpcNodeError (-8) "no index")) `shouldSatisfy` isLeft
      coinsAnswer hash (first RpcMalformed (readCoinSetInfo NoCoinSetHash Null)) `shouldSatisfy` isLeft
