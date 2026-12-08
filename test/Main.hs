-- | The test suite: the specs that hspec-discover finds ("Spec"), run
-- with ten cases a property unless the command line says otherwise
-- (@--qc-max-success@).
--
-- Ten, not QuickCheck's hundred: the edges of what a property states are
-- written out as examples beside it, where a reader sees them and every
-- run checks them, and the random cases are a few more on top of those.
-- A property that needs more says why in a comment at its own count
-- (@modifyMaxSuccess@), which this default does not override.
module Main (main) where

import Spec (spec)
import Test.Hspec.Runner (Config (..), defaultConfig, hspecWith)

main :: IO ()
main = hspecWith defaultConfig {configQuickCheckMaxSuccess = Just 10} spec
