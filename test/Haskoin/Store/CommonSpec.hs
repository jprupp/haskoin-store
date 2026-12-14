-- |
-- Module      : Haskoin.Store.CommonSpec
--
-- Tests of the streams of "Haskoin.Store.Common" that merge and join
-- descending sequences, and of the scan of the balances of an xpub.
module Haskoin.Store.CommonSpec (spec) where

import Conduit (runConduit, runConduitPure, sinkList, takeC, yieldMany, (.|))
import Data.ByteString.Char8 qualified as C8
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IntSet qualified as IntSet
import Data.List (nub, sortOn)
import Data.Ord (Down (..))
import Data.Serialize (encode)
import Data.Word (Word32)
import Haskoin (Address (..), OutPoint (..), TxHash (..), ripemd160, sha256)
import Haskoin.Store.Common
  ( Limit,
    Limits (..),
    applyLimitsC,
    deOffset,
    joinDescBounded,
    joinDescStreams,
    mergeDescBounded,
    mergeDescGroups,
    scanXPubBals,
    streamThings,
    txRefKey,
    unspentKey,
  )
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef (..),
    TxRef (..),
    Unspent (..),
    XPubBal (..),
    zeroBalance,
  )
import Haskoin.Store.Explicit
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = do
  describe "streamThings" $ do
    it "streams every item in order when paging by offset" $
      property $ \(NonNegative n) (Positive page) ->
        let xs = [1 .. n :: Int]
            (ys, _) = paged (fromIntegral (page `mod` 50 + 1 :: Int)) xs Nothing
         in ys === xs
    it "reads a number of rows in proportion to the rows taken" $
      property $ \(NonNegative n) ->
        let xs = [1 .. 100000 :: Int]
            (ys, rowsRead) = paged 16 xs (Just n)
         in ys === take n xs .&&. counterexample (show rowsRead) (rowsRead <= 4 * n + 2048)
  describe "mergeDescGroups" $ do
    it "pages like sorting the first offset plus limit items of every stream" $
      property $ \(Streams ss) ->
        forAll (choose (0, 8)) $ \l ->
          forAll (choose (0, 8)) $ \o ->
            let limits = Limits l o Nothing
             in merged limits ss === reference limits ss
    it "pages like sorting, with no stream, empty streams, ties across streams and a limit of none" $
      sequence_
        [ merged limits ss `shouldBe` reference limits ss
        | ss <- [[], [[]], [[], [(9, 1)]], [[(9, 1), (8, 2)], [(9, 3), (7, 4)]], [[(5, 1), (5, 2)], [(5, 3)], []]],
          l <- [0 .. 3],
          o <- [0 .. 3],
          let limits = Limits l o Nothing
        ]
    it "stops reading once the page is full" $
      -- an undefined item after the first key of each stream would throw
      let ss = [[(9, 1), (8, 2)] <> undefined, [(9, 3), (7, 4)] <> undefined]
          limits = Limits 2 0 Nothing
       in merged limits ss `shouldBe` [(9, 3), (9, 1)]
  describe "mergeDescBounded" $ do
    it "gives what the merge without bounds gives, whatever true bounds some streams have" $
      property $ \(Streams ss) ->
        forAll (bounds (map (map fst) ss)) $ \bs ->
          forAll (choose (0, 8)) $ \l ->
            forAll (choose (0, 8)) $ \o ->
              let limits = Limits l o Nothing
                  quota = case (deOffset limits).limit of
                    0 -> Nothing
                    q -> Just (q :: Word32)
                  got =
                    runConduitPure $
                      mergeDescBounded fst id quota (zip bs (map yieldMany ss)) .| applyLimitsC limits .| sinkList
               in got === merged limits ss
    it "does not open a stream whose bound is below the end of the page" $
      let streams =
            [ (Nothing, yieldMany [(9, 1), (8, 2), (7, 3)]),
              (Just 6, error "a stream below the page was opened")
            ]
       in runConduitPure (mergeDescBounded fst id (Just (2 :: Word32)) streams .| takeC 2 .| sinkList)
            `shouldBe` [(9, 1 :: Int), (8 :: Int, 2)]
  describe "joinDescBounded" $ do
    it "gives what the merge without bounds gives, whatever true bounds some streams have" $
      property $ \(Descending ss) ->
        forAll (bounds ss) $ \bs ->
          runConduitPure (joinDescBounded id (zip bs (map yieldMany ss)) .| sinkList)
            === runConduitPure (joinDescStreams id (map yieldMany ss) .| sinkList)
    it "does not open a stream whose bound is below the end of the page" $
      let streams =
            [ (Just 9, yieldMany [9, 8, 7]),
              (Just 6, error "a stream below the page was opened"),
              (Nothing, yieldMany [8, 5])
            ]
       in runConduitPure (joinDescBounded id streams .| takeC 3 .| sinkList) `shouldBe` [9, 8, 7 :: Int]

  describe "scanXPubBals" $ do
    it "keeps exactly the gap after the last used address of each chain, and the initial block" $
      property $ \(Wallet igap gap ext chg) ->
        let paths = map (.path) (scan igap gap ext chg)
         in paths === modelPaths igap gap ext chg
    it "reads no address past the gap, beyond the initial block" $
      property $ \(Wallet igap gap ext chg) ->
        let seen = execExplicit (scanXPubBals (countReads ext chg) igap gap (chain 0) (chain 1)) []
            limit m used
              | m == 0 = max (fromIntegral igap - 1) (lastReached igap gap used + fromIntegral gap)
              | otherwise = lastReached 0 gap used + fromIntegral gap
            ok (m, n) = n <= limit m (if m == 0 then ext else chg)
         in counterexample (show seen) (all ok seen)
    it "keeps exactly the gap after the last used address of each chain, in every small wallet" $
      sequence_
        [ map (.path) (scan igap gap ext chg) `shouldBe` modelPaths igap gap ext chg
        | igap <- [0 .. 3],
          gap <- [0 .. 3],
          ext <- small,
          chg <- small
        ]
    it "reads only the initial block of an unused xpub" $
      property $ \(NonNegative igap) (Positive gap) ->
        let seen = execExplicit (scanXPubBals (countReads [] []) (igap `mod` 40) (gap `mod` 40) (chain 0) (chain 1)) []
         in sortOn id seen === [(0, n) | n <- [0 .. fromIntegral (igap `mod` 40) - 1]]
    it "counts the unused addresses at the end of the initial block" $
      -- index 0 used, initial gap 20, gap 32: the store looks at indices 1 to
      -- 32 and no further
      let paths = map (.path) (scan 20 32 [0] [])
       in maximum [n | [0, n] <- paths] `shouldBe` 32
    it "does not see a payment 34 addresses past the last used one" $ do
      -- the wallet of the Blockchain.com comparison: receive indices 0 to 35
      -- used, then a payment to index 69
      let ext = [0 .. 35] <> [69]
          seen g = [n | XPubBal {path = [0, n], balance = b} <- scan 20 g ext [], b.txs > 0]
      maximum (seen 32) `shouldBe` 35
      maximum (seen 34) `shouldBe` 69
  describe "order of ties" $ do
    -- RocksDB and Redis both order entries of the same block position by
    -- their serialized bytes; the merges must agree with them
    it "puts transactions of one position in the order of their bytes" $
      property $ \(NonNegative t) (Positive n) ->
        let refs = [TxRef {block = MemRef t, txid = TxHash (sha256 (encode i))} | i <- [1 .. n `mod` 20 :: Int]]
         in map (.txid) (sortOn (Down . txRefKey) refs) === map (.txid) (sortOn (encode . (.txid)) refs)
    it "puts outputs of one position in the order of their bytes" $
      property $ \(Positive n) ->
        forAll (vectorOf (n `mod` 20) (choose (0, 70000))) $ \is ->
          let h = TxHash (sha256 ("tx" :: C8.ByteString))
              unspent i =
                Unspent {block = BlockRef 7 1, outpoint = OutPoint h i, value = 1, script = "", address = Nothing}
              us = map unspent (nub is)
           in map (.outpoint) (sortOn (Down . unspentKey) us) === map (.outpoint) (sortOn (encode . (.outpoint)) us)
  describe "joinDescStreams with txRefKey" $ do
    it "merges without duplicates mempool transactions of the same second" $
      property $ \(TxStreams all' ss) ->
        let merged' = runConduitPure $ joinDescStreams txRefKey (map yieldMany ss) .| sinkList
            want = sortOn (Down . txRefKey) (nub (concat ss))
         in counterexample (show (length all')) (merged' === want)

-- | Streams of numbers that never increase, with repeats within a stream
-- and across streams.
newtype Descending = Descending [[Int]]
  deriving (Show)

instance Arbitrary Descending where
  arbitrary = Descending <$> resize 6 (listOf (sortOn Down <$> resize 12 (listOf (choose (0, 20)))))

-- | A bound for each of some streams, given the keys of each in order:
-- none, or a key that is not below its first one; any for an empty stream.
bounds :: [[Int]] -> Gen [Maybe Int]
bounds = mapM bound
  where
    bound ks =
      oneof
        [ return Nothing,
          Just . (+ maybe 0 id (lookup 0 (zip [0 :: Int ..] ks))) <$> frequency [(3, return 0), (1, choose (0, 5))]
        ]

-- | Addresses used on each chain, with the initial gap and the gap.
data Wallet = Wallet Word32 Word32 [Int] [Int]
  deriving (Show)

instance Arbitrary Wallet where
  arbitrary = do
    igap <- choose (0, 30)
    gap <- choose (1, 40)
    let used = fmap (IntSet.toList . IntSet.fromList) . listOf $ frequency [(4, choose (0, 40)), (1, choose (0, 150))]
    Wallet igap gap <$> used <*> used

-- | A fake address for a path.
fakeAddr :: Word32 -> Word32 -> Address
fakeAddr m n = PubKeyAddress (ripemd160 (C8.pack (show (m, n))))

chain :: Word32 -> [(Word32, Address)]
chain m = [(n, fakeAddr m n) | n <- [0 ..]]

-- | Balances of fake addresses: the used ones have one transaction.
balancesOf :: [Int] -> [Int] -> [Address] -> [Balance]
balancesOf ext chg = map f
  where
    used = HashSet.fromList ([fakeAddr 0 (fromIntegral n) | n <- ext] <> [fakeAddr 1 (fromIntegral n) | n <- chg])
    f a
      | a `HashSet.member` used = (zeroBalance a) {txs = 1, received = 1}
      | otherwise = zeroBalance a

-- | The used addresses of a chain in the small wallets: none, the first,
-- one past the first, both, and runs with holes of one and of two.
small :: [[Int]]
small = [[], [0], [1], [0, 1], [0, 2], [0, 3], [2, 5]]

scan :: Word32 -> Word32 -> [Int] -> [Int] -> [XPubBal]
scan igap gap ext chg =
  evalExplicit (scanXPubBals (return . balancesOf ext chg) igap gap (chain 0) (chain 1)) ()

-- | Read balances, recording the paths read.
countReads :: [Int] -> [Int] -> [Address] -> Explicit [(Word32, Int)] [Balance]
countReads ext chg as = do
  modifyExplicit ([p | a <- as, Just p <- [HashMap.lookup a pathOf]] <>)
  return (balancesOf ext chg as)

-- | Path of each fake address, derived once.
pathOf :: HashMap.HashMap Address (Word32, Int)
pathOf = HashMap.fromList [(fakeAddr m n, (m, fromIntegral n)) | m <- [0, 1], n <- [0 .. 400]]

-- | Last used index that a wallet following the gap reaches, or -1.
lastReached :: Word32 -> Word32 -> [Int] -> Int
lastReached igap gap used = go start
  where
    start = maximum ((-1) : filter (< fromIntegral igap) used)
    go l = case filter (\u -> u > l && u <= l + fromIntegral gap) used of
      [] -> l
      us -> go (maximum us)

-- | Paths that an exact gap gives: up to the gap after the last used address
-- of each chain, and the whole initial block of the external chain.
modelPaths :: Word32 -> Word32 -> [Int] -> [Int] -> [[Word32]]
modelPaths igap gap ext chg
  | not (any (< fromIntegral igap) ext) = [[0, fromIntegral n] | n <- [0 .. fromIntegral igap - 1 :: Int]]
  | otherwise =
      upto 0 (max (fromIntegral igap - 1) (lastReached igap gap ext + fromIntegral gap))
        <> upto 1 (lastReached 0 gap chg + fromIntegral gap)
  where
    upto m l = [[m, fromIntegral n] | n <- [0 .. l]]

-- | Transaction references and streams of subsets of them, each sorted as the
-- database sorts the transactions of an address, with many mempool
-- transactions that arrived in the same second.
data TxStreams = TxStreams [TxRef] [[TxRef]]
  deriving (Show)

instance Arbitrary TxStreams where
  arbitrary = do
    n <- choose (0, 40)
    refs <- mapM ref [1 .. n]
    k <- choose (1, 5)
    ss <- vectorOf k (sublistOf refs)
    return $ TxStreams refs (map (sortOn (Down . txRefKey)) ss)
    where
      ref :: Int -> Gen TxRef
      ref i = do
        b <- oneof [MemRef <$> choose (1, 3), BlockRef <$> choose (1, 3) <*> pure (fromIntegral i)]
        return TxRef {block = b, txid = TxHash (sha256 (encode i))}

-- | Apply the offset and limit of t'Limits' to a list. The start is ignored.
applyLimits :: Limits -> [a] -> [a]
applyLimits l = applyLimit l.limit . drop (fromIntegral l.offset)

-- | Keep the first items of a list; @0@ keeps them all.
applyLimit :: Limit -> [a] -> [a]
applyLimit 0 = id
applyLimit l = take (fromIntegral l)

-- | The paging of xpub unspent outputs before 'mergeDescGroups': the first
-- offset plus limit items of each stream, all sorted, then the page.
reference :: Limits -> [[(Int, Int)]] -> [(Int, Int)]
reference limits =
  applyLimits limits . sortOn Down . concatMap (applyLimit (deOffset limits).limit)

merged :: Limits -> [[(Int, Int)]] -> [(Int, Int)]
merged limits ss =
  runConduitPure $
    mergeDescGroups fst id quota (map yieldMany ss)
      .| applyLimitsC limits
      .| sinkList
  where
    quota = case (deOffset limits).limit of
      0 -> Nothing
      q -> Just (q :: Word32)

-- | Streams of (key, item) whose keys never increase, with many equal keys
-- and the items of each key in any order, like the unspent outputs of the
-- addresses of an xpub: keyed by block, in key order within a block.
-- Items are unique across all streams, as outputs are.
newtype Streams = Streams [[(Int, Int)]]
  deriving (Show)

instance Arbitrary Streams where
  arbitrary = do
    n <- choose (0, 6)
    ss <- vectorOf n $ do
      keys <- sortOn Down <$> listOf (choose (0, 5))
      items <- shuffle [0 .. length keys - 1]
      return (zip keys items)
    -- number the items so that they are unique across streams
    return . Streams $
      zipWith (\i -> map (\(k, x) -> (k, x * 10 + i))) [0 ..] ss

-- | Stream a list through 'streamThings' paging by offset, taking at most
-- the given number of items. Also gives the rows that the store read,
-- counting those it skipped to reach the offset of each page.
paged :: Word32 -> [Int] -> Maybe Int -> ([Int], Int)
paged page xs n =
  flip runExplicit 0 . runConduit $
    streamThings getit Nothing (Limits page 0 Nothing)
      .| maybe sinkList (\k -> takeC k .| sinkList) n
  where
    getit :: Limits -> Explicit Int [Int]
    getit l = do
      let ys = applyLimits l xs
      modifyExplicit (+ (fromIntegral l.offset + length ys))
      return ys
