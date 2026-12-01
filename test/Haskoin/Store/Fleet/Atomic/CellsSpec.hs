-- | What "Haskoin.Store.Fleet.Atomic.Cells" must do, as properties over
-- maps, keys, marks and writes drawn at random: that a write reaches the
-- cell of its key and no other. The model of Redis changes a map by
-- 'mapAfter', and a decision changes the answer that it has for one cell
-- by 'at': these properties say that the two agree, for any writes.
--
-- They replace the theorems that Liquid Haskell once checked of the same
-- functions (@cellAfterAll@, @thereAtAllSame@, @skipOthers@,
-- @skipOthersThere@). Each was seen to fail with a fault put into
-- 'mapAfter' or 'at' once.
module Haskoin.Store.Fleet.Atomic.CellsSpec (spec) where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Haskoin.Store.Fleet.Atomic.Cells
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, forAll, listOf, oneof)

-- | A key, of a few, so that writes often meet.
type K = Int

-- | What marks a key for a write to marked cells: those from a number up,
-- as a wipe takes the keys that start with some bytes.
marks :: Int -> K -> Bool
marks p k = k >= p

-- | The arithmetic of @INCRBY@ for these cells.
add :: Add Int
add n v = fromInteger n + fromMaybe 0 v

key :: Gen K
key = chooseInt (0, 4)

cellOp :: Gen (CellOp Int)
cellOp = oneof [Put <$> chooseInt (0, 9), pure Clear, Plus . toInteger <$> chooseInt (-3, 3)]

rankOp :: Gen (RankOp Int)
rankOp = oneof [Rank <$> chooseInt (0, 9), RankNew <$> chooseInt (0, 9), pure Unrank]

-- | A write to a map, of any of the three kinds.
mapOp :: Gen c -> Gen (MapOp Int K c)
mapOp cell = oneof [On <$> key <*> cell, On <$> key <*> cell, On <$> key <*> cell, pure All, Under <$> key]

cells :: Gen (Map K Int)
cells = Map.fromList <$> listOf ((,) <$> key <*> chooseInt (0, 9))

-- | 'at' for writes one after the other: the statement that the model is
-- held to.
atAll :: (c -> Maybe v -> Maybe v) -> K -> [MapOp Int K c] -> Maybe v -> Maybe v
atAll cell x ops v = foldl' (flip (at marks cell x)) v ops

-- | 'thereAt' for writes one after the other.
thereAtAll :: K -> [MapOp Int K (CellOp b)] -> Bool -> Bool
thereAtAll x ops b = foldl' (flip (thereAt marks x)) b ops

-- | The map after writes one after the other, as the model of Redis
-- changes it.
mapAfterAll :: (c -> Maybe v -> Maybe v) -> [MapOp Int K c] -> Map K v -> Map K v
mapAfterAll cell ops m = foldl' (flip (mapAfter marks cell)) m ops

-- | Of writes, those that can change the cell of a key.
onlyAt :: K -> [MapOp Int K c] -> [MapOp Int K c]
onlyAt x = filter reaches
  where
    reaches (On y _) = y == x
    reaches All = True
    reaches (Under _) = True

spec :: Spec
spec = describe "the cells of a map" $ do
  prop "after any writes, the cell of a key in the map is the cell taken through each write" $
    forAll cells $ \m -> forAll key $ \x -> forAll (listOf (mapOp cellOp)) $ \ops ->
      Map.lookup x (mapAfterAll (cellAfter add) ops m) `shouldBe` atAll (cellAfter add) x ops (Map.lookup x m)
  prop "the same for the scores of a sorted set" $
    forAll cells $ \m -> forAll key $ \x -> forAll (listOf (mapOp rankOp)) $ \ops ->
      Map.lookup x (mapAfterAll rankAfter ops m) `shouldBe` atAll rankAfter x ops (Map.lookup x m)
  prop "whether a cell holds something after any writes follows from whether it did" $
    forAll (oneof [pure Nothing, Just <$> chooseInt (0, 9)]) $ \v -> forAll key $ \x ->
      forAll (listOf (mapOp cellOp)) $ \ops ->
        isJust (atAll (cellAfter add) x ops v) `shouldBe` thereAtAll x ops (isJust v)
  prop "the writes to the other cells of a key change nothing for a cell" $
    forAll (oneof [pure Nothing, Just <$> chooseInt (0, 9)]) $ \v -> forAll key $ \x ->
      forAll (listOf (mapOp cellOp)) $ \ops -> do
        atAll (cellAfter add) x (onlyAt x ops) v `shouldBe` atAll (cellAfter add) x ops v
        thereAtAll x (onlyAt x ops) (isJust v) `shouldBe` thereAtAll x ops (isJust v)
  it "puts, clears and adds as HSET, HDEL and HINCRBY do" $ do
    let m = Map.fromList [(1, 5)]
    map (\op -> Map.lookup 1 (mapAfter marks (cellAfter add) (On 1 op) m)) [Put 7, Clear, Plus 2]
      `shouldBe` [Just 7, Nothing, Just 7]
    Map.lookup 2 (mapAfter marks (cellAfter add) (On 2 (Plus 3)) m) `shouldBe` Just 3
  it "gives a score only to a member that has none, as ZADD NX does" $
    map (rankAfter (RankNew 4)) [Nothing, Just (1 :: Int)] `shouldBe` [Just 4, Just 1]
  it "takes every cell for a write to all, and the marked ones for a write to those" $ do
    let m = Map.fromList [(k, k) | k <- [0 .. 4]]
    mapAfter marks (cellAfter add) All m `shouldBe` Map.empty
    Map.keys (mapAfter marks (cellAfter add) (Under 3) m) `shouldBe` [0, 1, 2]
