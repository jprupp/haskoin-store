-- |
-- Module      : Haskoin.Store.Manager.Config
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The configuration of a store, t'StoreConfig', which both halves of the
-- manager read: "Haskoin.Store.Manager.Fleet", the database, Redis and the
-- fleet, which stay, and "Haskoin.Store.Manager.Node", the peer-to-peer
-- node, the validation and the path into the pool, which the store is to
-- replace by a bitcoind that it follows.
--
-- It is one record, as the command line and the tests build it. The fields
-- of the peer-to-peer node (the peers, the timeouts of the download, the
-- validation, the serving of peers) go with that node, and say so.
module Haskoin.Store.Manager.Config
  ( StoreConfig (..),
    StoreClocks (..),
    defaultClocks,
  )
where

import Data.Time.Clock (NominalDiffTime)
import Data.Word (Word32, Word64)
import Haskoin (Network)
import Haskoin.Node (Grants, WithConnection)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Ingest (Config (sweepEvery, sweepFast, sweepGap), defaultConfig)
import Haskoin.Store.Peer (Peering)
import Haskoin.Store.TipLayer.Fold (SettledConfig)
import Haskoin.Store.Validate (ValidationConfig)
import Haskoin.Store.XPub.Service (XPubConfig)
import Network.Socket (SockAddr)
import System.Metrics.StatsD (Stats)

-- | Configuration for a store ("Haskoin.Store.Manager").
--
-- The fields of the peers, the download of blocks, the validation, the
-- serving of peers and the node of the operator through its RPC are read
-- by "Haskoin.Store.Manager.Node" alone, and go or change with it; the
-- others are of the part that stays.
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
    -- interval of the folds ('Haskoin.Store.TipLayer.Fold.settledConfig'
    -- has the defaults); 'Nothing' for a store that holds the whole chain
    -- in its database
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
    -- | the room of the mirror of the mempool of the node that the store
    -- follows, in transaction ids ("Haskoin.Store.Mirror"):
    -- 'Haskoin.Store.Mirror.defaultRoom' for a store. What the mirror
    -- holds never exceeds it, whatever the size of the node's mempool; a
    -- test sets it small, to see a mempool larger than it read in
    -- windows. A fetch asks for a thousand ids at most, and never more
    -- than the room
    mirrorRoom :: !Int,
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
    -- The node that a store follows ('followRpc') says when it has named
    -- all of it, and is not waited for. Twenty seconds in
    -- 'Haskoin.Store.Ingest.defaultConfig'.
    mempoolWait :: !NominalDiffTime,
    -- | disconnect peer if it has been connected this long
    maxPeerLife :: !NominalDiffTime,
    -- | connect to peers using the function 'Haskoin.Node.withConnection'
    connect :: !(SockAddr -> WithConnection),
    -- | the RPC of the node that the store follows, its Unix socket if it
    -- has one, and where that node publishes over ZeroMQ: both or
    -- neither. With them, the store follows that node and has no
    -- peer-to-peer node ("Haskoin.Store.Follower"); the RPC without the
    -- ZeroMQ socket is refused at start, since nothing would say when the
    -- node moves. The web server has the RPC too, to publish through
    -- ('Haskoin.Store.Web.WebConfig').
    followRpc :: !(Maybe String),
    followRpcSocket :: !(Maybe FilePath),
    followZmq :: !(Maybe String),
    -- | the blocks folder of that node, to share its files
    -- (@--node-blocks@), and whether the store keeps block files of its
    -- own whatever the node's are (@--own-blocks@): see
    -- "Haskoin.Store.Manager.Files". A node on this machine whose folder
    -- is found neither from this nor from its log path is refused
    followBlocks :: !(Maybe FilePath),
    ownBlocks :: !Bool,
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
-- pool of its fleet lasts, and the two waits of the link to the node that
-- it follows, which are the nodes' own ("Haskoin.Store.Node.Link").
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
    -- | how long the link to the node that the store follows waits before
    -- it is tried again, while it is down, in microseconds: one second,
    -- as @bitcoin-cli -rpcwait@ ('Haskoin.Store.Node.Link.rpcWait')
    rpcWait :: !Int,
    -- | how long a call of the RPC of that node is given, in
    -- microseconds: 30 seconds, the default of the node's
    -- @-rpcservertimeout@ ('Haskoin.Store.Node.Link.rpcServerTimeout')
    rpcServerTimeout :: !Int
  }
  deriving (Eq, Show)

-- | The clocks of a store in production: a source read at most every ten
-- seconds, every thirty while transactions come, and at least every
-- minute ('Haskoin.Store.Ingest.defaultConfig'); a lease of ten seconds;
-- the link to a node tried again every second while it is down, and a
-- call of its RPC given thirty seconds.
defaultClocks :: StoreClocks
defaultClocks =
  StoreClocks
    { readGap = defaultConfig.sweepGap,
      readFast = defaultConfig.sweepFast,
      readEvery = defaultConfig.sweepEvery,
      lease = 10000,
      rpcWait = 1000000,
      rpcServerTimeout = 30000000
    }
