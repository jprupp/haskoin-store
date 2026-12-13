-- |
-- Module      : Haskoin.Store.Integration.Image
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the containers of the integration tests run, when the tests run in
-- Podman (Stack or Cabal without Nix): programs of this package's own
-- flake, @legacyPackages.SYSTEM.test-programs@ in @flake.nix@. Nix, in a
-- container of podman-test ("Test.Podman.Flake"), fetches each once into a
-- volume of Podman from the binary caches that the flake names, and every
-- container of the program runs it from there. Nix may not compile
-- anything ('BuildsRefused'): a program that no cache holds fails at once,
-- and never turns a test run into hours of compiling Bitcoin Core.
--
-- They are the same derivations that the tests run as plain processes
-- under Nix (@testPrograms@ of @flake.nix@), so both ways run the same
-- binaries. The nodes come from haskoin-core's Nix files, which the flake
-- imports.
--
-- The flake is that of the folder where the tests run, the package's own:
-- its @flake.nix@ and @flake.lock@, and nothing else, are copied to a
-- folder of the cache of the user named by their hash ('flakeFolder'),
-- since podman-test mounts the folder that it is given, and the package's
-- would be the whole repository with its builds.
module Haskoin.Store.Integration.Image
  ( coreImage,
    bchnImage,
    valkeyImage,
    valkeyProgram,
    toolsImage,
    toolsAttribute,
    testProgram,
    flakeFolder,
    podmanReady,
  )
where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Text qualified as T
import Haskoin.Crypto.Hash.Kernel (sha256)
import Haskoin.Util.Helpers (encodeHex)
import System.Directory (XdgDirectory (XdgCache), createDirectoryIfMissing, doesFileExist, getXdgDirectory, renameFile)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Info (arch)
import System.Posix.Process (getProcessID)
import Test.Podman (Builds (..), FlakeProgram (..), Image (..), flakeProgram, podmanUsable)

-- | Whether this machine can run the containers of the tests, and why not
-- ('Test.Podman.podmanUsable'), asked once in a process.
--
-- Every module of the tests that runs containers asks it while hspec
-- builds the tree of the tests, and every process of @haskell-dev test@
-- builds the whole tree, whatever part of it it runs. Asked each time, it
-- was fifteen runs of @podman info@ in each process, about four thousand
-- in a run of the suite and a sixth of its processor time, for an answer
-- that cannot change while the tests run.
podmanReady :: IO (Either String ())
podmanReady = evaluate podmanAnswer

-- | The answer of 'podmanReady', worked out the first time it is needed.
podmanAnswer :: Either String ()
podmanAnswer = unsafePerformIO podmanUsable
{-# NOINLINE podmanAnswer #-}

-- | A program of the attribute of @test-programs@ given, by its path in
-- the attribute's output, which Nix may not compile. The attribute path
-- starts with a dot, which tells Nix to take it as it is: without it, Nix
-- first looks for @packages.SYSTEM.legacyPackages@, which evaluates the
-- flake's @packages@, and those read files that the folder of the flake
-- does not hold.
testProgram :: String -> FilePath -> FlakeProgram
testProgram attribute path =
  (flakeProgram flakeFolderOnce (".legacyPackages." <> system <> ".test-programs." <> attribute) path)
    { builds = BuildsRefused
    }
  where
    system = arch <> "-linux"

-- | Bitcoin Core's @bitcoind@, the entry point of its containers.
coreImage :: Image
coreImage = Flake (testProgram "bitcoind" "bin/bitcoind")

-- | Bitcoin Cash Node's @bitcoind@, as 'coreImage'.
bchnImage :: Image
bchnImage = Flake (testProgram "bitcoin-cash-node" "bin/bitcoind")

-- | @valkey-server@, the entry point of its containers.
valkeyImage :: Image
valkeyImage = Flake valkeyProgram

-- | The program of 'valkeyImage', for a test that runs it its own way.
valkeyProgram :: FlakeProgram
valkeyProgram = testProgram "valkey" "bin/valkey-server"

-- | The container in which a test runs programs of its own rather than
-- the machine's: coreutils' @sleep@, its entry point, which keeps it up.
-- The programs that the test runs there (@openssl@ and @curl@, the test of
-- HTTPS of "Haskoin.Store.IntegrationSpec") are other attributes
-- ('toolsAttribute'), fetched into the same volume, which the container
-- sees whole.
toolsImage :: Image
toolsImage = Flake (testProgram "coreutils" "bin/sleep")

-- | The attribute of @test-programs@ that holds a tool of 'toolsImage', by
-- the tool's name.
toolsAttribute :: String -> Maybe (String, FilePath)
toolsAttribute = \case
  "openssl" -> Just ("openssl", "bin/openssl")
  "curl" -> Just ("curl", "bin/curl")
  _ -> Nothing

-- | The folder of the flake, made on the first ask and kept for the
-- process. A missing @flake.nix@ or @flake.lock@ in the folder where the
-- tests run fails loudly when a program is first fetched.
flakeFolderOnce :: FilePath
flakeFolderOnce = unsafePerformIO flakeFolder
{-# NOINLINE flakeFolderOnce #-}

-- | A copy of @flake.nix@ and @flake.lock@ of the folder where the tests
-- run, in a folder of the user's cache named by the hash of both, which
-- runs of the tests share as long as the files do not change. Each file is
-- written whole under a name of this process, then renamed: test
-- processes that start together may write the same one.
flakeFolder :: IO FilePath
flakeFolder = do
  contents <- forM flakeFiles $ \f -> (,) f <$> B.readFile f
  let tag = take 16 (T.unpack (encodeHex (sha256 (B.concat (concat [[C8.pack f, "\0", b, "\0"] | (f, b) <- contents])))))
  cache <- getXdgDirectory XdgCache "haskoin-store-tests"
  let dir = cache </> ("flake-" <> tag)
  createDirectoryIfMissing True dir
  pid <- getProcessID
  forM_ contents $ \(f, bytes) -> do
    let target = dir </> f
    there <- doesFileExist target
    unless there $ do
      let partial = target <> ".partial-" <> show pid
      B.writeFile partial bytes
      renameFile partial target
  return dir

-- | The files of the flake that the programs of the tests need: the
-- flake's outputs read no other file to give them.
flakeFiles :: [FilePath]
flakeFiles = ["flake.nix", "flake.lock"]
