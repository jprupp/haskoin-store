-- |
-- Module      : Haskoin.Store.OwnProcess
-- Stability   : experimental
--
-- Examples that each run in a process of their own.
module Haskoin.Store.OwnProcess (inProcessOfItsOwn) where

import Control.Monad (unless)
import Data.ByteString.Char8 qualified as C
import Data.List (intercalate)
import Data.Maybe (isJust)
import System.Directory (getCurrentDirectory)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import Test.Hspec (Spec, expectationFailure, it, runIO)
import Test.Hspec.Core.Spec (getSpecDescriptionPath)
import Testbed (command, run, withWorkspace)

-- | An example that runs in a process of its own. A test that measures or
-- changes the whole process (its capabilities, its signals) cannot share it
-- with the other tests of the suite, which run side by side in one process.
--
-- The example is this program again, started with @--match@ on its own
-- path, which runs only that item; it passes when that process passes, and
-- shows its output when it fails. The child gets no @+RTS@ options of its
-- own, so those of the program's @-with-rtsopts@ apply. In the child
-- the item runs the action itself.
inProcessOfItsOwn :: String -> IO () -> Spec
inProcessOfItsOwn name action = do
  path <- getSpecDescriptionPath
  child <- runIO (isJust <$> lookupEnv childVariable)
  if child
    then it name action
    else it name . withWorkspace $ \w -> do
      self <- getExecutablePath
      here <- getCurrentDirectory
      let match = "/" <> intercalate "/" (path <> [name]) <> "/"
      -- --fail-on=empty: a path that names no item fails, rather than pass
      (code, out, err) <-
        run w (command "env") ["-C", here, childVariable <> "=1", self, "--fail-on=empty", "--match", match] ""
      unless (code == ExitSuccess) $
        expectationFailure (unlines ["the child process ended " <> show code, C.unpack out, C.unpack err])
  where
    childVariable = "HASKOIN_STORE_TEST_CHILD"
