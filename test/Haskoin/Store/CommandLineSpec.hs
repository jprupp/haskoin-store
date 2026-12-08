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
  describe "What the store follows, given on the command line" $ do
    let refused why (code, _, err) = do
          code `shouldBe` ExitFailure 1
          unwords (words err) `shouldSatisfy` (why `isInfixOf`)
    -- refused before the store looks for anything ("Haskoin.Store.Resolve")
    it "refuses a network that it does not know, and lists those it does" $
      withProgram $ \run ->
        refused "--net nowhere: unknown network; use one of btc, bch" =<< run [] ["--net", "nowhere"]
  describe "The options of ZeroMQ, given no more" $
    it "are refused as unknown: the store asks the node where it publishes" $
      withProgram $ \run -> do
        (code, _, err) <- run [] ["--node-zmq", "tcp://127.0.0.1:28332", "--version"]
        code `shouldBe` ExitFailure 1
        err `shouldSatisfy` ("Invalid option `--node-zmq'" `isInfixOf`)
  describe "The help" $
    it "says what each option of the start does, with its variable" $
      withProgram $ \run -> do
        (code, out, _) <- run [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        mapM_
          (\piece -> text `shouldSatisfy` (piece `isInfixOf`))
          [ "the store follows the node that bitcoin-cli would reach; with none there, it does not start",
            "port 6379 of this machine; with none there, the store does not start",
            "the store asks it where"
          ]
  describe "The options of the peer-to-peer mode, of block files and of the node and Valkey of the store's own" $ do
    let gone =
          [ ("--discover", []),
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
            ("--blocks-dir", ["/srv/blocks"]),
            ("--own-node", []),
            ("--peer", ["192.0.2.1:18444"])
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
        text `shouldSatisfy` ("It must run on this machine" `isInfixOf`)
        text `shouldSatisfy` ("or its blocks folder be mounted here (--node-blocks)" `isInfixOf`)

  describe "The limit of the age of the best block, --block-timeout or BLOCK_TIMEOUT" $ do
    it "is in the help, with the variable and the limit that the chain gives without it" $
      withProgram $ \run -> do
        (code, out, _) <- run [] ["--help"]
        code `shouldBe` ExitSuccess
        let text = unwords (words out)
        mapM_
          (\piece -> text `shouldSatisfy` (piece `isInfixOf`))
          [ "--block-timeout SECONDS",
            "[env: BLOCK_TIMEOUT]",
            "without it, the limit follows the chain",
            "4 hours on Bitcoin, 8 hours on Bitcoin Cash, 90 minutes on Bitcoin Cash once it has switched"
          ]
    it "is a number of seconds, as an option and as a variable, and is refused otherwise" $
      withProgram $ \run -> do
        (code, _, _) <- run [] ["--block-timeout", "600", "--version"]
        code `shouldBe` ExitSuccess
        (code', _, _) <- run [("BLOCK_TIMEOUT", "600")] ["--version"]
        code' `shouldBe` ExitSuccess
        (bad, _, err) <- run [] ["--block-timeout", "soon", "--version"]
        bad `shouldBe` ExitFailure 1
        err `shouldSatisfy` ("option --block-timeout: cannot parse value `soon'" `isInfixOf`)
        (bad', _, err') <- run [("BLOCK_TIMEOUT", "soon")] ["--version"]
        bad' `shouldBe` ExitFailure 1
        err' `shouldSatisfy` ("The environment variable BLOCK_TIMEOUT cannot be read" `isInfixOf`)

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
      let theirs =
            [ "NET",
              "NODE_RPC",
              "NODE_RPC_SOCKET",
              "NODE_ZMQ",
              "NODE_BLOCKS",
              "OWN_BLOCKS",
              "BLOCKS_DIR",
              "OWN_NODE",
              "PEERS",
              "NODE_RPC_USER",
              "NODE_RPC_PASSWORD",
              "REDIS_URL"
            ]
      outer <- filter ((`notElem` theirs) . fst) <$> getEnvironment
      action $ \vars args ->
        readCreateProcessWithExitCode (proc program args) {env = Just (vars <> outer)} ""

-- | Where the program is, beside the test suite: it may not be built.
programPath :: IO FilePath
programPath = do
  here <- getExecutablePath
  return (takeDirectory (takeDirectory here) </> "haskoin-store" </> "haskoin-store")
