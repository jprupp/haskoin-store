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
-- fleet, and "Haskoin.Store.Manager.Node", the node that the store
-- follows. It is one record, as the command line and the tests build it.
module Haskoin.Store.Manager.Config
  ( StoreConfig (..),
    StoreClocks (..),
    defaultClocks,
  )
where

import Data.Word (Word32, Word64)
import Haskoin (Network)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.TipLayer.Fold (SettledConfig)
import Haskoin.Store.XPub.Service (XPubConfig)
import System.Metrics.StatsD (Stats)

-- | Configuration for a store ("Haskoin.Store.Manager").
data StoreConfig = StoreConfig
  { -- | RocksDB database path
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
    -- A store always has one: 'Nothing' is for tests of the follower
    -- alone, which then follows its node but answers 503.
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
    -- | the room of the mirror of the mempool of the node that the store
    -- follows, in transaction ids ("Haskoin.Store.Mirror"):
    -- 'Haskoin.Store.Mirror.defaultRoom' for a store. What the mirror
    -- holds never exceeds it, whatever the size of the node's mempool; a
    -- test sets it small, to see a mempool larger than it read in
    -- windows. A fetch asks for a thousand ids at most, and never more
    -- than the room
    mirrorRoom :: !Int,
    -- | the RPC of the node that the store follows, its Unix socket if it
    -- has one, and where that node publishes over ZeroMQ
    -- ("Haskoin.Store.Follower"). Both are needed: a store without them,
    -- or with one alone, is refused at start
    -- ('Haskoin.Store.Manager.Node.nodeMode'). The web server has the RPC too, to publish through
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
    -- | the clocks that no setting of the command line names: those of a
    -- store in production are 'defaultClocks'
    clocks :: !StoreClocks,
    -- | log messages here
    logger :: !Logger
  }

-- | The clocks of a store that no setting of the command line names: how
-- long its keeping of the pool of its fleet lasts, and the two waits of
-- the link to the node that it follows, which are the nodes' own
-- ("Haskoin.Store.Node.Link").
--
-- They are what a store needs on a real network, where a keeper that
-- stops must not be replaced while it only paused. A test that runs a
-- store against a node of its own waits for a take-over all the same: a
-- store took over the pool only once the lease of the one before ran out,
-- ten seconds later. Such a test sets them shorter, and checks the same
-- behaviour sooner. They are no setting of the command line on purpose:
-- an operator has no reason to change them, and a shorter lease lets a
-- keeper that paused lose the pool to another.
data StoreClocks = StoreClocks
  { -- | how long a keeping of the pool of the fleet lasts without a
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

-- | The clocks of a store in production: a lease of ten seconds; the link
-- to a node tried again every second while it is down, and a call of its
-- RPC given thirty seconds.
defaultClocks :: StoreClocks
defaultClocks =
  StoreClocks
    { lease = 10000,
      rpcWait = 1000000,
      rpcServerTimeout = 30000000
    }
