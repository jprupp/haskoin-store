{-# LANGUAGE OverloadedRecordDot #-}

-- | The cut of a page of a history between the pool and the tip layer and
-- the settled files ('settledRest'): the newer layers are asked for the
-- page with its offset folded into its limit, and the settled files for
-- the rest of it only. The page must be the one that the store made when
-- it asked the settled files for the offset and the limit together and
-- cut the joined list.
module Haskoin.Store.Database.Query.SettledSpec (spec) where

import Haskoin.Store.Common (Limits (..), applyLimits, deOffset)
import Haskoin.Store.Database.Query.Settled (SettledRest (..), settledRest)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, elements, forAll, listOf, oneof, (===))

spec :: Spec
spec = describe "settledRest" $ do
  prop "makes the page of the newer entries and the settled ones together, with any offset and limit" $
    forAll cases $ \(limits, newer, older) ->
      let asked = applyLimits (deOffset limits) newer
          rest = settledRest limits asked
       in rest.kept <> take rest.left (drop rest.skip older)
            === applyLimits limits (asked <> applyLimits (deOffset limits) older)
  prop "asks the settled files for nothing when the newer entries fill the page" $
    forAll cases $ \(limits, newer, _) ->
      let rest = settledRest limits (applyLimits (deOffset limits) newer)
       in (limits.limit > 0 && length newer >= fromIntegral (limits.offset + limits.limit)) ==> (rest.left <= 0)
  it "skips the part of the offset that the newer entries do not hold" $
    settledRest (Limits {limit = 10, offset = 7, start = Nothing}) "abc"
      `shouldBe` SettledRest {kept = "", skip = 4, left = 10}
  it "takes what the newer entries leave of the limit" $
    settledRest (Limits {limit = 4, offset = 1, start = Nothing}) "abc"
      `shouldBe` SettledRest {kept = "bc", skip = 0, left = 2}
  it "takes every settled entry for a page without a limit" $
    settledRest (Limits {limit = 0, offset = 2, start = Nothing}) "abc"
      `shouldBe` SettledRest {kept = "c", skip = 0, left = maxBound}
  where
    cases :: Gen (Limits, [Int], [Int])
    cases = do
      limit <- oneof [pure 0, fromIntegral <$> chooseInt (1, 12)]
      offset <- elements [0, 0, 1, 2, 5, 9, 20]
      newer <- listOf (chooseInt (100, 200))
      older <- listOf (chooseInt (0, 99))
      pure (Limits {limit, offset, start = Nothing}, newer, older)
    a ==> b = not a || b
    infixr 0 ==>
