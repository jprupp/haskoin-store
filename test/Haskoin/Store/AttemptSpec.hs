module Haskoin.Store.AttemptSpec (spec) where

import Data.IORef (modifyIORef', newIORef, readIORef)
import Haskoin.Store.Attempt
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = describe "Attempt" $ do
  let step :: Int -> Attempt String Int
      step n
        | n `mod` 4 == 0 = failWith ("four " <> show n)
        | n `mod` 4 == 1 = io (pure (n + 1))
        | n `mod` 4 == 2 = attempt (pure (Right (n * 2)))
        | otherwise = orFail (Left "three")
  prop "obeys the monad laws" $ \(a :: Int) (b :: Int) (c :: Int) -> ioProperty $ do
    let k n = step (n + b)
        h n = step (n + c)
    results <-
      mapM
        runAttempt
        [pure a >>= k, k a, step a >>= pure, step a, (step a >>= k) >>= h, step a >>= (\x -> k x >>= h)]
    pure $ case results of
      [l1, l2, r1, r2, s1, s2] -> (l1 === l2) .&&. (r1 === r2) .&&. (s1 === s2)
      _ -> property False
  prop "applies as it binds" $ \(a :: Int) (b :: Int) -> ioProperty $ do
    x <- runAttempt ((+) <$> step a <*> step b)
    y <- runAttempt (step a >>= \p -> step b >>= \q -> pure (p + q))
    pure (x === y)
  it "ends at the first failure, and runs nothing after it" $ do
    ran <- newIORef (0 :: Int)
    let count = io (modifyIORef' ran (+ 1))
    r <- runAttempt (count >> failWith "first" >> count >> failWith "second" :: Attempt String ())
    n <- readIORef ran
    (r, n) `shouldBe` (Left "first", 1)
  it "gives another type to a failure, and keeps a result" $ do
    bad <- runAttempt (mapFailure length (failWith "abc" :: Attempt String ()))
    good <- runAttempt (mapFailure length (pure 'x' :: Attempt String Char))
    (bad, good) `shouldBe` (Left 3, Right 'x')
