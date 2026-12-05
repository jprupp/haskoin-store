{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.Health
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handler of @\/health@ ("Haskoin.Store.Api.Health") and the checks that
-- it answers from, and @\/dbstats@.
--
module Haskoin.Store.Web.Health
  ( handleHealth,
    memberWellBy,
    healthCheck,
    dbStats,
    ailments,
  )
where


import Control.Concurrent.STM (TVar, atomically, readTVarIO)
import Data.Int (Int64)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Block qualified as H
import Haskoin.Network
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Data
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
import Haskoin.Store.Manager
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.NodeHealth (HealthReads (..), ageSince, headerSince)
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server

import Haskoin.Store.Web.State

-- | Handler for @GET \/health@: health of the store.
handleHealth ::
  WebState ->
  GetHealth ->
  IO HealthCheck
handleHealth st _ =
  withMetrics st (.health) $ do
    -- a store that follows a node looks at it, without waiting: what the
    -- look finds is in the answers of the next requests
    st.config.store.nodeHealth.asked
    -- The checks are worked out now, ages included, from what the store
    -- keeps: they ask neither the node nor Redis. Redis is not reported: a
    -- store runs only while it has Redis, and stops when it loses it. The
    -- database is read every five seconds by a thread of its own
    -- ("Haskoin.Store.Database.Stalls"), and is the last state it read.
    -- How the store stands with its node and with the mempool of its node
    -- are what the parts that take them from the node say now
    -- (t'HealthReads'): a stop of the follower fails the health at once.
    h <- healthCheck st.config st.newestTx
    database <- readTVarIO st.config.store.writes
    mempool <- atomically st.config.store.nodeHealth.mempool
    -- the price service is reported, and never fails the check
    prices <- traverse (fmap (priceAges (fromIntegral h.time)) . readTVarIO) st.prices
    return h {database = Just database, mempool = Just mempool, prices}

-- | Heights of the node's best block and of the store's, and the maximum
-- lag allowed. The node's is 'Nothing' until the store has heard it since
-- it started: the check then fails, and never measures the store against
-- its own best block, which passed whatever the node had.
blockHealthCheck :: WebConfig -> IO BlockHealth
blockHealthCheck cfg = do
  let db = cfg.store.db
  headers <- fmap ((.height) . fst) <$> atomically cfg.store.nodeHealth.nodeBest
  blocks <-
    Q.getBestBlock db >>= \case
      Nothing -> return 0
      Just h -> maybe 0 (.height) <$> Q.getBlock db h
  return
    BlockHealth
      { headers,
        blocks,
        max = fromIntegral cfg.maxLaggingBlocks
      }

-- | Whether the member of the store's fleet may take its turns, by a
-- health check: 'Haskoin.Store.Fleet.memberWell', with how far behind its node's best block
-- the check found the store, if it has heard that block.
memberWellBy :: HealthCheck -> Bool
memberWellBy h = F.memberWell behind (isOK h.blocks)
  where
    -- as integers: the difference of two heights does not fit their type
    behind = (\top -> toInteger top - toInteger h.blocks.blocks) <$> h.blocks.headers

-- | When the best block counts from, for the ages of @\/health@: its time,
-- or when the store first heard of it if that is earlier ('headerSince':
-- a block's time may be up to two hours ahead of the clock). Before the
-- store has heard its node's best block, its own best block, by its time.
bestSince :: WebConfig -> Int64 -> IO Int64
bestSince cfg now =
  atomically cfg.store.nodeHealth.nodeBest >>= \case
    Just (h, seen) -> return (headerSince now h.header.timestamp (Just seen))
    Nothing -> (\h -> headerSince now h.header.timestamp Nothing) <$> cfg.store.chainView.best

-- | Age of the best header and the maximum allowed.
lastBlockHealthCheck :: WebConfig -> IO TimeHealth
lastBlockHealthCheck cfg = do
  n <- round <$> getPOSIXTime
  t <- bestSince cfg n
  return
    TimeHealth
      { age = ageSince n t,
        max = fromIntegral cfg.limits.blockTimeout
      }

-- | Age of the newest transaction of the pool or of the best header,
-- whichever is newer, and the maximum allowed. The newest transaction is
-- the last that the events of the fleet said entered the pool, at the
-- time that Redis added that event (@feedEvents@). Until 2026-12-05 the
-- health check asked Redis for the newest transaction of the pool every
-- second.
lastTxHealthCheck :: WebConfig -> TVar (Maybe Int64) -> IO TimeHealth
lastTxHealthCheck cfg entered = do
  n <- round <$> getPOSIXTime
  b <- bestSince cfg n
  t <- maybe b (max b) <$> readTVarIO entered
  return
    TimeHealth
      { age = ageSince n t,
        max = fromIntegral cfg.limits.txTimeout
      }

-- | Transactions of the node's mempool that the mirror asked for and has
-- not taken in yet, and the most allowed.
pendingTxsHealthCheck :: WebConfig -> IO MaxHealth
pendingTxsHealthCheck cfg = do
  n <- atomically cfg.store.nodeHealth.pending
  return
    MaxHealth
      { max = fromIntegral cfg.maxPendingTxs,
        count = fromIntegral n
      }

-- | Run every health check, now, from what the store keeps, with when the
-- newest transaction entered the pool: what a request of @\/health@ answers
-- ('handleHealth'), and what the health check of the web server logs.
healthCheck :: WebConfig -> TVar (Maybe Int64) -> IO HealthCheck
healthCheck cfg entered = do
  blocks <- blockHealthCheck cfg
  lastBlock <- lastBlockHealthCheck cfg
  lastTx <- lastTxHealthCheck cfg entered
  pendingTxs <- pendingTxsHealthCheck cfg
  -- what the store last heard of its node: the state of its link and of
  -- its follower, with no call to the node
  node <- atomically cfg.store.nodeHealth.node
  -- said, and never a failure: a store that reorganises is well, and
  -- holds its requests in line until it is done
  reorganising <- atomically cfg.store.nodeHealth.reorganising
  time <- round <$> getPOSIXTime
  return
    HealthCheck
      { network = cfg.store.net.name,
        version = cfg.version,
        -- filled in when the check is served, from the last poll of the
        -- database
        database = Nothing,
        mempool = Nothing,
        -- not reported yet
        prices = Nothing,
        node = Just node,
        ..
      }

-- | The statistics of the database.
dbStats :: WebState -> GetDbStats -> IO DbStats
dbStats st _ = withMetrics st (.db) $ readDbStats st.config.store.db

-- | What is wrong with a store whose health check fails, for its log.
ailments :: HealthCheck -> Text
ailments h =
  T.intercalate ", " . concat $
    [ [behind | not (isOK h.blocks)],
      [shown h.lastBlock.age <> " seconds since the last block" | not (isOK h.lastBlock)],
      ["its node's RPC does not answer" | Just n <- [h.node], not n.rpc],
      ["its node's ZeroMQ messages do not arrive" | Just n <- [h.node], not n.zmq],
      ["its node is in its initial block download" | Just n <- [h.node], not n.synced],
      ["not following its node: " <> why | Just n <- [h.node], Just why <- [n.stop]]
    ]
  where
    shown :: (Show a) => a -> Text
    shown = cs . show
    -- as integers: the difference of two heights does not fit their type
    behind = case h.blocks.headers of
      Nothing -> "its node's best block not known yet"
      Just top -> shown (toInteger top - toInteger h.blocks.blocks) <> " blocks behind the headers"
