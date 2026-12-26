module Haskoin.Store.Fleet.PoolViewSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.IORef (atomicModifyIORef', readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (isJust, isNothing)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin (Address (..), Net (..), OutPoint (..), nullOutPoint, ripemd160)
import Haskoin.Store.Database.Query.Pooled (PoolReads (..))
import Haskoin.Store.Fleet.Member (viewedPool)
import Haskoin.Store.Fleet.Pool.News (Batch (..), News (..), Told (..), newsFields, readNews)
import Haskoin.Store.Fleet.PoolView
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = do
  describe "the news of the pool" $ do
    prop "reads back what it wrote" $
      forAll anyNews $
        \n -> readNews (newsFields n) === Right n
    it "refuses an entry without its kind" $
      readNews [("n", "1"), ("e", "w"), ("v", "1")] `shouldSatisfy` either (const True) (const False)
  describe "a view of the pool" $ do
    prop "follows the news to the state that they tell" $
      forAll steps $ \ts ->
        let (v, model) = follow ts
         in (v.version, v.tip, v.number) === (model.mVersion, model.mTip, fromIntegral (length ts))
    prop "may hold every address, transaction and spent transaction written since the pool was last emptied" $
      forAll steps $ \ts ->
        let (v, model) = follow ts
         in conjoin
              [ counterexample (show a) (mayHoldAddress v a) | a <- model.mAddrs
              ]
              .&&. conjoin [counterexample (show t) (mayHoldTx v t) | t <- model.mTxs <> model.mSpent]
              .&&. conjoin [counterexample (show t) (maySpendFrom v t) | t <- model.mSpent]
    it "holds nothing after the pool was emptied" $ do
      let (v, _) = follow [Wrote (batch 1 ["a1"] ["t1"] ["s1"]), Moved 2 "tip" True]
      (mayHoldAddress v "a1", mayHoldTx v "t1", maySpendFrom v "s1") `shouldBe` (False, False, False)
    it "asks for no bytes while it holds nothing" $ do
      let unread = error "The bytes were asked for"
      (mayHoldAddress start unread, mayHoldTx start unread, maySpendFrom start unread) `shouldBe` (False, False, False)
    it "does not take an entry after a gap" $
      isNothing (applyNews start "2-0" (News 2 "w" (Published 5))) `shouldBe` True
    it "does not take an entry of another word" $
      isNothing (applyNews start "1-0" (News 1 "x" (Published 5))) `shouldBe` True
    it "takes the first word of a counter that never counted, and keeps it" $ do
      let new = noView {tip = "t", synced = True}
          moved = applyNews new "1-0" (News 1 "" (Moved 0 "u" False))
          written = moved >>= \v -> applyNews v "2-0" (News 2 "w" (Wrote (batch 1 ["a1"] ["t1"] ["s1"])))
      fmap (\v -> (v.word, v.version, v.tip, v.number)) written `shouldBe` Just ("w", 1, "u", 2)
      fmap (\v -> (mayHoldAddress v "a1", mayHoldTx v "t1", maySpendFrom v "s1")) written
        `shouldBe` Just (True, True, True)
      isNothing (written >>= \v -> applyNews v "3-0" (News 3 "x" (Published 2))) `shouldBe` True
    it "does not take a first word after a gap" $
      isNothing (applyNews noView "2-0" (News 2 "w" (Published 1))) `shouldBe` True
    it "takes the next entry of its word" $
      isJust (applyNews start "1-0" (News 1 "w" (Published 5))) `shouldBe` True
    it "keeps its version after a batch that does not publish" $
      fmap (.version) (applyNews start "1-0" (News 1 "w" (Wrote (batch 9 [] [] []) {publishes = False})))
        `shouldBe` Just 3
    it "answers what it does not hold before the record of the reads of Redis is made" $ do
      let (v, _) = follow [Wrote (batch 1 ["a1"] ["t1"] ["s1"])]
          pool = viewedPool v (error "The record of the reads of Redis was made") :: PoolReads 'BtcRegTest
          h = nullOutPoint.hash
          address = PubKeyAddress (ripemd160 ("" :: ByteString)) :: Address 'BtcRegTest
      pool.summaries [address, address] `shouldReturn` [Nothing, Nothing]
      (map (fmap length) <$> pool.postings Nothing [address]) `shouldReturn` [(Nothing, 0)]
      pool.addressTxs address Nothing 10 `shouldReturn` []
      pool.addressOuts address Nothing 10 `shouldReturn` []
      pool.spentOutputs address [nullOutPoint] `shouldReturn` [False]
      pool.bodies [h] `shouldReturn` [(Nothing, IntMap.empty)]
      pool.spenders [nullOutPoint] `shouldReturn` [Nothing]
      pool.addressTokens address `shouldReturn` []
  describe "the view that a request takes" $ do
    it "is none before the listener read the pool" $ do
      w <- newViewing
      (isNothing <$> freshView w) `shouldReturn` True
    it "is the view, when it is fresh and not older than the mark" $ do
      w <- newViewing
      heard <- getMonotonicTimeNSec
      set w start {heard}
      (isJust <$> freshView w) `shouldReturn` True
      raiseMark w ("w", 3)
      (isJust <$> freshView w) `shouldReturn` True
    it "is none when a request read a newer version from Redis" $ do
      w <- newViewing
      heard <- getMonotonicTimeNSec
      set w start {heard}
      raiseMark w ("w", 4)
      (isNothing <$> freshView w) `shouldReturn` True
      -- the mark does not go back under the same word
      raiseMark w ("w", 2)
      (isNothing <$> freshView w) `shouldReturn` True
    it "is none when a request read another word from Redis" $ do
      w <- newViewing
      heard <- getMonotonicTimeNSec
      set w start {heard}
      raiseMark w ("x", 0)
      (isNothing <$> freshView w) `shouldReturn` True
    it "is none when its news are older than the freshness" $ do
      w <- newViewing
      now <- getMonotonicTimeNSec
      set w start {heard = now - freshness - 1}
      (isNothing <$> freshView w) `shouldReturn` True
    it "is none when the listener lost the news" $ do
      w <- newViewing
      heard <- getMonotonicTimeNSec
      set w start {heard, synced = False}
      (isNothing <$> freshView w) `shouldReturn` True
  where
    set w v = atomicModifyIORef' w.current (const (v, ()))
    _read w = readIORef w.current

-- | A synced view of word "w" at version 3, before any news.
start :: PoolView
start = noView {word = "w", version = 3, tip = "t", synced = True}

batch :: Integer -> [ByteString] -> [ByteString] -> [ByteString] -> Batch
batch version addresses txids spentTxs = Batch {version, publishes = True, addresses, txids, spentTxs}

-- | What the news told, as a plain model.
data Model = Model
  { mVersion :: Integer,
    mTip :: ByteString,
    mAddrs :: [ByteString],
    mTxs :: [ByteString],
    mSpent :: [ByteString]
  }

-- | The view and the model after the news, from 'start'.
follow :: [Told] -> (PoolView, Model)
follow ts = (foldl' step start (zip [1 ..] ts), foldl' model (Model 3 "t" [] [] []) ts)
  where
    step v (i, t) = case applyNews v (C.pack (show i) <> "-0") (News i "w" t) of
      Just v' -> v'
      Nothing -> error "a view that refused the next entry"
    model m = \case
      Wrote b ->
        m
          { mVersion = if b.publishes then b.version else m.mVersion,
            mAddrs = b.addresses <> m.mAddrs,
            mTxs = b.txids <> m.mTxs,
            mSpent = b.spentTxs <> m.mSpent
          }
      Published v -> m {mVersion = v}
      Moved v tip True -> Model v tip [] [] []
      Moved v tip False -> m {mVersion = v, mTip = tip}

steps :: Gen [Told]
steps = listOf anyTold

anyNews :: Gen News
anyNews = News <$> (getNonNegative <$> arbitrary) <*> bytes <*> anyTold

anyTold :: Gen Told
anyTold =
  oneof
    [ fmap Wrote $ Batch <$> version <*> arbitrary <*> listOf bytes <*> listOf bytes <*> listOf bytes,
      Published <$> version,
      Moved <$> version <*> bytes <*> arbitrary
    ]
  where
    version = getNonNegative <$> arbitrary

bytes :: Gen ByteString
bytes = B.pack <$> resize 40 (listOf arbitrary)
