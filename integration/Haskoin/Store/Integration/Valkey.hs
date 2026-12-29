-- |
-- Module      : Haskoin.Store.Integration.Valkey
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A Redis server for the tests and the benchmarks: Valkey, the
-- Redis-compatible server ("Haskoin.Store.Integration.Programs").
--
-- It listens on a Unix socket of its own and on no port, so tests that run
-- at once each reach their own, and the store reaches it as @unix:PATH@
-- ('Haskoin.Store.Startup.redisConnectInfo'), with the password of the
-- server.
module Haskoin.Store.Integration.Valkey
  ( Valkey (..),
    withValkey,
    withValkeyOf,
    valkeyConf,
  )
where

import Haskoin.Store.Integration.Programs (valkey)
import Haskoin.Store.Integration.Secret (newPassword, writePrivate)
import System.FilePath ((</>))
import Testbed (Ready (..), folder, start, withWorkspace)
import Testbed qualified

-- | A Valkey as the tests use it.
data Valkey = Valkey
  { -- | @unix:\/\/:PASSWORD\@PATH@, the Unix socket of the Valkey with
    -- its password, made for this Valkey alone; never to be shown
    url :: !String,
    -- | the file of its configuration, which holds the password
    configFile :: !FilePath,
    -- | halt it where it is, so that it answers nothing (@SIGSTOP@)
    freeze :: IO (),
    -- | let it go on (@SIGCONT@)
    thaw :: IO (),
    -- | kill it (@SIGKILL@), as a crash does
    kill :: IO ()
  }

-- | A Valkey for the action, with at most 128 MiB of data.
withValkey :: (Valkey -> IO a) -> IO a
withValkey = withValkeyOf 128

-- | A Valkey for the action, with nothing saved to disk and at most so many
-- MiB of data.
withValkeyOf :: Int -> (Valkey -> IO a) -> IO a
withValkeyOf megabytes act = withWorkspace $ \w -> do
  password <- newPassword
  let configFile = folder w </> "valkey.conf"
      socket = folder w </> "redis"
  writePrivate configFile (valkeyConf password)
  server <-
    start
      w
      valkey
      [ configFile,
        "--port",
        "0",
        "--unixsocket",
        socket,
        "--unixsocketperm",
        "700",
        "--save",
        "",
        "--appendonly",
        "no",
        "--maxmemory",
        show megabytes <> "mb",
        "--maxmemory-policy",
        "volatile-lru"
      ]
      (Prints "Ready to accept connections")
  act
    Valkey
      { url = "unix://:" <> password <> "@" <> socket,
        configFile,
        freeze = Testbed.freeze server,
        thaw = Testbed.thaw server,
        kill = Testbed.kill server
      }

-- | A @valkey.conf@ that asks for the password given.
valkeyConf :: String -> String
valkeyConf password = "requirepass " <> password <> "\n"
