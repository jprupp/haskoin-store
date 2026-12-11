{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Fleet.Member
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A store as a member of a fleet: what it does, with its own database and
-- the Redis that the fleet shares, so that every store of the fleet gives
-- the same answer to the same request. The rules are in
-- "Haskoin.Store.Fleet" and "Haskoin.Store.Fleet.Pool.Decide", Redis carries them
-- out through "Haskoin.Store.Fleet.Redis", and the reasons are in
-- @docs\/one-fleet.md@ and @docs\/fleet-mempool.md@.
--
-- = What a member does
--
-- * __It keeps a view of its database at each recent block__ ('noteBest'),
--   taken by the block store right after it imports or reverts a block,
--   and lets go of those that the rules no longer ask for.
--
-- * __It reports those blocks under a lease, and, as the keeper, moves the
--   fleet tip__ ('memberTick') to its own newest block, telling the pool
--   what the blocks in between did ('wayBetween'):
--   which transactions they confirmed and which outputs they spent, and,
--   across a reorganisation, which transactions of the abandoned blocks
--   they did not confirm. Across more blocks than a store goes through
--   ('farthest'), it moves the tip and starts the pool and the cache
--   again, which the keeper then fills again (@noteRestarts@).
--
-- * __It puts transactions in the shared pool__ ('memberPut') when the
--   mirror of the node's mempool says ("Haskoin.Store.Mirror.Run"), with
--   the outputs that they spend, from the store's view at the fleet tip or
--   from the pool. Nothing is judged: the node took them.
--
-- * __It answers from the view at the fleet tip with the pool on top__
--   ('answeringWith', 'redisPool'), and holds a request until it has a view of
--   the tip ('memberAwaitTip').
--
-- * __It keeps the fleet's cache of extended public keys__
--   ("Haskoin.Store.Fleet.XPub"): it answers the queries about a key from
--   it when the cache has the key ('fleetSession'), builds the entries
--   that requests missed ('memberCacheLoop'), with the lookahead of each
--   ('Haskoin.Store.Fleet.XPub.lookahead'), and brings the cache to the new
--   block in the same commit as the pool when it moves the tip
--   ('moveTip'). A move over a reorganisation empties the cache instead,
--   which the requests fill again.
--
-- = Why the member does not withdraw transactions
--
-- A transaction leaves the pool when it is replaced, when a block confirms
-- a conflicting one, and when the node lets it go. The first comes with
-- the put of the replacement, which spends what it replaces. The second
-- comes when the tip moves to that block. The third is the mirror's to
-- say ("Haskoin.Store.Mirror.Run"), from what the node publishes. A
-- member that simply does not have a transaction says nothing about it.
module Haskoin.Store.Fleet.Member
  ( -- * A member
    Member (..),
    MemberConfig (..),
    newMember,
    noteBest,
    memberKeeping,
    memberShortfall,
    keeperTarget,
    memberAwaiting,
    setHealthy,
    memberTick,
    memberLoop,
    memberProofIds,
    memberProof,
    memberEvents,

    -- * Answering
    memberAwaitTip,
    memberTip,
    answeringAt,
    answeringWith,
    TipMoved (..),
    redisPool,
    poolRecords,

    -- * The cache of extended public keys
    CacheMetrics (..),
    IndexerMetrics (..),
    memberCacheLoop,
    fleetSession,

    -- * The parts of a tick
    memberTurn,
    memberAilment,
    moveTip,
    keepingBegins,
    Between (..),
    wayBetween,
    changeOfWay,
    Way (..),
    farthest,
    PutResult (..),
    memberPut,
    memberWithdraw,
    memberWriting,
    memberPoolBody,
    poolTx,

    -- * The timing of the pool after a block
    BlockStart (..),
    startAt,
    startMoved,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTVarIO,
    orElse,
    readTVar,
    readTVarIO,
    registerDelay,
    retry,
    stateTVar,
    writeTVar,
  )
import Control.Exception (Exception, fromException, handle, throwIO, try)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Data.Bifunctor (first)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Either (rights)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub, partition)
import Data.Maybe (fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Serialize (Serialize, decode, encode, putWord64be, runPut)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeader (..),
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    blockHashToHex,
    eitherToMaybe,
    headerHash,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.Common (Limits (..), StoreRead (..), childKey, deriveAddresses, deriveFunction, loopForever, scanXPubBals)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    Except (..),
    Prev (..),
    Spender (..),
    TxData (..),
    UnixTime,
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    scriptTokens,
  )
import Haskoin.Store.Database.Bodies (blockTxDataOrKeys)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (From, PoolReads (..), pageStart, pooledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs, withSnapshotReader)
import Haskoin.Store.Database.Types (TxKey (..))
import Haskoin.Store.Database.Views (Views, hasView, heldViews, keepViews, newViews, takeView, withViewAt)
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Fleet (farthest)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Atomic.Redis (insist)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Fleet.Proofs (ProofEntry, readProof, readProofIds)
import Haskoin.Store.Fleet.Redis
import Haskoin.Store.Fleet.XPub
import Haskoin.Store.Log (LogLevel (..))
import Haskoin.Store.XPub (EntryMoved (..), XPubReads (..))
import Haskoin.Store.XPub.Indexer
  ( Indexer,
    Runner (..),
    Settings (..),
    Unservable (..),
    indexerStats,
    newIndexer,
    prefetch,
    requestWithin,
    runIndexer,
  )
import Haskoin.Store.XPub.Indexer qualified as I
import Haskoin.Store.XPub.Layer (Layer (..), decodeLayer, layerGet, layerId, layerOf, layerPut, layered)
import Haskoin.Store.XPub.Lock (Lock (..), defaultLockConfig, redisLock)
import Haskoin.Store.XPub.Service (Backend (..), Session (..), XPubs (..))
import System.IO (fixIO)
import System.Metrics.StatsD
  ( StatCounter,
    StatGauge,
    StatTiming,
    Stats,
    addTiming,
    incrementCounter,
    newStatCounter,
    newStatGauge,
    newStatTiming,
    setGauge,
  )
import System.Random (randomIO)

-- | How a store takes part in a fleet.
data MemberConfig = MemberConfig
  { -- | what every key of the fleet in Redis starts with
    prefix :: !ByteString,
    -- | the name of this store, which no other store of the fleet has
    name :: !ByteString,
    -- | how long a report counts for, in milliseconds. A store that stops
    -- reporting counts in the votes of its fleet for this long at most,
    -- and a keeper that stops holds the tip back for as long.
    lease :: !Word64,
    -- | how many recent blocks to keep views of and report. With more, the
    -- stores find a block in common sooner when they import several at
    -- once; each view keeps the files that it reads from being deleted.
    depth :: !Int,
    -- | how many extended public keys the fleet's cache of them may hold
    -- ("Haskoin.Store.Fleet.XPub"), evicted by GreedyDual: at least 1, as
    -- the cache cannot be turned off
    cacheMax :: !Int,
    -- | how many bytes of Redis the entries of that cache may take between
    -- them, as "Haskoin.Store.Fleet.XPub.Decide".@entryBytes@ estimates
    -- them: at least one megabyte, as the cache cannot be unbounded either
    cacheBytes :: !Integer,
    -- | the settings of the indexer of xpubs: its threads, and how long a
    -- request waits for an xpub ("Haskoin.Store.XPub.Indexer")
    indexer :: !Settings,
    -- | StatsD client, to report what the cache of extended public keys
    -- does, as t'CacheMetrics' lists, and, from the keeper's mirror, the
    -- timing of the pool after a block ("Haskoin.Store.Mirror.Run")
    stats :: !(Maybe Stats),
    -- | where to say what a log should have: that the cache was emptied
    -- and why, as information, and each entry built and each move of the
    -- cache, for debugging
    note :: !(LogLevel -> Text -> IO ()),
    -- | what the store's node says of a block, if it has it: its height
    -- and the work of the chain up to it (@chainwork@ of
    -- @getblockheader@). The store votes with it on the keeper's next
    -- block (@ballot@), and never works the figure out itself.
    nodeWork :: !(BlockHash -> IO (Maybe F.Held)),
    -- | the node's best block, with what 'nodeWork' says of it, if the
    -- node answers: what the keeper holds next (@propose@)
    nodeBest :: !(IO (Maybe (BlockHash, F.Held)))
  }

-- | StatsD metrics of the fleet's cache of extended public keys, as this
-- store sees it, under @fleet.cache@.
data CacheMetrics = CacheMetrics
  { -- | requests about a key whose balances the cache gave
    -- (@fleet.cache.hits@)
    hits :: !StatCounter,
    -- | requests about a key that the database answered: the cache did
    -- not have the key, had it with other addresses, or was not at the
    -- fleet tip (@fleet.cache.misses@)
    misses :: !StatCounter,
    -- | entries that this store built or added addresses to
    -- (@fleet.cache.builds@)
    builds :: !StatCounter,
    -- | builds that this store gave up, because the tip moved or another
    -- store wrote the entry (@fleet.cache.abandoned@)
    abandoned :: !StatCounter,
    -- | entries that this store evicted, those of the lowest priority by
    -- GreedyDual (@fleet.cache.evictions@)
    evictions :: !StatCounter,
    -- | times that this store emptied the cache (@fleet.cache.emptied@)
    emptied :: !StatCounter,
    -- | milliseconds to build an entry (@fleet.cache.build@)
    buildTime :: !StatTiming,
    -- | entries in the cache, one for each extended public key, whichever
    -- store built them (@fleet.cache.xpubs@)
    xpubs :: !StatGauge,
    -- | addresses that those entries have between them
    -- (@fleet.cache.addresses@)
    addresses :: !StatGauge
  }

-- | Register the metrics of the cache.
newCacheMetrics :: Stats -> IO CacheMetrics
newCacheMetrics s = do
  hits <- c "hits"
  misses <- c "misses"
  builds <- c "builds"
  abandoned <- c "abandoned"
  evictions <- c "evictions"
  emptied <- c "emptied"
  buildTime <- newStatTiming s "fleet.cache.build" 10
  xpubs <- newStatGauge s "fleet.cache.xpubs" 0
  addresses <- newStatGauge s "fleet.cache.addresses" 0
  return CacheMetrics {..}
  where
    c x = newStatCounter s ("fleet.cache." <> x) 10

-- | StatsD metrics of the indexer of xpubs of this store, under
-- @fleet.indexer@. The gauges are what it holds when the member reports;
-- each counter is raised by what it counted since the last report
-- (@indexerGauges@).
data IndexerMetrics = IndexerMetrics
  { -- | jobs in the queue (@fleet.indexer.queued@)
    queued :: !StatGauge,
    -- | jobs running (@fleet.indexer.running@)
    running :: !StatGauge,
    -- | requests waiting for a job (@fleet.indexer.waiting@)
    waiting :: !StatGauge,
    -- | the median time of the latest jobs, in milliseconds
    -- (@fleet.indexer.median@)
    median :: !StatGauge,
    -- | requests refused, by why (@fleet.indexer.refused.*@), and jobs
    -- that threw (@fleet.indexer.errors@), each with what it counts
    tallies :: ![(I.Counts -> Int, StatCounter)]
  }

-- | Register the metrics of the indexer.
newIndexerMetrics :: Stats -> IO IndexerMetrics
newIndexerMetrics s = do
  queued <- g "queued"
  running <- g "running"
  waiting <- g "waiting"
  median <- g "median"
  tallies <- mapM counter named
  return IndexerMetrics {..}
  where
    g x = newStatGauge s ("fleet.indexer." <> x) 0
    counter (name, count) = (count,) <$> newStatCounter s ("fleet.indexer." <> name) 1
    named =
      [ ("refused.other_store", (.refused.otherStore)),
        ("refused.queue_full", (.refused.queueFull)),
        ("refused.beyond_horizon", (.refused.beyondHorizon)),
        ("refused.too_long", (.refused.tooLong)),
        ("refused.waited_out", (.refused.waitedOut)),
        ("refused.not_in_sync", (.refused.notInSync)),
        ("errors", (.errors))
      ]

-- | Add to a counter of the cache, if metrics are reported.
tally :: Member -> (CacheMetrics -> StatCounter) -> Int -> IO ()
tally m which n = forM_ m.metrics (\x -> incrementCounter (which x) n)

-- | A store that is a member of a fleet.
data Member = Member
  { config :: !MemberConfig,
    redis :: !R.Connection,
    keys :: !FleetKeys,
    db :: !DatabaseReader,
    -- | the database as it was at each recent block
    views :: !(Views BlockHash),
    -- | the blocks that views were taken of, newest first
    recent :: !(TVar [BlockHash]),
    -- | the blocks of the store's last report, newest first: every report
    -- is taken, so a store that still catches up has reported too
    reported :: !(TVar [BlockHash]),
    -- | the fleet tip, read after that report
    tip :: !(TVar (Maybe BlockHash)),
    -- | whether the store's own health checks pass. While they do not, the
    -- member does nothing, so that its lease runs out and a store that is
    -- stuck does not hold the fleet back. False until the web server
    -- first says otherwise ('setHealthy').
    healthy :: !(TVar Bool),
    -- | whether the store was found unwell since the member's last whole
    -- turn, which it then takes as soon as the store is well ('setHealthy')
    owed :: !(TVar Bool),
    -- | whether the store has a new best block since the last whole turn
    -- ('noteBest')
    newBest :: !(TVar Bool),
    -- | how many turns the member took ('memberLoop'), whether they
    -- worked or not: the mirror of a store that follows a node hears at
    -- each whether its store keeps the pool ("Haskoin.Store.Mirror.Run")
    turns :: !(TVar Word64),
    -- | the tenure in which this store keeps the pool, if it does, as its
    -- last turn took or renewed it ('memberTurn'): the keeper moves the
    -- tip, and its mirror writes the pool
    keeping :: !(TVar (Maybe Tenure)),
    -- | held by each write of the keeper to the pool, so that they are made
    -- one after the other ('memberWriting'): a put or a withdrawal of the
    -- mirror, and a move of the tip.
    -- Only the keeper writes the pool, so nothing in Redis has to make
    -- one give way to another.
    writing :: !(MVar ()),
    -- | the store's vote on the block that the keeper holds next, and
    -- whether its newest block is close to it, as its last report said
    -- them; nothing while no keeper says a block ('memberAilment')
    standing :: !(TVar (Maybe (F.Vote, Bool))),
    -- | how many requests wait for the store to import the block of the
    -- fleet tip ('memberAwaitTip', 'memberAwaiting')
    awaiting :: !(TVar Int),
    -- | the indexer that builds the entries of the xpubs that requests
    -- miss, one store of the fleet for each, holding its dibs in Redis
    indexer :: !(Indexer XPubSpec),
    lock :: !(Lock XPubSpec),
    -- | for each xpub that requests wait for, how many builds Redis
    -- announced while they waited and how many wait (@awaitBuilt@). A key
    -- is there only while a request waits for it, so the map holds no more
    -- keys than there are waiting requests
    built :: !(TVar (HashMap ByteString (Int, Int))),
    -- | the ends of moves of the tip, and the takings out of their marks,
    -- that Redis announced ("Haskoin.Store.Fleet.Redis", @Cleared@): what a
    -- build that a move held back, and a read of an entry that a move
    -- writes, wait for
    cleared :: !Cleared,
    -- | the door to the cache, for the web server
    door :: !XPubs,
    -- | the metrics of the cache, if the configuration has a StatsD client
    metrics :: !(Maybe CacheMetrics),
    -- | the metrics of the indexer, if the configuration has a StatsD client
    indexMetrics :: !(Maybe IndexerMetrics),
    -- | what the indexer had counted at the last report to StatsD
    -- (@indexerGauges@)
    indexReported :: !(IORef I.Counts),
    -- | the count of restarts of the pool at the last turn (@noteRestarts@)
    restarts :: !(TVar (Maybe Integer)),
    -- | how many times this store found the pool emptied, because the
    -- pool started again: the keeper's mirror fills it again each time
    -- ("Haskoin.Store.Mirror.Run")
    refills :: !(TVar Int),
    -- | the transactions of the pool that the keeper's puts spent from,
    -- as the pool keeps them: a transaction's content never changes, so a
    -- put asks Redis only whether the pool still has them. A mempool in
    -- which each of a few hundred parents of four hundred outputs has
    -- most of a hundred thousand children read every parent again for
    -- each thousand children that it put (@memberPut@). With the bytes
    -- that they take, and emptied past @parentRoom@.
    parents :: !(IORef (Int, HashMap TxHash Tx)),
    -- | how many moves of the tip in a row this store tried and did not
    -- make: what it warns of ('moveTip')
    refused :: !(TVar Int),
    -- | the start of the timing of the pool after a block, while the store
    -- keeps: written by 'noteBest' and 'moveTip', ended or dropped by the
    -- keeper's mirror ("Haskoin.Store.Mirror.Run")
    started :: !(TVar (Maybe BlockStart))
  }

-- | The start of the timing of the pool after a block: the measure of how
-- long the keeper takes, from the end of the import of a block, to bring
-- the shared mempool in step with its node again. Only observation: no
-- decision reads it.
--
-- The measure starts at the end of an import while the store keeps
-- ('startAt'). A block that comes before the measure ends keeps the start
-- and names the newer block, so that one sample covers both: a second
-- start would measure a time that the first one is still in. The keeper's
-- mirror ends it once the fleet tip is at that block and the pool is in
-- step, and drops it when the keeping or the link is lost.
data BlockStart = BlockStart
  { -- | the tenure in which the store imported the block: a start of
    -- another tenure is never ended, so that a keeper that lost the
    -- keeping and took it again measures nothing from before
    tenure :: !Tenure,
    -- | the end of the first import of the measure, in nanoseconds of the
    -- monotonic clock ('getMonotonicTimeNSec')
    since :: !Word64,
    -- | the store's newest block since then, imported or reverted to
    block :: !BlockHash,
    -- | when this keeper moved the fleet tip to that block, if it did
    -- ('startMoved'): the end of the move's write in Redis, which takes
    -- out of the pool what the block confirmed
    moved :: !(Maybe Word64)
  }
  deriving (Eq, Show)

-- | The start after the import of a block, at an instant, by a store that
-- keeps in a tenure or does not keep: the first start of the tenure is
-- kept, and the block is the newest. A store that does not keep measures
-- nothing.
startAt :: Maybe Tenure -> Word64 -> BlockHash -> Maybe BlockStart -> Maybe BlockStart
startAt keeping now block old = case (keeping, old) of
  (Nothing, _) -> Nothing
  (Just t, Just s) | s.tenure == t -> Just s {block, moved = Nothing}
  (Just t, _) -> Just BlockStart {tenure = t, since = now, block, moved = Nothing}

-- | The start after the keeper moved the fleet tip to a block, at an
-- instant: a move to the block of the measure is its move.
startMoved :: Word64 -> BlockHash -> BlockStart -> BlockStart
startMoved now to s
  | s.block == to = s {moved = Just now}
  | otherwise = s

-- | A member with no views yet, on a connection to the Redis of the fleet.
newMember :: MemberConfig -> R.Connection -> DatabaseReader -> IO Member
newMember config redis db = do
  views <- newViews db
  recent <- newTVarIO []
  reported <- newTVarIO []
  tip <- newTVarIO Nothing
  -- unwell, and owing a turn, until it is first said to be well: a store
  -- takes no turn before it knows how far behind its node it is
  healthy <- newTVarIO False
  owed <- newTVarIO True
  newBest <- newTVarIO False
  turns <- newTVarIO 0
  keeping <- newTVarIO Nothing
  writing <- newMVar ()
  standing <- newTVarIO Nothing
  awaiting <- newTVarIO 0
  metrics <- mapM newCacheMetrics config.stats
  indexMetrics <- mapM newIndexerMetrics config.stats
  indexReported <- newIORef (I.Counts 0 0 0 0 0 (I.Refusals 0 0 0 0 0 0) 0 0)
  built <- newTVarIO HashMap.empty
  cleared <- newCleared
  restarts <- newTVarIO Nothing
  refills <- newTVarIO 0
  refused <- newTVarIO 0
  started <- newTVarIO Nothing
  parents <- newIORef (0, HashMap.empty)
  lock <- redisLock (defaultLockConfig (config.prefix <> "fleet:") config.name) redis xpubId
  fixIO $ \m -> do
    -- a build that Redis refused, as a full one refuses its writes, is
    -- said: the indexer only counts a job that fails. A build that said
    -- why it failed ('buildFor') is not said twice
    let failed x e
          | Just (NotBuilt _) <- fromException e = return ()
          | Just (Unservable _) <- fromException e = return ()
          | otherwise = config.note LevelWarn ("The xpub " <> decodeUtf8 (xpubId x) <> " was not built: " <> shown e)
        runner = Runner {index = buildFor m, ready = isJust <$> readTVarIO m.tip, failed}
    indexer <- newIndexer config.indexer lock runner
    let door =
          XPubs
            { backend =
                Backend
                  { ask = \x w -> requestWithin indexer w x,
                    await = awaitBuilt m,
                    eta = \x -> fmap fst <$> lock.holder x,
                    delete = \x -> True <$ cacheDrop redis (fleetKeys config.prefix 32) x
                  },
              patience = config.indexer.wait
            }
    return Member {keys = fleetKeys config.prefix 32, ..}

-- | Take a view of the database for its best block. The block store calls
-- this right after it imports or reverts a block, and when it starts,
-- before it writes anything else: the view is then of that block and of
-- nothing more.
--
-- The block joins the recent ones before its view is taken: @prune@ runs on
-- the member's thread too, and one that ran between the two would let go
-- of a view whose block it did not yet count as recent.
--
-- The keeper starts here the timing of the pool after a block
-- (see t'BlockStart'), at the instant that the import ended.
noteBest :: Member -> BlockHash -> IO ()
noteBest m block = do
  imported <- getMonotonicTimeNSec
  atomically . modifyTVar' m.recent $ \blocks -> take m.config.depth (block : filter (/= block) blocks)
  takeView m.views block
  prune m
  -- last, so that the turn that this wakes finds the view, and the move
  -- that it makes finds the start
  atomically $ do
    keeping <- readTVar m.keeping
    modifyTVar' m.started (startAt keeping imported block)
    writeTVar m.newBest True

-- | Say whether the store's own health checks pass. A store found unwell
-- owes a whole turn, which its member takes as soon as it is well again
-- ('Haskoin.Store.Fleet.turn'), instead of waiting up to two seconds for
-- its timer.
--
-- A member starts unwell, and takes no turn until this first says that it
-- is well: the web server of the store says so after each of its checks
-- ('Haskoin.Store.Fleet.memberWell'), the first of them as it starts. A
-- member that started well took a turn as soon as its store had noted its
-- best block, before the web server had checked anything: a store far
-- behind its node reported its old blocks to its fleet. A program that
-- runs a store with a fleet and no web server must call this itself.
setHealthy :: Member -> Bool -> STM ()
setHealthy m well = do
  writeTVar m.healthy well
  unless well (writeTVar m.owed True)

-- | Whether the pool of the fleet is short of what a reorganisation or a
-- restart took out of it
-- ('Haskoin.Store.Fleet.Pool.Decide.shortByReorganisation',
-- 'Haskoin.Store.Fleet.Pool.Decide.shortByRestart'):
-- @restoring@ of the check @mempool@ and @rebuilding@ of the check
-- @fleet@ of @\/health@. Read from Redis when it is asked, in one round
-- trip ('fleetShortfall'), not from what the member noted at its last
-- turn: the move or the restart takes the transactions out of the shared
-- pool and counts itself in one step, so a store that answers from the
-- pool says that it is short from that moment, whether it keeps the pool
-- or not, and whatever its last turn saw.
memberShortfall :: Member -> IO D.Shortfall
memberShortfall m = fleetShortfall m.redis m.keys

-- | Whether this store keeps the pool of its fleet, as its last turn took
-- or renewed the keeping ('memberTurn'): @keeper@ of the check @fleet@
-- of @\/health@.
memberKeeping :: Member -> STM Bool
memberKeeping m = isJust <$> readTVar m.keeping

-- | Let go of the views that the rules do not ask for: all but those of
-- the recent blocks, of the last report, and of the tip read after it. The
-- three are read in the transaction that lets the views go ('keepViews'),
-- so that the block store's thread and the member's, which both prune,
-- each decide on what is there at that moment.
prune :: Member -> IO ()
prune m = keepViews m.views $ do
  recent <- readTVar m.recent
  reported <- readTVar m.reported
  tip <- readTVar m.tip
  return (nub (F.keep (recent <> reported) tip))

-- | One round of what a member does: report, take or renew the keeping of
-- the pool, move the tip to this store's newest block if it keeps, and let
-- go of old views. Call it every second or two,
-- and when the best block changes. A store whose own health checks fail
-- must not call it: its leases then run out, and the fleet goes on
-- without it.
memberTick :: Member -> IO ()
memberTick m = do
  noteRestarts m
  kept <- readTVarIO m.keeping
  -- the steps of the turn, in the order of 'F.nextStep': the node's best
  -- block, asked once, which the keeper holds next and by which the rules
  -- judge the store; the turn in Redis; and for the keeper, the move of
  -- the tip
  let go step (best, tenure) = do
        now <- case step of
          F.StepLook -> (,tenure) <$> m.config.nodeBest
          F.StepTurn -> (best,) <$> memberTurn m best
          -- only the keeper writes the pool, and moves the tip with it:
          -- the mirror writes nothing meanwhile
          F.StepMove -> (best, tenure) <$ forM_ tenure (memberWriting m . moveTip m)
        mapM_ (\s -> go s now) (F.nextStep step (isJust (snd now)))
  go F.StepLook (Nothing, kept)
  memberWriting m $ do
    -- the tip is read after the report, as the rule of 'F.keep' asks
    tip <- fmap decoded <$> fleetTip m.redis m.keys
    -- A move that started the pool again ('fleetRestart') moved the tip
    -- and the count of restarts at once. The count is read after the tip,
    -- and counted as a refill before the tip is noted: a reader of the
    -- tip and then of the count never sees the store at a tip without the
    -- emptying that took it there.
    noteRestarts m
    atomically (writeTVar m.tip (fromMaybe Nothing tip))
  prune m
  cacheGauges m
  indexerGauges m
  where
    decoded = either (const Nothing) Just . decode

-- | The ids of the double-spend proofs of the pool of the fleet, in
-- hexadecimal, as the keeper of the pool wrote them to Redis
-- (@getdsprooflist@ of Bitcoin Cash Node). Empty on Bitcoin, which has
-- none.
memberProofIds :: Member -> IO [Text]
memberProofIds m = readProofIds m.redis m.keys

-- | A double-spend proof of the pool of the fleet, by its id or by the id
-- of the transaction that it is attached to (@getdsproof@ of Bitcoin Cash
-- Node).
memberProof :: Member -> Text -> IO (Maybe ProofEntry)
memberProof m = readProof m.redis m.keys

-- | Find out whether the pool was emptied since this store's last turn
-- ('fleetRestarts'), and if so count a refill. The pool is empty then, and the keeper's mirror reads its
-- node's mempool again; the refill brings back what the pool held before.
-- The first turn only notes the count.
noteRestarts :: Member -> IO ()
noteRestarts m = do
  now <- fleetRestarts m.redis m.keys
  restarted <- atomically $ do
    before <- readTVar m.restarts
    writeTVar m.restarts (Just now)
    let restarted = maybe False (/= now) before
    when restarted $ modifyTVar' m.refills (+ 1)
    return restarted
  when restarted . m.config.note LevelInfo $
    "The pool started again: it fills again from the node"

-- | Take the member's turns ('memberTick'), for as long as the store runs,
-- when the rule of 'Haskoin.Store.Fleet.turn' says: every two seconds, at
-- each new best block and when the store is well again, only while the
-- store's health checks pass. A turn that fails, as when Redis is gone,
-- ends the loop with its exception, and the store with it: Redis is a hard
-- dependency, and whatever runs the store starts it again.
--
-- The member waits in one transaction for what wakes it, and clears in
-- the same transaction what the turn will see to: a block or a health
-- that comes during the turn wakes it again after it, and none is lost
-- between the read and the clearing. Before, the member waited for a
-- block with a timer around it, and read the health after: a store that
-- the block made well took no turn for up to two seconds.
--
-- Transactions are not put here: the mirror of the node's mempool
-- ("Haskoin.Store.Mirror.Run") puts each as it comes ('memberPut').
memberLoop :: Member -> IO a
memberLoop m = registerDelay 2000000 >>= go
  where
    go timer = do
      atomically $ do
        wake <-
          F.Wake
            <$> readTVar m.healthy
            <*> readTVar m.owed
            <*> readTVar m.newBest
            <*> readTVar timer
        unless (F.turn wake) retry
        writeTVar m.owed False
        writeTVar m.newBest False
      memberTick m
      atomically (modifyTVar' m.turns (+ 1))
      registerDelay 2000000 >>= go

-- | Hear what happens to the fleet, for as long as the store runs: each
-- move of the tip and each transaction that enters or leaves the pool is
-- told to a function, in the order in which Redis has them, with when it
-- was added to the stream, in milliseconds of the clock of Redis (the
-- first part of its place). Every store of the fleet hears the same, which
-- is what its clients are told ('FleetEvent').
--
-- The telling starts from now, or from the oldest event that Redis keeps:
-- the second is for a listener that wants to hold the same history as the
-- other stores whenever it started, as the log of events of the web server
-- does. When Redis cannot be read, the exception ends the listening, and
-- the store with it.
--
-- Between events it waits in Redis, without a period: the read blocks
-- until an event comes, and ends when its connection does
-- ('fleetEventsAfter' says how a dead Redis ends it). An event added
-- before the read began is after the place it reads from, and is
-- answered at once: none is lost to the wait.
memberEvents :: Member -> Bool -> (Int64 -> FleetEvent -> IO ()) -> IO a
memberEvents m whole tell = newIORef (if whole then Just "0-0" else Nothing) >>= go
  where
    go at = listen at >> go at
    -- what there is after the place, waiting for it as long as it takes
    listen at = do
      from <- readIORef at >>= maybe (fleetEventsEnd m.redis m.keys) return
      writeIORef at (Just from)
      events <- fleetEventsAfter m.redis m.keys from 0
      forM_ events $ \(place, event) -> case C.readInt (C.takeWhile (/= '-') place) of
        Just (ms, _) -> tell (fromIntegral ms) event
        Nothing -> fail ("Unexpected place in the stream of events of the fleet: " <> C.unpack place)
      writeIORef at (Just (foldl (\_ (place, _) -> place) from events))

-- | A store's turn, in one step of Redis
-- ('Haskoin.Store.Fleet.Pool.Decide.turn'), with its node's best block,
-- if its node said one: it reports the blocks of the main chain that it
-- has views of, newest first; takes, renews or gives up the keeping of the
-- pool by the rules of 'Haskoin.Store.Fleet.stepsDown'; says the block
-- that it holds next if it keeps; and votes on the keeper's next block.
-- What the step needs from the store is read before it: the recent
-- blocks, where the store's newest block stands, and whether its main
-- chain has the next block that it read; a next block that changed since
-- is voted on by the recent blocks, in the step. The tenure in which
-- the store keeps now, if it does.
--
-- Steps down, and declines to take the keeping, are logged, with why.
memberTurn :: Member -> Maybe (BlockHash, F.Held) -> IO (Maybe Tenure)
memberTurn m best = do
  mine <- readTVarIO m.keeping
  held <- heldViews m.views
  recent <- readTVarIO m.recent
  blocks <- filterM main (filter (`elem` held) recent)
  newest <- Q.getBestBlock m.db >>= maybe (return Nothing) m.config.nodeWork
  seen <- fleetNext m.redis m.keys >>= mapM onMain
  fresh <- C.pack . show <$> (randomIO :: IO Word64)
  let k = D.poolKeys m.keys.prefix
      encoded = B.concat (map encode blocks)
  t <-
    insist m.redis $
      D.turn
        k
        m.config.name
        (toInteger m.config.lease)
        Nothing
        m.keys.size
        encoded
        mine
        fresh
        (first encode <$> best)
        newest
        seen
  now <- case t.lease of
    NotHeld -> return Nothing
    Renewed -> return mine
    TakenAnew new -> Just new <$ keepingBegins m new
    SteppedDown why -> do
      m.config.note LevelWarn (steppedDown why)
      return Nothing
    Declined -> do
      m.config.note LevelDebug $
        "No store keeps the pool, and this one may not take the keeping: \
        \it would have to give it up at once"
      return Nothing
  atomically $ do
    writeTVar m.keeping now
    writeTVar m.reported blocks
    writeTVar m.standing ((\(_, v, near) -> (v, near)) <$> t.standing)
  return now
  where
    main h = maybe False (.main) <$> Q.getBlock m.db h
    onMain (bytes, next) = case decode bytes of
      Right h -> (bytes,) . maybe False (\bd -> bd.main && bd.height == next.height) <$> Q.getBlock m.db h
      Left _ -> return (bytes, False)
    steppedDown = \case
      F.Outnumbered ->
        "This store gave up the keeping of the pool: more stores are in conflict with its node's best block \
        \than agree with it"
      F.Outpaced ->
        "This store gave up the keeping of the pool: every other store is two blocks or more past its node's \
        \best block"

-- | The one event of a change of keeper: this store took the keeping, in
-- this new tenure, and keeps from now on. Whatever a new keeper does once
-- (repair the pool from its node's mempool) starts here; the mirror
-- hears of it too, at its next turn ("Haskoin.Store.Mirror.Run",
-- @leaseTurn@). It is called once for each tenure, from 'memberTurn',
-- and only for a store that the rules let take the keeping
-- ('Haskoin.Store.Fleet.stepsDown').
keepingBegins :: Member -> Tenure -> IO ()
keepingBegins m t =
  m.config.note LevelInfo ("This store takes the keeping of the pool, in tenure " <> decodeUtf8 t.word)

-- | Which rule of the keeper's next block makes the store unwell, if one
-- does ('Haskoin.Store.Fleet.ailment'), as its last report found it: nothing while no keeper
-- says a block.
memberAilment :: Member -> STM (Maybe F.Ailment)
memberAilment m = (>>= uncurry F.ailment) <$> readTVar m.standing

-- | The block that the keeper moves the fleet tip to: its own newest
-- block, the first of its last report taken, if it has one. A store that
-- has not imported that block yet holds its requests until it has
-- ('memberAwaitTip'). This is the choice of the block alone; 'moveTip' writes it, and the check in the same step
-- ('Haskoin.Store.Fleet.Pool.Decide.advance') asks Redis for the same.
keeperTarget :: Member -> IO (Maybe ByteString)
keeperTarget m = fmap encode . listToMaybe <$> readTVarIO m.reported

-- | Move the fleet tip to the keeper's block ('keeperTarget'), if it is
-- another one, with what the blocks in between did to the pool and to the
-- cache of extended public keys, in one commit, as the keeper of the pool
-- under this tenure: only the keeper moves the tip. Says whether it moved.
--
-- The move begins under a token ('cacheBegin'), which has builds wait;
-- what the blocks did at the addresses that entries have is written in
-- pieces ('tipMoves',
-- 'cachePieces'); then 'fleetCommitTelling' moves the pool, the tip and the cache
-- together. A move that is refused is aborted, and the entries that it
-- wrote are dropped ('cacheAbort').
--
-- From the beginning of a move to its end the store says every two
-- seconds that it is at it ('cacheBeat'), which keeps the floor: whatever
-- else writes to the pool or to the cache gives way meanwhile
-- ('Haskoin.Store.Fleet.Pool.Decide.floorHeld'). The move of a full block
-- takes seconds to decide, and more than ten on a slow machine. When the
-- floor lasted ten seconds from the last piece, such a move lost it before
-- it was carried out, and the tip of a server stayed where it was while
-- its database went on. A move that is not over in ten minutes has gone
-- wrong: the store stops saying so then, and the floor is free ten
-- seconds later, as it is ten seconds after a store that stopped.
--
-- When the keeper cannot say what the blocks did, the pool is emptied, and
-- the cache with it, and the keeper's mirror fills it again: no other
-- store moves the tip, so none would say it instead. So it is when the way
-- is too long: v'TooFar'.
--
-- When the block that the store reported is no longer on its main chain,
-- because the store moved its chain after it reported the block, the tip
-- stays until the next turn: v'Unsettled'. Treating that as a way it
-- does not know emptied the pool of a store that was alone in the middle of
-- a reorganisation, and lost the transactions of the abandoned blocks that
-- no node had any more.
moveTip :: Member -> Tenure -> IO Bool
moveTip m tenure = do
  seen <- fleetTip m.redis m.keys
  keeperTarget m >>= \case
    Just target | Just target /= seen -> do
      token <- C.pack . show <$> (randomIO :: IO Word64)
      cacheBegin m.redis m.keys token (fromMaybe "" seen) >>= \case
        Moving -> do
          m.config.note LevelDebug "Fleet tip not moved: another store is moving it"
          return False
        BeginRaced -> return False
        Begun -> withAsync (beats token (300 :: Int)) (\_ -> moveWith seen token target)
    Just _ -> return False
    Nothing -> do
      m.config.note LevelDebug "Fleet tip not moved: this store reported no block"
      return False
  where
    -- the store says that it is at its move, so many times at most, and
    -- stops when the move is no longer its own
    beats token n = when (n > 0) $ do
      threadDelay 2000000
      still <- cacheBeat m.redis m.keys token
      when still (beats token (n - 1))
    -- the move under a token of the cache: what the blocks did at the
    -- addresses of the entries is written in pieces, and the commit moves
    -- the pool, the tip and the cache together
    moveWith seen token target = do
      began <- getMonotonicTimeNSec
      collected <- collector
      tried <- newIORef []
      cleaned <- newIORef 0
      cacheAt <- newIORef Nothing
      way <- case (traverse decode seen, decode target) of
        (Right from, Right to) -> wayBetween m.db from to
        _ -> return NoWay
      found <- getMonotonicTimeNSec
      let between = case way of
            Way b -> Just b
            _ -> Nothing
          path = maybe [] (map encode . (.path)) between
      -- what the blocks did at the addresses of the entries, read at the
      -- new tip: without a view of it, this store does not move the tip
      written <- case (way, decode target) of
        -- a way that abandons blocks empties the cache, and what those
        -- blocks did at its addresses is not read
        (Way b, _) | b.reorganised -> return True
        (Way b, Right to) ->
          withViewAt m.views to (\r -> tipMoves m.redis m.keys r b.added) >>= \case
            Just moves -> do
              getMonotonicTimeNSec >>= writeIORef cacheAt . Just
              cachePieces m.redis m.keys token (fromMaybe "" seen) moves
            Nothing -> return False
        (Way _, _) -> return False
        -- the store's chain moved since its report: not this turn
        (Unsettled, _) -> return False
        _ -> return True
      pieced <- getMonotonicTimeNSec
      moved <-
        if not written
          then return Raced
          else case way of
            TooFar -> do
              m.config.note LevelWarn $
                "The fleet tip is more than "
                  <> shown farthest
                  <> " blocks from "
                  <> blockName target
                  <> ": starting the shared mempool again there"
              fleetRestart m.redis m.keys Nothing tenure seen target
            _ -> do
              (moved', removed) <-
                fleetCommitTelling
                  (\a -> modifyIORef' tried (a :))
                  m.redis
                  m.keys
                  32
                  Nothing
                  tenure
                  seen
                  target
                  ((.pool) <$> between)
                  path
                  token
              writeIORef cleaned removed
              return moved'
      ended <- getMonotonicTimeNSec
      removed <- readIORef cleaned
      attempts <- reverse <$> readIORef tried
      collecting <- collector
      readAt <- fromMaybe pieced <$> readIORef cacheAt
      let ms a b = shown ((b - a) `div` 1000000)
          millis n = shown (n `div` 1000000)
          took = ms began ended <> " ms"
          -- what Redis answered otherwise when the move was to be carried
          -- out, if it was decided and then refused
          refusal = case mapMaybe (.changed) attempts of
            [] -> ""
            qs -> ", refused for the answer to " <> T.pack (show (last qs))
          -- Where the time went. Transactions wait for as long as a move
          -- takes, and what would shorten it depends on which part is
          -- long: reading the blocks from the database, the cache, the
          -- decision, which is gone through once for each time that Redis
          -- is asked, or Redis.
          parts =
            T.intercalate ", " $
              [ "over " <> shown (maybe 0 (length . (.pool.confirmed)) between) <> " transactions",
                "the blocks read in " <> ms began found <> " ms",
                "the cache read in " <> ms found readAt <> " and written in " <> ms readAt pieced <> " ms",
                "the pool cleaned of " <> shown removed <> " transactions"
              ]
                <> [ mconcat
                       [ "decided in ",
                         millis a.planning,
                         " ms, ",
                         millis a.waiting,
                         " of them in ",
                         shown a.passes,
                         " calls to Redis, with ",
                         shown a.answers,
                         " answers and ",
                         shown a.written,
                         " writes, and ",
                         maybe "carried out" (const "refused") a.changed,
                         " in ",
                         millis a.carrying,
                         " ms"
                       ]
                   | a <- attempts
                   ]
                -- every thread waits while the collector runs, this one
                -- too: a store with a large heap may spend most of a move
                -- there, whatever the move does
                <> [ mconcat
                       [ "the collector ran for ",
                         shown ((after.gc_elapsed_ns - before.gc_elapsed_ns) `div` 1000000),
                         " ms meanwhile, in ",
                         shown (after.gcs - before.gcs),
                         " collections, ",
                         shown (after.major_gcs - before.major_gcs),
                         " of the whole heap"
                       ]
                   | (Just before, Just after) <- [(collected, collecting)]
                   ]
      m.config.note LevelDebug . mconcat $
        [ "Fleet tip from ",
          maybe "none" blockName seen,
          " to ",
          blockName target,
          case moved of
            MovedTo _ -> ": moved"
            Stays -> ": stays"
            Raced -> ": not moved, Redis had another tip or other reports by then"
            NotKeeping -> ": not moved, this store no longer keeps the pool",
          " in ",
          took,
          " (",
          parts,
          ")",
          refusal,
          case way of
            Way _ -> ""
            NoWay -> " (this store does not know the way)"
            Unsettled -> " (the chain of this store moved since its report)"
            TooFar -> " (the way is too long)"
        ]
      case moved of
        MovedTo _ -> do
          -- the store's fleet tip is the new one before this write of the
          -- keeper ends, so that the next put reads the view of the new
          -- tip; the fence of the put in Redis refuses one planned at the
          -- old ('Haskoin.Store.Fleet.Pool.Write.write'). The count of
          -- restarts is read before the tip is noted, as at the end of the
          -- turn ('memberTick')
          noteRestarts m
          -- with the instant of the move, for the timing of the pool
          -- after a block ('BlockStart')
          forM_ (decode target) $ \to -> atomically $ do
            writeTVar m.tip (Just to)
            modifyTVar' m.started (fmap (startMoved ended to))
          case way of
            Way b
              | b.reorganised ->
                  m.config.note LevelInfo . mconcat $
                    [ "The fleet tip moved to ",
                      blockName target,
                      " over a reorganisation: what spent from the abandoned blocks left the shared mempool, ",
                      "and the cache of xpubs starts again there"
                    ]
              | otherwise -> return ()
            _ -> wasEmptied m target "the shared mempool started again"
          -- transactions wait for as long as a move takes, so one that
          -- they notice is said, with where its time went. It was said
          -- from five seconds: the move over a full block then came
          -- under that, and nothing said what the two seconds or so
          -- that were left of it were made of
          when (ended - began >= 1000000000) . m.config.note LevelInfo $
            "The fleet tip moved to " <> blockName target <> " in " <> took <> ": " <> parts
          atomically (writeTVar m.refused 0)
          return True
        _ -> do
          -- A move that is refused once is nothing: another store made
          -- it, or the store was not ready. Refused turn after turn, the
          -- store answers from an old block while its database goes on,
          -- and its health, which looks at the database, says that all
          -- is well. That happened, in silence, so it is said.
          n <- atomically (stateTVar m.refused (\x -> (x + 1, x + 1)))
          when (n == 5 || n `mod` 150 == 0) . m.config.note LevelWarn . mconcat $
            [ "The fleet tip has not moved in ",
              shown n,
              " turns of this store, from ",
              maybe "none" blockName seen,
              " to ",
              blockName target,
              ": the store answers from the block that it is at. The last took ",
              took,
              " (",
              parts,
              ")",
              refusal
            ]
          False <$ cacheAbort m.redis m.keys token
    -- what the collector has done so far, if the store keeps count
    -- (@+RTS -T@)
    collector =
      getRTSStatsEnabled >>= \case
        True -> Just <$> getRTSStats
        False -> return Nothing

-- | What the blocks between two tips did.
data Between = Between
  { -- | what they did to the pool
    pool :: !PoolChange,
    -- | the transactions of the blocks of the main chain from where it
    -- left the way to the first tip, up to the second, in their order
    added :: ![TxData],
    -- | whether blocks of the way to the first tip were abandoned: what
    -- spends from their transactions leaves the pool then, unless the new
    -- blocks confirm it, and the cache starts again; the mirror reads the
    -- node's mempool again, and puts back what the node took back
    reorganised :: !Bool,
    -- | those blocks of the main chain, oldest first, the second tip last:
    -- what the fleet tells its clients that the tip moved through
    path :: ![BlockHash]
  }

-- | What a store can say of the way between two tips.
data Way
  = -- | what the blocks between them did
    Way !Between
  | -- | nothing: it does not have the first tip, or the blocks between
    -- do not connect in its database. The keeper then empties the pool.
    NoWay
  | -- | not yet: the second tip is not on its main chain as the database
    -- has it now. The store reported the tip, and its chain has moved
    -- since, as when it reverts blocks in a reorganisation; its next report
    -- says where it is. The tip waits for the next turn.
    Unsettled
  | -- | it has both, and the way is longer than 'farthest' blocks on one
    -- side of the fork. That is so for every store.
    TooFar

-- | What the blocks between two tips did, read from the database as it is
-- now: the transactions of the blocks of the main chain from where it
-- forked from the first tip to the second, which are confirmed, with the
-- outputs that they spend, and the ids of the transactions of the blocks
-- that the way abandons, which the new blocks do not confirm: only their
-- ids, which the abandoned blocks keep in the database. Without a first
-- tip there was no pool, and
-- the blocks did nothing to it. It tells a way that is too long from one
-- that the store does not know, for what the keeper says of the move; the
-- keeper empties the pool either way.
wayBetween :: DatabaseReader -> Maybe BlockHash -> BlockHash -> IO Way
wayBetween db from to = withSnapshotReader db $ \r -> do
  let -- the blocks from one that is not on the main chain back to it
      back :: Int -> BlockHash -> IO (Either Way ([BlockData], BlockData))
      back n h
        | n > farthest = return (Left TooFar)
        | otherwise =
            Q.getBlock r h >>= \case
              Nothing -> return (Left NoWay)
              Just bd
                | bd.main -> return (Right ([], bd))
                | otherwise -> fmap (\(bs, fork) -> (bd : bs, fork)) <$> back (n + 1) bd.header.prev
      -- the blocks of the main chain from a block down to above a height
      down :: Int -> BlockData -> BlockData -> IO (Either Way [BlockData])
      down n fork bd
        | n > farthest = return (Left TooFar)
        | bd.height <= fork.height = return (if bd.header == fork.header then Right [] else Left NoWay)
        | otherwise =
            Q.getBlock r bd.header.prev >>= \case
              Nothing -> return (Left NoWay)
              Just parent -> fmap (bd :) <$> down (n + 1) fork parent
  target <- Q.getBlock r to
  left <- case from of
    Just h -> back 0 h
    -- without a tip there was no pool, and nothing for the blocks to do
    Nothing -> return (maybe (Left NoWay) (Right . ([],)) target)
  case (target, left) of
    (_, Left none) -> return none
    (Just bd, Right (abandoned, fork))
      | bd.main ->
          down 0 fork bd >>= \case
            Left none -> return none
            Right added -> wayWith r abandoned added
    -- the store reported the second tip, and has moved on since
    _ -> return Unsettled
  where
    wayWith r abandoned added = do
      new <- concat <$> mapM (confirmedBy r) (reverse added)
      let pool = changeOfWay [t | bd <- abandoned, t <- bd.txs] (map (.tx) new)
      let path = map (headerHash . (.header)) (reverse added)
      return (Way Between {pool, added = new, reorganised = not (null abandoned), path})
    confirmedBy :: DatabaseReader -> BlockData -> IO [TxData]
    confirmedBy = blockTxDataOrKeys

-- | What a way between two tips does to the pool, from the ids of the
-- transactions of the blocks that it abandons and the transactions of the
-- blocks that it adds, in their order: what the new blocks confirm leaves
-- quietly, and what spends an output that they spend, or an output of a
-- transaction of the abandoned blocks that they do not confirm, leaves
-- with all that spends from it.
--
-- The outputs of such a transaction are in no block of the chain at the
-- new tip, so a transaction that spends one has nothing to spend there
-- unless the pool has the transaction again. The node takes back what of
-- the abandoned blocks is still valid, and the mirror's next reading
-- puts it back, with its children ("Haskoin.Store.Mirror"): until then
-- the pool lacks them, and never shows a transaction whose inputs exist
-- nowhere.
changeOfWay :: [TxHash] -> [Tx] -> PoolChange
changeOfWay abandoned new =
  PoolChange
    { confirmed = map (encode . txHash) new,
      spent =
        [encode i.outpoint | tx <- new, i <- tx.inputs, i.outpoint /= nullOutPoint]
          <> [encode t | t <- abandoned, not (HashSet.member t confirmed)],
      abandons = not (null abandoned)
    }
  where
    confirmed = HashSet.fromList (map txHash new)

-- | A transaction as the pool keeps it: its body without spenders, at the
-- time that it entered the pool, and what it does at each address: the
-- transaction touches it, spends an output of it, or pays to it. It is a
-- function of the transaction and that time alone.
poolTx :: Network -> TxData -> PoolTx
poolTx net td =
  PoolTx
    { txid = encode h,
      time,
      inputs = [encode op | op <- spent],
      body = encode (td :: TxData) {block = MemRef time, deleted = False, spenders = IntMap.empty},
      entries =
        [PoolTouches (encode a) | a <- touched]
          <> [ PoolSpends (encode a) (encode i.outpoint) p.value
             | (k, i) <- zip [0 :: Int ..] td.tx.inputs,
               i.outpoint /= nullOutPoint,
               Just p <- [IntMap.lookup k td.prevs],
               Just a <- [address p.script]
             ]
          <> [ PoolPays (encode a) (encode (OutPoint h i)) o.value o.script
             | (i, o) <- zip [0 ..] td.tx.outputs,
               Just a <- [address o.script]
             ]
          -- the outputs that hold tokens, made and used up (CashTokens)
          <> [ PoolMakes (tokenOut (OutPoint h i) o.script t) {coins = Just (o.value, o.script)}
             | (i, o) <- zip [0 ..] td.tx.outputs,
               Just t <- [scriptTokens net o.script]
             ]
          <> [ PoolUses (tokenOut i.outpoint p.script t)
             | (k, i) <- zip [0 :: Int ..] td.tx.inputs,
               i.outpoint /= nullOutPoint,
               Just p <- [IntMap.lookup k td.prevs],
               Just t <- [scriptTokens net p.script]
             ]
    }
  where
    h = txHash td.tx
    -- never 0, which in an entry is the chain's layer
    -- ("Haskoin.Store.Fleet.XPub".'score')
    time = case td.block of
      MemRef t -> max 1 t
      BlockRef {} -> max 1 td.timestamp
    spent = [i.outpoint | i <- td.tx.inputs, i.outpoint /= nullOutPoint]
    address = eitherToMaybe . scriptToAddressBS net
    tokenOut op s t =
      PoolTokenOut
        { address = encode <$> address s,
          output = encode op,
          category = encode t.category,
          amount = t.amount,
          nft = isJust t.nft,
          coins = Nothing
        }
    touched =
      nub $
        mapMaybe (address . (.script)) (IntMap.elems td.prevs)
          <> mapMaybe (address . (.script)) td.tx.outputs

-- | What became of a transaction of the node's mempool that the mirror
-- gave to the pool ('memberPut').
data PutResult
  = -- | the pool has it now
    Pooled
  | -- | a block of the store's view at the fleet tip has it: the node
    -- announced it after the store imported that block, and the pool has
    -- nothing to take
    InBlock
  | -- | it spends from these transactions, which neither the view nor the
    -- pool has, so that the pool cannot say what it does at addresses
    Orphaned ![TxHash]
  | -- | a coinbase that no block of the view has: only a block has one,
    -- and no mempool, though a node announces the coinbase of a block
    -- that it takes back
    Coinbase
  | -- | nothing now: the store no longer keeps, has no view of the fleet
    -- tip, or the tip moved while it read the pool
    Again
  deriving (Eq, Show)

-- | Make the keeper's writes to the pool one after the other ('writing').
memberWriting :: Member -> IO a -> IO a
memberWriting m = withMVar m.writing . const

-- | Take transactions of the pool out, with all that spends them, under
-- the keeper's tenure, as one write of the keeper ('memberWriting'):
-- those that left, or 'Nothing' when the store no longer keeps.
memberWithdraw :: Member -> Tenure -> [TxHash] -> IO (Maybe [ByteString])
memberWithdraw m t hs = memberWriting m (poolWithdraw m.redis m.keys 32 t (map encode hs))

-- | Put transactions of the mempool of the node that the store follows in
-- the pool, for the mirror of that mempool ("Haskoin.Store.Mirror.Run"),
-- each with the time at which the store has it, and say what became of
-- each, in their order. Nothing is judged: the node took them, and the
-- pool takes what the keeper gives it ('Haskoin.Store.Fleet.Pool.Write.writeAll').
--
-- What the store must find is data: the output that each input spends,
-- for what the transaction does at addresses and to tokens. It looks in
-- its view at the fleet tip, then in the transactions before it in the
-- list that are put, then in the pool. A transaction whose output it finds
-- nowhere is not put ('Orphaned'), nor is what spends from it later in the
-- list, and the mirror reads the node's mempool again at the next move of
-- the tip, or sooner (@docs\/mempool-mirror.md@). It looks only in the
-- transactions put before it, not in every one of the list: otherwise the
-- child of an orphan of the same list would go into the pool without its
-- parent.
--
-- = One write
--
-- It is one write of the keeper ('memberWriting'): no move of the tip
-- comes between the reads of the view and of the pool and the put, so
-- what it read still holds when it puts. The transactions go to the pool
-- in batches ('poolPut', 'Haskoin.Store.Fleet.Pool.Write.batchSize'), each
-- a transaction of Redis: one at a time, a transaction would cost about a
-- millisecond, nearly all of it round trips to Redis.
memberPut :: Member -> Tenure -> [(UnixTime, Tx)] -> IO [PutResult]
memberPut _ _ [] = return []
memberPut m tenure txs =
  memberWriting m $
    -- the fleet tip moved while the store read the pool: a new keeper, or
    -- one that the store missed. Nothing is put, and the mirror reads the
    -- node's mempool again at the next move
    handle (\TipMoved -> again <$ m.config.note LevelDebug moved) $
      readTVarIO m.tip >>= \case
        Nothing -> m.config.note LevelDebug "Nothing put: no fleet tip known" >> return again
        Just tip ->
          withViewAt m.views tip (\at -> putAt at tip) >>= \case
            Just r -> return r
            Nothing -> do
              m.config.note LevelDebug ("Nothing put: no view of the fleet tip " <> blockHashToHex tip)
              return again
  where
    again = Again <$ txs
    moved = "Nothing put: the tip moved while the store read the pool"
    listed = HashMap.fromList [(txHash tx, tx) | (_, tx) <- txs]
    putAt at tip = do
      pin <- newPin (encode tip)
      viewed <- forM txs (inView at)
      -- the transactions of the pool that the transactions spend from,
      -- and that the list does not have: their outputs, not what spends
      -- them ('poolRecords')
      let wanted =
            nub [p | Right (_, _, found) <- viewed, Left p <- found, not (HashMap.member p listed)]
      (held, known) <- readIORef m.parents
      let (seen, unseen) = partition (`HashMap.member` known) wanted
      living <- concat <$> mapM (poolLiving m.redis m.keys pin) (chunks seen)
      bodies <- concat <$> mapM (poolRecords m.db.net m.redis m.keys pin) (chunks unseen)
      let read' = HashMap.fromList [(txHash td.tx, td.tx) | Just td <- bodies]
          alive = HashSet.fromList [h | (h, True) <- zip seen living]
          pooled = HashMap.union read' (HashMap.filterWithKey (\h _ -> HashSet.member h alive) known)
      -- kept for the next put, all of them emptied past the room
      let size = sum (map (B.length . encode) (HashMap.elems read'))
      writeIORef m.parents $
        if held + size > parentRoom then (size, read') else (held + size, HashMap.union read' known)
      -- in the order of the list: a transaction of the list is a parent
      -- once it is to be put, so that the child of one that is not, such
      -- as an orphan, is an orphan too
      let judge (taken, out) = \case
            Left why -> (taken, Left why : out)
            Right v -> case ready (parentIn taken) v of
              Right td -> (HashMap.insert (txHash td.tx) td.tx taken, Right td : out)
              Left why -> (taken, Left why : out)
          parentIn taken p = HashMap.lookup p taken <|> HashMap.lookup p pooled
          judged = reverse (snd (foldl' judge (HashMap.empty, []) viewed))
          given = [poolTx m.db.net td | Right td <- judged]
      kept <- poolPut m.redis m.keys 32 tenure (Just (encode tip)) given
      return [either id (const (if kept then Pooled else Again)) j | j <- judged]
    -- what the view at the tip says of a transaction: that it is in a
    -- block or a coinbase, or the output that each input spends if the
    -- view has it, and otherwise the transaction that should
    inView at (time, tx)
      | any ((== nullOutPoint) . (.outpoint)) tx.inputs =
          Q.getTxRef at (txHash tx) <&> \case
            Just _ -> Left InBlock
            Nothing -> Left Coinbase
      | otherwise =
          Q.getTxRef at (txHash tx) >>= \case
            Just _ -> return (Left InBlock)
            Nothing -> do
              found <- forM tx.inputs $ \i ->
                Q.getUnspent at i.outpoint <&> \case
                  Just u -> Right (Prev u.script u.value)
                  Nothing -> Left i.outpoint.hash
              return (Right (time, tx, found))
    -- the transaction to put, once the outputs that the view lacks are
    -- found in the transactions that make them
    ready parent (time, tx, found) =
      case [p | Left p <- resolved] of
        [] ->
          Right
            TxData
              { block = MemRef time,
                tx,
                prevs = IntMap.fromList [(n, prev) | (n, Right prev) <- zip [0 ..] resolved],
                deleted = False,
                rbf = False,
                timestamp = time,
                spenders = IntMap.empty
              }
        missing -> Left (Orphaned (nub missing))
      where
        resolved = zipWith resolve tx.inputs found
        resolve i = \case
          Right prev -> Right prev
          Left p -> case parent p of
            Just ptx
              | fromIntegral i.outpoint.index < length ptx.outputs ->
                  let o = ptx.outputs !! fromIntegral i.outpoint.index
                   in Right (Prev o.script o.value)
            _ -> Left p
    chunks [] = []
    chunks hs = let (a, b) = splitAt 1000 hs in a : chunks b

-- | The body of a transaction of the pool, if the pool has it: for the
-- filters of @\/events@.
--
-- It is read at the tip of the member's last turn, which saves a round
-- trip. That tip is behind Redis after every move, and at a
-- reorganisation the read throws v'TipMoved'. It is then read again at
-- the fleet tip that Redis has now, three times at most. A tip
-- that moved every time is 'Left': the caller says what not knowing
-- means to it. The threads that call this run as long as the store, and
-- one of them once let the exception out and stopped the store.
memberPoolBody :: Member -> TxHash -> IO (Either TipMoved (Maybe TxData))
memberPoolBody m h =
  readTVarIO m.tip >>= \case
    -- no fleet tip known yet: the store has no pool
    Nothing -> return (Right Nothing)
    Just tip -> go (3 :: Int) (encode tip)
  where
    go tries tip =
      try (body tip) >>= \case
        Right td -> return (Right td)
        Left TipMoved
          | tries > 0 ->
              memberTip m >>= \case
                -- no fleet tip any more: the store has no pool
                Nothing -> return (Right Nothing)
                Just now -> go (tries - 1) now
          | otherwise -> return (Left TipMoved)
    body tip = do
      pin <- newPin tip
      (redisPool m.db.net m.redis m.keys pin (return ())).bodies [h] <&> \case
        [(td, _)] -> td
        _ -> Nothing

-- | What a build that did not put its entry in the cache throws, with why:
-- the job of the indexer fails, and the requests that wait for it are told
-- so ('buildFor').
newtype NotBuilt = NotBuilt String
  deriving (Show)

instance Exception NotBuilt

-- | Wait until the store has a view of a block that a request found to be
-- the fleet tip, as it has once it imported the block: the keeper moved
-- the tip there before this store imported it. That happens at every
-- block to every store but the keeper: the keeper imports each block as
-- soon as its node has it, and moves the tip at its next turn, while the
-- others import the same block at their own pace. Whether the request may
-- be answered again: 'False' when the store is unwell by the rules of the
-- keeper's next block ('memberAilment'), in conflict with the keeper or
-- two blocks below it, so that the block may not come soon and the
-- request is better answered by another store.
--
-- It waits on events alone: the import, which takes the view; the
-- member's turn, which reads another tip from Redis; and the member's
-- vote. The request keeps its slot of the web server meanwhile, as a slow
-- request does, and the requests after it wait for the same block, or in
-- the line of the web server, by its usual rules. The wait is that of the
-- store's own import of one block (about 150 ms for a block of 3,500
-- transactions in the benchmark of @docs\/block-import.md@, with its files
-- in memory; not measured on a disk), or as long as its node
-- takes to hear the block: a store one block below the keeper's next
-- block is well ('Haskoin.Store.Fleet.close'), and one whose node does not
-- hear the block holds its requests until the next block makes it two
-- below, and unwell. The web server's admission stays open meanwhile:
-- closing it would buy only that the requests in line did not count the
-- wait against their patience.
memberAwaitTip :: Member -> ByteString -> IO Bool
memberAwaitTip m tip = case decode tip of
  Left _ -> return False
  Right block -> bracket enter leave $ \seen ->
    atomically $
      memberAilment m >>= \case
        Just _ -> return False
        Nothing -> do
          has <- hasView m.views block
          now <- readTVar m.tip
          unless (has || now /= seen) retry
          return True
  where
    enter = atomically (modifyTVar' m.awaiting (+ 1) >> readTVar m.tip)
    leave _ = atomically (modifyTVar' m.awaiting (subtract 1))

-- | Whether a request waits for the store to import the block of the
-- fleet tip ('memberAwaitTip'): what a test reads to know that one does.
memberAwaiting :: Member -> STM Bool
memberAwaiting m = (> 0) <$> readTVar m.awaiting

-- | The fleet tip as Redis has it now, if there is one.
memberTip :: Member -> IO (Maybe ByteString)
memberTip m = fleetTip m.redis m.keys

-- | Run an action with the database as it was at a block that is taken to
-- be the fleet tip, and the pool as it is at that tip, or give 'Nothing' if
-- the store has no view of that block. The action must do all its reading
-- before it returns.
--
-- The block need not be the tip any more: it can be the one that the
-- member read at its last turn, which saves a request the round trip of
-- asking first. The first read of the pool or of the cache checks it, in
-- the step that pins the version of the pool, and throws v'TipMoved' if
-- the tip is another one. The action is also given a check to run when it
-- has what it needs: it asks Redis for the tip if no such read has, and
-- throws the same. Either check runs after the request began, so an
-- answer that passed one is at the state that the fleet had agreed on
-- then, or a later one: never at a state older than the one that Redis
-- held when the request began (@docs\/one-fleet.md@, "The fleet only moves
-- forward"). It costs a request that reads nothing else of Redis one read
-- of the tip. A tip that another request found in Redis a moment before
-- is not taken without asking: a request that began just after a move
-- could then be answered at the tip before it.
answeringAt :: Member -> ByteString -> (DatabaseReader -> PoolReads -> IO () -> IO a) -> IO (Maybe a)
answeringAt m tip action = answeringWith m tip (\_ r pool _ confirm -> action r pool confirm)

-- | 'answeringAt', for an action that reads Redis by other ways than the
-- pool too: it is also given the state that it answers from, which those
-- reads take ('Haskoin.Store.Fleet.XPub.cachedEntry'), and what to run
-- after each such read that found the tip where it should be.
answeringWith ::
  Member -> ByteString -> (Pin -> DatabaseReader -> PoolReads -> IO () -> IO () -> IO a) -> IO (Maybe a)
answeringWith m tip action = case decode tip of
  Left _ -> return Nothing
  Right block -> withViewAt m.views block $ \r -> do
    -- whether a read of Redis since the request began found the tip there
    checked <- newIORef False
    let confirm =
          readIORef checked >>= \case
            True -> return ()
            False -> do
              now <- memberTip m
              if now == Just tip then writeIORef checked True else throwIO TipMoved
        found = writeIORef checked True
    pin <- newPin tip
    action pin r (redisPool m.db.net m.redis m.keys pin found) found confirm

-------------------------------------------------------------------------------
-- The cache of extended public keys
-------------------------------------------------------------------------------

-- | The reads about xpubs for one request, at the state that it answers
-- from, with its view and the pool. Every read is answered at once, by
-- this store: none waits for another store or for a job.
--
-- * __The balances of a key__ are its chain layer with the pool on top
--   ('xpubBalances'), read once in a request and kept for its other reads.
-- * __Its transactions and unspent outputs__ are read from the view of the
--   database with the pool on top, at the used addresses of the balances.
-- * __Its count of transactions__ is the sum of those of its addresses,
--   which their balances hold. A transaction that touches several
--   addresses of the key counts once for each: the store does not walk the
--   history of a key to count it.
fleetSession :: Member -> Pin -> DatabaseReader -> PoolReads -> IO () -> IO Session
fleetSession m pin r pool _ = do
  seen <- newIORef HashMap.empty
  let plain = pooledRead r pool
      balancesOf x =
        HashMap.lookup x <$> readIORef seen >>= \case
          Just bs -> return bs
          Nothing -> do
            bs <- xpubBalances m pin r pool x
            modifyIORef' seen (HashMap.insert x bs)
            return bs
  return
    Session
      { reads =
          XPubReads
            { balances = fmap Just . balancesOf,
              had = fmap (Just . any (\b -> b.balance.txs > 0)) . balancesOf,
              transactions = \x limits -> balancesOf x >>= \bs -> Just <$> plain.xPubTxs x bs limits,
              unspents = \x limits -> balancesOf x >>= \bs -> Just <$> plain.xPubUnspents x bs limits,
              count = fmap (Just . fromIntegral . sum . map (.balance.txs)) . balancesOf,
              bodies = return . map (const Nothing),
              wallet = return
            },
        settle = return ()
      }

-- | The balances of the addresses of an xpub at the state that a request
-- answers from: its chain layer ("Haskoin.Store.XPub.Layer") with the
-- pool on top.
--
-- The layer comes from the cache if it has that of this block and these
-- gaps. If not, this store makes it, from the addresses of the entry that
-- is there (one of another block), or deriving them, and offers it to the
-- cache. A key whose layer cannot be an entry ('layerOf') is scanned in
-- the database with the pool, and not cached.
xpubBalances :: Member -> Pin -> DatabaseReader -> PoolReads -> XPubSpec -> IO [XPubBal]
xpubBalances m pin r pool x = do
  entry <- layerGet m.redis m.keys.prefix name
  case entry >>= either (const Nothing) Just . decodeLayer of
    Just l
      | l.block == pin.tip,
        l.initGap == r.initGap,
        l.gap == r.maxGap -> do
          tally m (.hits) 1
          over l
    other -> do
      tally m (.misses) 1
      (ext, chg) <- case other of
        Just l -> return (after 0 l.external, after 1 l.change)
        Nothing -> do
          Derived ext chg <- derivedAddrs r x
          return (ext, chg)
      chain <- scanXPubBals (Q.getBalances r) r.initGap r.maxGap ext chg
      case layerOf pin.tip r.initGap r.maxGap chain of
        Just l -> do
          void (layerPut m.redis m.keys.prefix m.config.cacheMax name l)
          over l
        Nothing -> scanXPubBals plain.getBalances r.initGap r.maxGap ext chg
  where
    name = layerId x
    plain = pooledRead r pool
    over l = layered pool.summaries plain.getBalances l (from 0 l.external) (from 1 l.change)
    -- the addresses of a chain: those that an entry has, which need no
    -- deriving, and the rest
    after c known = zip [0 ..] (map (.address) known) <> from c known
    from :: Word32 -> [Balance] -> [(Word32, Address)]
    from c known =
      maybe [] (\k -> deriveAddresses (deriveFunction r.net x.deriv) k (fromIntegral (length known))) $
        childKey x.key c

-- | The time in milliseconds, by which a build is timed.
milliseconds :: IO Word64
milliseconds = round . (* 1000) <$> getPOSIXTime

-- | Run the indexer of the fleet's cache of xpubs, and hear the builds that
-- Redis announces, and the ends of moves (@Cleared@ of
-- "Haskoin.Store.Fleet.Redis"), for as long as the store runs. The indexer is apart from
-- the turns of the member because an entry of a wallet with a long history
-- takes seconds to read, and a member that does not report for that long
-- loses its lease.
memberCacheLoop :: Member -> IO a
memberCacheLoop m = withAsync hear $ \a -> do
  link a
  emptied <- cacheSized m.redis m.keys
  when emptied . m.config.note LevelInfo $
    "The cache of xpubs was built by an older version, whose entries have no size: it starts again"
  runIndexer m.indexer
  loopForever (return ())
  where
    -- The subscription waits without end between announcements, and ends
    -- with its connection, as the read of the events does
    -- ('fleetEventsAfter' says how a Redis that is gone ends it). Its end
    -- ends the store: Redis is a hard dependency, and is not waited for.
    hear = do
      ctl <-
        R.newPubSubController
          [ (m.config.prefix <> "fleet:built", heard),
            (clearedChannel m.keys, \_ -> atomically (heardCleared m.cleared))
          ]
          []
      R.pubSubForever m.redis ctl (return ())
      fail "The subscription to the announcements of Redis ended"
    -- only a key that a request waits for is counted
    heard i = atomically (modifyTVar' m.built (HashMap.adjust (\(n, w) -> (n + 1, w)) i))

-- | Wait at most so many microseconds for Redis to announce a build of the
-- entry of a key; whether it did. The request counts itself among those
-- that wait for the key while it waits, and the last to go takes the key
-- out of the map ('built'), so that the map never grows past the requests
-- that wait.
awaitBuilt :: Member -> XPubSpec -> Int -> IO Bool
awaitBuilt m x us = bracket enter leave $ \n0 -> do
  timer <- registerDelay (max 1 us)
  atomically $
    (count >>= check . (> n0) >> return True)
      `orElse` (readTVar timer >>= check >> return False)
  where
    k = xpubId x
    count = maybe 0 fst . HashMap.lookup k <$> readTVar m.built
    enter = atomically $ do
      n0 <- count
      modifyTVar' m.built (HashMap.insertWith (\_ (n, w) -> (n, w + 1)) k (n0, 1))
      return n0
    leave _ =
      atomically . modifyTVar' m.built $
        HashMap.update (\(n, w) -> if w <= 1 then Nothing else Just (n, w - 1)) k

-- | Why this store does not serve an xpub whose wallet would take more
-- than its whole cache, in words for the client: the same whether a build
-- found it or the record of an earlier refusal ('fleetSession').
unservedWhy :: Member -> Text
unservedWhy m =
  T.unwords
    [ "This server does not serve this xpub: its wallet would take more than the",
      shown (m.config.cacheBytes `div` 1048576),
      "MB that the cache of xpubs of this server may hold (--redis-max-xpub-mb).",
      "Asking again will not change that."
    ]

-- | Build the entry of a key at the fleet tip, the job of the indexer, and
-- announce it; then evict past the size of the cache. It passes on to the
-- build the callback that tells the indexer how large the job is
-- ('cacheBuild').
--
-- A build waits while a move of the tip is under way (v'Busy'), and is
-- then made at the new tip, which it reads from Redis: the member's own
-- may be a turn old. It waits for the end of the move to be announced
-- ('Haskoin.Store.Fleet.Redis.awaitCleared'), for five seconds in all at
-- most ('busyWait'), and tries once more at the end of them; the count of
-- announcements is read before each try, so one that comes between the
-- try and the wait ends the wait at once.
buildFor :: Member -> (Int -> IO ()) -> XPubSpec -> IO ()
buildFor m tell spec = do
  now <- milliseconds
  deadline <- (+ busyWait) <$> microseconds
  building deadline >>= \case
    Nothing -> return ()
    Just built -> do
      let name = decodeUtf8 (xpubId spec)
          -- announced only once it is in the cache: a request woken by the
          -- announcement reads the entry, and one woken for a build that was
          -- abandoned found nothing and answered 503
          announce = void (R.runRedis m.redis (R.publish (m.config.prefix <> "fleet:built") (xpubId spec)))
      took <- subtract now <$> milliseconds
      case built of
        Just (Built n) -> do
          announce
          when (n > 0) $ do
            tally m (.builds) 1
            forM_ m.metrics (\x -> addTiming x.buildTime (fromIntegral took))
            m.config.note LevelDebug $
              "Cached xpub " <> name <> ": " <> shown n <> " addresses added in " <> shown took <> " ms"
            gone <- cacheEvict m.redis m.keys m.config.cacheMax m.config.cacheBytes
            when (gone > 0) $ tally m (.evictions) gone
        -- not built: the job fails, and the requests that wait for it are
        -- told so, where they were told that it was done
        Just Abandoned -> tally m (.abandoned) 1 >> throwIO (NotBuilt "abandoned at a move of the tip")
        -- no eviction could make room for it, now or later: its requests
        -- are told that this server does not serve it, and why
        Just (TooLarge bytes) -> do
          m.config.note LevelWarn . T.unwords $
            [ "The xpub",
              name,
              "is not cached: its entry would take more than the whole cache may (--redis-max-xpub-mb),",
              "and what it lacked alone about",
              shown (bytes `div` 1048576),
              "MB"
            ]
          throwIO (Unservable (unservedWhy m))
        Just other -> throwIO (NotBuilt (show other))
        Nothing -> return ()
  where
    building deadline = go deadline (3 :: Int)
    -- a build abandoned at a move of the tip is tried three times more
    go deadline abandons = do
      heard <- clearedCount m.cleared
      memberTip m >>= \case
        Nothing -> return Nothing
        Just tip -> do
          built <-
            handle (\TipMoved -> return (Just Abandoned)) $
              answeringAt m tip (\r pool _ -> cacheBuild m.redis m.keys m.config.cacheBytes tip r pool tell spec)
          left <- subtract <$> microseconds <*> pure deadline
          case built of
            Just Busy | left > 0 -> awaitCleared m.cleared heard left >> go deadline abandons
            Just Abandoned | abandons > 0 -> go deadline (abandons - 1)
            _ -> return (Just built)

-- | Microseconds that a build waits in all while a move of the tip holds it
-- back ('buildFor'): five seconds, as long as it tried for before an
-- announcement woke it.
busyWait :: Int
busyWait = 5000000

-- | Microseconds of the monotonic clock.
microseconds :: IO Int
microseconds = (`div` 1000) . fromIntegral <$> getMonotonicTimeNSec

-- | Count and say that this store emptied the cache, at a block and for a
-- reason. It is information and not a warning: nothing is wrong with what
-- the fleet answers, and entries are built again on demand. It happens
-- only when the pool starts again: the way is too long, abandons blocks,
-- or is not known to a store alone.
wasEmptied :: Member -> ByteString -> Text -> IO ()
wasEmptied m block why = do
  tally m (.emptied) 1
  m.config.note LevelInfo ("Emptied the xpub cache at block " <> blockName block <> ": " <> why)

-- | A block as a log names it.
blockName :: ByteString -> Text
blockName bytes = either (const "?") blockHashToHex (decode bytes :: Either String BlockHash)

shown :: (Show a) => a -> Text
shown = T.pack . show

-- | Tell StatsD how large the cache of extended public keys is, at every
-- turn: it is one small read, and the numbers are the fleet's, the same
-- from every store. The cache cannot lag behind the tip: it moves with it
-- ('moveTip').
cacheGauges :: Member -> IO ()
cacheGauges m =
  forM_ m.metrics $ \x -> do
    (entries, held) <- cacheSize m.redis m.keys
    setGauge x.xpubs entries
    setGauge x.addresses held

-- | Tell StatsD what the indexer of xpubs of this store holds, at every
-- turn: the jobs queued and running, the requests that wait and the median
-- time of a job, as gauges; and, as counters, what it refused and the jobs
-- that threw since the last report, which the member keeps. These are
-- this store's own, not the fleet's. It reads memory only, and sets no
-- timer: the turn is the member's already.
indexerGauges :: Member -> IO ()
indexerGauges m =
  forM_ m.indexMetrics $ \x -> do
    st <- indexerStats m.indexer
    setGauge x.queued st.queued
    setGauge x.running st.running
    setGauge x.waiting st.waiting
    setGauge x.median (st.median `div` 1000)
    before <- readIORef m.indexReported
    writeIORef m.indexReported st.counts
    forM_ x.tallies $ \(count, c) ->
      let more = count st.counts - count before
       in when (more > 0) (incrementCounter c more)

-- | Transactions of the pool at the version of a pin, each as the pool
-- keeps it, or 'Nothing' if the pool does not have it there, without
-- what spends their outputs: what a put needs of the parents that it
-- spends from, and a reading of the mirror of what each spends from. The
-- @bodies@ of 'redisPool' read the spenders too, which cost a put that
-- names a parent of four hundred outputs, all spent in the pool, four
-- hundred reads in Redis: a refill of a mempool so shaped slowed from
-- ten thousand transactions in 1.5 seconds to ten thousand in 8.
poolRecords :: Network -> R.Connection -> FleetKeys -> Pin -> [TxHash] -> IO [Maybe TxData]
poolRecords _ _ _ _ [] = return []
poolRecords net conn keys pin hs =
  map (txRecord net) <$> poolRead conn keys 32 pin "records" [B.concat (map encode hs)]

-- | Of these transactions, whether the pool has each at the version of a
-- pin.
poolLiving :: R.Connection -> FleetKeys -> Pin -> [TxHash] -> IO [Bool]
poolLiving _ _ _ [] = return []
poolLiving conn keys pin hs =
  map (not . B.null) <$> poolRead conn keys 32 pin "living" [B.concat (map encode hs)]

-- | The most bytes of parents that a member keeps for its puts (@parents@
-- of t'Member'): sixteen megabytes, as the transactions are written.
parentRoom :: Int
parentRoom = 16 * 1024 * 1024

-- | A record of the pool as a store reads it, or 'Nothing' for none.
--
-- Whether a transaction of the pool can be replaced by fee is a fact of
-- its network: every one can on Bitcoin, whose nodes take a replacement
-- of any unconfirmed transaction since Bitcoin Core 28, whatever the
-- transaction says of itself, and none can on Bitcoin Cash, which has no
-- such rule. The pool worked it out once, from what each transaction
-- signalled and what it spent from (BIP 125), and kept that right as
-- parents were confirmed and came back.
txRecord :: Network -> ByteString -> Maybe TxData
txRecord net bytes
  | B.null bytes = Nothing
  | otherwise = case L.readRecord "" bytes >>= decode . (.body) of
      Right td -> Just (td :: TxData) {rbf = net.chain == Bitcoin}
      Left e -> error ("A record of the pool that does not read: " <> e)

-- | The shared pool of a fleet at the version of the state of a request
-- (@Pin@ of "Haskoin.Store.Fleet.Redis"), for the queries of
-- "Haskoin.Store.Database.Query.Pooled".
-- Every read throws v'TipMoved' if that state cannot be read any more,
-- and runs an action if it can, by which a caller knows that the tip was
-- checked.
--
-- Redis gives the postings of an address or a category, which say what
-- each transaction does there ("Haskoin.Store.Fleet.Pool.Layout"), and
-- the sums are made here from them: the pool keeps no sum, so a put or a
-- withdrawal writes nothing for the addresses that it touches but their
-- postings, and every read at one version agrees with every other.
redisPool :: Network -> R.Connection -> FleetKeys -> Pin -> IO () -> PoolReads
redisPool net conn keys pin checked =
  PoolReads
    { summaries = \as -> folds "a" "s" L.summarise (map encode as),
      addressTxs = \a start n -> map listed <$> range "a" (encode a) (stamped start) n,
      addressOuts = \a start n ->
        outs "a" (encode a) start n L.paidOutputs (\_ -> Just a),
      spentOutputs = \_ ps -> map isJust <$> spenders ps,
      bodies = \hs -> case hs of
        [] -> return []
        _ -> transactions <$> ask "bodies" [B.concat (map encode hs)],
      spenders = spenders,
      page = \offset limit -> do
        rows <- ask "page" [num offset, num limit]
        return [(number time, h) | [member, time] <- groups 2 rows, Right h <- [decode member]],
      startingWith = \start -> rights . map decode <$> ask "ids" [B.drop 1 (encode (TxKeyS start))],
      addressTokens = \a -> do
        totals <- concat <$> folds "a" "t" (L.tokenTotals (Just . (.category))) [encode a]
        return [(c, t) | (m, t) <- totals, Right c <- [decode m]],
      categoryHolders = \c -> do
        totals <- concat <$> folds "c" "h" (L.tokenTotals (.address)) [encode c]
        return [(a, t) | (m, t) <- totals, Right a <- [decode m]],
      categorySummary = \c ->
        folds "c" "c" L.categoryTotals [encode c] >>= \case
          [s] -> return s
          _ -> throwIO (userError "Not one summary of a category"),
      categoryTxs = \c start n -> map listed <$> range "c" (encode c) (stamped start) n,
      categoryOuts = \c start n ->
        outs "c" (encode c) start n L.categoryOutputs (eitherToMaybe . scriptToAddressBS net)
    }
  where
    ask what args = poolRead conn keys 32 pin what args <* checked
    -- a fold of all the postings of each key, kept in Redis for a key
    -- that has many ("Haskoin.Store.Fleet.Pool.Layout")
    folds :: (Serialize r) => ByteString -> ByteString -> ([L.Posting] -> r) -> [ByteString] -> IO [r]
    folds kind fold f ks = poolFolds conn keys 32 pin L.memoAbove kind fold f ks <* checked
    posting kind m = either error id ((if kind == "a" then L.readAddressPosting else L.readCategoryPosting) 32 m)
    -- the postings of a key from a place, at most so many
    range kind key from n = map (posting kind) <$> ask "range" [kind, key, from, num n]
    listed p = (p.time, either error id (decode p.txid))
    stamped :: (Serialize k) => Maybe (UnixTime, k) -> ByteString
    stamped = maybe "" (\(time, k) -> stamp time (encode k))
    stamp time txid = runPut (putWord64be (complement time)) <> txid
    -- The outputs that the postings of a key make, from one of a time or
    -- from the newest, at most so many, each with whether the pool spends
    -- it at the version: postings are read until there are as many, and
    -- the spenders of those outputs are read apart, for the posting that
    -- spends one may be far from the one that makes it.
    outs kind key start n made addressOf = do
      found <- take n <$> gather (stamped ((\(t, o) -> (t, o.hash)) <$> start)) []
      spent <- spenders [o | (o, _, _, _) <- found]
      return
        [ (Unspent {block = MemRef time, outpoint = o, value = v, script = s, address = addressOf s}, isJust by)
        | ((o, time, v, s), by) <- zip found spent
        ]
      where
        gather from acc = do
          ps <- range kind key from n
          let these =
                [ (o, time, v, s)
                | (time, ob, v, s, _) <- made ps,
                  Right o <- [decode ob],
                  maybe True (\(t, p) -> (complement time, o.hash, o.index) >= (complement t, p.hash, p.index)) start
                ]
              acc' = acc <> these
          case reverse ps of
            final : _ | length ps == n, length acc' < n -> gather (stamp final.time final.txid <> "\xff") acc'
            _ -> return acc'
    spenders ps = case ps of
      [] -> return []
      _ -> do
        rows <- ask "spenders" [B.concat (map encode ps)]
        return [spender t i | [t, i] <- groups 2 rows]
    num :: (Show a) => a -> ByteString
    num = C.pack . show
    -- a number of an answer of the script, which never gives another
    number :: (Num a) => ByteString -> a
    number b = case C.readInteger b of
      Just (x, "") -> fromInteger x
      _ -> error ("Not a number in an answer of a read of the pool: " <> show b)
    groups n rows
      | null rows = []
      | otherwise = take n rows : groups n (drop n rows)
    -- for each transaction: its body, how many of its outputs the pool
    -- spends, and those with what spends them
    transactions (bytes : count : rest) =
      let (spent, more) = splitAt (3 * number count) rest
          inputs =
            IntMap.fromList
              [ (fromIntegral p.index, s)
              | [o, t, i] <- groups 3 spent,
                Right p <- [outpoint o],
                Just s <- [spender t i]
              ]
       in (txRecord net bytes, inputs) : transactions more
    transactions _ = []
    outpoint :: ByteString -> Either String OutPoint
    outpoint = decode
    spender t i
      | B.null t = Nothing
      | otherwise = either (const Nothing) (\h -> Just Spender {txid = h, index = number i}) (decode t)
