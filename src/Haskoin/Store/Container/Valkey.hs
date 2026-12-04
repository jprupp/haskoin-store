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
-- * It listens on @valkey.sock@ in the run directory and on no port, and
--   the store reaches it as @unix:PATH@ ('url').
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
import System.FilePath ((</>))

-- | How to run Valkey.
data ValkeyConfig = ValkeyConfig
  { podman :: !Podman,
    -- | where Valkey keeps its data on the host, made if missing
    dataDir :: !FilePath,
    -- | the run directory, shared with the node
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

-- | Start Valkey: take the lock of the run directory, build the image if
-- Podman does not have it, remove a stale container of the directory,
-- start the container and wait until Valkey is ready.
startValkey :: ValkeyConfig -> IO (Either ContainerError Valkey)
startValkey cfg = do
  dataDir <- absoluteDirectory cfg.dataDir
  runDir <- absoluteDirectory cfg.runDir
  let sock = runDir </> "valkey.sock"
  checks <- mapM checkSocketPath [sock, runDir </> "valkey-owner.sock"]
  case sequence_ checks of
    Left e -> return (Left e)
    Right () ->
      lockDirectory runDir "valkey" >>= \case
        Left e -> return (Left e)
        Right lock -> do
          result <- start dataDir runDir sock lock `onException` unlockDirectory lock
          either (const (unlockDirectory lock)) (const (return ())) result
          return result
  where
    start dataDir runDir sock lock =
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
                      "600",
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
                      runDir,
                      owner = "valkey-owner.sock",
                      options = ["--volume", dataDir <> ":/data"],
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
