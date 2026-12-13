-- | What "Haskoin.Store.Fleet.Atomic.Cells" must do, as properties over
-- maps, keys and writes drawn at random: that a write reaches the
-- cell of its key and no other. The model of Redis changes a map by
-- 'mapAfter', and a decision changes the answer that it has for one cell
-- by 'at': these properties say that the two agree, for any writes.
module Haskoin.Store.Fleet.Atomic.CellsSpec (spec) where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Haskoin.Store.Fleet.Atomic.Cells
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, forAll, listOf, oneof)

-- | A key, of a few, so that writes often meet.
type K = Int

-- | The arithmetic of @INCRBY@ for these cells.
add :: Add Int
add n v = fromInteger n + fromMaybe 0 v

key :: Gen K
key = chooseInt (0, 4)

cellOp :: Gen (CellOp Int)
cellOp = oneof [Put <$> chooseInt (0, 9), pure Clear, Plus . toInteger <$> chooseInt (-3, 3)]

rankOp :: Gen (RankOp Int)
rankOp = oneof [Rank <$> chooseInt (0, 9), pure Unrank]

-- | A write to a map, of either kind.
mapOp :: Gen c -> Gen (MapOp K c)
mapOp cell = oneof [On <$> key <*> cell, On <$> key <*> cell, On <$> key <*> cell, pure All]

cells :: Gen (Map K Int)
cells = Map.fromList <$> listOf ((,) <$> key <*> chooseInt (0, 9))

-- | 'at' for writes one after the other: the statement that the model is
-- held to.
atAll :: (c -> Maybe v -> Maybe v) -> K -> [MapOp K c] -> Maybe v -> Maybe v
atAll cell x ops v = foldl' (flip (at cell x)) v ops

-- | The map after writes one after the other, as the model of Redis
-- changes it.
mapAfterAll :: (c -> Maybe v -> Maybe v) -> [MapOp K c] -> Map K v -> Map K v
mapAfterAll cell ops m = foldl' (flip (mapAfter cell)) m ops

-- | Of writes, those that can change the cell of a key.
onlyAt :: K -> [MapOp K c] -> [MapOp K c]
onlyAt x = filter reaches
  where
    reaches (On y _) = y == x
    reaches All = True

spec :: Spec
spec = describe "the cells of a map" $ do
  prop "after any writes, the cell of a key in the map is the cell taken through each write" $
    forAll cells $ \m -> forAll key $ \x -> forAll (listOf (mapOp cellOp)) $ \ops ->
      Map.lookup x (mapAfterAll (cellAfter add) ops m) `shouldBe` atAll (cellAfter add) x ops (Map.lookup x m)
  prop "the same for the scores of a sorted set" $
    forAll cells $ \m -> forAll key $ \x -> forAll (listOf (mapOp rankOp)) $ \ops ->
      Map.lookup x (mapAfterAll rankAfter ops m) `shouldBe` atAll rankAfter x ops (Map.lookup x m)
  prop "the writes to the other cells of a key change nothing for a cell" $
    forAll (oneof [pure Nothing, Just <$> chooseInt (0, 9)]) $ \v -> forAll key $ \x ->
      forAll (listOf (mapOp cellOp)) $ \ops ->
        atAll (cellAfter add) x (onlyAt x ops) v `shouldBe` atAll (cellAfter add) x ops v
  it "puts, clears and adds as HSET, HDEL and HINCRBY do" $ do
    let m = Map.fromList [(1 :: K, 5)]
    map (\op -> Map.lookup 1 (mapAfter (cellAfter add) (On 1 op) m)) [Put 7, Clear, Plus 2]
      `shouldBe` [Just 7, Nothing, Just 7]
    Map.lookup 2 (mapAfter (cellAfter add) (On 2 (Plus 3)) m) `shouldBe` Just 3
  it "takes every cell for a write to all" $ do
    let m = Map.fromList [(k, k) | k <- [0 .. 4]]
    mapAfter (cellAfter add) All m `shouldBe` Map.empty
