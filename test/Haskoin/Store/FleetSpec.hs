module Haskoin.Store.FleetSpec (spec) where

import Control.Monad (forM_)
import Haskoin.Store.Data (BlocksHealth (..), blocksCheck)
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
  votes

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
    let health behind = BlocksHealth {headers = Just 1000, blocks = 1000 - behind, maxLag = 100, age = 0, maxAge = 600}
        passes behind = (blocksCheck (health behind)).ok
        wellAt behind = memberWell (Just (toInteger behind)) (passes behind)
    (passes 60, wellAt 60) `shouldBe` (True, False)
    (passes 40, wellAt 40) `shouldBe` (True, True)
    wellAt (fromIntegral farthest) `shouldBe` True
    wellAt (fromIntegral farthest + 1) `shouldBe` False

-- | A store's vote on the keeper's next block, from chains of small
-- numbers: a chain is its blocks from height 0 up, each a number that
-- tells it apart and the work that it adds.
votes :: Spec
votes = describe "the vote of a store on the block that the keeper holds next" $ do
  let -- the work of a chain up to a height, and the block there
      heldAt :: [(Int, Integer)] -> Int -> Held
      heldAt chain h = Held {height = fromIntegral h, work = sum (map snd (take (h + 1) chain))}
      -- the vote of a store with this chain on the block of the keeper's
      -- chain at a height
      ballot :: [(Int, Integer)] -> [(Int, Integer)] -> Int -> Vote
      ballot keeper store h =
        vote
          (heldAt keeper h)
          (map fst (drop h store) `startsWith` fst (keeper !! h))
          (heldAt store (length store - 1))
      startsWith xs x = take 1 xs == [x]
      -- a fork at a height, a branch of the keeper's above it, and one of
      -- the store's, of other blocks, each block of some work
      chains = do
        f <- chooseInt (0, 4)
        k <- chooseInt (1, 4)
        n <- chooseInt (0, 4)
        let worked bs = mapM (\b -> (,) b <$> chooseInteger (1, 3)) bs
        common <- worked [0 .. f]
        ours <- worked [100 + f + 1 .. 100 + f + k]
        theirs <- worked [200 + f + 1 .. 200 + f + n]
        return (common <> ours, common <> theirs, f)
  modifyMaxSuccess (const 2000) $ do
    it "agrees exactly when the block is on the store's chain" $
      forAll chains $ \(keeper, store, _) -> forAll (chooseInt (0, length keeper - 1)) $ \h ->
        (ballot keeper store h == Agrees) === (map fst (drop h store) `startsWith` fst (keeper !! h))
    it "never conflicts for a store whose chain the keeper's goes on from" $
      forAll chains $ \(keeper, _, _) -> forAll (chooseInt (0, length keeper - 1)) $ \h ->
        forAll (chooseInt (0, length keeper - 1)) $ \top ->
          ballot keeper (take (top + 1) keeper) h =/= Conflicts
    it "conflicts exactly for a store on another branch with at least as much work" $
      forAll chains $ \(keeper, store, f) -> forAll (chooseInt (f + 1, length keeper - 1)) $ \h ->
        let mine = heldAt store (length store - 1)
         in (ballot keeper store h == Conflicts) === (mine.work >= (heldAt keeper h).work)
    it "is behind, not in conflict, for a store whose node has not gone over to a branch of more work" $ do
      -- the keeper's node took a branch from 2 of more work, one block
      -- shorter than the store's chain
      let keeper = [(0, 1), (1, 1), (2, 1), (103, 5)]
          old = [(0, 1), (1, 1), (2, 1), (3, 1), (4, 1)]
      ballot keeper old 3 `shouldBe` Behind
      -- the store went over too
      ballot keeper (take 4 keeper) 3 `shouldBe` Agrees
      -- a branch of as much work as the keeper's is a real disagreement
      ballot keeper [(0, 1), (1, 1), (2, 1), (203, 5)] 3 `shouldBe` Conflicts
  it "is close one block below the block, and not two, on every network" $ do
    let at h = Held {height = h, work = toInteger h}
    closeBlocks `shouldBe` 2
    map (close (at 10) . at) [7, 8, 9, 10, 11] `shouldBe` [False, False, True, True, True]
    close (at 1) (at 0) `shouldBe` True
  it "is written as one letter, and read back" $
    forM_ [Agrees, Behind, Conflicts] $ \v -> readVote (voteText v) `shouldBe` Just v
