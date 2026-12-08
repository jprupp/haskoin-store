module Haskoin.Store.Database.Views.ReadersSpec (spec) where

import Control.Monad (forM_)
import Data.List (nub, sort)
import Data.Map.Strict qualified as Map
import Haskoin.Store.Database.Views.Readers
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, forAll, frequency, listOf, sublistOf)

-- | Views of blocks named by small numbers, with snapshots named by
-- numbers too.
type Small = Views Int Int

-- | What a step of a run does.
data Step
  = -- | take a view of a block
    Take Int
  | -- | let go of every view but those of these blocks
    Keep [Int]
  | -- | a request starts to read the view of a block
    Enter Int
  | -- | the request of this number among those reading is done
    Leave Int
  deriving (Show)

step :: Gen Step
step =
  frequency
    [ (3, Take <$> chooseInt (0, 3)),
      (2, Keep <$> sublistOf [0 .. 3]),
      (4, Enter <$> chooseInt (0, 3)),
      (4, Leave <$> chooseInt (0, 7))
    ]

-- | A run of the machine as "Haskoin.Store.Database.Views" drives it: the
-- views, the next fresh snapshot, the requests reading (each with its
-- block and its snapshot), every snapshot made and every one released, in
-- order.
data Run = Run
  { views :: Small,
    fresh :: Int,
    reading :: [(Int, Int)],
    made :: [Int],
    released :: [Int]
  }

start :: Run
start = Run Map.empty 0 [] [] []

-- | A step of a run.
run :: Run -> Step -> Run
run r = \case
  Take b ->
    let (spare, v) = took b r.fresh r.views
     in r
          { views = v,
            fresh = r.fresh + 1,
            made = r.fresh : r.made,
            released = maybe [] pure spare <> r.released
          }
  Keep bs ->
    let (free, v) = letGo (`elem` bs) r.views
     in r {views = v, released = free <> r.released}
  Enter b -> case enter b r.views of
    Just (s, v) -> r {views = v, reading = (b, s) : r.reading}
    Nothing -> r
  Leave i
    | null r.reading -> r
    | otherwise ->
        let k = i `mod` length r.reading
            (b, _) = r.reading !! k
            (free, v) = leave b r.views
         in r
              { views = v,
                reading = take k r.reading <> drop (k + 1) r.reading,
                released = maybe [] pure free <> r.released
              }

-- | What must hold after every step: no snapshot released twice, none
-- released while a request reads it, every one made either released or in
-- a view, and each count of readers the number of requests reading.
sound :: Run -> [String]
sound r =
  [ "released twice" | length (nub r.released) /= length r.released ]
    <> [ "released while read" | any ((`elem` r.released) . snd) r.reading ]
    <> [ "lost or made up" | sort r.made /= sort (r.released <> map snapshotOf (Map.elems r.views)) ]
    <> [ "miscounted" | Map.map readersOf r.views /= Map.mapWithKey count r.views ]
  where
    count b _ = fromIntegral (length (filter ((== b) . fst) r.reading))

-- | A request enters the view of a block; the views as they were if it
-- may not, which the checks of the counts then see.
entered :: Int -> Small -> Small
entered b v = maybe v snd (enter b v)

spec :: Spec
spec = describe "readers of the views of the database" $ do
  it "takes a view of a block once, and gives back a second snapshot of it" $ do
    let (spare1, v1) = took 1 10 (Map.empty :: Small)
        (spare2, v2) = took 1 11 v1
    (spare1, spare2) `shouldBe` (Nothing, Just 11)
    Map.map snapshotOf v2 `shouldBe` Map.fromList [(1, 10)]
  it "releases at once a view that nobody reads" $ do
    let (_, v) = took 1 10 (Map.empty :: Small)
    fst (letGo (const False) v) `shouldBe` [10]
  it "dooms a view that is read, and releases it with its last reader" $ do
    let (_, v0) = took 1 10 (Map.empty :: Small)
        v1 = entered 1 v0
        v2 = entered 1 v1
        (free, v3) = letGo (const False) v2
    (free, held v3) `shouldBe` ([], [])
    -- nobody new may start to read it
    fmap fst (enter 1 v3) `shouldBe` Nothing
    let (first, v4) = leave 1 v3
        (lastOne, v5) = leave 1 v4
    (first, lastOne, Map.null v5) `shouldBe` (Nothing, Just 10, True)
  it "keeps a doomed view that is taken again, and no longer dooms it" $ do
    let (_, v0) = took 1 10 (Map.empty :: Small)
        v1 = entered 1 v0
        (_, v2) = letGo (const False) v1
        (spare, v3) = took 1 11 v2
    (spare, held v3) `shouldBe` (Just 11, [1])
    -- its reader leaves, and the view stays
    fst (leave 1 v3) `shouldBe` Nothing
  -- before the count was a machine of its own, a reader that left
  -- without entering counted minus one
  it "never counts fewer than no reader" $ do
    let (_, v0) = took 1 10 (Map.empty :: Small)
        (free, v1) = leave 1 v0
    (free, Map.map readersOf v1) `shouldBe` (Nothing, Map.fromList [(1, 0)])
  prop "releases each snapshot once, never while read, and loses none" $
    forAll (listOf step) $ \steps -> do
      concatMap sound (scanl run start steps) `shouldBe` []
      -- once every reader is done and every view let go, all are released
      let end = foldl' run (foldl' run start steps) (replicate (length steps) (Leave 0) <> [Keep []])
      sort end.released `shouldBe` sort end.made
  it "lets two requests of one view leave in either order" $
    forM_ (mapM (const [0, 1]) [1, 2 :: Int]) $ \order -> do
      let r = foldl' run start ([Take 0, Enter 0, Enter 0, Keep []] <> map Leave order)
      (r.released, concatMap sound [r]) `shouldBe` ([0], [])

  -- What Liquid Haskell once proved of one view, as properties of the
  -- functions that the store calls, on a map of one view
  describe "one view" $ do
    it "is released when let go only if nobody reads it, and keeps its count otherwise" $
      forM_ views $ \v -> case letGo (const False) (Map.singleton (0 :: Int) v) of
        ([s], rest) -> (s, readersOf v, Map.null rest) `shouldBe` (snapshotOf v, 0, True)
        (_, rest) -> Map.map readersOf rest `shouldBe` Map.singleton 0 (readersOf v)
    it "counts one reader more for one that enters, unless it is doomed" $
      forM_ views $ \v -> case enter 0 (Map.singleton (0 :: Int) v) of
        Just (s, m) ->
          (s, isDoomed v, Map.map readersOf m)
            `shouldBe` (snapshotOf v, False, Map.singleton 0 (readersOf v + 1))
        Nothing -> isDoomed v `shouldBe` True
    it "counts one reader less for one that leaves, and releases only for the last of a doomed view" $
      forM_ views $ \v -> case leave 0 (Map.singleton (0 :: Int) v) of
        (Just s, m) -> (s, readersOf v, isDoomed v, Map.null m) `shouldBe` (snapshotOf v, 1, True, True)
        (Nothing, m) ->
          Map.map readersOf m `shouldBe` Map.singleton 0 (if readersOf v > 0 then readersOf v - 1 else 0)
  where
    -- every view of up to three readers, live and doomed
    views :: [View Int]
    views = [k 7 n | k <- [Live, Doomed], n <- [0 .. 3]]

