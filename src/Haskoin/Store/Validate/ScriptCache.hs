-- |
-- Module      : Haskoin.Store.Validate.ScriptCache
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The script cache of the store: the transactions whose scripts it has
-- run already, with the flags of a block, when they came to its mempool.
-- A block that holds such a transaction does not run its scripts again
-- ('Haskoin.Validation.processBlockSkipping'). Most transactions of a
-- block were in the mempool minutes before, and their scripts are nearly
-- all the work of a block, so this is what keeps a block at the tip quick.
-- It is the script execution cache of the nodes (@InitScriptExecutionCache@
-- and @CheckInputScripts@ of @validation.cpp@ in Bitcoin Core, the same
-- in Bitcoin Cash Node), kept the store's way.
--
-- = The key
--
-- An entry says: the scripts of every input of this transaction pass with
-- the flags of a block. Whether they pass depends on the transaction, its
-- witness included, on the outputs that it spends, and on the flags.
--
-- * The transaction and its witness are named by its witness id on Bitcoin
--   ('Haskoin.txWitnessHash'). The id alone would not do: a third party
--   can change the witness of a transaction and keep its id, and the
--   entry would then vouch for a witness that was never run. On Bitcoin
--   Cash a transaction has no witness, and its id covers its input
--   scripts.
-- * The outputs that it spends are named by the transaction: each input
--   holds the id of the transaction that made its coin, and that id
--   commits to the amount and the script of the coin.
-- * The flags are those of a block of today, the only ones that
--   haskoin-core has (@docs\/validation.md@): they are the same for every
--   entry, so they are not in the key. The nodes hash them in, since a
--   node carries the rules of every age of its chain.
--
-- The nodes also hash in a secret made at start, so that nobody can aim
-- two transactions at one slot of their table. Here the key is the whole
-- 32 bytes of a hash that the sender does not choose freely, in a table
-- that compares whole keys, so there is nothing to aim at.
--
-- The height of a coin and whether a coinbase made it are not read by a
-- script, so they are not part of an entry either: the rules that read
-- them (maturity, lock times) are checked again in every block.
--
-- = The value
--
-- The number of signature checks of the transaction, which Bitcoin Cash
-- counts against the limit of a block and which only running the scripts
-- gives. On Bitcoin it is not used.
--
-- = What takes an entry out
--
-- * __A block that holds the transaction__ ('confirmed'): the entry was
--   used, as the nodes erase an entry that connecting a block reads.
-- * __Room.__ The cache holds at most its limit of entries, in two
--   halves, a young one and an old one. A new entry goes to the young
--   half. When that is full, the old half is dropped whole and the young
--   one takes its place. So an entry lives for at least half the limit of
--   later entries, a lookup is two lookups of a hash table, and nothing
--   is ever scanned.
-- * __A restart.__ The cache is in memory alone.
--
-- Nothing else does. A reorganisation does not: an entry is about a
-- transaction and the coins that its inputs name, and neither changes
-- with the chain. A transaction that a reorganisation gives back to the
-- mempool is validated again there, and enters the cache again.
--
-- = Size
--
-- 'defaultLimit' is 200,000 entries, the transactions of some forty full
-- blocks. An entry is 32 bytes of key, a number and its place in the
-- table, about 100 bytes: 20 MB when full. The nodes give their cache 16
-- MiB by default (half of @-maxsigcachesize@, 32 MiB), for entries of 32
-- bytes.
module Haskoin.Store.Validate.ScriptCache
  ( -- * The cache as a value
    Cache,
    emptyCache,
    insert,
    known,
    confirmed,
    size,
    defaultLimit,
    scriptKey,

    -- * The cache of a store
    ScriptCache,
    newScriptCache,
    remember,
    snapshot,
    forget,
    entries,
  )
where

import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Haskoin (ChainFamily (..), Hash256, Network (..), Tx, TxHash (..), txHash, txWitnessHash)

-- | The entries, in two halves.
data Cache = Cache
  { -- | the most entries of one half
    half :: !Int,
    young :: !(HashMap Hash256 Int),
    old :: !(HashMap Hash256 Int)
  }
  deriving (Eq, Show)

-- | The most entries of a cache by default.
defaultLimit :: Int
defaultLimit = 200000

-- | A cache with no entry, which holds at most this many. A limit below
-- two holds nothing.
emptyCache :: Int -> Cache
emptyCache limit = Cache {half = max 0 (limit `div` 2), young = HashMap.empty, old = HashMap.empty}

-- | What names a transaction in the cache: its witness id on Bitcoin, its
-- id on Bitcoin Cash. See the head of the module.
scriptKey :: Network -> Tx -> Hash256
scriptKey net tx = case net.chain of
  Bitcoin -> (txWitnessHash tx).get
  BitcoinCash -> (txHash tx).get

-- | Add a transaction whose scripts all passed with the flags of a block,
-- with the number of its signature checks.
insert :: Hash256 -> Int -> Cache -> Cache
insert key checks c
  | c.half == 0 = c
  | HashMap.size c.young >= c.half = c {young = HashMap.singleton key checks, old = c.young}
  | otherwise = c {young = HashMap.insert key checks c.young}

-- | The signature checks of a transaction of the cache; 'Nothing' for one
-- that is not in it.
known :: Hash256 -> Cache -> Maybe Int
known key c = case HashMap.lookup key c.young of
  Nothing -> HashMap.lookup key c.old
  found -> found

-- | Take out the transactions that a block confirmed.
confirmed :: [Hash256] -> Cache -> Cache
confirmed keys c = c {young = foldr HashMap.delete c.young keys, old = foldr HashMap.delete c.old keys}

-- | How many entries the cache holds.
size :: Cache -> Int
size c = HashMap.size c.young + HashMap.size (HashMap.difference c.old c.young)

-- | The cache of a store: one value that the path into the mempool adds
-- to and that the import of a block reads and takes from. Each change is
-- one atomic swap of the value, and a reader takes the value as it is at
-- one moment ('snapshot'), so neither waits for the other.
data ScriptCache = ScriptCache
  { net :: !Network,
    cell :: !(IORef Cache)
  }

-- | A cache with no entry and this limit.
newScriptCache :: Network -> Int -> IO ScriptCache
newScriptCache net limit = ScriptCache net <$> newIORef (emptyCache limit)

-- | Add a transaction that passed validation for the mempool, with its
-- signature checks.
remember :: ScriptCache -> Tx -> Int -> IO ()
remember sc tx checks =
  let key = scriptKey sc.net tx
   in key `seq` atomicModifyIORef' sc.cell (\c -> (insert key checks c, ()))

-- | The cache as it is now, as the function that
-- 'Haskoin.Validation.processBlockSkipping' asks.
snapshot :: ScriptCache -> IO (Tx -> Maybe Int)
snapshot sc = do
  c <- readIORef sc.cell
  return (\tx -> known (scriptKey sc.net tx) c)

-- | Take out the transactions of a block that was connected.
forget :: ScriptCache -> [Tx] -> IO ()
forget sc txs =
  let keys = map (scriptKey sc.net) txs
   in atomicModifyIORef' sc.cell (\c -> (confirmed keys c, ()))

-- | How many entries the cache holds now.
entries :: ScriptCache -> IO Int
entries sc = size <$> readIORef sc.cell
