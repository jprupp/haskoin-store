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
    FollowNode (..),
    StoreClocks (..),
    defaultClocks,
  )
where

import Data.List.NonEmpty (NonEmpty)
import Data.Word (Word32, Word64)
import Haskoin (Net, Network)
import Haskoin.Bitcoind.Endpoint (Endpoint)
import Haskoin.Bitcoind.Rpc (RpcConfig)
import Haskoin.Bitcoind.Zmq (Topic)
import Haskoin.Store.Log (Logger)
import System.Metrics.StatsD (Stats)

-- | Configuration for a store ("Haskoin.Store.Manager").
data StoreConfig (n :: Net) = StoreConfig
  { -- | RocksDB database path
    db :: !FilePath,
    -- | the folder of the network, which holds the database and the
    -- marker @rebuild@ that a reorganisation deeper than @keep@ writes
    -- ('Haskoin.Store.Prepare.rebuildMarker')
    folder :: !FilePath,
    -- | the most blocks that the store takes back in a reorganisation:
    -- deeper, it stops, to be built again from nothing at its next start
    -- ('Haskoin.Store.Follow.defaultKeep', 100, in production)
    keep :: !Word32,
    -- | network constants
    net :: !(Network n),
    -- | Redis URL of the fleet: its tip, pool and cache of extended public
    -- keys ("Haskoin.Store.Fleet.Member"); an empty setting is refused
    -- ("Haskoin.Store.RedisChoice"). The program always gives one:
    -- 'Nothing' is for tests and benches of the follower alone, which then
    -- follows its node but answers 503.
    redis :: !(Maybe String),
    -- | gap for extended public keys
    gap :: !Word32,
    -- | the most addresses of an extended public key that a request
    -- reads, of both chains, used and unused; 0 for no limit
    -- (@--xpub-max-addresses@, 'Haskoin.Store.Common.scanXPubBals')
    maxAddresses :: !Word32,
    -- | whether the store uses the fleet's cache of extended public keys
    -- ("Haskoin.Store.XPub.Tree"). Valkey bounds the cache by its
    -- @maxmemory@; this store, off, makes every key for each request that
    -- asks about it
    xpubCache :: !Bool,
    -- | the node that the store follows, as its start found it or started
    -- it ("Haskoin.Store.Start"). 'Nothing' only for tests that build a
    -- store's parts without one: 'Haskoin.Store.withStore' refuses it
    follow :: !(Maybe FollowNode),
    -- | StatsD
    stats :: !(Maybe Stats),
    -- | bytes of RocksDB block cache shared by all column families, for
    -- data blocks; index and filter blocks stay outside it, with their open
    -- tables ('Nothing' = RocksDB default: 32 MiB per column family). The
    -- rest of the tuning of RocksDB is fixed
    -- ('Haskoin.Store.Database.Rocks.Reader.withLayeredReader')
    blockCache :: !(Maybe Int),
    -- | the clocks that no setting of the command line names: those of a
    -- store in production are 'defaultClocks'
    clocks :: !StoreClocks,
    -- | log messages here
    logger :: !Logger
  }

-- | The node that a store follows, and how to reach it: its RPC, where it
-- publishes over ZeroMQ, and its block files, which the store reads in
-- place ("Haskoin.Store.Manager.Files").
data FollowNode = FollowNode
  { -- | where its RPC answers, and with what credentials: a user and a
    -- password, or its cookie file. The web server publishes through it
    -- too ('Haskoin.Store.Web.WebConfig')
    rpc :: !RpcConfig,
    -- | where it publishes each topic that the store hears; 'Nothing' to
    -- ask the node ('Haskoin.Store.Node.Topics.discoverSubscriptions'),
    -- which the program always does: the tests give the sockets of their
    -- nodes
    zmq :: !(Maybe (NonEmpty (Endpoint, [Topic]))),
    -- | its configuration file, named in what the store says to add to it
    -- when it lacks a topic of ZeroMQ: for a node that the store found
    configFile :: !(Maybe FilePath),
    -- | its blocks folder: 'Nothing' to find it from the node's log path
    -- ('Haskoin.Store.Manager.Files.decideFiles'); a folder found neither
    -- way, or that the store cannot read, is refused
    blocks :: !(Maybe FilePath)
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
