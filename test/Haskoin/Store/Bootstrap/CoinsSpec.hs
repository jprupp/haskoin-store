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
import Data.Word (Word64)
import Haskoin
  ( ChainFamily (..),
    OutPoint (..),
    Tx (..),
    bch,
    bchRegTest,
    btc,
    btcRegTest,
    txHash,
  )
import Haskoin.Util.Arbitrary (arbitraryTx)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Coins
import Haskoin.Store.Bootstrap.Node (commitmentAnswer)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Types (UnspentVal (..))
import Haskoin.Validation.UtxoHash (UtxoHashKind (..), rawCoinHashBytes)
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
    prop "are those that haskoin-core hashes, for each chain" $
      forAll (B.pack <$> vectorOf 32 arbitrary) $ \txid ->
        forAll (B.pack <$> (oneof [choose (0, 300), choose (65530, 65540)] >>= (`vectorOf` arbitrary))) $ \script ->
          forAll (oneof [arbitrary, arbitraryBoundedIntegral, elements [0xfc, 0xfd, 0xffff, 0x10000]]) $
            \(value :: Word64) -> property $ \index height coinbase ->
              let ours chain = coinHashBytes chain txid index value script height coinbase
                  theirs op kind = rawCoinHashBytes kind op value script height coinbase
               in case S.decode txid of
                    Left e -> counterexample e False
                    Right hash ->
                      let op = OutPoint hash index
                       in conjoin [ours Bitcoin === theirs op UtxoMuHash, ours BitcoinCash === theirs op UtxoEcmh]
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
              commitment = "11cce3062c917cc3b3c433f1583b129c279c3aa3c9d8e2c8006980288fb0f01b",
              confirmed = ByNode,
              coins = 236,
              amount = 1234567890123456789,
              txCount = 500,
              outputCount = 5000000000,
              abla = Just (92287, 16000000, 16000000)
            }
    it "reads back as it was written" $
      decodeHandOver (encodeHandOver handOver) `shouldBe` Right handOver
    it "is refused when a line is missing, or the version is another" $ do
      let bytes = encodeHandOver handOver
      decodeHandOver (C.unlines (filter (not . C.isPrefixOf "outputs") (C.lines bytes)))
        `shouldBe` Left "the hand-over has no outputs"
      decodeHandOver (encodeHandOver handOver {abla = Nothing}) `shouldBe` Right handOver {abla = Nothing}
      decodeHandOver ("haskoin-store handover 2" <> B.drop 24 bytes) `shouldBe` Left "not a hand-over of this version"
  describe "the answer of a node about its coins" $ do
    let hash = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
        block = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206" :: Text
        answer fields = Right (object fields)
    it "gives the commitment of the kind asked, in small letters" $
      commitmentAnswer "muhash" hash (answer ["bestblock" .= block, "muhash" .= ("AB12" :: Text)])
        `shouldBe` Right "ab12"
    it "refuses the answer for another block, one without the commitment, and an error" $ do
      let other = "000000000000000000f64dbed68370486f945097ba90b17e30d7bf5c43df7a60" :: Text
          isLeft = either (const True) (const False)
      commitmentAnswer "muhash" hash (answer ["bestblock" .= other, "muhash" .= ("ab" :: Text)])
        `shouldSatisfy` isLeft
      commitmentAnswer "ecmh" hash (answer ["bestblock" .= block, "muhash" .= ("ab" :: Text)])
        `shouldSatisfy` isLeft
      commitmentAnswer "muhash" hash (Left (String "no index")) `shouldSatisfy` isLeft
      commitmentAnswer "muhash" hash (Right Null) `shouldSatisfy` isLeft
