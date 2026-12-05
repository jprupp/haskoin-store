{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Container.Image
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The images of the store's containers: one for each node, Bitcoin Core
-- for Bitcoin and Bitcoin Cash Node for Bitcoin Cash, and one for Valkey.
-- The store holds their recipes, and builds an image the first time it
-- needs it.
--
-- = The node is the one that this store pins, byte for byte
--
-- Each node is the official release archive of its project for the
-- machine's architecture, pinned here by its SHA-256 ('coreRelease',
-- 'bchnRelease'). The build downloads the archive and refuses it unless
-- its SHA-256 is the one pinned: the check runs inside the build, so no
-- image exists with other bytes, and its failure is
-- 'ReleaseHashMismatch' with both hashes. There is no check of a
-- signature and no build from source: the hashes were taken from the
-- signed checksum files of each release, checked against the keys of the
-- project's builders when they were pinned, and a release of the store
-- pins them for good. Moving to a new release of a node is a change of
-- this module, checked the same way (@docs\/containers.md@).
--
-- = The tag is the recipe
--
-- An image is tagged by a hash of its recipe and its files
-- ('recipeImage'): a store never runs an image built from another
-- recipe, and two releases of the store on one machine each find their
-- own. Nothing in a recipe depends on the time it is built.
--
-- = Layers, so that a download happens once
--
-- Every recipe starts with the same base: Ubuntu 26.04 by the digest of its
-- multi-architecture index, with @ca-certificates@ and then @socat@, the
-- entry point's, installed from the Ubuntu archive at a fixed snapshot
-- date. apt checks the signatures of the archive. A node image then has
-- three stages: one installs @curl@ the same way and downloads the
-- archive, one checks it and unpacks it, and the last copies what was
-- unpacked onto the base, with the libraries that the daemon loads
-- (@nodeLibraries@). The download's step does not name the hash, so
-- a recipe that differs only in its hash finds the download in Podman's
-- cache, and the check alone runs again: the test of a wrong hash
-- downloads nothing. The archive and @curl@ stay in no layer of the image.
-- The Valkey image installs @valkey-server@ on the base.
--
-- So each image has what it runs and no more: the node image no
-- @valkey-server@ and no @curl@, the Valkey image no node. The two share
-- the base, which is built once for both. The base was once the first
-- step of the test image of the store word for word, with @curl@ and
-- @valkey-server@ in it, so that a machine that ran the tests had it
-- already: that saved one step of apt, a minute at most, on a developer's
-- machine only, and put a Valkey in every node.
--
-- Valkey comes from the same base rather than from the Valkey project's
-- image by digest: the base has the entry point's @socat@, which the
-- upstream image does not, and one base to pin and to trust is less than
-- two.
--
-- = What a build needs
--
-- The network: the base image from @docker.io@, the packages from
-- @archive.ubuntu.com@ and @snapshot.ubuntu.com@, and the release archive
-- from @bitcoincore.org@ or @github.com@. Without it, or when one of them
-- fails (the snapshot service sometimes answers 503), @podman build@ fails
-- and 'buildImage' gives 'ImageBuildFailed' with its last lines. A build
-- run again reuses the steps that had succeeded.
module Haskoin.Store.Container.Image
  ( -- * Nodes
    NodeKind (..),
    nodeKindName,
    Release (..),
    coreRelease,
    bchnRelease,
    releaseOf,
    NodeVersion (..),
    parseVersion,
    showVersion,
    nodeDaemon,

    -- * Recipes
    Recipe (..),
    base,
    nodeRecipe,
    valkeyRecipe,
    recipeImage,
    entrypoint,

    -- * Building
    imageExists,
    buildImage,
    ensureImage,
  )
where

import Control.Concurrent.Async (wait, withAsync)
import Control.Exception (IOException, try)
import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Short (fromShort)
import Data.Char (isDigit)
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Foldable (toList)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Sequence qualified as Seq
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.Encoding.Error qualified as T
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Store.Container (ContainerError (..), Podman (..), podmanStatus)
import Haskoin.Store.Exception (finally)
import Haskoin.Util (encodeHex)
import System.Directory (createDirectoryIfMissing, removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose)
import System.Posix.Temp (mkdtemp)
import System.Process (CreateProcess (..), StdStream (..), createPipe, proc, waitForProcess, withCreateProcess)

-- | The node software of a chain.
data NodeKind
  = -- | Bitcoin Core, for Bitcoin
    BitcoinCore
  | -- | Bitcoin Cash Node, for Bitcoin Cash
    BitcoinCashNode
  deriving (Eq, Ord, Show, Bounded, Enum)

-- | The name of a node in the store's files: @bitcoin-core@,
-- @bitcoin-cash-node@.
nodeKindName :: NodeKind -> Text
nodeKindName BitcoinCore = "bitcoin-core"
nodeKindName BitcoinCashNode = "bitcoin-cash-node"

-- | The version of a node release, as its numbers: @[32, 1]@. Ordered as
-- versions are, number by number.
newtype NodeVersion = NodeVersion [Int]
  deriving (Eq, Ord, Show)

-- | A version from its text, as @32.1@.
parseVersion :: Text -> Maybe NodeVersion
parseVersion t
  | not (null parts) && all (\p -> not (T.null p) && T.all isDigit p) parts =
      Just (NodeVersion (map (read . T.unpack) parts))
  | otherwise = Nothing
  where
    parts = T.splitOn "." t

-- | The text of a version, as @32.1@.
showVersion :: NodeVersion -> Text
showVersion (NodeVersion ns) = T.intercalate "." (map (T.pack . show) ns)

-- | A pinned release of a node.
data Release = Release
  { kind :: !NodeKind,
    version :: !NodeVersion,
    -- | the URL of the archive, where @$a@ stands for the architecture as
    -- the project names it: @x86_64@ or @aarch64@
    url :: !Text,
    -- | the SHA-256 of the archive for x86_64, in hexadecimal
    amd64 :: !Text,
    -- | the SHA-256 of the archive for aarch64, in hexadecimal
    arm64 :: !Text
  }
  deriving (Eq, Show)

-- | Bitcoin Core 32.1. The hashes are those of @SHA256SUMS@ of
-- bitcoincore.org, which had good signatures from eight of the builders
-- whose keys are in the @bitcoin-core\/guix.sigs@ repository.
coreRelease :: Release
coreRelease =
  Release
    { kind = BitcoinCore,
      version = NodeVersion [32, 1],
      url = "https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-$a-linux-gnu.tar.gz",
      amd64 = "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963",
      arm64 = "7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922"
    }

-- | Bitcoin Cash Node 29.2.0. The hashes are those of
-- @SHA256SUMS.29.2.0.asc.*@ of the @bitcoin-cash-node\/announcements@
-- repository, which had good signatures from two maintainers whose keys
-- are in @contrib\/gitian-signing\/pubkeys.txt@.
bchnRelease :: Release
bchnRelease =
  Release
    { kind = BitcoinCashNode,
      version = NodeVersion [29, 2, 0],
      url =
        "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/\
        \v29.2.0/bitcoin-cash-node-29.2.0-$a-linux-gnu.tar.gz",
      amd64 = "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc",
      arm64 = "27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383"
    }

-- | The release that this store pins for a node.
releaseOf :: NodeKind -> Release
releaseOf BitcoinCore = coreRelease
releaseOf BitcoinCashNode = bchnRelease

-- | The node's daemon in its image.
nodeDaemon :: FilePath
nodeDaemon = "/opt/node/bin/bitcoind"

-- | The recipe of an image: what @podman build@ is given.
data Recipe = Recipe
  { -- | the name of the image, without a registry or a tag
    name :: !String,
    -- | the Containerfile
    containerfile :: !ByteString,
    -- | the files of the context of the build, by their paths in it
    files :: ![(FilePath, ByteString)],
    -- | the URL of the release archive that it downloads, if any, for the
    -- error of a mismatch; it is in the Containerfile too
    download :: !(Maybe Text)
  }
  deriving (Eq, Show)

-- | The reference of the image of a recipe: @localhost\/NAME:HASH@, where
-- the hash is that of the Containerfile and of every file, each with its
-- length, so that moving bytes from one to the next changes it.
recipeImage :: Recipe -> String
recipeImage r = "localhost/" <> r.name <> ":" <> take 16 (T.unpack (encodeHex digest))
  where
    digest = fromShort (sha256 (B.concat (part r.containerfile : concat pieces))).get
    pieces = [[part (C8.pack p), part b] | (p, b) <- r.files]
    part b = C8.pack (show (B.length b) <> ":") <> b

-- | The entry point of every image: see its header, and
-- "Haskoin.Store.Container".
entrypoint :: ByteString
entrypoint = $(makeRelativeToProject "src/Haskoin/Store/Container/entrypoint.sh" >>= embedFile)

-- | Where the entry point is in an image.
entrypointPath :: String
entrypointPath = "/usr/local/bin/haskoin-store-entrypoint"

-- | The base image: Ubuntu 26.04, by the digest of its multi-architecture
-- index.
base :: String
base = "docker.io/library/ubuntu@sha256:6a06111c3b0a8600feadb270aec771dc239bf407b25625f93f44ab00e11f4d3c"

-- | The date of the snapshot of the Ubuntu archive that the packages come
-- from, so that the same versions are installed every time.
snapshot :: String
snapshot = "20261101T000000Z"

-- | The base stage of every recipe: Ubuntu, its certificates and @socat@.
baseStage :: [String]
baseStage =
  [ "FROM " <> base <> " AS base",
    "ARG TARGETARCH",
    -- the snapshot archive is only served over HTTPS, so first get the
    -- certificates to reach it from the regular archive, checked by the
    -- signatures of the archive
    "RUN apt-get update --error-on=any \\",
    " && apt-get install -y --no-install-recommends ca-certificates \\",
    " && apt-get update --error-on=any --snapshot " <> snapshot <> " \\",
    " && apt-get install -y --no-install-recommends --snapshot "
      <> snapshot
      <> " ca-certificates \\",
    " && rm -rf /var/lib/apt/lists/*",
    -- the snapshot service sometimes answers 503: apt tries again
    "RUN apt-get -o Acquire::Retries=8 update --error-on=any --snapshot " <> snapshot <> " \\",
    " && apt-get -o Acquire::Retries=8 install -y --no-install-recommends --snapshot "
      <> snapshot
      <> " socat \\",
    " && rm -rf /var/lib/apt/lists/*"
  ]

-- | The marker of the line that the check of a release prints when the
-- hash differs, followed by the expected and the actual hash.
mismatchMarker :: Text
mismatchMarker = "haskoin-store-release-mismatch"

-- | The marker of the line that a build prints on an architecture with no
-- release pinned, followed by the architecture.
archMarker :: Text
archMarker = "haskoin-store-no-release-for"

-- | The recipe of a node's image, from its release: see the module header.
nodeRecipe :: Release -> Recipe
nodeRecipe r =
  Recipe
    { name = "haskoin-store-" <> T.unpack (nodeKindName r.kind),
      containerfile = C8.pack (unlines lines'),
      files = [("entrypoint.sh", entrypoint)],
      download = Just r.url
    }
  where
    lines' =
      baseStage
        <> [ "",
             -- the download, which names no hash, so that a recipe that
             -- differs only by its hash finds it in the cache
             "FROM base AS fetch",
             "ARG TARGETARCH",
             aptInstall "curl",
             "RUN set -eu; \\",
             " case \"$TARGETARCH\" in \\",
             "  amd64) a=x86_64;; \\",
             "  arm64) a=aarch64;; \\",
             "  *) echo \"" <> T.unpack archMarker <> " $TARGETARCH\"; exit 1;; \\",
             " esac; \\",
             " curl -fsSL -o /release.tar.gz \"" <> T.unpack r.url <> "\"",
             "",
             -- the check, and the unpacking of what passed it
             "FROM fetch AS check",
             "ARG TARGETARCH",
             "RUN set -eu; \\",
             " case \"$TARGETARCH\" in \\",
             "  amd64) h=" <> T.unpack r.amd64 <> ";; \\",
             "  arm64) h=" <> T.unpack r.arm64 <> ";; \\",
             "  *) echo \"" <> T.unpack archMarker <> " $TARGETARCH\"; exit 1;; \\",
             " esac; \\",
             " actual=$(sha256sum /release.tar.gz | cut -d ' ' -f 1); \\",
             " if [ \"$actual\" != \"$h\" ]; then \\",
             "  echo \"" <> T.unpack mismatchMarker <> " $h $actual\"; exit 1; \\",
             " fi; \\",
             " mkdir -p /opt/node; \\",
             " tar -xzf /release.tar.gz -C /opt/node --strip-components=1",
             "",
             "FROM base"
           ]
        <> map aptInstall (nodeLibraries r.kind)
        <> [ "COPY --from=check /opt/node /opt/node",
             "COPY entrypoint.sh " <> entrypointPath,
             "RUN chmod 755 " <> entrypointPath,
             "ENTRYPOINT [\"" <> entrypointPath <> "\"]"
           ]

-- | The packages of the Ubuntu archive that a node's daemon loads besides
-- the C library, which the base does not have: Bitcoin Cash Node's needs
-- @libatomic.so.1@ (checked with @ldd@ on both releases: Bitcoin Core's
-- needs the C library alone). The base had it once by chance, as a
-- dependency of @valkey-server@.
nodeLibraries :: NodeKind -> [String]
nodeLibraries = \case
  BitcoinCore -> []
  BitcoinCashNode -> ["libatomic1"]

-- | One package from the snapshot of the archive, in a step of its own.
aptInstall :: String -> String
aptInstall package =
  unwords
    [ "RUN apt-get -o Acquire::Retries=8 update --error-on=any --snapshot",
      snapshot,
      "&& apt-get -o Acquire::Retries=8 install -y --no-install-recommends --snapshot",
      snapshot,
      package,
      "&& rm -rf /var/lib/apt/lists/*"
    ]

-- | The recipe of the Valkey image: the base, @valkey-server@, and the
-- entry point.
valkeyRecipe :: Recipe
valkeyRecipe =
  Recipe
    { name = "haskoin-store-valkey",
      containerfile =
        C8.pack . unlines $
          baseStage
            <> [ "",
                 "FROM base",
                 aptInstall "valkey-server",
                 "COPY entrypoint.sh " <> entrypointPath,
                 "RUN chmod 755 " <> entrypointPath,
                 "ENTRYPOINT [\"" <> entrypointPath <> "\"]"
               ],
      files = [("entrypoint.sh", entrypoint)],
      download = Nothing
    }

-- | Whether Podman has the image of a recipe.
imageExists :: Podman -> Recipe -> IO (Either ContainerError Bool)
imageExists p r =
  podmanStatus p ["image", "exists", recipeImage r] >>= \case
    (ExitSuccess, _, _) -> return (Right True)
    (ExitFailure 1, _, _) -> return (Right False)
    (ExitFailure code, _, err) -> return (Left (PodmanFailed ["image", "exists", recipeImage r] code (T.pack err)))

-- | Build the image of a recipe, in a context folder of its own made under
-- the directory given (@mkdtemp@) and removed afterwards. Every line that @podman build@
-- prints goes to the callback, as its progress. A release whose hash is
-- not the one pinned is 'ReleaseHashMismatch'; an architecture with no
-- release, 'UnsupportedArchitecture'; any other failure, such as no
-- network, 'ImageBuildFailed' with the last lines printed.
buildImage :: Podman -> FilePath -> (Text -> IO ()) -> Recipe -> IO (Either ContainerError ())
buildImage (Podman path) work progress r = do
  let ref = recipeImage r
      clean c = if c == ':' then '-' else c
  createDirectoryIfMissing True work
  -- a folder of this build's own: two stores, or two tests, may build the
  -- same recipe at once in the same directory
  dir <- mkdtemp (work </> ("build-" <> drop (length ("localhost/" :: String)) (map clean ref) <> "-"))
  let args = ["build", "--layers", "--tag", ref, "--file", dir </> "Containerfile", dir]
  flip finally (removePathForcibly dir) $ do
    B.writeFile (dir </> "Containerfile") r.containerfile
    forM_ r.files $ \(p, bytes) -> do
      createDirectoryIfMissing True (takeDirectory (dir </> p))
      B.writeFile (dir </> p) bytes
    (readEnd, writeEnd) <- createPipe
    tailRef <- newIORef Seq.empty
    let process =
          (proc path args)
            { std_in = NoStream,
              std_out = UseHandle writeEnd,
              std_err = UseHandle writeEnd,
              close_fds = True
            }
    code <- withCreateProcess process $ \_ _ _ ph ->
      withAsync (readAll readEnd tailRef) $ \reader -> do
        c <- waitForProcess ph
        wait reader
        return c
    ls <- toList <$> readIORef tailRef
    return $ case code of
      ExitSuccess -> Right ()
      ExitFailure c -> Left (judge ref c ls)
  where
    readAll h tailRef =
      try (C8.hGetLine h) >>= \case
        Left (_ :: IOException) -> hClose h
        Right bytes -> do
          let line = T.decodeUtf8With T.lenientDecode bytes
          progress line
          atomicModifyIORef' tailRef (\s -> (Seq.drop (Seq.length s - 29) s Seq.|> line, ()))
          readAll h tailRef
    judge ref c ls = case [ws | l <- ls, ws <- [T.words l], take 1 ws == [mismatchMarker]] of
      (_ : expected : actual : _) : _ -> ReleaseHashMismatch (maybe (T.pack r.name) id r.download) expected actual
      _ -> case [ws | l <- ls, ws <- [T.words l], take 1 ws == [archMarker]] of
        (_ : arch : _) : _ -> UnsupportedArchitecture arch
        _ -> ImageBuildFailed ref c ls

-- | The image of a recipe, built first if Podman does not have it, with
-- the build's progress to the callback. Gives its reference.
ensureImage :: Podman -> FilePath -> (Text -> IO ()) -> Recipe -> IO (Either ContainerError String)
ensureImage p work progress r =
  imageExists p r >>= \case
    Left e -> return (Left e)
    Right True -> return (Right (recipeImage r))
    Right False -> fmap (const (recipeImage r)) <$> buildImage p work progress r
