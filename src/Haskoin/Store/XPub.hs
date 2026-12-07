{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.XPub
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Extended public keys (xpubs) answered from a cache and indexed in the
-- background: what the parts of that design share. @docs\/xpub-indexing.md@
-- explains the design; this module holds its vocabulary.
--
-- An xpub with many used addresses is slow to read from the database: each
-- address is derived and read, then its transactions or outputs. So no
-- request reads an xpub from the database itself. It reads the xpub from a
-- cache, and on a miss it hands the xpub to the indexer
-- ("Haskoin.Store.XPub.Indexer"), which reads it in the background and
-- writes it to the cache, while the request waits or is told to come back.
--
-- The cache is the fleet's, in Redis ("Haskoin.Store.Fleet.XPub"), shared
-- by every store, and it cannot be turned off: its size is all there is to
-- set. It gives the reads of a t'XPubReads', each of one version of an
-- entry. It keeps the xpubs that cost most to index again and were used
-- most recently (GreedyDual, 'greedyLua'), and counts that cost in the
-- units of the prices below: they rank entries, and charge nobody.
module Haskoin.Store.XPub
  ( -- * Reading a cache
    XPubReads (..),
    EntryMoved (..),

    -- * Prices
    indexCost,

    -- * Eviction in Redis
    greedyLua,
  )
where

import Control.Exception (Exception)
import Data.ByteString (ByteString)
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Word (Word32)
import Haskoin
  ( TxHash,
  )
import Haskoin.Store.Common (Limits (..))
import Haskoin.Store.Data
  ( TxData (..),
    TxRef (..),
    XPubBal (..),
    XPubSpec,
    XPubUnspent,
  )

-- | What the web server reads from the cache of xpubs. Each
-- read is 'Nothing' when the cache does not have the xpub, and marks it as
-- used when it does.
data XPubReads = XPubReads
  { -- | balances of the addresses up to the gap
    balances :: XPubSpec -> IO (Maybe [XPubBal]),
    -- | whether an address up to the gap has a transaction: what a page of
    -- the lists of a key checks first, much cheaper than the balances for
    -- a key of many addresses
    had :: XPubSpec -> IO (Maybe Bool),
    -- | a page of transactions, newest first, as the database gives it
    transactions :: XPubSpec -> Limits -> IO (Maybe [TxRef]),
    -- | number of transactions
    count :: XPubSpec -> IO (Maybe Word32),
    -- | a page of unspent outputs, newest first
    unspents :: XPubSpec -> Limits -> IO (Maybe [XPubUnspent]),
    -- | bodies of transactions, with their spenders, in the order of the
    -- hashes; 'Nothing' for those the cache does not have
    bodies :: [TxHash] -> IO [Maybe TxData],
    -- | the bodies of transactions as the entries that the reads read have
    -- them, wherever the bodies come from: the confirmation of each
    -- transaction of an entry, and who spends each output of its wallet, at
    -- the version that the request read; the rest as the bodies have it
    -- (@docs\/xpub-indexing.md@, Exact reads)
    wallet :: [Maybe TxData] -> IO [Maybe TxData]
  }

-- | A request read an entry of a cache that changed before the request was
-- done: a write landed between two of its reads, or the entry went. The
-- reads of one request are of one version of each xpub, so the web server
-- answers it again from the start, before anything of it was sent
-- ('Haskoin.Store.Fleet.Member.fleetSession', @docs\/xpub-indexing.md@,
-- Exact reads).
data EntryMoved = EntryMoved
  deriving (Eq, Show)

instance Exception EntryMoved

-- | The cost of an address of an xpub: derived, 25, and its balance read
-- by key, 10. First guesses all, in the same arbitrary units.
addressPrice :: Int
addressPrice = 35

-- | The cost of an entry of a scan: a transaction of an address's history,
-- or one of its unspent outputs.
entryPrice :: Int
entryPrice = 2

-- | The cost of the body of a transaction: read by key, 10, and decoded, 5.
bodyPrice :: Int
bodyPrice = 15

-- | What it costs to index an xpub from nothing: its addresses,
-- its transactions and its unspent outputs, and the bodies of the
-- transactions if the cache keeps them. It is the cost that eviction weighs
-- ('greedyLua'): what the cache would pay to read the
-- xpub again.
--
-- It is worked out from what was read rather than from the time the job
-- took, which would count the load of the store with the size of the xpub.
indexCost ::
  -- | addresses
  Int ->
  -- | transactions
  Int ->
  -- | unspent outputs
  Int ->
  -- | bodies
  Int ->
  Int
indexCost addrs txs utxos bods =
  addressPrice * addrs + entryPrice * (txs + utxos) + bodyPrice * bods

-- | GreedyDual for the caches of xpubs in Redis, as a Lua function that
-- the scripts which mark a use start with: @greedy_use@, which gives an
-- entry the level plus its cost as its priority. The eviction, which
-- raises the level, is a decision
-- ('Haskoin.Store.Fleet.XPub.Decide.evict'). The cache of the fleet
-- ("Haskoin.Store.Fleet.XPub") runs it in front of its scripts. Between
-- equal priorities Redis goes by the id of the xpub. The file is
-- @src\/Haskoin\/Store\/XPub\/lua\/greedy.lua@; a script that uses it is
-- run with it in front, as @cat greedy.lua script.lua@ for @redis-cli@.
greedyLua :: ByteString
greedyLua = $(makeRelativeToProject "src/Haskoin/Store/XPub/lua/greedy.lua" >>= embedFile)
