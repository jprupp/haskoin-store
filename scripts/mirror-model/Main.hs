{-# LANGUAGE OverloadedRecordDot #-}

-- The model checker of Haskoin.Store.Mirror as a program of its own, for
-- scripts/check-mirror.sh: it goes through the worlds of
-- Haskoin.Store.Mirror.Model, all of them or those numbered on the command
-- line, and says how many states each has, or what went wrong and after
-- which steps. "longer" goes through the larger worlds instead, which
-- take minutes.
import Control.Monad (forM, unless)
import Data.Maybe (isJust)
import Haskoin.Store.Mirror.Model
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let numbered = zip (map show [0 :: Int ..]) scenarios
      extra = zip (map (("longer " <>) . show) [0 :: Int ..]) apart
      chosen = case args of
        [] -> numbered
        "longer" : [] -> extra
        "longer" : ns -> [(i, sc) | (i, sc) <- extra, drop 7 i `elem` ns]
        ns -> [(i, sc) | (i, sc) <- numbered, i `elem` ns]
  failed <- forM chosen $ \(i, sc) -> do
    let result = explore sc
    putStrLn (i <> ". " <> sc.name)
    putStrLn ("   " <> describeResult result)
    return (isJust result.failure)
  let bad = length (filter id failed)
  unless (bad == 0) $ do
    putStrLn (show bad <> " of " <> show (length chosen) <> " worlds failed")
    exitFailure
  putStrLn ("All " <> show (length chosen) <> " worlds pass")
