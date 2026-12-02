module Haskoin.Store.TipLayer.RulesSpec (spec) where

import Data.Bits (shiftL, (.|.))
import Data.Either (isLeft)
import Data.List (sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word32, Word64, Word8)
import Haskoin (BlockHeight)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Types (BalVal (..))
import Haskoin.Store.TipLayer.Rules
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
  ( Gen,
    Property,
    arbitrary,
    chooseInt,
    conjoin,
    counterexample,
    forAll,
    frequency,
    shuffle,
    vectorOf,
    (===),
  )

-- | Transactions are numbers, outputs a transaction and an index, and
-- addresses a few numbers, so that they meet often.
type T = Int

type O = (Int, Int)

type A = Int

type Facts = TxFacts T O A

-- | A chain: the transactions of each block, the first block at height 1.
-- Height 0 has no transaction.
type Chain = [[Facts]]

-- | A random chain. A transaction spends outputs that are unspent when it
-- comes, of earlier blocks or of its own block.
chain :: Gen Chain
chain = do
  blocks <- chooseInt (1, 10)
  go 1 blocks 0 Set.empty
  where
    go :: Int -> Int -> Int -> Set O -> Gen Chain
    go h blocks next pool
      | h > blocks = pure []
      | otherwise = do
          count <- chooseInt (0, 4)
          (txs, next', pool') <- block h 0 count next pool
          (txs :) <$> go (h + 1) blocks next' pool'
    block :: Int -> Int -> Int -> Int -> Set O -> Gen ([Facts], Int, Set O)
    block h i count next pool
      | i >= count = pure ([], next, pool)
      | otherwise = do
          wanted <- chooseInt (0, 3)
          spends <- take wanted <$> shuffle (Set.toList pool)
          made <- chooseInt (if null spends then 1 else 0, 3)
          makes <- vectorOf made output
          let tx =
                TxFacts
                  { txid = next,
                    at = BlockRef {height = fromIntegral h, position = fromIntegral i},
                    spends,
                    makes = [((next, n), a, v) | (n, (a, v)) <- zip [0 ..] makes]
                  }
              pool' = foldr Set.delete pool spends <> Set.fromList [o | (o, _, _) <- tx.makes]
          (rest, next', pool'') <- block h (i + 1) count (next + 1) pool'
          pure (tx : rest, next', pool'')
    output :: Gen (Maybe A, Word64)
    output = do
      a <- frequency [(1, pure Nothing), (5, Just <$> chooseInt (0, 4))]
      v <- fromIntegral <$> chooseInt (1, 100)
      pure (a, v)

-- | An index of a whole chain that knows of no fold: what every answer is
-- compared with.
data Naive = Naive
  { coins :: !(Map O (Coin A)),
    spenders :: !(Map O T),
    history :: !(Set (A, BlockRef, T)),
    received :: !(Map A Word64)
  }

naive :: [Facts] -> Naive
naive = foldl' one (Naive Map.empty Map.empty Set.empty Map.empty)
  where
    one n tx =
      let spentCoins = [c | o <- tx.spends, Just c <- [Map.lookup o n.coins]]
          as =
            Set.toList . Set.fromList $
              [a | c <- spentCoins, Just a <- [c.address]] <> [a | (_, Just a, _) <- tx.makes]
       in Naive
            { coins =
                foldr
                  (\(o, address, value) -> Map.insert o Coin {made = tx.at, address, value})
                  (foldr Map.delete n.coins tx.spends)
                  tx.makes,
              spenders = foldr (`Map.insert` tx.txid) n.spenders tx.spends,
              history = foldr (\a -> Set.insert (a, tx.at, tx.txid)) n.history as,
              received =
                foldr (\(_, address, v) -> maybe id (\a -> Map.insertWith (+) a v) address) n.received tx.makes
            }

naiveBalance :: Naive -> A -> BalVal
naiveBalance n a =
  BalVal
    { confirmed = sum (map (\c -> c.value) mine),
      unconfirmed = 0,
      utxo = fromIntegral (length mine),
      txs = fromIntegral (length [() | (a', _, _) <- Set.toList n.history, a' == a]),
      received = Map.findWithDefault 0 a n.received
    }
  where
    mine = [c | c <- Map.elems n.coins, c.address == Just a]

naiveUnspent :: Naive -> A -> [(BlockRef, O, Word64)]
naiveUnspent n a =
  sortOn (\(place, o, _) -> (Down place, o)) [(c.made, o, c.value) | (o, c) <- Map.toList n.coins, c.address == Just a]

naiveHistory :: Naive -> A -> [(BlockRef, T)]
naiveHistory n a =
  sortOn (\(place, t) -> (Down place, t)) [(place, t) | (a', place, t) <- Set.toList n.history, a' == a]

-- | The blocks of a chain up to a height, and those above it.
upTo :: BlockHeight -> Chain -> [Facts]
upTo h = concat . take (fromIntegral h)

-- | What the settled files answer when they hold the blocks up to a
-- height: the answers of the naive index of those blocks.
settledAt :: BlockHeight -> Chain -> Settled T O A
settledAt h c =
  Settled
    { balance = naiveBalance n,
      unspent = naiveUnspent n,
      history = naiveHistory n,
      spender = (`Map.lookup` n.spenders)
    }
  where
    n = naive (upTo h c)

-- | The database of a store that took over at a height and imported the
-- blocks above it, up to another height.
tipAt :: BlockHeight -> BlockHeight -> Chain -> Either (RuleError O) (Tip T O A)
tipAt foldHeight top c =
  foldl'
    (\t tx -> t >>= connectTx tx)
    (Right (emptyTip foldHeight (naive (upTo foldHeight c)).coins))
    (concat (drop (fromIntegral foldHeight) (take (fromIntegral top) c)))

-- | Every answer of the two layers is that of the naive index of the
-- chain up to a height.
sameAnswers :: BlockHeight -> Chain -> Settled T O A -> Tip T O A -> Property
sameAnswers top c settled tip =
  conjoin
    [ counterexample "balances" ([balanceOf settled tip a | a <- as] === [naiveBalance n a | a <- as]),
      counterexample "unspent outputs" ([unspentOf settled tip a | a <- as] === [naiveUnspent n a | a <- as]),
      counterexample "histories" ([historyOf settled tip a | a <- as] === [naiveHistory n a | a <- as]),
      counterexample "spenders" ([spenderOf settled tip o | o <- os] === [Map.lookup o n.spenders | o <- os]),
      counterexample "coins" (tip.coins === n.coins),
      -- the two tests of rule 4 are one
      counterexample
        "spent at the tip, or among the coins"
        ( [Map.member o tip.spenders | a <- as, (_, o, _) <- settled.unspent a]
            === [not (Map.member o tip.coins) | a <- as, (_, o, _) <- settled.unspent a]
        )
    ]
  where
    n = naive (upTo top c)
    as = [0 .. 4]
    os = [o | tx <- concat c, (o, _, _) <- tx.makes]

-- | A chain with two heights of it, the first at or below the second.
withHeights :: Gen (Chain, BlockHeight, BlockHeight)
withHeights = do
  c <- chain
  a <- chooseInt (0, length c)
  b <- chooseInt (a, length c)
  pure (c, fromIntegral a, fromIntegral b)

-- | What a step of a run does to a store.
data Step
  = -- | import the next block of the chain
    Connect
  | -- | revert the best block
    Disconnect
  | -- | fold this many of the oldest tip blocks
    Fold Int
  deriving (Show)

steps :: Gen [Step]
steps = do
  n <- chooseInt (0, 40)
  vectorOf n (frequency [(5, pure Connect), (3, pure Disconnect), (2, Fold <$> chooseInt (1, 3))])

-- | A store on a chain: its fold height, its best height and its database.
data Run = Run
  { foldHeight :: !BlockHeight,
    top :: !BlockHeight,
    tip :: !(Tip T O A)
  }

-- | A step, where it applies: a revert stops at the fold height, and a
-- fold at the best block.
step :: Chain -> Run -> Step -> Either (RuleError O) Run
step c r = \case
  Connect
    | fromIntegral r.top < length c -> do
        t <- foldl' (\t tx -> t >>= connectTx tx) (Right r.tip) (blockAt (r.top + 1))
        pure r {top = r.top + 1, tip = t}
    | otherwise -> pure r
  Disconnect
    | r.top > r.foldHeight -> do
        t <- foldl' (\t tx -> t >>= disconnectTx tx) (Right r.tip) (reverse (blockAt r.top))
        pure r {top = r.top - 1, tip = t}
    | otherwise -> pure r
  Fold n -> do
    let new = min r.top (r.foldHeight + fromIntegral n)
    t <- foldTo new (concatMap blockAt [r.foldHeight + 1 .. new]) r.tip
    pure r {foldHeight = new, tip = t}
  where
    blockAt h = concat (take 1 (drop (fromIntegral h - 1) c))

spec :: Spec
spec = describe "the rules of the tip layer" $ do
  prop "an answer of the two layers is that of an index of the whole chain" $
    forAll withHeights $ \(c, foldHeight, top) ->
      case tipAt foldHeight top c of
        Left e -> counterexample (show e) False
        Right tip -> sameAnswers top c (settledAt foldHeight c) tip
  prop "a fold leaves the database of a store that took over at the new fold height" $
    forAll withHeights $ \(c, old, new) ->
      let top = fromIntegral (length c)
          folded = concat (drop (fromIntegral old) (take (fromIntegral new) c))
       in (tipAt old top c >>= foldTo new folded) === tipAt new top c
  prop "a revert leaves the database of a store that never had the block" $
    forAll withHeights $ \(c, lower, top) ->
      let reverted = reverse (concat (drop (fromIntegral lower) (take (fromIntegral top) c)))
       in conjoin
            [ (tipAt f top c >>= \t -> foldl' (\t' tx -> t' >>= disconnectTx tx) (Right t) reverted)
                === tipAt f lower c
            | f <- [0 .. lower]
            ]
  prop "after any run of imports, reverts and folds, the answers are those of the chain" $
    forAll ((,) <$> chain <*> steps) $ \(c, run) ->
      let start = Run 0 0 (emptyTip 0 Map.empty)
          go r [] = [Right r]
          go r (s : more) = case step c r s of
            Left e -> [Left (s, e)]
            Right r' -> Right r' : go r' more
          check = \case
            Left e -> counterexample (show e) False
            Right r ->
              conjoin
                [ sameAnswers r.top c (settledAt r.foldHeight c) r.tip,
                  -- the database is a function of the chain and of the fold height
                  Right r.tip === tipAt r.foldHeight r.top c
                ]
       in conjoin (map check (go start run))
  prop "the transactions of the tip layer are those of the blocks above the fold height" $
    forAll withHeights $ \(c, foldHeight, top) ->
      fmap (\t -> Map.keys t.txs) (tipAt foldHeight top c)
        === Right (sort [tx.txid | tx <- concat (drop (fromIntegral foldHeight) (take (fromIntegral top) c))])
  prop "a transaction of a settled block is refused by every rule" $
    forAll withHeights $ \(c, foldHeight, top) ->
      case (tipAt foldHeight top c, upTo foldHeight c) of
        (Right tip, tx : _) -> isLeft (connectTx tx tip) && isLeft (disconnectTx tx tip)
        _ -> True
  prop "a difference and its negation come to nothing" $
    forAll delta $ \d -> isNoDelta (addDelta d (negateDelta d))
  prop "a settled balance with a difference, then its negation, is the settled balance" $
    forAll ((,) <$> delta <*> delta) $ \(b, d) -> mergedBalance (mergedBalance b d) (negateDelta d) === b
  describe "the spender of spenders.dat" $ do
    prop "is a number below the count of settled transactions, and nothing else" $
      forAll ((,) <$> arbitrary <*> arbitrary) $ \(count, entry) ->
        settledSpender count entry === if entry < count then Just entry else Nothing
    it "is nothing for the mark of an unspent output" $
      settledSpender maxBound maxBound `shouldBe` Nothing
    prop "is nothing for a write of a later fold that is half done" $
      -- the entry was the mark, the fold writes a number at or above the
      -- count, least significant byte first: any prefix of the write
      forAll ((,,) <$> arbitrary <*> arbitrary <*> chooseInt (0, 4)) $ \(count, more, written) ->
        let new = max count more :: Word32
            byte i w = fromIntegral (w `div` (256 ^ i)) :: Word8
            mixed =
              foldr
                (\i acc -> (acc `shiftL` 8) .|. fromIntegral (if i < written then byte i new else 0xff))
                (0 :: Word32)
                [0 .. 3 :: Int]
         in counterexample (show (new, mixed)) (settledSpender count mixed === Nothing)
  where
    delta :: Gen Delta
    delta = do
      (a, b, c, d) <- (,,,) <$> arbitrary <*> arbitrary <*> arbitrary <*> arbitrary
      pure BalVal {confirmed = a, unconfirmed = 0, utxo = b, txs = c, received = d}
