module Haskoin.Store.FleetSpec (spec) where

import Data.Map.Strict qualified as Map
import Haskoin.Store.Data (BlockHealth (..), Healthy (..))
import Haskoin.Store.Fleet
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck

-- | What happens to a member, for the spec of its turns.
data Happening = Best | Health Bool | Timer
  deriving (Show)

instance Arbitrary Happening where
  arbitrary = elements [Best, Health True, Health False, Timer]

-- | A member that is well and has nothing to do.
idle :: Wake
idle = Wake {well = True, owed = False, block = False, due = False}

-- | What the member knows after a happening, as @memberLoop@ and
-- @setHealthy@ keep it, and whether it then takes a turn, which clears
-- what the turn sees to.
happen :: Wake -> Happening -> (Wake, Bool)
happen w = \case
  Best -> settle w {block = True}
  Health ok -> settle w {well = ok, owed = w.owed || not ok}
  Timer -> settle w {due = True}
  where
    settle v
      | turn v = (v {owed = False, block = False, due = False}, True)
      | otherwise = (v, False)

-- | Every happening with whether it brought a turn, and the member before it.
history :: [Happening] -> [(Wake, Happening, Bool)]
history = go idle
  where
    go _ [] = []
    go w (h : hs) = let (w', t) = happen w h in (w, h, t) : go w' hs

spec :: Spec
spec = do
  turns
  tip

turns :: Spec
turns = describe "turns of a member" $ modifyMaxSuccess (const 2000) $ do
  it "takes none while the store is unwell" $
    property $
      \hs -> and [not t | (w, h, t) <- history hs, not (fst (happen w h)).well]
  it "leaves nothing undone while the store is well" $
    property $ \hs ->
      let waiting v = v.owed || v.block || v.due
       in and [not (waiting later) | (w, h, _) <- history hs, let later = fst (happen w h), later.well]
  it "takes a turn when the store is well again" $
    property $
      \hs -> and [t | (w, Health True, t) <- history hs, not w.well]
  it "takes a turn at each block and each time the two seconds are over, while the store is well" $
    property $ \hs ->
      and [t | (w, h, t) <- history hs, w.well, case h of Health _ -> False; _ -> True]
  -- the first start of a store on a testnet4 node 100 blocks ahead of it
  -- took a turn before it had heard its node's best block: the check of
  -- its blocks had only its own to measure against, and passed
  it "deems the store well only when it has heard its node's best block, its blocks pass, and it is near" $
    property $ \behind ok ->
      memberWell behind ok === (ok && maybe False (<= toInteger farthest) behind)
  it "deems a store that has not heard its node's best block unwell, whatever its blocks say" $ do
    memberWell Nothing True `shouldBe` False
    memberWell Nothing False `shouldBe` False
  -- the turns keep the fleet from a restart, whatever lag the operator
  -- allows for traffic
  it "takes no turn more than the restart distance behind, whatever lag the health allows" $ do
    let health behind = BlockHealth {headers = Just 1000, blocks = 1000 - behind, max = 100}
        wellAt behind = memberWell (Just (toInteger behind)) (isOK (health behind))
    (isOK (health 60), wellAt 60) `shouldBe` (True, False)
    (isOK (health 40), wellAt 40) `shouldBe` (True, True)
    wellAt (fromIntegral farthest) `shouldBe` True
    wellAt (fromIntegral farthest + 1) `shouldBe` False

tip :: Spec
tip = describe "fleet tip" $ do
  it "is the newest block that every live store reported" $ do
    let fleet = Fleet {tip = Nothing, reports = Map.fromList [(s, at 0 bs) | (s, bs) <- reports']} :: Fleet Int Int
        reports' = [(0, [5, 4, 3, 2]), (1, [4, 3, 2, 1]), (2, [7, 6, 3, 2])]
        at now bs = Report {recent = bs, expires = now + 10}
        renewed = fleet {reports = Map.insert 0 (at 12 [5, 4, 3]) (Map.insert 1 (at 12 [4, 3]) fleet.reports)}
    agreed 0 fleet `shouldBe` Just 3
    -- a store whose lease has run out no longer counts
    agreed 12 renewed `shouldBe` Just 4
    agreed 20 fleet `shouldBe` Nothing
