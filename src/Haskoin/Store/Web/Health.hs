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
-- A check is made in two steps: 'gatherHealth' reads what the store keeps
-- into a t'HealthReport', one record of haskoin-client for each check, and
-- 'reportHealth' judges them with haskoin-client's functions
-- ('Haskoin.Store.Data.nodeCheck' and the others) into the answer. The
-- web server's own loop reads the report too: whether the member of the
-- fleet may take its turns depends on the record of the blocks alone
-- ('memberWellBy'), and when to look again on the age of the best header.
module Haskoin.Store.Web.Health
  ( handleHealth,
    HealthKept,
    newHealthKept,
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
import Data.Maybe (maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Block (BlockHash, BlockHeader (..), BlockHeight, headerHash)
import Haskoin.Network
import Haskoin.Store.Api.Common (jsonAnswer)
import Haskoin.Store.Api.Docs (OpDoc (..), documented, prose)
import Haskoin.Store.Api.Health qualified as Api
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Common (mainBlockTime)
import Haskoin.Store.Data
import Haskoin.Store.Database.BlockIndex (readerFolder)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Stats (FolderStats, folderStats, folderStatsJson)
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Member (Member, memberAilment, memberKeeping, memberShortfall)
import Haskoin.Store.Fleet.Pool.Decide (shortByReorganisation, shortByRestart)
import Haskoin.Store.Manager
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..), ageSince, headerSince)
import Haskoin.Store.Web.Config (Coalesce, Feeds (..), WebConfig (..), coalesced, newCoalesce)
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Warpy.Endpoint (Endpoint (..), get)
import Warpy.Request (segment)
import Warpy.Response (Outgoing (..), Payload (..), Response (..), Streaming (..))

-- | Handler for @GET \/health@: health of the store. A report of the
-- store's own state, not of the fleet's: it is given the configuration of
-- the server, with the store, and has no t'Pinned'.
--
-- The answer is what the endpoint sends for the health found, status,
-- headers and body ('healthEndpoint'): the requests of one moment share
-- one read of the checks ('coalesced'), and a read that finds what the
-- one before found, within the same second, sends the same bytes, made
-- once (type t'Haskoin.Store.Web.Health.HealthKept').
handleHealth ::
  WebConfig n ->
  Feeds n ->
  HealthKept ->
  WebState n ->
  GetHealth ->
  IO Outgoing
handleHealth cfg feeds kept st _ =
  withMetrics st (.health) $
    coalesced kept.once $ do
      -- a store that follows a node looks at it, without waiting: what the
      -- look finds is in the answers of the next requests
      cfg.store.nodeHealth.asked
      report <- gatherHealth cfg feeds ((.health) <$> st.pricing)
      readIORef kept.last >>= \case
        Just (r, out) | r == report -> return out
        _ -> do
          out <- whole (Api.getHealth.response.send (reportHealth report))
          writeIORef kept.last (Just (report, out))
          return out
  where
    -- the answer with its body made, to send as it is from then on
    whole out = case out.body of
      Bytes bs -> evaluate (L.fromStrict (L.toStrict bs)) >>= \made -> return out {body = Bytes made}
      _ -> return out

-- | The answer of @\/health@ that the last read of the checks made, with
-- the report that it is of, and the reads that requests at the same
-- moment share.
data HealthKept = HealthKept
  { once :: !(Coalesce Outgoing),
    last :: !(IORef (Maybe (HealthReport, Outgoing)))
  }

newHealthKept :: IO HealthKept
newHealthKept = HealthKept <$> newCoalesce <*> newIORef Nothing

-- | The endpoint of @\/health@ ('Haskoin.Store.Api.Health.getHealth') as the server answers
-- it: with what the endpoint sends for a health, made already
-- ('handleHealth'). Its documentation is that of the endpoint, without the
-- check @database@, which clients know from the stores before 4.0.0 and
-- this store does not make.
healthEndpoint :: Endpoint GetHealth Outgoing
healthEndpoint = case Api.getHealth of
  e@Endpoint {response = r, answerSamples = samples, description = about} ->
    e
      { response = r {send = id, receive = \_ _ _ -> Nothing, streaming = NotAStream},
        answerSamples = map (r.send . unchecked) samples,
        description = T.unlines . filter (not . T.isPrefixOf "| `database`") . T.lines <$> about
      }
  where
    unchecked :: Health -> Health
    unchecked h = h {checks = [c | c <- h.checks, not (ofDatabase c.detail)]}
    ofDatabase = \case
      DatabaseDetail _ -> True
      _ -> False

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

-- | Read every check, now, from what the store keeps, with when the newest
-- transaction entered the pool and the state of the price service: what a
-- request of @\/health@ answers ('handleHealth'), and what the health
-- check of the web server logs.
--
-- The checks ask neither the node nor Redis. Redis is not reported: a store
-- runs only while it has Redis, and stops when it loses it. The database is
-- not either: a store that cannot write its blocks stops too. How the store stands with its node and with the mempool of its node are what
-- the parts that take them from the node say now (the record
-- @HealthReads@ of "Haskoin.Store.NodeHealth"): a stop of the follower
-- fails the health at once.
--
-- = One moment
--
-- What the store keeps in memory is read in one STM transaction: the
-- link to the node, its best block, the walk of the follower, the mirror, the transactions it waits for, the newest
-- transaction of the pool, the fleet and the prices. They are of one
-- moment, so a report cannot say that the node is up and give the best
-- block of before it went down, nor a lag between a height and the best
-- block of another moment.
--
-- One read is not of that moment: the store's own best block, from its
-- database, which no STM transaction can hold. It is read first, and the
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
-- The mirror's state, whether the pool is short of what a reorganisation
-- took out of it, read from Redis as the check is made
-- ('Haskoin.Store.Fleet.Member.memberShortfall'), the transactions of the
-- node's mempool that it asked for and has not taken in, and the age of the newest transaction
-- of the pool or of the best header, whichever is newer, with their
-- maximums. The newest transaction is the last that the
-- events of the fleet said entered the pool, at the time that Redis added
-- that event (@feedEvents@).
gatherHealth :: WebConfig n -> Feeds n -> Maybe (TVar PriceHealth) -> IO HealthReport
gatherHealth cfg feeds priced = do
  now <- round <$> getPOSIXTime
  (own, switched) <- withSnapshotReader cfg.store.db $ \db -> do
    best <- ownBest db
    found <- switchedAt feeds.switched cfg.store.net (Q.getBlocksAtHeight db) (Q.getBlock db) best
    return (best, found)
  -- whether the pool is short of what a reorganisation or a restart took
  -- out of it, from Redis now, in one round trip: the move or the restart
  -- counts itself in the step that takes the transactions out, so no
  -- store, keeper or not, answers from a short pool and says otherwise. A
  -- Redis that cannot be read cannot say that the pool is whole: short
  -- both ways then. A store with no fleet has no pool, and nothing to
  -- restore or rebuild.
  (restoring, restarted) <- case cfg.store.fleet of
    Nothing -> return (False, False)
    Just m ->
      either (const (True, True)) (\c -> (shortByReorganisation c, shortByRestart c))
        <$> tryAny (memberShortfall m)
  let h = cfg.store.nodeHealth
  (node, heard, walked, mirror, pending, newest, fleet, pricing) <-
    atomically $
      (,,,,,,,)
        <$> h.node
        <*> h.nodeBest
        <*> h.walkedFrom
        <*> h.mempool
        <*> h.pending
        <*> readTVar feeds.newestTx
        -- the mempool once more, in the same transaction, for whether the
        -- pool fills again
        <*> traverse (\m -> h.mempool >>= \mirror -> fleetHealth mirror restarted m) cfg.store.fleet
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
            -- no limit is Nothing (-1 on the wire)
            maxAge = blockTimeoutAt cfg.limits cfg.store.net switched own.height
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
  return HealthReport {..}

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

-- | The height at which the chain up to a block switched to one-minute
-- blocks, if it has ('Haskoin.Network.fasterBlocksHeight'), from the
-- blocks at a height and the data of a block, as 'mainBlockTime' reads
-- them. Kept in a cell with the hash of the block it was found for, and
-- read again only for a block that is not the one kept: the cell is
-- @switched@ of t'Feeds'. A network that never switches reads nothing.
switchedAt ::
  IORef (Maybe (BlockHash, Maybe BlockHeight)) ->
  Network n ->
  (BlockHeight -> IO [BlockHash]) ->
  (BlockHash -> IO (Maybe (BlockData n))) ->
  BlockData n ->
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
ownBest :: DatabaseReader n -> IO (BlockData n)
ownBest db =
  Q.getBestBlock db >>= \case
    Nothing -> throwIO (userError "The database of the store has no best block")
    Just h -> Q.getBlock db h >>= maybe (throwIO (userError "The store lacks its best block")) return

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

-- | The endpoint of @\/dbstats@: the figures of the store's folder
-- ("Haskoin.Store.Database.Stats").
dbStatsEndpoint :: Endpoint GetDbStats FolderStats
dbStatsEndpoint =
  documented
    OpDoc
      { summary = "Database Statistics",
        description =
          Just . prose $
            [ "The state of the database of this server, for its operator and for",
              "monitoring: the block that its files end at, the newer blocks that it",
              "holds in memory, and the size of each file. Each number is an integer,",
              "in bytes or a count. `text` says the main ones for people; programs",
              "should read the numbers, as the wording may change.",
              "",
              "The call is cheap enough to poll: it reads the sizes of the files and",
              "none of their contents."
            ],
        tags = ["Network"],
        operationId = "getDbStats",
        success = Just "The state of the database.",
        notFound = Nothing,
        errors = [],
        answers = []
      }
    $ get "The statistics of the database" (GetDbStats <$ segment "dbstats") (jsonAnswer folderStatsJson)

-- | The statistics of the database.
dbStats :: DatabaseReader n -> WebState n -> GetDbStats -> IO FolderStats
dbStats db st _ = withMetrics st (.db) $ folderStats (readerFolder db)

-- | What is wrong with a store whose health fails, for its log: the texts
-- of the checks that fail, in their order.
ailments :: Health -> Text
ailments h = T.unwords [c.text | c <- h.checks, not c.ok]
