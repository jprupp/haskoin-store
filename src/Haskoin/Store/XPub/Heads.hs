-- |
-- Module      : Haskoin.Store.XPub.Heads
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The /heads/ of the addresses of a cached extended public key: for each
-- address, its newest transactions in the chain, at most 'headSize' of
-- them, newest first, each as the index of the database has it (its place
-- in the chain and its hash). They are kept next to the chain layer
-- of the key at the same block ("Haskoin.Store.XPub.Layer"), and are read
-- only by the requests for pages of transactions or unspent outputs.
--
-- = What a head is for
--
-- A page of the transactions of a key merges the lists of its addresses,
-- each newest first. Without heads the merge opens the index of every
-- address before it can say which transaction is the newest. With the head
-- of an address, the merge knows where its list starts and what its first
-- transactions are, so it opens the index of an address only if the page
-- reaches below its head, and an address that the page does not reach costs
-- nothing. Where a key has tens of thousands of addresses, a page of the
-- newest few reads the index of the few addresses that have them.
--
-- = Why it is as simple as the layer
--
-- The heads of a layer are a function of the key, the gaps and the block,
-- as the layer is: the newest transactions of each of its addresses in the
-- chain at that block. They are written once, in a field of the same
-- entry as the layer, and they go when the layer goes. The mempool is
-- never in them: the requests lay it over them as they lay it over the
-- layer.
--
-- Like the layer, they are made from those of an earlier block of the same
-- chain ('Haskoin.Store.XPub.Layer.advanced'): the head of an address that
-- no block between them touched is the same, and only the addresses that
-- the blocks touched are read from the index.
module Haskoin.Store.XPub.Heads
  ( -- * Heads
    Heads (..),
    headSize,
    encodeHeads,
    decodeHeads,
    headsFit,

    -- * Making them
    readHeads,
    advancedHeads,

    -- * What a page reads
    knownOf,
  )
where

import Control.Monad (replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Serialize (Get, Put, get, put, runGet, runPut)
import Data.Serialize.Get (getByteString, getWord32be, getWord8, isEmpty)
import Data.Serialize.Put (putByteString, putWord32be, putWord8)
import Haskoin (Address)
import Haskoin.Store.Common (txRefKey)
import Haskoin.Store.Data (Balance (..), BlockRef (..), TxRef (..))
import Haskoin.Store.Database.Query.Pooled (Known (..))
import Haskoin.Store.Database.Types (MemSummary)
import Haskoin.Store.XPub.Layer (Layer (..))

-- | The heads of the addresses of a layer, in the order of its addresses:
-- one list of transactions for each, newest first, empty for an address
-- with no transaction in the chain.
data Heads = Heads
  { -- | the hash of the block of the layer, as its 32 bytes
    block :: !ByteString,
    external :: ![[TxRef]],
    change :: ![[TxRef]]
  }
  deriving (Eq, Show)

-- | How many transactions of an address its head holds. An address with
-- no more transactions than that is never read from the index by a page.
headSize :: Int
headSize = 2

-- | The first byte of an entry: the way it is written.
headsFormat :: (Num a) => a
headsFormat = 1

-- | Heads as an entry of the cache: the format, the block, the numbers of
-- external and change addresses, and for each address its number of
-- transactions and the transactions, each as a height, a position and the
-- 32 bytes of its hash.
encodeHeads :: Heads -> ByteString
encodeHeads h = runPut $ do
  putWord8 headsFormat
  putByteString h.block
  putWord32be (fromIntegral (length h.external))
  putWord32be (fromIntegral (length h.change))
  mapM_ putPlaces (h.external <> h.change)

putPlaces :: [TxRef] -> Put
putPlaces ts = do
  putWord8 (fromIntegral (length ts))
  mapM_ place ts
  where
    place TxRef {block = BlockRef {height, position}, txid} =
      putWord32be height >> putWord32be position >> put txid
    place TxRef {block = MemRef {}} = error "A transaction of the mempool in the heads of the chain"

getPlaces :: Get [TxRef]
getPlaces = do
  n <- getWord8
  when (fromIntegral n > headSize) (fail ("a head of " <> show n <> " transactions"))
  replicateM (fromIntegral n) $ do
    block <- BlockRef <$> getWord32be <*> getWord32be
    txid <- get
    return TxRef {block, txid}

-- | The heads of an entry, or why it is none: an entry written another
-- way, as by a later version of the store, is one.
decodeHeads :: ByteString -> Either String Heads
decodeHeads = runGet $ do
  format <- getWord8
  when (format /= headsFormat) (fail ("an entry of format " <> show format))
  block <- getByteString 32
  ext <- getWord32be
  chg <- getWord32be
  external <- replicateM (fromIntegral ext) getPlaces
  change <- replicateM (fromIntegral chg) getPlaces
  done <- isEmpty
  unless done (fail "bytes after the entry")
  return Heads {block, external, change}

-- | Whether heads are those of a layer: of its block, with a list for each
-- of its addresses that has as many transactions as the address has in the
-- chain, up to 'headSize', all in the chain, newest first. Heads that are not are not
-- used; a page is then read as if the cache had none.
headsFit :: Layer -> Heads -> Bool
headsFit l h =
  h.block == l.block
    && chainFits l.external h.external
    && chainFits l.change h.change
  where
    chainFits bals hs = length bals == length hs && and (zipWith fits bals hs)
    fits b places =
      fromIntegral (length places) == min (fromIntegral headSize) b.txs
        && all (chained . (.block)) places
        && and (zipWith (>) (map txRefKey places) (map txRefKey (drop 1 places)))
    chained BlockRef {} = True
    chained MemRef {} = False

-- | The heads of a layer, read from the index of each address that has
-- transactions in the chain, all of them in one call: the newest
-- 'headSize' transactions of each of the addresses it is given, in their
-- order.
readHeads :: (Monad m) => ([Address] -> m [[TxRef]]) -> Layer -> m Heads
readHeads index l = made index l (Nothing <$ l.external) (Nothing <$ l.change)

-- | The heads of a layer, from the heads of an earlier block of the same
-- chain, for the same key: an address that no block between them touched
-- keeps its head, and the others are read from the index as 'readHeads'
-- does. Those that the old heads do not have, past their last address, are
-- read too. The result is what 'readHeads' gives, transaction for
-- transaction.
advancedHeads ::
  (Monad m) =>
  -- | whether a block after the earlier one, up to the block of the layer,
  -- touched an address
  (Address -> Bool) ->
  ([Address] -> m [[TxRef]]) ->
  -- | the heads of the earlier block
  Heads ->
  Layer ->
  m Heads
advancedHeads touched index old l =
  made index l (kept l.external old.external) (kept l.change old.change)
  where
    -- the old heads are walked with the addresses, once: an address past
    -- the last of the old heads has none to keep
    kept bs hs = zipWith keep bs (map Just hs <> repeat Nothing)
    keep b h
      | touched b.address = Nothing
      | otherwise = h

-- | Heads of a layer, from what is kept of earlier ones and the index.
made ::
  (Monad m) =>
  ([Address] -> m [[TxRef]]) ->
  Layer ->
  -- | the heads kept for the external addresses, in their order
  [Maybe [TxRef]] ->
  -- | the heads kept for the change addresses, in their order
  [Maybe [TxRef]] ->
  m Heads
made index l ke kc = do
  let slots = zip l.external ke <> zip l.change kc
      need = [b.address | (b, Nothing) <- slots, b.txs > 0]
  found <- index need
  unless (length found == length need) (error "Fewer heads read than asked for")
  let fill ((_, Just h) : rest) fs = h : fill rest fs
      fill ((b, Nothing) : rest) fs
        | b.txs > 0, f : fs' <- fs = f : fill rest fs'
        | otherwise = [] : fill rest fs
      fill [] _ = []
      (ext, chg) = splitAt (length l.external) (fill slots found)
  return Heads {block = l.block, external = ext, change = chg}

-- | What a page of transactions or unspent outputs needs to know of each
-- address of a layer: its numbers in the chain, its head, and what the
-- pool does at it, from the summaries of the pool at the addresses of the
-- layer in the order of the layer.
knownOf :: Layer -> Heads -> [Maybe MemSummary] -> HashMap Address Known
knownOf l h sums =
  HashMap.fromList
    [ (b.address, Known {txs = b.txs, utxo = b.utxo, places, summary})
    | (b, places, summary) <-
        zip3 (l.external <> l.change) (h.external <> h.change) (sums <> repeat Nothing)
    ]
