-- |
-- Module      : Haskoin.Store.Container.Valkey
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store's own Valkey, the Redis-compatible server, for a store that is
-- given no Redis: a rootless Podman container that the store owns
-- ("Haskoin.Store.Container"), from the image of
-- "Haskoin.Store.Container.Image".
--
-- * It runs as the user @valkey@ of its Ubuntu package, never as root of
--   its container, with every capability dropped, a read-only root
--   filesystem and no network at all (@--network none@): only the loopback
--   of its own namespace, on which it does not listen. On the host that
--   user is an id of the store's subordinate range, with no group of the
--   store's user.
-- * It listens on @valkey\/valkey.sock@ in the run directory and on no
--   port, and the store reaches it as @unix:PATH@ ('url').
-- * Its folders are open to every user (@0777@): @valkey\/@ in the run
--   directory, for its socket and its owner socket, and @data\/@ in its
--   data directory, for its snapshot. Each is inside a folder that only the
--   store's user can enter (@0700@): the run directory, and the data
--   directory. So no other user of the machine reaches them, and in the
--   container only the folder mounted is seen. Its socket is @0666@, so
--   that the store connects to it. The store owns the folders, so it can
--   remove the files that Valkey made in them, and Valkey makes no folder
--   of its own. A Valkey that escaped its container would have neither the
--   store's user nor any of its groups, and could not reach its own files
--   on the host.
-- * It never evicts a key (@maxmemory-policy noeviction@): the shared
--   mempool and the cache of extended public keys are not caches that may
--   lose a key in silence. Valkey refuses a write when it is full, and the
--   store sees the error.
-- * Its data is kept in a directory of the host between runs: a snapshot
--   at its clean stop, which @SIGTERM@ makes, and Valkey's usual snapshots
--   while it runs. A loss of it costs the cache only: the store refills the
--   mempool from its node.
-- * It is ready when it prints @Ready to accept connections unix@, and it
--   stops when the store closes its owner connection, or dies.
module Haskoin.Store.Container.Valkey
  ( ValkeyConfig (..),
    Valkey (..),
    startValkey,
    stopValkey,
    withValkey,
  )
where

import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Store.Container
  ( ContainerError (..),
    Launch (..),
    Lock,
    Podman,
    Running (..),
    absoluteDirectory,
    awaitExit,
    checkPodman,
    checkSocketPath,
    containerName,
    label,
    launch,
    lockDirectory,
    release,
    removeStale,
    unlockDirectory,
  )
import Haskoin.Store.Container.Image (ensureImage, valkeyRecipe)
import Haskoin.Store.Exception (bracket, onException)
import System.Exit (ExitCode)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)

-- | How to run Valkey.
data ValkeyConfig = ValkeyConfig
  { podman :: !Podman,
    -- | where Valkey keeps its data on the host, made if missing: its
    -- snapshot is in its folder @data@
    dataDir :: !FilePath,
    -- | the run directory, shared with the node: Valkey's sockets are in
    -- its folder @valkey@
    runDir :: !FilePath,
    -- | where the store may build an image
    workDir :: !FilePath,
    -- | Valkey's @maxmemory@, as @2gb@, or none: no bound but the machine's
    maxMemory :: !(Maybe String),
    -- | where each line goes that the build, the container and this module
    -- print
    log :: !(Text -> IO ())
  }

-- | A Valkey that runs.
data Valkey = Valkey
  { running :: !Running,
    lock :: !Lock,
    -- | its Unix socket
    socket :: !FilePath,
    -- | its URL, as the store reads it: @unix:PATH@
    url :: !String
  }

-- | Start Valkey: check Podman ('checkPodman') before anything else, so
-- that a store with a Redis of its own never needs Podman
-- ("Haskoin.Store.Container.RedisChoice"), then take the lock of the run
-- directory, build the image if
-- Podman does not have it, remove a stale container of the directory,
-- start the container and wait until Valkey is ready.
startValkey :: ValkeyConfig -> IO (Either ContainerError Valkey)
startValkey cfg =
  -- Podman is checked first, and only on the way to a container
  checkPodman cfg.podman >>= \case
    Left e -> return (Left e)
    Right _ -> startValkeyChecked cfg

-- | 'startValkey' once Podman is checked.
startValkeyChecked :: ValkeyConfig -> IO (Either ContainerError Valkey)
startValkeyChecked cfg = do
  dataDir <- absoluteDirectory cfg.dataDir
  runDir <- absoluteDirectory cfg.runDir
  let sockets = runDir </> "valkey"
      snapshots = dataDir </> "data"
      sock = sockets </> "valkey.sock"
  -- open folders, inside folders that only the store's user enters
  setFileMode runDir 0o700
  setFileMode dataDir 0o700
  mapM_ (\d -> createDirectoryIfMissing True d >> setFileMode d 0o777) [sockets, snapshots]
  checks <- mapM checkSocketPath [sock, sockets </> "valkey-owner.sock"]
  case sequence_ checks of
    Left e -> return (Left e)
    Right () ->
      lockDirectory runDir "valkey" >>= \case
        Left e -> return (Left e)
        Right lock -> do
          result <- start dataDir sockets snapshots sock lock `onException` unlockDirectory lock
          either (const (unlockDirectory lock)) (const (return ())) result
          return result
  where
    start dataDir sockets snapshots sock lock =
      ensureImage cfg.podman cfg.workDir cfg.log valkeyRecipe >>= \case
        Left e -> return (Left e)
        Right image ->
          removeStale cfg.podman (label dataDir) cfg.log >>= \case
            Left e -> return (Left e)
            Right () -> do
              let args =
                    [ "--port",
                      "0",
                      "--unixsocket",
                      "/run/haskoin/valkey.sock",
                      "--unixsocketperm",
                      "666",
                      "--dir",
                      "/data",
                      "--maxmemory-policy",
                      "noeviction",
                      "--save",
                      "3600 1 300 100 60 10000",
                      "--appendonly",
                      "no"
                    ]
                      <> maybe [] (\m -> ["--maxmemory", m]) cfg.maxMemory
              launched <-
                launch
                  Launch
                    { podman = cfg.podman,
                      name = containerName "valkey" dataDir,
                      labelled = label dataDir,
                      runDir = sockets,
                      owner = "valkey-owner.sock",
                      identity = ["--user", "valkey"],
                      options = ["--network", "none", "--volume", snapshots <> ":/data"],
                      image,
                      command = "-" : "/usr/bin/valkey-server" : args,
                      ready = ("Ready to accept connections unix" `T.isInfixOf`),
                      log = cfg.log
                    }
              return $ (\running -> Valkey {running, lock, socket = sock, url = "unix:" <> sock}) <$> launched

-- | Stop Valkey cleanly: close the owner connection, which sends it
-- @SIGTERM@, and wait for it to save its data and exit. Gives its exit
-- code, and lets the lock of the run directory go.
stopValkey :: Valkey -> IO ExitCode
stopValkey v = do
  release v.running
  code <- awaitExit v.running
  unlockDirectory v.lock
  return code

-- | Run an action with Valkey, and stop it however the action ends.
withValkey :: ValkeyConfig -> (Valkey -> IO a) -> IO (Either ContainerError a)
withValkey cfg act =
  bracket (startValkey cfg) (either (const (return ())) (\v -> () <$ stopValkey v)) $ \case
    Left e -> return (Left e)
    Right v -> Right <$> act v
