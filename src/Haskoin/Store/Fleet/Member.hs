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
-- "Haskoin.Store.Fleet" and "Haskoin.Store.Fleet.Pool", Redis carries them
-- out through "Haskoin.Store.Fleet.Redis", and the reasons are in
-- @docs\/one-fleet.md@ and @docs\/fleet-mempool.md@.
--
-- = What a member does
--
-- * __It keeps a view of its database at each recent block__ ('noteBest'),
--   taken by the block store right after it imports or reverts a block,
--   and lets go of those that the rules no longer ask for.
--
-- * __It reports those blocks under a lease, and moves the fleet tip__
--   ('memberTick') to the newest block that every live store reported,
--   telling the pool what the blocks in between did ('changeBetween'):
--   which transactions they confirmed and which outputs they spent, and
--   across a reorganisation which transactions come back. Across more
--   blocks than a store goes through ('farthest'), it moves the tip and
--   starts the pool again ('wayBetween'), which every store then fills
--   again (@noteRestarts@).
--
-- * __It offers a transaction to the shared pool__ ('memberOffer') when
--   the path into the pool says ("Haskoin.Store.Ingest.Run"), with whether
--   its inputs are unspent in the store's view at the fleet tip, so that
--   the pool only takes what is valid there. What the pool decided on is
--   settled for the fleet, in Redis, and no store fetches it when a peer
--   names it ('memberSettled').
--
-- * __It answers from the view at the fleet tip with the pool on top__
--   ('answering', 'redisPool'), or says that it is behind when it has no
--   view of the tip.
--
-- * __It keeps the fleet's cache of extended public keys__
--   ("Haskoin.Store.Fleet.XPub"): it answers the queries about a key from
--   it when the cache has the key ('answeringCached'), builds the entries
--   that requests missed ('memberCacheLoop'), with the lookahead of each
--   ('Haskoin.Store.Fleet.XPub.lookahead'), and brings the cache to the new
--   block in the same commit as the pool when it moves the tip
--   ('moveTip'), a reorganisation undone address by address.
--
-- = Why the member does not withdraw transactions
--
-- A transaction leaves the pool when it is replaced, when a block confirms
-- a conflicting one, and when it is too old. The first comes with the offer
-- of the replacement, which names what it replaces. The second comes when
-- the tip moves to that block. The third is done on the pool itself, by its
-- own times ('expirePool'), so that the stores do not have to agree on when
-- each of them first saw a transaction. A store that simply does not have a
-- transaction says nothing about it: another store has it.
module Haskoin.Store.Fleet.Member
  ( -- * A member
    Member (..),
    MemberConfig (..),
    newMember,
    noteBest,
    setHealthy,
    memberTick,
    memberLoop,
    memberKeeperLoop,
    memberSubmit,
    memberProofIds,
    memberProof,
    memberAlive,
    memberEvents,
    noteEpoch,

    -- * Answering
    Standing (..),
    answering,
    memberTip,
    answeringAt,
    answeringCached,
    TipMoved (..),
    redisPool,

    -- * The cache of extended public keys
    CacheMetrics (..),
    memberCacheLoop,
    fleetSession,
    cacheGauges,

    -- * The parts of a tick
    report,
    moveTip,
    clearLeaving,
    Between (..),
    blocksBetween,
    wayBetween,
    Way (..),
    farthest,
    changeBetween,
    memberSettled,
    memberOffer,
    memberOfferTimed,
    memberOfferJudged,
    deferPremature,
    memberOfferFromNode,
    memberOfferMirrored,
    OfferCost (..),
    memberPoolBody,
    memberNewest,
    expirePool,
    poolTx,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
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
import Control.Exception (Exception, evaluate, handle, throwIO, try)
import Control.Monad (filterM, forM, forM_, join, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Either (lefts, rights)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, mapMaybe)
import Data.Serialize (Serialize, decode, encode, get, getWord32be, putWord32be, runGet, runPut)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( BlockHash,
    BlockHeader (..),
    BlockNode (..),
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
    txHashToHex,
  )
import Haskoin.Store.Log (LogLevel (..))
import Haskoin.Store.Common (Limits (..), Replaced (..), StoreRead (..), loopForever)
import Haskoin.Store.Data
  ( BlockData (..),
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    UnixTime,
    Unspent (..),
    XPubSpec,
    scriptTokens,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (From, PoolReads (..), pageStart)
import Haskoin.Store.Database.Query.Settled (layeredRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), txCF, withSnapshotReader)
import Haskoin.Store.Database.Types (CategorySummary (..), MemSummary (..), PoolTokens (..), TxKey (..))
import Haskoin.Store.Database.Views (Views, heldViews, keepViews, newViews, takeView, withViewAt)
import Haskoin.Store.Exception (bracket, handleAny, tryAny)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Redis
import Haskoin.Store.Fleet.Records (CorruptRecord)
import Haskoin.Store.Fleet.Keeper
  ( Judged (..),
    KeeperEnv (..),
    KeeperH,
    Path (..),
    ProofEntry (..),
    Unjudged (..),
    drainInbox,
    forward,
    isKeeper,
    judgedOf,
    keeperOffer,
    keeperSubmit,
    keeperTurn,
    newKeeperH,
    readProof,
    readProofIds,
  )
import Haskoin.Store.Fleet.XPub
import Haskoin.Store.Keeper (Origin (..), defaultKeeperConfig)
import Haskoin.Store.Keeper qualified as K
import Haskoin.Store.Ingest qualified as I
import Haskoin.Store.Outage (Outage, attempt, attempting, newOutage)
import Haskoin.Store.XPub (EntryMoved (..), XPubReads (..))
import Haskoin.Store.XPub.Indexer
  ( Indexer,
    Runner (..),
    Settings (..),
    newIndexer,
    plainRunner,
    prefetch,
    requestWithin,
    runIndexer,
  )
import Haskoin.Store.XPub.Lock (Lock (..), defaultLockConfig, redisLock)
import Haskoin.Store.XPub.Service (Backend (..), Session (..), XPubs (..))
import Haskoin.Store.Validate
  ( TxClass (..),
    TxRefusal (..),
    TxVerdict (..),
    Validation (..),
    ChainFacts (..),
    checkTransaction,
    prematureRefusal,
    notOfTheNetwork,
    storeCoin,
  )
import Haskoin.Transaction.Judge (judgeRelayed)
import Haskoin.Validation (Utxo (..), lockTimeHeights)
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
import System.Timeout (timeout)

-- | How a store takes part in a fleet.
data MemberConfig = MemberConfig
  { -- | what every key of the fleet in Redis starts with
    prefix :: !ByteString,
    -- | the name of this store, which no other store of the fleet has
    name :: !ByteString,
    -- | how long a report counts for, in milliseconds. A store that stops
    -- reporting holds the tip back for this long at most.
    lease :: !Word64,
    -- | how many recent blocks to keep views of and report. With more, the
    -- stores find a block in common sooner when they import several at
    -- once; each view keeps the files that it reads from being deleted.
    depth :: !Int,
    -- | seconds after which a transaction leaves the pool unconfirmed, or 0
    -- for never
    expiry :: !Word64,
    -- | the most memory of the mempool of the keeper, in megabytes, or 0
    -- for the default of the node ("Haskoin.Store.Keeper")
    maxMempool :: !Int,
    -- | how many extended public keys the fleet's cache of them may hold
    -- ("Haskoin.Store.Fleet.XPub"), evicted by GreedyDual: at least 1, as
    -- the cache cannot be turned off
    cacheMax :: !Int,
    -- | the settings of the indexer of xpubs: its threads, and how long a
    -- request waits for an xpub ("Haskoin.Store.XPub.Indexer")
    indexer :: !Settings,
    -- | StatsD client, to report what the cache of extended public keys
    -- does, as t'CacheMetrics' lists
    stats :: !(Maybe Stats),
    -- | where to say what a log should have: that the cache was emptied
    -- and why, as information, and each entry built and each move of the
    -- cache, for debugging
    note :: !(LogLevel -> Text -> IO ()),
    -- | the validation of the store ("Haskoin.Store.Validate"): every
    -- transaction that is offered to the pool is judged by it first
    -- ('memberOfferJudged'). 'Nothing', in tests of the pool alone, offers
    -- as the store did before it validated.
    validation :: !(Maybe Validation)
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
    -- | the blocks of the last report that was taken
    reported :: !(TVar [BlockHash]),
    -- | the fleet tip, read after that report
    tip :: !(TVar (Maybe BlockHash)),
    -- | whether the store's own health checks pass. While they do not, the
    -- member does nothing, so that its lease runs out and a store that is
    -- stuck does not hold the fleet back.
    healthy :: !(TVar Bool),
    -- | whether the store was found unwell since the member's last whole
    -- turn, which it then takes as soon as the store is well ('setHealthy')
    owed :: !(TVar Bool),
    -- | whether the store has a new best block since the last whole turn
    -- ('noteBest')
    newBest :: !(TVar Bool),
    -- | how many turns the member took ('memberLoop'), whether they
    -- worked or not: the keeper of a store that follows a node renews its
    -- lease at each ("Haskoin.Store.Mirror.Run"), on the clock that the
    -- reports of the fleet already have
    turns :: !(TVar Word64),
    -- | the indexer that builds the entries of the xpubs that requests
    -- miss, one store of the fleet for each, holding its dibs in Redis
    indexer :: !(Indexer XPubSpec ()),
    lock :: !(Lock XPubSpec),
    -- | for each xpub that requests wait for, how many builds Redis
    -- announced while they waited and how many wait (@awaitBuilt@). A key
    -- is there only while a request waits for it, so the map holds no more
    -- keys than there are waiting requests
    built :: !(TVar (HashMap ByteString (Int, Int))),
    -- | the door to the cache, for the web server
    door :: !XPubs,
    -- | the metrics of the cache, if the configuration has a StatsD client
    metrics :: !(Maybe CacheMetrics),
    -- | whether the last thing that the member tried with Redis failed,
    -- so that an outage is logged once, by whichever loop meets it
    outage :: !Outage,
    -- | the epoch of Redis at the last turn ('noteEpoch')
    epoch :: !(TVar (Maybe ByteString)),
    -- | the count of restarts of the pool at the last turn (@noteRestarts@)
    restarts :: !(TVar (Maybe Integer)),
    -- | how many times this store found the pool emptied, because Redis
    -- lost its data or the pool started again: the web server fills the
    -- pool again each time ("Haskoin.Store.Web")
    refills :: !(TVar Int),
    -- | how many moves of the tip in a row this store tried and did not
    -- make: what it warns of ('moveTip')
    refused :: !(TVar Int),
    -- | the last tip that Redis was seen to have, and when, by the clock of
    -- 'getMonotonicTimeNSec': a request that read nothing of the pool
    -- takes it for the tip for @seenFor@, instead of asking Redis
    -- (@answeringWith@)
    seen :: !(IORef (ByteString, Word64)),
    -- | the keeping of the pool, for a store that validates: the mempool
    -- of the node, held while this store keeps the pool of the fleet
    -- ("Haskoin.Store.Fleet.Keeper")
    keeper :: !(Maybe KeeperH)
  }

-- | For how long, in nanoseconds, a tip that Redis was seen to have is
-- taken to be the tip still, by a request that reads nothing of the pool.
-- Asking Redis is a round trip for every such request, and a request a
-- few milliseconds earlier would have had that tip anyway. It never mixes
-- tips: a read of the pool checks the tip in Redis in the same step.
seenFor :: Word64
seenFor = 5000000

-- | A member with no views yet, on a connection to the Redis of the fleet.
newMember :: MemberConfig -> R.Connection -> DatabaseReader -> IO Member
newMember config redis db = do
  views <- newViews db
  recent <- newTVarIO []
  reported <- newTVarIO []
  tip <- newTVarIO Nothing
  healthy <- newTVarIO True
  owed <- newTVarIO False
  newBest <- newTVarIO False
  turns <- newTVarIO 0
  metrics <- mapM newCacheMetrics config.stats
  outage <- newOutage
  built <- newTVarIO HashMap.empty
  epoch <- newTVarIO Nothing
  restarts <- newTVarIO Nothing
  refills <- newTVarIO 0
  refused <- newTVarIO 0
  seen <- newIORef ("", 0)
  keeper <- forM config.validation $ \v ->
    newKeeperH
      KeeperEnv
        { net = db.net,
          redis,
          keys = fleetKeys config.prefix 32,
          name = config.name,
          lease = config.lease,
          config =
            defaultKeeperConfig
              { K.expiry = if config.expiry > 0 then Just (fromIntegral config.expiry) else Nothing,
                K.maxBytes = if config.maxMempool > 0 then Just (fromIntegral config.maxMempool * 1000000) else Nothing
              },
          db,
          views,
          validation = v,
          poolAt = \t -> redisPool db.net redis (fleetKeys config.prefix 32) t (return ()),
          poolTxOf = poolTx db.net,
          note = config.note
        }
  lock <- redisLock (defaultLockConfig (config.prefix <> "fleet:") config.name) redis xpubId
  fixIO $ \m -> do
    let runner = (plainRunner (\_ x () -> buildFor m x)) {ready = isJust <$> readTVarIO m.tip}
    indexer <- newIndexer config.indexer lock runner
    let door =
          XPubs
            { backend =
                Backend
                  { ask = \x w -> requestWithin indexer w x (),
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
noteBest :: Member -> BlockHash -> IO ()
noteBest m block = do
  atomically . modifyTVar' m.recent $ \blocks -> take m.config.depth (block : filter (/= block) blocks)
  takeView m.views block
  prune m
  -- last, so that the turn that this wakes finds the view
  atomically (writeTVar m.newBest True)

-- | Say whether the store's own health checks pass. A store found unwell
-- owes a whole turn, which its member takes as soon as it is well again
-- ('Haskoin.Store.Fleet.turn'), instead of waiting up to two seconds for
-- its timer.
setHealthy :: Member -> Bool -> STM ()
setHealthy m well = do
  writeTVar m.healthy well
  unless well (writeTVar m.owed True)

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

-- | Whether Redis answers a ping within two seconds.
memberAlive :: Member -> IO Bool
memberAlive m =
  handleAny (\_ -> return False) $
    timeout 2000000 (R.runRedis m.redis R.ping) <&> \case
      Just (Right _) -> True
      _ -> False

-- | One round of what a member does: report, move the tip if the stores
-- agree on another block, and let go of old views. Call it every second
-- or two, and when the best block changes. A store whose own health checks fail must not
-- call it: its lease then runs out, and the fleet goes on without it.
memberTick :: Member -> IO ()
memberTick m = do
  noteEpoch m
  noteRestarts m
  -- only a store whose report was taken, which is live, moves the tip: one
  -- whose report was refused has no view of the tip, and moving from a tip
  -- that it does not know would empty the pool that another store knows
  taken <- report m
  -- what a move left in the pool for after it, if its store stopped
  -- before taking it out: nothing enters the pool until it is out
  when taken (clearLeaving m)
  moved <- if taken then moveTip m else return False
  -- the tip is at the block: what the block took out of the pool was
  -- only marked, and leaves now
  when moved (clearLeaving m)
  -- the tip is read after the report, as the rule of 'F.keep' asks
  tip <- fmap decoded <$> fleetTip m.redis m.keys
  -- A move that started the pool again ('fleetRestart'), this store's or
  -- another's, moved the tip and the count of restarts at once. The count
  -- is read after the tip, and counted as a refill before the tip is
  -- noted: the path into the pool reads the tip and then the count, and
  -- so never sees the store at a tip without the emptying that took it
  -- there. Counted at the next turn, as it was, the store said for that
  -- turn that its mempool was in sync, and then that it was syncing
  -- ("Haskoin.Store.Ingest").
  noteRestarts m
  atomically (writeTVar m.tip (fromMaybe Nothing tip))
  prune m
  cacheGauges m
  -- with a keeper, the mempool of the node expires what is too old
  unless (moved || isJust m.keeper) (expirePool m)
  where
    decoded = either (const Nothing) Just . decode

-- | The turns of the keeping of the pool, for as long as the store runs,
-- if the store validates: every second, take or renew the keeping, and
-- while this store keeps the pool, follow the fleet tip and write to the
-- pool in Redis what it is owed ("Haskoin.Store.Fleet.Keeper"). A thread
-- of its own: the first turn of a store that takes the keeping judges
-- the whole pool again, which must not hold up its reports.
--
-- Between turns, the keeper judges what the other stores of the fleet
-- send to its inbox ('Haskoin.Store.Fleet.Keeper.drainInbox').
memberKeeperLoop :: Member -> IO a
memberKeeperLoop m = case m.keeper of
  Nothing -> loopForever (threadDelay 60000000)
  Just h -> go h 0
  where
    go h before = do
      now <- getMonotonicTimeNSec
      when (now - before >= 1000000000) $ do
        well <- readTVarIO m.healthy
        tip <- readTVarIO m.tip
        -- a record of the mempool that cannot be read stops the store
        -- ("Haskoin.Store.Fleet.Records"): it is no outage to go on without
        when well $
          attempting m.outage m.config.note "keep the pool" (try (keeperTurn h (wayFor m) tip)) >>= \case
            Just (Left (e :: CorruptRecord)) -> throwIO e
            _ -> return ()
      keeping <- isKeeper h
      if keeping
        then do
          tip <- readTVarIO m.tip
          void (attempt m.outage m.config.note "judge for the fleet" (drainInbox h (wayFor m) tip))
        else threadDelay 1000000
      go h (if now - before >= 1000000000 then now else before)

-- | The ids of the double-spend proofs of the pool of the fleet, in
-- hexadecimal, as the keeper wrote them to Redis (@getdsprooflist@ of
-- Bitcoin Cash Node). Empty on Bitcoin, which has none, and for a fleet
-- that does not validate, whose pool has no keeper.
memberProofIds :: Member -> IO [Text]
memberProofIds m = readProofIds m.redis m.keys

-- | A double-spend proof of the pool of the fleet, by its id or by the id
-- of the transaction that it is attached to (@getdsproof@ of Bitcoin Cash
-- Node).
memberProof :: Member -> Text -> IO (Maybe ProofEntry)
memberProof m = readProof m.redis m.keys

-- | Judge a transaction that a client of the web server submits with the
-- mempool of the fleet, as @sendrawtransaction@ of the node does, and put
-- it in the pool if the node would: here if this store keeps the pool,
-- through the inbox of the keeper if another store keeps it
-- ('Haskoin.Store.Fleet.Keeper.forward'). 'Nothing' for a store that does
-- not validate; why there is no verdict if no keeper gave one within some
-- seconds.
memberSubmit :: Member -> Tx -> IO (Maybe (Either Unjudged K.Verdict))
memberSubmit m tx = case m.keeper of
  Nothing -> return Nothing
  Just h -> Just <$> go h (10 :: Int)
  where
    go h tries =
      readTVarIO m.tip >>= \case
        Nothing -> return (Left NoAnswer)
        Just tip ->
          keeperSubmit h (wayFor m) tip tx >>= \case
            Just (Just v) -> return (Right v)
            Just Nothing
              | tries > 0 -> threadDelay 500000 >> go h (tries - 1)
              | otherwise -> return (Left NoAnswer)
            Nothing -> forward h FromClient tx

-- | The way between two tips for the keeper of the pool, from
-- 'wayBetween'.
wayFor :: Member -> BlockHash -> BlockHash -> IO Path
wayFor m from to =
  wayBetween m.views m.db (Just from) to <&> \case
    Way b -> Path (map (.tx) b.abandoned) (map (.tx) b.added)
    NoWay -> Lost
    TooFar -> Lost
    -- the view of the tip that the keeper was at is gone: the keeper
    -- never sees it again, and starts from the pool, which the move of
    -- the tip brought to the new tip
    Unreadable -> Lost
    Unsettled -> NotYet

-- | Find out whether Redis lost its data since this store's last turn.
-- Redis keeps an epoch, a random number that the first store to find it
-- missing sets. A store that finds it missing or changed forgets its view
-- of the fleet tip, so that it is
-- unhealthy until a tip is set again, which its next turn does, since
-- every live store reports. It counts the loss in 'refills': the path
-- into the pool then reads the mempools of its sources again, and the web
-- server that of the node over RPC if it has one.
-- Entries of the cache of extended public keys are built again on demand.
--
-- Without an epoch, a loss would show only in the count of restarts of
-- the pool going back, which says nothing when it was 0 before.
noteEpoch :: Member -> IO ()
noteEpoch m = do
  mine <- C.pack . show <$> (randomIO :: IO Word64)
  now <- redis' (R.setnx key mine >> R.get key)
  lost <- atomically $ do
    before <- readTVar m.epoch
    writeTVar m.epoch now
    let lost = isJust before && before /= now
    when lost $ do
      writeTVar m.tip Nothing
      -- the count of restarts went with the rest: not a second refill
      writeTVar m.restarts Nothing
      modifyTVar' m.refills (+ 1)
    return lost
  when lost . m.config.note LevelWarn $
    "Redis lost its data: the pool fills again from the peers, and xpub entries are built again on demand"
  where
    key = m.keys.prefix <> "fleet:epoch"
    redis' :: R.Redis (Either R.Reply a) -> IO a
    redis' f = R.runRedis m.redis f >>= either (fail . ("Redis error: " <>) . show) return

-- | Find out whether the pool was emptied since this store's last turn
-- ('fleetRestarts'), and if so count a refill, as 'noteEpoch' does for a
-- loss of Redis. The pool is empty then, so what the peers announce from
-- then on is fetched again; the refill brings back what they announced
-- before. The first turn only notes the count.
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
    "The pool started again: it fills again from the node and the peers"

-- | Take the member's turns ('memberTick'), for as long as the store runs,
-- when the rule of 'Haskoin.Store.Fleet.turn' says: every two seconds, at
-- each new best block and when the store is well again, only while the
-- store's health checks pass. A turn that fails, as when Redis is away, is
-- tried again at the next, and logged as an outage is ('attempt').
--
-- The member waits in one transaction for what wakes it, and clears in
-- the same transaction what the turn will see to: a block or a health
-- that comes during the turn wakes it again after it, and none is lost
-- between the read and the clearing. Before, the member waited for a
-- block with a timer around it, and read the health after: a store that
-- the block made well took no turn for up to two seconds.
--
-- Transactions are not offered here: "Haskoin.Store.Ingest.Run" offers
-- each as it comes ('memberOffer').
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
      void (attempt m.outage m.config.note "take a turn in the fleet" (memberTick m))
      atomically (modifyTVar' m.turns (+ 1))
      registerDelay 2000000 >>= go

-- | Hear what happens to the fleet, for as long as the store runs: each
-- move of the tip and each transaction that enters or leaves the pool is
-- told to a function, in the order in which Redis has them. Every store of
-- the fleet hears the same, which is what its clients are told
-- ('FleetEvent').
--
-- The telling starts from now, or from the oldest event that Redis keeps:
-- the second is for a listener that wants to hold the same history as the
-- other stores whenever it started, as the log of events of the web server
-- does. When Redis cannot be read, that is logged as an outage is
-- ('attempt'), and listening goes on a second later from the last event
-- heard, so nothing is left out unless Redis dropped it meanwhile.
memberEvents :: Member -> Bool -> (FleetEvent -> IO ()) -> IO a
memberEvents m whole tell = newIORef (if whole then Just "0-0" else Nothing) >>= go
  where
    go at = do
      heard <- attempt m.outage m.config.note "read the events of the fleet" (listen at)
      unless heard (void (timeout 1000000 (atomically retry) :: IO (Maybe ())))
      go at
    -- what there is after the place, waiting a second for it
    listen at = do
      from <- readIORef at >>= maybe (fleetEventsEnd m.redis m.keys) return
      writeIORef at (Just from)
      events <- fleetEventsAfter m.redis m.keys from 1000
      mapM_ (tell . snd) events
      writeIORef at (Just (foldl (\_ (place, _) -> place) from events))

-- | Report the blocks of the main chain that the store has views of, newest
-- first.
report :: Member -> IO Bool
report m = do
  held <- heldViews m.views
  recent <- readTVarIO m.recent
  blocks <- filterM main (filter (`elem` held) recent)
  taken <- fleetReport m.redis m.keys Nothing m.config.lease m.config.name (map encode blocks) (map encode held)
  atomically (writeTVar m.reported (if taken then blocks else []))
  unless taken . m.config.note LevelDebug $
    "Report not taken: this store has no view of the fleet tip, and another store is live"
  return taken
  where
    main h = maybe False (.main) <$> Q.getBlock m.db h

-- | Move the fleet tip to the block that the live stores agree on, if it is
-- another one, with what the blocks in between did to the pool and to the
-- cache of extended public keys, in one commit. Says whether it moved.
--
-- The move begins under a token ('cacheBegin'), which has builds wait;
-- what the blocks did at the addresses that entries have, a reorganisation
-- undone address by address, is written in pieces ('tipMoves',
-- 'cachePieces'); then 'fleetCommit' moves the pool, the tip and the cache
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
-- When this store cannot say what the
-- blocks did, the pool is emptied, and the cache with it: Redis allows that
-- to a store that is alone, and to any store when the way is too long for
-- all of them: v'TooFar'.
--
-- When the block that the stores agree on is no longer on this store's main
-- chain, because the store moved its chain after it reported the block, the
-- tip stays until the next turn: v'Unsettled'. Treating that as a way it
-- does not know emptied the pool of a store that was alone in the middle of
-- a reorganisation, and lost the transactions of the abandoned blocks that
-- no node had any more.
moveTip :: Member -> IO Bool
moveTip m = do
  seen <- fleetTip m.redis m.keys
  leases <- fleetLive m.redis m.keys
  recents <- redis' (R.hgetall m.keys.recent)
  now <- redis' R.time <&> \(s, us) -> fromIntegral (s * 1000 + us `div` 1000)
  let reports =
        Map.fromList
          [ (store, F.Report {recent = chunks blocks, expires})
          | (store, expires) <- leases,
            Just blocks <- [lookup store recents]
          ]
      fleet = F.Fleet {tip = seen, reports}
  case F.agreed now fleet of
    Just target | Just target /= seen -> do
      token <- C.pack . show <$> (randomIO :: IO Word64)
      cacheBegin m.redis m.keys token (fromMaybe "" seen) >>= \case
        Moving -> do
          m.config.note LevelDebug "Fleet tip not moved: another store is moving it"
          return False
        BeginRaced -> return False
        Begun -> withAsync (beats token (300 :: Int)) (\_ -> moveWith seen token target)
    agreed -> do
      when (isNothing agreed) . m.config.note LevelDebug $
        "The live stores have no block in common: " <> shown (Map.size reports) <> " reports"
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
      cacheAt <- newIORef Nothing
      way <- case (traverse decode seen, decode target) of
        (Right from, Right to) -> wayBetween m.views m.db from to
        _ -> return NoWay
      found <- getMonotonicTimeNSec
      let between = case way of
            Way b -> Just b
            _ -> Nothing
          path = maybe [] (map encode . (.path)) between
      -- what the blocks did at the addresses of the entries, read at the
      -- new tip: without a view of it, this store does not move the tip
      written <- case (way, decode target) of
        (Way b, Right to) ->
          withViewAt m.views to (\r -> tipMoves m.redis m.keys r b.abandoned b.added) >>= \case
            Just moves -> do
              getMonotonicTimeNSec >>= writeIORef cacheAt . Just
              cachePieces m.redis m.keys token (fromMaybe "" seen) moves
            Nothing -> return False
        (Way _, _) -> return False
        -- the store's chain moved since its report: not this turn
        (Unsettled, _) -> return False
        -- what the abandoned blocks held cannot be read: not this turn
        (Unreadable, _) -> return False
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
              fleetRestart m.redis m.keys 32 Nothing seen target
            _ ->
              fleetCommitTelling
                (\a -> modifyIORef' tried (a :))
                m.redis
                m.keys
                32
                Nothing
                m.config.name
                seen
                target
                ((.pool) <$> between)
                path
                token
      ended <- getMonotonicTimeNSec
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
                "the cache read in " <> ms found readAt <> " and written in " <> ms readAt pieced <> " ms"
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
            Raced -> ": not moved, another store did it first or has to"
            Leaving -> ": not moved, the pool has not let go of the last blocks yet",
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
            Unreadable -> " (this store cannot read what the abandoned blocks held)"
            TooFar -> " (the way is too long)"
        ]
      case moved of
        MovedTo _ -> do
          let restarted = case way of
                Way _ -> False
                _ -> True
          when restarted $ wasEmptied m target "the shared mempool started again"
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
    redis' :: R.Redis (Either R.Reply a) -> IO a
    redis' f = R.runRedis m.redis f >>= either (fail . ("Redis error: " <>) . show) return
    chunks bytes
      | B.null bytes = []
      | otherwise = B.take 32 bytes : chunks (B.drop 32 bytes)

-- | Take out of the shared mempool what the moves of the tip marked as
-- leaving, two hundred transactions to a decision, until none is left.
--
-- A move over a block marks what the block confirmed or replaced, and the
-- tip is at the block at once ('Haskoin.Store.Fleet.Pool.Decide.takeOut').
-- The store that moved it takes them out, and so does any store at its
-- next turn, for a store that stops in between: no transaction enters
-- the pool while one is marked. Two stores at it take nothing out twice.
-- It says how long it took when that is a second or more, since
-- transactions wait meanwhile.
clearLeaving :: Member -> IO ()
clearLeaving m = do
  began <- getMonotonicTimeNSec
  taken <- go (0 :: Int)
  ended <- getMonotonicTimeNSec
  when (ended - began >= 1000000000) . m.config.note LevelInfo . mconcat $
    [ "Took ",
      shown taken,
      " transactions that the blocks confirmed or replaced out of the shared mempool in ",
      shown ((ended - began) `div` 1000000),
      " ms"
    ]
  where
    go n = do
      marked <- poolLeaving m.redis m.keys
      if null marked
        then return n
        else do
          counts <- mapM (poolTakeOut m.redis m.keys 32) (pieces marked)
          go (n + sum counts)
    pieces xs = case splitAt 200 xs of
      (a, []) -> [a]
      (a, rest) -> a : pieces rest

-- | The most blocks that 'changeBetween' goes through on either side of a
-- fork. Beyond that, a store that is alone starts the pool again, which
-- costs the stores an offer of their mempools; going through a thousand
-- blocks would cost a read of every transaction in them.
farthest :: Int
farthest = 50

-- | What the blocks between two tips did, as far as the pool is concerned,
-- read from the database as it is now: the transactions of the blocks that
-- lead from the first tip, or from the genesis block, to where the main
-- chain forked from it, which come back or are gone, and those of the
-- blocks of the main chain from there to the second tip, which are
-- confirmed, with the outputs that they spend.
--
-- Without a first tip there was no pool, and the blocks did nothing to it.
-- 'Nothing' if the database does not have one of the tips, if the second
-- is not on its main chain, or if the way is longer than 'farthest'
-- blocks on either side.
changeBetween :: Views BlockHash -> DatabaseReader -> Maybe BlockHash -> BlockHash -> IO (Maybe PoolChange)
changeBetween views db from to = fmap (.pool) <$> blocksBetween views db from to

-- | What the blocks between two tips did.
data Between = Between
  { -- | what they did to the pool
    pool :: !PoolChange,
    -- | the transactions of the blocks of the main chain from where it
    -- left the way to the first tip, up to the second, in their order
    added :: ![TxData],
    -- | whether blocks of the way to the first tip were abandoned
    reorganised :: !Bool,
    -- | the transactions of those abandoned blocks, in their order, as the
    -- view of the database at the first tip has them
    abandoned :: ![TxData],
    -- | those blocks of the main chain, oldest first, the second tip last:
    -- what the fleet tells its clients that the tip moved through
    path :: ![BlockHash]
  }

-- | 'changeBetween', with the transactions that the new blocks confirm and
-- those of the abandoned blocks, which is what the cache of extended public
-- keys is brought to the new tip with ('moveTip').
blocksBetween :: Views BlockHash -> DatabaseReader -> Maybe BlockHash -> BlockHash -> IO (Maybe Between)
blocksBetween views db from to =
  wayBetween views db from to <&> \case
    Way between -> Just between
    _ -> Nothing

-- | What a store can say of the way between two tips.
data Way
  = -- | what the blocks between them did
    Way !Between
  | -- | nothing: it does not have the first tip, or the blocks between
    -- do not connect in its database. Another store may know; a store that
    -- is the one live store empties the pool.
    NoWay
  | -- | not now: it has the first tip, and a reorganisation abandoned
    -- blocks whose transactions it cannot read, having no view of the
    -- database at that tip. The tip waits: another store may read them,
    -- and once the way is longer than 'farthest' it is v'TooFar' for every
    -- store. Taken for v'NoWay' once, it emptied the pool of a store that
    -- was alone, where the documentation said that it waits.
    Unreadable
  | -- | not yet: the second tip is not on its main chain as the database
    -- has it now. The store reported the tip, and its chain has moved
    -- since, as when it reverts blocks in a reorganisation; its next report
    -- says where it is. The tip waits for the next turn.
    Unsettled
  | -- | it has both, and the way is longer than 'farthest' blocks on one
    -- side of the fork. That is so for every store.
    TooFar

-- | 'blocksBetween', telling a way that is too long from one that the
-- store does not know. The fleet treats them differently: a tip that no
-- store will ever say the way from has to be left behind
-- ('fleetRestart'), and one that another store may know has to wait.
--
-- The transactions of the blocks that a reorganisation abandoned are no
-- longer in the database: reverting a block takes them out
-- ("Haskoin.Store.Logic"). They are read from the store's view of the
-- database at the first tip, which it keeps ('noteBest'). Without that
-- view the store cannot say what they held, and the way is v'Unreadable':
-- it does not move the tip, which keeps the cache of extended public keys
-- whole, since a reorganisation never empties it. Another store may know.
wayBetween :: Views BlockHash -> DatabaseReader -> Maybe BlockHash -> BlockHash -> IO Way
wayBetween views db from to = withSnapshotReader db $ \r -> do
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
            Right added ->
              maybe (return Unreadable) (wayWith r bd abandoned added) =<< abandonedBodies (reverse abandoned)
    -- the store reported the second tip, and has moved on since
    _ -> return Unsettled
  where
    wayWith r bd abandoned added old = do
      new <- concat <$> mapM (confirmedBy r) (reverse added)
      -- what the abandoned blocks give back enters the pool now, not at
      -- the time of its block, which the pool would expire at once
      now <- round <$> getPOSIXTime
      -- those of the abandoned blocks that this store has as
      -- replaced: every store had them confirmed, and says the same
      let named h rep = encode h <> encode rep.by <> runPut (putWord32be rep.height)
      lostOnes <- fmap catMaybes . forM [h | (h, Nothing) <- old] $ \h ->
        fmap (named h) <$> Q.getReplaced r h
      let pool =
            PoolChange
              { returned = [poolTx r.net (withBlock td (MemRef now)) | (_, Just td) <- old, not (coinbase td)],
                gone = [encode h | (h, found) <- old, maybe True coinbase found],
                confirmed = map (encode . txHash . (.tx)) new,
                -- with what spends each output and where, for what
                -- the blocks replaced
                spent =
                  [ encode i.outpoint <> encode (txHash td.tx) <> runPut (putWord32be h)
                  | td <- new,
                    BlockRef {height = h} <- [td.block],
                    i <- td.tx.inputs,
                    i.outpoint /= nullOutPoint
                  ],
                height = Just bd.height,
                lost = lostOnes
              }
      let path = map (headerHash . (.header)) (reverse added)
      let held = [td | (_, Just td) <- old]
      return (Way Between {pool, added = new, reorganised = not (null abandoned), abandoned = held, path})
    -- the transactions of the abandoned blocks, each with what the view at
    -- the first tip has of it; 'Nothing' without that view
    abandonedBodies [] = return (Just [])
    abandonedBodies bds = do
      let hs = concatMap (.txs) bds
      case from of
        Nothing -> return Nothing
        Just tip -> withViewAt views tip (\old -> zip hs . map (>>= live) <$> bodiesIn old hs)
    bodiesIn old hs = Q.retrieveManyCF old (txCF old.db) (map TxKey hs)
    live td = if td.deleted then Nothing else Just td
    confirmedBy :: DatabaseReader -> BlockData -> IO [TxData]
    confirmedBy r bd = catMaybes <$> Q.retrieveManyCF r (txCF r.db) (map TxKey bd.txs)
    coinbase td = any ((== nullOutPoint) . (.outpoint)) td.tx.inputs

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
    -- ("Haskoin.Store.Fleet.XPub".'score'); what a reorganisation gives
    -- back comes with the time it is given back ('wayBetween')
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

-- | Of these transactions, which are settled: the pool has them
-- ('fleetSettled'). 'Nothing' if Redis does not answer in five seconds.
--
-- It is what "Haskoin.Store.Ingest" asks before it gives a place to what a
-- peer names ('Haskoin.Store.Ingest.Check'): a node names its whole
-- mempool when asked, and nearly all of it is in the pool already. The
-- ids go to Redis a thousand at a time, so that no call is long enough to
-- hold up the others.
--
-- A block of the store may confirm a transaction that the pool never had.
-- That is not looked up here, one read of the database for each of tens
-- of thousands of ids: 'memberOffer' finds it for the few that are
-- fetched.
memberSettled :: Member -> [TxHash] -> IO (Maybe [Bool])
memberSettled _ [] = return (Just [])
memberSettled m hs =
  handleAny (\_ -> return Nothing) . timeout 5000000 $
    concat <$> mapM (fleetSettled m.redis m.keys . map encode) (thousands hs)
  where
    thousands [] = []
    thousands xs = let (a, b) = splitAt 1000 xs in a : thousands b

-- | Offer a transaction to the pool, with the time at which the store has
-- it, and say what became of it, as "Haskoin.Store.Ingest" needs to know
-- ('Haskoin.Store.Ingest.Offer'):
--
-- * 'Haskoin.Store.Ingest.Settled': the pool took it or had it, or a block of the store's view
--   at the fleet tip confirms it;
--
-- * 'Haskoin.Store.Ingest.Orphan' with the transactions that it spends from and that neither
--   the tip nor the pool has;
--
-- * 'Haskoin.Store.Ingest.Again': there is no answer now. The store has no view of the fleet
--   tip, the tip moved between the reading and the offer, or the
--   transaction conflicts with the pool twice in a row.
--
-- The store says of each output that the transaction spends whether it is
-- unspent in its view at the fleet tip, so that the pool only takes what
-- is valid there. A transaction that conflicts with transactions of the
-- pool takes their place: a peer relayed it, so its node took it in place
-- of them.
--
-- One transaction to a call, and no list of those that wait: which to
-- offer and when is for the machine to say. The member held them once and
-- offered them oldest first by the second, so that a chain that a node
-- took in one second was offered child first and took as many rounds as
-- it had transactions.
memberOffer :: Member -> UnixTime -> Tx -> IO (I.Verdict TxHash)
memberOffer m time tx = fst <$> memberOfferTimed m True time tx

-- | Where the time of offers went, in nanoseconds: what the path into the
-- pool says in its log when it is busy
-- ("Haskoin.Store.Ingest.Run"). An offer reads the database and the pool
-- before the pool decides, and which of them a slow offer waits for
-- cannot be told from outside.
data OfferCost = OfferCost
  { -- | asking the database whether a block has the transaction
    askedBlock :: !Word64,
    -- | reading from the database the outputs that it spends
    readDb :: !Word64,
    -- | reading from the pool those that the database has not
    readPool :: !Word64,
    -- | asking the database which of them are unspent
    readUnspent :: !Word64,
    -- | the decision of the pool
    decided :: !Word64,
    -- | looking at a transaction that no node of the operator vouches
    -- for: its signatures, mostly
    judged :: !Word64
  }
  deriving (Eq, Show)

instance Semigroup OfferCost where
  OfferCost a b c d e f <> OfferCost a' b' c' d' e' f' =
    OfferCost (a + a') (b + b') (c + c') (d + d') (e + e') (f + f')

instance Monoid OfferCost where
  mempty = OfferCost 0 0 0 0 0 0

-- | 'memberOffer', with where its time went, of a transaction that a node
-- of the operator vouches for or not
-- ('Haskoin.Store.Ingest.vouchedFor').
--
-- A transaction that is vouched for is offered as it is: a node of the
-- operator took it, and the store takes what its node takes. One that
-- only strangers named is looked at first
-- ('Haskoin.Transaction.Judge.judgeRelayed'), once the outputs that it
-- spends are all there:
--
-- * 'Haskoin.Store.Ingest.Forged', if no node could have taken it: a
--   signature of a coin locked to one key does not verify, it spends more
--   than it has, or its tokens come from nowhere. A stranger could
--   otherwise show a wallet a payment that is not there, or a spend of
--   its coins.
--
-- * 'Haskoin.Store.Ingest.Unverified', if it spends a coin locked by a
--   script: only a full node can say whether it is good, and the store
--   runs no scripts. It is not offered on the word of a stranger.
--
-- Unless the pool has it already: another store of the fleet, whose node
-- vouched for it, was first.
--
-- A coinbase that is not in the chain of the store is
-- 'Haskoin.Store.Ingest.Forged' whoever named it. Only a block has a
-- coinbase, and no mempool. A node of the operator names one all the same:
-- when a block stops being part of its chain it publishes the ids of the
-- transactions of that block over ZeroMQ, the coinbase too, and it gives
-- the coinbase when asked, since it keeps the block. A store took it on
-- the word of its node, and showed an unconfirmed transaction that could
-- never confirm.
memberOfferTimed :: Member -> Bool -> UnixTime -> Tx -> IO (I.Verdict TxHash, OfferCost)
memberOfferTimed m vouched time tx = (\(verdict, cost, _) -> (verdict, cost)) <$> memberOfferJudged m vouched time tx

-- | 'memberOfferTimed' for a store that validates, with why the
-- transaction was refused if validation refused it.
--
-- = Every transaction is validated
--
-- A member that has the validation of its store
-- ('Haskoin.Store.Fleet.Member.MemberConfig') judges every transaction
-- before it is offered, whoever named it, a node of the operator too:
-- the relay rules of the node of the network and the script of every
-- input ('Haskoin.Store.Validate.checkTransaction'), which is what the
-- mempool of that node answers without the rules that need a mempool.
-- It is judged once the outputs that it spends are all there, with:
--
-- * __its coins__: the unspent outputs of the database at the fleet tip,
--   each with the height of its block and whether a coinbase made it,
--   and the outputs of the transactions of the pool that it spends, at
--   the height of the next block, as the nodes count a coin of their
--   mempool;
--
-- * __the context of the next block__: its height and the median time
--   past of the tip, read from the header chain.
--
-- What the verdict does:
--
-- * accepted: the transaction is offered to the pool, as before, and
--   enters the script cache
--   ("Haskoin.Store.Validate.ScriptCache");
--
-- * refused: it is not offered. The machine is told
--   'Haskoin.Store.Ingest.Forged', its word for what no node takes, and
--   the refusal is given back with the reject string of the node, for
--   the caller to log and to hold against the peer if the node would;
--
-- * a coin that is not there: 'Haskoin.Store.Ingest.Orphan', as before
--   validation, since the outputs are looked for first.
--
-- With validation, what a stranger sent is no longer looked at apart
-- ('Haskoin.Transaction.Judge.judgeRelayed'), and nothing is
-- 'Haskoin.Store.Ingest.Unverified': the store runs the scripts itself.
memberOfferJudged :: Member -> Bool -> UnixTime -> Tx -> IO (I.Verdict TxHash, OfferCost, Maybe TxRefusal)
memberOfferJudged = memberOfferAs FromPeer

-- | 'memberOfferJudged' of a transaction whose body the node of the
-- operator gave through its RPC (a feed of "Haskoin.Store.Ingest.Run"): it
-- is vouched for, and the keeper takes it as trusted ('FromNode'), without
-- its scripts or the node's policy, by the decision of the owner that
-- what comes from the RPC and ZMQ of the node is trusted
-- (@docs\/validation.md@). Never for a body that a peer sent, even a peer
-- that is a node of the operator: only the RPC is authenticated.
memberOfferFromNode :: Member -> UnixTime -> Tx -> IO (I.Verdict TxHash, OfferCost, Maybe TxRefusal)
memberOfferFromNode m = memberOfferAs FromNode m True

-- | Offer to the pool a transaction of the mempool of the node that the
-- store follows, for the mirror of that mempool
-- ("Haskoin.Store.Mirror.Run"), and say whether the pool has it now, or a
-- block of the store's view at the fleet tip. Nothing is judged: the node
-- took it ('memberOfferFromNode'). A transaction that spends from one that
-- the pool lacks, or that the pool cannot take now (the fleet tip moved,
-- or this store has no view of it), is not taken; the mirror offers it
-- again when another enters the pool or the tip moves.
memberOfferMirrored :: Member -> UnixTime -> Tx -> IO Bool
memberOfferMirrored m time tx =
  memberOfferFromNode m time tx <&> \case
    (I.Settled, _, _) -> True
    _ -> False

-- | 'memberOfferJudged' with the origin that the keeper is told.
memberOfferAs :: Origin -> Member -> Bool -> UnixTime -> Tx -> IO (I.Verdict TxHash, OfferCost, Maybe TxRefusal)
memberOfferAs origin m vouched time tx = do
  cost <- newIORef mempty
  refusal <- newIORef Nothing
  let timed :: (Word64 -> OfferCost) -> IO a -> IO a
      timed part act = do
        t0 <- getMonotonicTimeNSec
        r <- act
        t1 <- getMonotonicTimeNSec
        modifyIORef' cost (<> part (t1 - t0))
        return r
  -- read before the offer, which reads the fleet tip after: a tip that
  -- moved meanwhile costs one more offer, never a transaction
  behind <- belowHeaders m
  verdict <- memberOffer' timed (writeIORef refusal . Just) origin m vouched time tx
  (v, r) <- deferPremature behind . (verdict,) <$> readIORef refusal
  (v,,r) <$> readIORef cost

-- | Whether the fleet tip is not the best header of the chain that
-- validation follows: the store has not connected, or the fleet has not
-- moved to, a block that its node has. Without validation the store
-- refuses nothing for its lock time, and this is 'False'.
belowHeaders :: Member -> IO Bool
belowHeaders m = case m.config.validation of
  Nothing -> return False
  Just v -> do
    best <- v.headers.tipNode
    (/= Just (headerHash best.header)) <$> readTVarIO m.tip

-- | A verdict, given whether it was judged at a fleet tip below the best
-- header (@belowHeaders@): a transaction refused only for coming too
-- early ('prematureRefusal') is offered again
-- ('Haskoin.Store.Ingest.Again') with no refusal, and is judged for good
-- once the fleet tip is the best header.
--
-- A wallet sets the lock time of a payment to the height of its node's
-- tip, and the node announces it at once to a store that is still
-- fetching or connecting that block. Refused there as forged, it was
-- given up, and only a reading of the node's mempool brought it back,
-- ten minutes later for a peer of the network (@recoverGap@): the
-- store's pool lacked what its node had. At the best header the verdict
-- is the node's, which refuses such a transaction at its own tip too.
deferPremature :: Bool -> (I.Verdict h, Maybe TxRefusal) -> (I.Verdict h, Maybe TxRefusal)
deferPremature behind = \case
  (I.Forged, Just r) | behind, prematureRefusal r -> (I.Again, Nothing)
  other -> other

-- | The offer itself, given what times each of its parts.
memberOffer' ::
  (forall a. (Word64 -> OfferCost) -> IO a -> IO a) ->
  (TxRefusal -> IO ()) ->
  Origin ->
  Member ->
  Bool ->
  UnixTime ->
  Tx ->
  IO (I.Verdict TxHash)
memberOffer' timed refuse origin m vouched time tx
  -- not a transaction of this network: refused before anything is looked
  -- up under an id that is not its own ('notOfTheNetwork')
  | notOfTheNetwork m.db.net tx = do
      refuse TxRefusal {kind = TxBreaksRules, reason = "bad-txns-vin-empty", punish = False}
      return I.Forged
  | otherwise = memberOffer'' timed refuse origin m vouched time tx

-- | The offer of a transaction in the form of its network.
memberOffer'' ::
  (forall a. (Word64 -> OfferCost) -> IO a -> IO a) ->
  (TxRefusal -> IO ()) ->
  Origin ->
  Member ->
  Bool ->
  UnixTime ->
  Tx ->
  IO (I.Verdict TxHash)
memberOffer'' timed refuse origin m vouched time tx =
  -- the fleet tip moved while the offer read the pool, as at every
  -- reorganisation: the pool cannot say now, and the transaction is
  -- offered again at the new tip
  handle (\TipMoved -> return I.Again) $
  readTVarIO m.tip >>= \case
    Nothing -> return I.Again
    Just tip -> fmap (fromMaybe I.Again) . withViewAt m.views tip $ \at ->
      timed (\d -> mempty {askedBlock = d}) (Q.getTxData at h) >>= \case
        Just td | not td.deleted -> return I.Settled
        -- only a block has a coinbase: no mempool does, whoever named it
        _ | any ((== nullOutPoint) . (.outpoint)) tx.inputs -> return I.Forged
        _ | Just h' <- m.keeper -> do
          -- the store that keeps the pool judges with the mempool of the
          -- node; another store offers as before
          judged <- timed (\d -> mempty {decided = d}) (keeperOffer h' (wayFor m) tip origin tx)
          -- another store keeps the pool: it judges, through the inbox
          j <- maybe (forwarded h') return judged
          mapM_ refuse j.refusal
          m.config.note LevelDebug . T.unwords $
            ["Pool verdict on", txHashToHex h, ":", T.pack (show j.verdict), maybe "" (.reason) j.refusal]
          return j.verdict
        _ -> plainOffer at tip
  where
    forwarded h' =
      timed (\d -> mempty {decided = d}) (forward h' origin tx) <&> \case
        Right v -> judgedOf v
        Left _ -> Judged I.Again Nothing
    plainOffer at tip = do
          let pool = redisPool m.db.net m.redis m.keys (encode tip) (return ())
          found <- forM (zip [0 :: Int ..] tx.inputs) (spent at pool)
          case lefts found of
            [] -> do
              doubt <- case m.config.validation of
                Just v -> timed (\d -> mempty {judged = d}) (judge v at tip (catMaybes (rights found)))
                Nothing
                  | vouched -> return Nothing
                  | otherwise -> timed (\d -> mempty {judged = d}) (evaluate (stranger (rights found)))
              case doubt of
                -- what the pool has is not doubted: a node of the operator
                -- of another store of the fleet vouched for it
                Just verdict -> do
                  has <- memberSettled m [h]
                  return (if has == Just [True] then I.Settled else verdict)
                Nothing -> do
                  unspent <- timed (\d -> mempty {readUnspent = d}) $
                    forM [i.outpoint | i <- tx.inputs, i.outpoint /= nullOutPoint] $ \p ->
                      isJust <$> Q.getUnspent at p
                  let td =
                        TxData
                          { block = MemRef time,
                            tx,
                            prevs = IntMap.fromList [(n, prev) | Just (n, prev, _) <- rights found],
                            deleted = False,
                            rbf = False,
                            timestamp = time,
                            spenders = IntMap.empty
                          }
                      offer = poolOffer m.redis m.keys 32 (Just (encode tip)) (poolTx m.db.net td) unspent
                      answered second = \case
                        Taken -> return I.Settled
                        Known -> return I.Settled
                        Orphan outs -> return (I.Orphan (nub [(op :: OutPoint).hash | Right op <- map decode outs]))
                        Late -> return I.Again
                        Conflict rivals
                          | not second -> offer rivals >>= answered True
                          | otherwise -> return I.Again
                  timed (\d -> mempty {decided = d}) (offer [] >>= answered False)
            missing -> return (I.Orphan (nub missing))
    h = txHash tx
    -- what is wrong with a transaction that only strangers named, given
    -- the outputs that it spends, if anything is
    stranger prevs = case judgeRelayed m.db.net tx [TxOut value pk | Just (_, Prev pk value, _) <- prevs] of
      Left _ -> Just I.Forged
      Right (Just _) -> Just I.Unverified
      Right Nothing -> Nothing
    -- the verdict of validation, given the coins of the inputs: nothing
    -- for a transaction that passed, and for one that did not what the
    -- machine is told, with the refusal noted. A coin of the pool counts
    -- at the height of the next block.
    judge v at tip coins = do
      height <- maybe 0 (.height) <$> Q.getBlock at tip
      let table =
            HashMap.fromList
              [ (i.outpoint, either (\o -> Utxo {output = o, height = height + 1, coinbase = False}) id coin)
              | (i, (_, _, Just coin)) <- zip (filter ((/= nullOutPoint) . (.outpoint)) tx.inputs) coins
              ]
          view op = HashMap.lookup op table
      v.headers.contextAfter tip (lockTimeHeights (height + 1) view [tx]) >>= \case
        -- the header chain does not have the fleet tip: ask again
        Left _ -> return (Just I.Again)
        Right ctx ->
          checkTransaction v ctx view tx >>= \case
            TxAccepted _ -> return Nothing
            TxRefused r -> do
              refuse r
              return . Just $ case r.kind of
                TxNotJudged -> I.Again
                _ -> I.Forged
    -- the output that an input spends, from the view at the tip or from
    -- the pool, or the transaction that should have it
    spent at pool (n, i)
      | i.outpoint == nullOutPoint = return (Right Nothing)
      | otherwise =
          timed (\d -> mempty {readDb = d}) (Q.getUnspent at i.outpoint) >>= \case
            Just u ->
              -- an output that is no coin of the nodes is left out, and
              -- validation says of it what the node does: it is missing
              return (Right (Just (n, Prev u.script u.value, Right <$> storeCoin m.db.net u)))
            Nothing ->
              timed (\d -> mempty {readPool = d}) (pool.bodies [i.outpoint.hash]) >>= \case
                [(Just parent, _)]
                  | fromIntegral i.outpoint.index < length parent.tx.outputs ->
                      let o = parent.tx.outputs !! fromIntegral i.outpoint.index
                       in return (Right (Just (n, Prev o.script o.value, Just (Left o))))
                _ -> return (Left i.outpoint.hash)

-- | The body of a transaction of the pool, if the pool has it: for the
-- filters of @\/events@, the relay of the pool to the node and the peers
-- that ask for it.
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
                -- Redis lost the tip, and the pool with it
                Nothing -> return (Right Nothing)
                Just now -> go (tries - 1) now
          | otherwise -> return (Left TipMoved)
    body tip =
      (redisPool m.db.net m.redis m.keys tip (return ())).bodies [h] <&> \case
        [(td, _)] -> td
        _ -> Nothing

-- | The time at which the newest transaction of the pool entered it, if the
-- pool has any and the member can read it at the tip that it knows: what
-- tells the health check that transactions still come in. 'Nothing' too if
-- Redis does not answer within two seconds: the health check, which asks
-- this, must not hang with a connection that does.
memberNewest :: Member -> IO (Maybe UnixTime)
memberNewest m =
  readTVarIO m.tip >>= \case
    Nothing -> return Nothing
    Just tip ->
      handleAny (\_ -> return Nothing) . fmap join . timeout 2000000 $
        (redisPool m.db.net m.redis m.keys (encode tip) (return ())).page 0 1 <&> \case
          (t, _) : _ -> Just t
          [] -> Nothing

-- | Take out of the pool the transactions that entered a mempool longer
-- ago than the configuration allows, with what spends them.
expirePool :: Member -> IO ()
expirePool m = when (m.config.expiry > 0) $ do
  (now, _) <- R.runRedis m.redis R.time >>= either (fail . show) return
  -- chosen and withdrawn in one call ('poolExpire')
  void (poolExpire m.redis m.keys 32 (now - fromIntegral m.config.expiry) 1000)

-- | Where a store stands when a request comes.
data Standing a
  = -- | the request was answered from the view at the fleet tip
    Answered !a
  | -- | there is no fleet tip yet: the store answers by itself
    Alone
  | -- | the store has no view of the fleet tip, so any answer of its own
    -- would differ from those of the other stores
    Behind

-- | What a build that did not put its entry in the cache throws, with why:
-- the job of the indexer fails, and the requests that wait for it are told
-- so ('buildFor').
newtype NotBuilt = NotBuilt String
  deriving (Show)

instance Exception NotBuilt

-- | Answer a request as a member of a fleet: read the fleet tip, and run
-- an action with the database as it was at that block and the pool as it is
-- at that tip. The action must do all its reading before it returns.
answering :: Member -> (DatabaseReader -> PoolReads -> IO a) -> IO (Standing a)
answering m action =
  memberTip m >>= \case
    Nothing -> return Alone
    Just tip -> maybe Behind Answered <$> answeringAt m tip (\r pool _ -> action r pool)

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
-- asking. Every read of the pool checks it and throws v'TipMoved' if the tip
-- is another one. The action is also given a check to run when it has what
-- it needs: it asks Redis for the tip if no read of the pool has done so,
-- and no request saw that tip in Redis in the last @seenFor@, and throws
-- the same. An answer that passed either is one that every
-- store of the fleet gave at that moment.
answeringAt :: Member -> ByteString -> (DatabaseReader -> PoolReads -> IO () -> IO a) -> IO (Maybe a)
answeringAt m tip action = answeringWith m tip (\r pool _ confirm -> action r pool confirm)

-- | 'answeringAt', for an action that reads Redis by other ways than the
-- pool too: it is also given what to run after each such read that found
-- the tip where it should be.
answeringWith :: Member -> ByteString -> (DatabaseReader -> PoolReads -> IO () -> IO () -> IO a) -> IO (Maybe a)
answeringWith m tip action = case decode tip of
  Left _ -> return Nothing
  Right block -> withViewAt m.views block $ \r -> do
    checked <- newIORef False
    let saw = getMonotonicTimeNSec >>= \t -> writeIORef m.seen (tip, t)
        confirm =
          readIORef checked >>= \case
            True -> return ()
            False -> do
              (last', at) <- readIORef m.seen
              t <- getMonotonicTimeNSec
              if last' == tip && t - at < seenFor
                then writeIORef checked True
                else do
                  now <- memberTip m
                  if now == Just tip then saw >> writeIORef checked True else throwIO TipMoved
        found = saw >> writeIORef checked True
    action r (redisPool m.db.net m.redis m.keys tip found) found confirm

-- | 'answeringAt' with the queries ready: those of
-- "Haskoin.Store.Database.Query.Pooled" for the view and the pool, and
-- the same with the cache of extended public keys in front
-- ('fleetSession'), which is what requests are answered with unless they
-- ask not to be.
answeringCached :: Member -> ByteString -> (StoreRead -> Session -> IO () -> IO a) -> IO (Maybe a)
answeringCached m tip action = answeringWith m tip $ \r pool found confirm -> do
  sess <- fleetSession m tip r pool found
  -- settled-api: the settled files under the view, when it names them
  query <- layeredRead r pool
  action query sess confirm

-------------------------------------------------------------------------------
-- The cache of extended public keys
-------------------------------------------------------------------------------

-- | The reads of the fleet's cache of xpubs for one request, at the tip
-- that it answers from, with its view and the pool: the balances of a key
-- if the cache has it with the addresses that it has now, and its other
-- lists from the entry with as many addresses. A read that finds the tip
-- moved throws v'TipMoved'; a miss is 'Nothing', and the door asks.
fleetSession :: Member -> ByteString -> DatabaseReader -> PoolReads -> IO () -> IO Session
fleetSession m tip r pool found = do
  seen <- newIORef HashMap.empty
  let hit :: Cached a -> IO (Maybe a)
      hit = \case
        Hit x -> Just x <$ found
        Miss -> return Nothing
        Moved -> throwIO TipMoved
      entryOf x = HashMap.lookup (xpubId x) <$> readIORef seen
      -- a list of the version of the entry that the request read, or the
      -- request is answered again
      same :: Entry -> Maybe (ByteString, b) -> IO (Maybe b)
      same e = \case
        Just (v, a) | v == e.version -> return (Just a)
        Just _ -> throwIO EntryMoved
        Nothing -> return Nothing
      paged :: XPubSpec -> Limits -> (Entry -> From -> IO (Cached (ByteString, [a]))) -> IO (Maybe [a])
      paged x limits cached =
        entryOf x >>= \case
          Nothing -> throwIO EntryMoved
          Just e ->
            pageStart r pool limits.start >>= \case
              Nothing -> return (Just [])
              Just from -> cached e from >>= hit >>= same e
  return
    Session
      { reads =
          XPubReads
            { balances = \x ->
                cachedEntry m.redis m.keys tip r.initGap r.maxGap True x >>= hit >>= \case
                  Just e -> do
                    -- read again, as after a miss: of the version read first
                    entryOf x >>= mapM_ (\old -> when (old.version /= e.version) (throwIO EntryMoved))
                    tally m (.hits) 1
                    -- payments used up most of the lookahead: the indexer
                    -- extends it, and the entry answers meanwhile
                    when e.short (void (prefetch m.indexer x ()))
                    Just e.balances <$ modifyIORef' seen (HashMap.insert (xpubId x) e)
                  Nothing -> Nothing <$ tally m (.misses) 1,
              transactions = \x limits ->
                paged x limits $ \e from -> cachedTxs m.redis m.keys tip x e.sizes from limits,
              unspents = \x _ limits -> paged x limits $ \e from -> cachedUnspents m.redis m.keys tip x e from limits,
              count = \x ->
                entryOf x >>= \case
                  Nothing -> throwIO EntryMoved
                  Just e -> cachedCount m.redis m.keys tip x e.sizes >>= hit >>= same e,
              bodies = return . map (const Nothing),
              wallet = return
            },
        settle = return ()
      }

-- | The time in milliseconds, by which a build is timed.
milliseconds :: IO Word64
milliseconds = round . (* 1000) <$> getPOSIXTime

-- | Run the indexer of the fleet's cache of xpubs, and hear the builds that
-- Redis announces, for as long as the store runs. The indexer is apart from
-- the turns of the member because an entry of a wallet with a long history
-- takes seconds to read, and a member that does not report for that long
-- loses its lease.
memberCacheLoop :: Member -> IO a
memberCacheLoop m = withAsync hear $ \a -> link a >> runIndexer m.indexer >> loopForever (return ())
  where
    -- a connection that ends is made again, a second later after the first
    -- failure and up to five seconds after many: Redis that is down once
    -- made this a loop that never slept. A build announced while the
    -- connection was down is lost; the requests that wait for it find out
    -- when their wait runs out, and look again, as for any build that
    -- another store did not announce. Waking them all at each reconnection,
    -- as this once did, told them of builds that never happened
    hear = go (0 :: Int)
      where
        go failures = do
          ctl <- R.newPubSubController [(m.config.prefix <> "fleet:built", heard)] []
          r <- tryAny (R.pubSubForever m.redis ctl (return ()))
          let failures' = either (const (failures + 1)) (const 0) r
          threadDelay (1000000 * min 5 (max 1 failures'))
          go failures'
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

-- | Build the entry of a key at the fleet tip, the job of the indexer, and
-- announce it; then evict past the size of the cache.
--
-- A build waits while a move of the tip is under way, a few milliseconds
-- at a time, and is then made at the new tip, which it reads from Redis:
-- the member's own may be a turn old.
buildFor :: Member -> XPubSpec -> IO ()
buildFor m spec = do
  now <- milliseconds
  building (200 :: Int) >>= \case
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
            gone <- cacheEvict m.redis m.keys m.config.cacheMax
            when (gone > 0) $ tally m (.evictions) gone
        -- not built: the job fails, and the requests that wait for it are
        -- told so, where they were told that it was done
        Just Abandoned -> tally m (.abandoned) 1 >> throwIO (NotBuilt "abandoned at a move of the tip")
        Just other -> throwIO (NotBuilt (show other))
        Nothing -> return ()
  where
    building tries =
      memberTip m >>= \case
        Nothing -> return Nothing
        Just tip -> do
          built <-
            handle (\TipMoved -> return (Just Abandoned)) $
              answeringAt m tip (\r pool _ -> cacheBuild m.redis m.keys tip r pool spec)
          case built of
            Just Busy | tries > 0 -> threadDelay 25000 >> building (tries - 1)
            Just Abandoned | tries > 197 -> building (tries - 1)
            _ -> return (Just built)

-- | Count and say that this store emptied the cache, at a block and for a
-- reason. It is information and not a warning: nothing is wrong with what
-- the fleet answers, and entries are built again on demand. It happens
-- only when the pool starts again, or when a store cannot say what the
-- abandoned blocks of a reorganisation held.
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

-- | The shared pool of a fleet as it is at a tip, for the queries of
-- "Haskoin.Store.Database.Query.Pooled". Every read throws v'TipMoved' if
-- the tip is another one by then, and runs an action if it is not, by which
-- a caller knows that the tip was checked.
redisPool :: Network -> R.Connection -> FleetKeys -> ByteString -> IO () -> PoolReads
redisPool net conn keys tip checked =
  PoolReads
    { summaries = \as -> case as of
        [] -> return []
        _ -> map summary <$> ask "sums" (map encode as),
      addressTxs = \a start n -> do
        rows <- ask "txs" (encode a : from start <> [num n])
        return [(number time, h) | [member, time] <- groups 2 rows, Right h <- [decode member]],
      addressOuts = \a start n -> do
        rows <- ask "outs" (encode a : from start <> [num n])
        let paid time p v s = Unspent {block = MemRef time, outpoint = p, value = v, script = s, address = Just a}
        return
          [ (paid (number time) p (number v) s, f == "1")
          | [member, time, kept, f] <- groups 4 rows,
            Right p <- [decode member],
            let (v, s) = B.drop 1 <$> C.break (== ' ') kept
          ],
      spentOutputs = \a ps -> case ps of
        [] -> return []
        _ -> map (== '1') . C.unpack . B.concat <$> ask "spent" [encode a, B.concat (map encode ps)],
      bodies = \hs -> case hs of
        [] -> return []
        _ -> transactions <$> ask "bodies" [B.concat (map encode hs)],
      spenders = \ps -> case ps of
        [] -> return []
        _ -> do
          rows <- ask "spenders" [B.concat (map encode ps)]
          return [spender t i | [t, i] <- groups 2 rows],
      page = \offset limit -> do
        rows <- ask "page" [num offset, num limit]
        return [(number time, h) | [member, time] <- groups 2 rows, Right h <- [decode member]],
      startingWith = \start -> rights . map decode <$> ask "ids" [B.drop 1 (encode (TxKeyS start))],
      replaced = \h ->
        ask "replaced" [encode h] >>= \case
          [value] | Right (by, height) <- runGet ((,) <$> get <*> getWord32be) value -> return (Just Replaced {..})
          _ -> return Nothing,
      addressTokens = \a -> do
        rows <- ask "tokens" [encode a]
        return [(c, t) | [m, row] <- groups 2 rows, Right c <- [decode m], Just t <- [tokens row]],
      categoryHolders = \c -> do
        rows <- ask "holders" [encode c]
        return [(a, t) | [m, row] <- groups 2 rows, Right a <- [decode m], Just t <- [tokens row]],
      categorySummary = \c ->
        ask "csum" [encode c] <&> \case
          [row] | [txs, free, spent] <- map number (C.words row) -> Just CategorySummary {..}
          _ -> Nothing,
      categoryTxs = \c start n -> do
        rows <- ask "ctxs" (encode c : from start <> [num n])
        return [(number time, h) | [member, time] <- groups 2 rows, Right h <- [decode member]],
      categoryOuts = \c start n -> do
        rows <- ask "couts" (encode c : from start <> [num n])
        let made time p v s =
              Unspent
                { block = MemRef time,
                  outpoint = p,
                  value = v,
                  script = s,
                  address = eitherToMaybe (scriptToAddressBS net s)
                }
        return
          [ (made (number time) p (number v) s, f == "1")
          | [member, time, kept, f] <- groups 4 rows,
            Right p <- [decode member],
            let (v, s) = B.drop 1 <$> C.break (== ' ') kept
          ]
    }
  where
    ask what args = poolRead conn keys 32 (Just tip) what args >>= maybe (throwIO TipMoved) (<$ checked)
    num :: (Show a) => a -> ByteString
    num = C.pack . show
    number :: (Num a) => ByteString -> a
    number = maybe 0 (fromInteger . fst) . C.readInteger
    from :: (Serialize k) => Maybe (UnixTime, k) -> [ByteString]
    from = maybe ["", ""] (\(time, k) -> [num time, encode k])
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
       in (body bytes, inputs) : transactions more
    transactions _ = []
    outpoint :: ByteString -> Either String OutPoint
    outpoint = decode
    -- the sums of the tokens of a category at an address, each amount
    -- in two parts, the digits above the last nine and the last nine,
    -- joined again modulo 2^64 as the chain's sums are
    tokens row = case map number (C.words row) :: [Integer] of
      [ txs,
        freeHi,
        freeLo,
        freeNfts,
        freeOutputs,
        spentHi,
        spentLo,
        spentNfts,
        spentOutputs,
        receivedHi,
        receivedLo
        ] ->
          Just
            PoolTokens
              { txs = fromInteger txs,
                free = joined freeHi freeLo,
                freeNfts = fromInteger freeNfts,
                freeOutputs = fromInteger freeOutputs,
                spent = joined spentHi spentLo,
                spentNfts = fromInteger spentNfts,
                spentOutputs = fromInteger spentOutputs,
                received = joined receivedHi receivedLo
              }
      _ -> Nothing
    joined hi lo = fromInteger (hi * 1000000000 + lo)
    summary row = case map number (C.words row) of
      [txs, paid, paidCount, spent, spentCount, both, bothCount] -> Just MemSummary {..}
      _ -> Nothing
    -- Whether a transaction of the pool can be replaced by fee is a fact
    -- of its network: every one can on Bitcoin, whose nodes take a
    -- replacement of any unconfirmed transaction since Bitcoin Core 28,
    -- whatever the transaction says of itself, and none can on Bitcoin
    -- Cash, which has no such rule. The pool worked it out once, from
    -- what each transaction signalled and what it spent from (BIP 125),
    -- and kept that right as parents were confirmed and came back.
    body bytes
      | B.null bytes = Nothing
      | otherwise = either (const Nothing) (\td -> Just (td :: TxData) {rbf = net.chain == Bitcoin}) (decode bytes)
    spender t i
      | B.null t = Nothing
      | otherwise = either (const Nothing) (\h -> Just Spender {txid = h, index = number i}) (decode t)

-- | A transaction with another position. A function, not a record update:
-- the name of the field is also that of other types.
withBlock :: TxData -> BlockRef -> TxData
withBlock td ref = TxData ref td.tx td.prevs td.deleted td.rbf td.timestamp td.spenders
