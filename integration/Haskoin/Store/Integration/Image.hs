{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Integration.Image
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The container images of the integration tests: the images of the
-- repository's own Containerfiles (@containers\/@, @docs\/containers.md@),
-- the files that a user builds, so that every run of the suite builds and
-- runs them.
--
-- Each Containerfile is read into the test program when it is compiled
-- ('embedFile'), so the tests, which may run from any folder, need no file
-- to find. podman-test ("Test.Podman.Image") tags each image by a hash of
-- its Containerfile: an image is built the first time a test needs it,
-- and again only when its file changes. Its layers are Podman's own, and
-- the first steps of every image are the same (the base, then its
-- certificates), so they are built once for all.
module Haskoin.Store.Integration.Image
  ( coreImage,
    bchnImage,
    valkeyImage,
    toolsImage,
    coreContainerfile,
    bchnContainerfile,
    valkeyContainerfile,
    podmanReady,
  )
where

import Control.Exception (evaluate)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C8
import Data.FileEmbed (embedFile, makeRelativeToProject)
import System.IO.Unsafe (unsafePerformIO)
import Test.Podman (Image (..), ImageSpec (..), podmanUsable)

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

-- | @containers\/bitcoin-core\/Containerfile@.
coreContainerfile :: ByteString
coreContainerfile = $(makeRelativeToProject "containers/bitcoin-core/Containerfile" >>= embedFile)

-- | @containers\/bitcoin-cash-node\/Containerfile@.
bchnContainerfile :: ByteString
bchnContainerfile = $(makeRelativeToProject "containers/bitcoin-cash-node/Containerfile" >>= embedFile)

-- | @containers\/valkey\/Containerfile@.
valkeyContainerfile :: ByteString
valkeyContainerfile = $(makeRelativeToProject "containers/valkey/Containerfile" >>= embedFile)

-- | An image of one Containerfile of the repository, which needs no other
-- file to build.
built :: String -> ByteString -> Image
built name containerfile = Built ImageSpec {name, containerfile, files = []}

-- | The image of Bitcoin Core: its daemon is @bitcoind@ on the @PATH@,
-- and it runs as the user @bitcoin@.
coreImage :: Image
coreImage = built "haskoin-store-bitcoin-core" coreContainerfile

-- | The image of Bitcoin Cash Node, as 'coreImage'.
bchnImage :: Image
bchnImage = built "haskoin-store-bitcoin-cash-node" bchnContainerfile

-- | The image of Valkey: its entry point is @valkey-server@, and it runs
-- as the user @valkey@.
valkeyImage :: Image
valkeyImage = built "haskoin-store-valkey" valkeyContainerfile

-- | The programs that a test runs in a container rather than from the
-- machine: @openssl@ and @curl@ (the test of HTTPS of
-- "Haskoin.Store.IntegrationSpec"). It is the image of Valkey with @curl@
-- added, run as root of its container, which is the user of the tests on
-- the machine: so its first layers are those of 'valkeyImage', and the
-- base and the snapshot are named once, in the Containerfile. @openssl@
-- comes with the certificates of the base. No user builds it.
toolsImage :: Image
toolsImage =
  built "haskoin-store-test-tools" . (valkeyContainerfile <>) . C8.pack . unlines $
    [ "USER root",
      "RUN apt-get -o Acquire::Retries=8 update --error-on=any --snapshot ${SNAPSHOT} \\",
      " && apt-get -o Acquire::Retries=8 install -y --no-install-recommends --snapshot ${SNAPSHOT} curl \\",
      " && rm -rf /var/lib/apt/lists/*"
    ]
