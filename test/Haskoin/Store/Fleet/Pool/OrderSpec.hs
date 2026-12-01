-- | That taking transactions out of the pool leaves the same pool in any
-- order ("Haskoin.Store.Fleet.Pool.Order"), as properties over pools and
-- transactions drawn at random. They replace the theorem @anyOrder@ that
-- Liquid Haskell once checked; like it, they hold for any three maps, not
-- only for those of a pool that a store builds. Each was seen to fail with
-- a fault put into 'removeCore' once: the empty sets left in place.
module Haskoin.Store.Fleet.Pool.OrderSpec (spec) where

import Data.List (permutations)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Haskoin.Store.Fleet.Pool.Order
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, forAll, listOf, sublistOf)

-- | A transaction, of a few, so that what they spend often meets.
tx :: Gen Int
tx = chooseInt (0, 5)

-- | An output, named by a number.
output :: Gen Int
output = chooseInt (0, 9)

-- | Any three maps.
core :: Gen (Core Int Int)
core = do
  spends <- Map.fromList <$> listOf ((,) <$> tx <*> listOf output)
  spender <- Map.fromList <$> listOf ((,) <$> output <*> tx)
  kids <- Map.fromList <$> listOf ((,) <$> tx <*> (Set.fromList <$> listOf tx))
  return Core {spends, spender, kids}

spec :: Spec
spec = describe "taking transactions out of the pool" $ do
  prop "leaves the same three maps for two transactions in either order" $
    forAll core $ \c -> forAll tx $ \a -> forAll tx $ \b ->
      removeCore a (removeCore b c) `shouldBe` removeCore b (removeCore a c)
  prop "leaves the same three maps for a few transactions in any order" $
    forAll core $ \c -> forAll (sublistOf [0 .. 4]) $ \ts -> do
      let ends = [foldr removeCore c order | order <- permutations ts]
      length (Set.toList (Set.fromList (map show ends))) `shouldBe` 1
  prop "takes a transaction out of the three maps, and leaves no empty set" $
    forAll core $ \c -> forAll tx $ \a -> do
      let d = removeCore a c
          spent = maybe Set.empty Set.fromList (Map.lookup a c.spends)
      Map.member a d.spends `shouldBe` False
      any (`Set.member` spent) (Map.keys d.spender) `shouldBe` False
      any (\s -> Set.null s || Set.member a s) (Map.elems d.kids) `shouldBe` False
