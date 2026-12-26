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
-- "Haskoin.Store.Fleet" and "Haskoin.Store.Fleet.Pool.Decide", Redis
-- carries them out through "Haskoin.Store.Fleet.Redis", and the reasons are in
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
--   ('farthest'), it moves the tip and starts the pool again, which the
--   keeper then fills again (@noteRestarts@).
--
-- * __It puts transactions in the shared pool__ ('memberPut') when the
--   mirror of the node's mempool says ("Haskoin.Store.Mirror.Run"), with
--   the outputs that they spend, from the store's view at the fleet tip or
--   from the pool. Nothing is judged: the node took them.
--
-- * __It answers from the view at the fleet tip with the pool on top__
--   ('answeringWith', @redisPool@), and holds a request until it has a view of
--   the tip ('memberAwaitTip').
--
-- * __It answers about extended public keys__ ('fleetQuery'): the balances
--   of a key are its tree in Redis ("Haskoin.Store.XPub.Tree")
--   with the pool on top, made by this store when Redis has no tree of
--   this block for the key.
--
-- = Who decides that a transaction leaves the pool
--
-- A transaction leaves the pool when it is replaced, when a block confirms
-- a conflicting one, and when the node lets it go. The first comes with
-- the put of the replacement, which spends what it replaces. The second
-- comes when the tip moves to that block. The third is the mirror's to
-- decide ("Haskoin.Store.Mirror.Run"), from what the node publishes; the
-- member carries it out ('memberWithdraw'). A member that simply does not
-- have a transaction says nothing about it.
module Haskoin.Store.Fleet.Member
  ( -- * A member
    Member (..),
    MemberConfig (..),
    newMember,
    randomNumber,
    noteBest,
    memberKeeping,
    memberShortfall,
    memberAwaiting,
    setHealthy,
    noteSynced,
    memberTick,
    memberLoop,
    memberListen,
    memberFreshView,
    memberProofIds,
    memberProof,
    memberEvents,

    -- * Answering
    memberAwaitTip,
    memberTip,
    answeringAt,
    answeringWith,
    answeringFrom,
    viewedPool,
    TipMoved (..),

    -- * Extended public keys
    CacheMetrics (..),
    fleetQuery,
    Wallet (..),
    KeyTotals (..),
    walletRead,

    -- * The parts of a tick
    memberTurn,
    memberAilment,
    moveTip,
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

    -- * The timing of the pool after a block
    BlockStart (..),
    startAt,
    startMoved,
  )
where

import Conduit (awaitForever, takeWhileC, yield, (.|))
import Control.Applicative ((<|>))
import Control.Concurrent.MVar (MVar, newMVar, readMVar, withMVar)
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
    swapTVar,
    writeTVar,
  )
import Control.Exception (handle, throwIO, try)
import Control.Monad (filterM, forM, forM_, join, unless, when)
import Crypto.Random (getRandomBytes)
import Data.Bifunctor (first)
import Data.Bits (complement, shiftL)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (Serial, encode, getBE, putBE, runPut)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (isRight, rights)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.List (partition, sortOn)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe, mapMaybe, maybeToList)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    ChainFamily (..),
    KnownNetwork,
    Net,
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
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
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Coalesce (Coalesce, coalesced, newCoalesce)
import Haskoin.Store.Codec (decodeSmall, encodeSmall, runGetSmall)
import Haskoin.Store.Common
  ( Group (..),
    KeyTotals (..),
    Limits (..),
    Pages,
    RefPages (..),
    Skipped (..),
    Start,
    StoreRead (..),
    WalletJoin (..),
    onePage,
    pageItems,
    unspentKey,
    xPubTooLarge,
  )
import Haskoin.Store.Cores (Grain (..), onAllCores, shared)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    TxRef,
    UnixTime,
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    XPubSummary (..),
    XPubUnspent (..),
    nullBalance,
    scriptTokens,
  )
import Haskoin.Store.Database.Bodies (blockTxDataOrKeys, chainTx)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( CoinPart (..),
    From (..),
    GroupAt (..),
    History (..),
    JoinStart (..),
    More (..),
    Origin (..),
    Part (..),
    PoolReads (..),
    Posted (..),
    applySummary,
    coinPagesOf,
    coinSource,
    coinsPast,
    groupRefs,
    joinFrom,
    pooledRead,
    refPagesOf,
    refsPast,
    rowsInHand,
    withJoin,
  )
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    Derived (..),
    derivedAddrs,
    withSnapshotReader,
  )
import Haskoin.Store.Database.Types (Entry (..), MemSummary (..))
import Haskoin.Store.Database.Views (Views, hasView, heldViews, keepViews, newViews, takeView, withViewAt)
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Fleet (farthest)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Atomic.Redis (insist)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Fleet.PoolView
  ( PoolView,
    Viewing,
    freshView,
    mayHoldAddress,
    mayHoldTx,
    maySpendFrom,
    newViewing,
    raiseMark,
  )
import Haskoin.Store.Fleet.PoolView qualified as V
import Haskoin.Store.Fleet.Proofs (ProofEntry, readProof, readProofIds)
import Haskoin.Store.Fleet.Redis
import Haskoin.Store.Log (LogLevel (..))
import Haskoin.Store.XPub.Steps (Base (..), Steps, baseOf, newSteps, stepsKept)
import Haskoin.Store.XPub.Tree
  ( Written (..),
    layerExpiry,
    layerId,
    layersKept,
  )
import Haskoin.Store.XPub.Tree qualified as T
import System.Metrics.StatsD
  ( StatCounter,
    Stats,
    incrementCounter,
    newStatCounter,
  )
import System.Timeout (timeout)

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
    -- | whether this store uses the cache of extended public keys
    -- ("Haskoin.Store.XPub.Tree"). Off, it reads and writes none of its
    -- keys and makes every tree from the database. The cache is Valkey's
    -- to bound, by its @maxmemory@; other stores of the fleet may use it.
    xpubCache :: !Bool,
    -- | StatsD client, to report what the cache of extended public keys
    -- does, as t'CacheMetrics' lists, and, from the keeper's mirror, the
    -- timing of the pool after a block ("Haskoin.Store.Mirror.Run")
    stats :: !(Maybe Stats),
    -- | where to say what a log should have: the moves of the tip and why
    -- one did not happen
    note :: !(LogLevel -> Text -> IO ()),
    -- | what the store's node says of a block, if it has it and is
    -- linked: its height and the work of the chain up to it (@chainwork@
    -- of @getblockheader@). The store votes with it on the keeper's next
    -- block (@ballot@), and never works the figure out itself. A hash
    -- fixes both, so they may be remembered; it is asked at each turn,
    -- and should not ask the node each time.
    nodeWork :: !(BlockHash -> IO (Maybe F.Held)),
    -- | the node's best block as the store last heard it, with what
    -- 'nodeWork' says of it, if the node is linked: what the keeper
    -- holds next (@propose@). Read at each turn, so it should not ask
    -- the node: the turn comes on a clock
    nodeBest :: !(IO (Maybe (BlockHash, F.Held)))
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
  advancedCount <- c "advanced"
  return CacheMetrics {hits, misses, advanced = advancedCount}
  where
    c x = newStatCounter s ("fleet.cache." <> x) 10

-- | Add to a counter of the cache, if metrics are reported.
tally :: Member n -> (CacheMetrics -> StatCounter) -> Int -> IO ()
tally m which n = forM_ m.metrics (\x -> incrementCounter (which x) n)

-- | A store that is a member of a fleet.
data Member (n :: Net) = Member
  { config :: !MemberConfig,
    redis :: !R.Connection,
    keys :: !FleetKeys,
    db :: !(DatabaseReader n),
    -- | the database as it was at each recent block
    views :: !(Views n BlockHash),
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
    -- | whether the store's follower has been in sync with its node since
    -- the store started ('noteSynced'): no turn before
    synced :: !(TVar Bool),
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
    -- | why the store did not take the keeping at its last turn, when
    -- nobody had it: said in the log when it changes ('memberTurn')
    refusal :: !(TVar (Maybe F.Refusal)),
    -- | how many requests wait for the store to import the block of the
    -- fleet tip ('memberAwaitTip', 'memberAwaiting')
    awaiting :: !(TVar Int),
    -- | the metrics of the cache, if the configuration has a StatsD client
    metrics :: !(Maybe CacheMetrics),
    -- | the count of restarts of the pool at the last turn (@noteRestarts@):
    -- nothing before the first turn, and then what 'fleetRestarts' said,
    -- which is nothing for a pool that was never emptied
    restarts :: !(TVar (Maybe (Maybe Integer))),
    -- | how many times this store found the pool emptied, because the
    -- pool started again: the keeper's mirror fills it again each time
    -- ("Haskoin.Store.Mirror.Run")
    refills :: !(TVar Int),
    -- | the transactions of the pool that the keeper's puts spent from,
    -- as the pool keeps them: a transaction's content never changes, so a
    -- put asks Redis only whether the pool still has them
    -- (@memberPut@). With the bytes that they take, and emptied past
    -- @parentRoom@.
    parents :: !(IORef (Int, HashMap TxHash (Tx n))),
    -- | what each recent block did to addresses, for the cache of extended
    -- public keys ("Haskoin.Store.XPub.Steps")
    steps :: !(Steps n),
    -- | the address lists of the keys whose trees this store read last
    -- ("Haskoin.Store.XPub.Tree"), at most @addrListBytes@
    addrLists :: !T.AddrLists,
    -- | how many reads of the transactions of a key after an offset this
    -- store answered by a join of its whole history, which builds its
    -- ranges: what a read by its ranges spares
    wholeJoins :: !(IORef Int),
    -- | how many moves of the tip in a row this store tried and did not
    -- make: what it warns of ('moveTip')
    refused :: !(TVar Int),
    -- | the start of the timing of the pool after a block, while the store
    -- keeps: written by 'noteBest' and 'moveTip', ended or dropped by the
    -- keeper's mirror ("Haskoin.Store.Mirror.Run")
    started :: !(TVar (Maybe BlockStart)),
    -- | the view of the pool in memory, and the mark of the newest state
    -- that a request read from Redis ("Haskoin.Store.Fleet.PoolView")
    viewing :: !Viewing,
    -- | the read of Redis that says whether the pool is short, when that
    -- view is not fresh: one for all who ask at the same moment
    -- ('memberShortfall')
    asking :: !(Coalesce D.Shortfall)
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

-- | A random 64-bit number in decimal, drawn from the random source of the
-- system: the name of a member, or a new tenure.
randomNumber :: IO ByteString
randomNumber = do
  bytes <- getRandomBytes 8
  either (throwIO . userError) (return . C.pack . show) (runGetSmall (getBE @Word64) bytes)

-- | A member with no views yet, on a connection to the Redis of the fleet.
newMember :: MemberConfig -> R.Connection -> DatabaseReader n -> IO (Member n)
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
  -- and no turn before its follower is first in sync ('noteSynced')
  synced <- newTVarIO False
  turns <- newTVarIO 0
  keeping <- newTVarIO Nothing
  writing <- newMVar ()
  standing <- newTVarIO Nothing
  refusal <- newTVarIO Nothing
  awaiting <- newTVarIO 0
  metrics <- mapM newCacheMetrics config.stats
  restarts <- newTVarIO Nothing
  refills <- newTVarIO 0
  refused <- newTVarIO 0
  started <- newTVarIO Nothing
  parents <- newIORef (0, HashMap.empty)
  steps <- newSteps stepsKept
  addrLists <- T.newAddrLists addrListBytes
  wholeJoins <- newIORef 0
  viewing <- newViewing
  asking <- newCoalesce
  return Member {keys = fleetKeys config.prefix 32, ..}

-- | Follow the news of the pool and keep the view of it in memory
-- ("Haskoin.Store.Fleet.PoolView"), for as long as the store lives.
memberListen :: Member n -> IO a
memberListen m = do
  V.listen m.redis m.keys.prefix 32 (m.config.note LevelWarn . T.pack) m.viewing
  throwIO (userError "The listener of the news of the pool stopped")

-- | The view of the pool in memory, if a request may answer from it now:
-- fresh, and not older than what a request of this store read from Redis.
memberFreshView :: Member n -> IO (Maybe PoolView)
memberFreshView m = freshView m.viewing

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
noteBest :: Member n -> BlockHash -> IO ()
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
-- ('Haskoin.Store.Fleet.memberWell'), the first of them as it starts, so
-- that a store far behind its node does not report its old blocks to its
-- fleet. A program that runs a store with a fleet and no web server must
-- call this itself.
setHealthy :: Member n -> Bool -> STM ()
setHealthy m well = do
  writeTVar m.healthy well
  unless well (writeTVar m.owed True)

-- | The store's follower ended a walk at its node's best block
-- ('Haskoin.Store.Follow.InSync'). The member takes no turn before the
-- first since the store started ('Haskoin.Store.Fleet.turn'): a store
-- that starts again replays the blocks above what it kept, and does not
-- speak for its fleet meanwhile. It stays so for as long as the store
-- runs.
noteSynced :: Member n -> STM ()
noteSynced m = writeTVar m.synced True

-- | Whether the pool of the fleet is short of what a reorganisation or a
-- restart took out of it
-- ('Haskoin.Store.Fleet.Pool.Decide.shortByReorganisation',
-- 'Haskoin.Store.Fleet.Pool.Decide.shortByRestart'):
-- @restoring@ of the check @mempool@ and @rebuilding@ of the check
-- @fleet@ of @\/health@. Taken from the view of the pool in memory when
-- that is fresh ('memberFreshView'), so at most one second old; otherwise
-- read from Redis now, in one round trip ('fleetShortfall') for all who
-- ask at the same moment, which throws if the caller has no answer within
-- @shortfallWait@. It is not what the member noted at its last turn: the
-- move or the restart takes the transactions out of the shared pool and
-- counts itself in one step, so every store, keeper or not, says that the
-- pool is short within a second of it, whatever its last turn saw.
memberShortfall :: Member n -> IO D.Shortfall
memberShortfall m =
  freshView m.viewing >>= \case
    Just v -> return v.shortfall
    Nothing -> inTime (coalesced m.asking (inTime (fleetShortfall m.redis m.keys)))
  where
    inTime ask =
      timeout shortfallWait ask
        >>= maybe (throwIO (userError "Redis did not say in time whether the pool is short")) return

-- | How long 'memberShortfall' waits for Redis, in microseconds: two
-- seconds. hedis bounds the connection and not the answer of a command, so
-- @\/health@ would wait for as long as a Redis that froze.
--
-- It bounds the read, so that a frozen Redis does not keep the turn from
-- the reads after it, and the whole wait of each caller: one that asks
-- during a read waits for the end of that and then for the next.
shortfallWait :: Int
shortfallWait = 2000000

-- | Whether this store keeps the pool of its fleet, as its last turn took
-- or renewed the keeping ('memberTurn'): @keeper@ of the check @fleet@
-- of @\/health@.
memberKeeping :: Member n -> STM Bool
memberKeeping m = isJust <$> readTVar m.keeping

-- | Let go of the views that the rules do not ask for: all but those of
-- the recent blocks, of the last report, and of the tip read after it. The
-- three are read in the transaction that lets the views go ('keepViews'),
-- so that the block store's thread and the member's, which both prune,
-- each decide on what is there at that moment.
prune :: Member n -> IO ()
prune m = keepViews m.views $ do
  recent <- readTVar m.recent
  reported <- readTVar m.reported
  tip <- readTVar m.tip
  return (nubOrd (F.keep (recent <> reported) tip))

-- | One round of what a member does: report, take or renew the keeping of
-- the pool, move the tip to this store's newest block if it keeps, and let
-- go of old views. Call it every second or two,
-- and when the best block changes. A store whose own health checks fail
-- must not call it: its leases then run out, and the fleet goes on
-- without it.
memberTick :: (KnownNetwork n) => Member n -> IO ()
memberTick m = do
  noteRestarts m
  kept <- readTVarIO m.keeping
  -- the steps of the turn, in the order of 'F.nextStep': the node's best
  -- block as last heard, read once, which the keeper holds next and by
  -- which the rules judge the store; the turn in Redis; and for the
  -- keeper, the move of the tip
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
  where
    decoded = either (const Nothing) Just . decodeSmall

-- | The ids of the double-spend proofs of the pool of the fleet, in
-- hexadecimal, as the keeper of the pool wrote them to Redis
-- (@getdsprooflist@ of Bitcoin Cash Node). Empty on Bitcoin, which has
-- none.
memberProofIds :: Member n -> IO [Text]
memberProofIds m = readProofIds m.redis m.keys

-- | A double-spend proof of the pool of the fleet, by its id or by the id
-- of the transaction that it is attached to (@getdsproof@ of Bitcoin Cash
-- Node).
memberProof :: Member n -> Text -> IO (Maybe ProofEntry)
memberProof m = readProof m.redis m.keys

-- | Find out whether the pool was emptied since this store's last turn
-- ('fleetRestarts'), and if so count a refill. The pool is empty then, and
-- the keeper's mirror reads its node's mempool again; the refill brings
-- back what the pool held before.
-- The first turn only notes the count.
noteRestarts :: Member n -> IO ()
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
-- between the read and the clearing.
--
-- Transactions are not put here: the mirror of the node's mempool
-- ("Haskoin.Store.Mirror.Run") puts each as it comes ('memberPut').
memberLoop :: (KnownNetwork n) => Member n -> IO a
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
            <*> readTVar m.synced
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
memberEvents :: Member n -> Bool -> (Int64 -> FleetEvent -> IO ()) -> IO a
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
-- is voted on by the recent blocks, in the step. Gives the tenure in which
-- the store may move the tip now, if it keeps and may (@moves@ of 'Haskoin.Store.Fleet.Pool.Decide.Turned').
--
-- Steps down, and declines to take the keeping, are logged, with why.
memberTurn :: Member n -> Maybe (BlockHash, F.Held) -> IO (Maybe Tenure)
memberTurn m best = do
  mine <- readTVarIO m.keeping
  held <- heldViews m.views
  recent <- readTVarIO m.recent
  blocks <- filterM main (filter (`elem` held) recent)
  -- where the first of the reported blocks stands, which the keeper moves
  -- the tip to ('keeperTarget'), and not a block imported since they were
  -- read: the rules judge the store by the block that the tip would go to
  newest <-
    maybe (Q.getBestBlock m.db) (return . Just) (listToMaybe blocks)
      >>= maybe (return Nothing) m.config.nodeWork
  seen <- fleetNext m.redis m.keys >>= mapM onMain
  fresh <- randomNumber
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
    Declined _ -> return Nothing
  -- said when it begins or its reason changes, not at every turn
  let refusal = case t.lease of
        Declined why -> Just why
        _ -> Nothing
  before <- atomically (swapTVar m.refusal refusal)
  when (refusal /= before) (mapM_ declined refusal)
  atomically $ do
    writeTVar m.keeping now
    writeTVar m.reported blocks
    writeTVar m.standing ((\(_, v, near) -> (v, near)) <$> t.standing)
  return (if t.moves then now else Nothing)
  where
    main h = maybe False (.main) <$> Q.getBlock m.db h
    onMain (bytes, next) = case decodeSmall bytes of
      Right h -> (bytes,) . maybe False (\bd -> bd.main && bd.height == next.height) <$> Q.getBlock m.db h
      Left _ -> return (bytes, False)
    declined = \case
      F.AtOnce ->
        m.config.note LevelDebug $
          "No store keeps the pool, and this one may not take the keeping: \
          \it would have to give it up at once"
      F.BelowLast ->
        m.config.note LevelInfo $
          "No store keeps the pool, and this one does not take the keeping: \
          \its newest block, or its node's best block, has less work than the block that the last keeper held next, \
          \or its node is behind the store. The fleet waits for a block of enough work, so that its tip does not go \
          \back. If that block is gone for good, delete the key "
            <> decodeUtf8 m.keys.prefix
            <> "fleet:next in Redis to let a store take the keeping"
    steppedDown = \case
      F.Outnumbered ->
        "This store gave up the keeping of the pool: more stores are in conflict with its node's best block \
        \than agree with it"
      F.Outpaced ->
        "This store gave up the keeping of the pool: every other store is two blocks or more past its node's \
        \best block"

-- | Say that this store took the keeping, in this new tenure. It is
-- called once for each tenure, from 'memberTurn', and only for a store
-- that the rules let take the keeping ('Haskoin.Store.Fleet.stepsDown').
keepingBegins :: Member n -> Tenure -> IO ()
keepingBegins m t =
  m.config.note LevelInfo ("This store takes the keeping of the pool, in tenure " <> decodeUtf8 t.word)

-- | Which rule of the keeper's next block makes the store unwell, if one
-- does ('Haskoin.Store.Fleet.ailment'), as its last report found it:
-- nothing while no keeper says a block.
memberAilment :: Member n -> STM (Maybe F.Ailment)
memberAilment m = (>>= uncurry F.ailment) <$> readTVar m.standing

-- | The block that the keeper moves the fleet tip to: its own newest
-- block, the first of its last report taken, if it has one. A store that
-- has not imported that block yet holds its requests until it has
-- ('memberAwaitTip'). This is the choice of the block alone; 'moveTip'
-- writes it, and the check in the same step
-- ('Haskoin.Store.Fleet.Pool.Decide.advance') asks Redis for the same.
keeperTarget :: Member n -> IO (Maybe ByteString)
keeperTarget m = fmap encode . listToMaybe <$> readTVarIO m.reported

-- | Move the fleet tip to the keeper's block (@keeperTarget@), if it is
-- another one, with what the blocks in between did to the pool, in one
-- commit ('fleetCommitTelling'), as the keeper of the pool under this
-- tenure: only the keeper moves the tip. Says whether it moved.
--
-- When the keeper cannot say what the blocks did, the pool is emptied, and
-- the keeper's mirror fills it again: no other
-- store moves the tip, so none would say it instead. So it is when the way
-- is too long: v'TooFar'.
--
-- When the block that the store reported is no longer on its main chain,
-- because the store moved its chain after it reported the block, the tip
-- stays until the next turn: v'Unsettled'.
moveTip :: (KnownNetwork n) => Member n -> Tenure -> IO Bool
moveTip m tenure = do
  seen <- fleetTip m.redis m.keys
  keeperTarget m >>= \case
    Just target | Just target /= seen -> moveWith seen target
    Just _ -> return False
    Nothing -> do
      m.config.note LevelDebug "Fleet tip not moved: this store reported no block"
      return False
  where
    moveWith seen target = do
      began <- getMonotonicTimeNSec
      collected <- collector
      tried <- newIORef []
      cleaned <- newIORef 0
      way <- case (traverse decodeSmall seen, decodeSmall target) of
        (Right from, Right to) -> wayBetween m.db from to
        _ -> return NoWay
      found <- getMonotonicTimeNSec
      let between = case way of
            Way b -> Just b
            _ -> Nothing
          path = maybe [] (map encode . (.path)) between
      moved <-
        case way of
          -- the store's chain moved since its report: not this turn
          Unsettled -> return Raced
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
            writeIORef cleaned removed
            return moved'
      ended <- getMonotonicTimeNSec
      removed <- readIORef cleaned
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
          -- long: reading the blocks from the database, the
          -- decision, which is gone through once for each time that Redis
          -- is asked, or Redis.
          parts =
            T.intercalate ", " $
              [ "over " <> shown (maybe 0 (length . (.pool.confirmed)) between) <> " transactions",
                "the blocks read in " <> ms began found <> " ms",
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
          forM_ (decodeSmall target) $ \to -> atomically $ do
            writeTVar m.tip (Just to)
            modifyTVar' m.started (fmap (startMoved ended to))
          case way of
            Way b
              | b.reorganised ->
                  m.config.note LevelInfo . mconcat $
                    [ "The fleet tip moved to ",
                      blockName target,
                      " over a reorganisation: what spent from the abandoned blocks left the shared mempool"
                    ]
            _ -> return ()
          -- transactions wait for as long as a move takes, so one that
          -- they notice is said, with where its time went.
          when (ended - began >= 1000000000) . m.config.note LevelInfo $
            "The fleet tip moved to " <> blockName target <> " in " <> took <> ": " <> parts
          atomically (writeTVar m.refused 0)
          return True
        _ -> do
          -- A move that is refused once is nothing: another store made
          -- it, or the store was not ready. Refused turn after turn, the
          -- store answers from an old block while its database goes on,
          -- and its health, which looks at the database, says that all
          -- is well.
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

-- | What the blocks between two tips did.
data Between = Between
  { -- | what they did to the pool
    pool :: !PoolChange,
    -- | whether blocks of the way to the first tip were abandoned: what
    -- spends from their transactions leaves the pool then, unless the new
    -- blocks confirm it; the mirror reads the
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
wayBetween :: forall n. (KnownNetwork n) => DatabaseReader n -> Maybe BlockHash -> BlockHash -> IO Way
wayBetween db from to = withSnapshotReader db $ \r -> do
  let -- the blocks from one that is not on the main chain back to it
      back :: Int -> BlockHash -> IO (Either Way ([BlockData n], BlockData n))
      back n h
        | n > farthest = return (Left TooFar)
        | otherwise =
            Q.getBlock r h >>= \case
              Nothing -> return (Left NoWay)
              Just bd
                | bd.main -> return (Right ([], bd))
                | otherwise -> fmap (\(bs, fork) -> (bd : bs, fork)) <$> back (n + 1) bd.header.prev
      -- the blocks of the main chain from a block down to above a height
      down :: Int -> BlockData n -> BlockData n -> IO (Either Way [BlockData n])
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
      return (Way Between {pool, reorganised = not (null abandoned), path})
    confirmedBy :: DatabaseReader n -> BlockData n -> IO [TxData n]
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
changeOfWay :: [TxHash] -> [Tx n] -> PoolChange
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
poolTx :: forall n. (KnownNetwork n) => Network n -> TxData n -> PoolTx
poolTx net td =
  PoolTx
    { txid = encode h,
      time,
      inputs = [encode op | op <- spent],
      body = encode (td :: TxData n) {block = MemRef time, deleted = False, spenders = IntMap.empty},
      entries =
        [PoolTouches (encode a) | a <- touched]
          <> [ PoolSpends (encode a) (encode i.outpoint) p.value.get
             | (k, i) <- zip [0 :: Int ..] td.tx.inputs,
               i.outpoint /= nullOutPoint,
               Just p <- [IntMap.lookup k td.prevs],
               Just a <- [address p.script]
             ]
          <> [ PoolPays (encode a) (encode (OutPoint h i)) o.value.get o.script
             | (i, o) <- zip [0 ..] td.tx.outputs,
               Just a <- [address o.script]
             ]
          -- the outputs that hold tokens, made and used up (CashTokens)
          <> [ PoolMakes (tokenOut (OutPoint h i) o.script t) {coins = Just (o.value.get, o.script)}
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
    -- ("Haskoin.Store.XPub.Tree")
    time = case td.block of
      MemRef t -> max 1 t
      BlockRef {} -> max 1 td.timestamp
    spent = [i.outpoint | i <- td.tx.inputs, i.outpoint /= nullOutPoint]
    address :: ByteString -> Maybe (Address n)
    address = eitherToMaybe . scriptToAddressBS
    tokenOut op s t =
      PoolTokenOut
        { address = encode <$> address s,
          output = encode op,
          category = encode t.category,
          amount = t.amount.get,
          nft = isJust t.nft,
          coins = Nothing
        }
    touched =
      nubOrd $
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
memberWriting :: Member n -> IO a -> IO a
memberWriting m = withMVar m.writing . const

-- | Take transactions of the pool out, with all that spends them, under
-- the keeper's tenure, as one write of the keeper ('memberWriting'):
-- those that left, or 'Nothing' when the store no longer keeps.
memberWithdraw :: Member n -> Tenure -> [TxHash] -> IO (Maybe [ByteString])
memberWithdraw m t hs = memberWriting m (poolWithdraw m.redis m.keys 32 t (map encode hs))

-- | Put transactions of the mempool of the node that the store follows in
-- the pool, for the mirror of that mempool ("Haskoin.Store.Mirror.Run"),
-- each with the time at which the store has it, and say what became of
-- each, in their order. Nothing is judged: the node took them, and the
-- pool takes what the keeper gives it
-- ('Haskoin.Store.Fleet.Pool.Write.writeAll').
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
-- a transaction of Redis.
memberPut :: (KnownNetwork n) => Member n -> Tenure -> [(UnixTime, Tx n)] -> IO [PutResult]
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
            nubOrd [p | Right (_, _, found) <- viewed, Left p <- found, not (HashMap.member p listed)]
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
                Q.getUnspent at (chainTx at) i.outpoint <&> \case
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
        missing -> Left (Orphaned (nubOrd missing))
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
-- means to it. The threads that call this run as long as the store.
memberPoolBody :: (KnownNetwork n) => Member n -> TxHash -> IO (Either TipMoved (Maybe (TxData n)))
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

-- | Wait until the store has a view of a block that a request found to be
-- the fleet tip, as it has once it imported the block: the keeper moved
-- the tip there before this store imported it. That happens at every
-- block to every store but the keeper: the keeper imports each block as
-- soon as its node has it, and moves the tip at its next turn, while the
-- others import the same block at their own pace. Whether the request may
-- be answered again: 'False' when the store is unwell by the rules of the
-- keeper's next block ('memberAilment'), in conflict with the keeper or
-- two blocks below it, so that the block may not come soon and the
-- request is better answered by another store. 'False' too while the
-- store's follower was not yet in sync with its node since the store
-- started ('noteSynced'): the store may be many blocks below the tip then,
-- as after a power loss, and it takes no turn that would say so.
--
-- It waits on events alone: the import, which takes the view; the
-- member's turn, which reads another tip from Redis; and the member's
-- vote. The request keeps its slot of the web server meanwhile, as a slow
-- request does, and the requests after it wait for the same block, or in
-- the line of the web server, by its usual rules. The wait is that of the
-- store's own import of one block, or as long as its node takes to hear
-- the block: a store one block below the keeper's next
-- block is well ('Haskoin.Store.Fleet.close'), and one whose node does not
-- hear the block holds its requests until the next block makes it two
-- below, and unwell. The web server's admission stays open meanwhile:
-- closing it would buy only that the requests in line did not count the
-- wait against their patience.
memberAwaitTip :: Member n -> ByteString -> IO Bool
memberAwaitTip m tip = case decodeSmall tip of
  Left _ -> return False
  Right block -> bracket enter leave $ \seen ->
    atomically $
      memberAilment m >>= \case
        Just _ -> return False
        Nothing -> do
          has <- hasView m.views block
          now <- readTVar m.tip
          synced <- readTVar m.synced
          if has || now /= seen
            then return True
            else if synced then retry else return False
  where
    enter = atomically (modifyTVar' m.awaiting (+ 1) >> readTVar m.tip)
    leave _ = atomically (modifyTVar' m.awaiting (subtract 1))

-- | Whether a request waits for the store to import the block of the
-- fleet tip ('memberAwaitTip'): what a test reads to know that one does.
memberAwaiting :: Member n -> STM Bool
memberAwaiting m = (> 0) <$> readTVar m.awaiting

-- | The fleet tip as Redis has it now, if there is one.
memberTip :: Member n -> IO (Maybe ByteString)
memberTip m = fleetTip m.redis m.keys

-- | Run an action with the database as it was at a block that is taken to
-- be the fleet tip, and the pool as it is at that tip, or give 'Nothing' if
-- the store has no view of that block. The action must do all its reading
-- before it returns.
--
-- The block need not be the tip any more: it can be the one that the
-- member read at its last turn, which saves a request the round trip of
-- asking first. The first read of the pool checks it, in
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
answeringAt ::
  (KnownNetwork n) =>
  Member n ->
  ByteString ->
  (DatabaseReader n -> PoolReads n -> IO () -> IO a) ->
  IO (Maybe a)
answeringAt m tip action = answeringWith m tip (\_ r pool confirm -> action r pool confirm)

-- | 'answeringAt', for an action that reads Redis by other ways than the
-- pool too: it is also given the state that it answers from, which those
-- reads take ('fleetQuery').
answeringWith ::
  (KnownNetwork n) =>
  Member n -> ByteString -> (Pin -> DatabaseReader n -> PoolReads n -> IO () -> IO a) -> IO (Maybe a)
answeringWith m tip action = answeringFrom m Nothing tip (\_ -> action)

-- | 'answeringWith', or, given a view of the pool in memory
-- ("Haskoin.Store.Fleet.PoolView"), at its tip and version: the request
-- asks Redis nothing to confirm them, and reads of the pool that the
-- view's sets say find nothing are answered without Redis ('viewedPool').
-- The tip must be the view's. The action is also given the block of the
-- tip.
--
-- Without a view, each read of Redis that takes a state raises the mark
-- of the store, so that no later request answers from an older view.
answeringFrom ::
  (KnownNetwork n) =>
  Member n ->
  Maybe PoolView ->
  ByteString ->
  (BlockHash -> Pin -> DatabaseReader n -> PoolReads n -> IO () -> IO a) ->
  IO (Maybe a)
answeringFrom m given tip action = case decodeSmall tip of
  Left _ -> return Nothing
  Right block -> withViewAt m.views block $ \r -> case given of
    Just v -> do
      pin <- pinAt tip (v.word, v.version)
      action block pin r (viewedPool v (redisPool m.db.net m.redis m.keys pin (return ()))) (return ())
    Nothing -> do
      -- whether a read of Redis since the request began found the tip
      -- there
      checked <- newIORef False
      pin <- newPinTelling tip (raiseMark m.viewing)
      -- a read of the pool that pinned its version found the tip too
      let confirm =
            readIORef checked >>= \case
              True -> return ()
              False ->
                readMVar pin.taken >>= \case
                  Just _ -> writeIORef checked True
                  Nothing ->
                    fleetState m.redis m.keys >>= \case
                      (Just now, word, version) | now == tip -> do
                        raiseMark m.viewing (word, version)
                        writeIORef checked True
                      _ -> throwIO TipMoved
      action block pin r (redisPool m.db.net m.redis m.keys pin (writeIORef checked True)) confirm

-------------------------------------------------------------------------------
-- Extended public keys
-------------------------------------------------------------------------------

-- | The queries of a request at the state that it answers from, with its
-- view and the pool: those of 'pooledRead', with the reads of the
-- histories, the unspent outputs and the balances of addresses and keys
-- answered by the join of a wallet, at once, by this store, whatever the
-- cache holds. None waits for another store or for a job.
--
-- * __Transactions__ of addresses and of a key: read one and read two
--   ('walletRead') for the newest pages, as many addresses as the offset
--   and the page, or every page with a number above the start; then the
--   join ('withJoin'), whose offset reads only entries, and ids read only
--   for the page shown ('groupRefs'), or the histories in hand if they are
--   short ('refsPast'). An offset of one key past its pool passes over
--   whole ranges of its tree (@rangesPast@).
-- * __Unspent outputs:__ the pages with coins, and the join of coins
--   ('coinSource'), or the coins in hand if they are few ('coinsPast').
-- * __The balances of a key__ come from every page; __its totals__ from
--   the roots and the pool alone, kept for the other reads of the key in
--   the request. The balances that a caller gives to a read of its
--   transactions or its unspent outputs are not used.
fleetQuery :: (KnownNetwork n) => Member n -> Pin -> DatabaseReader n -> PoolReads n -> IO (StoreRead n)
fleetQuery member pin reader pool = do
  kept <- newIORef HashMap.empty
  let !q = Asked {member, pin, reader, pool, kept}
  return $!
    (pooledRead reader pool)
      { getAddressTxs = \a -> txsOf q [] [a],
        getAddressesTxs = txsOf q [],
        getAddressUnspents = \a l -> map snd <$> coinsOf q [] [a] l,
        getAddressesUnspents = \as l -> map snd <$> coinsOf q [] as l,
        addressesTxPages = \size -> txPagesOf q size [],
        addressesUnspentPages = coinPagesFrom q (\_ u -> u) [],
        xPubBals = balancesOfKey q,
        xPubTotals = fmap (\t -> (t.summary, t.txs)) . totalsOfKey q,
        xPubTxs = \x _ -> txsOf q [x] [],
        xPubTxPages = \size x _ -> keyTxPages q size x,
        xPubUnspents = \x _ -> coinPagesFrom q (curry keyedCoin) [x] [],
        walletJoin = joinOf q,
        walletCoins = \xs as -> do
          w <- walletOf q T.Funded Nothing xs as
          coinSource reader Top 0 w.coinParts
      }

-- | What the queries of a request read from ('fleetQuery'), and the totals
-- of the keys that it read.
data Asked (n :: Net) = Asked
  { member :: !(Member n),
    pin :: !Pin,
    reader :: !(DatabaseReader n),
    -- | lazy: a request that reads nothing of the pool makes no record of
    -- its reads
    pool :: PoolReads n,
    kept :: !(IORef (HashMap XPubSpec KeyTotals))
  }

-- | A read of a wallet, which keeps the totals of a key read alone.
walletOf :: (KnownNetwork n) => Asked n -> T.Want -> Maybe Int -> [XPubSpec] -> [Address n] -> IO (Wallet n)
walletOf q want most xs as = do
  w <- walletRead q.member q.pin q.reader q.pool want most xs as
  case (xs, w.totals) of
    ([x], [t]) -> modifyIORef' q.kept (HashMap.insert x t)
    _ -> return ()
  return w

-- | The members of the join of transactions and what the pages of the keys
-- leave out, for a page from a start: one address alone has no tree to read
-- and no total.
joinMembers ::
  (KnownNetwork n) =>
  Asked n ->
  JoinStart ->
  Limits ->
  [XPubSpec] ->
  [Address n] ->
  IO ([Part n], [More n])
joinMembers q start limits xs as = case (xs, as) of
  ([], [a]) ->
    q.pool.postings most [a] >>= \case
      [found] -> return ([poolPart q.pool (a, Loose) found | inPool && not (null (snd found))] <> [loosePart a], [])
      _ -> throwIO (userError "Not one answer of the pool for one address")
  _ -> (\w -> (w.parts, w.more)) <$> walletOf q (T.Newest groups (numberAbove start)) most xs as
  where
    groups = pagesFor limits
    most = postingsFor start groups
    inPool = case start of
      FromNumber _ -> False
      _ -> True

-- | How many of the newest postings of the pool at each address a join reads
-- at first, given its start and the groups that it is read for and one more
-- ('andOneMore'). The groups from the newest are among as many of the newest
-- postings of each address. The merge has the posting after the one that it
-- gives in hand, so one more again keeps it from a second read. From a place
-- in the pool the postings above it are not known, so it reads them all; from
-- a number in the chain it shows none.
postingsFor :: JoinStart -> Int -> Maybe Int
postingsFor start n = case start of
  FromTop | n < maxBound -> Just (n + 1)
  FromNumber _ -> Just 1
  _ -> Nothing

-- | The transactions of keys and addresses.
txsOf :: (KnownNetwork n) => Asked n -> [XPubSpec] -> [Address n] -> Limits -> IO [TxRef]
txsOf q xs as limits = case (xs, as) of
  ([x], []) -> keyPast q x limits >>= maybe (joinedTxs q xs as limits) return
  _ -> joinedTxs q xs as limits

-- | The transactions of a key in pages ('txPagesOf'), or in hand when the
-- ranges of the key give them ('keyPast').
keyTxPages :: (KnownNetwork n) => Asked n -> Int -> XPubSpec -> Limits -> IO RefPages
keyTxPages q size x limits =
  keyPast q x limits >>= maybe (txPagesOf q size [x] [] limits) (return . RefLists . onePage)

-- | The transactions of a key after an offset, by its ranges, if they can
-- give them ('keyPastPool').
keyPast :: (KnownNetwork n) => Asked n -> XPubSpec -> Limits -> IO (Maybe [TxRef])
keyPast q x limits
  | isNothing limits.start && limits.offset > 0 && q.member.config.xpubCache =
      walletOf q (T.Newest 0 Nothing) (Just (fromIntegral limits.offset + 1)) [x] [] >>= keyPastPool q x limits
  | otherwise = return Nothing

-- | The transactions of a key after an offset that passes its pool and
-- goes into the chain, by its ranges: 'Nothing' if the key has members past
-- its cuts, whose entries the ranges do not count. The wallet has at least
-- one posting more than the offset of each address with so many, and so one
-- with postings left out is not past its pool.
keyPastPool :: (KnownNetwork n) => Asked n -> XPubSpec -> Limits -> Wallet n -> IO (Maybe [TxRef])
keyPastPool q x limits w = case w.trees of
  [k] | all (\p -> isHead p.history) w.parts -> do
    let pooled = length (nubOrd [(e.time, e.txid) | p <- w.parts, e <- p.posted])
        c = fromIntegral limits.offset - pooled
    if c <= 0 then return Nothing else rangesPast q.member q.pin q.reader x k (fromIntegral c) limits.limit
  _ -> return Nothing

-- | The transactions of keys and addresses, by the join of their
-- histories.
joinedTxs :: (KnownNetwork n) => Asked n -> [XPubSpec] -> [Address n] -> Limits -> IO [TxRef]
joinedTxs q xs as limits
  | null xs && null as = return []
  | otherwise =
      joinFrom q.reader q.pool limits.start >>= \case
        Nothing -> return []
        Just (_, start) -> do
          (parts, more) <- joinMembers q start limits xs as
          refsPast q.reader rowsInHand start (fromIntegral limits.offset) (fromIntegral limits.limit) parts more

-- | 'joinedTxs' in pages of so many: the join is read as the pages are asked
-- for, from the view that the request holds until it is answered; each page
-- reads its places and its ids by itself.
txPagesOf :: (KnownNetwork n) => Asked n -> Int -> [XPubSpec] -> [Address n] -> Limits -> IO RefPages
txPagesOf q size xs as limits
  | null xs && null as = return (RefLists (onePage []))
  | otherwise =
      joinFrom q.reader q.pool limits.start >>= \case
        Nothing -> return (RefLists (onePage []))
        Just (_, start) -> do
          (parts, more) <- joinMembers q start limits xs as
          case (parts, more) of
            -- one address in the chain alone: its history read page
            -- by page in strict loops, with no join
            ([p], []) | null p.posted && isNothing p.older -> do
              let from = case start of
                    FromNumber n -> Just n
                    _ -> Nothing
              RefArrays
                <$> Q.historyPages
                  q.reader
                  p.address
                  from
                  (fromIntegral limits.offset)
                  (fromIntegral limits.limit)
                  size
                  (Q.refPage q.reader)
            _ ->
              refPagesOf
                q.reader
                rowsInHand
                start
                (fromIntegral limits.offset)
                (fromIntegral limits.limit)
                size
                parts
                more

-- | The unspent outputs of keys and addresses, each with where its address
-- comes from.
coinsOf :: (KnownNetwork n) => Asked n -> [XPubSpec] -> [Address n] -> Limits -> IO [(Origin, Unspent n)]
coinsOf q xs as limits
  | null xs && null as = return []
  | otherwise =
      joinFrom q.reader q.pool limits.start >>= \case
        Nothing -> return []
        Just (from, _) -> do
          w <- walletOf q T.Funded Nothing xs as
          coinsPast q.reader rowsInHand from (fromIntegral limits.offset) (fromIntegral limits.limit) w.coinParts

-- | 'coinsOf' in pages, as 'txPagesOf', each made something of.
coinPagesFrom ::
  (KnownNetwork n) => Asked n -> (Origin -> Unspent n -> a) -> [XPubSpec] -> [Address n] -> Limits -> IO (Pages a)
coinPagesFrom q make xs as limits
  | null xs && null as = return (onePage [])
  | otherwise =
      joinFrom q.reader q.pool limits.start >>= \case
        Nothing -> return (onePage [])
        Just (from, _) -> do
          w <- walletOf q T.Funded Nothing xs as
          coinPagesOf
            q.reader
            rowsInHand
            from
            (fromIntegral limits.offset)
            (fromIntegral limits.limit)
            pageItems
            w.coinParts
            make

-- | The balances of a key, from every page of its tree.
balancesOfKey :: (KnownNetwork n) => Asked n -> XPubSpec -> IO [XPubBal n]
balancesOfKey q x =
  walletOf q T.EveryPage (Just 1) [x] [] >>= \w -> case w.balances of
    [bs] -> return bs
    _ -> throwIO (userError "Not one list of balances of a key")

-- | The totals of a key, those that the request kept if it read them.
totalsOfKey :: (KnownNetwork n) => Asked n -> XPubSpec -> IO KeyTotals
totalsOfKey q x =
  HashMap.lookup x <$> readIORef q.kept >>= \case
    Just t -> return t
    Nothing ->
      walletOf q (T.Newest 0 Nothing) (Just 1) [x] [] >>= \w -> case w.totals of
        [t] -> return t
        _ -> throwIO (userError "Not one total of a key")

-- | An unspent output of a key, with the path of its address.
keyedCoin :: (Origin, Unspent n) -> XPubUnspent n
keyedCoin = \case
  (OfKey _ c i, o) -> XPubUnspent {path = [c, i], unspent = o}
  (Loose, o) -> error ("An output of a key that is not of the key: " <> show o)

-- | The join of a wallet ('walletJoin').
joinOf ::
  (KnownNetwork n) =>
  Asked n ->
  [XPubSpec] ->
  [Address n] ->
  Maybe Start ->
  Maybe BlockHeight ->
  Word32 ->
  (WalletJoin n -> IO ()) ->
  IO ()
joinOf q xs as start stop hint action =
  joinFrom q.reader q.pool start >>= \case
    Nothing -> do
      w <- walletOf q (T.Newest 0 Nothing) (Just 1) xs as
      action (joined w (return ()))
    Just (_, js) -> do
      let wanted = andOneMore (fromIntegral hint)
      w <- walletOf q (T.Newest wanted (numberAbove js)) (postingsFor js wanted) xs as
      low <- mapM (\h -> fromMaybe maxBound <$> Q.startNumber q.reader (BlockRef h 0)) stop
      let down = maybe (awaitForever yield) (\n -> takeWhileC (atOrAbove n)) low
      let past = case (xs, as, js, stop) of
            ([x], [], FromTop, Nothing)
              | q.member.config.xpubCache ->
                  Just (rangesSkip q.member q.pin q.reader (\want -> walletOf q want (Just 1) [x] []) x hint)
            _ -> Nothing
      withJoin q.reader js 0 w.parts w.more (\c -> action (joined w (c .| down)) {past})
  where
    joined w c = WalletJoin {totals = w.totals, owned = w.owned, groups = c, refs = groupRefs q.reader, past = Nothing}
    atOrAbove n g = case g.at of
      ChainAt k -> k >= n
      PoolAt _ _ -> True

-- | The addresses that the pages of a key are read for: the offset and the
-- page, or all of them without a limit.
pagesFor :: Limits -> Int
pagesFor l = if l.limit == 0 then maxBound else andOneMore (fromIntegral l.offset + fromIntegral l.limit)

-- | A count and one more: the join reads the entry after the last group
-- shown to know that the group ended, which must not take it below the
-- bound of a key and so to a second read of its tree.
andOneMore :: Int -> Int
andOneMore n = if n == maxBound then n else n + 1

-- | The number that a join in the chain starts at, if it starts at one.
numberAbove :: JoinStart -> Maybe Word64
numberAbove = \case
  FromNumber n | n < maxBound -> Just n
  _ -> Nothing

-- | Read one of the trees of some keys (the index redesign, part 3): for
-- each key, at the block of the request, its root, the pages that a
-- t'Haskoin.Store.XPub.Tree.Want' asks for, with their bound ('Haskoin.Store.XPub.Tree.descend'), and
-- if @touch@, which of its addresses below a cut the pool's set of
-- addresses has and which of the loose addresses of the request are its
-- own. In the order of the keys. With @touch@ off, a read of more pages of
-- one key.
--
-- One call to the cache for all the keys. A key that it has at the block
-- is a hit. For one that it lacks, this store makes the tree and offers
-- it to the cache: from the tree of an earlier block of the chain, if the
-- cache has one near enough ('baseOf', 'Haskoin.Store.XPub.Tree.advance'),
-- and then reads it from the cache, which has the pages that the advance
-- did not change; or else from nothing
-- ('Haskoin.Store.XPub.Tree.buildFrom'), and reads it in memory. If the
-- cache lacks a node of the earlier tree when this store offers the new
-- one, the store advances again from a tree that the cache keeps, and
-- builds from nothing after @treeTries@. A tree that went from the cache
-- in between is built in memory from the view of the request: the same
-- tree, since a tree is a function of the key, the gaps and the block.
--
-- The cache of the trees is @xpubCache@: without
-- it, every tree is built here and read in memory.
--
-- A key with more addresses than the most of the reader ('maxAddrs') is
-- refused with 'xPubTooLarge', whatever the tree came from: a build from
-- nothing stops at the most ('Haskoin.Store.XPub.Tree.buildFrom'), and the cuts of any other
-- tree, from the cache or advanced by a block, are the addresses that its
-- scan reads.
xpubTrees ::
  (KnownNetwork n) =>
  Member n ->
  Pin ->
  DatabaseReader n ->
  T.Want ->
  Bool ->
  [Address n] ->
  [XPubSpec] ->
  IO [T.KeyRead n]
xpubTrees _ _ _ _ _ _ [] = return []
xpubTrees m pin r p touch loose xs =
  mapM sized =<< do
    found <-
      if m.config.xpubCache
        then T.treeWallet m.redis m.keys.prefix pin p touch ids loose
        else return [Right T.Found {written = [], keyRead = Nothing} | _ <- xs]
    -- the trees that the cache does not have are made together, on the
    -- cores that are free
    let missed = length [() | Right T.Found {keyRead = Nothing} <- found]
    concat <$> shared r.fan Grain {least = if missed > 1 then 1 else maxBound, size = 1} (mapM one) (zip3 xs ids found)
  where
    one = \case
      (_, _, Right T.Found {keyRead = Just k}) -> tally m (.hits) 1 >> return k
      (x, i, Right T.Found {written}) -> do
        tally m (.misses) 1
        xpubTree m pin r x i written >>= \case
          Just t -> treeRead m pin p touch loose t
          -- stored, advanced: the cache has the pages that it did not
          -- change; and if it dropped them since, a tree built here
          Nothing ->
            T.treeWallet m.redis m.keys.prefix pin p touch [i] loose >>= \case
              [Right T.Found {keyRead = Just k}] -> return k
              [Right _] ->
                xpubTree m pin r x i [] >>= maybe (fail "A tree built that is not") (treeRead m pin p touch loose)
              other -> throwIO (userError ("The tree of a key in the cache, " <> show i <> ": " <> show other))
      (_, i, Left e) -> throwIO (userError ("The tree of a key in the cache, " <> show i <> ": " <> e))
    ids = map (layerId r.initGap r.maxGap) xs
    sized k
      | r.maxAddrs > 0
          && toInteger k.root.external.cut + toInteger k.root.change.cut > toInteger r.maxAddrs =
          throwIO (xPubTooLarge r.maxAddrs)
      | otherwise = return k

-- | A wallet of a request as read one and read two give it (the index
-- redesign, part 4): for each key, its read of the tree and its totals;
-- the members of the join of its transactions and what the pages of each
-- key leave out; and what the pool does at each member that it touches.
data Wallet (n :: Net) = Wallet
  { -- | read one of each key, in the order of the keys
    trees :: ![T.KeyRead n],
    -- | the totals of each key, in the same order
    totals :: ![KeyTotals],
    -- | the balances of each key, in the same order, with the pool applied:
    -- those of the addresses of the pages read, and of those past the cuts
    -- that the scan reaches, in the order of the scan
    -- ('Haskoin.Store.Common.scanXPubBals'); with 'Haskoin.Store.XPub.Tree.EveryPage', all of the scan
    balances :: ![[XPubBal n]],
    -- | the members of the join ('Haskoin.Store.Database.Query.Pooled.withJoin')
    parts :: ![Part n],
    -- | for each key whose pages leave something out, the rest
    more :: ![More n],
    -- | the members of the join of unspent outputs that the pages of the
    -- keys hold, the loose addresses and those that the pool touches
    -- ('Haskoin.Store.Database.Query.Pooled.coinSource'); all of a key's are there only if read one was asked
    -- for all its pages, and the loose addresses only with 'Haskoin.Store.XPub.Tree.Funded';
    -- lazy, and an error in a wallet read with a limit of postings
    coinParts :: [CoinPart n],
    -- | the loose addresses that a key has, with their place: those below
    -- a cut, members of their key, not loose; and those past a cut that
    -- the scan reaches and that are used
    owned :: !(HashMap (Address n) Origin)
  }

-- | The transactions of the chain of a key after an offset into them, at
-- most a limit (0 for all), by the ranges of its root, or 'Nothing' if the
-- cache dropped a group of ranges that the answer needs.
--
-- Whole ranges are passed over by their counts. From the range where the
-- offset ends, each range is read whole and alone: the rows of its span
-- of the addresses of the pages that it marks, on all
-- cores, with no join; the rest of the offset passes over its numbers,
-- and older ranges are read until the limit is reached. A root without
-- ranges has them built here, by the whole history of the key (entries
-- alone), which answers too; they take the place of its root in the cache
-- ('T.treeRanges'). That is the only join of the whole history that an
-- offset makes (counted by the field @wholeJoins@ of a t'Member').
rangesPast ::
  (KnownNetwork n) =>
  Member n ->
  Pin ->
  DatabaseReader n ->
  XPubSpec ->
  T.KeyRead n ->
  Word64 ->
  Word32 ->
  IO (Maybe [TxRef])
rangesPast m pin r x k c limit = case k.root.ranges of
  T.NotBuilt -> Just <$> whole
  T.Built gs
    | c >= sum (map (fromIntegral . (.distinct)) gs) -> return (Just [])
    | otherwise -> case dropCounted (.distinct) c gs of
        (c1, g : older) ->
          rangeGroup m pin i g >>= \case
            Nothing -> return Nothing
            Just rs -> case dropCounted (.distinct) c1 rs of
              (c2, rs'@(_ : _)) -> do
                (ext, chg) <- keyAddressBytes m r x i k.root
                numbersFrom ext chg (fromIntegral c2) (fromIntegral limit) rs' older >>= \case
                  Nothing -> return Nothing
                  Just ns -> Just <$> groupRefs r [Group {at = ChainAt n, touches = []} | n <- ns]
              _ -> fail "A group of ranges whose counts do not add up"
        _ -> fail "Ranges whose counts do not add up"
  where
    i = layerId r.initGap r.maxGap x
    -- the numbers of ranges, newest first, past a skip and up to a limit
    -- (0 for all): each range read alone, the groups of older ones as the
    -- answer comes down to them
    numbersFrom ext chg skip n rs older = case rs of
      rg : rest -> do
        here <- rangeNumbers ext chg rg
        let taken = (if n == 0 then id else take n) (drop skip here)
        if n > 0 && length taken == n
          then return (Just taken)
          else fmap (taken <>) <$> numbersFrom ext chg 0 (if n == 0 then 0 else n - length taken) rest older
      [] -> case older of
        g : older' ->
          rangeGroup m pin i g >>= \case
            Just rs' -> numbersFrom ext chg skip n rs' older'
            Nothing -> return Nothing
        [] -> return (Just [])
    -- the numbers of one range, newest first: the rows of its span of the
    -- addresses that it marks, each of which has one, in a multi-get on
    -- each core ('onAllCores'), the keys made from the bytes of the address
    -- lists
    rangeNumbers ext chg rg = do
      let as = marked ext rg.external <> marked chg rg.change
      es <- concat <$> onAllCores 1 spanReadLeast (Q.getSpanEntries r rg.range) as
      return (Set.toDescList (Set.fromList [e.number | e <- concat es]))
    -- the bytes of the addresses of a chain at some indices
    marked bytes is =
      [ B.take width (B.drop (j * width) bytes)
      | j <- IntSet.toAscList is,
        (j + 1) * width <= B.length bytes
      ]
    width = fromIntegral k.root.width
    -- the history of every address of the key: the answer, and the
    -- ranges, written in the cache if it still has the root read
    whole = do
      (numbers, _) <- buildRanges m pin r x k
      let page = (if limit == 0 then id else take (fromIntegral limit)) (drop (fromIntegral c) numbers)
      groupRefs r [Group {at = ChainAt n, touches = []} | n <- page]

-- | Build the ranges of a key from the history of every address of it:
-- its numbers, newest first, and the groups of its ranges with their
-- bytes, written in the cache if it still has the root read. That is the
-- only join of the whole history that an offset makes (counted by the
-- field @wholeJoins@ of a t'Member').
buildRanges ::
  (KnownNetwork n) =>
  Member n ->
  Pin ->
  DatabaseReader n ->
  XPubSpec ->
  T.KeyRead n ->
  IO ([Word64], [(T.RangeGroup, ByteString)])
buildRanges m pin r x k = do
  atomicModifyIORef' m.wholeJoins (\w -> (w + 1, ()))
  (ext, chg) <- keyAddresses m r x i k.root
  hs <- Q.getEntriesFrom r 0 (ext <> chg)
  let placed = zip ([(0, j) | j <- [0 .. length ext - 1]] <> [(1, j) | j <- [0 .. length chg - 1]]) hs
      numbers = Set.toDescList (Set.fromList [e.number | (_, es) <- placed, e <- es])
      gs = T.groupsOf (T.rangesOf r.spanBits placed)
      old = k.root
      root = old {T.ranges = T.Built (map fst gs)}
  _ <- T.treeRanges m.redis m.keys.prefix i pin.tip (T.nameOf (T.encodeRoot old)) root [(g.name, b) | (g, b) <- gs]
  return (numbers, gs)
  where
    i = layerId r.initGap r.maxGap x

-- | The ranges of a group, or 'Nothing' if the cache dropped it.
rangeGroup :: Member n -> Pin -> ByteString -> T.RangeGroup -> IO (Maybe [T.Range])
rangeGroup m pin i g =
  T.treePages m.redis m.keys.prefix i pin.tip [g.name] >>= \case
    Just [bytes] -> case T.decodeGroup bytes of
      Left e -> fail ("A group of ranges in the cache: " <> e)
      Right rs -> return (Just rs)
    _ -> return Nothing

-- | The groups of the chain of a key after an offset, the whole ranges of
-- its tree passed over by how many each has, as @past@ of a t'WalletJoin',
-- given to an action: 'Nothing' if the key has members past its cuts, whose entries
-- the ranges do not count, or the cache dropped a group of ranges. A root
-- without ranges has them built ('buildRanges'). The join starts at the
-- newest number of the first range not passed over, read for about so
-- many groups.
rangesSkip ::
  (KnownNetwork n) =>
  Member n ->
  Pin ->
  DatabaseReader n ->
  (T.Want -> IO (Wallet n)) ->
  XPubSpec ->
  Word32 ->
  Word64 ->
  (Maybe (Skipped n) -> IO ()) ->
  IO ()
rangesSkip m pin r wallet x hint c0 action = do
  w0 <- wallet (T.Newest 0 Nothing)
  case w0.trees of
    [k] | all (\p -> isHead p.history) w0.parts -> do
      (gs, held) <- case k.root.ranges of
        T.NotBuilt -> do
          (_, made) <- buildRanges m pin r x k
          return (map fst made, HashMap.fromList [(g.name, b) | (g, b) <- made])
        T.Built gs -> return (gs, HashMap.empty)
      groups held c0 0 gs
    _ -> action Nothing
  where
    i = layerId r.initGap r.maxGap x
    groups held c net = \case
      [] -> action (Just Skipped {left = c, net, groups = return ()})
      g : older
        | n <= c -> groups held (c - n) (net + g.net) older
        | otherwise -> do
            rs <- case HashMap.lookup g.name held of
              Just bytes -> either (fail . ("A group of ranges: " <>)) (return . Just) (T.decodeGroup bytes)
              Nothing -> rangeGroup m pin i g
            maybe (action Nothing) (ranges held c net older) rs
        where
          n = fromIntegral g.distinct
    ranges held c net older = \case
      [] -> groups held c net older
      x' : rest
        | n <= c -> ranges held (c - n) (net + x'.net) older rest
        | otherwise -> do
            w <- wallet (T.Newest (fromIntegral hint + 1) (Just top))
            withJoin r (FromNumber top) 0 w.parts w.more $ \g ->
              action (Just Skipped {left = c, net, groups = g})
        where
          n = fromIntegral x'.distinct
          top = ((fromIntegral x'.range + 1) `shiftL` r.spanBits) - 1

-- | Fewest addresses of a range worth a multi-get on a core of their own
-- ('rangesPast'): a page of the tree is 64.
spanReadLeast :: Int
spanReadLeast = 512

-- | Pass over whole items of a list, newest first, by their counts: what
-- is left of the count and the items from the one where it ends.
dropCounted :: (a -> Word32) -> Word64 -> [a] -> (Word64, [a])
dropCounted f c (a : as)
  | c >= fromIntegral (f a) = dropCounted f (c - fromIntegral (f a)) as
dropCounted _ c as = (c, as)

-- | The addresses of a key up to the cuts of a root: from this store's
-- memory, or the cache, or derived, kept in memory for the next request.
keyAddresses ::
  (KnownNetwork n) =>
  Member n ->
  DatabaseReader n ->
  XPubSpec ->
  ByteString ->
  T.Root ->
  IO ([Address n], [Address n])
keyAddresses m r x i root = do
  (e, c) <- keyAddressBytes m r x i root
  either (fail . ("The address lists of a key: " <>)) return $
    (,) <$> T.decodeAddresses root.width e <*> T.decodeAddresses root.width c

-- | The address lists of a key up to the cuts of a root, as their bytes
-- ('T.addressList'), from where 'keyAddresses' gets them: those that this
-- store holds, made by it, are not decoded again.
keyAddressBytes ::
  forall n.
  (KnownNetwork n) =>
  Member n ->
  DatabaseReader n ->
  XPubSpec ->
  ByteString ->
  T.Root ->
  IO (ByteString, ByteString)
keyAddressBytes m r x i root = do
  held <- T.addrListGet m.addrLists i
  case held of
    Just ls | enough ls -> return (cut ls)
    _ -> do
      stored <- if m.config.xpubCache then Just <$> T.treeAddresses m.redis m.keys.prefix i else return Nothing
      ls <- case stored of
        Just ls | enough ls && valid ls -> return (cut ls)
        _ -> do
          Derived e c <- derivedAddrs r x
          return (cut (T.addressList (map snd e), T.addressList (map snd c)))
      T.addrListPut m.addrLists i ls
      return ls
  where
    w = fromIntegral root.width
    cuts = (fromIntegral root.external.cut * w, fromIntegral root.change.cut * w)
    valid (e, c) = isRight (T.decodeAddresses @n root.width e) && isRight (T.decodeAddresses @n root.width c)
    enough (e, c) = B.length e >= fst cuts && B.length c >= snd cuts
    cut (e, c) = (B.take (fst cuts) e, B.take (snd cuts) c)

-- | Read a wallet of keys and loose addresses at the state of a request,
-- with the pages of each key that a t'Haskoin.Store.XPub.Tree.Want' asks for: read one of every
-- key and read two of every address that the pool touches and every loose
-- one, at most two calls to Redis for any number of keys and addresses
-- (besides the tip and the pin). Read two comes from the pool of the
-- request, so with a view of the pool in memory it asks Redis only for the
-- addresses that the view may hold ('answeringFrom'). A loose address that
-- a key has below a cut is that key's member.
--
-- Of each address it reads the newest postings of the pool, at most so many;
-- the join reads the others if it comes to them. The unspent outputs need
-- every posting, so a read with a limit has none ('coinParts').
--
-- The totals of a key are its root sums with what the pool does at its
-- addresses below a cut. A posting of the pool at an address of the last
-- gap of a chain makes the scan go on past the cut, for this request only
-- (as @layered@ does): the balances past it are then read with the pool,
-- and the addresses that the pool uses there join as members.
walletRead ::
  (KnownNetwork n) =>
  Member n ->
  Pin ->
  DatabaseReader n ->
  PoolReads n ->
  T.Want ->
  Maybe Int ->
  [XPubSpec] ->
  [Address n] ->
  IO (Wallet n)
walletRead m pin r pool p most xs loose0 = do
  let loose1 = nubOrd loose0
  keyReads <- xpubTrees m pin r p True loose1 xs
  let owned = HashMap.fromList [(a, OfKey ki c i) | (ki, k) <- zip [0 ..] keyReads, (a, c, i) <- k.loose]
      pooled = nubOrd [(a, OfKey ki c i) | (ki, k) <- zip [0 ..] keyReads, (c, i, a) <- k.pooled]
      loose = [a | a <- loose1, not (HashMap.member a owned)]
      asked = pooled <> [(a, Loose) | a <- loose]
  -- the first addresses past the cuts that the scan reaches go in read two
  -- as well: the scan goes on past them only in a rare case
  reached <- concat <$> mapM (uncurry reach) (zip xs keyReads)
  let two = nubOrd ([a | (a, _) <- asked] <> reached)
  sums <- pool.postings most two
  let found = HashMap.fromList (zip two sums)
  scanned <- forM (zip3 [0 ..] xs keyReads) $ \(ki, x, k) -> extension ki x k found
  let extended = map (filter (\(_, _, b) -> not (nullBalance b))) scanned
      extAddrs = [a | (a, _, _) <- concat extended]
      missing = nubOrd [a | a <- extAddrs, not (HashMap.member a found)]
  further <- if null missing then return [] else pool.postings most missing
  let found' = HashMap.union found (HashMap.fromList (zip missing further))
      later = [fromMaybe (Nothing, []) (HashMap.lookup a found') | a <- extAddrs]
  let byKey =
        [ [(a, o, b, s) | ((a, o, b), s) <- zip ext ss]
        | (ext, ss) <- zip extended (splitPlaces (map length extended) later)
        ]
      totals = [keyTotals k found e | (k, e) <- zip keyReads byKey]
      withPool b = maybe b (applySummary b) (HashMap.lookup b.address found >>= fst)
      balances =
        [ sortOn
            (.path)
            ( [ XPubBal {path = [pg.chain, i], balance = withPool sl.balance}
              | pg <- k.pages,
                (i, sl) <- zip [pg.first ..] pg.slots
              ]
                <> [XPubBal {path = [c, i], balance = b} | (_, OfKey _ c i, b) <- ext]
            )
        | (k, ext) <- zip keyReads scanned
        ]
      -- the addresses that read two asked for, with their postings; and
      -- those past the cuts, with their history in the chain too
      poolParts =
        [ poolPart pool member s
        | (member, s) <- zip asked sums,
          not (null (snd s))
        ]
          <> [ (poolPart pool (a, o) s) {history = NoHead}
             | (a, o, _, s) <- concat byKey
             ]
      chainParts = concat [concatMap (pageParts ki) k.pages | (ki, k) <- zip [0 ..] keyReads]
      more =
        [ More {bound = b, next = moreOf ki x (map pageKey k.pages) p b}
        | (ki, x, k) <- zip3 [0 ..] xs keyReads,
          Just b <- [k.bound]
        ]
      chainBals = HashMap.fromList [(s.balance.address, s.balance) | k <- keyReads, pg <- k.pages, s <- pg.slots]
      chainNewest =
        HashMap.fromList
          [(s.balance.address, e.number) | k <- keyReads, pg <- k.pages, s <- pg.slots, e <- take 1 s.entries]
  -- the join of transactions reads what it needs of the loose addresses by
  -- itself; only the coins need their balances here
  looseBals <- if p == T.Funded then Q.getBalances r loose else return []
  let coinOf (a, o, chain, (_, ps)) = coinPart a o chain (HashMap.lookup a chainNewest) ps
      coins =
        filter
          (\c -> c.chain /= Just 0 || not (null c.made))
          ( map
              coinOf
              ( [ (a, o, Just (maybe 0 (.utxo) (HashMap.lookup a chainBals)), s)
                | ((a, o), s) <- zip pooled sums
                ]
                  -- past the cuts, the chain's balance is not at hand: its
                  -- outputs are read, rare as these addresses are
                  <> [(a, o, Nothing, s) | (a, o, _, s) <- concat byKey]
                  <> [ (a, Loose, Just b.utxo, fromMaybe (Nothing, []) (HashMap.lookup a found))
                     | (a, b) <- zip loose looseBals
                     ]
              )
              <> [ CoinPart
                     { address = s.balance.address,
                       origin = OfKey ki pg.chain i,
                       made = [],
                       spentByPool = [],
                       chain = Just s.balance.utxo,
                       newest = (.number) <$> listToMaybe s.entries
                     }
                 | (ki, k) <- zip [0 ..] keyReads,
                   pg <- k.pages,
                   (i, s) <- zip [pg.first ..] pg.slots,
                   s.balance.utxo > 0,
                   not (HashMap.member s.balance.address pooledSet)
                 ]
          )
      pooledSet = HashMap.fromList [(a, ()) | (a, _) <- pooled]
  return
    Wallet
      { trees = keyReads,
        totals,
        balances,
        parts = poolParts <> chainParts <> map loosePart loose,
        more,
        coinParts = if isJust most then error "The coins of a wallet read with a limit of postings" else coins,
        owned =
          HashMap.union
            owned
            (HashMap.fromList [(a, o) | (a, o, _, _) <- concat byKey, a `elem` loose])
      }
  where
    splitPlaces [] _ = []
    splitPlaces (n : ns) xs' = let (a, b) = splitAt n xs' in a : splitPlaces ns b
    pageKey pg = (pg.chain, pg.first)
    pageParts ki pg =
      [ Part
          { address = s.balance.address,
            origin = OfKey ki pg.chain i,
            posted = [],
            older = Nothing,
            history = Head s.balance.txs s.entries
          }
      | (i, s) <- zip [pg.first ..] pg.slots,
        s.balance.txs > 0
      ]
    -- the next pages of a key, below the bound of the read before, for
    -- twice as many addresses: the script passes over the pages above the
    -- bound unread, and of those at it (a tie), the join keeps the ones it
    -- has not opened
    moreOf ki x seen w b = do
      let n' = case w of
            T.Newest n start -> T.Below (2 * max 1 n) start b
            T.Below n start _ -> T.Below (2 * max 1 n) start b
            other -> other
      k <-
        xpubTrees m pin r n' False [] [x] >>= \case
          [k] -> return k
          _ -> throwIO (userError "Not one read of the tree of a key")
      let fresh = [pg | pg <- k.pages, pageKey pg `notElem` seen]
      return
        ( concatMap (pageParts ki) fresh,
          (\b' -> More {bound = b', next = moreOf ki x (seen <> map pageKey fresh) n' b'}) <$> k.bound
        )
    -- the addresses past the cuts of a key that a scan from the pool's uses
    -- that read one gives reaches, without going on from what it finds there
    reach x k = do
      Derived ext chg <- derivedAddrs r x
      let lastOf c t = foldl (\u i -> Just (maybe i (max i) u)) (T.chainSummary t).lastUsed (pooledAt c)
          pooledAt c = [i | (c', i, _) <- k.pooled, c' == c]
          range c ds t =
            let end = maybe (if c == 0 then r.initGap else r.maxGap) (\u -> u + 1 + r.maxGap) (lastOf c t)
             in if end <= t.cut then [] else map snd (take (fromIntegral (end - t.cut)) (drop (fromIntegral t.cut) ds))
          used =
            (T.chainSummary k.root.external).txs > 0
              || (T.chainSummary k.root.change).txs > 0
              || not (null k.pooled)
      return (if used then range 0 ext k.root.external <> range 1 chg k.root.change else [])
    -- the addresses past the cuts of a key that the scan reaches because
    -- the pool uses addresses of the last gap, with their balances and the
    -- pool applied, the unused ones too; the pool's summaries of those that
    -- read two had, and of the others read from the pool
    extension ki x k found = do
      Derived ext chg <- derivedAddrs r x
      let poolTxs a = maybe 0 (.txs) (HashMap.lookup a found >>= fst)
          usedBy c = [i | (c', i, a) <- k.pooled, c' == c, poolTxs a > 0]
          chainUsed = (T.chainSummary k.root.external).txs > 0 || (T.chainSummary k.root.change).txs > 0
          poolUsed = not (null (usedBy 0 <> usedBy 1))
          go c ds cut newest acc =
            let end = maybe (if c == 0 then r.initGap else r.maxGap) (\u -> u + 1 + r.maxGap) newest
             in if end <= cut
                  then return acc
                  else do
                    let these = take (fromIntegral (end - cut)) (drop (fromIntegral cut) ds)
                    bals <- balancesWith found (map snd these)
                    let used = [(i, a, b) | ((i, a), b) <- zip these bals, not (nullBalance b)]
                        newest' = foldl (\u (i, _, _) -> Just (maybe i (max i) u)) newest used
                    go c ds end newest' (acc <> [(a, OfKey ki c i, b) | ((i, a), b) <- zip these bals])
          lastOf c t = foldl (\u i -> Just (maybe i (max i) u)) (T.chainSummary t).lastUsed (usedBy c)
      if not (chainUsed || poolUsed)
        then return []
        else do
          e <- go 0 ext k.root.external.cut (lastOf 0 k.root.external) []
          c <- go 1 chg k.root.change.cut (lastOf 1 k.root.change) []
          return (e <> c)
    balancesWith found as = do
      chain <- Q.getBalances r as
      let missing = [a | a <- as, not (HashMap.member a found)]
      others <-
        if null missing
          then return HashMap.empty
          else HashMap.fromList . zip missing <$> pool.summaries missing
      let summaryOf a = maybe (join (HashMap.lookup a others)) fst (HashMap.lookup a found)
      return (zipWith (\c a -> maybe c (applySummary c) (summaryOf a)) chain as)
    keyTotals k found extra =
      let ext = T.chainSummary k.root.external
          chg = T.chainSummary k.root.change
          mine = [(c, i, s) | (c, i, a) <- k.pooled, Just s <- [HashMap.lookup a found >>= fst]]
          pick f = sum (map (\(_, _, s) -> f s) mine)
          extraSum f = sum (map (f . snd) extraB)
          extraB = [(o, b) | (_, o, b, _) <- extra]
          lastOf c t =
            case maybeToList (T.chainSummary t).lastUsed
              <> [i | (c', i, s) <- mine, c' == c, s.txs > 0]
              <> [i | (OfKey _ c' i, _) <- extraB, c' == c] of
              [] -> Nothing
              is -> Just (maximum is)
          indexOf c t = fromMaybe 0 (lastOf c t)
       in KeyTotals
            { summary =
                XPubSummary
                  { confirmed =
                      Satoshi
                        (ext.confirmed + chg.confirmed - pick (\s -> s.spent - s.both) + extraSum (.confirmed.get)),
                    unconfirmed = Satoshi (pick (\s -> s.paid - s.both) + sum [b.unconfirmed.get | (_, b) <- extraB]),
                    received =
                      Satoshi
                        ( ext.received
                            + sum [s.paid | (0, _, s) <- mine]
                            + sum [b.received.get | (OfKey _ 0 _, b) <- extraB]
                        ),
                    utxo =
                      ext.utxo
                        + chg.utxo
                        + pick (\s -> s.paidCount - s.bothCount)
                        - pick (\s -> s.spentCount - s.bothCount)
                        + sum [b.utxo | (_, b) <- extraB],
                    external = indexOf 0 k.root.external,
                    change = indexOf 1 k.root.change
                  },
              txs = ext.txs + chg.txs + pick (.txs) + sum [b.txs | (_, b) <- extraB],
              lastExternal = lastOf 0 k.root.external,
              lastChange = lastOf 1 k.root.change
            }
    -- the coins of a member from its postings: the outputs that the pool
    -- pays to it and does not spend, and those of the chain that it spends
    coinPart a o chain newest ps =
      let outOf b = either (error . ("An output of a posting that does not read: " <>)) id (decodeSmall b)
          spentHere = HashSet.fromList [outOf ob | q <- ps, PoolSpends _ ob _ <- q.entries]
          made =
            [ Unspent {block = MemRef q.time, outpoint = op, value = Satoshi v, script = s, address = Just a}
            | q <- ps,
              PoolPays _ ob v s <- q.entries,
              let op = outOf ob,
              not (HashSet.member op spentHere)
            ]
          paidSet = HashSet.fromList [outOf ob | q <- ps, PoolPays _ ob _ _ <- q.entries]
       in CoinPart
            { address = a,
              origin = o,
              made = sortOn (Down . unspentKey) made,
              spentByPool = [op | op <- HashSet.toList spentHere, not (HashSet.member op paidSet)],
              chain,
              newest
            }

-- | The member of a join for what the pool does at an address.
-- The summary of the address counts its transactions, one for each posting:
-- if there are more than were read, the join reads them all when it comes to
-- them, at the same version of the pool.
poolPart :: PoolReads n -> (Address n, Origin) -> (Maybe MemSummary, [L.Posting]) -> Part n
poolPart pool (a, o) (s, ps) =
  Part {address = a, origin = o, posted = map posted ps, older, history = Head 0 []}
  where
    given = length ps
    older
      | maybe 0 (.txs) s > fromIntegral given = Just (pool.postings Nothing [a] >>= rest)
      | otherwise = Nothing
    rest = \case
      [(_, qs)] -> return (map posted (drop given qs))
      _ -> throwIO (userError "Not one answer of the pool for one address")

-- | The member of a join for the history of a loose address in the chain.
loosePart :: Address n -> Part n
loosePart a = Part {address = a, origin = Loose, posted = [], older = Nothing, history = NoHead}

-- | What a transaction of the pool does at an address, from its posting.
posted :: L.Posting -> Posted
posted q =
  Posted
    { time = q.time,
      txid = either (error . ("A posting of the pool with an id that does not read: " <>)) id (decodeSmall q.txid),
      paid = sum [v | PoolPays _ _ v _ <- q.entries],
      spent = sum [v | PoolSpends _ _ v <- q.entries]
    }

-- | How many times a store offers the tree of a key that it advanced
-- before it builds the tree from nothing: an offer fails only when the
-- cache dropped a node of the earlier tree in between.
treeTries :: Int
treeTries = 3

-- | The bytes that a store keeps of address lists of keys (t'Haskoin.Store.XPub.Tree.AddrLists').
addrListBytes :: Int
addrListBytes = 64 * 1024 * 1024

-- | Read one of a tree made in memory, as the script reads one in the
-- cache.
treeRead :: (KnownNetwork n) => Member n -> Pin -> T.Want -> Bool -> [Address n] -> T.Tree n -> IO (T.KeyRead n)
treeRead m pin p touch loose t = do
  got <- T.descend (return . (`HashMap.lookup` t.fields)) list p t.root
  (pages, bound) <- either (\e -> fail ("A tree made in memory: " <> e)) return got
  let below = [(c, i, a) | (c, as) <- [(0, t.external), (1, t.change)], (i, a) <- zip [0 ..] as]
      asked = HashSet.fromList loose
  touched <- if touch then poolTouched m.redis m.keys 32 pin [encodeSmall a | (_, _, a) <- below] else return []
  return
    T.KeyRead
      { root = t.root,
        pages,
        bound,
        pooled = [b | (b, True) <- zip below touched],
        loose = if touch then [(a, c, i) | (c, i, a) <- below, HashSet.member a asked] else []
      }
  where
    list c start n = take n (drop (fromIntegral start) (if c == 0 then t.external else t.change))

-- | The tree of a key at the block of a request, made here and offered to
-- the cache, given the blocks whose trees the cache keeps: 'Nothing' if
-- the store advanced it and the cache took it, for the store has only the
-- pages that it changed; the whole tree if it built it from nothing.
xpubTree ::
  forall n.
  (KnownNetwork n) =>
  Member n ->
  Pin ->
  DatabaseReader n ->
  XPubSpec ->
  ByteString ->
  [Written] ->
  IO (Maybe (T.Tree n))
xpubTree m pin r x i written0 = do
  block <- pinnedBlock r pin
  let hash = headerHash block.header
  Derived ext0 chg0 <- derivedAddrs r x
  -- the address lists: from memory, or the cache, and the rest derived
  held <- T.addrListGet m.addrLists i
  stored <- case held of
    Just ls -> return ls
    Nothing | m.config.xpubCache -> T.treeAddresses m.redis m.keys.prefix i
    Nothing -> return (B.empty, B.empty)
  width <- case ext0 of
    (_, a) : _ -> return (fromIntegral (B.length (encodeSmall a)))
    [] -> fail "A key whose addresses the store cannot derive"
  (known0, known1) <-
    either (\e -> fail ("Address lists in the cache: " <> e)) return $
      (,) <$> T.decodeAddresses width (fst stored) <*> T.decodeAddresses width (snd stored)
  let extAs = known0 <> drop (length known0) (indexed ext0)
      chgAs = known1 <> drop (length known1) (indexed chg0)
      offer o =
        if m.config.xpubCache
          then T.treePut m.redis m.keys.prefix i layersKept layerExpiry block.height pin.tip o
          else return T.Stored
      fresh = do
        t <-
          T.buildFrom
            (Q.getBalances r)
            (Q.getEntryHeads r 2)
            r.initGap
            r.maxGap
            r.maxAddrs
            (zip [0 ..] extAs)
            (zip [0 ..] chgAs)
            >>= maybe (throwIO (xPubTooLarge r.maxAddrs)) (either (\e -> fail ("The tree of a key: " <> e)) return)
        _ <- offer (T.offerAll t)
        T.addrListPut m.addrLists i (T.addressList t.external, T.addressList t.change)
        return (Just t)
      from :: Int -> [Written] -> IO (Maybe (T.Tree n))
      from tries written = do
        mbase <-
          if m.config.xpubCache && tries > 0
            then baseOf m.steps r hash block.height written
            else return Nothing
        made <- maybe (return Nothing) (advanceFrom extAs chgAs) mbase
        case made of
          Nothing -> fresh
          Just o -> do
            tally m (.advanced) 1
            offer o >>= \case
              T.Missing written' -> from (tries - 1) written'
              T.Refused _ -> fresh
              T.Stored -> do
                T.addrListPut m.addrLists i (T.addressList o.tree.external, T.addressList o.tree.change)
                return Nothing
  from treeTries written0
  where
    -- an address list as derived, with an index for each place: a key
    -- with an index that has no address cannot be read by its tree
    indexed ds =
      [ if i' == j then a else error "A key with an index that has no address"
      | ((i', a), j) <- zip ds [0 :: Word32 ..]
      ]
    -- the offer of the tree advanced from that of a base block, or
    -- 'Nothing' if the cache dropped a part of the earlier tree
    advanceFrom extAs chgAs b =
      T.treeNodes m.redis m.keys.prefix i b.block >>= \case
        Nothing -> return Nothing
        Just (rootName, fields) -> case T.oldOf rootName fields of
          Left _ -> return Nothing
          Right old -> do
            next <- nextNumber b.block
            either (const Nothing) Just
              <$> T.advance
                r.initGap
                r.maxGap
                (`HashSet.member` b.touched)
                (Q.getBalances r)
                (Q.getEntryHeads r 2)
                (T.treePages m.redis m.keys.prefix i b.block)
                T.Upkeep {bits = r.spanBits, from = next, entriesFrom = Q.getEntriesFrom r}
                extAs
                chgAs
                old
    -- the number of the first transaction after a block of the chain
    nextNumber bytes = case decodeSmall bytes of
      Left e -> fail ("A base block that is not a hash: " <> e)
      Right h ->
        Q.getBlockHead r h >>= \case
          Just bh -> return (bh.first + fromIntegral bh.count)
          Nothing -> fail ("A base block that the database does not have: " <> show (h :: BlockHash))

-- | The block that a request answers from, in its view of the database.
pinnedBlock :: DatabaseReader n -> Pin -> IO (BlockData n)
pinnedBlock r pin = case decodeSmall pin.tip of
  Left e -> fail ("A pinned block that is not a hash: " <> e)
  Right hash ->
    Q.getBlock r hash >>= \case
      Just b -> return b
      Nothing -> fail ("A pinned block that the database does not have: " <> show (hash :: BlockHash))

-- | A block as a log names it.
blockName :: ByteString -> Text
blockName bytes = either (const "?") blockHashToHex (decodeSmall bytes :: Either String BlockHash)

shown :: (Show a) => a -> Text
shown = T.pack . show

-- | Transactions of the pool at the version of a pin, each as the pool
-- keeps it, or 'Nothing' if the pool does not have it there, without
-- what spends their outputs: what a put needs of the parents that it
-- spends from, and a reading of the mirror of what each spends from. The
-- @bodies@ of @redisPool@ read the spenders too, which a put does not need.
poolRecords :: (KnownNetwork n) => Network n -> R.Connection -> FleetKeys -> Pin -> [TxHash] -> IO [Maybe (TxData n)]
poolRecords _ _ _ _ [] = return []
poolRecords net conn keys pin hs =
  map (txRecord net) <$> poolRead conn keys 32 pin "records" [B.concat (map encodeSmall hs)]

-- | Of these transactions, whether the pool has each at the version of a
-- pin.
poolLiving :: R.Connection -> FleetKeys -> Pin -> [TxHash] -> IO [Bool]
poolLiving _ _ _ [] = return []
poolLiving conn keys pin hs =
  map (not . B.null) <$> poolRead conn keys 32 pin "living" [B.concat (map encodeSmall hs)]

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
-- such rule.
txRecord :: forall n. (KnownNetwork n) => Network n -> ByteString -> Maybe (TxData n)
txRecord net bytes
  | B.null bytes = Nothing
  | otherwise = case L.readRecord "" bytes >>= decodeSmall . (.body) of
      Right td -> Just (td :: TxData n) {rbf = net.chain == Bitcoin}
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
redisPool :: forall n. (KnownNetwork n) => Network n -> R.Connection -> FleetKeys -> Pin -> IO () -> PoolReads n
redisPool net conn keys pin checked =
  PoolReads
    { summaries = \as -> folds "a" "s" L.summarise (map encodeSmall as),
      postings = \most as -> poolWallet conn keys 32 pin (maybe 0 (max 1) most) (map encodeSmall as) <* checked,
      addressTxs = \a start n -> map listed <$> range "a" (encodeSmall a) (stamped start) n,
      addressOuts = \a start n ->
        outs "a" (encodeSmall a) start n L.paidOutputs (\_ -> Just a),
      spentOutputs = \_ ps -> map isJust <$> spenders ps,
      bodies = \hs -> case hs of
        [] -> return []
        _ -> transactions <$> ask "bodies" [B.concat (map encodeSmall hs)],
      spenders = spenders,
      page = \after n ->
        map (either error id . decodeSmall) . concatMap (pieces 32)
          <$> ask "page" [maybe "" encodeSmall after, num n],
      startingWith = \start ->
        rights . map decodeSmall <$> ask "ids" [runPut (putBE (fst start) >> putBE (snd start))],
      addressTokens = \a -> do
        totals <- concat <$> folds "a" "t" (L.tokenTotals (Just . (.category))) [encodeSmall a]
        return [(c, t) | (m, t) <- totals, Right c <- [decodeSmall m]],
      categoryHolders = \c -> do
        totals <- concat <$> folds "c" "h" (L.tokenTotals (.address)) [encodeSmall c]
        return [(a, t) | (m, t) <- totals, Right a <- [decodeSmall m]],
      categorySummary = \c ->
        folds "c" "c" L.categoryTotals [encodeSmall c] >>= \case
          [s] -> return s
          _ -> throwIO (userError "Not one summary of a category"),
      categoryTxs = \c start n -> map listed <$> range "c" (encodeSmall c) (stamped start) n,
      categoryOuts = \c start n ->
        outs "c" (encodeSmall c) start n L.categoryOutputs (eitherToMaybe . scriptToAddressBS)
    }
  where
    ask what args = poolRead conn keys 32 pin what args <* checked
    -- a fold of all the postings of each key, kept in Redis for a key
    -- that has many ("Haskoin.Store.Fleet.Pool.Layout")
    folds :: (KeptFold r) => ByteString -> ByteString -> ([L.Posting] -> r) -> [ByteString] -> IO [r]
    folds kind fold f ks = poolFolds conn keys 32 pin L.memoAbove kind fold f ks <* checked
    posting kind m = either error id ((if kind == "a" then L.readAddressPosting else L.readCategoryPosting) 32 m)
    -- the postings of a key from a place, at most so many
    range kind key from n = map (posting kind) <$> ask "range" [kind, key, from, num n]
    listed p = (p.time, either error id (decodeSmall p.txid))
    stamped :: (Serial k) => Maybe (UnixTime, k) -> ByteString
    stamped = maybe "" (\(time, k) -> stamp time (encodeSmall k))
    stamp time txid = runPut (putBE (complement time)) <> txid
    -- The outputs that the postings of a key make, from one of a time or
    -- from the newest, at most so many, each with whether the pool spends
    -- it at the version: postings are read until there are as many, and
    -- the spenders of those outputs are read apart, for the posting that
    -- spends one may be far from the one that makes it.
    outs kind key start n made addressOf = do
      found <- take n <$> gather (stamped ((\(t, o) -> (t, o.hash)) <$> start)) []
      spent <- spenders [o | (o, _, _, _) <- found]
      return
        [ ( Unspent {block = MemRef time, outpoint = o, value = Satoshi v, script = s, address = addressOf s},
            isJust by
          )
        | ((o, time, v, s), by) <- zip found spent
        ]
      where
        gather from acc = do
          ps <- range kind key from n
          let these =
                [ (o, time, v, s)
                | (time, ob, v, s, _) <- made ps,
                  Right o <- [decodeSmall ob],
                  maybe True (\(t, p) -> (complement time, o.hash, o.index) >= (complement t, p.hash, p.index)) start
                ]
              acc' = acc <> these
          case reverse ps of
            final : _ | length ps == n, length acc' < n -> gather (stamp final.time final.txid <> "\xff") acc'
            _ -> return acc'
    spenders ps = case ps of
      [] -> return []
      _ -> do
        rows <- ask "spenders" [B.concat (map encodeSmall ps)]
        return [spender t i | [t, i] <- groups 2 rows]
    num :: (Show a) => a -> ByteString
    num = C.pack . show
    -- a number of an answer of the script, which never gives another
    number :: (Num a) => ByteString -> a
    number b = case C.readInteger b of
      Just (x, "") -> fromInteger x
      _ -> error ("Not a number in an answer of a read of the pool: " <> show b)
    pieces n bytes
      | B.null bytes = []
      | otherwise = B.take n bytes : pieces n (B.drop n bytes)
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
    outpoint = decodeSmall
    spender t i
      | B.null t = Nothing
      | otherwise = either (const Nothing) (\h -> Just Spender {txid = h, index = number i}) (decodeSmall t)

-- | The reads of the pool in Redis through a view of it in memory
-- ("Haskoin.Store.Fleet.PoolView"): what the view's sets say that the pool
-- does not hold at its version is answered empty, with no read of Redis,
-- and the rest is read, at the same version. The pin of the reads must be
-- the view's own, so that the sets and the reads are of one version.
--
-- The record of the reads of Redis is made only for a read that the sets
-- do not answer, so every field is written out here: an update of that
-- record would make it for each request.
viewedPool :: forall n. (KnownNetwork n) => PoolView -> PoolReads n -> PoolReads n
viewedPool v pool =
  PoolReads
    { summaries = \as -> some address pool.summaries Nothing as,
      postings = \most as -> some address (pool.postings most) (Nothing, []) as,
      addressTxs = \a start n -> if address a then pool.addressTxs a start n else return [],
      addressOuts = \a start n -> if address a then pool.addressOuts a start n else return [],
      spentOutputs = \a ps -> if address a then pool.spentOutputs a ps else return (map (const False) ps),
      bodies = \hs -> some (mayHoldTx v . encodeSmall) pool.bodies (Nothing, IntMap.empty) hs,
      spenders = \ps -> some (maySpendFrom v . encodeSmall . (.hash)) pool.spenders Nothing ps,
      page = \after n -> pool.page after n,
      startingWith = \start -> pool.startingWith start,
      addressTokens = \a -> if address a then pool.addressTokens a else return [],
      categoryHolders = \c -> pool.categoryHolders c,
      categorySummary = \c -> pool.categorySummary c,
      categoryTxs = \c start n -> pool.categoryTxs c start n,
      categoryOuts = \c start n -> pool.categoryOuts c start n
    }
  where
    address :: Address n -> Bool
    address = mayHoldAddress v . encodeSmall
    -- read only those that the pool may hold, and answer the others with
    -- what the pool gives for nothing, each in its place
    some :: (a -> Bool) -> ([a] -> IO [b]) -> b -> [a] -> IO [b]
    some may get none xs
      | not (any may xs) = return (none <$ xs)
      | otherwise = place marked <$> get [x | (x, True) <- marked]
      where
        marked = [(x, may x) | x <- xs]
        place ((_, False) : more) got = none : place more got
        place ((_, True) : more) (g : gs) = g : place more gs
        place ((_, True) : _) [] = error "A read of the pool that answered fewer than it was asked"
        place [] _ = []

-- | Whether a member of a join brings the head of its history.
isHead :: History -> Bool
isHead = \case
  Head _ _ -> True
  _ -> False
