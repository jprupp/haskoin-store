-- |
-- Module      : Haskoin.Store
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A block chain indexer for Bitcoin (BTC) and Bitcoin Cash (BCH).
--
-- Haskoin Store follows a full node, Bitcoin Core or Bitcoin Cash Node,
-- through its RPC and its ZeroMQ messages: it takes the node's best chain
-- and mirrors the node's mempool, and indexes them in flat files. The node
-- validates; the store does not. The mempool is one pool in Redis, shared
-- by every store of a fleet, even a fleet of one, and so are the entries
-- of extended public keys (@docs\/one-fleet.md@). The indices answer
-- questions about blocks, transactions, address balances, unspent outputs
-- and extended public keys. A REST API built on them is in
-- "Haskoin.Store.Web".
--
-- = Running a store
--
-- 'withStore' starts everything from a t'StoreConfig': the connection to
-- Redis, the database, the link to the node, the follower that imports its
-- blocks, the mirror of its mempool, and the store's membership of its
-- fleet. The t'Store' it returns has a t'DatabaseReader'; query it with the functions of
-- "Haskoin.Store.Database.Query", which take the reader and run in 'IO'.
--
-- @
-- 'withStore' cfg $ \\store ->
--   withSubscription store.pub $ \\events -> do
--     best <- Haskoin.Store.Database.Query.getBestBlock store.db
--     ...
-- @
--
-- = Modules
--
-- * "Haskoin.Store.Data" (haskoin-client): types of the data returned by the store and the API.
-- * "Haskoin.Store.Common": helpers for paging, ordering and deriving
--   addresses, and t'StoreRead', the queries of a store as a record of
--   functions in 'IO'.
-- * "Haskoin.Store.Database.Folder": the folder of the database, its views
--   and its changes, and "Haskoin.Store.Database.Reader": the reader of it.
-- * "Haskoin.Store.Database.Query": queries of the chain in the folder, as
--   plain functions, and "Haskoin.Store.Database.Query.Pooled", which lays
--   the fleet's pool over them: what the store answers with.
-- * "Haskoin.Store.Database.Logic": the rules that import and revert blocks, and
--   "Haskoin.Store.Database.Version", the version of the database. The
--   database has no mempool; see @docs\/one-fleet.md@.
-- * "Haskoin.Store.BlockFiles": the reader of the block and undo files of
--   the node, read where the node wrote them and never written, and
--   "Haskoin.Store.Database.BlockIndex", where each block is in them; see
--   @docs\/block-files.md@.
-- * "Haskoin.Store.Fleet": how stores that share a Redis agree on the block
--   that they all answer from, as pure decisions, and
--   "Haskoin.Store.Fleet.Redis", which carries them out.
--   "Haskoin.Store.Fleet.Pool.Decide" has the rules of the mempool that
--   they share, and "Haskoin.Store.Fleet.Member" is a store as a member of the fleet.
-- * "Haskoin.Store.Database.Views": the database as it was at each recent
--   block, for a store that answers from the block its fleet agrees on.
-- * "Haskoin.Store.Follower": the process that takes the node's best
--   chain into the database, and "Haskoin.Store.Mirror", the mirror of the
--   node's mempool in the pool of the fleet.
-- * "Haskoin.Store.Web": the REST API server.
-- * "Haskoin.Store.ChainView": the chain of one reader of the database,
--   which a request makes of its view at the fleet tip, and
--   "Haskoin.Store.NodeHealth": what @\/health@ reads of the node, a
--   record of functions that "Haskoin.Store.Manager.Node" builds.
--
-- = Purpose
--
-- A block chain is easy to append to and hard to query. Bitcoin nodes store
-- blocks, and can answer "give me block N", but not "what is the balance of this
-- address" or "which transactions belong to this wallet". Wallets, block
-- explorers and payment processors all need those answers, quickly, from many
-- clients at once. Haskoin Store maintains the indices that make them cheap, and
-- serves them over HTTP.
--
-- = Design
--
-- * __The node is the judge.__ The store validates nothing: it follows what
--   its node took, blocks and transactions, and so agrees with it by
--   construction (@docs\/node.md@).
--
-- * __Every import is atomic.__ A block is one step, on a layer in memory
--   that queries see whole or not at all. Some steps at a time are folded
--   into the files, and a manifest that names them is replaced in one step
--   of the file system. A crash leaves the files of the last fold, and the
--   store takes the blocks after it from its node again.
--
-- * __Indices are designed around reads.__ Keys are laid out so that every API
--   query is a seek and a short scan, newest first; see
--   "Haskoin.Store.Database.Schema".
--
-- * __Plain functions in 'IO'.__ Queries take the database reader, or a
--   t'StoreRead' record of them, which the web server builds with the
--   fleet's entries of xpubs in Redis in front of the queries about them.
--   Nothing runs in a stack of monad transformers, except the conduits that
--   merge sorted streams. The web server runs on warpy-server, WAI and Warp.
--
-- * __The mempool is a first-class citizen.__ Unconfirmed transactions are indexed
--   like confirmed ones, in the pool in Redis, ordered before them, because
--   wallets care about them most. The pool is a mirror of the mempool of one
--   store's node: nothing of it is kept anywhere else, and after any loss
--   it is read again from that node.
module Haskoin.Store
  ( -- * Store
    Store (..),
    ChainView (..),
    ChainHeader (..),
    HealthReads (..),
    MirrorHealth (..),
    StoreConfig (..),
    FollowNode (..),
    StoreClocks (..),
    defaultClocks,
    StoreEvent (..),
    withStore,
    module Haskoin.Store.Web,
    module Haskoin.Store.Database.Reader,
    module Haskoin.Store.Database.Types,
    module Haskoin.Store.Data,
    cachePrefix,

    -- * Store Reader
    StoreRead (..),
    chainRead,
    Limits (..),
    defaultLimits,
    Start (..),

    -- * Useful Functions
    getTransaction,
    getTransactions,
    getDefaultBalance,
    blockAtOrBefore,
  )
where

import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Common
import Haskoin.Store.Data
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Types
import Haskoin.Store.Manager
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..))
import Haskoin.Store.Web
