-- |
-- Module      : Haskoin.Store.Notify
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Tell systemd that the store has started: the message @READY=1@ of
-- @sd_notify(3)@, one datagram to the Unix socket that the variable
-- @NOTIFY_SOCKET@ names. A unit of @Type=notify@ (the store's unit of the
-- Podman pod has @Notify=true@, which hands the socket to the container)
-- counts the store as started when it arrives, and Podman's automatic
-- update rolls an image back when its store fails before it.
--
-- The store sends it once it has accepted its database, before any
-- migration ("Haskoin.Store.Prepare"): a new image that crashes at its
-- start, or refuses the database, is rolled back, while a migration,
-- however long, never is, since the old image could not read the migrated
-- database. Without @NOTIFY_SOCKET@ nothing is sent: a store started by
-- hand, by a plain unit, or in a test.
module Haskoin.Store.Notify
  ( notifyReady,
    notifyReadyTo,
  )
where

import Control.Exception (bracket)
import Data.ByteString.Char8 qualified as C8
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Datagram), close, connect, socket)
import Network.Socket.ByteString (sendAll)
import System.Environment (lookupEnv)

-- | Send @READY=1@ to the socket of @NOTIFY_SOCKET@, if it is set.
notifyReady :: IO ()
notifyReady = lookupEnv "NOTIFY_SOCKET" >>= notifyReadyTo

-- | Send @READY=1@ to this socket, if any: a path, or an abstract name
-- written with a leading @\@@ as systemd writes it.
notifyReadyTo :: Maybe FilePath -> IO ()
notifyReadyTo Nothing = pure ()
notifyReadyTo (Just "") = pure ()
notifyReadyTo (Just path) =
  bracket (socket AF_UNIX Datagram 0) close $ \s -> do
    connect s (SockAddrUnix (address path))
    sendAll s (C8.pack "READY=1")
  where
    address ('@' : name) = '\0' : name
    address p = p
