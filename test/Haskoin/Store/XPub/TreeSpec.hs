-- | The tree of an xpub ("Haskoin.Store.XPub.Tree"): that it holds what a
-- scan of the chain finds, that a tree advanced from an earlier block is
-- the one built from nothing, and what the script does with trees in
-- Valkey.
module Haskoin.Store.XPub.TreeSpec (spec) where

import Control.Concurrent.MVar (readMVar)
import Control.Monad (forM, forM_)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Bytewise (encode)
import Data.Functor.Identity (Identity (..))
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IntSet qualified as IntSet
import Data.List (nub, sort, sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NonEmpty
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing)
import Data.Word (Word32, Word64)
import Database.Redis qualified as Redis
import Haskoin (Address (..), Net (..), Satoshi (..), btc, ripemd160, xPubImport)
import Haskoin.Store.Common (scanXPubBals)
import Haskoin.Store.Data (Balance (..), DeriveType (..), XPubBal (..), XPubSpec (..), zeroBalance)
import Haskoin.Store.Database.Types (Entry (..), entryOf)
import Haskoin.Store.Fleet.Redis (FleetKeys (..), Pin (..), TipMoved (..), newPin, pinAt)
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.XPub.Tree
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = do
  describe "the id of a key in the cache" $
    it "is as it was: 16 bytes of the hash of the key, its kind and the two gaps of four bytes each" $ do
      let key = maybe (error "not an extended public key") id (xPubImport btc xpub)
          xpub =
            "xpub68Gmy5EdvgibQVfPdqkBBCHxA5htiqg55crXYuXoQRKfDBFA1WEj"
              <> "WgP6LHhwBZeNK1VTsfTFUHCdrfp1bgwQ9xv5ski8PX9rL2dZXvgGDnw"
      layerId 20 20 (XPubSpec key DeriveNormal) `shouldBe` "dc07b4ab78c0f5d2202261406639f16f"
      layerId 0x01020304 0x0a0b0c0d (XPubSpec key DeriveP2WPKH) `shouldBe` "474a3f0544b6783eb8728cd6f1737afa"
  describe "the tree of an xpub" $ do
    it "holds the balances and heads that a scan of the chain finds" $
      property $ \w ->
        let t = treeOf (state w)
            scan =
              fromMaybe (error "a scan with no most that passed it") . runIdentity $
                scanXPubBals (Identity . balances (state w)) w.igap w.gap 0 (chain 0) (chain 1)
            onChain m = [b.balance | b <- scan, take 1 b.path == [m]]
            slots m = slotsOfChain t m
         in (map (.balance) (slots 0), map (.balance) (slots 1)) === (onChain 0, onChain 1)
              .&&. map (.entries) (slots 0 <> slots 1)
                === heads (state w) (map (.address) (onChain 0 <> onChain 1))
              .&&. (chainSummary t.root.external).confirmed === sum (map (.confirmed.get) (onChain 0))
    it "advanced from an earlier block, is the tree built at the later block" $
      property $ \w ->
        let o = advanced w (touchedBy w)
         in fmap (\x -> (x.tree.rootName, x.tree.root)) o
              === Right ((treeOf (later w)).rootName, (treeOf (later w)).root)
    it "moves a cut when a block uses an address of the last gap" $ do
      let w = Wallet {igap = 20, gap = 32, ext = [0], chg = [], newExt = [30], newChg = [2]}
      fmap (\o -> (o.tree.root.external.cut, o.tree.root.change.cut)) (advanced w (touchedBy w))
        `shouldBe` Right (63, 35)
      fmap (.tree.rootName) (advanced w (touchedBy w)) `shouldBe` Right (treeOf (later w)).rootName
    it "keeps its root name, and sends nothing, for a key that no block touched" $
      property $ \w ->
        let o = advanced w {newExt = [], newChg = []} (const False)
         in fmap (\x -> (x.tree.rootName, length x.send)) o === Right ((treeOf (state w)).rootName, 0)
  describe "the ranges of an xpub" $ do
    it "counts each transaction of a range once, by what it does to the key, as a join of its histories does" $
      property $
        \(Txs txs) -> rangesOf 3 (placedOf txs) === bruteRanges 3 txs
    it "counts a transaction that pays one address and takes as much from another, at the edges of ranges" $ do
      -- 7 is in range 0, 8 and 9 in range 1; 8 pays 9 to index 3 and
      -- takes 5 from index 70 and 4 from change 0, with a fee of 8 (as
      -- 'feeOf' gives it): received, by its fee; 9 takes 9 from index 70
      -- with a fee of 9: neither received nor sent
      let txs = [(7, [((0, 3), 9, 0)]), (8, [((0, 3), 9, 0), ((0, 70), 0, 5), ((1, 0), 0, 4)]), (9, [((0, 70), 0, 9)])]
          range k d r s n e c = Range k d r s 0 n (IntSet.fromList e) (IntSet.fromList c)
      rangesOf 3 (placedOf txs) `shouldBe` [range 1 2 1 0 (-9) [3, 70] [0], range 0 1 1 0 9 [3] []]
      rangesOf 3 (placedOf txs) `shouldBe` bruteRanges 3 txs
    it "writes the indices of a range in the shorter form, which reads back as they were" $
      property $ \(is :: [NonNegative Int]) ->
        let m = IntSet.fromList [n `mod` 100_000 | NonNegative n <- is]
         in decodeMarks (encodeMarks m) === Right m
    it "writes groups of 64 ranges counted from the oldest, which read back as they were" $
      property $ \(Txs txs) ->
        let rs = rangesOf 0 (placedOf txs)
            gs = groupsOf rs
            -- the indices are decoded when used: compare them whole
            whole x = (x, x.external, x.change)
            root = (treeOf (state small2)).root {ranges = Built (map fst gs)}
         in map (length . ok . decodeGroup . snd) (drop 1 gs) === map (const 64) (drop 1 gs)
              .&&. map whole (concatMap (ok . decodeGroup . snd) gs) === map whole rs
              .&&. map ((.distinct) . fst) gs === map (sum . map (.distinct) . ok . decodeGroup . snd) gs
              .&&. decodeRoot (encodeRoot root) === Right root
    it "has no ranges built from nothing, and keeps none through an advance" $
      property $ \w ->
        (treeOf (state w)).root.ranges === NotBuilt
          .&&. fmap (.tree.root.ranges) (advanced w (touchedBy w)) === Right NotBuilt
    it "keeps built ranges through an advance as a build at the later block counts them" $
      property $ \w ->
        let t = withRanges (state w) (treeOf (state w))
            o = ok (advanceOf (state w) (later w) t)
            want = withRanges (later w) (treeOf (later w))
            -- an address that the new cuts bring in, with a transaction of
            -- before: the old ranges do not count it
            brought = drop (length t.external) o.tree.external <> drop (length t.change) o.tree.change
            revealed = any (\a -> HashMap.member a (state w).numbers) brought
            groups = case o.tree.root.ranges of
              Built gs -> map (.name) gs
              NotBuilt -> []
         in if revealed
              then o.tree.root.ranges === NotBuilt
              else
                o.tree.root === want.root
                  .&&. conjoin [HashMap.member n o.tree.fields || HashMap.member n t.fields | n <- groups]
    it "drops the ranges when a cut brings in an address paid before" $ do
      -- 40 is past the cut of 33; 30 moves it to 63
      let w = Wallet {igap = 20, gap = 32, ext = [0, 40], chg = [], newExt = [30], newChg = []}
          t = withRanges (state w) (treeOf (state w))
      t.root.ranges `shouldNotBe` NotBuilt
      fmap (.tree.root.ranges) (advanceOf (state w) (later w) t) `shouldBe` Right NotBuilt
  describe "the trees of an xpub in Valkey" $
    aroundAll withRedis $ do
      it "puts the ranges in place of the root of a block, keeps them through advances, and sweeps the old" $
        \(conn, fresh) -> do
          -- a key with one group of ranges, and one with three
          let long =
                (state big) {numbers = HashMap.insertWith (<>) (fakeAddr 0 0) [1400, 1399 .. 201] (state big).numbers}
          length (groupNames (withRanges long (treeOf long)).root) `shouldBe` 3
          forM_ [state big, long] $ \s0 -> do
            keys <- fresh
            let key = treeKey keys.prefix "k"
                s1 = touch s0 [3, 70] [1]
                s2 = touch s1 [10] []
                a0 = treeOf s0
                b0 = withRanges s0 a0
                groupsOfRoot t = [(n, b) | n <- groupNames t.root, Just b <- [HashMap.lookup n t.fields]]
                step s s' b = do
                  Just (rn, nodes) <- treeNodes conn keys.prefix "k" (block b)
                  fmap ok $
                    advance
                      s.igap
                      s.gap
                      (\a -> HashMap.lookup a s.numbers /= HashMap.lookup a s'.numbers)
                      (return . balances s')
                      (return . heads s')
                      (treePages conn keys.prefix "k" (block b))
                      Upkeep {bits = 3, from = nextOf s, entriesFrom = \lo -> return . entriesAt s' lo}
                      (map snd (chain 0))
                      (map snd (chain 1))
                      (ok (oldOf rn nodes))
            treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll a0) `shouldReturn` Stored
            treeRanges conn keys.prefix "k" (block 10) a0.rootName b0.root (groupsOfRoot b0) `shouldReturn` True
            treeRanges conn keys.prefix "k" (block 10) a0.rootName b0.root (groupsOfRoot b0) `shouldReturn` False
            [Right f] <- readAt conn keys.prefix (block 10) (Newest 5 Nothing) False ["k"] []
            fmap (.root) f.keyRead `shouldBe` Just b0.root
            o1 <- step s0 s1 10
            o1.tree.root `shouldBe` (withRanges s1 (treeOf s1)).root
            treePut conn keys.prefix "k" 2 60 11 (block 11) o1 `shouldReturn` Stored
            o2 <- step s1 s2 11
            o2.tree.root `shouldBe` (withRanges s2 (treeOf s2)).root
            treePut conn keys.prefix "k" 2 60 12 (block 12) o2 `shouldReturn` Stored
            unreachable conn key `shouldReturn` []
            fields <- hash conn key
            [n | Name n <- groupNames o2.tree.root, isNothing (lookup ("n" <> n) fields)] `shouldBe` []
      it "reads as many pages as the addresses asked need, whatever the size of the key" $ \(conn, fresh) -> do
        keys <- fresh
        -- the newest transactions at the last addresses: the pages of p
        -- addresses are the last p / 64, for 1,024 addresses as for 16,384
        forM_ [1024, 16384] $ \n -> do
          let i = C8.pack (show n)
              nums =
                HashMap.fromList $
                  [(fakeAddr 0 a, [fromIntegral a + 100]) | a <- [0 .. n - 1]]
                    <> [(fakeAddr 1 a, [fromIntegral a + 1]) | a <- [0 .. 15]]
          treePut conn keys.prefix i 2 60 10 (block 10) (offerAll (treeOf (State 20 32 nums))) `shouldReturn` Stored
          forM_ [51, 551] $ \p -> do
            [Right f] <- readAt conn keys.prefix (block 10) (Newest p Nothing) True [i] []
            fmap (length . (.pages)) f.keyRead `shouldBe` Just ((p + 63) `div` 64)
      it "reads below the bound of an earlier read none of the pages that it sent" $ \(conn, fresh) -> do
        keys <- fresh
        -- the newest transactions of the addresses all over the key, each
        -- number of one address only
        let nums =
              HashMap.fromList $
                [ (fakeAddr 0 a, map fromIntegral (spend <> [1 + (a * 1237) `mod` 4099]))
                | a <- [0 .. 4095],
                  let spend = [5000 + (a * 911) `mod` 4099 | a `mod` 4 == 0]
                ]
                  <> [(fakeAddr 1 a, [9200 + fromIntegral a]) | a <- [0 .. 15]]
            follow p want = do
              [Right f] <- readAt conn keys.prefix (block 10) want (p == 5) ["k"] []
              k <- maybe (expectationFailure "no tree" >> return []) (return . pure) f.keyRead
              case k of
                [r] -> (r.pages :) <$> maybe (return []) (follow (2 * p) . Below (2 * p) Nothing) r.bound
                _ -> return []
            pageKey pg = (pg.chain, pg.first)
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll (treeOf (State 20 32 nums))) `shouldReturn` Stored
        rounds <- follow 5 (Newest 5 Nothing)
        [Right f] <- readAt conn keys.prefix (block 10) (Newest maxBound Nothing) False ["k"] []
        length rounds `shouldSatisfy` (> 2)
        let sent = map pageKey (concat rounds)
        length (HashSet.fromList sent) `shouldBe` length sent
        sort sent `shouldBe` sort (maybe [] (map pageKey . (.pages)) f.keyRead)
      it "gives the addresses below a cut that the pool's set has, and the key's loose ones" $ \(conn, fresh) -> do
        keys <- fresh
        let w = Wallet {igap = 20, gap = 32, ext = [0, 5, 40], chg = [3], newExt = [], newChg = []}
            pooled = [fakeAddr 0 5, fakeAddr 0 100, fakeAddr 1 3, fakeAddr 1 60, fakeAddr 7 7]
        _ <- Redis.runRedis conn (Redis.sadd (keys.prefix <> "pool:addrs") (NonEmpty.fromList (map encode pooled)))
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll (treeOf (state w))) `shouldReturn` Stored
        let loose = [fakeAddr 0 5, fakeAddr 7 7, fakeAddr 0 99]
        [Right f] <- readAt conn keys.prefix (block 10) (Newest 5 Nothing) True ["k"] loose
        fmap (.pooled) f.keyRead `shouldBe` Just [(0, 5, fakeAddr 0 5), (1, 3, fakeAddr 1 3)]
        fmap (.loose) f.keyRead `shouldBe` Just [(fakeAddr 0 5, 0, 5)]
      it "tests the pool only at a state that can still be read, and takes one if the request has none" $
        \(conn, fresh) -> do
          keys <- fresh
          let paid = fakeAddr 0 0
              key name = keys.prefix <> name
              read' asked pin = treeWallet @'BtcRegTest conn keys.prefix pin (Newest 5 Nothing) asked ["k"] []
              pooled pin =
                read' True pin >>= \case
                  [Right f] -> return (map (\(_, _, a) -> a) . (.pooled) <$> f.keyRead)
                  other -> fail (show other)
              tipMoved TipMoved = True
          treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll (treeOf (state small1))) `shouldReturn` Stored
          _ <- Redis.runRedis conn $ do
            _ <- Redis.sadd (key "pool:addrs") (encode paid :| [])
            Redis.mset
              ( (key "pool:epoch", "word")
                  :| [(key "pool:floor", "5"), (key "pool:published", "7"), (key "fleet:tip", block 10)]
              )
          (pinAt (block 10) ("word", 5) >>= pooled) `shouldReturn` Just [paid]
          -- below the floor, and of a counter that is gone
          forM_ [("word", 4), ("another", 7)] $ \state' -> do
            pin <- pinAt (block 10) state'
            read' True pin `shouldThrow` tipMoved
            length <$> read' False pin `shouldReturn` 1
          -- a first read takes the version that goes with the tip
          first <- newPin (block 10)
          pooled first `shouldReturn` Just [paid]
          readMVar first.taken `shouldReturn` Just ("word", 7)
          (newPin (block 11) >>= read' True) `shouldThrow` tipMoved
      it "finds the pages and bound of the descent in memory, from any start, and with coins" $ \(conn, fresh) -> do
        keys <- fresh
        let wide = Wallet {igap = 20, gap = 32, ext = [0, 20 .. 5000], chg = [0, 7 .. 300], newExt = [], newChg = []}
        forM_ (zip [0 :: Int ..] [wide, small1, small2]) $ \(n, w) -> do
          let t = treeOf (state w)
              i = C8.pack (show n)
          treePut conn keys.prefix i 2 60 10 (block 10) (offerAll t) `shouldReturn` Stored
          let wants =
                [Newest p s | p <- [1, 2, 5, 64, 100, 1000, 100000], s <- [Nothing, Just 0, Just 1, Just 50, Just 200]]
                  <> [Below p s b | p <- [1, 5, 100], s <- [Nothing, Just 50], b <- [0, 3, 40, 1000]]
                  <> [Funded, EveryPage]
          forM_ wants $ \want -> do
            [Right f] <- readAt conn keys.prefix (block 10) want False [i] []
            let field k = Identity (HashMap.lookup k t.fields)
                (pages, bound) = ok (runIdentity (descend field (addrsOf t) want t.root))
            fmap (\k -> (k.pages, k.bound)) f.keyRead `shouldBe` Just (pages, bound)
      it "writes nothing when a node is missing, and takes the tree built again" $ \(conn, fresh) -> do
        keys <- fresh
        let key = treeKey keys.prefix "k"
            s0 = state big
            -- A1 changes page 0, and C after it page 2; B, on another
            -- branch from A0, page 1, and needs the page 0 of A0
            s1 = touch s0 [3] []
            sB = touch s0 [70] []
            sC = touch s1 [150] []
            a0 = treeOf s0
            a1 = ok (advanceOf s0 s1 (offerAll a0).tree)
            c = ok (advanceOf s1 sC (grown a0 a1))
            b = ok (advanceOf s0 sB a0)
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll a0) `shouldReturn` Stored
        treePut conn keys.prefix "k" 2 60 11 (block 11) a1 `shouldReturn` Stored
        treePut conn keys.prefix "k" 2 60 13 (block 13) c `shouldReturn` Stored
        was <- hash conn key
        treePut conn keys.prefix "k" 2 60 12 (block 12) b
          `shouldReturn` Missing [Written 11 (block 11), Written 13 (block 13)]
        hash conn key `shouldReturn` was
        -- the kept blocks are of the other branch: the store builds B
        -- from nothing, the tree that it advanced
        let b' = offerAll (treeOf sB)
        b'.tree.rootName `shouldBe` b.tree.rootName
        treePut conn keys.prefix "k" 2 60 12 (block 12) b' `shouldReturn` Stored
        written conn keys.prefix "k" (block 13) `shouldReturn` [Written 12 (block 12), Written 13 (block 13)]
        unreachable conn key `shouldReturn` []
      it "leaves the tip when the block is below both kept ones" $ \(conn, fresh) -> do
        keys <- fresh
        let key = treeKey keys.prefix "k"
            a1 = ok (advanceOf (state big) (touch (state big) [3] []) (treeOf (state big)))
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll (treeOf (state big))) `shouldReturn` Stored
        treePut conn keys.prefix "k" 2 60 11 (block 11) a1 `shouldReturn` Stored
        was <- hash conn key
        treePut conn keys.prefix "k" 2 60 9 (block 9) (offerAll (treeOf (state small1))) `shouldReturn` Stored
        hash conn key `shouldReturn` was
      it "leaves no node that no kept root reaches" $ \(conn, fresh) -> do
        keys <- fresh
        let key = treeKey keys.prefix "k"
            steps = scanl (\s n -> touch s [n * 37 `mod` 233] [n]) (state big) [1 .. 5]
            trees = treeOf (state big) : [(ok (advanceOf s s' (treeOf s))).tree | (s, s') <- zip steps (drop 1 steps)]
        forM_ (zip [10 ..] trees) $ \(h, t) -> do
          treePut conn keys.prefix "k" 2 60 h (block h) (offerAll t) `shouldReturn` Stored
          unreachable conn key `shouldReturn` []
      it "builds an entry that the cache dropped again with the same names" $ \(conn, fresh) -> do
        keys <- fresh
        let key = treeKey keys.prefix "k"
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll (treeOf (state big))) `shouldReturn` Stored
        was <- hash conn key
        _ <- Redis.runRedis conn (Redis.del (key :| []))
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll (treeOf (state big))) `shouldReturn` Stored
        hash conn key `shouldReturn` was
      it "reads the tree of a request's block while the next block arrives" $ \(conn, fresh) -> do
        keys <- fresh
        let a = treeOf (state big)
            b = ok (advanceOf (state big) (touch (state big) [3] [1]) a)
        treePut conn keys.prefix "k" 2 60 10 (block 10) (offerAll a) `shouldReturn` Stored
        [Right was] <- readAt conn keys.prefix (block 10) (Newest 5 Nothing) False ["k"] []
        treePut conn keys.prefix "k" 2 60 11 (block 11) b `shouldReturn` Stored
        [Right now] <- readAt conn keys.prefix (block 10) (Newest 5 Nothing) False ["k"] []
        fmap (.root) now.keyRead `shouldBe` Just a.root
        now.keyRead `shouldBe` was.keyRead
        [Right next] <- readAt conn keys.prefix (block 11) (Newest 5 Nothing) False ["k"] []
        fmap (.root) next.keyRead `shouldBe` Just b.tree.root

-------------------------------------------------------------------------------
-- A wallet in a chain
-------------------------------------------------------------------------------

-- | A key with its gaps, its used indices at a block, and those that the
-- blocks after touch.
data Wallet = Wallet
  { igap :: Word32,
    gap :: Word32,
    ext :: [Int],
    chg :: [Int],
    newExt :: [Int],
    newChg :: [Int]
  }
  deriving (Show)

instance Arbitrary Wallet where
  arbitrary = do
    igap <- choose (0, 30)
    gap <- choose (1, 40)
    let used = fmap (IntSet.toList . IntSet.fromList) . listOf $ frequency [(4, choose (0, 40)), (1, choose (0, 300))]
        few =
          fmap (IntSet.toList . IntSet.fromList) . resize 4 . listOf $
            frequency [(4, choose (0, 60)), (1, choose (0, 300))]
    Wallet igap gap
      <$> oneof [return [], used]
      <*> oneof [return [], used]
      <*> oneof [return [], few]
      <*> oneof [return [], few]

small1, small2, big :: Wallet
small1 = Wallet {igap = 20, gap = 32, ext = [], chg = [], newExt = [], newChg = []}
small2 = Wallet {igap = 3, gap = 2, ext = [0, 2, 4, 9], chg = [1], newExt = [], newChg = []}
big = Wallet {igap = 20, gap = 32, ext = [0, 10 .. 200], chg = [0, 5 .. 40], newExt = [], newChg = []}

fakeAddr :: Word32 -> Word32 -> Address 'BtcRegTest
fakeAddr m n = PubKeyAddress (ripemd160 (C8.pack (show (m, n))))

chain :: Word32 -> [(Word32, Address 'BtcRegTest)]
chain m = [(n, fakeAddr m n) | n <- [0 ..]]

-- | The state of the chain: the gaps, and the numbers of the transactions
-- of each address, newest first.
data State = State {igap :: Word32, gap :: Word32, numbers :: HashMap.HashMap (Address 'BtcRegTest) [Word64]}

state :: Wallet -> State
state w = touch (State w.igap w.gap HashMap.empty) w.ext w.chg

-- | The state once the later blocks are in.
later :: Wallet -> State
later w = touch (state w) w.newExt w.newChg

-- | A block that pays some addresses of each chain, numbered after all.
touch :: State -> [Int] -> [Int] -> State
touch s e c = s {numbers = foldl add s.numbers (zip [top ..] as)}
  where
    as = [fakeAddr 0 (fromIntegral n) | n <- e] <> [fakeAddr 1 (fromIntegral n) | n <- c]
    top = 1 + maximum (0 : concat (HashMap.elems s.numbers))
    add m (n, a) = HashMap.insertWith (<>) a [n] m

touchedBy :: Wallet -> Address 'BtcRegTest -> Bool
touchedBy w a =
  a `elem` ([fakeAddr 0 (fromIntegral n) | n <- w.newExt] <> [fakeAddr 1 (fromIntegral n) | n <- w.newChg])

balances :: State -> [Address 'BtcRegTest] -> [Balance 'BtcRegTest]
balances s = map f
  where
    f a = case HashMap.lookupDefault [] a s.numbers of
      [] -> zeroBalance a
      ns ->
        let k = fromIntegral (length ns)
            paid = Satoshi (9 * k)
         in Balance {address = a, confirmed = paid, unconfirmed = Satoshi 0, utxo = k, txs = k, received = paid}

heads :: State -> [Address 'BtcRegTest] -> [[Entry]]
heads s = map (\a -> [Entry n 9 0 0 | n <- take 2 (HashMap.lookupDefault [] a s.numbers)])

treeOf :: State -> Tree 'BtcRegTest
treeOf s =
  maybe (error "a build with no most that passed it") (either error id) . runIdentity $
    buildFrom (Identity . balances s) (Identity . heads s) s.igap s.gap 0 (chain 0) (chain 1)

-- | The tree of a later state, advanced from that of an earlier one, the
-- touched addresses being those whose numbers changed.
advanceOf :: State -> State -> Tree 'BtcRegTest -> Either String (Offer 'BtcRegTest)
advanceOf s s' t = do
  old <- oldOf t.rootName t.fields
  runIdentity $
    advance
      s.igap
      s.gap
      (\a -> HashMap.lookup a s.numbers /= HashMap.lookup a s'.numbers)
      (Identity . balances s')
      (Identity . heads s')
      (\ns -> Identity (mapM (`HashMap.lookup` t.fields) ns))
      (upkeep s s')
      (map snd (chain 0))
      (map snd (chain 1))
      old

-- | An advanced tree with the pages that it did not change, which the
-- cache has: those of the tree that it was advanced from.
grown :: Tree 'BtcRegTest -> Offer 'BtcRegTest -> Tree 'BtcRegTest
grown t o = o.tree {fields = HashMap.union o.tree.fields t.fields}

advanced :: Wallet -> (Address 'BtcRegTest -> Bool) -> Either String (Offer 'BtcRegTest)
advanced w touched = do
  let t = treeOf (state w)
  old <- oldOf t.rootName t.fields
  runIdentity $
    advance
      w.igap
      w.gap
      touched
      (Identity . balances (later w))
      (Identity . heads (later w))
      (\ns -> Identity (mapM (`HashMap.lookup` t.fields) ns))
      (upkeep (state w) (later w))
      (map snd (chain 0))
      (map snd (chain 1))
      old

-- | What an advance from one state to a later one needs to keep the
-- ranges, with ranges of 8 numbers.
upkeep :: State -> State -> Upkeep 'BtcRegTest Identity
upkeep s s' = Upkeep {bits = 3, from = nextOf s, entriesFrom = \lo -> Identity . entriesAt s' lo}

-- | The number of the next transaction of a state.
nextOf :: State -> Word64
nextOf s = 1 + maximum (0 : concat (HashMap.elems s.numbers))

-- | The entries of addresses in a state at or above a number, newest
-- first: as 'heads', a transaction pays 9 to each address that it has.
entriesAt :: State -> Word64 -> [Address 'BtcRegTest] -> [[Entry]]
entriesAt s lo = map (\a -> [Entry n 9 0 0 | n <- HashMap.lookupDefault [] a s.numbers, n >= lo])

-- | A tree with its ranges built from the whole histories in a state, of
-- 8 numbers each, as a request builds them: its root with them, and the
-- groups among its fields.
withRanges :: State -> Tree 'BtcRegTest -> Tree 'BtcRegTest
withRanges s t =
  t {root = root, rootName = name, fields = HashMap.insert name bytes (HashMap.union groups others)}
  where
    placed = [((c, i), es) | (c, as) <- [(0, t.external), (1, t.change)], (i, es) <- zip [0 ..] (entriesAt s 0 as)]
    gs = groupsOf (rangesOf 3 placed)
    root = t.root {ranges = Built (map fst gs)}
    bytes = encodeRoot root
    name = nameOf bytes
    groups = HashMap.fromList [(g.name, b) | (g, b) <- gs]
    others = HashMap.delete t.rootName t.fields

addrsOf :: Tree 'BtcRegTest -> Word32 -> Word32 -> Int -> [Address 'BtcRegTest]
addrsOf t c first n = take n (drop (fromIntegral first) (if c == 0 then t.external else t.change))

-- | The slots of a chain of a tree, in order.
slotsOfChain :: Tree 'BtcRegTest -> Word32 -> [Slot 'BtcRegTest]
slotsOfChain t c =
  let old = ok (oldOf t.rootName t.fields)
      pages = if c == 0 then old.external else old.change
      as = if c == 0 then t.external else t.change
   in concat
        [ either error id (decodePage (take 64 (drop (k * 64) as)) bytes)
        | (k, p) <- zip [0 ..] pages,
          Just bytes <- [HashMap.lookup p.name t.fields]
        ]

-- | Transactions of a key: each with its number, and what it pays to and
-- takes from addresses of the key, by chain and index.
newtype Txs = Txs [(Word64, [((Word32, Int), Word64, Word64)])]
  deriving (Show)

instance Arbitrary Txs where
  arbitrary = do
    ns <- IntSet.toList . IntSet.fromList <$> listOf (choose (0, 200))
    fmap Txs . forM ns $ \n -> do
      k <- choose (1, 4)
      at <- vectorOf k ((,) <$> elements [0, 1] <*> frequency [(4, choose (0, 20)), (1, choose (0, 300))])
      vs <- forM (nub at) $ \m -> (m,,) <$> elements [0, 5, 9] <*> elements [0, 5, 9]
      return (fromIntegral n, vs)

-- | The histories of the addresses of transactions, newest first.
placedOf :: [(Word64, [((Word32, Int), Word64, Word64)])] -> [((Word32, Int), [Entry])]
placedOf txs =
  Map.toList (Map.fromListWith (<>) [(m, [entryOf n p q (feeOf n)]) | (n, vs) <- sortOn fst txs, (m, p, q) <- vs])

-- | The fee of a transaction of t'Txs': from 0 to 10, so that it can tip
-- what a transaction moves either way.
feeOf :: Word64 -> Word64
feeOf n = n `mod` 11

-- | The ranges of transactions counted one transaction at a time.
bruteRanges :: Int -> [(Word64, [((Word32, Int), Word64, Word64)])] -> [Range]
bruteRanges bits txs =
  [ Range
      { range = k,
        distinct = fromIntegral (length these),
        received = count (\t -> known t && filtered t > 0),
        sent = count (\t -> known t && filtered t < 0),
        unknown = count (not . known),
        net = fromInteger (sum (map (result . snd) these)),
        external = marks 0,
        change = marks 1
      }
  | k <- reverse (nub (sort (map (rangeOf . fst) txs))),
    let these = [t | t@(n, _) <- txs, rangeOf n == k]
        result vs = sum [toInteger p - toInteger q | (_, p, q) <- vs]
        -- as the filters of Blockchain.info count it, with the fee
        filtered (n, vs)
          | result vs > 0 = result vs
          | otherwise = result vs + toInteger (feeOf n)
        known (_, vs) = result vs > 0 || any (\(_, _, q) -> q > 0) vs
        count f = fromIntegral (length (filter f these))
        marks c = IntSet.fromList [i | (_, vs) <- these, ((c', i), _, _) <- vs, c' == c]
  ]
  where
    rangeOf n = fromIntegral (n `div` (2 ^ bits)) :: Word32

-------------------------------------------------------------------------------
-- Valkey
-------------------------------------------------------------------------------

ok :: Either String a -> a
ok = either error id

block :: Word32 -> B.ByteString
block n = B.replicate 32 (fromIntegral n)

hash :: Redis.Connection -> B.ByteString -> IO [(B.ByteString, B.ByteString)]
hash conn key = Redis.runRedis conn (Redis.hgetall key) >>= either (error . show) (return . sort)

-- | 'treeWallet' for a request at a block, with the version of a pool that
-- nothing was ever put in.
readAt ::
  Redis.Connection ->
  B.ByteString ->
  B.ByteString ->
  Want ->
  Bool ->
  [B.ByteString] ->
  [Address 'BtcRegTest] ->
  IO [Either String (Found 'BtcRegTest)]
readAt conn prefix b want asked ids loose = do
  pin <- pinAt b ("", 0)
  treeWallet conn prefix pin want asked ids loose

written :: Redis.Connection -> B.ByteString -> B.ByteString -> B.ByteString -> IO [Written]
written conn prefix i b =
  readAt conn prefix b (Newest 1 Nothing) False [i] [] >>= \case
    [Right f] -> return f.written
    other -> error (show other)

-- | The names of the groups of ranges of a root.
groupNames :: Root -> [Name]
groupNames r = case r.ranges of
  NotBuilt -> []
  Built gs -> map (.name) gs

-- | The nodes and pages of a hash that no root of a kept block reaches.
unreachable :: Redis.Connection -> B.ByteString -> IO [B.ByteString]
unreachable conn key = do
  fields <- hash conn key
  let nodes = HashMap.fromList [(Name (B.drop 1 k), v) | (k, v) <- fields, B.length k == 17, B.take 1 k == "n"]
      order = maybe B.empty id (lookup "o" fields)
      roots = [Name v | (k, v) <- fields, B.length k == 32, B.isInfixOf k order]
      reach n = n : maybe [] below (HashMap.lookup n nodes)
      below bytes = case B.uncons bytes of
        Just (114, _) ->
          let tops r = [c.name | Just c <- [r.external.top, r.change.top]]
           in either error (\r -> concatMap reach (tops r <> groupNames r)) (decodeRoot bytes)
        Just (110, _) -> either error (concatMap (reach . (.name))) (decodeNode bytes)
        _ -> []
      reached = HashSet.fromList (concatMap reach roots)
  return [n | Name n <- HashMap.keys nodes, not (HashSet.member (Name n) reached)]
