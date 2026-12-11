-- |
-- Module      : Haskoin.Store.Manager.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that takes its blocks and its
-- transactions from the node that it follows, as "Haskoin.Store.Start"
-- gives it in a t'FollowNode': the link to the node ("Haskoin.Store.Node.Link"), the
-- follower that takes the node's best chain into the database
-- ("Haskoin.Store.Follower"), the watch of the node's block files when the
-- store shares them ("Haskoin.Store.Manager.Files"), and the mirror of the
-- node's mempool in the pool ("Haskoin.Store.Mirror.Run"). No peer, no
-- validation: the node is the judge of what it takes, and the store
-- follows what it took.
--
-- = Why apart
--
-- "Haskoin.Store.Manager.Fleet", the database, Redis and the fleet, does
-- not know where the blocks come from. Everything that the rest of the
-- store reads of this half goes through one plain record, built here and
-- nowhere else: t'HealthReads', what @\/health@ reports of the link to the
-- node, the follower and the mirror of the mempool ('followHealth'). The
-- requests read the chain from their view of the database alone
-- ("Haskoin.Store.ChainView").
--
-- A store without a node to follow is refused at start ('nodeMode'): its
-- start ("Haskoin.Store.Start") finds the user's node, or runs one of its
-- own.
module Haskoin.Store.Manager.Node
  ( -- * The parts
    Started (..),
    nodeMode,
    withStoreNode,

    -- * The seams
    followHealth,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, race_, withAsync)
import Control.Concurrent.STM (atomically, orElse, readTVar, readTVarIO, retry)
import Control.Exception (finally, throwIO)
import Control.Monad (forM_, unless, when)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (isJust)
import Data.Text qualified as T
import Database.Redis qualified as Redis
import Haskoin (Network (..), TxHash, headerHash)
import Haskoin.Store.BlockStore.Import (ImporterConfig (..))
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Common (StoreEvent)
import Haskoin.Store.Data (NodeHealth (..), confirmed)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Exception (bracket_)
import Haskoin.Store.Fleet.Member (Member (..), noteBest)
import Haskoin.Store.Follower
  ( Follower (..),
    FollowerConfig (..),
    Stopped (..),
    followerAccept,
    followerChecking,
    followerNodeBest,
    followerReorganising,
    followerWalkedFrom,
    followerRefuse,
    followerRelinkedSTM,
    followerUnlinkedSTM,
    followerRelocate,
    followerSynced,
    followerWakeSTM,
    withFollower,
  )
import Haskoin.Store.Log (LogLevel (..), logAt, withSource)
import Haskoin.Store.Manager.Config (FollowNode (..), StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Files (startShared)
import Haskoin.Store.Manager.Fleet (storeMember)
import Haskoin.Bitcoind.Endpoint (describeEndpoint)
import Haskoin.Bitcoind.Rpc (ChainInfo (..), RpcError (..))
import Haskoin.Bitcoind.Zmq (SequenceChange (..))
import Haskoin.Bitcoind.Zmq.Discover (MissingTopics (..), ZmqDiscovery (..))
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Mirror.Run
  ( RunConfig (..),
    Runner,
    awaitResubscribe,
    runnerHealth,
    runnerHeard,
    runnerPending,
    runnerSubscribed,
    runnerUnsubscribed,
    withRunner,
  )
import Haskoin.Store.Node.Link
  ( Heard (..),
    LinkConfig (..),
    awaitDown,
    awaitProbe,
    checkNode,
    keepLinked,
    newNodeLink,
    nodeAsked,
    probing,
    subscribe,
  )
import Haskoin.Store.Node.Link qualified as Link
import Haskoin.Store.Node.Locate (SharedFolder)
import Haskoin.Store.Node.Rpc (describeDiscovery)
import Haskoin.Store.Node.Topics (Subscriptions (..), discoverSubscriptions)
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..))
import Haskoin.Store.Startup (StartupError (..))
import NQE (Publisher)

-- | What 'withStoreNode' started, for "Haskoin.Store.Manager" to start
-- the rest around and to make the t'Haskoin.Store.Manager.Store' of.
data Started = Started
  { -- | the mirror of the mempool of the node that the store follows
    -- ("Haskoin.Store.Mirror.Run"): 'Nothing' for a store without Redis
    mirror :: !(Maybe Runner),
    -- | the health of these parts as @\/health@ reads it ('followHealth')
    health :: !HealthReads,
    -- | the store as a member of its fleet ('storeMember')
    member :: !(Maybe Member)
  }

-- | The link to the node that a store follows, from its configuration,
-- with where it publishes asked of it when the configuration does not
-- say ("Haskoin.Store.Node.Topics"). It comes first: a node that cannot
-- be followed stops the store, with a t'StartupError' that says why,
-- before Redis and the database are opened.
--
-- * No node is refused: a store follows one, which its start found or
--   started ("Haskoin.Store.Start").
-- * A node that publishes a needed topic nowhere is refused, with the
--   lines to add to its configuration; one that lacks a wanted topic is
--   followed, and the log says once what the lines would give.
-- * A node that does not answer yet, or that is starting (its RPC's
--   warm-up), is asked again every @rpcWait@, as the link asks a node
--   that is down, and the log says why once: the store waits for it with
--   no bound of its own.
nodeMode :: StoreConfig -> IO (FollowNode, LinkConfig)
nodeMode cfg = case cfg.follow of
  Nothing -> refuse "The store was given no node to follow"
  Just node -> do
    zmq <- maybe (discover node) return node.zmq
    return . (node,) $
      LinkConfig
        { net = cfg.net,
          rpc = node.rpc,
          zmq,
          rpcWait = cfg.clocks.rpcWait,
          rpcServerTimeout = cfg.clocks.rpcServerTimeout,
          logger
        }
  where
    logger = withSource "Node" cfg.logger
    refuse = throwIO . StartupError
    discover node = do
      said <- newIORef False
      let again why = do
            already <- readIORef said
            unless already $ do
              writeIORef said True
              logAt LevelWarn logger . T.unwords $
                [ "The store waits for its node to say where it publishes over ZeroMQ:",
                  why <> ".",
                  "Asking again every",
                  T.pack (show (cfg.clocks.rpcWait `div` 1000)),
                  "ms"
                ]
            threadDelay cfg.clocks.rpcWait
            go
          go =
            discoverSubscriptions node.rpc node.configFile >>= \case
              Right subs -> do
                forM_ subs.without $ \advice ->
                  logAt LevelInfo logger . T.unwords $
                    [ "The node does not publish every topic that the store can use;",
                      "it is followed all the same.",
                      advice
                    ]
                logAt LevelInfo logger . T.unwords $
                  "The node publishes what the store hears at"
                    : [T.pack (describeEndpoint e) | (e, _) <- NE.toList subs.addresses]
                return subs.addresses
              Left e@(ZmqRpcFailed (RpcCannotConnect _)) -> again (describeDiscovery e)
              Left e@(ZmqRpcFailed (RpcWarmingUp _ _)) -> again (describeDiscovery e)
              Left (ZmqMissing m) ->
                refuse . T.unwords $
                  [ "The node that the store follows does not publish over ZeroMQ what the store needs,",
                    "and the store follows a node by what it publishes.",
                    T.strip m.advice
                  ]
              Left e ->
                refuse ("The store cannot ask its node where it publishes over ZeroMQ: " <> describeDiscovery e)
      go

-- | Follow a node: the watch of its files, the member of the fleet, the follower, the mirror of the node's mempool
-- and the link, in that order ("Haskoin.Store.Follower",
-- "Haskoin.Store.Manager.Files", "Haskoin.Store.Mirror.Run").
--
-- The link keeps a session up for as long as it can
-- ('Haskoin.Store.Node.Link.keepLinked'). In a session, the node is
-- checked ('checkNode'), and what it publishes is heard: a new block or a
-- loss wakes the follower, and everything goes to the mirror, which keeps
-- what it needs while the store keeps the pool. The session ends when a
-- call of the RPC fails ('awaitDown'), when the subscription does, or when
-- the mirror says to subscribe again ('awaitResubscribe').
--
-- The member expires nothing by its own clock: what leaves the node's
-- mempool leaves the pool when the mirror says so.
withStoreNode ::
  StoreConfig ->
  LinkConfig ->
  SharedFolder ->
  Maybe Redis.Connection ->
  DatabaseReader ->
  Publisher StoreEvent ->
  (Started -> IO a) ->
  IO a
withStoreNode cfg lc files redis db pub action = do
  let bounds = Mirror.defaultConfig chain
  lk <- newNodeLink lc
  -- the node's files, watched from the start
  shared <- startShared cfg.net files db
  -- nothing is judged: the node is the judge of what it takes
  member <- storeMember cfg lk redis db
  withFollower (followerCfg lk member shared) $ \follower -> relocating follower shared $
    withMirror bounds lk member (followerSynced follower) $ \mirror ->
      withAsync (keepLinked lk (session lk mirror follower)) $ \linking ->
        withAsync (probing lk (probed follower)) $ \probe -> do
          link linking
          link probe
          action
            Started
              { mirror,
                health = followHealth lk mirror follower,
                member
              }
  where
    -- a reader that finds other bytes at the places of a block in the
    -- node's files asks the follower where it is now, while it runs
    relocating follower shared =
      bracket_
        (writeIORef db.relocate (followerRelocate follower shared))
        (writeIORef db.relocate (\_ -> return Nothing))
    chain = if isJust cfg.net.cashAddrPrefix then Mirror.BitcoinCashNode else Mirror.BitcoinCore
    -- without Redis there is no pool to mirror into: the store is unwell
    -- and answers 503
    withMirror bounds lk member ready go = case member of
      Nothing -> go Nothing
      Just m ->
        withRunner
          RunConfig {bounds, link = lk, member = m, ready, logger = withSource "Mirror" cfg.logger}
          (go . Just)
    followerCfg lk member shared =
      FollowerConfig
        { importer =
            ImporterConfig
              { pub,
                db,
                net = cfg.net,
                onBest = \h -> mapM_ (`noteBest` h) member,
                stats = cfg.stats,
                logger = withSource "Follower" cfg.logger
              },
          link = lk,
          shared,
          batch = 100,
          logger = withSource "Follower" cfg.logger
        }
    session lk mirror follower = do
      (info, problem) <- checkNode lk
      case problem of
        Just why -> do
          followerRefuse follower info.bestBlockHash info.blocks why
          -- a node that cannot be followed is checked again when
          -- @\/health@ asks next
          awaitProbe lk
        Nothing -> do
          followerAccept follower
          first <- newIORef True
          again <- maybe (return retry) awaitResubscribe mirror
          -- at the end of a session, the store does not follow its node
          -- until a walk has checked its chain again: the node may start
          -- again before the next session
          race_ (atomically (awaitDown lk `orElse` again)) (subscribe lk (heard mirror follower first))
            `finally` (atomically (followerUnlinkedSTM follower) >> mapM_ runnerUnsubscribed mirror)
    heard mirror follower first h = case h of
      -- the first loss of a session is the subscription made: the node
      -- may have started again, so the follower checks the places of its
      -- chain as it walks; the mirror hears its new subscription
      Missed _ -> do
        new <- readIORef first
        writeIORef first False
        atomically $
          if new then followerRelinkedSTM follower else followerWakeSTM follower
        forM_ mirror $ \r -> if new then runnerSubscribed r else runnerHeard r h
      _ -> do
        case h of
          HeardTxs hs -> do
            -- a transaction that the store has in a block, announced as one
            -- that the node takes into its mempool: the node took that block
            -- back. This is how a forced disconnect (@invalidateblock@,
            -- @parkblock@), which publishes no @hashblock@, is heard on
            -- Bitcoin Cash Node, which has no @sequence@, when the blocks
            -- held more than their coinbases
            back <- anyM confirmedIn hs
            when back (atomically (followerWakeSTM follower))
          HeardBlock _ -> atomically (followerWakeSTM follower)
          HeardProof _ -> return ()
          HeardFirst _ -> return ()
          -- Bitcoin Core says each block that it connects or disconnects,
          -- a forced disconnect of blocks of coinbases alone included
          HeardSequence evs ->
            when (any blockEvent evs) (atomically (followerWakeSTM follower))
        forM_ mirror (`runnerHeard` h)
    confirmedIn = confirmedIn' db
    blockEvent = \case
      BlockConnected _ -> True
      BlockDisconnected _ -> True
      TxAdded _ _ -> False
      TxRemoved _ _ -> False
    -- a probe of @\/health@ that finds a best block that the follower does
    -- not know wakes it: how it follows a node in its initial download,
    -- which publishes no block
    probed :: Follower -> ChainInfo -> IO ()
    probed follower info = do
      known <- readTVarIO follower.nodeBest
      unless (fmap (headerHash . (.header)) known == Just info.bestBlockHash) $
        atomically (followerWakeSTM follower)

-- | Whether a transaction is in a block of the store's chain.
confirmedIn' :: DatabaseReader -> TxHash -> IO Bool
confirmedIn' db h = maybe False confirmed <$> Q.getTxRef db h

-- | Whether any of the elements does.
anyM :: (a -> IO Bool) -> [a] -> IO Bool
anyM f = \case
  [] -> return False
  x : xs -> f x >>= \y -> if y then return True else anyM f xs

-- | The health of a store that follows a node: the link with its two
-- connections and what the node last said of its download, the
-- follower's stop, and the mirror of the node's mempool, as the store
-- that keeps the pool says it ("Haskoin.Store.Mirror.Run"); without
-- Redis, a mempool that is not in sync. A request of @\/health@ asks for
-- a probe of the link ('nodeAsked'), which also reads the node's download
-- again.
--
-- The follower's stop goes into @stop@ in the follower's own words, one
-- sentence for an operator: @following@ of the @node@ section is then
-- false, and @\/health@ fails with that reason. The first check of the
-- store's chain is not a stop: its progress goes into @checking@
-- ('followerChecking'), and so does a check that is due, from the end of
-- a session of the link until the walk after the next has checked, so
-- that @following@ is false and haskoin-core's
-- 'Haskoin.Store.Data.nodeCheck' says it in the words of a step of the start. The rule of the keeper's
-- next block that makes a member of a fleet unwell fails the check of the
-- fleet instead ("Haskoin.Store.Web.Health").
followHealth :: Link.NodeLink -> Maybe Runner -> Follower -> HealthReads
followHealth lk mirror follower =
  HealthReads
    { node = do
        rpc <- readTVar lk.rpcUp
        zmq <- readTVar lk.zmqUp
        synced <- readTVar lk.synced
        stop <- fmap (.reason) <$> readTVar follower.stopped
        -- a stop says why; the first check of the store's chain is what
        -- the store does before it follows
        checking <- followerChecking follower
        reorganising <- followerReorganising follower
        return NodeHealth {rpc, zmq, synced, stop, checking, reorganising},
      mempool = maybe (return unmirrored) runnerHealth mirror,
      pending = maybe (return 0) runnerPending mirror,
      asked = nodeAsked lk,
      nodeBest = followerNodeBest follower,
      reorganising = followerReorganising follower,
      walkedFrom = followerWalkedFrom follower
    }
  where
    unmirrored =
      MirrorHealth
        { dirty = True,
          known = 0,
          held = 0,
          synced = False,
          primed = False,
          refilling = False
        }
