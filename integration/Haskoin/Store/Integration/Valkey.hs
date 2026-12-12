-- |
-- Module      : Haskoin.Store.Integration.Valkey
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A Redis server for the integration tests: Valkey, the Redis-compatible
-- server that Ubuntu ships, from the image of the repository
-- (@containers\/valkey@), in a container of podman-test ("Test.Podman").
--
-- It listens on a Unix socket of its pod and on no port, so tests that run
-- at once each reach their own, and the store reaches it as @unix:PATH@
-- ('Haskoin.Store.Startup.redisConnectInfo'), with the password of the
-- server.
module Haskoin.Store.Integration.Valkey
  ( redisContainer,
    redisURL,
  )
where

import Haskoin.Store.Integration.Image (valkeyImage)
import Test.Podman (Address (..), ContainerSpec (..), Endpoint (..), Pod, address, container, socketInside)

-- | Valkey, from its image and as its user, on the socket @redis@ of its
-- pod (whose folder is open to every user), open to every user so that
-- the tests can reach it from outside the container, but only with the
-- password given (the first argument, from
-- 'Haskoin.Store.Integration.Secret.newPassword'), with nothing saved
-- to disk, at most 128 MiB of data and 256 MiB of memory.
redisContainer :: String -> ContainerSpec
redisContainer secret =
  (container "redis" valkeyImage)
    { command =
        [ "--requirepass",
          secret,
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
          "128mb"
        ],
      memory = Just "256m",
      endpoints = [Native "redis"]
    }

-- | The URL of the Valkey of a pod that was given the password, as the store
-- reads it: @unix:\/\/:PASSWORD\@PATH@.
redisURL :: String -> Pod -> String
redisURL secret p = case address p "redis" of
  UnixSocket path -> "unix://:" <> secret <> "@" <> path
  TcpPort host port -> "redis://:" <> secret <> "@" <> host <> ":" <> show port
