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
-- * __It never changes.__ An entry is named by the key, the gaps and the
--   block, is written once and is never written again. A new block has new
--   layers. Nothing in Redis is updated when a block or a mempool
--   transaction comes, and a request that answers from a block reads the
--   layer of that block or none.
-- * __Every store computes the same one.__ Two stores that write the layer
--   of a key at once write the same bytes, so no lock, lease, version or
--   queue stands between them, and no store waits for another.
-- * __A store that finds none computes it.__ It answers its request from
--   it and offers it to the cache.
-- * __It can go at any time.__ The cache drops layers as it likes: every
--   read is of one whole layer, so a missing one only costs the work of
--   making it.
--
-- = From one block to the next
--
-- The balances at a block differ from those at a block before it only at
-- the addresses that the blocks between them touched (the addresses of the
-- outputs that their transactions spend and make). So the layer of a block
-- is made from the layer of an earlier block of its chain: the scan runs
-- again, reading from the database only those addresses, and any that the
-- old layer has not ('advanced'). The result is what a scan of the whole
-- key gives, byte for byte. "Haskoin.Store.XPub.Steps" says what each
-- block touched.
--
-- = Heads
--
-- Beside the layer of a block, the same hash can hold the heads of that
-- block ("Haskoin.Store.XPub.Heads"): the newest transactions in the chain
-- of each address of the layer, which a request for a page of transactions
-- uses to open only the addresses that the page reaches. They are a second
-- field, named by the block's hash and one more byte, written once by
-- 'headsPut' only if the layer of the block is there, and removed with
-- that layer when it is trimmed, evicted or dropped. They add nothing to
-- the cost of the key. A request for balances never reads or writes them.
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
-- A layer of a block that is too far back, or of another chain, still has
-- the addresses of the key, which cost ten times more to derive than their
-- balances cost to read: the store reads the balances again and derives
-- nothing.
--
-- = What the cache keeps
--
-- At most a number of keys (the only setting), and of each key the layers
-- of the last 'layersKept' blocks written: the newest, and the one before
-- it for the requests that still answer from that block. The priority of
-- a key is its number of addresses plus a level that rises to the priority
-- of each key pushed out (GreedyDual), so both size and recent use count.
-- A full cache takes a new key only if its priority is at least the lowest
-- one there, which it replaces. There is no smallest size, no limit in
-- bytes and no expiry. The script is
-- @src\/Haskoin\/Store\/XPub\/lua\/layer.lua@.
module Haskoin.Store.XPub.Layer
  ( -- * A layer
    Layer (..),
    layerOf,
    layerCost,
    encodeLayer,
    decodeLayer,

    -- * From one block to the next
    advanced,

    -- * The pool on top
    layered,

    -- * In Redis
    layerId,
    layersKept,
    Written (..),
    layerGet,
    layerFetch,
    layerPut,
    layerDrop,
    headsFetch,
    headsPut,
  )
where

import Control.Monad (replicateM, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.HashMap.Strict qualified as HashMap
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (isJust)
import Data.Serialize (Get, Put, encode, get, put, runGet, runPut)
import Data.Serialize.Get (getByteString, getWord32be, getWord64be, getWord8, isEmpty)
import Data.Serialize.Put (putByteString, putWord32be, putWord64be, putWord8)
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32)
import Database.Redis (Connection)
import Database.Redis qualified as R
import Haskoin (Address, encodeHex, sha256)
import Haskoin.Store.Common (scanXPubBals)
import Haskoin.Store.Data (Balance (..), XPubBal (..), XPubSpec, nullBalance, zeroBalance)
import Haskoin.Store.Database.Query.Pooled (applySummary)
import Haskoin.Store.Database.Types (MemSummary)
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
    external :: ![Balance],
    -- | the change addresses, likewise
    change :: ![Balance]
  }
  deriving (Eq, Show)

-- | The layer that a scan of the chain at a block found. 'Nothing' if the
-- hash is not of 32 bytes, or if the indices of a chain do not run from 0
-- with none missing, which an entry cannot say: a key with an index that
-- has no address, which no known key has, is then not cached.
layerOf :: ByteString -> Word32 -> Word32 -> [XPubBal] -> Maybe Layer
layerOf block initGap gap xbals = do
  unless (B.length block == 32) Nothing
  external <- chain 0
  change <- chain 1
  unless (length external + length change == length xbals) Nothing
  return Layer {block, initGap, gap, external, change}
  where
    chain m =
      let own = [(i, b.balance) | b <- xbals, [c, i] <- [b.path], c == (m :: Word32)]
       in if map fst own == take (length own) [0 ..] then Just (map snd own) else Nothing

-- | What a layer costs to make again, by which the cache ranks it: its
-- number of addresses, each of which is derived and read.
layerCost :: Layer -> Int
layerCost l = length l.external + length l.change

-- | The first byte of an entry: the way it is written.
layerFormat :: (Num a) => a
layerFormat = 1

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

-- | An address, then 0 for one never used, or 1 and its five numbers.
putBalance :: Balance -> Put
putBalance b = do
  put b.address
  if nullBalance b
    then putWord8 0
    else do
      putWord8 1
      mapM_ putWord64be [b.confirmed, b.unconfirmed, b.utxo, b.txs, b.received]

getBalance :: Get Balance
getBalance = do
  address <- get
  getWord8 >>= \case
    0 -> return (zeroBalance address)
    1 -> do
      confirmed <- getWord64be
      unconfirmed <- getWord64be
      utxo <- getWord64be
      txs <- getWord64be
      received <- getWord64be
      return Balance {address, confirmed, unconfirmed, utxo, txs, received}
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
  -- | the balances, pool applied, of addresses that the layer has not
  ([Address] -> m [Balance]) ->
  Layer ->
  -- | the external addresses after those of the layer, with their indices
  [(Word32, Address)] ->
  -- | the change addresses after those of the layer
  [(Word32, Address)] ->
  m [XPubBal]
layered summaries beyond l moreExt moreChg = do
  let chain = l.external <> l.change
      addrs = map (.address) chain
  sums <- if null chain then return [] else summaries addrs
  let known = HashMap.fromList (zip addrs (zipWith (\c -> maybe c (applySummary c)) chain sums))
  scanKnown known beyond l moreExt moreChg

-- | The balances of an xpub in the chain at a block, from its layer at an
-- earlier block of the same chain: what 'Haskoin.Store.Common.scanXPubBals'
-- gives over the balances of the chain at the later block. 'layerOf' makes
-- the layer of the later block of them.
--
-- An address that no block between the two touched has the balance that
-- the old layer says. The others are read. Blocks only add use to an
-- address, so this scan reads every address that the old scan read, and
-- past them only where the blocks paid into the gap.
advanced ::
  (Monad m) =>
  -- | whether a block after that of the layer, up to the later block,
  -- touched an address
  (Address -> Bool) ->
  -- | the balances in the chain at the later block
  ([Address] -> m [Balance]) ->
  Layer ->
  -- | the external addresses after those of the layer, with their indices
  [(Word32, Address)] ->
  -- | the change addresses after those of the layer
  [(Word32, Address)] ->
  m [XPubBal]
advanced touched chain l =
  scanKnown (HashMap.fromList [(b.address, b) | b <- l.external <> l.change, not (touched b.address)]) chain l

-- | Scan an xpub again with the gaps and the addresses of a layer: the
-- balances that are known are taken as they are, and the others are asked
-- for, those of the layer and those past it.
scanKnown ::
  (Monad m) =>
  HashMap.HashMap Address Balance ->
  ([Address] -> m [Balance]) ->
  Layer ->
  [(Word32, Address)] ->
  [(Word32, Address)] ->
  m [XPubBal]
scanKnown known beyond l moreExt moreChg = do
  let fill (a : as) more = case HashMap.lookup a known of
        Just b -> b : fill as more
        Nothing -> case more of
          b : bs -> b : fill as bs
          [] -> []
      fill [] _ = []
      balances as = fill as <$> beyond [a | a <- as, not (HashMap.member a known)]
      indexed bals more = zip [0 ..] (map (.address) bals) <> more
  scanXPubBals balances l.initGap l.gap (indexed l.external moreExt) (indexed l.change moreChg)

-- | The name of an xpub in the cache: 16 bytes of the hash of the key,
-- the kind of its addresses and the gaps of the scan, in hexadecimal. With
-- the block, it names a layer.
layerId :: Word32 -> Word32 -> XPubSpec -> ByteString
layerId initGap gap x = encodeUtf8 . encodeHex . B.take 16 . encode . sha256 $ encode x <> encode (initGap, gap)

-- | Of how many blocks the cache keeps the layers of a key: the last ones
-- written. Two, so that the layer of a new block does not take away the
-- one that requests answering from the block before it still read.
layersKept :: Int
layersKept = 2

-- | A block whose layer of a key the cache has, with its height.
data Written = Written
  { height :: !Word32,
    -- | the hash of the block, as its 32 bytes
    block :: !ByteString
  }
  deriving (Eq, Show)

-- | The blocks of the list that the cache keeps with the layers of a key,
-- oldest written first: 36 bytes each, the height and the hash.
writtenOf :: ByteString -> [Written]
writtenOf bytes
  | B.length bytes < 36 = []
  | otherwise =
      let (one, rest) = B.splitAt 36 bytes
          (h, block) = B.splitAt 4 one
       in Written {height = B.foldl' (\n b -> n * 256 + fromIntegral b) 0 h, block} : writtenOf rest

layerScript :: Script
layerScript = script $(makeRelativeToProject "src/Haskoin/Store/XPub/lua/layer.lua" >>= embedFile)
{-# NOINLINE layerScript #-}

-- | The layer of an xpub at a block under a prefix, marked as used if it is
-- there, and the blocks whose layers of the xpub the cache has, oldest
-- written first. The mark is a second command, whose failure is not the
-- reader's: a Redis that has no memory left still reads.
layerGet :: Connection -> ByteString -> ByteString -> ByteString -> IO (Maybe ByteString, [Written])
layerGet conn prefix name block =
  R.runRedis conn (R.hmget (prefix <> "xl:" <> name) (block :| ["o"])) >>= \case
    Right [entry, order] -> do
      when (isJust entry) . void $
        (R.runRedis conn (evalScript layerScript [] ["use", prefix, name]) :: IO (Either R.Reply Integer))
      return (entry, maybe [] writtenOf order)
    Right other -> fail ("Redis answered a read of two fields with " <> show (length other))
    Left e -> fail ("Redis error: " <> show e)

-- | The layer of an xpub at a block, if the cache has it: to make the layer
-- of another block from. It does not count as a use.
layerFetch :: Connection -> ByteString -> ByteString -> ByteString -> IO (Maybe ByteString)
layerFetch conn prefix name block =
  R.runRedis conn (R.hget (prefix <> "xl:" <> name) block) >>= \case
    Right e -> return e
    Left e -> fail ("Redis error: " <> show e)

-- | Offer the layer of an xpub at a block of a height to the cache, which
-- keeps at most a number of xpubs: whether it has the xpub now. A layer
-- that is there is not written again: it is the same one. A cache that is
-- full of xpubs that rank above this one refuses it, and so does a Redis
-- that has no memory left.
layerPut :: Connection -> ByteString -> Int -> ByteString -> Word32 -> Layer -> IO Bool
layerPut conn prefix most name height l =
  R.runRedis conn (evalScript layerScript [] ["put", prefix, name, num (layerCost l), num most, num layersKept, at, encodeLayer l]) >>= \case
    Right (n :: Integer) -> return (n == 1)
    Left _ -> return False
  where
    num = C.pack . show
    at = runPut (putWord32be height >> putByteString l.block)

-- | Forget an xpub, with its layers of every block: whether there was one.
-- The next request for the key makes its layer again.
layerDrop :: Connection -> ByteString -> ByteString -> IO Bool
layerDrop conn prefix name =
  R.runRedis conn (evalScript layerScript [] ["drop", prefix, name]) >>= \case
    Right (n :: Integer) -> return (n == 1)
    Left e -> fail ("Redis error: " <> show e)

-- | The heads of the addresses of an xpub at a block, as an entry
-- ("Haskoin.Store.XPub.Heads"), if the cache has them. They are read by
-- the requests for pages only, and do not count as a use.
headsFetch :: Connection -> ByteString -> ByteString -> ByteString -> IO (Maybe ByteString)
headsFetch conn prefix name block =
  R.runRedis conn (R.hget (prefix <> "xl:" <> name) (block <> "h")) >>= \case
    Right e -> return e
    Left e -> fail ("Redis error: " <> show e)

-- | Offer the heads of an xpub at a block to the cache: whether it has
-- them now. They are kept only while the cache has the layer of the same
-- block, so a layer that went meanwhile refuses them. Heads that are there
-- are not written again: they are the same. A Redis that has no memory
-- left refuses them too.
headsPut :: Connection -> ByteString -> ByteString -> ByteString -> ByteString -> IO Bool
headsPut conn prefix name block heads =
  R.runRedis conn (evalScript layerScript [] ["heads", prefix, name, block, heads]) >>= \case
    Right (n :: Integer) -> return (n == 1)
    Left _ -> return False
