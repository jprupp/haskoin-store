-- | The test suite: the specs that hspec-discover finds ("Spec"), run
-- with ten cases a property unless the command line says otherwise
-- (@--qc-max-success@).
--
-- Ten, not QuickCheck's hundred: the edges of what a property states are
-- written out as examples beside it, where a reader sees them and every
-- run checks them, and the random cases are a few more on top of those.
-- A property that needs more says why in a comment at its own count
-- (@modifyMaxSuccess@), which this default does not override.
--
-- Every example is @parallel@: hspec runs as many at once as @--jobs@
-- says. The default is one, so that a run without the option runs one
-- example at a time, as each process of @haskell-dev@'s split does; the
-- Nix check gives @--jobs@ (@testFlags@ of its flake). A group that shares a node, a
-- Redis or a store for its examples (@aroundAll@) is @sequential@, which
-- hspec runs one example at a time, in the order of the listing.
--
-- The limit of open files is raised first, as the program does: the
-- databases that the examples open hold more than a thousand files together,
-- and 1,024 is the usual limit of a shell, which a build that root starts
-- with Nix gets too.
module Main (main) where

import Haskoin.Store.Settled.Build.Machine (raiseOpenFiles)
import Spec (spec)
import Test.Hspec (parallel)
import Test.Hspec.Runner (Config (..), defaultConfig, hspecWith)

main :: IO ()
main = raiseOpenFiles >> hspecWith config (parallel spec)
  where
    config = defaultConfig {configQuickCheckMaxSuccess = Just 10, configConcurrentJobs = Just 1}
