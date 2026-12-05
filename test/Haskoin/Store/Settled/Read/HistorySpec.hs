-- | The join of histories on their transaction numbers
-- ("Haskoin.Store.Settled.Read.History"), on lists in memory cut into
-- pieces at random, against a sort of their union.
module Haskoin.Store.Settled.Read.HistorySpec (spec) where

import Data.Functor.Identity (Identity, runIdentity)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin.Store.Settled.Read.History
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, elements, forAll, listOf, sublistOf, (===))

spec :: Spec
spec = do
  describe "distinctPage" $ do
    prop "gives the union of histories, newest first, each number once, from an offset and up to a limit" $
      forAll cases $ \(histories, skip, limit) ->
        runIdentity (distinctPage skip limit (map first histories))
          === take (max 0 limit) (drop (max 0 skip) (union histories))
    it "gives nothing for a limit of 0" $
      runIdentity (distinctPage 0 0 [([3, 2, 1], noMore)]) `shouldBe` []
    it "gives a number of two histories once" $
      runIdentity (distinctPage 0 10 [([9, 5, 2], noMore), ([7, 5], listed [1])]) `shouldBe` [9, 7, 5, 2, 1]
    it "reads no piece of a history past the page" $
      -- the second piece is an error: the page ends before it
      runIdentity (distinctPage 1 2 [([9, 8, 7], Numbers (error "a piece past the page"))]) `shouldBe` [8, 7]
  describe "distinctCount" $
    prop "counts the numbers of the union of histories" $
      forAll cases $ \(histories, _, _) ->
        runIdentity (distinctCount (map first histories)) === length (union histories)
  where
    union = sortOn Down . Set.toList . Set.fromList . concatMap concat

-- | A history given by its first piece and the rest.
first :: [[Word32]] -> ([Word32], Numbers Identity)
first = \case
  [] -> ([], noMore)
  piece : rest -> (piece, foldr (\p more -> Numbers (pure (Just (p, more)))) noMore rest)

-- | Up to five histories, each falling and cut into pieces, some of them
-- empty, with numbers that the histories often share; an offset and a
-- limit, below 0 at times.
cases :: Gen ([[[Word32]]], Int, Int)
cases = do
  histories <- listOf history
  skip <- elements [0, 0, 1, 2, 5, 30, 1000, -1]
  limit <- elements [0, 1, 2, 3, 10, maxBound, -1]
  pure (take 5 histories, skip, limit)
  where
    history = sortOn Down <$> sublistOf [0 .. 60] >>= cut
    cut :: [Word32] -> Gen [[Word32]]
    cut = \case
      [] -> elements [[], [[]]]
      numbers -> do
        size <- chooseInt (0, 6)
        let (piece, rest) = splitAt size numbers
        (piece :) <$> cut rest
