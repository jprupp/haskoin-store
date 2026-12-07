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
    let rpc = ["--node-rpc", "http://user:password@127.0.0.1:1/"]
        refused why (code, _, err) = do
          code `shouldBe` ExitFailure 1
          unwords (words err) `shouldSatisfy` (why `isInfixOf`)
    -- each is refused before the store looks for anything or starts any
    -- container ("Haskoin.Store.Resolve")
    it "refuses --own-node with --node-rpc, and names both" $
      withProgram $ \run -> do
        let both = "--own-node (or OWN_NODE) and --node-rpc (or NODE_RPC) contradict each other"
        refused both =<< run [] (rpc <> ["--own-node"])
        refused both =<< run [("OWN_NODE", "true")] rpc
    it "refuses --peer with a node of the user's, whose peers are its own" $
      withProgram $ \run -> do
        let foreign' = "--peer (or PEERS) is for the store's own node"
        refused foreign' =<< run [] (rpc <> ["--peer", "192.0.2.1:18444"])
        refused foreign' =<< run [("PEERS", "192.0.2.1:18444,192.0.2.2")] rpc
    it "refuses a network that it does not know, and lists those it does" $
      withProgram $ \run ->
        refused "--net nowhere: unknown network; use one of btc, bch" =<< run [] ["--net", "nowhere"]
    it "refuses one of NODE_RPC_USER and NODE_RPC_PASSWORD without the other" $
      withProgram $ \run ->
        refused "NODE_RPC_USER and NODE_RPC_PASSWORD go together" =<< run [("NODE_RPC_USER", "me")] ["--own-node"]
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
          [ "--own-node",
            "[env: OWN_NODE]",
            "--peer HOST[:PORT]",
            "[env: PEERS]",
            "with no node to follow, the store's own node runs btc, the largest network",
            "the store's own Valkey in Podman",
            "the store asks it where"
          ]
  describe "The options of the peer-to-peer mode and of block files of the store's own" $ do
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
        text `shouldSatisfy` ("It must run on this machine" `isInfixOf`)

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
