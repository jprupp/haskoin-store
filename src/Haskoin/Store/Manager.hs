-- |
-- Module      : Haskoin.Store.Manager
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Wires the components of a store together: the Redis of its fleet, the
-- RocksDB database, the peer-to-peer node, the block store that imports
-- data, and the store's membership of its fleet ("Haskoin.Store.Fleet.Member"),
-- which keeps the shared mempool and the cache of xpubs in Redis. Node
-- events are forwarded to the block store and turned into 'StoreEvent's.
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
    withStore,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM (STM, TVar, atomically, newTVarIO, readTVarIO, writeTVar)
import Control.Exception (throwIO)
import Haskoin.Store.Exception (bracket)
import Control.Monad (forM, forM_, join, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Functor ((<&>))
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (isJust, isNothing)
import Data.Serialize (Serialize, decode)
import Data.Time.Clock (NominalDiffTime)
import Data.Word (Word32, Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( BlockHash (..),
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
    headerHash,
    inetHostAddress,
  )
import Haskoin.Node
  ( Chain,
    ChainEvent (..),
    Grants (..),
    Judgement (..),
    Node (..),
    NodeConfig (..),
    NodeEvent (..),
    OnlinePeer (..),
    Peer (..),
    PeerEvent (..),
    PeerMgr,
    WithConnection,
    chainGetBest,
    chainGetBlock,
    chainGetSplitBlock,
    chainHasHeaders,
    chainNewTip,
    nodeNewTip,
    getPeers,
    judgeMessage,
    withNode,
  )
import Haskoin.Store.Log (LogLevel (..), Logger, logAt, nodeLogger, withSource)
import Haskoin.Node.Address (toSockAddr)
import Haskoin.Node.Application (noApplication)
import Haskoin.Store.BlockStore
  ( BlockStore,
    BlockStoreConfig (..),
    blockStoreAnnouncedSTM,
    blockStoreBlockSTM,
    blockStoreHeadSTM,
    blockStoreNotFoundSTM,
    blockStorePeerConnectSTM,
    blockStorePeerDisconnectSTM,
    blockStorePongSTM,
    withBlockStore,
  )
import Haskoin.Store.Common
  ( StoreEvent (..),
    loopForever,
  )
import Data.Set qualified as Set
import Haskoin.Store.Data (BlockData (..), DatabaseHealth)
import Haskoin.Store.Database.Views (retiredGenerations)
import Haskoin.Store.BlockFiles (blockFilesConfig, closeBlockFiles)
import Haskoin.Store.Database.BlockIndex (openStoreBlockFiles)
import Haskoin.Store.Settled.Generations (closeGenerations, newGenerations)
import Haskoin.Store.TipLayer.Fold
  ( FoldFailed (..),
    SettledConfig (..),
    checkSettledConfig,
    defaultJoinAt,
    minimumFoldDepth,
    settledConfig,
  )
import Haskoin.Store.Database.Migrate (upgradeDatabase)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    createDataMetrics,
    withLayeredReader,
    withGenerations,
  )
import Haskoin.Store.Database.Stalls (noStall, watchStalls)
import Haskoin.Store.Fleet.Member
  ( Member (..),
    MemberConfig (..),
    memberCacheLoop,
    memberEvents,
    memberLoop,
    memberKeeperLoop,
    newMember,
    noteBest,
    memberTip,
  )
import Haskoin.Store.Fleet.Redis (FleetEvent (..))
import Haskoin.Store.Ingest (Config (sweepEvery, sweepFast, sweepGap, sweepWait), defaultConfig)
import Haskoin.Store.Peer (Late (..), Peering (..), Serving (..), newServing, relayPool, storeApplication)
import Haskoin.Store.Validate (Validation, ValidationConfig (..), newValidation)
import Haskoin.Store.Validate.Chain (ValidChain, newValidChain, validBest, validHeaders)
import Haskoin.Store.Validate.Coins (ensureCoinHash)
import Haskoin.Store.Ingest.Run
  ( IngestConfig (..),
    Ingester,
    FleetPool (..),
    ingestLookSTM,
    ingestMissingSTM,
    ingestNamedSTM,
    ingestNamedWitnessSTM,
    ingestPeerDownSTM,
    ingestPeerUpSTM,
    ingestPongSTM,
    ingestTxSTM,
    withIngest,
  )
import Haskoin.Store.NodePeer
  ( NodeLinks,
    NodePeer (..),
    lacksZmq,
    newNodeLinks,
    nodePeerAddress,
    nodePeerConnect,
    nodePeerName,
    pollEvery,
  )
import Haskoin.Store.NodeRpc (nodeSession)
import Haskoin.Store.NodeZmq (parseZmqAddress)
import Haskoin.Store.Startup (connectRedis, explainDatabase)
import Haskoin.Store.XPub.Service (XPubConfig (..))
import NQE
  ( Inbox,
    Publisher,
    publish,
    publishSTM,
    receive,
    withPublisher,
    withSubscription,
  )
import Network.Socket (SockAddr (..))
import System.Metrics.StatsD
import System.Random (randomIO)

-- | Store mailboxes. Handles to the running components of a store, given by
-- 'withStore'.
data Store = Store
  { -- | peer manager of the node
    peerMgr :: !PeerMgr,
    -- | block header chain of the node
    chain :: !Chain,
    -- | process that imports blocks
    block :: !BlockStore,
    -- | the path of transactions from the peers to the pool of the fleet
    -- ("Haskoin.Store.Ingest.Run")
    ingest :: !Ingester,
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
    -- | how the store opens a connection to a node, for those it makes
    -- besides the ones of the peer manager
    -- ("Haskoin.Store.Web.Publish")
    connect :: !(SockAddr -> WithConnection),
    -- | the state of the database: whether RocksDB lets writes through,
    -- and its work in the background, polled every five seconds
    -- ("Haskoin.Store.Database.Stalls"); @\/health@ reports it
    writes :: !(TVar DatabaseHealth),
    -- | the validation of the store, and the chain of the blocks that
    -- passed it; 'Nothing' for one that validates nothing
    validation :: !(Maybe (Validation, ValidChain)),
    -- | whether the RPC and the ZeroMQ socket of the node of the operator
    -- are connected, for a store that has its RPC (@--node-rpc@): they
    -- are no peers, and @\/health@ names them apart
    nodeLinks :: !(Maybe NodeLinks)
  }

-- | Configuration for a t'Store'.
data StoreConfig = StoreConfig
  { -- | max peers to connect to
    maxPeers :: !Int,
    -- | static set of peers to connect to
    initPeers :: ![String],
    -- | the permissions that the nodes of 'initPeers' grant the store with
    -- @-whitelist@ or @-whitebind@, such as 'Haskoin.Node.PermMempool', which lets the
    -- store ask them for their mempools ('Haskoin.Node.NodeConfig'): a set
    -- for each kind of node, since Bitcoin Core has a permission that
    -- Bitcoin Cash Node does not
    peerPermissions :: !Grants,
    -- | whether the nodes of 'initPeers' are nodes of somebody else. They
    -- are taken for nodes of the operator otherwise, and the store takes
    -- what such a node took: a transaction that only strangers named is
    -- looked at first, and not taken if the store cannot verify it
    -- ("Haskoin.Store.Ingest").
    foreignPeers :: !Bool,
    -- | discover new peers
    discover :: !Bool,
    -- | RocksDB database path
    db :: !FilePath,
    -- | the folder of the block files of the store
    -- ("Haskoin.Store.BlockFiles"), which it owns as it owns its database
    blocks :: !FilePath,
    -- | the settled files: their folder, where a bootstrap leaves its
    -- hand-over ("Haskoin.Store.TipLayer.Start"), and the depth and the
    -- interval of the folds ('settledConfig' has the defaults); 'Nothing'
    -- for a store that holds the whole chain in its database
    settled :: !(Maybe SettledConfig),
    -- | network constants
    net :: !Network,
    -- | Redis URL of the fleet: its tip, pool and cache of extended public
    -- keys ("Haskoin.Store.Fleet.Member"); an empty URL for the local Redis.
    -- A store always has one: 'Nothing' is for tests of the block store
    -- alone, which then syncs blocks but answers 503.
    redis :: !(Maybe String),
    -- | gap on extended public key with no transactions
    initGap :: !Word32,
    -- | gap for extended public keys
    gap :: !Word32,
    -- | most xpubs in the fleet's cache, at least 1, by GreedyDual: those
    -- that cost least to index again go first, of those not used for a
    -- while
    redisMaxXPubs :: !Int,
    -- | the indexers of xpubs ("Haskoin.Store.XPub.Service");
    -- 'Haskoin.Store.XPub.Service.defaultXPubConfig' for one thread a core
    xpubs :: !XPubConfig,
    -- | blocks to request from the syncing peer in one batch
    blockWindow :: !Int,
    -- | delete mempool transactions older than this number of days
    mempoolTimeout :: !Int,
    -- | the most memory of the mempool of the keeper, in megabytes, as
    -- @-maxmempool@ of the node; 0 for the default of the node of the
    -- network: 300 on Bitcoin, 320 on Bitcoin Cash ("Haskoin.Store.Keeper")
    maxMempool :: !Int,
    -- | disconnect peer if message not received for this many seconds
    peerTimeout :: !NominalDiffTime,
    -- | the longest that the syncing peer may deliver nothing before another
    -- peer is asked for its blocks; a quick peer is given less
    blockStall :: !NominalDiffTime,
    -- | a peer is asked for blocks if it answers a ping within this long,
    -- or if none does
    blockPing :: !NominalDiffTime,
    -- | how long a peer asked for its mempool is given to name all of it,
    -- before the store takes its answer to be whole and may say that its
    -- mempool is in sync ('Haskoin.Store.Ingest.sweepWait'). The protocol
    -- has no word for the end of the answer, so the store can only wait.
    -- The node through its RPC ('nodePeerRpc') says when it has named
    -- all of it, and is not waited for. Twenty seconds in
    -- 'Haskoin.Store.Ingest.defaultConfig'.
    mempoolWait :: !NominalDiffTime,
    -- | disconnect peer if it has been connected this long
    maxPeerLife :: !NominalDiffTime,
    -- | connect to peers using the function 'Haskoin.Node.withConnection'
    connect :: !(SockAddr -> WithConnection),
    -- | the RPC of a full node of the operator, its Unix socket if it has
    -- one, and where that node publishes over ZeroMQ. With the RPC, the
    -- node is one more peer of the store, which needs no peer-to-peer
    -- connection ("Haskoin.Store.NodePeer"). The ZeroMQ socket is
    -- expected with it: without it the node is asked every five seconds
    -- for what the socket would announce, and the store warns of it.
    -- The web server has the RPC too, to publish through
    -- ('Haskoin.Store.Web.WebConfig').
    nodePeerRpc :: !(Maybe String),
    nodePeerRpcSocket :: !(Maybe FilePath),
    nodePeerZmq :: !(Maybe String),
    -- | StatsD
    stats :: !(Maybe Stats),
    -- | what the store chooses of its validation of blocks and of
    -- transactions ("Haskoin.Store.Validate", @docs\/validation.md@):
    -- 'Haskoin.Store.Validate.defaultValidationConfig' for a store.
    -- 'Nothing' validates nothing, and takes whatever a peer sends: for a
    -- benchmark or a test on a chain of made-up blocks, never for a store
    -- of a real network
    validation :: !(Maybe ValidationConfig),
    -- | Bloom filters on the column families that are read by key
    bloom :: !Bool,
    -- | RocksDB max_open_files ('Nothing' = unlimited: a file that is not
    -- open has to be opened for every lookup that lands in it. Every open
    -- file keeps its index and filter in memory, outside the block cache,
    -- about 0.9% of its data, and the limit is what bounds them)
    maxOpenFiles :: !(Maybe Int),
    -- | bytes of RocksDB memtables across all column families ('Nothing' =
    -- unlimited: each column family keeps up to two 64 MiB memtables)
    writeBufferSize :: !(Maybe Int),
    -- | bytes of write-ahead log after which the column families holding the
    -- oldest log file are flushed ('Nothing' = RocksDB default)
    maxWalSize :: !(Maybe Int),
    -- | threads that RocksDB may use at once for flushes and compactions
    -- together ('Nothing' = RocksDB default: two, one of each). More of
    -- them shorten a backlog of compactions where the disk and the cores
    -- have room, and take both from the requests where they have not
    backgroundJobs :: !(Maybe Int),
    -- | bytes of RocksDB block cache shared by all column families, for
    -- data blocks; index and filter blocks stay outside it, with their open
    -- tables ('Nothing' = RocksDB default: 32 MiB per column family)
    blockCache :: !(Maybe Int),
    -- | what the store does as a peer beyond the connections it opens:
    -- whether it serves, where it listens, how many may connect, the
    -- encrypted transport ("Haskoin.Store.Peer"). 'Haskoin.Store.Peer.noPeering' for the
    -- store of before, which serves nothing and accepts no connection
    peering :: !Peering,
    -- | the clocks that no setting of the command line names: those of a
    -- store in production are 'defaultClocks'
    clocks :: !StoreClocks,
    -- | log messages here
    logger :: !Logger
  }

-- | The clocks of a store that no setting of the command line names: how
-- often it reads the mempool of a source, how long its keeping of the
-- pool of its fleet lasts, and how often it asks a node without a ZeroMQ
-- socket for what the socket would announce.
--
-- They are what a store needs on a real network, where a reading of a
-- mempool can be large, and a keeper that stops must not be replaced
-- while it only paused. A test that runs a store against a node of its
-- own, with a handful of transactions, waits for them all the same: a
-- store that took over the pool only once the lease of the one before ran
-- out, ten seconds later. Such a test sets them shorter, and checks the
-- same behaviour sooner. They are no setting of the command line on
-- purpose: an operator has no reason to change them, and a shorter clock
-- reads a busy node more often, or lets a keeper that paused lose the
-- pool to another.
data StoreClocks = StoreClocks
  { -- | the least time between two readings of a source, in milliseconds
    -- ('Haskoin.Store.Ingest.sweepGap')
    readGap :: !Int,
    -- | how often a source is read while peers name transactions that
    -- the pool lacks, in milliseconds ('Haskoin.Store.Ingest.sweepFast')
    readFast :: !Int,
    -- | how often the RPC of a node is read at least, in milliseconds
    -- ('Haskoin.Store.Ingest.sweepEvery')
    readEvery :: !Int,
    -- | how long a keeping of the pool of the fleet lasts without a
    -- renewal, in milliseconds ('Haskoin.Store.Fleet.Member.MemberConfig').
    -- The member renews it every two seconds, so it must be well above
    -- that
    lease :: !Word64,
    -- | how often a node without a ZeroMQ socket is asked for its best
    -- block and its mempool, in microseconds
    -- ('Haskoin.Store.NodePeer.pollEvery')
    nodePoll :: !Int
  }
  deriving (Eq, Show)

-- | The clocks of a store in production: a source read at most every ten
-- seconds, every thirty while transactions come, and at least every
-- minute ('Haskoin.Store.Ingest.defaultConfig'); a lease of ten seconds;
-- a node without a socket asked every five seconds.
defaultClocks :: StoreClocks
defaultClocks =
  StoreClocks
    { readGap = defaultConfig.sweepGap,
      readFast = defaultConfig.sweepFast,
      readEvery = defaultConfig.sweepEvery,
      lease = 10000,
      nodePoll = pollEvery
    }

-- | Run a store and pass its handles to the given action. Everything is stopped
-- when the action returns, and an exception in any component is re-thrown in
-- the calling thread.
--
-- Redis is connected first (if @redis@ is set), and a store that cannot
-- reach it stops there with a t'Haskoin.Store.Startup.StartupError' that
-- says why. Then the database is opened, with a thread that watches it for
-- write stalls (@withStalls@), then the node, the block store and the
-- cache.
withStore ::
  StoreConfig ->
  (Store -> IO a) ->
  IO a
withStore cfg0 action = do
  -- whether the node peer is the only node of the operator that is a
  -- peer: asked of the peer manager, which is not there yet
  alone <- newIORef (return True)
  (cfg, nodeLinks) <- withNodePeer (join (readIORef alone)) cfg0
  -- Redis first: a store cannot run without it, and finding out after the
  -- database opened and the node started only takes longer
  redis <- mapM connectRedis cfg.redis
  explainDatabase cfg.db (connectDB cfg) $ \db ->
    withStalls cfg db $ \writes ->
      withPublisher $ \pub ->
        withPublisher $ \node_pub ->
          withSubscription node_pub $ \node_sub -> do
            serving <- newServing cfg.net db
            withNode (nodeCfg cfg db node_pub serving) $ \node -> do
              writeIORef alone (onlyNodePeer cfg node)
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
                    withStoreFleet member $
                      withFleetEvents cfg pub member $ \events ->
                        withServing cfg serving node block_store member events $
                        action $
                          Store
                            { peerMgr = node.peerMgr,
                              chain = node.chain,
                              block = block_store,
                              ingest = ingest,
                              db = db,
                              fleet = member,
                              events = events,
                              pub = pub,
                              net = cfg.net,
                              connect = cfg.connect,
                              writes = writes,
                              validation = validation,
                              nodeLinks
                            }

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

-- | Watch RocksDB for write stalls while an action runs
-- ("Haskoin.Store.Database.Stalls"), and give the action the latest state.
withStalls :: StoreConfig -> DatabaseReader -> (TVar DatabaseHealth -> IO a) -> IO a
withStalls cfg db action = do
  writes <- newTVarIO noStall
  withAsync (watchStalls note cfg.stats db.db writes) $ \a -> link a >> action writes
  where
    note level = logAt level (withSource "Database" cfg.logger)

-- | What every key of the fleet in Redis starts with. The number is that of
-- the way the fleet keeps its state: stores that keep it in another way
-- have another, and so are a fleet of their own on the same Redis, where
-- sharing keys would have each misread what the other wrote. It is 3 since
-- the rules of the shared mempool are decided in Haskell
-- ("Haskoin.Store.Fleet.Pool.Decide"), which keeps what a transaction does
-- at addresses in a form that the script before it does not read.
cachePrefix :: Network -> ByteString
cachePrefix net = "hs3:" <> C.pack net.name <> ":"

-- | The store as a member of its fleet, on the Redis that 'connectRedis'
-- connected and checked ('Nothing' only without one, in tests): under a
-- name of its own, with the lease of its clocks (the @clocks@ of its
-- configuration), views of its last six blocks, and the store's limit on
-- the age of unconfirmed transactions.
storeMember :: StoreConfig -> Maybe Redis.Connection -> DatabaseReader -> Maybe Validation -> IO (Maybe Member)
storeMember cfg redis db validation = case redis of
  Just conn -> do
    name <- C.pack . show <$> (randomIO :: IO Word64)
    Just
      <$> newMember
        MemberConfig
          { prefix = cachePrefix cfg.net,
            name,
            lease = cfg.clocks.lease,
            depth = 6,
            expiry = fromIntegral cfg.mempoolTimeout * 24 * 3600,
            maxMempool = cfg.maxMempool,
            cacheMax = max 1 cfg.redisMaxXPubs,
            indexer = cfg.xpubs.indexer,
            stats = cfg.stats,
            note = \level -> logAt level (withSource "Fleet" cfg.logger),
            validation
          }
        conn
        db
  -- without Redis the store syncs blocks, but is unhealthy and answers 503
  Nothing -> return Nothing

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

-- | Take the store's turns as a member of its fleet while an action runs,
-- if it is one: every two seconds, whenever the best block changes, and
-- an offer as soon as a transaction comes ('memberLoop'). Beside them, in
-- a thread of its own, the member builds the entries of the fleet's cache
-- of extended public keys that requests asked for.
--
-- Each time the member finds that the pool lost what it had, the path
-- into the pool reads its sources again: it reads the count of that
-- itself ('Haskoin.Store.Ingest.Run.fleet'), in its order with the moves
-- of the tip.
withStoreFleet :: Maybe Member -> IO a -> IO a
withStoreFleet Nothing action = action
withStoreFleet (Just member) action =
  withAsync (memberLoop member) $ \a ->
    withAsync (memberCacheLoop member) $ \b ->
      withAsync (memberKeeperLoop member) $ \d -> link a >> link b >> link d >> action

-- | Run an action with the events that the store tells its clients: those
-- of the fleet, which a thread reads from Redis for as long as the action
-- runs. Without a fleet, in tests, those that the block store publishes.
withFleetEvents ::
  StoreConfig ->
  Publisher StoreEvent ->
  Maybe Member ->
  (Publisher StoreEvent -> IO a) ->
  IO a
withFleetEvents _ pub Nothing action = action pub
withFleetEvents _ _ (Just member) action =
  withPublisher $ \shared ->
    withAsync (memberEvents member False (tell shared)) $ \a -> link a >> action shared
  where
    tell shared event = forM_ (told event) (`publish` shared)
    told = \case
      FleetBlock h -> StoreBestBlock <$> hash h
      FleetEntered h -> StoreMempoolNew <$> hash h
      FleetLeft h -> StoreMempoolDelete <$> hash h
    hash :: (Serialize x) => ByteString -> Maybe x
    hash = either (const Nothing) Just . decode

-- | Open the database described by the configuration, check its version
-- ('upgradeDatabase'), open the block files with what the database holds
-- of them ("Haskoin.Store.Database.BlockIndex"), and run an action with
-- the reader. A database of another version is refused before the folder
-- of the block files is touched, and is left as it was.
connectDB ::
  StoreConfig ->
  (DatabaseReader -> IO a) ->
  IO a
connectDB cfg f = do
  -- tip layer: a fold depth below the least is refused before anything
  forM_ cfg.settled (either (throwIO . SettledConfigWrong) (\_ -> pure ()) . checkSettledConfig)
  stats <- mapM createDataMetrics cfg.stats
  withLayeredReader
    cfg.net
    cfg.initGap
    cfg.gap
    cfg.db
    cfg.bloom
    cfg.maxOpenFiles
    cfg.writeBufferSize
    cfg.maxWalSize
    cfg.backgroundJobs
    cfg.blockCache
    stats
    $ \db -> do
      upgradeDatabase (logAt LevelInfo (withSource "Database" cfg.logger)) db
      withBlockFiles db (withSettled f)
  where
    -- settled-api: the generations of the settled files, opened when a
    -- request first names one ("Haskoin.Store.Settled.Generations")
    withSettled g db = case cfg.settled of
      Nothing -> g db
      Just settled ->
        bracket
          (newGenerations cfg.net settled.folder cfg.blocks)
          closeGenerations
          (\gens -> g (withGenerations gens db))
    withBlockFiles db g = do
      let report = logAt LevelWarn (withSource "Database" cfg.logger)
      bracket
        (openStoreBlockFiles report (blockFilesConfig cfg.net cfg.blocks) db)
        (mapM_ closeBlockFiles . (.blockFiles))
        g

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
-- store, and every transaction that enters the pool of the fleet is passed
-- to the node to announce ('relayPool').
withServing :: StoreConfig -> Serving -> Node -> BlockStore -> Maybe Member -> Publisher StoreEvent -> IO a -> IO a
withServing cfg serving node block_store member events action
  | not cfg.peering.serve = action
  | otherwise = do
      atomically (writeTVar serving.late (Just Late {chain = node.chain, block = block_store, member}))
      tellTip node db'
      withSubscription events $ \sub ->
        withAsync (relayPool serving node sub) $ \a -> link a >> action
  where
    db' = serving.db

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
