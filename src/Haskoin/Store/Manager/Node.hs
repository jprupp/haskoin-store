-- |
-- Module      : Haskoin.Store.Manager.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that takes its blocks and its
-- transactions, in one of two modes, chosen by the configuration
-- ('nodeMode'):
--
-- * __Following a node__ (@--node-rpc@ with @--node-zmq@): the link to
--   the node ("Haskoin.Store.Node.Link"), the follower that takes the
--   node's best chain into the database ("Haskoin.Store.Follower"), and
--   the path of the node's mempool into the pool
--   ("Haskoin.Store.Ingest.Run", with the node as a feed). No peer, no
--   header chain, no validation: the node is the judge.
--
-- * __Peer to peer__, without them: the peer-to-peer node of
--   haskoin-node, the validation, the path into the pool, the block store
--   that the node feeds ("Haskoin.Store.BlockStore"), the forwarding of
--   the events of the node, and the serving of peers. It goes when every
--   store follows a node.
--
-- = Why apart
--
-- "Haskoin.Store.Manager.Fleet", the database, Redis and the fleet, is
-- the same in both modes. Everything that the rest of the store reads of
-- this half goes through two plain records, built here in each mode and
-- nowhere else:
--
-- * t'ChainView': the best header, a header at a height, the searches by
--   time ('nodeChainView' from the header chain of haskoin-node,
--   'Haskoin.Store.Follower.followerChainView' from the node and the
--   store's own chain);
--
-- * t'NodeHealth': what @\/health@ and @\/peers@ report of the peers, the
--   link to the node, the consensus, the validation and the sources of
--   the mempool ('nodeHealth', 'followHealth').
--
-- The rest of t'NodeParts' is read by the tests, and by the publishing of
-- transactions, which hands them to the peers ("Haskoin.Store.Web.Publish").
module Haskoin.Store.Manager.Node
  ( -- * The parts
    NodeParts (..),
    Started (..),
    nodeMode,
    discoveryOn,
    withStoreNode,
    withServing,

    -- * The seams
    nodeChainView,
    nodeHealth,
    followHealth,
  )
where

import Control.Concurrent.Async (link, race_, withAsync)
import Control.Concurrent.STM (STM, atomically, readTVarIO, writeTVar)
import Control.Exception (throwIO)
import Control.Monad (forM, unless, when)
import Data.Functor ((<&>))
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import Data.Word (Word64)
import Data.Serialize (decode)
import Data.Set qualified as Set
import Database.Redis qualified as Redis
import Haskoin
  ( BlockHash (..),
    BlockHeight,
    BlockHeader (..),
    BlockHeaders,
    BlockNode (..),
    Headers (..),
    Inv (..),
    InvType (..),
    InvVector (..),
    Message (..),
    MessageCommand (..),
    Network (..),
    NetworkAddress (..),
    NotFound (..),
    Pong (..),
    Reject (..),
    TxHash (..),
    VarString (..),
    Version (..),
    blockHashToHex,
    firstGreaterOrEqual,
    firstGreaterOrEqualEither,
    headerHash,
    inetHostAddress,
    lastSmallerOrEqual,
    mtp,
  )
import Haskoin.Node
  ( Chain,
    ChainEvent (..),
    Judgement (..),
    Node (..),
    NodeConfig (..),
    NodeEvent (..),
    OnlinePeer (..),
    Peer (..),
    PeerEvent (..),
    PeerMgr,
    WithConnection,
    chainGetAncestorEither,
    chainGetBest,
    chainGetBlock,
    chainGetSplitBlock,
    chainHasHeaders,
    chainNewTip,
    chainRunHeaders,
    getPeers,
    judgeMessage,
    nodeNewTip,
    withNode,
  )
import Haskoin.Node.Address (toSockAddr)
import Haskoin.Node.Application (noApplication)
import Haskoin.Store.Log (LogLevel (..), logAt, nodeLogger, withSource)
import Haskoin.Store.BlockStore
  ( BlockStore,
    BlockStoreConfig (..),
    blockStoreAnnouncedSTM,
    blockStoreBlockSTM,
    blockStoreConsensus,
    blockStoreHeadSTM,
    blockStoreNotFoundSTM,
    blockStorePeerConnectSTM,
    blockStorePeerDisconnectSTM,
    blockStorePongSTM,
    withBlockStore,
  )
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Common (StoreEvent (..), loopForever)
import Haskoin.Store.Consensus (consensusHealth)
import Haskoin.Store.Data (BlockData (..), MempoolHealth (..), PeerInfo (..), TxData (..), UnixTime, confirmed)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Views (retiredGenerations)
import Haskoin.Store.Fleet.Member (Member (..), memberTip, noteBest)
import Haskoin.Store.Ingest (Config (sweepEvery, sweepFast, sweepGap, sweepWait), Standing (..), defaultConfig)
import Haskoin.Store.Ingest qualified as Ingest
import Haskoin.Store.Ingest.Run
  ( FleetPool (..),
    IngestConfig (..),
    IngestState (..),
    Ingester,
    ingestLookSTM,
    ingestMissingSTM,
    ingestNamedSTM,
    ingestNamedWitnessSTM,
    ingestPeerDownSTM,
    ingestPeerUpSTM,
    ingestPongSTM,
    ingestState,
    ingestTxSTM,
    feedNamedSTM,
    feedRereadSTM,
    withFeed,
    withIngest,
  )
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Files (StoreFiles (..), startShared)
import Haskoin.Store.Manager.Fleet (storeMember)
import Haskoin.Store.NodeHealth (NodeHealth (..), NodeLink (..))
import Haskoin.Store.NodeZmq (Heard (..), SequenceEvent (..), parseZmqAddress)
import Haskoin.Store.Node.Link
  ( LinkConfig (..),
    awaitDown,
    awaitProbe,
    checkNode,
    ChainInfo (..),
    keepLinked,
    linkFeed,
    newNodeLink,
    nodeAsked,
    probing,
    subscribe,
  )
import Haskoin.Store.Node.Link qualified as Link
import Haskoin.Store.Exception (bracket_)
import Haskoin.Store.Follower
  ( BlockSource (..),
    Follower (..),
    FollowerConfig (..),
    filesFoldable,
    filesFolded,
    followerAccept,
    followerChainView,
    followerConsensus,
    followerRefuse,
    followerReverted,
    followerSynced,
    followerBehind,
    followerRelinkedSTM,
    followerRelocate,
    followerWakeSTM,
    withFollower,
  )
import Haskoin.Store.BlockStore.Import (ImporterConfig (..))
import Haskoin.Store.Startup (StartupError (..))
import Haskoin.Store.Peer (Late (..), Peering (..), Serving (..), newServing, relayPool, storeApplication)
import Haskoin.Store.Validate (Validation, ValidationConfig (..), newValidation)
import Haskoin.Store.Validate.Chain (ValidChain, newValidChain, validBest, validHeaders)
import Haskoin.Store.Validate.Coins (ensureCoinHash)
import Haskoin.Store.Validate.Status (validationStatus)
import NQE (Inbox, Publisher, publishSTM, receive, withPublisher, withSubscription)
import Network.Socket (SockAddr (..))

-- | The parts of the peer-to-peer node of a running store, given with it
-- ('Haskoin.Store.Manager.Store') in that mode: for the tests, which look
-- into them, and for the publishing of transactions, which hands them to
-- the peers. The rest of the store reads them through t'ChainView' and
-- t'NodeHealth' only. Temporary: they go with the peer-to-peer node.
data NodeParts = NodeParts
  { -- | peer manager of the node
    peerMgr :: !PeerMgr,
    -- | block header chain of the node
    chain :: !Chain,
    -- | how the store opens a connection to a node, for those it makes
    -- besides the ones of the peer manager
    -- ("Haskoin.Store.Web.Publish")
    connect :: !(SockAddr -> WithConnection),
    -- | the validation of the store, and the chain of the blocks that
    -- passed it; 'Nothing' for one that validates nothing
    validation :: !(Maybe (Validation, ValidChain))
  }

-- | What 'withStoreNode' started, for "Haskoin.Store.Manager" to start
-- the rest around and to make the t'Haskoin.Store.Manager.Store' of.
data Started = Started
  { -- | the parts of the peer-to-peer node, as the store gives them:
    -- 'Nothing' for a store that follows a node
    parts :: !(Maybe NodeParts),
    -- | the path of transactions into the pool of the fleet
    -- ("Haskoin.Store.Ingest.Run"), in either mode
    ingest :: !Ingester,
    -- | the chain as its readers see it ('nodeChainView')
    chainView :: !ChainView,
    -- | the health of these parts as @\/health@ reads it ('nodeHealth')
    health :: !NodeHealth,
    -- | the block store that the peer-to-peer node feeds: 'Nothing' for a
    -- store that follows a node, whose follower is no block store of
    -- peers
    block :: !(Maybe BlockStore),
    -- | the store as a member of its fleet ('storeMember'), made here
    -- because it is given the validation
    member :: !(Maybe Member),
    -- | the node of haskoin-node itself, and what it serves to peers, for
    -- 'withServing': 'Nothing' for a store that follows a node
    p2p :: !(Maybe (Node, Serving))
  }

-- | The mode of a store, from its configuration: the link to the node
-- that it follows, or 'Nothing' for a store of peers. It comes first: a
-- configuration that makes no sense stops the store, with a
-- t'StartupError' that says why, before Redis and the database are
-- opened.
--
-- * The RPC without the ZeroMQ socket is refused: nothing would say when
--   the node moves, and the store reads nothing on a clock.
-- * The ZeroMQ socket without the RPC is refused: nothing could be asked.
-- * Peers with a node to follow are refused: a store that follows a node
--   has no peer-to-peer node.
-- * The node's blocks folder without a node is refused: the store of
--   peers has no node whose files it could share.
nodeMode :: StoreConfig -> IO (Maybe LinkConfig)
nodeMode cfg = case (cfg.followRpc, cfg.followZmq) of
  (Nothing, Nothing)
    | Just _ <- cfg.followBlocks ->
        refuse "The node's blocks folder (--node-blocks) is given without the node (--node-rpc and --node-zmq)"
    | otherwise -> return Nothing
  (Just _, Nothing) ->
    refuse
      "The RPC of the node (--node-rpc) is given without its ZeroMQ socket (--node-zmq): \
      \the store follows a node by what it publishes, and asks nothing on a clock, so it needs both"
  (Nothing, Just _) ->
    refuse "The ZeroMQ socket of the node (--node-zmq) is given without its RPC (--node-rpc): give both"
  (Just url, Just address)
    | not (null cfg.initPeers) || cfg.discover ->
        refuse
          "A store that follows a node (--node-rpc) has no peers: \
          \--peer and --discover cannot be given with it"
    | otherwise -> do
        zmq <- either (refuse . T.pack) return (parseZmqAddress address)
        return . Just $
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

-- | Whether a store looks for peers on the network, from what it was
-- given: whether @--discover@ (or @DISCOVER@) was, whether any @--peer@
-- was, and whether @--node-rpc@ was.
--
-- A store that was given nothing to connect to looks for peers, as it
-- always did. A store that follows a node has no peers, and does not
-- look for any; an explicit @--discover@ with @--node-rpc@ is refused
-- ('nodeMode').
discoveryOn :: Bool -> Bool -> Bool -> Bool
discoveryOn discover peers rpc = discover || (not peers && not rpc)

-- | Start the half of the store of its mode ('nodeMode'), on the database
-- given, with the events of the store published to the publisher given,
-- while the action runs. Everything is stopped when the action returns.
withStoreNode ::
  StoreConfig ->
  Maybe LinkConfig ->
  StoreFiles ->
  Maybe Redis.Connection ->
  DatabaseReader ->
  Publisher StoreEvent ->
  (Started -> IO a) ->
  IO a
withStoreNode cfg mode files = case mode of
  Just lc -> withFollowing cfg lc files
  Nothing -> withPeers cfg

-- | Follow a node: the member of the fleet, the path into the pool, the
-- follower and the link, in that order ("Haskoin.Store.Follower").
--
-- The link keeps a session up for as long as it can
-- ('Haskoin.Store.Node.Link.keepLinked'). In a session, the node is
-- checked ('checkNode'), its mempool is a feed of the path into the pool
-- ('withFeed'), and what it publishes is heard: the ids of transactions
-- go to the feed, a new block or a loss wakes the follower, and a loss
-- makes the feed read the whole mempool again. The session ends when a
-- call of the RPC fails ('awaitDown') or the subscription does.
withFollowing ::
  StoreConfig ->
  LinkConfig ->
  StoreFiles ->
  Maybe Redis.Connection ->
  DatabaseReader ->
  Publisher StoreEvent ->
  (Started -> IO a) ->
  IO a
withFollowing cfg lc files redis db pub action = do
  lk <- newNodeLink lc
  -- a store that shares the node's files watches them from its start
  source <- case files of
    OwnStoreFiles -> return FromRpc
    SharedStoreFiles shared -> FromFiles <$> startShared cfg.net shared db
  -- nothing is judged: the node is the judge of what it takes
  member <- storeMember cfg redis db Nothing
  -- the follower, once it runs, for the path into the pool, which starts
  -- before it so that the follower can tell it of each block
  ref <- newIORef Nothing
  withIngest (followIngestCfg cfg db member ref) $ \ing ->
    withFollower (followerCfg lk ing member source) $ \follower -> relocating follower source $ do
      writeIORef ref (Just follower)
      withAsync (keepLinked lk (session lk ing follower)) $ \linking ->
        withAsync (probing lk (probed follower)) $ \probe -> do
          link linking
          link probe
          action
            Started
              { parts = Nothing,
                ingest = ing,
                chainView = followerChainView db follower,
                health = followHealth cfg db lk ing follower,
                block = Nothing,
                member,
                p2p = Nothing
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
    followerCfg lk ing member source =
      FollowerConfig
        { importer =
            ImporterConfig
              { pub,
                db,
                net = cfg.net,
                onBest = \h -> do
                  mapM_ (`noteBest` h) member
                  atomically (ingestLookSTM ing),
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
    session lk ing follower = do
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
          withFeed ing (linkFeed lk) $ \feed ->
            race_ (atomically (awaitDown lk)) (subscribe lk (heard follower feed first))
    heard follower feed first = \case
      HeardTxs hs -> do
        -- a transaction that the store has in a block, announced as one
        -- that the node takes into its mempool: the node took that block
        -- back. This is how a forced disconnect (@invalidateblock@,
        -- @parkblock@), which publishes no @hashblock@, is heard on
        -- Bitcoin Cash Node, which has no @sequence@, when the blocks
        -- held more than their coinbases
        back <- anyM confirmedIn hs
        atomically $ do
          when back (followerWakeSTM follower)
          feedNamedSTM feed hs
      HeardBlock _ -> atomically (followerWakeSTM follower)
      -- Bitcoin Core says each block that it connects or disconnects,
      -- a forced disconnect of blocks of coinbases alone included; the
      -- events of its mempool are for the mirror of its mempool
      HeardSequence evs ->
        when (any blockEvent evs) (atomically (followerWakeSTM follower))
      -- the first is the subscription made: the feed reads the mempool
      -- as it comes, and the follower walks
      Missed -> do
        again <- not <$> readIORef first
        writeIORef first False
        -- a new session: the node may have started again
        atomically $ do
          if again then followerWakeSTM follower else followerRelinkedSTM follower
          when again (feedRereadSTM feed)
    confirmedIn = confirmedIn' db
    blockEvent = \case
      BlockConnected _ -> True
      BlockDisconnected _ -> True
      MempoolEvent _ -> False
    -- a probe of @\/health@ that finds a best block that the follower does
    -- not know wakes it: how it follows a node in its initial download,
    -- which publishes no block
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

-- | The health of a store that follows a node: no peer, the link with
-- its two connections, the follower's stop as the consensus, no
-- validation, and the path into the pool. A request of @\/health@ asks for
-- a probe of the link ('nodeAsked').
followHealth :: StoreConfig -> DatabaseReader -> Link.NodeLink -> Ingester -> Follower -> NodeHealth
followHealth cfg db lk ing follower =
  NodeHealth
    { peerCount = return 0,
      peers = return [],
      links = do
        rpc <- readTVarIO lk.rpcUp
        zmq <- readTVarIO lk.zmqUp
        return [NodeLink "json-rpc" rpc, NodeLink "zmq" zmq],
      consensus = followerConsensus follower,
      validation = validationStatus cfg.net db Nothing,
      mempool = mempoolOf <$> ingestState ing,
      pending = (.pending) <$> ingestState ing,
      asked = nodeAsked lk
    }

-- | What the path into the pool needs of a store that follows a node,
-- with the follower once it runs: whether the best block of the database
-- is the node's best block, how far the store is from it, and whether it
-- took a block back. There is no peer in this mode: the node is a feed
-- ('withFeed'), which is a source, a node of the operator, answers in
-- order and is trusted, whatever the functions about peers say.
followIngestCfg ::
  StoreConfig ->
  DatabaseReader ->
  Maybe Member ->
  IORef (Maybe Follower) ->
  IngestConfig
followIngestCfg cfg db member ref =
  IngestConfig
    { net = cfg.net,
      config = sweeps cfg,
      member,
      inSync = ask followerSynced False,
      source = \_ -> return False,
      own = \_ -> return False,
      inOrder = \_ -> return False,
      fromRpc = \_ -> return False,
      behind = ask followerBehind 0,
      reverted = ask followerReverted False,
      fleet = fleetPool db <$> member,
      stats = cfg.stats,
      logger = withSource "Ingest" cfg.logger
    }
  where
    -- before the follower runs, the store is in sync with nothing
    ask :: (Follower -> IO x) -> x -> IO x
    ask f none = readIORef ref >>= maybe (return none) f

-- | The bounds and the waits of the path into the pool, from the
-- configuration.
sweeps :: StoreConfig -> Ingest.Config
sweeps cfg =
  defaultConfig
    { sweepWait = max 1 (round (cfg.mempoolWait * 1000)),
      sweepGap = cfg.clocks.readGap,
      sweepFast = cfg.clocks.readFast,
      sweepEvery = cfg.clocks.readEvery
    }

-- | What the fleet says of its pool (t'Haskoin.Store.Ingest.Run.FleetPool'). The tip first, then
-- the count of emptyings: the member counts an emptying of the pool
-- before it notes the tip that emptied it ('Haskoin.Store.Fleet.Member.memberTick'), so a tip read
-- here comes with its emptying.
fleetPool :: DatabaseReader -> Member -> IO FleetPool
fleetPool db m = do
  tip <- readTVarIO m.tip
  best <- Q.getBestBlock db
  emptied <- readTVarIO m.refills
  let atTip = case (tip, best) of
        (Just t, Just b) -> t == b
        -- no tip, or no block: the pool is at no block of this store's
        _ -> False
  return FleetPool {emptied, atTip}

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

-- | How the mempool stands, for @\/health@, from what the path into the
-- pool last said.
mempoolOf :: IngestState -> MempoolHealth
mempoolOf path =
  MempoolHealth
    { sources = fromIntegral path.sources,
      dirty = path.dirty,
      known = fromIntegral path.known,
      held = fromIntegral path.held,
      synced = path.standing == PoolSynced,
      sourced = path.sources > 0,
      -- the same state as @synced@: a pool that is synced is primed
      primed = path.everSynced
    }

-- | Start the peer-to-peer node, the validation, the member of the fleet,
-- the path into the pool and the block store, in that order; forward the
-- events of the node to them while the action runs.
withPeers ::
  StoreConfig ->
  Maybe Redis.Connection ->
  DatabaseReader ->
  Publisher StoreEvent ->
  (Started -> IO a) ->
  IO a
withPeers cfg redis db pub action =
  withPublisher $ \node_pub ->
    withSubscription node_pub $ \node_sub -> do
      serving <- newServing cfg.net db
      withNode (nodeCfg cfg db node_pub serving) $ \node -> do
        validation <- storeValidation cfg node db
        member <- storeMember cfg redis db (fst <$> validation)
        -- whether the store ever had the blocks of its nodes
        begun <- newIORef False
        -- the best block of the database when the runner last looked
        lastBest <- newIORef Nothing
        withIngest (ingestCfg begun lastBest cfg node db member validation) $ \ingest ->
          withBlockStore (blockStoreCfg cfg node pub db member ingest validation) $ \block_store ->
            withAsync (nodeForwarder block_store ingest pub node_sub) $ \fwd -> do
              link fwd
              let parts =
                    NodeParts
                      { peerMgr = node.peerMgr,
                        chain = node.chain,
                        connect = cfg.connect,
                        validation
                      }
              action
                Started
                  { parts = Just parts,
                    ingest,
                    chainView = nodeChainView cfg.net node.chain,
                    health = nodeHealth cfg db parts ingest block_store,
                    block = Just block_store,
                    member,
                    p2p = Just (node, serving)
                  }

-- | The chain as its readers see it, from the header chain of haskoin-node:
-- the one implementation of t'ChainView' while the store takes its
-- headers from peers. Temporary: a store that follows a bitcoind asks it.
--
-- The searches by time are those of haskoin-core over the headers
-- ('firstGreaterOrEqual', 'lastSmallerOrEqual', and
-- 'firstGreaterOrEqualEither' with the median time past, 'mtp'), run on
-- the database of headers of the chain.
nodeChainView :: Network -> Chain -> ChainView
nodeChainView net ch =
  ChainView
    { best = headerOf <$> chainGetBest ch,
      ancestor = \height tip ->
        chainGetBlock ch (headerHash tip.header) >>= \case
          Nothing -> return (Left ("the header chain has no block " <> show (blockHashToHex (headerHash tip.header))))
          Just node -> fmap (fmap headerOf) <$> chainGetAncestorEither ch height node,
      firstAtOrAfter = \q -> fmap hashOf <$> chainRunHeaders ch (firstGreaterOrEqual net (byTime q)),
      lastAtOrBefore = \q -> fmap hashOf <$> chainRunHeaders ch (lastSmallerOrEqual net (byTime q)),
      firstMtpAtOrAfter = \q -> fmap (fmap hashOf) <$> chainRunHeaders ch (firstGreaterOrEqualEither net (byMtp q))
    }
  where
    headerOf node = ChainHeader {header = node.header, height = node.height}
    hashOf node = headerHash node.header
    byTime :: (BlockHeaders n) => UnixTime -> BlockNode -> n Ordering
    byTime q node = return (fromIntegral node.header.timestamp `compare` q)
    byMtp :: (BlockHeaders n) => UnixTime -> BlockNode -> n (Either String Ordering)
    byMtp q node = fmap (\t -> fromIntegral t `compare` q) <$> mtp node

-- | What @\/health@ and @\/peers@ read of the peer-to-peer node, the
-- validation and the path into the pool, for a store of peers.
-- Temporary: it goes with the peer-to-peer node ('followHealth' is the
-- other mode).
nodeHealth :: StoreConfig -> DatabaseReader -> NodeParts -> Ingester -> BlockStore -> NodeHealth
nodeHealth cfg db parts ingest block =
  NodeHealth
    { peerCount = length <$> network,
      peers = mapMaybe peerInfo <$> network,
      -- no node is followed
      links = return [],
      consensus = consensusHealth <$> blockStoreConsensus block,
      -- what the store validates is said with its health, and decides
      -- nothing of it ("Haskoin.Store.Validate.Status")
      validation = validationStatus cfg.net db parts.validation,
      -- how the store stands with the mempool of its nodes is what the
      -- path into the pool last said
      mempool = mempoolOf <$> ingestState ingest,
      pending = (.pending) <$> ingestState ingest,
      asked = return ()
    }
  where
    network = getPeers parts.peerMgr
    peerInfo op = do
      ver <- op.version
      return
        PeerInfo
          { userAgent = ver.userAgent.get,
            address = show op.address,
            -- Signed, as the peer sent it. See 'PeerInfo'.
            version = ver.version,
            services = ver.services,
            relay = ver.relay
          }
-- | Whether a peer is a node of the operator: those that the store was
-- given ('initPeers'), unless it was told that they are not
-- ('foreignPeers').
--
-- A peer is known by its address, as haskoin-node names a peer, and the
-- names of 'initPeers' are resolved here as haskoin-node resolves them
-- ('toSockAddr'), each time that it is asked. A name that resolves to
-- another address by then makes a node of the operator a stranger: what
-- the store cannot verify of it comes late, and nothing is taken that
-- should not be.
ownPeer :: StoreConfig -> Peer -> IO Bool
ownPeer cfg p
  | cfg.foreignPeers = return False
  | otherwise = do
      given <- concat <$> mapM (toSockAddr cfg.net) cfg.initPeers
      return (show p `elem` map show given)

-- | The validation of a store that validates, with the chain of the blocks
-- that passed it: the header chain of the node, which keeps the marks of
-- the blocks that failed ("Haskoin.Store.Validate.Chain"). A store that
-- carries the hash of its coin set and has none for its best block works
-- it out here, from every unspent output of the database
-- ('Haskoin.Store.Validate.Coins.ensureCoinHash'), before any block is
-- imported.
storeValidation :: StoreConfig -> Node -> DatabaseReader -> IO (Maybe (Validation, ValidChain))
storeValidation cfg node db = forM cfg.validation $ \settings -> do
  vc <- newValidChain node.chain db
  v <- newValidation cfg.net settings (validHeaders vc)
  ensureCoinHash (logAt LevelInfo (withSource "Validation" cfg.logger)) db settings.commitment
  return (v, vc)

-- | Configuration of the block store, from the store configuration.
blockStoreCfg ::
  StoreConfig ->
  Node ->
  Publisher StoreEvent ->
  DatabaseReader ->
  Maybe Member ->
  Ingester ->
  Maybe (Validation, ValidChain) ->
  BlockStoreConfig
blockStoreCfg cfg node pub db member ingest validation =
  BlockStoreConfig
    { chain = node.chain,
      peerMgr = node.peerMgr,
      pub = pub,
      db = db,
      net = cfg.net,
      -- the member takes its view of the block, the path into the pool
      -- looks at whether the store is in sync now, and the chain of the
      -- node learns the tip that the store validated, from which the
      -- anti-DoS threshold of its header sync counts
      onBest = \h -> do
        mapM_ (`noteBest` h) member
        atomically (ingestLookSTM ingest)
        -- a store that serves tells its peers of the block too
        if cfg.peering.serve then tellTip node db else chainNewTip node.chain h,
      blockWindow = cfg.blockWindow,
      peerTimeout = cfg.peerTimeout,
      blockStall = cfg.blockStall,
      blockPing = cfg.blockPing,
      stats = cfg.stats,
      validation,
      -- no peer is a node whose word is taken: a store that follows a
      -- node has no block store of peers
      trusted = const False,
      settled = cfg.settled,
      fleetHeight = fleetHeightOf db member,
      retired = retiredOf member,
      logger = withSource "BlockStore" cfg.logger
    }

-- | What the path into the pool needs of the store ("Haskoin.Store.Ingest.Run"):
-- the member of the fleet, whether the best block of the database is the
-- best header of the node, and the first time whether the node has the
-- headers of its peers too, which peers give their mempools when asked,
-- as the model of each peer's node says ('judgeMessage'), which are
-- nodes of the operator ('ownPeer'), which answer in order (the node
-- through its RPC), how far the chain moved, back to where the best
-- block of the database and the best header split and on to the header,
-- and what the fleet says of its pool.
ingestCfg ::
  IORef Bool ->
  IORef (Maybe BlockHash) ->
  StoreConfig ->
  Node ->
  DatabaseReader ->
  Maybe Member ->
  Maybe (Validation, ValidChain) ->
  IngestConfig
ingestCfg begun lastBest cfg node db member validation =
  IngestConfig
    { net = cfg.net,
      config = sweeps cfg,
      member,
      -- The first time, the headers too: while the node still takes
      -- them, two thousand at a time, the database catches up with the
      -- last of those that it has again and again, and is at no tip. Not
      -- whether the chain is in sync, which also asks for a block of
      -- the last two hours: a network where none was found has a tip.
      --
      -- Only the first time. A store that had its blocks and has no
      -- peer for a moment, or a peer that owes it headers, is in sync
      -- when its database is at its best header, as it always was.
      inSync = do
        best <- Q.getBestBlock db
        top <- maybe (chainGetBest node.chain) (validBest . snd) validation
        let level = best == Just (headerHash top.header)
        had <- readIORef begun
        if had || not level
          then return level
          else do
            headers <- chainHasHeaders node.chain
            when headers (writeIORef begun True)
            return headers,
      source = \p -> (== Allowed) <$> judgeMessage p MMempool,
      own = ownPeer cfg,
      -- no peer answers in order: the node that a store follows is a
      -- feed, in the other mode
      inOrder = \_ -> return False,
      fromRpc = \_ -> return False,
      behind = do
        top <- chainGetBest node.chain
        here <- maybe (return Nothing) (chainGetBlock node.chain) =<< Q.getBestBlock db
        case here of
          -- no block yet: the whole chain is ahead
          Nothing -> return (fromIntegral top.height)
          Just b ->
            chainGetSplitBlock node.chain b top >>= \case
              Just split -> return (fromIntegral (top.height - split.height) + fromIntegral (b.height - split.height))
              -- no block in common: all of both
              Nothing -> return (fromIntegral top.height + fromIntegral b.height),
      -- The best block of the database is compared with the one of the
      -- last look: a block that is no ancestor of the new one was taken
      -- back. One that the header chain does not know is taken for a
      -- block taken back: the sources are read once more, which costs a
      -- reading and loses nothing, where taking it for none could lose
      -- what the node put back in its mempool.
      reverted = do
        best <- Q.getBestBlock db
        was <- readIORef lastBest
        writeIORef lastBest best
        case (was, best) of
          (Just old, Just new)
            | old /= new -> do
                o <- chainGetBlock node.chain old
                n <- chainGetBlock node.chain new
                case (o, n) of
                  (Just ob, Just nb) ->
                    chainGetSplitBlock node.chain ob nb <&> \case
                      Just split -> headerHash split.header /= old
                      Nothing -> True
                  _ -> return True
          -- the first look, or the same block
          _ -> return False,
      fleet = fleetPool db <$> member,
      stats = cfg.stats,
      logger = withSource "Ingest" cfg.logger
    }

-- | Serve the peers of the node while an action runs, if the store
-- serves, as t'Haskoin.Store.Peer.Peering' says: the application of the store
-- learns the block store and the member, the node learns the tip of the
-- store, and every transaction that enters the pool of the fleet, of the
-- events given, is passed to the node to announce ('relayPool').
withServing :: StoreConfig -> Started -> Publisher StoreEvent -> IO a -> IO a
withServing cfg started events action = case (started.p2p, started.block) of
  (Just (node, serving), Just block) | cfg.peering.serve -> do
    let late = Late {chain = node.chain, block, member = started.member}
    atomically (writeTVar serving.late (Just late))
    tellTip node serving.db
    withSubscription events $ \sub ->
      withAsync (relayPool serving node sub) $ \a -> link a >> action
  -- a store that does not serve, or that follows a node and has no
  -- peer-to-peer node
  _ -> action

-- | Tell the node of the best block of the store, if its header chain has
-- it, as the tip of the application has moved ('nodeNewTip'): its peers
-- are told as each asked to be, and the chain counts its anti-DoS
-- threshold from it.
tellTip :: Node -> DatabaseReader -> IO ()
tellTip node db =
  Q.getBestBlock db >>= mapM_ (\h -> chainGetBlock node.chain h >>= mapM_ (\n -> nodeNewTip node [n.header]))

-- | Configuration of the node, from the store configuration. The node keeps its
-- headers in the default column family of the store database. A store
-- that serves gives the node its application ("Haskoin.Store.Peer"),
-- its listeners and its slots for inbound peers.
nodeCfg ::
  StoreConfig ->
  DatabaseReader ->
  Publisher NodeEvent ->
  Serving ->
  NodeConfig
nodeCfg cfg db pub serving =
  NodeConfig
    { maxPeers = cfg.maxPeers,
      db = db.db,
      cf = Nothing,
      peers = cfg.initPeers,
      discover = cfg.discover,
      pub = pub,
      address =
        NetworkAddress
          0
          (inetHostAddress 0 0),
      net = cfg.net,
      timeout = cfg.peerTimeout,
      maxPeerLife = cfg.maxPeerLife,
      connect = cfg.connect,
      logger = nodeLogger cfg.logger,
      permissions = cfg.peerPermissions,
      listen = if cfg.peering.serve then cfg.peering.listen else [],
      maxInbound = if cfg.peering.serve then cfg.peering.maxInbound else 0,
      v2Transport = cfg.peering.v2Transport,
      application = if cfg.peering.serve then storeApplication serving else noApplication cfg.net
    }

-- | Forward every node event to the block store and the store publisher, forever.
nodeForwarder ::
  BlockStore ->
  Ingester ->
  Publisher StoreEvent ->
  Inbox NodeEvent ->
  IO ()
nodeForwarder b ing pub sub =
  loopForever $ receive sub >>= atomically . storeDispatch b ing pub

-- | Dispatcher of node events. Of the peers that the store connected to,
-- connections, blocks, transactions,
-- inventories and not-found messages go to the block store; peer events,
-- pongs, transaction announcements and rejections are published as store
-- events; new best headers go to the block store.
storeDispatch ::
  BlockStore ->
  Ingester ->
  Publisher StoreEvent ->
  NodeEvent ->
  STM ()
storeDispatch _ _ pub (PeerEvent pe)
  -- A peer that connected to the store is run whole by the protocol
  -- machine of its connection: it takes the blocks and transactions of
  -- that peer through the application ("Haskoin.Store.Peer"), and the
  -- block store and the path into the pool, which fetch from the peers
  -- that the store chose, never see it.
  | Just p <- peerOf pe,
    not p.chained =
      case pe of
        PeerConnected _ -> publishSTM (StorePeerConnected p) pub
        PeerDisconnected _ -> publishSTM (StorePeerDisconnected p) pub
        _ -> return ()
  where
    peerOf = \case
      PeerConnected p -> Just p
      PeerDisconnected p -> Just p
      PeerMessage p _ -> Just p
storeDispatch b ing pub (PeerEvent pe) =
  case pe of
    PeerConnected p -> do
      publishSTM (StorePeerConnected p) pub
      blockStorePeerConnectSTM p b
      ingestPeerUpSTM p ing
    PeerDisconnected p -> do
      publishSTM (StorePeerDisconnected p) pub
      blockStorePeerDisconnectSTM p b
      ingestPeerDownSTM p ing
    PeerMessage p msg ->
      case msg of
        MPong (Pong n) -> do
          publishSTM (StorePeerPong p n) pub
          blockStorePongSTM p n b
          ingestPongSTM p n ing
        -- the headers of a message are a chain: the last says what the
        -- peer has
        MHeaders (Headers hs)
          | (h, _) : _ <- reverse hs -> blockStoreAnnouncedSTM p [headerHash h] b
        MBlock block ->
          blockStoreBlockSTM p block b
        MTx tx ->
          ingestTxSTM p tx ing
        MNotFound (NotFound is) -> do
          let blocks =
                [ BlockHash h
                | InvVector t h <- is,
                  t == InvBlock || t == InvWitnessBlock
                ]
              -- with the witness ids of a peer that relays by them,
              -- which the path into the pool asked for as they are
              txs =
                [ TxHash h
                | InvVector t h <- is,
                  t == InvTx || t == InvWitnessTx || t == InvWTx
                ]
          unless (null blocks) $ blockStoreNotFoundSTM p blocks b
          unless (null txs) $ ingestMissingSTM p txs ing
        MInv (Inv is) -> do
          let txs =
                [ TxHash h
                | InvVector t h <- is,
                  t == InvTx || t == InvWitnessTx
                ]
              blocks =
                [ BlockHash h
                | InvVector t h <- is,
                  t == InvBlock || t == InvWitnessBlock
                ]
              -- a peer that negotiated wtxidrelay (BIP 339) names
              -- transactions by witness id
              witnessed = [TxHash h | InvVector InvWTx h <- is]
          publishSTM (StoreTxAnnounce p (txs <> witnessed)) pub
          unless (null blocks) $ blockStoreAnnouncedSTM p blocks b
          unless (null txs) $ ingestNamedSTM p txs ing
          unless (null witnessed) $ ingestNamedWitnessSTM p witnessed ing
        -- A reject that names no transaction hash cannot be attributed to a
        -- transaction and falls through to the catch-all below.
        MReject Reject {message = MCTx, extra = Just h, code, reason} ->
          publishSTM (StoreTxReject p (TxHash h) code reason.get) pub
        _ -> return ()
storeDispatch b ing _ (ChainEvent (ChainBestBlock bn)) = do
  blockStoreHeadSTM bn b
  -- a new best header: the store may be out of sync now
  ingestLookSTM ing
storeDispatch _ _ _ (ChainEvent _) = return ()
