-- |
-- Module      : Haskoin.Store.CommandLineSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The command line of the program, run as it was built. Its parser is in
-- @app\/Main.hs@, which the tests cannot import, so they run the program
-- with arguments and an environment, and read what it says and how it
-- ends: an option that its variable does not set, or a value that is not
-- refused, shows there.
--
-- The program is where the builder of the test suite put it ('programPath'):
-- beside it for Stack, in the folder of the package's programs for Cabal.
-- A suite run without it fails these tests.
module Haskoin.Store.CommandLineSpec (spec, runStore, storeWith) where

import Data.ByteString.Char8 qualified as C
import Data.List (isInfixOf)
import System.Environment (getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath (joinPath, splitDirectories, takeDirectory, (</>))
import Test.Hspec
import Testbed (Workspace, command, run, withWorkspace)

spec :: Spec
spec = do
  describe "What the store follows, given on the command line" $ do
    let refused why (code, _, err) = do
          code `shouldBe` ExitFailure 1
          unwords (words err) `shouldSatisfy` (why `isInfixOf`)
    -- refused before the store looks for anything ("Haskoin.Store.Resolve")
    it "refuses a network that it does not know, and lists those it does" $
      withWorkspace $ \w ->
        refused "--net nowhere: unknown network; use one of btc, bch" =<< runStore w [] ["--net", "nowhere"]
  describe "The help" $
    it "says what each option of the start does, with its variable" $
      withWorkspace $ \w -> do
        (code, out, _) <- runStore w [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        mapM_
          (\piece -> text `shouldSatisfy` (piece `isInfixOf`))
          [ "the store follows the node that bitcoin-cli would reach; with none there, it does not start",
            "port 6379 of this machine; with none there, the store does not start",
            "the store asks it where"
          ]
  describe "The node's block files, --node-blocks or NODE_BLOCKS" $
    it "are in the help, with the variable and what the store does with them" $
      withWorkspace $ \w -> do
        (code, out, _) <- runStore w [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        text `shouldSatisfy` ("--node-blocks DIR" `isInfixOf`)
        text `shouldSatisfy` ("[env: NODE_BLOCKS]" `isInfixOf`)
        text `shouldSatisfy` ("which the store reads in place: it keeps no block files of its own" `isInfixOf`)
        text `shouldSatisfy` ("It must run on this machine" `isInfixOf`)
        text `shouldSatisfy` ("or its blocks folder be mounted here (--node-blocks)" `isInfixOf`)

  describe "The limit of the age of the best block, --block-timeout or BLOCK_TIMEOUT" $ do
    it "is in the help, with the variable and the limit that the chain gives without it" $
      withWorkspace $ \w -> do
        (code, out, _) <- runStore w [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        mapM_
          (\piece -> text `shouldSatisfy` (piece `isInfixOf`))
          [ "--block-timeout SECONDS",
            "[env: BLOCK_TIMEOUT]",
            "without it, the limit follows the chain",
            "4 hours on Bitcoin, 8 hours on Bitcoin Cash, 90 minutes on Bitcoin Cash once it has switched",
            "-1 means no limit on any network"
          ]
    it "is a number of seconds, as an option and as a variable, and is refused otherwise" $
      withWorkspace $ \w -> do
        (code, _, _) <- runStore w [] ["--block-timeout", "600", "--version"]
        code `shouldBe` ExitSuccess
        (code', _, _) <- runStore w [("BLOCK_TIMEOUT", "600")] ["--version"]
        code' `shouldBe` ExitSuccess
        (bad, _, err) <- runStore w [] ["--block-timeout", "soon", "--version"]
        bad `shouldBe` ExitFailure 1
        err `shouldSatisfy` ("option --block-timeout: cannot read a block timeout from \"soon\"" `isInfixOf`)
        (bad', _, err') <- runStore w [("BLOCK_TIMEOUT", "soon")] ["--version"]
        bad' `shouldBe` ExitFailure 1
        err' `shouldSatisfy` ("The environment variable BLOCK_TIMEOUT cannot be read" `isInfixOf`)
    it "is -1 for no limit, as an option and as a variable, and any other negative is refused" $
      withWorkspace $ \w -> do
        (code, _, _) <- runStore w [] ["--block-timeout", "-1", "--version"]
        code `shouldBe` ExitSuccess
        (code', _, _) <- runStore w [] ["--block-timeout=-1", "--version"]
        code' `shouldBe` ExitSuccess
        (code'', _, _) <- runStore w [("BLOCK_TIMEOUT", "-1")] ["--version"]
        code'' `shouldBe` ExitSuccess
        (bad, _, err) <- runStore w [] ["--block-timeout", "-2", "--version"]
        bad `shouldBe` ExitFailure 1
        err `shouldSatisfy` ("other negative numbers are refused" `isInfixOf`)
        (bad', _, err') <- runStore w [("BLOCK_TIMEOUT", "-2")] ["--version"]
        bad' `shouldBe` ExitFailure 1
        err' `shouldSatisfy` ("The environment variable BLOCK_TIMEOUT cannot be read" `isInfixOf`)

-- | Run the program in a workspace until it ends, with variables and
-- arguments ('storeWith'). Gives how it ended, what it wrote and what it
-- wrote as errors.
runStore :: Workspace -> [(String, String)] -> [String] -> IO (ExitCode, String, String)
runStore w vars args = do
  (code, out, err) <- (\line -> run w (command "env") line "") =<< storeWith vars args
  pure (code, C.unpack out, C.unpack err)

-- | The arguments with which @env@ runs the program: with the environment
-- of the tests and these variables, less any of the program's that are not
-- among them.
storeWith :: [(String, String)] -> [String] -> IO [String]
storeWith vars args = do
  program <- programPath
  pure (concatMap (\name -> ["-u", name]) theirs <> given <> [program] <> args)
  where
    given = [name <> "=" <> value | (name, value) <- vars]
    theirs = ["NET", "NODE_RPC", "NODE_BLOCKS", "REDIS_URL"]

-- | Where the program is, from where the test suite is: it may not be
-- built. Stack puts the two side by side, @...\/build\/spec\/spec@ and
-- @...\/build\/haskoin-store\/haskoin-store@. Cabal puts each component
-- of the package in a folder of its own, the tests in @t\/spec@ and the
-- programs in @x\/NAME@, under the same folders below them:
-- @...\/haskoin-store-VERSION\/t\/spec\/noopt\/build\/spec\/spec@ and
-- @...\/haskoin-store-VERSION\/x\/haskoin-store\/noopt\/build\/haskoin-store\/haskoin-store@.
programPath :: IO FilePath
programPath = programBeside <$> getExecutablePath

-- | The program's path for a test suite at this path ('programPath').
programBeside :: FilePath -> FilePath
programBeside here = go [] (reverse folders)
  where
    -- the folders of the path, less the suite's own folder and file
    folders = splitDirectories (takeDirectory (takeDirectory here))
    -- from the deepest folder up, to the last @t\/spec@ of the path
    go below ("spec" : "t" : above) = joinPath (reverse above <> ["x", "haskoin-store"] <> below) </> program
    go below (f : above) = go (f : below) above
    go _ [] = joinPath folders </> program
    program = "haskoin-store" </> "haskoin-store"
