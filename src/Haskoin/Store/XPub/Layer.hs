{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.XPub.Layer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The cache of extended public keys (xpubs): for a key, the balances of
-- its addresses in the chain as of one block. This is its \/chain layer\/.
--
-- = Why it is simple
--
-- A layer is what a scan of the key finds in the chain at a block
-- ('Haskoin.Store.Common.scanXPubBals' over the balances of the database as it was at that
-- block): the addresses of each chain of the key (external and change) up
-- to the gap, and the balance of each. It is a function of the key, the
-- gaps and the block, and of nothing else. So:
--
-- * __It never changes.__ A new block has new layers. Nothing in Redis is
--   updated when a block or a mempool transaction comes.
-- * __Every store computes the same one.__ Two stores that write the layer
--   of a key at once write the same bytes, so no lock, lease, version or
--   queue stands between them, and no store waits for another.
-- * __A store that finds none computes it.__ It answers its request from
--   it and offers it to the cache.
--
-- = The mempool
--
-- The mempool is laid over the layer for each request ('layered'): what
-- the pool does at the addresses of the layer is read in one call, and
-- the scan runs again over the sums, so the gap is counted from the last
-- address used in the chain /or/ the pool. Only where the pool pays into
-- the gap does the scan read past the layer, and those few addresses are
-- read from the database. The answer is the one that a scan of the
-- database with the pool on top gives, address for address.
--
-- A layer of another block, or of other gaps, still has the addresses of
-- the key, which cost ten times more to derive than their balances cost to
-- read: the store reads the balances again and derives nothing.
--
-- = What the cache keeps
--
-- At most a number of keys (the only setting). The priority of an entry is
-- its number of addresses plus a level that rises to the priority of each
-- entry pushed out (GreedyDual), so both size and recent use count. A full
-- cache takes a new entry only if its priority is at least the lowest one
-- there, which it replaces. There is no smallest size, no limit in bytes
-- and no expiry. The script is @src\/Haskoin\/Store\/XPub\/lua\/layer.lua@.
module Haskoin.Store.XPub.Layer
  ( -- * A layer
    Layer (..),
    layerOf,
    layerCost,
    encodeLayer,
    decodeLayer,

    -- * The pool on top
    layered,

    -- * In Redis
    layerId,
    layerGet,
    layerPut,
    layerDrop,
  )
where

import Control.Monad (replicateM, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Default (def)
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.HashMap.Strict qualified as HashMap
import Data.Maybe (isJust)
import Data.Serialize (Get, Put, encode, get, put, runGet, runPut)
import Data.Serialize.Get (getByteString, getWord32be, getWord64be, getWord8, isEmpty)
import Data.Serialize.Put (putByteString, putWord32be, putWord64be, putWord8)
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32)
import Database.Redis (Connection)
import Database.Redis qualified as R
import Haskoin (Address, encodeHex, sha256)
import Haskoin.Store.Common (scanXPubWith)
import Haskoin.Store.Data (Balance (..), XPubBal (..), XPubSpec)
import Haskoin.Store.Database.Query.Pooled (applySummary)
import Haskoin.Store.Database.Types (BalVal (..), Held (..), MemSummary, heldBalance)
import Haskoin.Store.Fleet.Script (Script, evalScript, script)

-- | The balances in the chain of the addresses of an xpub, as of a block.
data Layer = Layer
  { -- | the hash of the block, as its 32 bytes
    block :: !ByteString,
    -- | the gaps that the scan ran with
    initGap :: !Word32,
    gap :: !Word32,
    -- | the external addresses that the scan read, from index 0 with none
    -- missing, each with its balance in the chain
    -- as stored, with its head
    external :: ![Held],
    -- | the change addresses, likewise
    change :: ![Held]
  }
  deriving (Eq, Show)

-- | The layer that a scan of the chain at a block found. 'Nothing' if the
-- hash is not of 32 bytes, or if the indices of a chain do not run from 0
-- with none missing, which an entry cannot say: a key with an index that
-- has no address, which no known key has, is then not cached.
layerOf :: ByteString -> Word32 -> Word32 -> [(XPubBal, Held)] -> Maybe Layer
layerOf block initGap gap xbals = do
  unless (B.length block == 32) Nothing
  external <- chain 0
  change <- chain 1
  unless (length external + length change == length xbals) Nothing
  return Layer {block, initGap, gap, external, change}
  where
    chain m =
      let own = [(i, h) | (b, h) <- xbals, [c, i] <- [b.path], c == (m :: Word32)]
       in if map fst own == take (length own) [0 ..] then Just (map snd own) else Nothing

-- | What a layer costs to make again, by which the cache ranks it: its
-- number of addresses, each of which is derived and read.
layerCost :: Layer -> Int
layerCost l = length l.external + length l.change

-- | The first byte of an entry: the way it is written.
layerFormat :: (Num a) => a
layerFormat = 2

-- | A layer as an entry of the cache.
encodeLayer :: Layer -> ByteString
encodeLayer l = runPut $ do
  putWord8 layerFormat
  putByteString l.block
  putWord32be l.initGap
  putWord32be l.gap
  putWord32be (fromIntegral (length l.external))
  putWord32be (fromIntegral (length l.change))
  mapM_ putBalance l.external
  mapM_ putBalance l.change

-- | An address, then 0 for one never used, or 1 and the seven numbers of
-- its balance as stored: the five, and the two places of its head.
putBalance :: Held -> Put
putBalance h = do
  put h.address
  if h.val == def
    then putWord8 0
    else do
      putWord8 1
      mapM_ putWord64be [v.confirmed, v.unconfirmed, v.utxo, v.txs, v.received, v.newest, v.second]
  where
    v = h.val

getBalance :: Get Held
getBalance = do
  address <- get
  getWord8 >>= \case
    0 -> return Held {address, val = def}
    1 -> do
      confirmed <- getWord64be
      unconfirmed <- getWord64be
      utxo <- getWord64be
      txs <- getWord64be
      received <- getWord64be
      newest <- getWord64be
      second <- getWord64be
      return Held {address, val = BalVal {confirmed, unconfirmed, utxo, txs, received, newest, second}}
    n -> fail ("a balance of an unknown kind: " <> show n)

-- | The layer of an entry, or why it is none: an entry written another
-- way, as by a later version of the store, is one.
decodeLayer :: ByteString -> Either String Layer
decodeLayer = runGet $ do
  format <- getWord8
  when (format /= layerFormat) (fail ("an entry of format " <> show format))
  block <- getByteString 32
  initGap <- getWord32be
  gap <- getWord32be
  ext <- getWord32be
  chg <- getWord32be
  external <- replicateM (fromIntegral ext) getBalance
  change <- replicateM (fromIntegral chg) getBalance
  done <- isEmpty
  unless done (fail "bytes after the entry")
  return Layer {block, initGap, gap, external, change}

-- | The balances of an xpub with the pool on top of its layer: what
-- 'Haskoin.Store.Common.scanXPubBals' gives over the balances of the chain with the pool
-- applied, read from the layer for its addresses.
--
-- The pool only adds use to an address (a transaction of the pool at an
-- address makes it used, and none makes a used address unused), so this
-- scan reads every address that the scan of the chain read, and past them
-- only where the pool pays into the gap.
layered ::
  (Monad m) =>
  -- | what the pool does at each address, in their order
  ([Address] -> m [Maybe MemSummary]) ->
  -- | the balances, pool applied, of addresses that the layer has not,
  -- each with its balance in the chain as stored
  ([Address] -> m [(Balance, Held)]) ->
  Layer ->
  -- | the external addresses after those of the layer, with their indices
  [(Word32, Address)] ->
  -- | the change addresses after those of the layer
  [(Word32, Address)] ->
  m [(XPubBal, Held)]
layered summaries beyond l moreExt moreChg = do
  let chain = l.external <> l.change
      addrs = map (.address) chain
  sums <- if null chain then return [] else summaries addrs
  let applied h s = let c = heldBalance h in (maybe c (applySummary c) s, h)
      known = HashMap.fromList (zip addrs (zipWith applied chain sums))
      fill (a : as) more = case HashMap.lookup a known of
        Just b -> b : fill as more
        Nothing -> case more of
          b : bs -> b : fill as bs
          [] -> []
      fill [] _ = []
      balances as = fill as <$> beyond [a | a <- as, not (HashMap.member a known)]
      indexed bals more = zip [0 ..] (map (.address) bals) <> more
  map (fmap snd) <$> scanXPubWith fst balances l.initGap l.gap (indexed l.external moreExt) (indexed l.change moreChg)

-- | The name of an xpub in the cache: 16 bytes of the hash of the key and
-- the kind of its addresses, in hexadecimal.
layerId :: XPubSpec -> ByteString
layerId = encodeUtf8 . encodeHex . B.take 16 . encode . sha256 . encode

layerScript :: Script
layerScript = script $(makeRelativeToProject "src/Haskoin/Store/XPub/lua/layer.lua" >>= embedFile)
{-# NOINLINE layerScript #-}

-- | The entry of an xpub under a prefix, marked as used if it is there.
-- The mark is a second command, whose failure is not the reader's: a Redis
-- that has no memory left still reads.
layerGet :: Connection -> ByteString -> ByteString -> IO (Maybe ByteString)
layerGet conn prefix name = do
  entry <-
    R.runRedis conn (R.get (prefix <> "xb:" <> name)) >>= \case
      Right e -> return e
      Left e -> fail ("Redis error: " <> show e)
  when (isJust entry) . void $
    (R.runRedis conn (evalScript layerScript [] ["use", prefix, name]) :: IO (Either R.Reply Integer))
  return entry

-- | Offer an entry to the cache, which keeps at most a number of them:
-- whether it was taken. A cache that is full of entries that rank above
-- it refuses it, and so does a Redis that has no memory left.
layerPut :: Connection -> ByteString -> Int -> ByteString -> Layer -> IO Bool
layerPut conn prefix most name l =
  R.runRedis conn (evalScript layerScript [] ["put", prefix, name, num (layerCost l), num most, encodeLayer l]) >>= \case
    Right (n :: Integer) -> return (n == 1)
    Left _ -> return False
  where
    num = C.pack . show

-- | Forget the entry of an xpub: whether there was one. The next request
-- for the key makes it again.
layerDrop :: Connection -> ByteString -> ByteString -> IO Bool
layerDrop conn prefix name =
  R.runRedis conn (evalScript layerScript [] ["drop", prefix, name]) >>= \case
    Right (n :: Integer) -> return (n == 1)
    Left e -> fail ("Redis error: " <> show e)
