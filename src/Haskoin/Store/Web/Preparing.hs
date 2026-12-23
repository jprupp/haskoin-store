-- |
-- Module      : Haskoin.Store.Web.Preparing
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The web server of a store that is not ready yet: while it waits for its
-- node's initial block download to end, or builds its database by the
-- bootstrap ("Haskoin.Store.Prepare"). It answers @\/health@ with a health
-- that fails, 503: a check of type @service@, which says what the store is,
-- and one of type @preparation@, which fails and says what the store is
-- doing and how far its node is ('Haskoin.Store.Data.PreparationHealth').
-- Every other request gets the error @behind-fleet@, 503, as the store
-- answers a request that it has not the blocks for. Nothing comes from the
-- database, which is half built.
--
-- It listens on the socket that the web server of the store then takes
-- over ("Haskoin.Store.Web", 'Haskoin.Store.Web.runWebSocket'): the same
-- address, with no moment where nothing listens, so that a load balancer
-- or a supervisor sees a store that is not ready rather than one that is
-- gone. Each answer closes its connection, so that no client keeps a
-- connection to this server once the store's own serves.
--
-- A separate server rather than a state of the store's own: that one
-- answers from the database and the fleet at every route, and neither
-- exists yet.
module Haskoin.Store.Web.Preparing
  ( PreparingWeb (..),
    preparingHealth,
    servePreparing,
  )
where

import Control.Concurrent.STM (TVar, readTVarIO)
import Data.Bytewise.Json qualified as A
import Data.Int (Int64)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin (Net, Network)
import Haskoin.Store.Data
  ( Except (BehindFleet),
    Health,
    PreparationHealth,
    ServiceHealth (..),
    healthOf,
    preparationCheck,
    serviceCheck,
  )
import Network.HTTP.Types (hCacheControl, hConnection, hContentType, status503)
import Network.Socket (Socket)
import Network.Wai (Application, pathInfo, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket)
import Network.Wai.Handler.WarpTLS (runTLSSocket, tlsSettings)

-- | What the health of a store that is not ready says of the store.
data PreparingWeb (n :: Net) = PreparingWeb
  { net :: !(Network n),
    version :: !String,
    -- | the certificate and key, as the store's web server has them
    tls :: !(Maybe (FilePath, FilePath)),
    -- | what a request of @\/health@ does before it reads what the store
    -- says: make the store ask its node again, and wait for the answer
    -- while it waits for the node ('Haskoin.Store.Prepare.askAgain'). A
    -- node that downloads says nothing by itself, so the figures of its
    -- progress would be those of the first answer
    refresh :: !(IO ())
  }

-- | The health of a store that is not ready, at a time (seconds): the
-- service, and what the store is doing. It never passes. The checks of a
-- running store are not there: its database is half built and it follows
-- nothing yet, so they would say nothing true.
preparingHealth :: PreparingWeb n -> Int64 -> PreparationHealth -> Health
preparingHealth web now p =
  healthOf
    [ serviceCheck ServiceHealth {version = T.pack web.version, net = T.pack web.net.name, time = fromIntegral now},
      preparationCheck p
    ]

-- | The application: see the head of the module.
preparingApp :: PreparingWeb n -> TVar PreparationHealth -> Application
preparingApp web state req respond = case pathInfo req of
  ["health"] -> do
    web.refresh
    now <- round <$> getPOSIXTime
    p <- readTVarIO state
    respond (answer (A.encode (preparingHealth web now p)))
  _ -> respond (answer (A.encode BehindFleet))
  where
    answer =
      responseLBS
        status503
        [ (hContentType, "application/json"),
          ("Retry-After", "5"),
          (hCacheControl, "no-store"),
          (hConnection, "close")
        ]

-- | Serve @preparingApp@ on a socket that listens, with TLS when the
-- store's web server has it, until killed. The socket stays open, for the
-- store's web server to take over.
servePreparing :: PreparingWeb n -> Socket -> TVar PreparationHealth -> IO ()
servePreparing web sock state = case web.tls of
  Nothing -> runSettingsSocket defaultSettings sock app
  Just (certificate, key) -> runTLSSocket (tlsSettings certificate key) defaultSettings sock app
  where
    app = preparingApp web state
