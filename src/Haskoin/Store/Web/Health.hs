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
-- A check is made in two steps: 'gatherHealth' reads what the store keeps
-- into a t'HealthReport', one record of haskoin-core for each check, and
-- 'reportHealth' judges them with haskoin-core's functions
-- ('Haskoin.Store.Data.nodeCheck' and the others) into the answer. The
-- web server's own loop reads the report too: whether the member of the
-- fleet may take its turns depends on the record of the blocks alone
-- ('memberWellBy'), and when to look again on the age of the best header.
--
module Haskoin.Store.Web.Health
  ( handleHealth,
    HealthReport (..),
    gatherHealth,
    reportHealth,
    nodeCheckOf,
    memberWellBy,
    switchedAt,
    maxPendingTxs,
    dbStats,
    ailments,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, readTVar)
import Control.Exception (throwIO)
import Data.IORef (IORef, readIORef, writeIORef)
import Data.Maybe (maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Block (BlockHash, BlockHeader (..), BlockHeight, headerHash)
import Haskoin.Network
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Common (mainBlockTime)
import Haskoin.Store.Data
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Follower (describeChecking)
import Haskoin.Store.Fleet.Member (Member, memberAilment, memberKeeping)
import Haskoin.Store.Manager
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..), ageSince, headerSince)
import Haskoin.Store.Web.Config (Feeds (..), WebConfig (..))
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon

-- | Handler for @GET \/health@: health of the store. A report of the
-- store's own state, not of the fleet's: it is given the configuration of
-- the server, with the store, and has no t'Pinned'.
handleHealth ::
  WebConfig ->
  Feeds ->
  WebState ->
  GetHealth ->
  IO Health
handleHealth cfg feeds st _ =
  withMetrics st (.health) $ do
    -- a store that follows a node looks at it, without waiting: what the
    -- look finds is in the answers of the next requests
    cfg.store.nodeHealth.asked
    reportHealth <$> gatherHealth cfg feeds st.prices

-- | What the checks of a store found, before they are judged: the data of
-- each check of @\/health@. The fleet is there for a store that has one,
-- as every store with Redis has, and the prices for a store that asks for
-- them.
data HealthReport = HealthReport
  { service :: !ServiceHealth,
    node :: !NodeHealth,
    -- | how far the first check of the store's chain has gone, while it
    -- runs: the store has not stopped, it has not started to follow yet
    -- ('Haskoin.Store.Follower.followerChecking'). Said in its own words by
    -- the check @node@, and not as the stop of a follower
    checking :: !(Maybe (Int, Int)),
    blocks :: !BlocksHealth,
    database :: !DatabaseHealth,
    mempool :: !MempoolHealth,
    fleet :: !(Maybe FleetHealth),
    prices :: !(Maybe PriceHealth)
  }
  deriving (Eq, Show)

-- | Read every check, now, from what the store keeps, with when the newest
-- transaction entered the pool and the state of the price service: what a
-- request of @\/health@ answers ('handleHealth'), and what the health
-- check of the web server logs.
--
-- The checks ask neither the node nor Redis. Redis is not reported: a store
-- runs only while it has Redis, and stops when it loses it. The database
-- is read every five seconds by a thread of its own
-- ("Haskoin.Store.Database.Stalls"), and is the last state it read. How
-- the store stands with its node and with the mempool of its node are what
-- the parts that take them from the node say now (the record
-- @HealthReads@ of "Haskoin.Store.NodeHealth"): a stop of the follower
-- fails the health at once.
--
-- = One moment
--
-- What the store keeps in memory is read in one STM transaction: the
-- link to the node, its best block, the walk of the follower, the record
-- of the writes, the mirror, the transactions it waits for, the newest
-- transaction of the pool, the fleet and the prices. They are of one
-- moment, so a report cannot say that the node is up and give the best
-- block of before it went down, nor a lag between a height and the best
-- block of another moment.
--
-- One read is not of that moment: the store's own best block, from
-- RocksDB, which no STM transaction can hold. It is read first, and the
-- follower may import a block in the moment before the rest is read: the
-- report then gives the store a block less than it has: its height of a
-- moment earlier. What the node, Redis and the fleet's other stores
-- have now is not read at all: the report is what this store knew of
-- them.
--
-- = The check of the blocks
--
-- The heights of the node's best block and of the store's, with the
-- maximum lag allowed, and the age of the best header with its maximum.
-- The node's height is 'Nothing' until the store has heard it since it
-- started: the check then fails, and never measures the store against its
-- own best block, which passed whatever the node had.
--
-- While the store walks over a reorganisation, its height is that of the
-- best block it walked from, until its own newest block is higher
-- ('Haskoin.Store.Follower.followerWalkedFrom'). Its database goes down
-- to the block where the branches meet and back up, and the store is not
-- behind by the depth of the walk: measured by its database, a
-- reorganisation deeper than the lag allowed failed the check, @\/health@
-- and the member's turns for that moment, though nothing was wrong. The
-- check still fails for what it is there for: a store that syncs, or
-- cannot import fast enough, is no walk over a reorganisation, and one
-- whose node's best block it cannot reach stops its walk, which ends it.
--
-- = The limit of the age
--
-- @max-age@ is the operator's @--block-timeout@ when there is one, and
-- else follows the chain ('blockTimeoutAt'): by the network, and by the
-- interval of the block that the store waits for, which on Bitcoin Cash
-- is one minute once the chain up to the store's best block has switched
-- to one-minute blocks. Where it switched is found from the times of the
-- headers ('Haskoin.Network.fasterBlocksHeight'): nothing on Bitcoin, some
-- eleven reads before the switch and two hundred after it. That is too
-- much for each request, so it is kept with the hash of the best block it
-- was found for (@switched@ of t'Feeds'), and found again only when the
-- best block is another: once for each new block, by the check that the
-- web server runs at it. A reorganisation needs no care: the chain up to
-- a block is fixed by the block's hash, so what was found for a hash is
-- right whenever that hash is the best block again. The reads are of one
-- snapshot of the database, with the best block that they start from: a
-- reorganisation of the moment cannot take the block from under them.
--
-- = The check of the mempool
--
-- The mirror's state, the transactions of the node's mempool that it
-- asked for and has not taken in, and the age of the newest transaction
-- of the pool or of the best header, whichever is newer, with their
-- maximums. The newest transaction is the last that the
-- events of the fleet said entered the pool, at the time that Redis added
-- that event (@feedEvents@).
gatherHealth :: WebConfig -> Feeds -> Maybe (TVar PriceHealth) -> IO HealthReport
gatherHealth cfg feeds priced = do
  now <- round <$> getPOSIXTime
  (own, switched) <- withSnapshotReader cfg.store.db $ \db -> do
    best <- ownBest db
    found <- switchedAt feeds.switched cfg.store.net (Q.getBlocksAtHeight db) (Q.getBlock db) best
    return (best, found)
  let h = cfg.store.nodeHealth
  (node, checking, heard, walked, database, mirror, pending, newest, fleet, pricing) <-
    atomically $
      (,,,,,,,,,)
        <$> h.node
        <*> h.checking
        <*> h.nodeBest
        <*> h.walkedFrom
        <*> readTVar cfg.store.writes
        <*> h.mempool
        <*> h.pending
        <*> readTVar feeds.newestTx
        -- the mempool once more, in the same transaction, for whether the
        -- pool fills again
        <*> traverse (\m -> h.mempool >>= (`fleetHealth` m)) cfg.store.fleet
        <*> traverse readTVar priced
  -- when the best block counts from: its time, or when the store first
  -- heard of it if that is earlier ('headerSince': a block's time may be
  -- up to two hours ahead of the clock); before the store has heard its
  -- node's best block, its own best block, by its time
  let since = case heard of
        Just (b, seen) -> headerSince now b.header.timestamp (Just seen)
        Nothing -> headerSince now own.header.timestamp Nothing
      blocks =
        BlocksHealth
          { headers = (.height) . fst <$> heard,
            blocks = maybe own.height (max own.height) walked,
            maxLag = fromIntegral cfg.maxLaggingBlocks,
            age = ageSince now since,
            maxAge = fromIntegral (blockTimeoutAt cfg.limits cfg.store.net switched own.height)
          }
      mempool =
        MempoolHealth
          { synced = mirror.synced,
            primed = mirror.primed,
            dirty = mirror.dirty,
            known = mirror.known,
            held = mirror.held,
            pending = fromIntegral pending,
            maxPending = fromIntegral maxPendingTxs,
            age = ageSince now (maybe since (max since) newest),
            maxAge = fromIntegral cfg.limits.txTimeout
          }
      -- the price service is reported, and never fails the check
      prices = priceAges now <$> pricing
      service =
        ServiceHealth
          { version = T.pack cfg.version,
            net = T.pack cfg.store.net.name,
            time = fromIntegral now
          }
  return HealthReport {..}

-- | The answer of @\/health@ from a report: each check judged by
-- haskoin-core, in the order of the report.
reportHealth :: HealthReport -> Health
reportHealth r =
  healthOf $
    [ serviceCheck r.service,
      nodeCheckOf r,
      blocksCheck r.blocks,
      databaseCheck r.database,
      mempoolCheck r.mempool
    ]
      <> map fleetCheck (maybeToList r.fleet)
      <> map pricesCheck (maybeToList r.prices)

-- | The check @node@ of a report. The first check of the store's chain
-- since it started is no stop of the follower, which 'nodeCheck' says in
-- the words of an alarm ("The store no longer follows the node's chain");
-- it is a normal step of a start, and the check says so, with how far it
-- has gone ('describeChecking'). The check still fails, as the store takes
-- no block yet, and still says first what else is wrong with the node (its
-- RPC, its ZeroMQ messages, its download).
nodeCheckOf :: HealthReport -> Check
nodeCheckOf r = case r.checking of
  Nothing -> nodeCheck r.node
  Just progress ->
    let others = nodeCheck r.node {stop = Nothing}
     in Check
          { status = Failing,
            text = T.unwords (describeChecking progress : [others.text | others.status == Failing]),
            detail = NodeDetail r.node
          }

-- | The height at which the chain up to a block switched to one-minute
-- blocks, if it has ('Haskoin.Network.fasterBlocksHeight'), from the
-- blocks at a height and the data of a block, as 'mainBlockTime' reads
-- them. Kept in a cell with the hash of the block it was found for, and
-- read again only for a block that is not the one kept: the cell is
-- @switched@ of t'Feeds'. A network that never switches reads nothing.
switchedAt ::
  IORef (Maybe (BlockHash, Maybe BlockHeight)) ->
  Network ->
  (BlockHeight -> IO [BlockHash]) ->
  (BlockHash -> IO (Maybe BlockData)) ->
  BlockData ->
  IO (Maybe BlockHeight)
switchedAt cell net blocksAt blockOf best =
  readIORef cell >>= \case
    Just (hash, found) | hash == here -> return found
    _ -> do
      found <- fasterBlocksHeight net (mainBlockTime blocksAt blockOf) best.height
      writeIORef cell (Just (here, found))
      return found
  where
    here = headerHash best.header

-- | The store's own best block, in its database as it is now. A database
-- without one, or without the block of its best hash, is a corrupt one.
ownBest :: DatabaseReader -> IO BlockData
ownBest db =
  Q.getBestBlock db >>= \case
    Nothing -> throwIO (userError "The database of the store has no best block")
    Just h -> Q.getBlock db h >>= maybe (throwIO (userError "The store lacks its best block")) return

-- | How the store stands with its fleet: whether its shared mempool fills
-- again after it was emptied, as the keeper's mirror says
-- (@refilling@ of t'MirrorHealth'), whether this store keeps it, and
-- whether this store's node is in conflict with the keeper's next block
-- or behind it ('Haskoin.Store.Fleet.ailment'). A store that is either
-- does not answer for its fleet: its member still takes its turns, and
-- votes.
fleetHealth :: MirrorHealth -> Member -> STM FleetHealth
fleetHealth mirror m = do
  let rebuilding = mirror.refilling
  keeper <- memberKeeping m
  ailment <- memberAilment m
  return
    FleetHealth
      { rebuilding,
        keeper,
        conflict = ailment == Just F.InConflict,
        behind = ailment == Just F.Lagging
      }

-- | The most transactions of the node's mempool that the mirror asked for
-- and has not taken in yet, 10,000, past which the check @mempool@ of
-- @\/health@ is degraded; it never fails the health of the store.
maxPendingTxs :: Int
maxPendingTxs = 10000

-- | Whether the member of the store's fleet may take its turns, by the
-- check of the blocks: 'Haskoin.Store.Fleet.memberWell', with how far
-- behind its node's best block the check found the store, if it has heard
-- that block. The age of the best header does not count: a fleet whose
-- node found no block for a while still moves.
memberWellBy :: BlocksHealth -> Bool
memberWellBy b = F.memberWell lag (maybe False (<= toInteger b.maxLag) lag)
  where
    lag = blocksLag b

-- | The statistics of the database.
dbStats :: DatabaseReader -> WebState -> GetDbStats -> IO DbStats
dbStats db st _ = withMetrics st (.db) $ readDbStats db

-- | What is wrong with a store whose health fails, for its log: the texts
-- of the checks that fail, in their order.
ailments :: Health -> Text
ailments h = T.unwords [c.text | c <- h.checks, not c.ok]
