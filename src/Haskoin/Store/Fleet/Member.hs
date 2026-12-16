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
--   again ('noteRestarts').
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
-- * __It answers the queries about an extended public key at once__
--   ('fleetQuery'): the balances of its addresses at the tip come from the
--   key's chain layer in Redis ("Haskoin.Store.XPub.Layer"), made by the
--   request that finds it missing, with the pool on top; nothing waits for
--   another store or for a job.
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
    memberAlive,
    memberEvents,
    noteEpoch,

    -- * Answering
    Standing (..),
    answering,
    memberTip,
    answeringAt,
    TipMoved (..),
    redisPool,

    -- * Extended public keys
    CacheMetrics (..),
    fleetQuery,
    forgetXPub,

    -- * The parts of a tick
    report,
    moveTip,
    clearLeaving,
    Between (..),
    wayBetween,
    Way (..),
    farthest,
    changeBetween,
    memberSettled,
    memberOffer,
    memberOfferTimed,
    OfferCost (..),
    memberPoolBody,
    memberNewest,
    expirePool,
    poolTx,
  )
where

import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    modifyTVar',
    newTVarIO,
    readTVar,
    readTVarIO,
    registerDelay,
    retry,
    stateTVar,
    writeTVar,
  )
import Control.Exception (Exception, evaluate, throwIO)
import Control.Monad (filterM, forM, forM_, join, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Either (lefts, rights)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, mapMaybe)
import Data.Serialize (Serialize, decode, encode, get, getWord32be, putWord32be, runGet, runPut)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeader (..),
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
    pubSubKey,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Node (LogLevel (..))
import Haskoin.Store.Common
  ( Replaced (..),
    StoreRead (..),
    deriveAddresses,
    deriveFunction,
    scanXPubBals,
  )
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    UnixTime,
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    scriptTokens,
    txDataFee,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (Known, PoolReads (..), pooledRead, xPubKnownTxs, xPubKnownUnspents)
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs, txCF, withSnapshotReader)
import Haskoin.Store.Database.Types (CategorySummary (..), MemSummary (..), PoolTokens (..), TxKey (..))
import Haskoin.Store.Database.Views (Views, heldViews, keepViews, newViews, takeView, withViewAt)
import Haskoin.Store.Exception (handleAny)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Redis
import Haskoin.Store.Ingest qualified as I
import Haskoin.Store.Outage (Outage, attempt, newOutage)
import Haskoin.Store.XPub.Heads (advancedHeads, decodeHeads, encodeHeads, headSize, headsFit, knownOf, readHeads)
import Haskoin.Store.XPub.Layer
  ( Layer (..),
    Written (..),
    advanced,
    decodeLayer,
    headsFetch,
    headsPut,
    layerDrop,
    layerFetch,
    layerGet,
    layerId,
    layerOf,
    layerPut,
    layered,
  )
import Haskoin.Store.XPub.Steps (Base (..), Steps, baseOf, newSteps, stepsKept)
import Haskoin.Transaction.Judge (judgeRelayed)
import System.Metrics.StatsD
  ( StatCounter,
    Stats,
    incrementCounter,
    newStatCounter,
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
    -- | how many extended public keys the fleet's cache of them may keep
    -- ("Haskoin.Store.XPub.Layer"), the cheapest to make evicted first:
    -- 0 keeps none
    cacheMax :: !Int,
    -- | StatsD client, to report what the cache of extended public keys
    -- does, as t'CacheMetrics' lists
    stats :: !(Maybe Stats),
    -- | where to say what a log should have: the moves of the tip and why
    -- one did not happen
    note :: !(LogLevel -> Text -> IO ())
  }

-- | StatsD metrics of the fleet's cache of extended public keys, as this
-- store sees it, under @fleet.cache@.
data CacheMetrics = CacheMetrics
  { -- | requests about a key whose balances the cache gave
    -- (@fleet.cache.hits@)
    hits :: !StatCounter,
    -- | requests about a key whose balances at their block the cache did
    -- not have (@fleet.cache.misses@)
    misses :: !StatCounter,
    -- | those of them that were made from the balances at an earlier
    -- block, reading only the addresses that the blocks since touched
    -- (@fleet.cache.advanced@)
    advanced :: !StatCounter
  }

-- | Register the metrics of the cache.
newCacheMetrics :: Stats -> IO CacheMetrics
newCacheMetrics s = do
  hits <- c "hits"
  misses <- c "misses"
  advanced <- c "advanced"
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
    -- | the metrics of the cache, if the configuration has a StatsD client
    metrics :: !(Maybe CacheMetrics),
    -- | whether the last thing that the member tried with Redis failed,
    -- so that an outage is logged once, by whichever loop meets it
    outage :: !Outage,
    -- | the epoch of Redis at the last turn ('noteEpoch')
    epoch :: !(TVar (Maybe ByteString)),
    -- | the count of restarts of the pool at the last turn ('noteRestarts')
    restarts :: !(TVar (Maybe Integer)),
    -- | how many times this store found the pool emptied, because Redis
    -- lost its data or the pool started again: the web server fills the
    -- pool again each time ('Haskoin.Store.Web')
    refills :: !(TVar Int),
    -- | how many moves of the tip in a row this store tried and did not
    -- make: what it warns of ('moveTip')
    refused :: !(TVar Int),
    -- | what each recent block did to addresses, for the cache of extended
    -- public keys ("Haskoin.Store.XPub.Steps")
    steps :: !Steps,
    -- | the last tip that Redis was seen to have, and when, by the clock of
    -- 'getMonotonicTimeNSec': a request that read nothing of the pool
    -- takes it for the tip for 'seenFor', instead of asking Redis
    -- ('answeringWith')
    seen :: !(IORef (ByteString, Word64))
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
  metrics <- mapM newCacheMetrics config.stats
  outage <- newOutage
  epoch <- newTVarIO Nothing
  restarts <- newTVarIO Nothing
  refills <- newTVarIO 0
  refused <- newTVarIO 0
  seen <- newIORef ("", 0)
  steps <- newSteps stepsKept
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
  unless moved (expirePool m)
  where
    decoded = either (const Nothing) Just . decode

-- | Find out whether Redis lost its data since this store's last turn.
-- Redis keeps an epoch, a random number that the first store to find it
-- missing sets. A store that finds it missing or changed forgets its view
-- of the fleet tip, so that it is
-- unhealthy until a tip is set again, which its next turn does, since
-- every live store reports. It counts the loss in 'refills': the path
-- into the pool then reads the mempools of its sources again, and the web
-- server that of the node over RPC if it has one.
-- The layers of extended public keys are made again on demand.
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
    "Redis lost its data: the pool fills again from the peers, and xpub layers are made again on demand"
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
-- another one, with what the blocks in between did to the pool, in one
-- commit ('fleetCommitTelling'). Says whether it moved.
--
-- When this store cannot say what the blocks did, the pool is emptied:
-- Redis allows that to a store that is alone, and to any store when the
-- way is too long for all of them (v'TooFar').
--
-- When the block that the stores agree on is no longer on this store's main
-- chain, because the store moved its chain after it reported the block, the
-- tip stays until the next turn (v'Unsettled'). Treating that as a way it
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
    Just target | Just target /= seen -> moveWith seen target
    agreed -> do
      when (isNothing agreed) . m.config.note LevelDebug $
        "The live stores have no block in common: " <> shown (Map.size reports) <> " reports"
      return False
  where
    -- the move: the blocks between the tips are read, and the commit moves
    -- the pool and the tip together
    moveWith seen target = do
      began <- getMonotonicTimeNSec
      collected <- collector
      tried <- newIORef []
      way <- case (traverse decode seen, decode target) of
        (Right from, Right to) -> wayBetween m.views m.db from to
        _ -> return NoWay
      found <- getMonotonicTimeNSec
      let between = case way of
            Way b -> Just b
            _ -> Nothing
          path = maybe [] (map encode . (.path)) between
      moved <- case way of
        -- the store's chain moved since its report: not this turn
        Unsettled -> return Raced
        -- what the abandoned blocks held cannot be read: not this turn
        Unreadable -> return Raced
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
      ended <- getMonotonicTimeNSec
      attempts <- reverse <$> readIORef tried
      collecting <- collector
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
          -- long: reading the blocks from the database, the decision, which is gone through once for each time that Redis
          -- is asked, or Redis.
          parts =
            T.intercalate ", " $
              [ "over " <> shown (maybe 0 (length . (.pool.confirmed)) between) <> " transactions",
                "the blocks read in " <> ms began found <> " ms"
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
          return False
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
changeBetween views db from to =
  wayBetween views db from to <&> \case
    Way between -> Just between.pool
    _ -> Nothing

-- | What the blocks between two tips did.
data Between = Between
  { -- | what they did to the pool
    pool :: !PoolChange,
    -- | whether blocks of the way to the first tip were abandoned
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
-- it does not move the tip. Another store may know.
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
              { returned = [poolTx r.net (td :: TxData) {block = MemRef now} | (_, Just td) <- old, not (coinbase td)],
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
      return (Way Between {pool, reorganised = not (null abandoned), path})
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
    -- ("Haskoin.Store.XPub.Layer"); what a reorganisation gives back comes
    -- with the time it is given back ('wayBetween')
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
memberOfferTimed m vouched time tx = do
  cost <- newIORef mempty
  let timed :: (Word64 -> OfferCost) -> IO a -> IO a
      timed part act = do
        t0 <- getMonotonicTimeNSec
        r <- act
        t1 <- getMonotonicTimeNSec
        modifyIORef' cost (<> part (t1 - t0))
        return r
  verdict <- memberOffer' timed m vouched time tx
  (,) verdict <$> readIORef cost

-- | The offer itself, given what times each of its parts.
memberOffer' ::
  (forall a. (Word64 -> OfferCost) -> IO a -> IO a) ->
  Member ->
  Bool ->
  UnixTime ->
  Tx ->
  IO (I.Verdict TxHash)
memberOffer' timed m vouched time tx =
  readTVarIO m.tip >>= \case
    Nothing -> return I.Again
    Just tip -> fmap (fromMaybe I.Again) . withViewAt m.views tip $ \at ->
      timed (\d -> mempty {askedBlock = d}) (Q.getTxData at h) >>= \case
        Just td | not td.deleted -> return I.Settled
        -- only a block has a coinbase: no mempool does, whoever named it
        _ | any ((== nullOutPoint) . (.outpoint)) tx.inputs -> return I.Forged
        _ -> do
          let pool = redisPool m.db.net m.redis m.keys (encode tip) (return ())
          found <- forM (zip [0 :: Int ..] tx.inputs) (spent at pool)
          case lefts found of
            [] -> do
              doubt <-
                if vouched
                  then return Nothing
                  else timed (\d -> mempty {judged = d}) (evaluate (stranger (rights found)))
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
                            prevs = IntMap.fromList (catMaybes (rights found)),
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
                        -- Another store's node holds a rival. Replacing it
                        -- only for a transaction that pays more settles:
                        -- each store took its own node's side before, and
                        -- two whose nodes disagreed took the pool from
                        -- each other at every reading of their mempools.
                        -- A node of Bitcoin Core replaces only for more,
                        -- so a store still takes every replacement that
                        -- its node took; one of Bitcoin Cash replaces
                        -- nothing, and the first in the pool stays.
                        Conflict rivals
                          | second -> return I.Again
                          | not m.db.net.replaceByFee -> return I.Outbid
                          | otherwise -> do
                              theirs <- replacedFee pool [r | Right r <- map decode rivals]
                              if txDataFee td > theirs
                                then offer rivals >>= answered True
                                else return I.Outbid
                  timed (\d -> mempty {decided = d}) (offer [] >>= answered False)
            missing -> return (I.Orphan (nub missing))
  where
    h = txHash tx
    -- what is wrong with a transaction that only strangers named, given
    -- the outputs that it spends, if anything is
    stranger prevs = case judgeRelayed m.db.net tx [TxOut value script | Just (_, Prev script value) <- prevs] of
      Left _ -> Just I.Forged
      Right (Just _) -> Just I.Unverified
      Right Nothing -> Nothing
    -- the output that an input spends, from the view at the tip or from
    -- the pool, or the transaction that should have it
    spent at pool (n, i)
      | i.outpoint == nullOutPoint = return (Right Nothing)
      | otherwise =
          timed (\d -> mempty {readDb = d}) (Q.getUnspent at i.outpoint) >>= \case
            Just u -> return (Right (Just (n, Prev u.script u.value)))
            Nothing ->
              timed (\d -> mempty {readPool = d}) (pool.bodies [i.outpoint.hash]) >>= \case
                [(Just parent, _)]
                  | fromIntegral i.outpoint.index < length parent.tx.outputs ->
                      let o = parent.tx.outputs !! fromIntegral i.outpoint.index
                       in return (Right (Just (n, Prev o.script o.value)))
                _ -> return (Left i.outpoint.hash)

-- | The fees of transactions of the pool and of all that spends them: what
-- a transaction that replaces them must pay more than. One that the pool
-- no longer has counts for nothing.
replacedFee :: PoolReads -> [TxHash] -> IO Word64
replacedFee pool = go HashSet.empty 0
  where
    go seen total hs = case nub (filter (not . (`HashSet.member` seen)) hs) of
      [] -> return total
      new -> do
        rows <- pool.bodies new
        go
          (foldr HashSet.insert seen new)
          (total + sum [txDataFee t | (Just t, _) <- rows])
          [s.txid | (_, spenders) <- rows, s <- IntMap.elems spenders]

-- | The body of a transaction of the pool, for the filters of @/events@.
memberPoolBody :: Member -> TxHash -> IO (Maybe TxData)
memberPoolBody m h =
  readTVarIO m.tip >>= \case
    Nothing -> return Nothing
    Just tip ->
      (redisPool m.db.net m.redis m.keys (encode tip) (return ())).bodies [h] <&> \case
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
  void (poolExpire m.redis m.keys 32 (fromIntegral now - fromIntegral m.config.expiry) 1000)

-- | Where a store stands when a request comes.
data Standing a
  = -- | the request was answered from the view at the fleet tip
    Answered !a
  | -- | there is no fleet tip yet: the store answers by itself
    Alone
  | -- | the store has no view of the fleet tip, so any answer of its own
    -- would differ from those of the other stores
    Behind

-- | What a read of the pool throws when the fleet tip is no longer the
-- block that the request answers from. The request is then answered again,
-- from the new tip.
data TipMoved = TipMoved
  deriving (Show)

instance Exception TipMoved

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
-- and no request saw that tip in Redis in the last 'seenFor', and throws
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

-------------------------------------------------------------------------------
-- Extended public keys
-------------------------------------------------------------------------------

-- | The queries of a request at the tip that it answers from, with its view
-- and the pool: those of 'pooledRead', with the reads about xpubs answered
-- at once, by this store, whatever the cache holds. None waits for another
-- store or for a job.
--
-- * __The balances of a key__ are its chain layer with the pool on top
--   (@xpubBalances@), read once in a request and kept for its other reads
--   of the key: the balances that a caller gives to a read of its
--   transactions or its unspent outputs are those, so they are not used.
-- * __Its transactions and unspent outputs__ are read from the view of the
--   database with the pool on top, at the used addresses of the balances.
--   For a key whose layer the cache has, a page is read with the heads of
--   its addresses (@xpubKnown@), so that the index of an address is opened
--   only if the page reaches it. For a key that the cache does not have,
--   the page is read as the database alone gives it. Requests for balances
--   never read the heads.
fleetQuery :: Member -> ByteString -> DatabaseReader -> PoolReads -> IO StoreRead
fleetQuery m tip r pool = do
  seen <- newIORef HashMap.empty
  known <- newIORef HashMap.empty
  let plain = pooledRead r pool
      seenOf x =
        HashMap.lookup x <$> readIORef seen >>= \case
          Just s -> return s
          Nothing -> do
            s <- xpubBalances m tip r pool x
            modifyIORef' seen (HashMap.insert x s)
            return s
      -- what the page of a key knows of its addresses, read once in a
      -- request: nothing if the cache does not have the layer of the key
      parts x s = case s.cached of
        Nothing -> return Nothing
        Just c ->
          HashMap.lookup x <$> readIORef known >>= \case
            Just k -> return (Just (with k s))
            Nothing -> do
              k <- xpubKnown m tip r x c
              modifyIORef' known (HashMap.insert x k)
              return (Just (with k s))
      with k s = [(b, HashMap.lookup b.balance.address k) | b <- s.balances]
  return
    plain
      { xPubBals = \x -> (.balances) <$> seenOf x,
        xPubTxs = \x _ limits -> do
          s <- seenOf x
          parts x s >>= \case
            Just ps -> xPubKnownTxs r pool ps limits
            Nothing -> plain.xPubTxs x s.balances limits,
        xPubUnspents = \x _ limits -> do
          s <- seenOf x
          parts x s >>= \case
            Just ps -> xPubKnownUnspents r pool ps limits
            Nothing -> plain.xPubUnspents x s.balances limits
      }

-- | Take an extended public key out of the cache, if it is there: whether
-- it was.
forgetXPub :: Member -> XPubSpec -> IO Bool
forgetXPub m x = layerDrop m.redis m.keys.prefix (layerId m.db.initGap m.db.maxGap x)

-- | What a request has read of the balances of a key.
data Seen = Seen
  { -- | the balances of its addresses with the pool on top
    balances :: ![XPubBal],
    -- | the layer that they were made from, if the cache has it
    cached :: !(Maybe Cached)
  }

-- | The layer of a key at the block of a request, which the cache has, and
-- what a read of its heads may need.
data Cached = Cached
  { layer :: !Layer,
    -- | the blocks whose layers of the key the cache had
    written :: ![Written],
    -- | the block that the layer was advanced from and what the blocks since
    -- touched, if this request made the layer that way ('Nothing': it was
    -- there, or was not made from one, and a base is looked for if it is
    -- needed)
    base :: !(Maybe (Maybe Base)),
    -- | what the pool does at the addresses of the layer, in their order
    summaries :: ![Maybe MemSummary]
  }

-- | The balances of the addresses of an xpub at the tip that a request
-- answers from: its chain layer at the block of the tip
-- ("Haskoin.Store.XPub.Layer") with the pool on top.
--
-- The layer comes from the cache if it has that of this block. If not,
-- this store makes it and offers it to the cache: from the layer of an
-- earlier block of the chain, if the cache has one near enough, reading
-- only the addresses that the blocks since touched ('baseOf',
-- 'Haskoin.Store.XPub.Layer.advanced'); or else reading every address,
-- those of another layer of the key if there is one, and derived if not.
-- A key whose layer cannot be one ('layerOf') is scanned in the database
-- with the pool, and not cached.
--
-- Nothing here is changed in place. The layer of a block is a function of
-- the key, the gaps and the block, whoever makes it and whichever way, and
-- the cache writes it once. The view of the database is the one at the
-- block of the tip, and says which blocks are before it.
--
-- It also says whether the cache has the layer (so that a page may be
-- read with the heads of the key) and keeps what the pool did at its
-- addresses, which the balances were made from.
xpubBalances :: Member -> ByteString -> DatabaseReader -> PoolReads -> XPubSpec -> IO Seen
xpubBalances m tip r pool x = do
  (entry, written) <- layerGet m.redis m.keys.prefix name tip
  case entry >>= layerIn of
    Just l -> do
      tally m (.hits) 1
      over written Nothing l
    Nothing -> do
      tally m (.misses) 1
      block <- tipBlock r tip
      mbase <- baseOf m.steps r (headerHash block.header) block.height written
      base <- case mbase of
        Nothing -> return Nothing
        Just b -> fmap (,b.touched) . (>>= layerIn) <$> layerFetch m.redis m.keys.prefix name b.block
      chain <- case base of
        Just (old, touched) -> do
          tally m (.advanced) 1
          advanced (`HashSet.member` touched) (Q.getBalances r) old (from 0 old.external) (from 1 old.change)
        Nothing -> do
          -- the addresses of a layer of the key, if there is one: the
          -- last one written
          other <- case reverse written of
            w : _ -> (>>= layerIn) <$> layerFetch m.redis m.keys.prefix name w.block
            [] -> return Nothing
          (ext, chg) <- case other of
            Just l -> return (after 0 l.external, after 1 l.change)
            Nothing -> do
              Derived ext chg <- derivedAddrs r x
              return (ext, chg)
          scanXPubBals (Q.getBalances r) r.initGap r.maxGap ext chg
      case layerOf tip r.initGap r.maxGap chain of
        Just l -> do
          has <- layerPut m.redis m.keys.prefix m.config.cacheMax name block.height l
          over written (Just mbase) l <&> \s -> if has then s else s {cached = Nothing}
        Nothing -> do
          Derived ext chg <- derivedAddrs r x
          bs <- scanXPubBals plain.getBalances r.initGap r.maxGap ext chg
          return Seen {balances = bs, cached = Nothing}
  where
    name = layerId r.initGap r.maxGap x
    plain = pooledRead r pool
    -- an entry that does not read, as one that a later version of the
    -- store wrote, is as none
    layerIn = either (const Nothing) Just . decodeLayer
    over written base l = do
      sums <- newIORef []
      bs <-
        layered
          (\as -> pool.summaries as >>= \ss -> writeIORef sums ss >> return ss)
          plain.getBalances
          l
          (from 0 l.external)
          (from 1 l.change)
      ss <- readIORef sums
      return Seen {balances = bs, cached = Just Cached {layer = l, written, base, summaries = ss}}
    -- the addresses of a chain: those that a layer has, which need no
    -- deriving, and the rest
    after c known = zip [0 ..] (map (.address) known) <> from c known
    from :: Word32 -> [Balance] -> [(Word32, Address)]
    from c known = deriveAddresses (deriveFunction x.deriv) (pubSubKey x.key c) (fromIntegral (length known))

-- | The block of the tip that a request answers from, in its view of the
-- database.
tipBlock :: DatabaseReader -> ByteString -> IO BlockData
tipBlock r tip = case decode tip of
  Left e -> fail ("A tip that is not a hash: " <> e)
  Right hash ->
    Q.getBlock r hash >>= \case
      Just b -> return b
      Nothing -> fail ("A tip that the database does not have: " <> show (hash :: BlockHash))

-- | What a page of a key knows of each of its addresses in the chain
-- without reading the index
-- ('Haskoin.Store.Database.Query.Pooled.Known'): the heads of the key at the block
-- of the request, from the cache, or else made here and offered to it.
--
-- Heads are a function of the key, the gaps and the block, written once
-- next to the layer ("Haskoin.Store.XPub.Heads"). Heads that do not fit
-- the layer, or that cannot be read, are as none. If there are none, they
-- are made from those of the block that the layer was made from, if the
-- cache has them, reading the index only for the addresses that the blocks
-- since touched, and else from the index of every address with
-- transactions, in one pass.
xpubKnown :: Member -> ByteString -> DatabaseReader -> XPubSpec -> Cached -> IO (HashMap Address Known)
xpubKnown m tip r x c = do
  got <- headsFetch m.redis m.keys.prefix name tip
  heads <- case got >>= headsIn of
    Just h | headsFit c.layer h -> return h
    _ -> do
      h <- made
      void (headsPut m.redis m.keys.prefix name tip (encodeHeads h))
      return h
  return (knownOf c.layer heads c.summaries)
  where
    name = layerId r.initGap r.maxGap x
    headsIn = either (const Nothing) Just . decodeHeads
    index = Q.getTxHeads r headSize
    made = do
      base <- case c.base of
        Just b -> return b
        Nothing -> do
          block <- tipBlock r tip
          baseOf m.steps r (headerHash block.header) block.height c.written
      old <- case base of
        Nothing -> return Nothing
        Just b -> fmap (b.touched,) . (>>= headsIn) <$> headsFetch m.redis m.keys.prefix name b.block
      delta <- case old of
        Just (touched, h) -> Just <$> advancedHeads (`HashSet.member` touched) index h c.layer
        Nothing -> return Nothing
      case delta of
        Just h | headsFit c.layer h -> return h
        _ -> readHeads index c.layer

-- | A block as a log names it.
blockName :: ByteString -> Text
blockName bytes = either (const "?") blockHashToHex (decode bytes :: Either String BlockHash)

shown :: (Show a) => a -> Text
shown = T.pack . show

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
      | otherwise = either (const Nothing) (\td -> Just (td :: TxData) {rbf = net.replaceByFee}) (decode bytes)
    spender t i
      | B.null t = Nothing
      | otherwise = either (const Nothing) (\h -> Just Spender {txid = h, index = number i}) (decode t)
