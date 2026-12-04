-- |
-- Module      : Haskoin.Store.Manager.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that takes its blocks and its
-- transactions from the node that it follows (@--node-rpc@ with
-- @--node-zmq@): the link to the node ("Haskoin.Store.Node.Link"), the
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
-- store reads of this half goes through two plain records, built here and
-- nowhere else:
--
-- * t'ChainView': the best header, a header at a height, the searches by
--   time ('Haskoin.Store.Follower.followerChainView', from the node and
--   the store's own chain);
--
-- * t'NodeHealth': what @\/health@ reports of the link to the node, the
--   follower and the mirror of the mempool ('followHealth').
--
-- A store without a node to follow is refused at start ('nodeMode'),
-- until the store can run a node of its own.
module Haskoin.Store.Manager.Node
  ( -- * The parts
    Started (..),
    nodeMode,
    withStoreNode,

    -- * The seams
    followHealth,
  )
where

import Control.Concurrent.Async (link, race_, withAsync)
import Control.Concurrent.STM (atomically, orElse, readTVarIO, retry)
import Control.Exception (finally, throwIO)
import Control.Monad (forM_, unless, when)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Data.Serialize (decode)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Word (Word64)
import Database.Redis qualified as Redis
import Haskoin (BlockHeight, Network (..), TxHash, headerHash)
import Haskoin.Store.BlockStore.Import (ImporterConfig (..))
import Haskoin.Store.ChainView (ChainHeader (..), ChainView)
import Haskoin.Store.Common (StoreEvent)
import Haskoin.Store.Data (BlockData (..), MempoolHealth (..), TxData (..), confirmed)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Views (retiredGenerations)
import Haskoin.Store.Exception (bracket_)
import Haskoin.Store.Fleet.Member (Member (..), memberTip, noteBest)
import Haskoin.Store.Follower
  ( BlockSource (..),
    Follower (..),
    FollowerConfig (..),
    Stopped (..),
    filesFoldable,
    filesFolded,
    followerAccept,
    followerChainView,
    followerConsensus,
    followerRefuse,
    followerRelinkedSTM,
    followerRelocate,
    followerSynced,
    followerWakeSTM,
    withFollower,
  )
import Haskoin.Store.Log (withSource)
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Files (StoreFiles (..), startShared)
import Haskoin.Store.Manager.Fleet (storeMember)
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
  ( ChainInfo (..),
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
import Haskoin.Store.NodeHealth (NodeHealth (..), NodeState (..))
import Haskoin.Store.NodeZmq (Heard (..), SequenceEvent (..), parseZmqAddress)
import Haskoin.Store.Startup (StartupError (..))
import NQE (Publisher)

-- | What 'withStoreNode' started, for "Haskoin.Store.Manager" to start
-- the rest around and to make the t'Haskoin.Store.Manager.Store' of.
data Started = Started
  { -- | the mirror of the mempool of the node that the store follows
    -- ("Haskoin.Store.Mirror.Run"): 'Nothing' for a store without Redis
    mirror :: !(Maybe Runner),
    -- | the chain as its readers see it
    -- ('Haskoin.Store.Follower.followerChainView')
    chainView :: !ChainView,
    -- | the health of these parts as @\/health@ reads it ('followHealth')
    health :: !NodeHealth,
    -- | the store as a member of its fleet ('storeMember')
    member :: !(Maybe Member)
  }

-- | The link to the node that a store follows, from its configuration. It
-- comes first: a configuration that makes no sense stops the store, with
-- a t'StartupError' that says why, before Redis and the database are
-- opened.
--
-- * Neither the RPC nor the ZeroMQ socket is refused: the store follows a
--   node, and cannot yet run one of its own.
-- * The RPC without the ZeroMQ socket is refused: nothing would say when
--   the node moves, and the store reads nothing on a clock.
-- * The ZeroMQ socket without the RPC is refused: nothing could be asked.
nodeMode :: StoreConfig -> IO LinkConfig
nodeMode cfg = case (cfg.followRpc, cfg.followZmq) of
  (Nothing, Nothing) ->
    refuse
      "The store follows a node, and needs its RPC (--node-rpc) and its ZeroMQ socket (--node-zmq): \
      \give both"
  (Just _, Nothing) ->
    refuse
      "The RPC of the node (--node-rpc) is given without its ZeroMQ socket (--node-zmq): \
      \the store follows a node by what it publishes, and asks nothing on a clock, so it needs both"
  (Nothing, Just _) ->
    refuse "The ZeroMQ socket of the node (--node-zmq) is given without its RPC (--node-rpc): give both"
  (Just url, Just address) -> do
    zmq <- either (refuse . T.pack) return (parseZmqAddress address)
    return
      LinkConfig
        { net = cfg.net,
          url,
          socket = cfg.followRpcSocket,
          zmq,
          rpcWait = cfg.clocks.rpcWait,
          rpcServerTimeout = cfg.clocks.rpcServerTimeout,
          logger = withSource "Node" cfg.logger
        }
  where
    refuse = throwIO . StartupError

-- | Follow a node: the watch of its files when the store shares them,
-- the member of the fleet, the follower, the mirror of the node's mempool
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
  StoreFiles ->
  Maybe Redis.Connection ->
  DatabaseReader ->
  Publisher StoreEvent ->
  (Started -> IO a) ->
  IO a
withStoreNode cfg lc files redis db pub action = do
  bounds <-
    either (throwIO . StartupError . T.pack) return $
      Mirror.config chain cfg.mirrorRoom (min Mirror.defaultBatch cfg.mirrorRoom)
  lk <- newNodeLink lc
  -- a store that shares the node's files watches them from its start
  source <- case files of
    OwnStoreFiles -> return FromRpc
    SharedStoreFiles shared -> FromFiles <$> startShared cfg.net shared db
  -- nothing is judged: the node is the judge of what it takes
  member <- storeMember cfg redis db
  withFollower (followerCfg lk member source) $ \follower -> relocating follower source $
    withMirror bounds lk member (followerSynced follower) $ \mirror ->
      withAsync (keepLinked lk (session lk mirror follower)) $ \linking ->
        withAsync (probing lk (probed follower)) $ \probe -> do
          link linking
          link probe
          action
            Started
              { mirror,
                chainView = followerChainView db follower,
                health = followHealth files lk mirror follower,
                member
              }
  where
    -- a reader that finds other bytes at the places of a block in the
    -- node's files asks the follower where it is now, while it runs
    relocating follower source act = case source of
      FromRpc -> act
      FromFiles shared ->
        bracket_
          (writeIORef db.relocate (followerRelocate follower shared))
          (writeIORef db.relocate (\_ -> return Nothing))
          act
    chain = if isJust cfg.net.cashAddrPrefix then Mirror.BitcoinCashNode else Mirror.BitcoinCore
    -- without Redis there is no pool to mirror into: the store is unwell
    -- and answers 503
    withMirror bounds lk member ready go = case member of
      Nothing -> go Nothing
      Just m ->
        withRunner
          RunConfig {bounds, link = lk, member = m, ready, logger = withSource "Mirror" cfg.logger}
          (go . Just)
    followerCfg lk member source =
      FollowerConfig
        { importer =
            ImporterConfig
              { pub,
                db,
                net = cfg.net,
                onBest = \h -> mapM_ (`noteBest` h) member,
                stats = cfg.stats,
                settled = cfg.settled,
                fleetHeight = fleetHeightOf db member,
                retired = retiredOf member,
                foldable = case source of
                  -- the store's own files: synced before the database
                  -- names them
                  FromRpc -> \_ _ -> return Nothing
                  FromFiles shared -> filesFoldable db shared,
                folded = case source of
                  FromRpc -> \_ _ -> return ()
                  FromFiles shared -> filesFolded db shared,
                logger = withSource "Follower" cfg.logger
              },
          link = lk,
          source,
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
          race_ (atomically (awaitDown lk `orElse` again)) (subscribe lk (heard mirror follower first))
            `finally` mapM_ runnerUnsubscribed mirror
    heard mirror follower first h = case h of
      -- the first loss of a session is the subscription made: the node
      -- may have started again, so the follower checks the places of its
      -- tip layer as it walks; the mirror hears its new subscription
      Missed -> do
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
      MempoolEvent _ -> False
    -- a probe of @\/health@ that finds a best block that the follower does
    -- not know wakes it: how it follows a node in its initial download,
    -- which publishes no block
    probed :: Follower -> Link.ChainInfo -> IO ()
    probed follower info = do
      known <- readTVarIO follower.nodeBest
      unless (fmap (headerHash . (.header)) known == Just info.bestBlockHash) $
        atomically (followerWakeSTM follower)

-- | Whether a transaction is in a block of the store's chain.
confirmedIn' :: DatabaseReader -> TxHash -> IO Bool
confirmedIn' db h = maybe False (\td -> not td.deleted && confirmed td.block) <$> Q.getTxData db h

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
followHealth :: StoreFiles -> Link.NodeLink -> Maybe Runner -> Follower -> NodeHealth
followHealth files lk mirror follower =
  NodeHealth
    { node = do
        rpc <- readTVarIO lk.rpcUp
        zmq <- readTVarIO lk.zmqUp
        synced <- readTVarIO lk.synced
        stop <- fmap (.reason) <$> readTVarIO follower.stopped
        return
          NodeState
            { rpc,
              zmq,
              synced,
              embedded = False,
              shared = case files of
                OwnStoreFiles -> False
                SharedStoreFiles _ -> True,
              stop
            },
      consensus = followerConsensus follower,
      mempool = maybe (return unmirrored) runnerHealth mirror,
      pending = maybe (return 0) runnerPending mirror,
      asked = nodeAsked lk
    }
  where
    -- the fields @sources@ and @sourced@ are of the present type alone:
    -- the answer of @\/health@ leaves them out, and stage 6 removes them
    unmirrored =
      MempoolHealth
        { sources = 0,
          dirty = True,
          known = 0,
          held = 0,
          synced = False,
          sourced = False,
          primed = False
        }

-- | The height of the tip of the fleet, by its record in the database; a
-- tip that the store does not have counts as the lowest, and holds a
-- fold.
fleetHeightOf :: DatabaseReader -> Maybe Member -> IO (Maybe BlockHeight)
fleetHeightOf db = \case
  Nothing -> return Nothing
  Just m ->
    memberTip m >>= \case
      Nothing -> return Nothing
      Just tip -> case decode tip of
        Left _ -> return (Just 0)
        Right h -> Just . maybe 0 (.height) <$> Q.getBlock db h

-- | Of the generations of the settled files, those that no view of the
-- fleet names any more.
retiredOf :: Maybe Member -> Word64 -> Set.Set Word64 -> IO (Set.Set Word64)
retiredOf member current files = case member of
  Nothing -> return (Set.delete current files)
  Just m -> retiredGenerations m.views current files
