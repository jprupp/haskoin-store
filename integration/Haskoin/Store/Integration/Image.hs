{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Integration.Image
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The container images of the integration tests: small images built by
-- Nix (@nix\/test-images.nix@) and published on ghcr.io by
-- @scripts\/publish-images@, which writes their references, by digest, to
-- @containers\/test-images@ (@docs\/containers.md@).
--
-- That file is read into the test program when it is compiled
-- ('embedFile'), so the tests, which may run from any folder, need no file
-- to find. podman-test ("Test.Podman.Image") pulls an image the first time
-- a test needs it and keeps it; the digest makes it the same image on
-- every machine. The images share their layers of common packages, which
-- Podman downloads once.
module Haskoin.Store.Integration.Image
  ( coreImage,
    bchnImage,
    valkeyImage,
    toolsImage,
    testImages,
    podmanReady,
  )
where

import Control.Exception (evaluate)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C8
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.List (isPrefixOf)
import System.IO.Unsafe (unsafePerformIO)
import Test.Podman (Image (..), podmanUsable)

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

-- | @containers\/test-images@: a line for each image, its name, tag,
-- reference by digest and content ID, after comments of @#@.
testImagesFile :: ByteString
testImagesFile = $(makeRelativeToProject "containers/test-images" >>= embedFile)

-- | The images of @containers\/test-images@: name, tag, reference by
-- digest and content ID.
testImages :: [(String, String, String, String)]
testImages =
  [ (name, tag, ref, content)
  | l <- lines (C8.unpack testImagesFile),
    not ("#" `isPrefixOf` l),
    [name, tag, ref, content] <- [words l]
  ]

-- | The image of that name in @containers\/test-images@, pulled by its
-- digest. A name that the file does not list once fails loudly.
published :: String -> Image
published name = case [ref | (n, _, ref, _) <- testImages, n == name] of
  [ref] -> Registry ref
  refs -> error ("containers/test-images lists " <> show (length refs) <> " images named " <> name)

-- | The image of Bitcoin Core: its daemon is @bitcoind@ on the @PATH@,
-- with busybox's @\/bin\/sh@ and @mkdir@, and it runs as the user 1001
-- in @\/data@.
coreImage :: Image
coreImage = published "bitcoin-core"

-- | The image of Bitcoin Cash Node, as 'coreImage'.
bchnImage :: Image
bchnImage = published "bitcoin-cash-node"

-- | The image of Valkey: its entry point is @valkey-server@, and it runs
-- as the user 1001 in @\/var\/lib\/valkey@.
valkeyImage :: Image
valkeyImage = published "valkey"

-- | The programs that a test runs in a container rather than from the
-- machine: @openssl@ and @curl@ (the test of HTTPS of
-- "Haskoin.Store.IntegrationSpec"), and busybox's @sleep@, its entry
-- point, run as root of its container, which is the user of the tests on
-- the machine.
toolsImage :: Image
toolsImage = published "tools"
