-- |
-- Module      : Haskoin.Store.Manager.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The half of the wiring of a store that takes its blocks and its
-- transactions from the network: the peer-to-peer node of haskoin-node,
-- with the node of the operator as one of its peers
-- ("Haskoin.Store.NodePeer"), the validation, the path of transactions
-- into the pool ("Haskoin.Store.Ingest.Run"), the block store that the
-- node feeds, the forwarding of the events of the node, and the serving of
-- peers.
--
-- = Why apart
--
-- The store is to follow a bitcoind through its RPC and its ZeroMQ socket
-- instead (@docs\/concurrency.md@, "The parts of a store"). This half is
-- then replaced, and "Haskoin.Store.Manager.Fleet", the database, Redis
-- and the fleet, stays. So everything that the rest of the store reads of
-- this half goes through two plain records, which are built here and
-- nowhere else:
--
-- * t'ChainView' ('nodeChainView'): the best header, a header at a height,
--   the searches by time, from the header chain of haskoin-node;
--
-- * t'NodeHealth' ('nodeHealth'): what @\/health@ and @\/peers@ report of
--   the peers, the node of the operator, the consensus, the validation and
--   the sources of the mempool.
--
-- The web server reads the chain and the health only through them. The
-- rest of t'NodeParts' is read by the tests, and by the publishing of
-- transactions, which hands them to the peers ("Haskoin.Store.Web.Publish").
-- Both records and this module are temporary: a store that follows a
-- bitcoind builds the records from it.
module Haskoin.Store.Manager.Node
  ( -- * The parts
    NodeParts (..),
    Started (..),
    OperatorNode,
    operatorNode,
    withStoreNode,
    withServing,

    -- * The seams
    nodeChainView,
    nodeHealth,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM (STM, atomically, readTVarIO, writeTVar)
import Control.Exception (throwIO)
import Control.Monad (forM, join, unless, when)
import Data.Functor ((<&>))
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (isJust, isNothing, mapMaybe)
import Data.Serialize (decode)
import Data.Set qualified as Set
import Database.Redis qualified as Redis
import Haskoin
  ( BlockHash (..),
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
import Haskoin.Store.Data (BlockData (..), MempoolHealth (..), PeerInfo (..), UnixTime)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Views (retiredGenerations)
import Haskoin.Store.Fleet.Member (Member (..), memberTip, noteBest)
import Haskoin.Store.Ingest (Config (sweepEvery, sweepFast, sweepGap, sweepWait), Standing (..), defaultConfig)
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
    withIngest,
  )
import Haskoin.Store.Manager.Config (StoreClocks (..), StoreConfig (..))
import Haskoin.Store.Manager.Fleet (storeMember)
import Haskoin.Store.NodeHealth (NodeHealth (..), NodeLink (..))
import Haskoin.Store.NodePeer
  ( NodeLinks (..),
    NodePeer (..),
    lacksZmq,
    newNodeLinks,
    nodePeerAddress,
    nodePeerConnect,
    nodePeerName,
  )
import Haskoin.Store.NodeRpc (nodeSession)
import Haskoin.Store.NodeZmq (parseZmqAddress)
import Haskoin.Store.Peer (Late (..), Peering (..), Serving (..), newServing, relayPool, storeApplication)
import Haskoin.Store.Validate (Validation, ValidationConfig (..), newValidation)
import Haskoin.Store.Validate.Chain (ValidChain, newValidChain, validBest, validHeaders)
import Haskoin.Store.Validate.Coins (ensureCoinHash)
import Haskoin.Store.Validate.Status (validationStatus)
import NQE (Inbox, Publisher, publishSTM, receive, withPublisher, withSubscription)
import Network.Socket (SockAddr (..))

-- | The parts of the peer-to-peer node of a running store, given with it
-- ('Haskoin.Store.Manager.Store'): for the tests, which look into them,
-- and for the publishing of transactions, which hands them to the peers
-- and asks the path into the pool for them. The rest of the store reads
-- them through t'ChainView' and t'NodeHealth' only. Temporary: they go
-- with the peer-to-peer node.
data NodeParts = NodeParts
  { -- | peer manager of the node
    peerMgr :: !PeerMgr,
    -- | block header chain of the node
    chain :: !Chain,
    -- | the path of transactions from the peers to the pool of the fleet
    -- ("Haskoin.Store.Ingest.Run")
    ingest :: !Ingester,
    -- | how the store opens a connection to a node, for those it makes
    -- besides the ones of the peer manager
    -- ("Haskoin.Store.Web.Publish")
    connect :: !(SockAddr -> WithConnection),
    -- | the validation of the store, and the chain of the blocks that
    -- passed it; 'Nothing' for one that validates nothing
    validation :: !(Maybe (Validation, ValidChain)),
    -- | whether the RPC and the ZeroMQ socket of the node of the operator
    -- are connected, for a store that has its RPC (@--node-rpc@): they
    -- are no peers, and @\/health@ names them apart
    nodeLinks :: !(Maybe NodeLinks)
  }

-- | What 'withStoreNode' started, for "Haskoin.Store.Manager" to start
-- the rest around and to make the t'Haskoin.Store.Manager.Store' of.
data Started = Started
  { -- | the parts, as the store gives them
    parts :: !NodeParts,
    -- | the chain as its readers see it ('nodeChainView')
    chainView :: !ChainView,
    -- | the health of these parts as @\/health@ reads it ('nodeHealth')
    health :: !NodeHealth,
    -- | the block store, which the node feeds
    block :: !BlockStore,
    -- | the store as a member of its fleet ('storeMember'), made here
    -- because it is given the validation
    member :: !(Maybe Member),
    -- | the node of haskoin-node itself, and what it serves to peers, for
    -- 'withServing'
    p2p :: !Node,
    serving :: !Serving
  }

-- | The node of the operator through its RPC, made before anything else
-- starts ('operatorNode'): the connections to it, and whether it is the
-- only node of the operator that is a peer, asked of the peer manager once
-- there is one.
data OperatorNode = OperatorNode
  { links :: !(Maybe NodeLinks),
    alone :: !(IORef (IO Bool))
  }

-- | The configuration of a store with the node of the operator as one of
-- its peers, if it has its RPC (@withNodePeer@), and that node. It comes
-- first: an address of ZeroMQ that cannot be read stops the store before
-- Redis and the database are opened.
operatorNode :: StoreConfig -> IO (StoreConfig, OperatorNode)
operatorNode cfg0 = do
  -- whether the node peer is the only node of the operator that is a
  -- peer: asked of the peer manager, which is not there yet
  alone <- newIORef (return True)
  (cfg, links) <- withNodePeer (join (readIORef alone)) cfg0
  return (cfg, OperatorNode {links, alone})

-- | Start the peer-to-peer node, the validation, the member of the fleet,
-- the path into the pool and the block store, in that order, on the
-- database given, with the events of the store published to the
-- publisher given; forward the events of the node to them while the
-- action runs. Everything is stopped when the action returns.
withStoreNode ::
  StoreConfig ->
  OperatorNode ->
  Maybe Redis.Connection ->
  DatabaseReader ->
  Publisher StoreEvent ->
  (Started -> IO a) ->
  IO a
withStoreNode cfg operator redis db pub action =
  withPublisher $ \node_pub ->
    withSubscription node_pub $ \node_sub -> do
      serving <- newServing cfg.net db
      withNode (nodeCfg cfg db node_pub serving) $ \node -> do
        writeIORef operator.alone (onlyNodePeer cfg node)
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
                        ingest,
                        connect = cfg.connect,
                        validation,
                        nodeLinks = operator.links
                      }
              action
                Started
                  { parts,
                    chainView = nodeChainView cfg.net node.chain,
                    health = nodeHealth cfg db parts block_store,
                    block = block_store,
                    member,
                    p2p = node,
                    serving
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
-- validation and the path into the pool: the one implementation of
-- t'NodeHealth' while the store takes its blocks from peers. Temporary: a
-- store that follows a bitcoind reports on the node instead.
--
-- The node of the operator through its RPC is a peer of the peer manager,
-- and is left out of the peers: @\/health@ names its connections apart.
nodeHealth :: StoreConfig -> DatabaseReader -> NodeParts -> BlockStore -> NodeHealth
nodeHealth cfg db parts block =
  NodeHealth
    { peerCount = length <$> network,
      peers = mapMaybe peerInfo <$> network,
      links = linksOf parts.nodeLinks,
      consensus = consensusHealth <$> blockStoreConsensus block,
      -- what the store validates is said with its health, and decides
      -- nothing of it ("Haskoin.Store.Validate.Status")
      validation = validationStatus cfg.net db parts.validation,
      -- how the store stands with the mempool of its nodes is what the
      -- path into the pool last said
      mempool = mempoolOf <$> ingestState parts.ingest,
      pending = (.pending) <$> ingestState parts.ingest
    }
  where
    network = filter ((/= nodePeerAddress) . (.address)) <$> getPeers parts.peerMgr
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

-- | The connections to the node of the operator, now: its RPC, and its
-- ZeroMQ socket if the store was given one. None for a store without
-- @--node-rpc@.
linksOf :: Maybe NodeLinks -> IO [NodeLink]
linksOf = \case
  Nothing -> return []
  Just ls -> do
    rpc <- readTVarIO ls.rpc
    zmq <- mapM readTVarIO ls.zmq
    return (NodeLink "json-rpc" rpc : [NodeLink "zmq" up | Just up <- [zmq]])

-- | The configuration of a store that has the RPC of a node, with that
-- node as one more of its peers ("Haskoin.Store.NodePeer"): it is named
-- among the peers that the store was given, and a connection to its
-- address is a pipe in memory. Any other store is left as it is. With
-- whether no other node of the operator is a peer of the store.
--
-- The address of its ZeroMQ socket is expected with it. A store without
-- it has the peer all the same, which then asks the node every five
-- seconds, and says so with a warning here and in its health.
--
-- An address of ZeroMQ that cannot be read stops the store, as any
-- option that makes no sense does.
--
-- Given too is whether each connection to the node is up, a t'NodeLinks',
-- for @\/health@. The node takes a slot of the peer manager, which counts
-- it among its peers: the store gives that one more slot ('nodeCfg'),
-- so that @--max-peers@ counts the peers of the network alone.
withNodePeer :: IO Bool -> StoreConfig -> IO (StoreConfig, Maybe NodeLinks)
withNodePeer alone cfg = case cfg.nodePeerRpc of
  Just url -> do
    zmq <- forM cfg.nodePeerZmq (either (throwIO . userError) return . parseZmqAddress)
    session <- nodeSession cfg.nodePeerRpcSocket
    links <- newNodeLinks (isJust zmq)
    let logger = withSource "Node RPC" cfg.logger
        peer = NodePeer {net = cfg.net, session, url, zmq, every = cfg.clocks.nodePoll, alone, links, logger}
        connect sa
          | sa == nodePeerAddress = nodePeerConnect peer
          | otherwise = cfg.connect sa
    when (isNothing zmq) (logAt LevelWarn logger lacksZmq)
    return (cfg {initPeers = cfg.initPeers <> [nodePeerName], connect} :: StoreConfig, Just links)
  Nothing -> return (cfg, Nothing)

-- | Whether a peer is a node of the operator: the node that the store has
-- through its RPC, always, and those that the store was given
-- ('initPeers'), unless it was told that they are not ('foreignPeers').
--
-- A peer is known by its address, as haskoin-node names a peer, and the
-- names of 'initPeers' are resolved here as haskoin-node resolves them
-- ('toSockAddr'), each time that it is asked. A name that resolves to
-- another address by then makes a node of the operator a stranger: what
-- the store cannot verify of it comes late, and nothing is taken that
-- should not be.
ownPeer :: StoreConfig -> Peer -> IO Bool
ownPeer cfg p
  | isNodePeer p = return (isJust cfg.nodePeerRpc)
  | cfg.foreignPeers = return False
  | otherwise = do
      given <- concat <$> mapM (toSockAddr cfg.net) cfg.initPeers
      return (show p `elem` map show given)

-- | Whether a peer is the node that the store has through its RPC.
isNodePeer :: Peer -> Bool
isNodePeer p = show p == show nodePeerAddress

-- | Whether no node of the operator is a peer of the store now but the
-- one that it has through its RPC: every other peer is a stranger, or
-- there is none.
onlyNodePeer :: StoreConfig -> Node -> IO Bool
onlyNodePeer cfg node = do
  peers <- getPeers node.peerMgr
  not . or <$> mapM (ownPeer cfg . (.mailbox)) (filter (not . isNodePeer . (.mailbox)) peers)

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
      -- the node of the operator through its RPC is trusted
      -- ('Haskoin.Store.Validate.FromOwnNode')
      trusted = \p -> isJust cfg.nodePeerRpc && isNodePeer p,
      settled = cfg.settled,
      -- the tip of the fleet, by its record in the database; a tip that
      -- the store does not have counts as the lowest, and holds a fold
      fleetHeight = case member of
        Nothing -> return Nothing
        Just m ->
          memberTip m >>= \case
            Nothing -> return Nothing
            Just tip -> case decode tip of
              Left _ -> return (Just 0)
              Right h -> Just . maybe 0 (.height) <$> Q.getBlock db h,
      retired = \current files -> case member of
        Nothing -> return (Set.delete current files)
        Just m -> retiredGenerations m.views current files,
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
      config =
        defaultConfig
          { sweepWait = max 1 (round (cfg.mempoolWait * 1000)),
            sweepGap = cfg.clocks.readGap,
            sweepFast = cfg.clocks.readFast,
            sweepEvery = cfg.clocks.readEvery
          },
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
      -- the thread of the node through its RPC answers one message after
      -- the other ("Haskoin.Store.NodePeer")
      inOrder = return . isNodePeer,
      -- its transactions are trusted, as its blocks are
      -- ('Haskoin.Store.Fleet.Member.memberOfferFromNode')
      fromRpc = \p -> return (isJust cfg.nodePeerRpc && isNodePeer p),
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
      -- The tip first, then the count of emptyings: the member counts an
      -- emptying of the pool before it notes the tip that emptied it
      -- ('memberTick'), so a tip read here comes with its emptying.
      fleet =
        member <&> \m -> do
          tip <- readTVarIO m.tip
          best <- Q.getBestBlock db
          emptied <- readTVarIO m.refills
          let atTip = case (tip, best) of
                (Just t, Just b) -> t == b
                -- no tip, or no block: the pool is at no block of this
                -- store's
                _ -> False
          return FleetPool {emptied, atTip},
      stats = cfg.stats,
      logger = withSource "Ingest" cfg.logger
    }

-- | Serve the peers of the node while an action runs, if the store
-- serves, as t'Haskoin.Store.Peer.Peering' says: the application of the store
-- learns the block store and the member, the node learns the tip of the
-- store, and every transaction that enters the pool of the fleet, of the
-- events given, is passed to the node to announce ('relayPool').
withServing :: StoreConfig -> Started -> Publisher StoreEvent -> IO a -> IO a
withServing cfg started events action
  | not cfg.peering.serve = action
  | otherwise = do
      let late = Late {chain = node.chain, block = started.block, member = started.member}
      atomically (writeTVar serving.late (Just late))
      tellTip node serving.db
      withSubscription events $ \sub ->
        withAsync (relayPool serving node sub) $ \a -> link a >> action
  where
    serving = started.serving
    node = started.p2p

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
    { -- the node through its RPC takes a slot, and is no peer of the
      -- network: --max-peers counts those alone
      maxPeers = cfg.maxPeers + (if isJust cfg.nodePeerRpc then 1 else 0),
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
