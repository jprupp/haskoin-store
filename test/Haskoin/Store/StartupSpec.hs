-- |
-- Module      : Haskoin.Store.StartupSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the store refuses of a Redis at its start, by the text of its
-- @INFO memory@ ('Haskoin.Store.Startup.evictionProblem').
module Haskoin.Store.StartupSpec (spec) where

import Data.ByteString.Char8 qualified as C
import Data.Either (isLeft)
import Data.Text qualified as T
import Haskoin.Store.Startup (evictionProblem)
import Test.Hspec

spec :: Spec
spec =
  describe "The eviction policy of a Redis" $ do
    it "is taken when it evicts nothing, or only keys with an expiry, which the store sets on none" $
      mapM_
        (\p -> evictionProblem (info "128000000" p) `shouldBe` Right ())
        ["noeviction", "volatile-lru", "volatile-lfu", "volatile-random", "volatile-ttl"]
    it "is refused when it evicts any key, with maxmemory set or not, and the refusal names it" $
      mapM_
        ( \(m, p) -> case evictionProblem (info m p) of
            Left why -> T.unpack why `shouldContain` C.unpack p
            Right () -> expectationFailure ("Taken: " <> C.unpack p <> " with maxmemory " <> C.unpack m)
        )
        [(m, p) | m <- ["0", "128000000"], p <- ["allkeys-lru", "allkeys-lfu", "allkeys-random", "allkeys-later"]]
    it "is refused when the text does not say it" $
      evictionProblem "# Memory\r\nused_memory:1000\r\n" `shouldSatisfy` isLeft
  where
    -- the text of INFO memory, with its lines ended as Redis ends them
    info m p =
      C.intercalate "\r\n" ["# Memory", "used_memory:1000", "maxmemory:" <> m, "maxmemory_policy:" <> p, ""]
