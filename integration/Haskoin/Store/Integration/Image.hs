-- |
-- Module      : Haskoin.Store.Integration.Image
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the containers of the integration tests run, when the tests run in
-- Podman (Stack without Nix): programs of the flake of the workspace
-- (jprupp\/haskoin), its packages @bitcoind@, @bitcoin-cash-node@, @valkey@
-- and the tools. Nix, in a container of testbed
-- ("Testbed.Container.Flake"), fetches each once into a volume of Podman
-- from the binary caches that the flake names, and every container of the
-- program runs it from there. Nix may not compile anything
-- ('BuildsRefused'): a program that no cache holds fails at once, and never
-- turns a test run into hours of compiling Bitcoin Core.
--
-- They are the same derivations that the tests run as plain processes
-- under Nix, so both ways run the same binaries.
--
-- The files of the flake that these programs need ('flakeFiles'), and
-- nothing else, are copied to a folder of the cache of the user named by
-- their hash ('flakeFolder'), since testbed mounts the folder that it is
-- given, and the workspace is every package with its builds.
module Haskoin.Store.Integration.Image
  ( coreImage,
    bchnImage,
    valkeyImage,
    valkeyProgram,
    toolsImage,
    toolsAttribute,
    testProgram,
    engineReady,
  )
where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.List (sort)
import Data.Text qualified as T
import Haskoin.Crypto.Hash.Kernel (sha256)
import Haskoin.Util.Helpers (encodeHex)
import System.Directory
  ( XdgDirectory (XdgCache),
    createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    getCurrentDirectory,
    getXdgDirectory,
    listDirectory,
    renameFile,
  )
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Info (arch)
import System.Posix.Process (getProcessID)
import Testbed.Container (Builds (..), FlakeProgram (..), Image (..), engineUsable, flakeProgram)

-- | Whether this machine can run the containers of the tests, and why not
-- ('Testbed.Container.engineUsable'), asked once in a process.
--
-- Every module of the tests that runs containers asks it while hspec
-- builds the tree of the tests, and every process of @haskell-dev test@
-- builds the whole tree, whatever part of it it runs. Asked each time, it
-- would be many runs of @podman info@ for an answer that cannot change
-- while the tests run.
engineReady :: IO (Either String ())
engineReady = evaluate engineAnswer

-- | The answer of 'engineReady', worked out the first time it is needed.
engineAnswer :: Either String ()
engineAnswer = unsafePerformIO engineUsable
{-# NOINLINE engineAnswer #-}

-- | A program of the package of the flake given, by its path in its
-- output, which Nix may not compile. The attribute path starts with a dot,
-- which tells Nix to take it as it is.
testProgram :: String -> FilePath -> FlakeProgram
testProgram attribute path =
  (flakeProgram flakeFolderOnce (".packages." <> system <> "." <> attribute) path)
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

-- | The package of the flake that holds a tool of 'toolsImage', by
-- the tool's name.
toolsAttribute :: String -> Maybe (String, FilePath)
toolsAttribute = \case
  "openssl" -> Just ("openssl", "bin/openssl")
  "curl" -> Just ("curl", "bin/curl")
  _ -> Nothing

-- | The folder of the flake, made on the first ask and kept for the
-- process. A missing workspace fails loudly when a program is first fetched.
flakeFolderOnce :: FilePath
flakeFolderOnce = unsafePerformIO flakeFolder
{-# NOINLINE flakeFolderOnce #-}

-- | A copy of the files of the flake, in a folder of the user's cache named
-- by the hash of them all, which runs of the tests share as long as the
-- files do not change. Each file is written whole under a name of this
-- process, then renamed: test processes that start together may write the
-- same one.
flakeFolder :: IO FilePath
flakeFolder = do
  root <- workspace
  files <- flakeFiles root
  contents <- forM files $ \f -> (,) f <$> B.readFile (root </> f)
  let pieces = concat [[C8.pack f, "\0", b, "\0"] | (f, b) <- contents]
      tag = take 16 (T.unpack (encodeHex (sha256 (B.concat pieces))))
  cache <- getXdgDirectory XdgCache "haskoin-store-tests"
  let dir = cache </> ("flake-" <> tag)
  createDirectoryIfMissing True dir
  pid <- getProcessID
  forM_ contents $ \(f, bytes) -> do
    let target = dir </> f
    createDirectoryIfMissing True (takeDirectory target)
    there <- doesFileExist target
    unless there $ do
      let partial = target <> ".partial-" <> show pid
      B.writeFile partial bytes
      renameFile partial target
  return dir

-- | The files of the flake that the programs of the tests need, by their
-- paths in the workspace: the flake's outputs read no other file to give them.
flakeFiles :: FilePath -> IO [FilePath]
flakeFiles root = (["flake.nix", "flake.lock"] <>) <$> under "nix"
  where
    under dir = concat <$> (listDirectory (root </> dir) >>= mapM (entry . (dir </>)) . sort)
    entry path = do
      folder <- doesDirectoryExist (root </> path)
      if folder then under path else return [path]

-- | The folder of the workspace: the one that @HASKELL_DEV_WORKSPACE@ names,
-- as for @haskell-dev@, or else the nearest above the folder of the tests
-- that has a @flake.nix@.
workspace :: IO FilePath
workspace = lookupEnv "HASKELL_DEV_WORKSPACE" >>= maybe (getCurrentDirectory >>= nearest) return
  where
    nearest dir = do
      here <- doesFileExist (dir </> "flake.nix")
      next here (takeDirectory dir)
      where
        next True _ = return dir
        next False above
          | above /= dir = nearest above
          | otherwise =
              ioError . userError $
                "The tests take their programs from the flake of jprupp/haskoin: run them in a clone of it, "
                  <> "or name one in HASKELL_DEV_WORKSPACE"
