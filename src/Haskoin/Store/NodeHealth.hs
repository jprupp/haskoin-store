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
-- place ("Haskoin.Store.Manager.Node") without the web server
-- knowing those parts, and lets a test of the web server give one of its
-- own.
--
-- What the record gives of the node is the data of the check @node@ of
-- haskoin-core ('Haskoin.Store.Data.NodeHealth'): its JSON, its text and
-- whether it passes ('Haskoin.Store.Data.nodeCheck') are haskoin-core's,
-- so that the store and a client of @\/health@ read the same thing. What
-- it gives of the mirror is a t'MirrorHealth', which the web server joins
-- with the counts and ages of the pool into the data of the check
-- @mempool@ ('Haskoin.Store.Data.MempoolHealth').
module Haskoin.Store.NodeHealth
  ( HealthReads (..),
    MirrorHealth (..),
    headerSince,
    ageSince,
    isRegtest,
    nodeSynced,
  )
where

import Control.Concurrent.STM (STM)
import Data.Int (Int64)
import Data.Maybe (maybeToList)
import Data.Word (Word32)
import Haskoin (Network (..))
import Haskoin.Store.ChainView (ChainHeader)
import Haskoin.Store.Data (NodeHealth)

-- | What the health of a store says of the parts that take its blocks and
-- its transactions from its node, read when a check runs or a request
-- comes. The reads are transactions of STM, so that the health check of
-- the web server can wait for what it depends on to change, rather than
-- look again on a clock ("Haskoin.Store.Web", @healthCheckLoop@).
data HealthReads = HealthReads
  { -- | how the store stands with its node, the data of the check @node@
    -- of @\/health@: the link's two connections, the node's download, the
    -- follower's stop in its own words, and whether it reorganises
    node :: !(STM NodeHealth),
    -- | how the mempool stands with the node's (the check @mempool@)
    mempool :: !(STM MirrorHealth),
    -- | the transactions of the node's mempool that the mirror asked for
    -- and has not taken in yet (@pending@ of the check @mempool@)
    pending :: !(STM Int),
    -- | a request of @\/health@ came: the store probes its link
    -- ('Haskoin.Store.Node.Link.nodeAsked'), and answers without waiting
    -- for it. Only a request calls it, never a clock: the health that the
    -- web server works out by itself does not
    asked :: !(IO ()),
    -- | the node's best block as the store last heard it, with when, by
    -- the store's clock in seconds, it first heard of that block
    -- ('Haskoin.Store.Follower.followerNodeBest'). 'Nothing' until it has
    -- heard one since it started: until then the store cannot tell how
    -- far behind its node it is, and is not well enough to take turns in
    -- its fleet ('Haskoin.Store.Fleet.memberWell')
    nodeBest :: !(STM (Maybe (ChainHeader, Int64))),
    -- | whether the follower is reorganising the store's chain
    -- ('Haskoin.Store.Follower.followerReorganising'): @\/health@ says so
    -- in the check @node@, a fact; requests go on meanwhile
    reorganising :: !(STM Bool),
    -- | the height of the store's best block when the walk that
    -- reorganises its chain took its first block back, while it walks
    -- ('Haskoin.Store.Follower.followerWalkedFrom'): the check @blocks@
    -- measures the store from there until the walk is over, and not by
    -- the depth of the walk
    walkedFrom :: !(STM (Maybe Word32))
  }

-- | How the mirror of a store stands with the mempool of its node: the
-- part of the check @mempool@ of @\/health@ that the mirror knows
-- ("Haskoin.Store.Mirror.Run"). Each field means what the field of the
-- same name of 'Haskoin.Store.Data.MempoolHealth' means.
data MirrorHealth = MirrorHealth
  { -- | the store may have missed transactions that its node has, and has
    -- not read the node's mempool since
    dirty :: !Bool,
    -- | transaction ids on their way to the shared mempool
    known :: !Word32,
    -- | transactions held: being offered, or waiting for a parent
    held :: !Word32,
    -- | the shared mempool holds the node's mempool as last read
    synced :: !Bool,
    -- | the shared mempool has been synced once since the store started
    primed :: !Bool,
    -- | the shared mempool was emptied, or its keeper changed, and it has
    -- not been synced since: the keeper fills it from its node's mempool
    -- (@rebuilding@ of the check @fleet@)
    refilling :: !Bool
  }
  deriving (Eq, Show)

-- | The time from which the age of a best block counts, for the @age@ of
-- the checks @blocks@ and @mempool@ of @\/health@: the block's own time, or when
-- the store first heard of it if that is earlier, and never later than
-- now.
--
-- A block's time may be up to two hours ahead of the clock by the rule of
-- consensus (@MAX_FUTURE_BLOCK_TIME@ of both nodes), and on Bitcoin's
-- testnet4 it is as a rule. Counted from the block's own time, such a
-- block had a negative age, and the checks could not fail until the clock
-- passed it, up to two hours late: a node that stopped finding blocks went
-- unseen for that long. Counted from when the store heard of it, the
-- checks fail on time. The block's time still wins when it is the
-- earlier: after a restart the store first hears of its node's best block
-- at its start, and a tip that is old stays old, never new because the
-- store has just started.
headerSince ::
  -- | now, by the store's clock, in seconds
  Int64 ->
  -- | the block's time
  Word32 ->
  -- | when the store first heard of the block, if it has
  Maybe Int64 ->
  Int64
headerSince now time seen = minimum (now : fromIntegral time : maybeToList seen)

-- | The age of what happened at a time: never negative, since a time
-- ahead of the clock (a transaction that the node dated by a clock a
-- little ahead of the store's) is of something that has just happened.
ageSince :: Int64 -> Int64 -> Int64
ageSince now t = max 0 (now - t)

-- | Whether the network is a regtest chain (@btcreg@, @bchreg@): a private
-- chain whose blocks come only when asked for.
isRegtest :: Network -> Bool
isRegtest net = net.name `elem` ["btcreg", "bchreg"]

-- | Whether the node is synced, from its network and its
-- @initialblockdownload@ flag. On regtest the flag only says that the
-- last block is more than a day old, and there is no network to be behind:
-- always synced. Elsewhere, synced once out of the initial download.
nodeSynced :: Network -> Bool -> Bool
nodeSynced net ibd = isRegtest net || not ibd
