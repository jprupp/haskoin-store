-- |
-- Module      : Haskoin.Store.Integration.Valkey
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A Redis server for the integration tests: Valkey, the Redis-compatible
-- server, the program of the package's flake
-- ("Haskoin.Store.Integration.Image"), as a plain process or in a container
-- of testbed ("Testbed.Container"), as @Haskoin.Store.Services@ of the
-- tests chooses.
--
-- It listens on a Unix socket of its own and on no port, so tests that run
-- at once each reach their own, and the store reaches it as @unix:PATH@
-- ('Haskoin.Store.Startup.redisConnectInfo'), with the password of the
-- server.
module Haskoin.Store.Integration.Valkey
  ( redisContainer,
    redisURL,
  )
where

import Haskoin.Store.Integration.Image (valkeyImage)
import Haskoin.Store.Integration.Secret (Secret (..))
import Testbed.Container (Address (..), ContainerSpec (..), Endpoint (..), Group, address, container, socketInside)

-- | Valkey, from the flake, on the socket @redis@ of its group (whose folder
-- is open to every user), open to every user so that the tests can reach
-- it from outside the container, but only with the password of the
-- t'Secret' given, with nothing saved to disk and at most 128 MiB of data.
--
-- Its first argument is the file of the t'Secret' with the password, mounted
-- read-only, so that the password is not on its command line. It runs as
-- the root of its container, which is the user of the tests on this
-- machine, the only one that may read that file.
redisContainer :: Secret -> ContainerSpec
redisContainer secret =
  (container "redis" valkeyImage)
    { command =
        [ confInside,
          "--port",
          "0",
          "--unixsocket",
          socketInside "redis",
          "--unixsocketperm",
          "777",
          "--save",
          "",
          "--appendonly",
          "no",
          "--maxmemory",
          "128mb",
          "--maxmemory-policy",
          "volatile-lru"
        ],
      memory = Just "256m",
      options = ["--user", "0:0", "--volume", secret.valkeyConf <> ":" <> confInside <> ":ro,z"],
      endpoints = [Native "redis"]
    }
  where
    confInside = "/secret/valkey.conf"

-- | The URL of the Valkey of a group, with its password, as the store reads
-- it.
redisURL :: String -> Group -> String
redisURL secret p = case address p "redis" of
  UnixSocket path -> "unix://:" <> secret <> "@" <> path
  TcpPort host port -> "redis://:" <> secret <> "@" <> host <> ":" <> show port
