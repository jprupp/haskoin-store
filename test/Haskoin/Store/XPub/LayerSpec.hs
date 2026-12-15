-- | The chain layer of an xpub ("Haskoin.Store.XPub.Layer"): that the pool
-- laid over a layer gives what a scan of the database with the pool gives,
-- that an entry reads back as it was written, and the expiry of its entries.
module Haskoin.Store.XPub.LayerSpec (spec) where

import Control.Monad (forM_, void)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Functor.Identity (Identity (..))
import Data.HashSet qualified as HashSet
import Data.IntSet qualified as IntSet
import Data.List (sort)
import Data.Maybe (isJust)
import Data.Word (Word32)
import Database.Redis qualified as Redis
import Haskoin (Address (..), ripemd160)
import Haskoin.Store.Common (scanXPubBals)
import Haskoin.Store.Data (Balance (..), XPubBal (..), zeroBalance)
import Haskoin.Store.Database.Query.Pooled (applySummary)
import Haskoin.Store.Database.Types (MemSummary (..))
import Haskoin.Store.Fleet.Redis (FleetKeys (..))
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.XPub.Layer
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = do
  describe "the pool over the chain layer of an xpub" $ do
    it "gives the balances that a scan of the chain with the pool gives" $
      property $ \w ->
        let l = layerAt w
         in runIdentity (layered (Identity . sums w) (Identity . both w) l (rest 0 l.external) (rest 1 l.change))
              === runIdentity (scanXPubBals (Identity . both w) w.igap w.gap (chain 0) (chain 1))
    -- the tests that end in @`seq` True@ force the list that the layer gives:
    -- a read that the layer should not make raises an error
    it "reads from the database only addresses that the layer has not" $
      property $ \w ->
        let l = layerAt w
            known = HashSet.fromList (map (.address) (l.external <> l.change))
            checked as
              | any (`HashSet.member` known) as = error "an address of the layer was read again"
              | otherwise = Identity (both w as)
         in length (runIdentity (layered (Identity . sums w) checked l (rest 0 l.external) (rest 1 l.change))) `seq`
              True
    it "asks the pool once, about the addresses of the layer" $
      property $ \w ->
        let l = layerAt w
            asked as
              | as == map (.address) (l.external <> l.change) = Identity (sums w as)
              | otherwise = error "the pool was asked about other addresses"
         in length (runIdentity (layered asked (Identity . both w) l (rest 0 l.external) (rest 1 l.change))) `seq` True
  describe "the chain layer of an xpub at a later block, from that of an earlier one" $ do
    it "is the layer that a scan of the chain at the later block gives" $
      property $ \w extra ->
        let l = layerAt w
            touched = HashSet.union (later w) (members extra [])
         in layerOf
              (B.replicate 32 2)
              w.igap
              w.gap
              ( runIdentity
                  ( advanced
                      (`HashSet.member` touched)
                      (Identity . inChain (withBlocks w))
                      l
                      (rest 0 l.external)
                      (rest 1 l.change)
                  )
              )
              === Just (layerOn (B.replicate 32 2) (withBlocks w))
    it "reads only the addresses that the blocks touched and those that the old layer has not" $
      property $ \w ->
        let l = layerAt w
            known = HashSet.fromList (map (.address) (l.external <> l.change))
            checked as
              | any (\a -> HashSet.member a known && not (HashSet.member a (later w))) as =
                  error "an address that no block touched was read again"
              | otherwise = Identity (inChain (withBlocks w) as)
         in length
              ( runIdentity
                  (advanced (`HashSet.member` later w) checked l (rest 0 l.external) (rest 1 l.change))
              )
              `seq` True
  describe "an entry of the cache of xpubs" $ do
    it "reads back as the layer that was written" $
      property $
        \w -> let l = layerAt w in decodeLayer (encodeLayer l) === Right l
    it "is no layer with a byte less or a byte more" $
      property $ \w ->
        let e = encodeLayer (layerAt w)
         in either (const True) (const False) (decodeLayer (B.init e))
              .&&. either (const True) (const False) (decodeLayer (e <> "\0"))
    it "is no layer in another format" $
      property $ \w ->
        let e = encodeLayer (layerAt w)
         in either (const True) (const False) (decodeLayer (B.cons 2 (B.tail e)))
    it "is not made of a scan whose indices have a hole, nor of a hash that is not one" $ do
      let bal m n = XPubBal {path = [m, n], balance = zeroBalance (fakeAddr m n)}
      layerOf block 20 20 [bal 0 0, bal 0 1, bal 1 0] `shouldSatisfy` isJust
      layerOf block 20 20 [bal 0 0, bal 0 2] `shouldBe` Nothing
      layerOf block 20 20 [bal 1 1] `shouldBe` Nothing
      layerOf (B.take 31 block) 20 20 [bal 0 0] `shouldBe` Nothing
  describe "the cache of xpubs, in a Valkey" $
    sequential $
      aroundAll withRedis $ do
        it "gives back the entry that was put, and none for a key never put" $ \(conn, fresh) -> do
          keys <- fresh
          let l = ofSize 7
          put conn keys.prefix "a" l `shouldReturn` True
          (fmap decodeLayer <$> got conn keys.prefix "a") `shouldReturn` Just (Right l)
          got conn keys.prefix "b" `shouldReturn` Nothing
        it "never writes the layer of a block again" $ \(conn, fresh) -> do
          keys <- fresh
          put conn keys.prefix "a" (ofSize 7) `shouldReturn` True
          -- what is offered for a block whose layer is there is not taken
          put conn keys.prefix "a" (ofSize 3) `shouldReturn` True
          (fmap decodeLayer <$> got conn keys.prefix "a") `shouldReturn` Just (Right (ofSize 7))
        it "keeps the layers of the last blocks written of a key, each under its block" $ \(conn, fresh) -> do
          keys <- fresh
          let at n = layerOfSize (B.replicate 32 n) (fromIntegral n)
              blocks = [1 .. fromIntegral layersKept + 1]
              written n = Written {height = 100 + fromIntegral n, block = B.replicate 32 n}
          forM_ blocks $ \n -> layerPut conn keys.prefix "a" (100 + fromIntegral n) (at n) `shouldReturn` True
          -- the first one written went, and the others are as they were put
          layerGet conn keys.prefix "a" (B.replicate 32 1) `shouldReturn` (Nothing, map written (drop 1 blocks))
          forM_ (drop 1 blocks) $ \n -> do
            (fmap decodeLayer . fst <$> layerGet conn keys.prefix "a" (B.replicate 32 n))
              `shouldReturn` Just (Right (at n))
            (fmap decodeLayer <$> layerFetch conn keys.prefix "a" (B.replicate 32 n))
              `shouldReturn` Just (Right (at n))
          -- they are one key of the cache
          kept conn keys.prefix `shouldReturn` [keys.prefix <> "xl:a"]
        it "gives an entry an expiry at its first layer, and sets it again at each later put" $ \(conn, fresh) -> do
          keys <- fresh
          let key = keys.prefix <> "xl:a"
              ttl = Redis.runRedis conn (Redis.pttl key) >>= either (fail . show) pure
              shorten = Redis.runRedis conn (Redis.pexpire key 100000) `shouldReturn` Right True
              renewed = (\t -> t > 100000 && t <= 1000 * fromIntegral layerExpiry) <$> ttl
          put conn keys.prefix "a" (ofSize 3) `shouldReturn` True
          renewed `shouldReturn` True
          -- the layer of a later block
          shorten
          layerPut conn keys.prefix "a" 101 (layerOfSize (B.replicate 32 8) 3) `shouldReturn` True
          renewed `shouldReturn` True
          -- a layer that is there already: another store wrote it
          shorten
          layerPut conn keys.prefix "a" 101 (layerOfSize (B.replicate 32 8) 3) `shouldReturn` True
          renewed `shouldReturn` True
        it "keeps the expiry of an entry when its heads are put, and reads without renewing it" $ \(conn, fresh) -> do
          keys <- fresh
          let key = keys.prefix <> "xl:a"
              ttl = Redis.runRedis conn (Redis.pttl key) >>= either (fail . show) pure
          put conn keys.prefix "a" (ofSize 3) `shouldReturn` True
          Redis.runRedis conn (Redis.pexpire key 100000) `shouldReturn` Right True
          headsPut conn keys.prefix "a" block "heads" `shouldReturn` True
          void (layerGet conn keys.prefix "a" block)
          (\t -> t > 0 && t <= 100000) <$> ttl `shouldReturn` True
  where
    block = B.replicate 32 7
    ofSize = layerOfSize block
    layerOfSize b n =
      Layer
        { block = b,
          initGap = 20,
          gap = 20,
          external = [zeroBalance (fakeAddr 0 i) | i <- [0 .. n - 1]],
          change = []
        }
    kept conn prefix = sort . either (error . show) id <$> Redis.runRedis conn (Redis.keys (prefix <> "xl:*"))
    put conn prefix k = layerPut conn prefix k 100
    got conn prefix k = fst <$> layerGet conn prefix k block

-- | A wallet: its gaps, the indices that the chain uses in its external and
-- change addresses, and those that the pool pays.
data Wallet = Wallet
  { igap :: Word32,
    gap :: Word32,
    ext :: [Int],
    chg :: [Int],
    poolExt :: [Int],
    poolChg :: [Int]
  }
  deriving (Show)

instance Arbitrary Wallet where
  arbitrary = do
    igap <- choose (0, 30)
    gap <- choose (1, 40)
    let used = fmap (IntSet.toList . IntSet.fromList) . listOf $ frequency [(4, choose (0, 40)), (1, choose (0, 150))]
        few =
          fmap (IntSet.toList . IntSet.fromList) . resize 4 . listOf $
            frequency [(4, choose (0, 60)), (1, choose (0, 200))]
    Wallet igap gap
      <$> oneof [return [], used]
      <*> oneof [return [], used]
      <*> oneof [return [], few]
      <*> oneof [return [], few]

fakeAddr :: Word32 -> Word32 -> Address
fakeAddr m n = PubKeyAddress (ripemd160 (C8.pack (show (m, n))))

chain :: Word32 -> [(Word32, Address)]
chain m = [(n, fakeAddr m n) | n <- [0 ..]]

-- | The addresses of a chain after those that a layer has.
rest :: Word32 -> [Balance] -> [(Word32, Address)]
rest m known = drop (length known) (chain m)

members :: [Int] -> [Int] -> HashSet.HashSet Address
members ext chg =
  HashSet.fromList ([fakeAddr 0 (fromIntegral n) | n <- ext] <> [fakeAddr 1 (fromIntegral n) | n <- chg])

-- | The addresses that later blocks pay: those of the indices of the pool,
-- taken as blocks here.
later :: Wallet -> HashSet.HashSet Address
later w = members w.poolExt w.poolChg

-- | A wallet once those blocks are in its chain.
withBlocks :: Wallet -> Wallet
withBlocks w = w {ext = w.ext <> w.poolExt, chg = w.chg <> w.poolChg}

-- | The balances of the chain: a used address has one transaction.
inChain :: Wallet -> [Address] -> [Balance]
inChain w = map f
  where
    used = members w.ext w.chg
    f a
      | a `HashSet.member` used = (zeroBalance a) {confirmed = 9, utxo = 1, txs = 1, received = 9}
      | otherwise = zeroBalance a

-- | What the pool does at each address: it pays those of its indices.
sums :: Wallet -> [Address] -> [Maybe MemSummary]
sums w = map f
  where
    paid = members w.poolExt w.poolChg
    f a
      | a `HashSet.member` paid =
          Just MemSummary {txs = 1, paid = 4, paidCount = 1, spent = 0, spentCount = 0, both = 0, bothCount = 0}
      | otherwise = Nothing

-- | The balances of the chain with the pool applied.
both :: Wallet -> [Address] -> [Balance]
both w as = zipWith (\c -> maybe c (applySummary c)) (inChain w as) (sums w as)

-- | The chain layer of a wallet: what a scan of the chain alone finds.
layerAt :: Wallet -> Layer
layerAt = layerOn (B.replicate 32 1)

-- | The chain layer of a wallet at a block.
layerOn :: B.ByteString -> Wallet -> Layer
layerOn b w =
  case layerOf b w.igap w.gap (runIdentity (scanXPubBals (Identity . inChain w) w.igap w.gap (chain 0) (chain 1))) of
    Just l -> l
    Nothing -> error "a scan that makes no layer"
