{-# LANGUAGE RecordWildCards #-}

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
-- A check is made in three steps: 'healthInputs' reads what the store keeps
-- into a t'HealthInputs', 'reportOf' makes a t'HealthReport' of it, one
-- record of haskoin-client for each check, and 'reportHealth' judges them
-- with haskoin-client's functions ('Haskoin.Store.Data.nodeCheck' and the
-- others) into the answer. The answer is kept, and a request that reads the
-- same inputs again gets it as it is ('healthAnswer'). The
-- web server's own loop reads the report too: whether the member of the
-- fleet may take its turns depends on the record of the blocks alone
-- ('memberWellBy'), and when to look again on the age of the best header.
module Haskoin.Store.Web.Health
  ( handleHealth,
    HealthKept,
    newHealthKept,
    healthAnswer,
    HealthInputs (..),
    healthInputs,
    reportOf,
    healthEndpoint,
    HealthReport (..),
    gatherHealth,
    reportHealth,
    memberWellBy,
    switchedAt,
    dbStats,
    dbStatsEndpoint,
    ailments,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, readTVar)
import Control.Exception (evaluate, throwIO)
import Data.ByteString.Lazy qualified as L
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Maybe (maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.System (SystemTime (..), getSystemTime)
import Data.Word (Word32)
import Haskoin.Block (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Network
import Haskoin.Store.Api.Health qualified as Api
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Codec (encodeSmall)
import Haskoin.Store.Common (mainBlockTime)
import Haskoin.Store.Data
import Haskoin.Store.Database.BlockIndex (readerFolder)
import Haskoin.Store.Database.Folder (newestStep)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Stats (folderStats)
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Member (Member, memberAilment, memberKeeping, memberShortfall)
import Haskoin.Store.Fleet.Pool.Decide (shortByReorganisation, shortByRestart)
import Haskoin.Store.Manager
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..), ageSince, headerSince)
import Haskoin.Store.Web.Config (Feeds (..), OwnBest (..), WebConfig (..))
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Sediment (StepId (..))
import Warpy.Endpoint (Endpoint (..))
import Warpy.Response (Outgoing (..), Payload (..), Response (..), Streaming (..))

-- | Handler for @GET \/health@: health of the store. A report of the
-- store's own state, not of the fleet's: it is given the configuration of
-- the server, with the store, and has no t'Pinned'.
--
-- The answer is what the endpoint sends for the health found, status,
-- headers and body ('healthEndpoint'), made once for as long as what it is
-- made of stays the same ('healthAnswer').
handleHealth ::
  WebConfig n ->
  Feeds n ->
  HealthKept ->
  WebState n ->
  GetHealth ->
  IO Outgoing
handleHealth cfg feeds kept st _ =
  withMetrics st (.health) $ do
    -- a store that follows a node looks at it, without waiting: what the
    -- look finds is in the answers of the next requests
    cfg.store.nodeHealth.asked
    healthAnswer cfg feeds ((.health) <$> st.pricing) kept =<< secondNow

-- | The answer of @\/health@ at a second: the last one made, if the
-- t'HealthInputs' that it was made of are now as they were then, and else a
-- new one, which is kept. The inputs are read for each request, so no
-- answer is older than its request.
healthAnswer :: WebConfig n -> Feeds n -> Maybe (TVar PriceHealth) -> HealthKept -> Int64 -> IO Outgoing
healthAnswer cfg feeds priced (HealthKept kept) now = do
  inputs <- healthInputs cfg feeds priced now
  readIORef kept >>= \case
    Just (was, out) | was == inputs -> return out
    _ -> do
      out <- whole (Api.getHealth.response.send (reportHealth (reportOf cfg inputs)))
      writeIORef kept (Just (inputs, out))
      return out
  where
    -- the answer with its body made, to send as it is from then on
    whole out = case out.body of
      Bytes bs -> evaluate (L.fromStrict (L.toStrict bs)) >>= \made -> return out {body = Bytes made}
      _ -> return out

-- | The last answer of @\/health@ that was made, with what it was made of.
newtype HealthKept = HealthKept (IORef (Maybe (HealthInputs, Outgoing)))

newHealthKept :: IO HealthKept
newHealthKept = HealthKept <$> newIORef Nothing

-- | The second that the clock is nearest to, since 1970.
secondNow :: IO Int64
secondNow = do
  t <- getSystemTime
  return (if t.systemNanoseconds >= 500000000 then t.systemSeconds + 1 else t.systemSeconds)

-- | The endpoint of @\/health@ ('Haskoin.Store.Api.Health.getHealth') as
-- the server answers it: with what the endpoint sends for a health, made already
-- ('handleHealth').
healthEndpoint :: Endpoint GetHealth Outgoing
healthEndpoint = case Api.getHealth of
  e@Endpoint {response = r, answerSamples = samples} ->
    e
      { response = r {send = id, receive = \_ _ _ -> Nothing, streaming = NotAStream},
        answerSamples = map r.send samples
      }

-- | What the checks of a store found, before they are judged: the data of
-- each check of @\/health@. The fleet is there for a store that has one,
-- as every store with Redis has, and the prices for a store that asks for
-- them.
data HealthReport = HealthReport
  { service :: !ServiceHealth,
    node :: !NodeHealth,
    blocks :: !BlocksHealth,
    mempool :: !MempoolHealth,
    fleet :: !(Maybe FleetHealth),
    prices :: !(Maybe PriceHealth)
  }
  deriving (Eq, Show)

-- | All that a report of the health is made of, but the settings of the
-- server, which do not change while it runs ('reportOf'). Two reports of
-- equal inputs are the same, and an input that is not here cannot be in a
-- report.
data HealthInputs = HealthInputs
  { -- | the clock, in seconds: the @time@ of the check @service@, and what
    -- every age is counted to. So an answer is kept for a second at most
    now :: !Int64,
    -- | the store's own best block: each import and each block taken back
    own :: !OwnBest,
    -- | the link to the node and the follower: each change of either
    node :: !NodeHealth,
    -- | the height and the time of the node's best block, and when the store
    -- first heard of it: each block that the node says
    heard :: !(Maybe (BlockHeight, Word32, Int64)),
    -- | the height that the follower walked from: the start and the end of a
    -- reorganisation
    walked :: !(Maybe BlockHeight),
    -- | the mirror of the node's mempool: each change of its counts and its
    -- state
    mirror :: !MirrorHealth,
    -- | the transactions that the mirror waits for
    pending :: !Int,
    -- | when the newest transaction entered the pool: each event of one
    newest :: !(Maybe Int64),
    -- | whether the pool is short of what a reorganisation took out of it:
    -- the news of the pool, or Redis
    restoring :: !Bool,
    -- | how the store stands with its fleet: its turns as a member, the
    -- mirror, and the restarts of the pool, from the same source as
    -- @restoring@
    fleet :: !(Maybe FleetHealth),
    -- | the prices: each request to the price service
    pricing :: !(Maybe PriceHealth)
  }
  deriving (Eq, Show)

-- | Read every check, now: what the health check of the web server logs.
gatherHealth :: WebConfig n -> Feeds n -> Maybe (TVar PriceHealth) -> IO HealthReport
gatherHealth cfg feeds priced = reportOf cfg <$> (healthInputs cfg feeds priced =<< secondNow)

-- | Read what a report is made of, at a second, from what the store keeps,
-- with when the newest transaction entered the pool and the state of the
-- price service: for a request of @\/health@ ('healthAnswer'), and for the
-- health check of the web server ('gatherHealth').
--
-- The node is not asked. Redis is asked one thing, and only when the store
-- has no fresh view of the pool (below). Redis is not reported: a store
-- runs only while it has Redis, and stops when it loses it. The database is
-- not either: a store that cannot write its blocks stops too. How the store
-- stands with its node and with the mempool of its node are what the parts
-- that take them from the node say now (the record @HealthReads@ of
-- "Haskoin.Store.NodeHealth"): a stop of the follower fails the health at
-- once.
--
-- = One moment
--
-- What the store keeps in memory is read in one STM transaction: the
-- newest step of its folder, the link to the node, its best block, the walk
-- of the follower, the mirror, the transactions it waits for, the newest
-- transaction of the pool, the fleet and the prices. They are of one
-- moment, so a report cannot say that the node is up and give the best
-- block of before it went down, nor a lag between a height and the best
-- block of another moment.
--
-- What it says of the store's own best block is kept with the hash of that
-- block (@best@ of t'Feeds'). When the newest step is of another block, it
-- is read from a view of the database, which no STM transaction can hold,
-- and then the rest is read again: the follower may import a block between
-- the two, and the report then gives the store a block less than it has,
-- its height of a moment earlier. It carries the hash of the block that it
-- gives, so the next request sees that the step is another.
--
-- What the node, Redis and the fleet's other stores have now is not read at
-- all: the report is what this store knew of them.
--
-- = Whether the pool is short
--
-- That a reorganisation or a restart took transactions out of the pool that
-- are not back yet comes from the view of the pool in memory while that is
-- fresh, at most one second old, else from Redis
-- ('Haskoin.Store.Fleet.Member.memberShortfall'). A Redis that cannot be
-- read then, or does not answer in time, cannot say that the pool is whole:
-- it counts as short both ways. A store with no fleet has no pool, and
-- nothing to restore or rebuild.
healthInputs :: WebConfig n -> Feeds n -> Maybe (TVar PriceHealth) -> Int64 -> IO HealthInputs
healthInputs cfg feeds priced now = do
  (restoring, restarted) <- case cfg.store.fleet of
    Nothing -> return (False, False)
    Just m ->
      either (const (True, True)) (\c -> (shortByReorganisation c, shortByRestart c))
        <$> tryAny (memberShortfall m)
  let moment = do
        newestBlock <- newestStep (readerFolder cfg.store.db)
        node <- h.node
        heard <- fmap (\(b, seen) -> (b.height, b.header.timestamp, seen)) <$> h.nodeBest
        walked <- h.walkedFrom
        mirror <- h.mempool
        pending <- h.pending
        newest <- readTVar feeds.newestTx
        fleet <- traverse (fleetHealth mirror restarted) cfg.store.fleet
        pricing <- traverse readTVar priced
        return ((.hash) <$> newestBlock, \own -> HealthInputs {..})
  (newestBlock, inputsWith) <- atomically moment
  readIORef feeds.best >>= \case
    Just own | Just own.step == newestBlock -> return (inputsWith own)
    _ -> do
      own <- withSnapshotReader cfg.store.db (ownBest cfg.store.net)
      writeIORef feeds.best (Just own)
      (_, inputsNow) <- atomically moment
      return (inputsNow own)
  where
    h = cfg.store.nodeHealth

-- | The report of what was read.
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
-- behind by the depth of the walk, and a reorganisation deeper than the
-- lag allowed does not fail the check. The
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
-- to one-minute blocks ('switchedAt').
--
-- = The check of the mempool
--
-- The mirror's state, whether the pool is short of what a reorganisation
-- took out of it, the transactions of the node's mempool that it asked for
-- and has not taken in, and the age of the newest transaction of the pool
-- or of the best header, whichever is newer, with their maximums. The
-- newest transaction is the last that the events of the fleet said entered
-- the pool, at the time that Redis added that event (@feedEvents@).
reportOf :: WebConfig n -> HealthInputs -> HealthReport
reportOf cfg HealthInputs {..} = HealthReport {..}
  where
    -- when the best block counts from: its time, or when the store first
    -- heard of it if that is earlier ('headerSince': a block's time may be
    -- up to two hours ahead of the clock); before the store has heard its
    -- node's best block, its own best block, by its time
    since = case heard of
      Just (_, time, seen) -> headerSince now time (Just seen)
      Nothing -> headerSince now own.time Nothing
    blocks =
      BlocksHealth
        { headers = (\(height, _, _) -> height) <$> heard,
          blocks = maybe own.height (max own.height) walked,
          maxLag = fromIntegral cfg.maxLaggingBlocks,
          age = ageSince now since,
          -- no limit is Nothing (-1 on the wire)
          maxAge = blockTimeoutAt cfg.limits cfg.store.net own.switched own.height
        }
    mempool =
      MempoolHealth
        { synced = mirror.synced,
          primed = mirror.primed,
          restoring,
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

-- | The answer of @\/health@ from a report: each check judged by
-- haskoin-client, in the order of the report.
reportHealth :: HealthReport -> Health
reportHealth r =
  healthOf $
    [ serviceCheck r.service,
      nodeCheck r.node,
      blocksCheck r.blocks,
      mempoolCheck r.mempool
    ]
      <> map fleetCheck (maybeToList r.fleet)
      <> map pricesCheck (maybeToList r.prices)

-- | What the check of the blocks says of the store's own best block, from a
-- reader of one view: a reorganisation of the moment cannot take the block
-- from under it. A database without one, or without the block of its best
-- hash, is a corrupt one.
ownBest :: Network n -> DatabaseReader n -> IO OwnBest
ownBest net db = do
  hash <- Q.getBestBlock db >>= maybe (throwIO (userError "The database of the store has no best block")) return
  b <- Q.getBlockHead db hash >>= maybe (throwIO (userError "The store lacks its best block")) return
  switched <- switchedAt net (Q.getBlocksAtHeight db) (Q.getBlockHead db) b.height
  return OwnBest {step = encodeSmall hash, height = b.height, time = b.header.timestamp, switched}

-- | The height at which the chain up to a block switched to one-minute
-- blocks, if it has ('Haskoin.Network.fasterBlocksHeight'), from the blocks
-- at a height and the head of a block, as 'mainBlockTime' reads them, and
-- the height of the block. Nothing is read on Bitcoin, some eleven heads
-- before the switch and two hundred after it.
switchedAt ::
  Network n ->
  (BlockHeight -> IO [BlockHash]) ->
  (BlockHash -> IO (Maybe BlockHead)) ->
  BlockHeight ->
  IO (Maybe BlockHeight)
switchedAt net blocksAt headOf = fasterBlocksHeight net (mainBlockTime blocksAt headOf)

-- | How the store stands with its fleet: whether its shared mempool fills
-- again after it was emptied, as the keeper's mirror says
-- (@refilling@ of t'MirrorHealth') or as Redis says when the check is made
-- (the second argument: 'shortByRestart'), whether this store keeps it, and
-- whether this store's node is in conflict with the keeper's next block
-- or behind it ('Haskoin.Store.Fleet.ailment'). A store that is either
-- does not answer for its fleet: its member still takes its turns, and
-- votes.
fleetHealth :: MirrorHealth -> Bool -> Member n -> STM FleetHealth
fleetHealth mirror restarted m = do
  let rebuilding = mirror.refilling || restarted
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

-- | The endpoint of @\/dbstats@ ('Haskoin.Store.Api.Health.getDbStats'): the
-- figures of the store's folder ("Haskoin.Store.Database.Stats").
dbStatsEndpoint :: Endpoint GetDbStats DbStats
dbStatsEndpoint = Api.getDbStats

-- | The statistics of the database.
dbStats :: DatabaseReader n -> WebState n -> GetDbStats -> IO DbStats
dbStats db st _ = withMetrics st (.db) $ folderStats (readerFolder db)

-- | What is wrong with a store whose health fails, for its log: the texts
-- of the checks that fail, in their order.
ailments :: Health -> Text
ailments h = T.unwords [c.text | c <- h.checks, not c.ok]
