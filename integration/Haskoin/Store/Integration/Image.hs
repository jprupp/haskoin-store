-- |
-- Module      : Haskoin.Store.Integration.Image
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The container image of the integration tests, built from pinned and
-- verified sources only.
--
-- The tests use no third-party images. The image starts from the official
-- Ubuntu 26.04 image, pinned by the digest of its multi-architecture index,
-- installs Valkey (the Redis-compatible server Ubuntu ships) from the
-- Ubuntu archive at a fixed snapshot date (apt checks the signatures of the
-- archive; the certificates needed to reach the snapshot service over HTTPS
-- come from the regular archive first), and downloads Bitcoin Core and
-- Bitcoin Cash Node from their official release locations, checking each
-- tarball against a SHA-256 hash pinned here. A tarball that does not match
-- stops the build.
--
-- The hashes were taken from the signed checksum files of each release and
-- checked against the release signing keys of each project when they were
-- pinned:
--
-- * Bitcoin Core 32.1: @SHA256SUMS@ from bitcoincore.org, with good
--   signatures from eight of the builders whose keys are in the
--   @bitcoin-core/guix.sigs@ repository;
-- * Bitcoin Cash Node 29.2.0: @SHA256SUMS.29.2.0.asc.*@ from the
--   @bitcoin-cash-node/announcements@ repository, with good signatures from
--   two maintainers whose keys are in @contrib/gitian-signing/pubkeys.txt@.
--
-- To move to new releases, change the versions and hashes below after
-- checking them the same way. The tag of the image is a hash of the whole
-- recipe ("Test.Podman.Image"), so a change builds a new image and the old
-- one is no longer used.
module Haskoin.Store.Integration.Image
  ( testImage,
    coreBin,
    bchnBin,
    valkeyBin,
    podmanReady,
    podmanProgram,
  )
where

import Control.Exception (evaluate)
import Data.ByteString.Char8 qualified as C8
import Data.Maybe (fromMaybe)
import System.Environment (lookupEnv, setEnv)
import System.FilePath (searchPathSeparator, splitSearchPath, takeDirectory)
import System.IO.Unsafe (unsafePerformIO)
import Test.Podman (Image (..), ImageSpec (..), podmanPath, podmanUsable)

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

-- | The @podman@ that the tests use: the one that "Test.Podman" runs, which
-- is also the one that 'podmanReady' judged, and not the first one of the
-- @PATH@. A shell of Nix has neither @podman@ nor @unshare@ on its @PATH@
-- on a machine that has them in @\/usr\/bin@, and 'podmanReady' is
-- still @Right@ there. Asked once in a process, and only after
-- 'podmanReady' is @Right ()@.
--
-- Its folder is added at the end of the @PATH@ of the process, as
-- "Test.Podman" does for the programs that it runs: the store's own
-- search for @podman@ and the programs of the machine that Podman and the
-- tests run (@newuidmap@, @unshare@) are then found where @podman@ is.
podmanProgram :: IO FilePath
podmanProgram = evaluate programAnswer

-- | The answer of 'podmanProgram', worked out the first time it is needed.
programAnswer :: FilePath
programAnswer = unsafePerformIO $
  podmanPath >>= \case
    Nothing -> fail "podmanProgram is for the tests that podmanReady found able to run Podman"
    Just path -> do
      current <- fromMaybe "" <$> lookupEnv "PATH"
      let folder = takeDirectory path
      if folder `elem` splitSearchPath current
        then return ()
        else setEnv "PATH" (if null current then folder else current <> [searchPathSeparator] <> folder)
      return path
{-# NOINLINE programAnswer #-}

-- | Ubuntu 26.04, by the digest of its multi-architecture index.
base :: String
base = "docker.io/library/ubuntu@sha256:6a06111c3b0a8600feadb270aec771dc239bf407b25625f93f44ab00e11f4d3c"

-- | Date of the snapshot of the Ubuntu archive to install packages from, so
-- that the same versions are installed every time.
snapshot :: String
snapshot = "20261101T000000Z"

-- | Bitcoin Core release and the hashes of its Linux tarballs for x86_64 and
-- aarch64.
coreVersion, coreAmd64, coreArm64 :: String
coreVersion = "32.1"
coreAmd64 = "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963"
coreArm64 = "7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922"

-- | Bitcoin Cash Node release and the hashes of its Linux tarballs for x86_64
-- and aarch64.
bchnVersion, bchnAmd64, bchnArm64 :: String
bchnVersion = "29.2.0"
bchnAmd64 = "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc"
bchnArm64 = "27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383"

-- | Daemon of Bitcoin Core in the image.
coreBin :: String
coreBin = "/opt/bitcoin-core/bin/bitcoind"

-- | Daemon of Bitcoin Cash Node in the image.
bchnBin :: String
bchnBin = "/opt/bitcoin-cash-node/bin/bitcoind"

-- | Valkey server in the image.
valkeyBin :: String
valkeyBin = "/usr/bin/valkey-server"

-- | Recipe of the image.
--
-- Every download is its own layer, ordered from the one that changes least
-- often: the packages of the snapshot, then Bitcoin Core, then Bitcoin Cash
-- Node. Podman keeps the
-- layers it builds and reuses each one whose instruction, and those before
-- it, did not change, so moving one node to a new release downloads only
-- that release. Nothing in the image depends on the time it is built.
--
-- The recipe stays here rather than in a Containerfile of its own: it is
-- made from the versions and hashes defined in this module, and the tag of
-- the image is a hash of it, so the tests, which may
-- run from any directory, need no file to find. It is written one
-- instruction and one shell command per line.
containerfile :: String
containerfile =
  unlines $
    [ "FROM " <> base,
      "ARG TARGETARCH",
      -- the snapshot archive is only served over HTTPS, so first get the
      -- certificates to reach it from the regular archive (over HTTP, with
      -- the packages checked by the signatures of the archive), then install
      -- everything, the certificates included, from the snapshot
      "RUN apt-get update --error-on=any \\",
      " && apt-get install -y --no-install-recommends ca-certificates \\",
      " && apt-get update --error-on=any --snapshot " <> snapshot <> " \\",
      " && apt-get install -y --no-install-recommends --snapshot "
        <> snapshot
        <> " ca-certificates curl valkey-server \\",
      " && rm -rf /var/lib/apt/lists/*"
    ]
      <> release
        "/opt/bitcoin-core"
        ( "https://bitcoincore.org/bin/bitcoin-core-"
            <> coreVersion
            <> "/bitcoin-"
            <> coreVersion
            <> "-$a-linux-gnu.tar.gz"
        )
        coreAmd64
        coreArm64
      <> release
        "/opt/bitcoin-cash-node"
        ( "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v"
            <> bchnVersion
            <> "/bitcoin-cash-node-"
            <> bchnVersion
            <> "-$a-linux-gnu.tar.gz"
        )
        bchnAmd64
        bchnArm64
  where
    -- download a release for the architecture of the image, check its hash,
    -- and unpack it; @$a@ in the URL stands for the architecture
    release dir url amd64 arm64 =
      [ "RUN set -eu; \\",
        " case \"$TARGETARCH\" in \\",
        "  amd64) a=x86_64; h=" <> amd64 <> ";; \\",
        "  arm64) a=aarch64; h=" <> arm64 <> ";; \\",
        "  *) echo \"unsupported architecture $TARGETARCH\"; exit 1;; \\",
        " esac; \\",
        " curl -fsSL -o /tmp/release.tar.gz \"" <> url <> "\"; \\",
        " echo \"$h  /tmp/release.tar.gz\" | sha256sum -c -; \\",
        " mkdir -p " <> dir <> "; \\",
        " tar -xzf /tmp/release.tar.gz -C " <> dir <> " --strip-components=1; \\",
        " rm /tmp/release.tar.gz"
      ]

-- | The image, built from the recipe by podman-test the first time a test
-- needs it, and tagged by a hash of the recipe. The first build downloads
-- the base image, the packages and the two releases, and may take a few
-- minutes; later builds of a changed recipe reuse the layers that did not
-- change (see the recipe above). Test processes that start together build
-- it once. Images and layers are never removed by the tests.
testImage :: Image
testImage =
  Built
    ImageSpec
      { name = "haskoin-store-test",
        containerfile = C8.pack containerfile,
        files = []
      }
