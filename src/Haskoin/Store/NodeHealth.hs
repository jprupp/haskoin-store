-- |
-- Module      : Haskoin.Store.NodeHealth
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What @\/health@ reads of the parts of a store that take its blocks and
-- its transactions from the node that it follows: the link to the node,
-- the follower, the mirror of its mempool, and whether a request asked
-- for a look at the node. A plain record of functions.
--
-- = Why a record
--
-- The web server reports on parts that it does not run: the link to the
-- node ("Haskoin.Store.Node.Link"), the follower
-- ("Haskoin.Store.Follower") and the mirror of the node's mempool
-- ("Haskoin.Store.Mirror.Run"). A record lets the manager build it in one
-- place ('Haskoin.Store.Manager.Node.followHealth') without the web server
-- knowing those parts, and lets a test of the web server give one of its
-- own.
--
-- What the record gives are the types of the health check of
-- haskoin-core ('Haskoin.Store.Data.HealthCheck'): the @node@ section
-- ('Haskoin.Store.Data.NodeHealth') and the @mempool@ section
-- ('Haskoin.Store.Data.MempoolHealth'). Their
-- JSON, their texts and whether the store is healthy
-- ('Haskoin.Store.Data.isOK') are haskoin-core's, so that the store and
-- a client of @\/health@ read the same thing.
module Haskoin.Store.NodeHealth
  ( HealthReads (..),
  )
where

import Control.Concurrent.STM (STM)
import Haskoin.Store.Data (MempoolHealth, NodeHealth)

-- | What the health of a store says of the parts that take its blocks and
-- its transactions from its node, read when a check runs or a request
-- comes.
data HealthReads = HealthReads
  { -- | how the store stands with its node, the @node@ section of
    -- @\/health@: the link's two connections, the node's download, and the
    -- follower's stop in its own words
    node :: !(IO NodeHealth),
    -- | how the mempool stands with the node's (@mempool@ of @\/health@)
    mempool :: !(STM MempoolHealth),
    -- | the transactions of the node's mempool that the mirror asked for
    -- and has not taken in yet (@pending-txs@ of @\/health@)
    pending :: !(STM Int),
    -- | a request of @\/health@ came: the store probes its link
    -- ('Haskoin.Store.Node.Link.nodeAsked'), and answers without waiting
    -- for it. Only a request calls it, never a clock: the health that the
    -- web server works out by itself does not
    asked :: !(IO ())
  }
