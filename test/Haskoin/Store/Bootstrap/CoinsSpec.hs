-- | The records of the coins, and the answer of a node about its coins:
-- what a bootstrap writes and reads back.
module Haskoin.Store.Bootstrap.CoinsSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson (Value (..), object, (.=))
import Data.Bifunctor (first)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, byteString, toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise (decode, encode, getBE, putBE, runGet, runPut)
import Data.List (sort)
import Data.Text (Text)
import Data.Word (Word32)
import Haskoin
  ( Address (..),
    Net (..),
    OutPoint (..),
    bchRegTest,
    btcRegTest,
  )
import Haskoin.Bitcoind.Rpc (CoinSetHash (..), RpcError (..), readCoinSetInfo)
import Haskoin.Store.Bootstrap.Coins
import Haskoin.Store.Bootstrap.Node (coinsAnswer)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Types (AddrOutKey (..), OutVal (..), UnspentVal (..))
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

-- | The bytes of a coin in a bucket file, written with a builder: what
-- 'decodeCoins' reads, and 'coinRecordBytes' must write.
encodeCoin :: CoinRecord -> Builder
encodeCoin c =
  byteString c.key
    <> word32BE c.height
    <> word32BE c.position
    <> word64BE c.value
    <> word32BE (fromIntegral (B.length c.script))
    <> byteString c.script

spec :: Spec
spec = do
  describe "the records of the coins" $ do
    prop "read back as they were written" $
      forAll (listOf coin) $
        \coins -> decodeCoins (encoded coins) === Just coins
    prop "are refused when the bytes end inside a record" $
      forAll (listOf1 coin) $ \coins ->
        forAll (choose (1, 55)) $ \cut ->
          let bytes = encoded coins in decodeCoins (B.take (B.length bytes - cut) bytes) === Nothing
    it "read back a coin of an empty script and the largest numbers, and refuse it cut short or with more" $ do
      let c = CoinRecord (B.replicate 36 0xff) maxBound maxBound maxBound ""
      decodeCoins (encoded [c, c]) `shouldBe` Just [c, c]
      decodeCoins (B.take 55 (encoded [c])) `shouldBe` Nothing
      decodeCoins (encoded [c] <> B.replicate 10 0) `shouldBe` Nothing
      decodeCoins "" `shouldBe` Just []
    it "go to the first and last buckets at the least and greatest keys" $
      forM_ [1, 2, 4096] $ \buckets ->
        map (bucketOf buckets) [B.replicate 36 0, B.replicate 36 0xff] `shouldBe` [0, buckets - 1]
    prop "go to buckets in the order of their keys" $
      forAll (choose (1, 4096)) $ \buckets ->
        forAll (listOf (B.pack <$> vectorOf 36 arbitrary)) $ \keys ->
          let placed = map (bucketOf buckets) (sort keys)
           in conjoin [placed === sort placed, property (all (\b -> b >= 0 && b < buckets) placed)]
    it "plans a bucket for each 400,000 coins, and 4,096 at most" $
      map bucketsFor [0, 399999, 400000, 160000000, maxBound `div` 2] `shouldBe` [1, 1, 2, 401, 4096]
    it "plans the tasks of a step from its memory, one at least" $
      map (loadAtOnce 24) [0, 6 * 1024 * 1024 * 1024, 64 * 1024 * 1024 * 1024] `shouldBe` [1, 12, 24]
  describe "the row of addr-out of a coin, written with no builder" $
    prop "is the size, the key, the size and the value that the encoders give" $
      forAll coin $ \c -> forAll (B.pack <$> vectorOf 20 arbitrary) $ \hash ->
        let address = PubKeyAddress (either error id (decode hash)) :: Address 'BtcRegTest
            key = encode (AddrOutKey address (BlockRef c.height c.position) (OutPoint txid index))
            txid = either error id (decode (B.take 32 c.key))
            index = either error id (runGet (getBE @Word32) (B.take 4 (B.drop 32 c.key)))
            value = encode (OutVal c.value c.script)
            withSize b = runPut (putBE (fromIntegral (B.length b) :: Word32)) <> b
         in addrOutRowBytes (encode address) c === withSize key <> withSize value
  describe "the bytes of a coin, written with no builder" $ do
    prop "are those of encodeCoin in a bucket file" $
      forAll coin $
        \c -> coinRecordBytes c === encoded [c]
    prop "are those of the value of the coin in the database" $
      forAll coin $ \c ->
        unspentValBytes c
          === encode
            UnspentVal
              { block = BlockRef {height = c.height, position = c.position},
                value = c.value,
                script = c.script
              }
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
