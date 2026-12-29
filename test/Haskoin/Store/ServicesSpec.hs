-- |
-- Module      : Haskoin.Store.ServicesSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : Linux
--
-- The passwords of the Valkey and the nodes of the tests
-- ("Haskoin.Store.Integration.Valkey", "Haskoin.Store.Integration.Node") stay
-- off the command lines of the machine, which every user can read: while
-- both run, no command line of any process (@\/proc\/PID\/cmdline@, what @ps@
-- shows) holds the password of either, nor that of the podman that runs
-- them, if there is one. The files that hold the passwords are the user's
-- alone.
module Haskoin.Store.ServicesSpec (spec) where

import Control.Exception (IOException, try)
import Data.Bits ((.&.))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Char (isDigit)
import Data.List (isPrefixOf)
import Haskoin.Store.Integration.Node (Node (..), NodeKind (..), withNode)
import Haskoin.Store.Integration.Valkey (Valkey (..), withValkey)
import System.Directory (listDirectory)
import System.Posix.Files (fileMode, getFileStatus)
import Test.Hspec

spec :: Spec
spec = describe "the services of the tests" $ do
  it "keep the passwords of a Valkey and a node off every command line of the machine" $
    withValkey $ \valkey -> withNode BitcoinCore [] $ \node -> do
      let scheme = "unix://:" :: String
      valkeyPassword <- case break (== '@') (drop (length scheme) valkey.url) of
        (p, '@' : _) | scheme `isPrefixOf` valkey.url, not (null p) -> return p
        _ -> fail "The URL of the Valkey has no password"
      lines' <- commandLines
      -- the scan reads something: at least this process
      lines' `shouldSatisfy` (not . null)
      [l | l <- lines', C8.pack valkeyPassword `B.isInfixOf` l] `shouldBe` []
      [l | l <- lines', C8.pack node.rpcSecret `B.isInfixOf` l] `shouldBe` []
  it "write the files of the passwords for the user alone" $
    withValkey $ \valkey -> withNode BitcoinCore [] $ \node -> do
      let modeOf f = (.&. 0o777) . fileMode <$> getFileStatus f
      modeOf node.configFile `shouldReturn` 0o600
      modeOf valkey.configFile `shouldReturn` 0o600

-- | The command line of every process that this user may see, each as
-- the bytes of its arguments. A process that ends during the scan is
-- left out.
commandLines :: IO [B.ByteString]
commandLines = do
  pids <- filter (all isDigit) <$> listDirectory "/proc"
  concat <$> mapM readOne pids
  where
    readOne pid =
      try (B.readFile ("/proc/" <> pid <> "/cmdline")) >>= \case
        Left (_ :: IOException) -> return []
        Right l -> return [l]
