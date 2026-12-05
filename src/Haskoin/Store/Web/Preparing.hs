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
-- check that fails, 503, whose @node@ section says what the store is doing
-- (@stop@, and @synced@ false while the node downloads), and every other
-- request with the error @behind-fleet@, 503, as the store answers a
-- request that it has not the blocks for. Nothing comes from the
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
    preparingApp,
    servePreparing,
  )
where

import Control.Concurrent.STM (TVar, readTVarIO)
import Data.Aeson qualified as A
import Data.Int (Int64)
import Data.Word (Word64)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin (Network (..))
import Haskoin.Block (BlockHeader (..))
import Haskoin.Store.Data
  ( BlockHealth (..),
    Except (BehindFleet),
    HealthCheck (..),
    MaxHealth (..),
    NodeHealth (..),
    TimeHealth (..),
  )
import Haskoin.Store.NodeHealth (ageSince)
import Haskoin.Store.Prepare (Preparing (..))
import Network.HTTP.Types (hConnection, hContentType, status503)
import Network.Socket (Socket)
import Network.Wai (Application, pathInfo, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket)
import Network.Wai.Handler.WarpTLS (runTLSSocket, tlsSettings)

-- | What the health check of a store that is not ready says of itself:
-- the limits of the store's own check, and what it is.
data PreparingWeb = PreparingWeb
  { net :: !Network,
    version :: !String,
    -- | the store runs its node itself
    embedded :: !Bool,
    maxLaggingBlocks :: !Int,
    blockTimeout :: !Word64,
    txTimeout :: !Word64,
    maxPendingTxs :: !Int,
    -- | the certificate and key, as the store's web server has them
    tls :: !(Maybe (FilePath, FilePath))
  }

-- | The health check of a store that is not ready, at a time (seconds):
-- its database has no block, so the ages count from the genesis block,
-- and the node section says what the store does. It never passes.
preparingHealth :: PreparingWeb -> Int64 -> Preparing -> HealthCheck
preparingHealth web now p =
  HealthCheck
    { blocks = BlockHealth {headers = p.headers, blocks = 0, max = fromIntegral web.maxLaggingBlocks},
      lastBlock = TimeHealth {age = since, max = fromIntegral web.blockTimeout},
      lastTx = TimeHealth {age = since, max = fromIntegral web.txTimeout},
      pendingTxs = MaxHealth {count = 0, max = fromIntegral web.maxPendingTxs},
      network = web.net.name,
      version = web.version,
      time = fromIntegral now,
      node =
        Just
          NodeHealth
            { rpc = p.rpc,
              -- the store has no subscription of its own yet
              zmq = False,
              synced = p.synced,
              stop = Just ("The store is not following its node yet: it is " <> p.doing),
              embedded = web.embedded
            },
      -- not asked: the store does not use its Redis before it follows
      redis = Nothing,
      database = Nothing,
      mempool = Nothing,
      -- the prices are not fetched yet
      prices = Nothing
    }
  where
    since = ageSince now (fromIntegral web.net.genesisHeader.timestamp)

-- | The application: see the head of the module.
preparingApp :: PreparingWeb -> TVar Preparing -> Application
preparingApp web state req respond = case pathInfo req of
  ["health"] -> do
    now <- round <$> getPOSIXTime
    p <- readTVarIO state
    respond (answer (A.encode (preparingHealth web now p)))
  _ -> respond (answer (A.encode BehindFleet))
  where
    answer =
      responseLBS
        status503
        [(hContentType, "application/json"), ("Retry-After", "5"), (hConnection, "close")]

-- | Serve 'preparingApp' on a socket that listens, with TLS when the
-- store's web server has it, until killed. The socket stays open, for the
-- store's web server to take over.
servePreparing :: PreparingWeb -> Socket -> TVar Preparing -> IO ()
servePreparing web sock state = case web.tls of
  Nothing -> runSettingsSocket defaultSettings sock app
  Just (certificate, key) -> runTLSSocket (tlsSettings certificate key) defaultSettings sock app
  where
    app = preparingApp web state
