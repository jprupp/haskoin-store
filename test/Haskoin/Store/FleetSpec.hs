module Haskoin.Store.FleetSpec (spec) where

import Control.Exception (ErrorCall (..), throwIO)
import Control.Monad (forM, forM_)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Haskoin.Store.Data (BlocksHealth (..), blocksCheck)
import Haskoin.Store.Fleet
import Haskoin.Store.Manager.Fleet (remembering)
import Test.Hspec

-- | What happens to a member, for the spec of its turns.
data Happening = Best | Health Bool | Timer | Synced
  deriving (Show)

-- | Every order of four happenings: 256 runs. A member that is well has
-- nothing waiting, and one that is unwell owes a turn and may wait for a
-- block, the timer or both, so three happenings reach every state and the
-- fourth takes every happening from each.
everyRun :: [[Happening]]
everyRun = mapM (const [Best, Health True, Health False, Timer]) [1 .. 4 :: Int]

-- | The runs of 'everyRun' that break a rule: none, if it holds.
breaking :: ([Happening] -> Bool) -> [[Happening]]
breaking holds = filter (not . holds) everyRun

-- | Every order of five happenings, the follower's first sync among
-- them: 3125 runs, from a member that just started. It is unwell, owes a
-- turn and has not been in sync: two happenings reach every state of
-- health and sync, and the others take every happening from each.
everyStart :: [[Happening]]
everyStart = mapM (const [Best, Health True, Health False, Timer, Synced]) [1 .. 5 :: Int]

-- | The runs of 'everyStart' that break a rule: none, if it holds.
breakingStart :: ([Happening] -> Bool) -> [[Happening]]
breakingStart holds = filter (not . holds) everyStart

-- | A member that is well, has been in sync, and has nothing to do.
idle :: Wake
idle = Wake {well = True, owed = False, block = False, due = False, synced = True}

-- | A member as it starts: unwell, owing a turn, and not yet in sync.
fresh :: Wake
fresh = Wake {well = False, owed = True, block = False, due = False, synced = False}

-- | What the member knows after a happening, as @memberLoop@ and
-- @setHealthy@ keep it, and whether it then takes a turn, which clears
-- what the turn sees to.
happen :: Wake -> Happening -> (Wake, Bool)
happen w = \case
  Best -> settle w {block = True}
  Health ok -> settle w {well = ok, owed = w.owed || not ok}
  Timer -> settle w {due = True}
  Synced -> settle w {synced = True}
  where
    settle v
      | turn v = (v {owed = False, block = False, due = False}, True)
      | otherwise = (v, False)

-- | Every happening with whether it brought a turn, and the member before
-- it, from a member that is well and in sync ('idle').
history :: [Happening] -> [(Wake, Happening, Bool)]
history = historyFrom idle

-- | Every happening with whether it brought a turn, and the member before
-- it, from a member.
historyFrom :: Wake -> [Happening] -> [(Wake, Happening, Bool)]
historyFrom = go
  where
    go _ [] = []
    go w (h : hs) = let (w', t) = happen w h in (w, h, t) : go w' hs

spec :: Spec
spec = do
  turns
  votes
  takings
  remembered

turns :: Spec
turns = describe "turns of a member" $ do
  it "takes none while the store is unwell" $
    breaking (\hs -> and [not t | (w, h, t) <- history hs, not (fst (happen w h)).well]) `shouldSatisfy` null
  it "leaves nothing undone while the store is well" $
    let waiting v = v.owed || v.block || v.due
     in breaking (\hs -> and [not (waiting later) | (w, h, _) <- history hs, let later = fst (happen w h), later.well])
          `shouldSatisfy` null
  it "takes a turn when the store is well again" $
    breaking (\hs -> and [t | (w, Health True, t) <- history hs, not w.well]) `shouldSatisfy` null
  it "takes a turn at each block and each time the two seconds are over, while the store is well" $
    breaking (\hs -> and [t | (w, h, t) <- history hs, w.well, case h of Health _ -> False; _ -> True])
      `shouldSatisfy` null
  it "takes none, from its start, before its follower was first in sync, whatever else happens" $
    breakingStart (\hs -> and [not t | (w, h, t) <- historyFrom fresh hs, not (fst (happen w h)).synced])
      `shouldSatisfy` null
  it "takes one as soon as the store is both well and in sync after its start, and leaves nothing undone then" $
    let ready v = v.well && v.synced
        waiting v = v.owed || v.block || v.due
     in breakingStart
          ( \hs ->
              and
                [ t && not (waiting later)
                | (w, h, t) <- historyFrom fresh hs,
                  let later = fst (happen w h),
                  ready later,
                  not (ready w)
                ]
          )
          `shouldSatisfy` null
  it "takes none while the store is unwell, from its start" $
    breakingStart (\hs -> and [not t | (w, h, t) <- historyFrom fresh hs, not (fst (happen w h)).well])
      `shouldSatisfy` null
  -- a store that has not heard its node's best block has only its own
  -- blocks to measure its check against, and passes
  it "deems the store well only when it has heard its node's best block, its blocks pass, and it is near" $
    [ (behind, ok)
    | behind <- Nothing : map Just [-1, 0, toInteger farthest, toInteger farthest + 1],
      ok <- [False, True],
      memberWell behind ok /= (ok && maybe False (<= toInteger farthest) behind)
    ]
      `shouldSatisfy` null
  it "deems a store that has not heard its node's best block unwell, whatever its blocks say" $ do
    memberWell Nothing True `shouldBe` False
    memberWell Nothing False `shouldBe` False
  -- the turns keep the fleet from a restart, whatever lag the operator
  -- allows for traffic
  it "takes no turn more than the restart distance behind, whatever lag the health allows" $ do
    let health behind =
          BlocksHealth {headers = Just 1000, blocks = 1000 - behind, maxLag = 100, age = 0, maxAge = Just 600}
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
      -- every fork at a height of 0 to 2, with a branch of the keeper's
      -- of 1 to 3 blocks above it and one of the store's of 0 to 3 other
      -- blocks, each block of the branches of work 1 or 2: 630 pairs, with
      -- branches of less, as much and more work than each other
      chains =
        [ (common <> ours, common <> theirs, f)
        | f <- [0 .. 2],
          k <- [1 .. 3],
          n <- [0 .. 3],
          let common = [(b, 1) | b <- [0 .. f]],
          ours <- worked [100 + f + 1 .. 100 + f + k],
          theirs <- worked [200 + f + 1 .. 200 + f + n]
        ]
      worked = mapM (\b -> [(b, 1), (b, 2)])
  it "agrees exactly when the block is on the store's chain" $
    [ (keeper, store, h)
    | (keeper, store, _) <- chains,
      h <- [0 .. length keeper - 1],
      (ballot keeper store h == Agrees) /= (map fst (drop h store) `startsWith` fst (keeper !! h))
    ]
      `shouldSatisfy` null
  it "never conflicts for a store whose chain the keeper's goes on from" $
    [ (keeper, h, top)
    | (keeper, _, _) <- chains,
      h <- [0 .. length keeper - 1],
      top <- [0 .. length keeper - 1],
      ballot keeper (take (top + 1) keeper) h == Conflicts
    ]
      `shouldSatisfy` null
  it "conflicts exactly for a store on another branch with at least as much work" $
    [ (keeper, store, h)
    | (keeper, store, f) <- chains,
      h <- [f + 1 .. length keeper - 1],
      let mine = heldAt store (length store - 1),
      (ballot keeper store h == Conflicts) /= (mine.work >= (heldAt keeper h).work)
    ]
      `shouldSatisfy` null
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
    forM_ [Agrees, Behind, Conflicts] $
      \v -> readVote (voteText v) `shouldBe` Just v

-- | A question asked through 'remembering', and the questions that reached
-- it: the work of a block, which its hash fixes, in the store.
asking :: Int -> IO (Int -> IO (Maybe Int), IO [Int])
asking n = do
  asked <- newIORef []
  ask <- remembering n (\k -> modifyIORef' asked (k :) >> return (Just (k * 10)))
  return (ask, reverse <$> readIORef asked)

-- | The questions that reach the node when these are asked through
-- 'remembering' with room for @n@: those not among the last @n@ different
-- ones asked before.
reaching :: Int -> [Int] -> [Int]
reaching n = reverse . snd . foldl step ([], [])
  where
    step (kept, reached) k =
      (take n (k : filter (/= k) kept), if k `elem` kept then reached else k : reached)

takings :: Spec
takings = describe "whether a store may take the keeping after the last keeper" $ do
  let -- the rule asks for the work alone, so each height is another
      at n w = Held {height = n, work = w}
      few = [1 .. 4]
      every = [(l, n, b) | l <- few, n <- few, b <- few]
      takes (l, n, b) = mayTakeAfter (Just (at 9 l)) (Just (at 5 n)) (at 1 b)
  it "it may at the last keeper's work, and at more" $ do
    takes (2, 2, 2) `shouldBe` True
    takes (2, 2, 3) `shouldBe` True
    takes (2, 3, 3) `shouldBe` True
  it "it may not while it, its node or both are below the last keeper's work" $ do
    takes (3, 2, 3) `shouldBe` False
    takes (3, 3, 2) `shouldBe` False
    takes (3, 2, 2) `shouldBe` False
  it "it may not while its node is behind it, whatever the last keeper had" $ do
    takes (1, 3, 2) `shouldBe` False
    mayTakeAfter Nothing (Just (at 3 3)) (at 2 2) `shouldBe` False
  it "with no last block, it may as soon as its node has its newest block" $ do
    mayTakeAfter Nothing (Just (at 1 1)) (at 1 1) `shouldBe` True
    mayTakeAfter Nothing (Just (at 1 1)) (at 2 2) `shouldBe` True
  it "it may not with a newest block that its node does not know" $ do
    mayTakeAfter Nothing Nothing (at 2 2) `shouldBe` False
    mayTakeAfter (Just (at 1 1)) Nothing (at 2 2) `shouldBe` False
  it "the fleet never goes back at a change of keeper, and every store at the last work or past it is let in" $
    [e | e@(l, n, b) <- every, takes e /= (minimum [n, b] >= l && maximum [l, n, b] == b)]
      `shouldBe` []

remembered :: Spec
remembered = describe "remembered answers of the node (the work of a block)" $ do
  it "give the node's answer, and ask it only for what is not kept, in every order of five questions" $
    forM_ [1 .. 3] $ \n -> forM_ (mapM (const [1 .. 3]) [1 .. 5 :: Int]) $ \ks -> do
      (ask, reached) <- asking n
      answers <- mapM ask ks
      answers `shouldBe` map (Just . (* 10)) ks
      reached >>= (`shouldBe` reaching n ks)
  it "keep at most so many, the last asked" $ do
    (ask, reached) <- asking 2
    mapM_ ask [1, 2, 1, 3, 1, 2]
    -- 2 went when 3 came: 1 was asked after it
    reached >>= (`shouldBe` [1, 2, 3, 2])
  it "do not keep that the node lacks a block: it may have it later" $ do
    has <- newIORef False
    ask <- remembering 4 $ \k -> readIORef has >>= \h -> return (if h then Just (k * 10) else Nothing)
    ask (1 :: Int) >>= (`shouldBe` Nothing)
    writeIORef has True
    ask 1 >>= (`shouldBe` Just 10)
  it "do not keep a failure: the node is asked again" $ do
    fails <- newIORef True
    ask <- remembering 4 $ \k ->
      readIORef fails >>= \f -> if f then throwIO (ErrorCall "down") else return (Just (k * 10))
    ask (1 :: Int) `shouldThrow` (== ErrorCall "down")
    writeIORef fails False
    answers <- forM [1, 1] ask
    answers `shouldBe` [Just 10, Just 10]
