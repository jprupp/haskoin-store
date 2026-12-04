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
-- The program is beside the test suite, in the build folder of Stack and
-- of Cabal (@build\/haskoin-store\/haskoin-store@ next to
-- @build\/spec\/spec@). A suite run without it says that the tests are
-- pending.
module Haskoin.Store.CommandLineSpec (spec, programPath) where

import Data.List (isInfixOf)
import Haskoin.Store.Manager.Node (discoveryOn)
import System.Directory (doesFileExist)
import System.Environment (getEnvironment, getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Test.Hspec

spec :: Spec
spec = do
  describe "Peer discovery with the node of --node-rpc" $ do
    -- discoveryOn: whether --discover, any --peer, and --node-rpc were given
    it "is on for a store given nothing to connect to, as before" $
      discoveryOn False False False `shouldBe` True
    it "is off with --node-rpc: no DNS seed, no relayed address" $
      discoveryOn False False True `shouldBe` False
    it "is off with --peer alone, as before" $
      discoveryOn False True False `shouldBe` False
    it "follows an explicit --discover" $
      discoveryOn True False False `shouldBe` True
    it "is said in the help of --discover and of --node-rpc" $
      withProgram $ \run -> do
        (code, out, _) <- run [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        text `shouldSatisfy` ("refused with --node-rpc, which follows a node and has no peers" `isInfixOf`)
        text `shouldSatisfy` ("--peer and --discover are refused with it" `isInfixOf`)
        text `shouldSatisfy` ("the node of --node-rpc is no peer" `isInfixOf`)
  describe "A store that follows a node, with --node-rpc" $ do
    let rpc = ["--node-rpc", "http://user:password@127.0.0.1:1/"]
        zmq = ["--node-zmq", "tcp://127.0.0.1:1"]
        refused why (code, _, err) = do
          code `shouldBe` ExitFailure 1
          unwords (words err) `shouldSatisfy` (why `isInfixOf`)
    it "is refused without --node-zmq, which says when the node moves" $
      withProgram $ \run ->
        refused "the store follows a node by what it publishes, and asks nothing on a clock" =<< run [] rpc
    it "is refused with --peer or --discover, since it has no peers" $
      withProgram $ \run -> do
        let none = "a store that follows a node has no peers"
        refused none =<< run [] (rpc <> zmq <> ["--discover"])
        refused none =<< run [] (rpc <> zmq <> ["--peer", "127.0.0.1:18444"])
  describe "The node's block files, --node-blocks or NODE_BLOCKS, and --own-blocks or OWN_BLOCKS" $ do
    let rpc = ["--node-rpc", "http://user:password@127.0.0.1:1/", "--node-zmq", "tcp://127.0.0.1:1"]
        refused why (code, _, err) = do
          code `shouldBe` ExitFailure 1
          unwords (words err) `shouldSatisfy` (why `isInfixOf`)
    it "are in the help, with their variables and what each does" $
      withProgram $ \run -> do
        (code, out, _) <- run [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        text `shouldSatisfy` ("--node-blocks DIR" `isInfixOf`)
        text `shouldSatisfy` ("[env: NODE_BLOCKS]" `isInfixOf`)
        text `shouldSatisfy` ("reads in place and keeps no block files of its own" `isInfixOf`)
        text `shouldSatisfy` ("--own-blocks" `isInfixOf`)
        text `shouldSatisfy` ("[env: OWN_BLOCKS]" `isInfixOf`)
        text `shouldSatisfy` ("a second copy of the chain" `isInfixOf`)
    it "refuse the folder of a node without the node, from the option or the variable" $
      withProgram $ \run -> do
        let alone = "--node-blocks (or NODE_BLOCKS) needs --node-rpc (or NODE_RPC)"
        refused alone =<< run [] ["--node-blocks", "/var/lib/bitcoind/blocks"]
        refused alone =<< run [("NODE_BLOCKS", "/var/lib/bitcoind/blocks")] []
    it "refuse the folder of a node with files of the store's own, from options or variables" $
      withProgram $ \run -> do
        let both = "cannot be given together: the store reads the node's files, or keeps its own"
        refused both =<< run [] (rpc <> ["--node-blocks", "/var/lib/bitcoind/blocks", "--own-blocks"])
        refused both =<< run [("NODE_BLOCKS", "/b"), ("OWN_BLOCKS", "true")] rpc
  describe "The wait for a peer's mempool, --mempool-wait or MEMPOOL_WAIT" $ do
    it "is in the help, with its variable and its default of twenty seconds" $
      withProgram $ \run -> do
        (code, out, _) <- run [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        text `shouldSatisfy` ("--mempool-wait SECONDS" `isInfixOf`)
        text `shouldSatisfy` ("[env: MEMPOOL_WAIT] (default: 20)" `isInfixOf`)
    it "takes its default from the variable" $
      withProgram $ \run -> do
        (_, out, _) <- run [("MEMPOOL_WAIT", "3")] ["--help"]
        unwords (words out) `shouldSatisfy` ("[env: MEMPOOL_WAIT] (default: 3)" `isInfixOf`)
    it "takes a number of seconds on the command line" $
      withProgram $ \run -> do
        (code, _, _) <- run [] ["--mempool-wait", "3", "--version"]
        code `shouldBe` ExitSuccess
        (code', _, err) <- run [] ["--mempool-wait", "soon", "--version"]
        code' `shouldBe` ExitFailure 1
        err `shouldSatisfy` ("--mempool-wait" `isInfixOf`)
    it "refuses no time at all, from the command line, which comes first, and from the variable" $
      withProgram $ \run -> do
        let refused (code, _, err) = do
              code `shouldBe` ExitFailure 1
              err `shouldSatisfy` ("--mempool-wait (or MEMPOOL_WAIT) must be at least 1 second" `isInfixOf`)
        refused =<< run [] ["--mempool-wait", "0"]
        refused =<< run [] ["--mempool-wait", "-5"]
        refused =<< run [("MEMPOOL_WAIT", "3")] ["--mempool-wait", "0"]
        refused =<< run [("MEMPOOL_WAIT", "0")] []

-- | Run an action with a way to run the program: with variables added to
-- the environment of the tests, less any of the program's that the
-- action does not set, and arguments. Gives how it ended, what it wrote
-- and what it wrote as errors.
withProgram ::
  (([(String, String)] -> [String] -> IO (ExitCode, String, String)) -> Expectation) ->
  Expectation
withProgram action = do
  program <- programPath
  built <- doesFileExist program
  if not built
    then pendingWith ("The program is not built at " <> program)
    else do
      outer <- filter ((`notElem` ["MEMPOOL_WAIT", "NODE_BLOCKS", "OWN_BLOCKS"]) . fst) <$> getEnvironment
      action $ \vars args ->
        readCreateProcessWithExitCode (proc program args) {env = Just (vars <> outer)} ""

-- | Where the program is, beside the test suite: it may not be built.
programPath :: IO FilePath
programPath = do
  here <- getExecutablePath
  return (takeDirectory (takeDirectory here) </> "haskoin-store" </> "haskoin-store")
