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
import System.Directory (doesFileExist)
import System.Environment (getEnvironment, getExecutablePath)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Test.Hspec

spec :: Spec
spec = do
  describe "The node that the store follows, --node-rpc and --node-zmq" $ do
    let rpc = ["--node-rpc", "http://user:password@127.0.0.1:1/"]
        zmq = ["--node-zmq", "tcp://127.0.0.1:1"]
        refused why (code, _, err) = do
          code `shouldBe` ExitFailure 1
          unwords (words err) `shouldSatisfy` (why `isInfixOf`)
    it "is needed: a store given neither refuses to start, and says what to give" $
      withProgram $ \run -> do
        let none = "The store follows a node, and needs its RPC (--node-rpc or NODE_RPC) and its ZeroMQ socket"
        refused none =<< run [] []
        refused none =<< run [] ["--net", "btcreg"]
    it "is refused without --node-zmq, which says when the node moves" $
      withProgram $ \run ->
        refused "the store follows a node by what it publishes, and asks nothing on a clock" =<< run [] rpc
    it "is refused without --node-rpc, over which what the node publishes is fetched" $
      withProgram $ \run ->
        refused "what the node publishes is fetched over its RPC" =<< run [] zmq
  describe "The options of the peer-to-peer mode and of block files of the store's own" $ do
    let gone =
          [ ("--discover", []),
            ("--peer", ["127.0.0.1:18444"]),
            ("--peer-permission", ["relay"]),
            ("--foreign-peers", []),
            ("--no-serve", []),
            ("--listen", ["127.0.0.1:8333"]),
            ("--no-listen", []),
            ("--max-inbound", ["8"]),
            ("--no-v2-transport", []),
            ("--utxo-commitment", []),
            ("--script-cache", ["10"]),
            ("--min-peers", ["1"]),
            ("--max-peers", ["8"]),
            ("--block-window", ["16"]),
            ("--peer-timeout", ["30"]),
            ("--block-stall", ["10"]),
            ("--block-ping", ["5"]),
            ("--max-peer-life", ["60"]),
            ("--mempool-wait", ["20"]),
            ("--max-mempool", ["300"]),
            ("--mempool-timeout", ["14"]),
            ("--own-blocks", []),
            ("--blocks-dir", ["/srv/blocks"])
          ]
    it "are gone: each is refused as unknown, and none is in the help" $
      withProgram $ \run -> do
        (_, out, _) <- run [] ["--help"]
        mapM_
          ( \(name, value) -> do
              (code, _, err) <- run [] (name : value <> ["--version"])
              code `shouldBe` ExitFailure 1
              err `shouldSatisfy` (("Invalid option `" <> name <> "'") `isInfixOf`)
              out `shouldNotSatisfy` ((name <> " ") `isInfixOf`)
          )
          gone
  describe "The node's block files, --node-blocks or NODE_BLOCKS" $
    it "are in the help, with the variable and what the store does with them" $
      withProgram $ \run -> do
        (code, out, _) <- run [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        text `shouldSatisfy` ("--node-blocks DIR" `isInfixOf`)
        text `shouldSatisfy` ("[env: NODE_BLOCKS]" `isInfixOf`)
        text `shouldSatisfy` ("which the store reads in place: it keeps no block files of its own" `isInfixOf`)
        text `shouldSatisfy` ("The node must run on this machine" `isInfixOf`)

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
      let theirs = ["NODE_RPC", "NODE_ZMQ", "NODE_BLOCKS", "OWN_BLOCKS", "BLOCKS_DIR"]
      outer <- filter ((`notElem` theirs) . fst) <$> getEnvironment
      action $ \vars args ->
        readCreateProcessWithExitCode (proc program args) {env = Just (vars <> outer)} ""

-- | Where the program is, beside the test suite: it may not be built.
programPath :: IO FilePath
programPath = do
  here <- getExecutablePath
  return (takeDirectory (takeDirectory here) </> "haskoin-store" </> "haskoin-store")
