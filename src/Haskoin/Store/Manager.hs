-- |
-- Module      : Haskoin.Store.Manager
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Wires the components of a store together, from its two halves:
--
-- * "Haskoin.Store.Manager.Fleet", what stays whatever the store takes its
--   blocks from: the RocksDB database, the watch on its write stalls, and
--   the store's membership of its fleet ("Haskoin.Store.Fleet.Member"),
--   which keeps the shared mempool and the cache of xpubs in Redis;
--
-- * "Haskoin.Store.Manager.Node", what takes the blocks and the
--   transactions from the network: the peer-to-peer node, the validation,
--   the path into the pool and the block store that the node feeds. The
--   store is to follow a bitcoind instead, and this half is then replaced.
--
-- The readers of the store, the web server above all, see the second half
-- through two records only: t'ChainView', the chain that the store
-- follows, and t'NodeHealth', what @\/health@ says of the peers, the
-- consensus, the validation and the sources of the mempool
-- (@docs\/concurrency.md@, "The parts of a store").
--
-- Keeping the wiring in one place means each component only knows about the
-- interfaces it uses: the node does not know about the block store, and the
-- block store knows the member only through a few callbacks. 'withStore'
-- starts them in dependency order and stops them all together.
module Haskoin.Store.Manager
  ( StoreConfig (..),
    StoreClocks (..),
    defaultClocks,
    SettledConfig (..),
    settledConfig,
    defaultJoinAt,
    minimumFoldDepth,
    cachePrefix,
    Store (..),
    NodeParts (..),
    withStore,
  )
where

import Control.Concurrent.STM (TVar)
import Haskoin (Network)
import Haskoin.Store.BlockStore (BlockStore)
import Haskoin.Store.ChainView (ChainView)
import Haskoin.Store.Common (StoreEvent)
import Haskoin.Store.Data (DatabaseHealth)
import Haskoin.Store.Database.Reader (DatabaseReader)
import Haskoin.Store.Fleet.Member (Member)
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..), defaultClocks)
import Haskoin.Store.Manager.Fleet (cachePrefix, connectDB, withFleetEvents, withStalls, withStoreFleet)
import Haskoin.Store.Manager.Node (NodeParts (..), Started (..), operatorNode, withServing, withStoreNode)
import Haskoin.Store.NodeHealth (NodeHealth)
import Haskoin.Store.Startup (connectRedis, explainDatabase)
import Haskoin.Store.TipLayer.Fold
  ( SettledConfig (..),
    defaultJoinAt,
    minimumFoldDepth,
    settledConfig,
  )
import NQE (Publisher, withPublisher)

-- | Store mailboxes. Handles to the running components of a store, given by
-- 'withStore'.
data Store = Store
  { -- | process that imports blocks
    block :: !BlockStore,
    -- | database reader
    db :: !DatabaseReader,
    -- | the store as a member of its fleet, with the door to the fleet's
    -- cache of xpubs that the web server answers them from; 'Nothing'
    -- without Redis, when the store is unhealthy and answers 503
    fleet :: !(Maybe Member),
    -- | what the store tells its clients: new best blocks and changes of
    -- the mempool, those of the fleet, read from the Redis that it
    -- shares, so that every server tells the same. Without a fleet, in
    -- tests of the block store alone, they are those that the block store
    -- publishes.
    events :: !(Publisher StoreEvent),
    -- | store events are published here
    pub :: !(Publisher StoreEvent),
    -- | network constants
    net :: !Network,
    -- | the state of the database: whether RocksDB lets writes through,
    -- and its work in the background, polled every five seconds
    -- ("Haskoin.Store.Database.Stalls"); @\/health@ reports it
    writes :: !(TVar DatabaseHealth),
    -- | the chain that the store follows, as the web server reads it: the
    -- seam in front of its source, today the header chain of the
    -- peer-to-peer node ('Haskoin.Store.Manager.Node.nodeChainView')
    chainView :: !ChainView,
    -- | what @\/health@ and @\/peers@ read of the peers, the node of the
    -- operator, the consensus, the validation and the sources of the
    -- mempool: the seam in front of them, today the peer-to-peer node
    -- ('Haskoin.Store.Manager.Node.nodeHealth')
    nodeHealth :: !NodeHealth,
    -- | the parts of the peer-to-peer node, the validation and the path
    -- into the pool, for the tests and for the publishing of
    -- transactions; temporary, as that node is
    node :: !NodeParts
  }

-- | Run a store and pass its handles to the given action. Everything is stopped
-- when the action returns, and an exception in any component is re-thrown in
-- the calling thread.
--
-- The node of the operator is set up first, if the store has its RPC
-- ('Haskoin.Store.Manager.Node.operatorNode'). Redis is connected next (if
-- @redis@ is set), and a store that cannot reach it stops there with a
-- t'Haskoin.Store.Startup.StartupError' that says why. Then the database
-- is opened, with a thread that watches it for write stalls, then the
-- node, the block store and the fleet.
withStore ::
  StoreConfig ->
  (Store -> IO a) ->
  IO a
withStore cfg0 action = do
  (cfg, operator) <- operatorNode cfg0
  -- Redis first: a store cannot run without it, and finding out after the
  -- database opened and the node started only takes longer
  redis <- mapM connectRedis cfg.redis
  explainDatabase cfg.db (connectDB cfg) $ \db ->
    withStalls cfg db $ \writes ->
      withPublisher $ \pub ->
        withStoreNode cfg operator redis db pub $ \started ->
          withStoreFleet started.member $
            withFleetEvents cfg pub started.member $ \events ->
              withServing cfg started events $
                action $
                  Store
                    { block = started.block,
                      db = db,
                      fleet = started.member,
                      events = events,
                      pub = pub,
                      net = cfg.net,
                      writes = writes,
                      chainView = started.chainView,
                      nodeHealth = started.health,
                      node = started.parts
                    }
