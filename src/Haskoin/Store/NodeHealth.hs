-- |
-- Module      : Haskoin.Store.NodeHealth
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What @\/health@ and @\/peers@ read of the parts of a store that take
-- blocks and transactions from the network: its peers, the connections to
-- the node of the operator, the consensus, the validation and how the
-- mempool stands with its sources. A plain record of functions.
--
-- = Why a record
--
-- The web server reports on parts that it does not run: the peer manager
-- of haskoin-node, the RPC and the ZeroMQ socket of the node
-- ("Haskoin.Store.NodePeer"), the block store's record of refused blocks
-- ("Haskoin.Store.Consensus"), the validation ("Haskoin.Store.Validate")
-- and the path of transactions into the pool ("Haskoin.Store.Ingest.Run").
-- The store is to follow a bitcoind instead of peers, and those parts go
-- or change; @\/health@ is then to report on the node in a section of its
-- own. A record lets that change swap the one place that builds it
-- ('Haskoin.Store.Manager.Node.nodeHealth') without touching the checks
-- of the web server, which read only these fields.
--
-- = What is temporary
--
-- All of it: each field is what the peer-to-peer node and the validation
-- tell today, as @\/health@ has said it since before the record. The
-- record changes no answer of @\/health@.
module Haskoin.Store.NodeHealth
  ( NodeHealth (..),
    NodeLink (..),
  )
where

import Control.Concurrent.STM (STM)
import Data.Aeson (Value)
import Data.Text (Text)
import Haskoin.Store.Data (ConsensusHealth, MempoolHealth, PeerInfo)

-- | What the health of a store says of the parts that take its blocks and
-- its transactions from the network, read when a check runs or a request
-- comes.
--
-- This is the seam between @\/health@, @\/peers@ and those parts. Its
-- present implementation, from the peer-to-peer node, the validation and
-- the path into the pool, is temporary
-- ('Haskoin.Store.Manager.Node.nodeHealth').
data NodeHealth = NodeHealth
  { -- | how many peers of the network are connected, the node of the
    -- operator through its RPC left out: the count of the check of peers
    peerCount :: !(IO Int),
    -- | the peers of the network that said who they are, for @\/peers@,
    -- the node of the operator left out
    peers :: !(IO [PeerInfo]),
    -- | the connections to the node of the operator: its RPC, and its
    -- ZeroMQ socket if the store was given one; none for a store without
    -- @--node-rpc@
    links :: !(IO [NodeLink]),
    -- | whether the store refused a block that has the work of a miner
    -- and no later block cleared it (@consensus@ of @\/health@)
    consensus :: !(STM ConsensusHealth),
    -- | what the store validates, and from which height (@validation@ of
    -- @\/health@, which decides nothing of the health)
    validation :: !(IO Value),
    -- | how the mempool stands with its sources (@mempool@ of @\/health@)
    mempool :: !(STM MempoolHealth),
    -- | the transactions asked of peers and not received yet
    -- (@pending-txs@ of @\/health@)
    pending :: !(STM Int)
  }

-- | One connection to the node of the operator, as the peers section of
-- @\/health@ names it.
data NodeLink = NodeLink
  { -- | @json-rpc@ or @zmq@
    kind :: !Text,
    connected :: !Bool
  }
  deriving (Eq, Show)
