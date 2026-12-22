{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.XPub.Tree
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The tree of an extended public key (xpub) in the cache: what a scan of
-- the key finds in the chain at a block ('Haskoin.Store.Common.scanXPubBals'),
-- cut in pages under nodes that hold the sums of what is below them, so
-- that a block rewrites only the path to what it touched, and a request
-- reads only the pages with the newest transactions.
--
-- = The parts
--
-- * A __page__ holds 64 addresses of one chain in a row, by index; the
--   last page of a chain stops at its cut. It starts with the newest
--   number of each address, at a fixed width, which the script reads; then
--   the balance in the chain and the head (two newest entries) of each.
--   It holds no address: the address lists have them.
-- * A __node__ holds up to 64 children, pages or nodes, each with its
--   name and its t'Summary'.
-- * The __root__ holds the two chains, each with its cut and its top,
--   and the ranges of the key once they are built ('Ranges').
-- * A __range__ is the transactions of the key whose numbers share all
--   but their last bits (16 in production): how many there are, how many
--   received and sent as the filters of Blockchain.info count them, what
--   they move in all, and the addresses that they touch, in a t'Range'.
--   Ranges are kept in __groups__ of 64, counted from the oldest, each a
--   field named by its hash; the root holds each group's name and sums.
-- * The __name__ of a page, node, root or group is the first 16 bytes of
--   the SHA-256 of its bytes ('nameOf').
-- * The __address lists__ @a0@ and @a1@ hold the addresses of each chain,
--   in the order of their indices: they follow from the key alone, and
--   only grow.
--
-- The shape follows from the cut alone: a chain of @P@ pages has the
-- least @L@ levels of nodes with @64^L >= P@. So every store builds the
-- same bytes, and the same names, from the same key, gaps and block, and
-- two stores that put at once write the same fields: no lock.
--
-- = From one block to the next
--
-- 'advance' makes the tree of a block from that of an earlier block of
-- the same chain: it reads again only the addresses that the blocks
-- between touched, rebuilds their pages and the nodes above them, and
-- moves a cut by the rule of the scan where a touched address of the last
-- gap is now used. The result is the tree that 'build' makes from nothing,
-- with the ranges of the earlier tree carried forward when it had them:
-- 'build' makes none, and the first request that needs them builds them
-- from the whole history and swaps them in ('treeRanges').
--
-- = In Redis
--
-- The script @src\/Haskoin\/Store\/XPub\/lua\/tree.lua@ keeps the trees of
-- a key in one hash ('treeKey'), with the versions of its two highest
-- blocks, and answers the reads of a request ('treeWallet').
module Haskoin.Store.XPub.Tree
  ( -- * Keys in the cache
    layerId,
    Written (..),
    layersKept,
    layerExpiry,

    -- * Parts
    Name (..),
    nameOf,
    Summary (..),
    Child (..),
    Slot (..),
    Top (..),
    Root (..),
    Ranges (..),
    RangeGroup (..),
    Range (..),
    chainSummary,
    encodePage,
    decodePage,
    encodeNode,
    decodeNode,
    encodeRoot,
    decodeRoot,
    encodeGroup,
    decodeGroup,

    -- * Ranges
    rangesOf,
    mergeRanges,
    encodeMarks,
    decodeMarks,
    groupsOf,
    Upkeep (..),

    -- * A tree
    Tree (..),
    build,
    buildFrom,
    Old (..),
    oldOf,
    Offer (..),
    offerAll,
    advance,
    PageAt (..),
    Want (..),
    descend,
    pageSize,

    -- * The address lists
    addressWidth,
    addressList,
    decodeAddresses,

    -- * In Redis
    treeFormat,
    treeKey,
    KeyRead (..),
    Found (..),
    treeWallet,
    treeNodes,
    treePages,
    treeRanges,
    Stored (..),
    treePut,
    treeAddresses,
    poolMembers,
    pagesRead,

    -- * In memory
    AddrLists,
    newAddrLists,
    addrListGet,
    addrListPut,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, readMVar)
import Control.Monad (forM, replicateM, unless, when)
import Data.Bits (setBit, shiftL, shiftR, testBit, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise
  ( Get,
    Put,
    encode,
    get,
    getBE,
    getByteString,
    put,
    putBE,
    putByteString,
    remaining,
    runPut,
  )
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Hashable (Hashable)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Int (Int64)
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Ord (Down (..))
import Data.Sequence (Seq, ViewL (..), viewl, (|>))
import Data.Sequence qualified as Seq
import Data.Set qualified as Set
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32, Word64, Word8)
import Database.Redis (Connection, Reply (..))
import Database.Redis qualified as R
import Haskoin (Address, KnownNetwork, Net, Satoshi (..), encodeHex, sha256)
import Haskoin.Store.Common (scanXPubBals)
import Haskoin.Store.Data (Balance (..), XPubBal (..), XPubSpec, nullBalance, zeroBalance)
import Haskoin.Store.Database.Small (decodeSmall, runGetSmall)
import Haskoin.Store.Database.Types (Entry (..))
import Haskoin.Store.Fleet.Script (Script, evalScript, script)
import System.IO.Unsafe (unsafePerformIO)

-------------------------------------------------------------------------------
-- Parts
-------------------------------------------------------------------------------

-- | The name of a page, node or root: the first 16 bytes of the SHA-256
-- of its bytes.
newtype Name = Name ByteString
  deriving (Eq, Ord, Show)
  deriving newtype (Hashable)

-- | The name of some bytes.
nameOf :: ByteString -> Name
nameOf = Name . B.take 16 . encode . sha256

-- | What is below a child: the sums of confirmed balance, coins,
-- transactions and received of its addresses in the chain, the last used
-- index and the newest number. Pages stop at the cut, so the sums are
-- those of the scan.
data Summary = Summary
  { confirmed :: !Word64,
    utxo :: !Word64,
    txs :: !Word64,
    received :: !Word64,
    lastUsed :: !(Maybe Word32),
    newest :: !(Maybe Word64)
  }
  deriving (Eq, Show)

instance Semigroup Summary where
  a <> b =
    Summary
      { confirmed = a.confirmed + b.confirmed,
        utxo = a.utxo + b.utxo,
        txs = a.txs + b.txs,
        received = a.received + b.received,
        lastUsed = max a.lastUsed b.lastUsed,
        newest = max a.newest b.newest
      }

instance Monoid Summary where
  mempty = Summary 0 0 0 0 Nothing Nothing

-- | A page or node under a node or a root.
data Child = Child {name :: !Name, summary :: !Summary}
  deriving (Eq, Show)

-- | An address of a page: its balance in the chain and its head, the
-- newest entries of its history, newest first, at most two.
data Slot (n :: Net) = Slot {balance :: !(Balance n), entries :: ![Entry]}
  deriving (Eq, Show)

-- | A chain of a root: its cut, and its top if the cut is not 0.
data Top = Top {cut :: !Word32, top :: !(Maybe Child)}
  deriving (Eq, Show)

-- | The root of a tree: the width of an address in the address lists, the
-- external and change chains, and the ranges of its transactions.
data Root = Root {width :: !Word8, external :: !Top, change :: !Top, ranges :: !Ranges}
  deriving (Eq, Show)

-- | The ranges of the transactions of a key in the chain at the block of
-- its tree: not built until a request needs them, which builds them once
-- for the block, and kept by an advance from then on. Built, the groups,
-- newest first: the ranges in groups of 64 counted from the oldest, so a
-- block changes only the newest group, or adds one.
data Ranges = NotBuilt | Built ![RangeGroup]
  deriving (Eq, Show)

-- | A group of ranges in the root: the name of its field and the sums of
-- its ranges.
data RangeGroup = RangeGroup
  { name :: !Name,
    distinct :: !Word32,
    received :: !Word32,
    sent :: !Word32,
    unknown :: !Word32,
    net :: !Int64
  }
  deriving (Eq, Show)

-- | The transactions of a key with a number in a range: the numbers with
-- the same bits above the width of a range (16 bits, @spanBits@ of the
-- database, so a range is a span of the histories). Its index; its
-- transactions counted once each however many addresses of the key they
-- touch; those received and those sent, as the filters of Blockchain.info
-- count them: by what a transaction moves at the key, and when that is
-- not above 0, with its fee added, which each t'Entry' of its spends
-- has; those whose direction needs their bodies, which move nothing
-- at the key and spend nothing from it, so their fee is not known; what
-- they all move at the key; and the indices of the addresses of each
-- chain that a transaction of the range touches. The indices are decoded
-- when they are used.
data Range = Range
  { range :: !Word32,
    distinct :: !Word32,
    received :: !Word32,
    sent :: !Word32,
    unknown :: !Word32,
    net :: !Int64,
    external :: IntSet,
    change :: IntSet
  }
  deriving (Eq, Show)

-- | The summary of a chain of a root.
chainSummary :: Top -> Summary
chainSummary t = maybe mempty (.summary) t.top

-- | Addresses in a page.
pageSize :: Int
pageSize = 64

putSummary :: Summary -> Put ()
putSummary s = do
  mapM_ (putBE @Word64) [s.confirmed, s.utxo, s.txs, s.received]
  putBE @Word32 (maybe 0 (+ 1) s.lastUsed)
  putBE @Word64 (maybe 0 (+ 1) s.newest)

getSummary :: Get Summary
getSummary = do
  confirmed <- getBE @Word64
  utxo <- getBE @Word64
  txs <- getBE @Word64
  received <- getBE @Word64
  lastUsed <- (\n -> if n == 0 then Nothing else Just (n - 1)) <$> getBE @Word32
  newest <- (\n -> if n == 0 then Nothing else Just (n - 1)) <$> getBE @Word64
  return Summary {confirmed, utxo, txs, received, lastUsed, newest}

putChild :: Child -> Put ()
putChild c = let Name n = c.name in putByteString n >> putSummary c.summary

getChild :: Get Child
getChild = Child <$> (Name <$> getByteString 16) <*> getSummary

-- | The bytes of a page: @p@, the count, the newest number plus one of
-- each address (0 for none), then the balance and head of each.
encodePage :: [Slot n] -> ByteString
encodePage ss = runPut $ do
  put @Word8 112
  put @Word8 (fromIntegral (length ss))
  mapM_ (putBE @Word64 . maybe 0 ((+ 1) . (.number)) . listToMaybe . (.entries)) ss
  mapM_ slot ss
  where
    slot s = do
      if nullBalance s.balance
        then put @Word8 0
        else do
          put @Word8 1
          let b = s.balance
          mapM_ (putBE @Word64) [b.confirmed.get, b.unconfirmed.get, b.utxo, b.txs, b.received.get]
      put @Word8 (fromIntegral (length s.entries))
      mapM_ (\e -> mapM_ (putBE @Word64) [e.number, e.paid, e.spent, e.fee]) s.entries

-- | The slots of a page, given its addresses, or why it is none.
decodePage :: [Address n] -> ByteString -> Either String [Slot n]
decodePage as = runGetSmall $ do
  kind <- get @Word8
  when (kind /= 112) (fail "not a page")
  n <- fromIntegral <$> get @Word8
  unless (n == length as) (fail ("a page of " <> show n <> " addresses for " <> show (length as)))
  news <- replicateM n (getBE @Word64)
  ss <- mapM slot as
  unless (map (maybe 0 ((+ 1) . (.number)) . listToMaybe . (.entries)) ss == news) (fail "a page that is not one")
  done <- (== 0) <$> remaining
  unless done (fail "bytes after the page")
  return ss
  where
    slot address = do
      balance <-
        get @Word8 >>= \case
          0 -> return (zeroBalance address)
          1 -> do
            [confirmed, unconfirmed, utxo, txs, received] <- replicateM 5 (getBE @Word64)
            return
              Balance
                { address,
                  confirmed = Satoshi confirmed,
                  unconfirmed = Satoshi unconfirmed,
                  utxo,
                  txs,
                  received = Satoshi received
                }
          k -> fail ("a balance of an unknown kind: " <> show k)
      k <- get @Word8
      when (k > 2) (fail ("a head of " <> show k <> " entries"))
      let entry = Entry <$> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64 <*> getBE @Word64
      entries <- replicateM (fromIntegral k) entry
      return Slot {balance, entries}

-- | The bytes of a node: @n@, the count of its children, and each.
encodeNode :: [Child] -> ByteString
encodeNode cs = runPut (put @Word8 110 >> put @Word8 (fromIntegral (length cs)) >> mapM_ putChild cs)

-- | The children of a node, or why it is none.
decodeNode :: ByteString -> Either String [Child]
decodeNode = runGetSmall $ do
  kind <- get @Word8
  when (kind /= 110) (fail "not a node")
  n <- get @Word8
  cs <- replicateM (fromIntegral n) getChild
  done <- (== 0) <$> remaining
  unless done (fail "bytes after the node")
  return cs

-- | The bytes of a root: @r@, the width, then each chain's cut and child
-- (zeros if the cut is 0); then 0 if the ranges are not built, or 1, the
-- count of the groups (4 bytes) and each: its name, its four counts (4
-- bytes each) and what it moves (8 bytes, two's complement).
encodeRoot :: Root -> ByteString
encodeRoot r = runPut $ do
  put @Word8 114 >> put @Word8 r.width >> chain r.external >> chain r.change
  case r.ranges of
    NotBuilt -> put @Word8 0
    Built gs -> do
      put @Word8 1
      putBE @Word32 (fromIntegral (length gs))
      mapM_ group gs
  where
    chain t = do
      putBE @Word32 t.cut
      putChild (fromMaybe (Child (Name (B.replicate 16 0)) mempty) t.top)
    group g = do
      let Name n = g.name
      putByteString n
      mapM_ (putBE @Word32) [g.distinct, g.received, g.sent, g.unknown]
      putBE @Word64 (fromIntegral g.net)

-- | A root, or why it is none.
decodeRoot :: ByteString -> Either String Root
decodeRoot = runGetSmall $ do
  kind <- get @Word8
  when (kind /= 114) (fail "not a root")
  width <- get @Word8
  external <- chain
  change <- chain
  ranges <-
    get @Word8 >>= \case
      0 -> return NotBuilt
      1 -> do
        n <- getBE @Word32
        Built <$> replicateM (fromIntegral n) group
      k -> fail ("ranges of an unknown kind: " <> show k)
  done <- (== 0) <$> remaining
  unless done (fail "bytes after the root")
  return Root {width, external, change, ranges}
  where
    chain = do
      cut <- getBE @Word32
      c <- getChild
      return Top {cut, top = if cut == 0 then Nothing else Just c}
    group = do
      name <- Name <$> getByteString 16
      [distinct, received, sent, unknown] <- replicateM 4 (getBE @Word32)
      net <- fromIntegral <$> getBE @Word64
      return RangeGroup {name, distinct, received, sent, unknown, net}

-- | The bytes of a group of ranges: @g@, the count of its ranges (1
-- byte), and each, newest first: its index and its four counts (4 bytes
-- each), what it moves (8 bytes, two's complement), and the indices of
-- each chain ('encodeMarks'): their length (4 bytes) and their bytes.
encodeGroup :: [Range] -> ByteString
encodeGroup rs = runPut $ do
  put @Word8 103
  put @Word8 (fromIntegral (length rs))
  mapM_ one rs
  where
    one x = do
      mapM_ (putBE @Word32) [x.range, x.distinct, x.received, x.sent, x.unknown]
      putBE @Word64 (fromIntegral x.net)
      marks x.external >> marks x.change
    marks m = do
      let bytes = encodeMarks m
      putBE @Word32 (fromIntegral (B.length bytes))
      putByteString bytes

-- | The bytes of a set of indices, the shorter of two forms: 0 and a
-- bitmap, index @j@ at bit @j mod 8@ of byte @j div 8@; or 1 and the gaps
-- from each index to the next, from -1, each in 7 bits a byte, least
-- significant first, the high bit set on all bytes but the last.
encodeMarks :: IntSet -> ByteString
encodeMarks m
  | IntSet.null m = B.empty
  | B.length gaps < B.length bitmap = B.cons 1 gaps
  | otherwise = B.cons 0 bitmap
  where
    bitmap = B.pack [byte k | k <- [0 .. IntSet.findMax m `div` 8]]
    byte k = foldl setBit 0 [j `mod` 8 | j <- [8 * k .. 8 * k + 7], IntSet.member j m]
    is = IntSet.toAscList m
    gaps = B.pack (concat (zipWith (\a b -> varint (b - a)) (-1 : is) is))
    varint n
      | n < 128 = [fromIntegral n]
      | otherwise = (fromIntegral (n .&. 127) .|. 128) : varint (n `shiftR` 7)

-- | The indices of 'encodeMarks', or why they are none.
decodeMarks :: ByteString -> Either String IntSet
decodeMarks bytes = case B.uncons bytes of
  Nothing -> Right IntSet.empty
  Just (0, bitmap) ->
    Right (IntSet.fromDistinctAscList [8 * k + j | (k, b) <- zip [0 ..] (B.unpack bitmap), j <- [0 .. 7], testBit b j])
  Just (1, gaps) -> IntSet.fromDistinctAscList <$> go (-1) 0 0 (B.unpack gaps)
  Just (k, _) -> Left ("indices of an unknown form: " <> show k)
  where
    go _ _ 0 [] = Right []
    go _ _ _ [] = Left "indices cut short"
    go before n sh (b : rest)
      | testBit b 7 = go before (n .|. (fromIntegral (b .&. 127) `shiftL` sh)) (sh + 7) rest
      | otherwise =
          let i = before + (n .|. (fromIntegral b `shiftL` sh))
           in (i :) <$> go i 0 0 rest

-- | The ranges of a group, newest first, or why it is none.
decodeGroup :: ByteString -> Either String [Range]
decodeGroup = runGetSmall $ do
  kind <- get @Word8
  when (kind /= 103) (fail "not a group of ranges")
  n <- get @Word8
  rs <- replicateM (fromIntegral n) one
  done <- (== 0) <$> remaining
  unless done (fail "bytes after the group")
  return rs
  where
    one = do
      [range, distinct, received, sent, unknown] <- replicateM 5 (getBE @Word32)
      net <- fromIntegral <$> getBE @Word64
      external <- marks
      change <- marks
      return Range {range, distinct, received, sent, unknown, net, external, change}
    -- decoded when used: a request reads the indices of few ranges
    marks = do
      bytes <- getBE @Word32 >>= getByteString . fromIntegral
      return (either (\e -> error ("The indices of a range: " <> e)) id (decodeMarks bytes))

-- | The levels of nodes above the pages of a chain of a cut.
levelsOf :: Word32 -> Int
levelsOf c = go 0 1
  where
    pages = (fromIntegral c + pageSize - 1) `div` pageSize :: Int
    go l cap
      | cap >= pages = l
      | otherwise = go (l + 1) (cap * 64)

-------------------------------------------------------------------------------
-- A tree
-------------------------------------------------------------------------------

-- | The tree of a key at a block, in memory.
data Tree (n :: Net) = Tree
  { root :: !Root,
    rootName :: !Name,
    -- | the root, every node and the pages, by name; of a tree that
    -- 'advance' made, only the pages that it changed
    fields :: !(HashMap Name ByteString),
    -- | the addresses of each chain, up to its cut
    external :: ![Address n],
    change :: ![Address n]
  }

-- | The pages of a chain and its top: the pages from slots, grouped in
-- nodes of 64 until one is left.
chainOf :: Word32 -> [Child] -> (Top, [(Name, ByteString)])
chainOf c = go []
  where
    go acc [] = (Top {cut = c, top = Nothing}, acc)
    go acc [one] = (Top {cut = c, top = Just one}, acc)
    go acc cs =
      let nodes = [(nameOf bytes, bytes, mconcat (map (.summary) g)) | g <- chunks cs, let bytes = encodeNode g]
       in go ([(n, b) | (n, b, _) <- nodes] <> acc) [Child n s | (n, _, s) <- nodes]

chunks :: [a] -> [[a]]
chunks [] = []
chunks xs = let (a, b) = splitAt pageSize xs in a : chunks b

-- | A page as a child: its name and summary, given its first index.
pageChild :: Word32 -> [Slot n] -> (Child, ByteString)
pageChild first ss = (Child (nameOf bytes) summary, bytes)
  where
    bytes = encodePage ss
    summary =
      Summary
        { confirmed = sum [s.balance.confirmed.get | s <- ss],
          utxo = sum [s.balance.utxo | s <- ss],
          txs = sum [s.balance.txs | s <- ss],
          received = sum [s.balance.received.get | s <- ss],
          lastUsed = maximum (Nothing : [Just i | (i, s) <- zip [first ..] ss, not (nullBalance s.balance)]),
          newest = maximum (Nothing : [Just e.number | s <- ss, e <- take 1 s.entries])
        }

-- | The width of the addresses of a key in its lists: 'Nothing' if they
-- are not all of one width, which a key never has.
addressWidth :: (KnownNetwork n) => [Address n] -> Maybe Word8
addressWidth as = case HashSet.toList (HashSet.fromList (map (B.length . encode) as)) of
  [] -> Just 0
  [w] | w < 256 -> Just (fromIntegral w)
  _ -> Nothing

-- | The tree of a key from the slots of each chain, from index 0 to the
-- cut. 'Left' for addresses of more than one width.
build :: (KnownNetwork n) => [Slot n] -> [Slot n] -> Either String (Tree n)
build ext chg = do
  let as c = map (.balance.address) c
  width <- maybe (Left "addresses of two widths") Right (addressWidth (as ext <> as chg))
  let side ss =
        let pages = [pageChild (fromIntegral (i * pageSize)) p | (i, p) <- zip [0 :: Int ..] (chunks ss)]
            (t, nodes) = chainOf (fromIntegral (length ss)) (map fst pages)
         in (t, [(c.name, b) | (c, b) <- pages] <> nodes)
      (te, fe) = side ext
      (tc, fc) = side chg
      root = Root {width, external = te, change = tc, ranges = NotBuilt}
      rootBytes = encodeRoot root
      rootName = nameOf rootBytes
  return
    Tree
      { root,
        rootName,
        fields = HashMap.fromList ((rootName, rootBytes) : fe <> fc),
        external = as ext,
        change = as chg
      }

-- | The tree of a key from nothing: the scan of the chain
-- ('scanXPubBals'), the heads of its used addresses, and 'build'. 'Left'
-- for a key with an index that has no address, which no known key has.
-- 'Nothing' for a key whose scan passes the most addresses, which the scan
-- stops at.
buildFrom ::
  (KnownNetwork n, Monad m) =>
  -- | balances in the chain
  ([Address n] -> m [Balance n]) ->
  -- | heads in the chain: two newest entries, newest first
  ([Address n] -> m [[Entry]]) ->
  -- | initial gap, gap, and the most addresses (0 for no limit)
  Word32 ->
  Word32 ->
  Word32 ->
  -- | the addresses of each chain, with their indices, from 0
  [(Word32, Address n)] ->
  [(Word32, Address n)] ->
  m (Maybe (Either String (Tree n)))
buildFrom balances heads igap gap most ext chg =
  scanXPubBals balances igap gap most ext chg >>= \case
    Nothing -> return Nothing
    Just xbals -> Just <$> fromScan heads xbals

-- | The tree of a key from the balances of its scan.
fromScan :: (KnownNetwork n, Monad m) => ([Address n] -> m [[Entry]]) -> [XPubBal n] -> m (Either String (Tree n))
fromScan heads xbals = do
  let own m = [(i, b.balance) | b <- xbals, [k, i] <- [b.path], k == (m :: Word32)]
      e = own 0
      c = own 1
  if map fst e /= take (length e) [0 ..] || map fst c /= take (length c) [0 ..]
    then return (Left "a key with an index that has no address")
    else do
      ss <- slotsOf heads (map snd (e <> c))
      let (se, sc) = splitAt (length e) ss
      return (build se sc)

-- | Slots of balances, with the heads of the used ones read.
slotsOf :: (Monad m) => ([Address n] -> m [[Entry]]) -> [Balance n] -> m [Slot n]
slotsOf heads bs = do
  let used = [b.address | b <- bs, b.txs > 0]
  hs <- if null used then return [] else heads used
  let found = HashMap.fromList (zip used hs)
  return [Slot b (take 2 (HashMap.findWithDefault [] b.address found)) | b <- bs]

-- | The ranges of the entries of addresses of a key, newest first, given
-- the width of a range in bits and, for each address, its chain, its
-- index and its entries. The entries of one transaction at several
-- addresses count once, by the sum of what it pays and takes at them.
rangesOf :: Int -> [((Word32, Int), [Entry])] -> [Range]
rangesOf bits placed =
  reverse (Map.elems (Map.fromListWith addRange (map one (Map.toAscList txs))))
  where
    txs =
      Map.fromListWith
        (\(a, f, s, p) (b, g, t, q) -> (a + b, max f g, s || t, Set.union p q))
        [ (e.number, (toInteger e.paid - toInteger e.spent, e.fee, e.spent > 0, Set.singleton (c, i)))
        | ((c, i), es) <- placed,
          e <- es
        ]
    one (n, (result, fee, spends, at)) =
      let k = fromIntegral (n `shiftR` bits)
          -- as the filters count it: the fee added when the result is not
          -- above 0
          r = if result > 0 then result else result + toInteger fee
          known = result > 0 || spends
          flag b = if b then 1 else 0
       in ( k,
            Range
              { range = k,
                distinct = 1,
                received = flag (known && r > 0),
                sent = flag (known && r < 0),
                unknown = flag (not known),
                net = fromInteger result,
                external = IntSet.fromList [i | (0, i) <- Set.toList at],
                change = IntSet.fromList [i | (1, i) <- Set.toList at]
              }
          )

-- | Two counts of one range, of transactions apart, as one.
addRange :: Range -> Range -> Range
addRange a b =
  a
    { distinct = a.distinct + b.distinct,
      received = a.received + b.received,
      sent = a.sent + b.sent,
      unknown = a.unknown + b.unknown,
      net = a.net + b.net,
      external = IntSet.union a.external b.external,
      change = IntSet.union a.change b.change
    }

-- | Ranges of transactions apart, as one list, newest first: those of a
-- range in both add up.
mergeRanges :: [Range] -> [Range] -> [Range]
mergeRanges a b =
  reverse (Map.elems (Map.unionWith addRange (byIndex a) (byIndex b)))
  where
    byIndex rs = Map.fromList [(x.range, x) | x <- rs]

-- | The groups of ranges, newest first, each with its bytes: groups of 64
-- counted from the oldest, so all but the newest are full.
groupsOf :: [Range] -> [(RangeGroup, ByteString)]
groupsOf rs =
  reverse
    [ ( RangeGroup
          { name = nameOf bytes,
            distinct = total (.distinct),
            received = total (.received),
            sent = total (.sent),
            unknown = total (.unknown),
            net = sum (map (.net) g)
          },
        bytes
      )
    | g <- chunks (reverse rs),
      let bytes = encodeGroup (reverse g)
          total f = sum (map f g)
    ]

-- | What an advance needs to keep the ranges of a tree: the width of a
-- range in bits, the count of the transactions of the chain up to the old
-- block (the number of the next one), and the entries at the later block
-- of addresses with a number at or above one, newest first, in the order
-- of the addresses.
data Upkeep (n :: Net) m = Upkeep
  { bits :: !Int,
    from :: !Word64,
    entriesFrom :: Word64 -> [Address n] -> m [[Entry]]
  }

-- | What an earlier version of a tree gives to an advance: its root, the
-- pages of each chain in order, and the names of its nodes.
data Old = Old
  { root :: !Root,
    external :: ![Child],
    change :: ![Child],
    names :: !(HashSet.HashSet Name)
  }

-- | The old version of a tree from its root and nodes: what the script
-- @nodes@ gives. 'Left' if one is missing or does not decode.
oldOf :: Name -> HashMap Name ByteString -> Either String Old
oldOf rootName fields = do
  root <- field rootName >>= decodeRoot
  ext <- chainPages root.external
  chg <- chainPages root.change
  return Old {root, external = ext, change = chg, names = HashSet.fromList (rootName : HashMap.keys fields)}
  where
    field n = maybe (Left "a node that is missing") Right (HashMap.lookup n fields)
    chainPages t = maybe (Right []) (under (levelsOf t.cut)) t.top
    under 0 c = Right [c]
    under l c = field c.name >>= decodeNode >>= fmap concat . mapM (under (l - 1 :: Int))

-- | What a store offers to the cache: a tree, the fields that the cache
-- may not have, and from which index the address lists are given.
data Offer (n :: Net) = Offer
  { tree :: !(Tree n),
    send :: ![(Name, ByteString)],
    fromExternal :: !Word32,
    fromChange :: !Word32
  }

-- | A tree offered whole.
offerAll :: Tree n -> Offer n
offerAll t = Offer {tree = t, send = HashMap.toList t.fields, fromExternal = 0, fromChange = 0}

-- | The tree of a key at a block, from its tree at an earlier block of
-- the same chain, as an t'Old': the tree that 'build' makes from the scan at
-- the later block, reading only the addresses that the blocks between
-- touched and those past an old cut.
--
-- An address that no block between touched has what the old tree says.
-- On a chain a used address stays used, so a cut only grows: every
-- address between the last used one and the old cut was unused, and
-- stays so unless touched. The scan goes on from the last used address by
-- its rule ('Haskoin.Store.Common.scanXPubBals'): an address within a gap
-- of it that is used now moves it, and the cut is a gap past it, or the
-- initial gap for the external chain if that is more. A key unused at
-- the old block (no used address within the initial gap) had no change
-- chain; once used, its change chain is read from index 0.
--
-- Built ranges stay built: the entries of the blocks between, at the
-- touched addresses below the old cuts and at those past them, go in the
-- newest range or new ones, and the newest group is fetched and written
-- again. An address past an old cut with an entry of an earlier block
-- (a payment past the gap that a later one brings in) makes them not
-- built: the old ranges do not count it, nor know which of its
-- transactions they counted at other addresses.
advance ::
  (KnownNetwork n, Monad m) =>
  -- | initial gap and gap
  Word32 ->
  Word32 ->
  -- | whether the blocks after the old one touched an address
  (Address n -> Bool) ->
  -- | balances in the chain at the later block
  ([Address n] -> m [Balance n]) ->
  -- | heads in the chain at the later block
  ([Address n] -> m [[Entry]]) ->
  -- | pages and groups of the old version by name, or 'Nothing' if it is
  -- gone
  ([Name] -> m (Maybe [ByteString])) ->
  Upkeep n m ->
  -- | the addresses of each chain from index 0, at least to the new cut
  [Address n] ->
  [Address n] ->
  Old ->
  m (Either String (Offer n))
advance igap gap touched balances heads fetch upkeep extAs chgAs old = do
  (extLast, extRead) <- lastUsed True extAs old.root.external
  let extCut = maybe igap (\l -> max igap (l + 1 + gap)) extLast
  (chgCut, chgRead) <- case extLast of
    Nothing -> return (0, (HashMap.empty, HashMap.empty))
    Just _ -> do
      (l, got) <- lastUsed False chgAs old.root.change
      return (maybe gap (\i -> i + 1 + gap) l, got)
  e <- chainAt extAs old.root.external old.external extCut extRead
  c <- chainAt chgAs old.root.change old.change chgCut chgRead
  rs <- keepRanges extCut chgCut
  return $ do
    (te, pe) <- e
    (tc, pc) <- c
    (ranges, pr) <- rs
    let ext = take (fromIntegral extCut) extAs
        chg = take (fromIntegral chgCut) chgAs
    width <-
      if old.root.width /= 0
        then Right old.root.width
        else maybe (Left "addresses of two widths") Right (addressWidth (ext <> chg))
    let root = Root {width, external = te, change = tc, ranges}
        rootBytes = encodeRoot root
        rootName = nameOf rootBytes
        fields = HashMap.fromList ((rootName, rootBytes) : pe <> pc <> pr)
    return
      Offer
        { tree = Tree {root, rootName, fields, external = ext, change = chg},
          send = [(n, b) | (n, b) <- HashMap.toList fields, not (HashSet.member n old.names)],
          fromExternal = old.root.external.cut,
          fromChange = old.root.change.cut
        }
  where
    g = fromIntegral gap :: Int
    -- the ranges at the later block, and the fields of the groups changed
    keepRanges extCut chgCut = case old.root.ranges of
      NotBuilt -> return (Right (NotBuilt, []))
      Built gs -> do
        let placed ch as t nc =
              let oc = fromIntegral t.cut
               in ( [((ch, i), a) | (i, a) <- zip [0 ..] (take oc as), touched a],
                    [((ch, i), a) | (i, a) <- zip [oc ..] (take (fromIntegral nc - oc) (drop oc as))]
                  )
            (be, pe) = placed 0 extAs old.root.external extCut
            (bc, pc) = placed 1 chgAs old.root.change chgCut
            below = be <> bc
            past = pe <> pc
        newer <- if null below then return [] else upkeep.entriesFrom upkeep.from (map snd below)
        whole <- if null past then return [] else upkeep.entriesFrom 0 (map snd past)
        let fresh = rangesOf upkeep.bits (zip (map fst below) newer <> zip (map fst past) whole)
            built rs rest = let ns = groupsOf rs in (Built (map fst ns <> rest), [(n.name, b) | (n, b) <- ns])
        if any (\x -> x.number < upkeep.from) (concat whole)
          then return (Right (NotBuilt, []))
          else case (fresh, gs) of
            ([], _) -> return (Right (Built gs, []))
            (_, []) -> return (Right (built fresh []))
            (_, newest : rest) ->
              fetch [newest.name] >>= \case
                Just [bytes] -> return (fmap (\olds -> built (mergeRanges fresh olds) rest) (decodeGroup bytes))
                _ -> return (Left "a group of ranges that is gone")
    -- The last used index of a chain at the later block, with the
    -- balances read past the old cut and those of the touched addresses
    -- below it, by index. Untouched addresses below the old cut keep
    -- their use, and those after the old last used one were unused.
    lastUsed isExt as t = do
      let oc = fromIntegral t.cut :: Int
          below = [(i, a) | (i, a) <- zip [0 ..] (take oc as), touched a]
      bs <- if null below then return [] else balances (map snd below)
      let usedNow = [i | ((i, _), b) <- zip below bs, not (nullBalance b)]
          -- the external chain counts every use within the initial gap
          window = [i | isExt, i <- usedNow, i < fromIntegral igap]
          start = maximum (fmap fromIntegral (chainSummary t).lastUsed : map Just window)
          scan l got = do
            let hi = l + g
                near = [i | i <- usedNow, i > l, i <= hi]
                need = [(i, a) | (i, a) <- zip [oc .. hi] (drop oc as), not (HashMap.member i got)]
            more <- if null need then return [] else balances (map snd need)
            let got' = HashMap.union got (HashMap.fromList (zip (map fst need) more))
                far = [i | (i, b) <- HashMap.toList got', i > l, i <= hi, not (nullBalance b)]
            case near <> far of
              [] -> return (l, got')
              is -> scan (maximum is) got'
      (l, got) <- case start of
        Nothing
          | isExt -> return (-1, HashMap.empty)
          | otherwise -> scan (-1) HashMap.empty
        Just l -> scan l HashMap.empty
      let used = if l < 0 then Nothing else Just (fromIntegral l)
      return (used, (got, HashMap.fromList (zip (map fst below) bs)))
    -- the pages and top of a chain at its new cut, with the fields of
    -- the pages rebuilt and of all nodes
    chainAt as t pages nc (got, fresh) = do
      let oc = fromIntegral t.cut :: Int
          n = fromIntegral nc :: Int
          pageCount = (n + pageSize - 1) `div` pageSize
          -- the pages that change: those of touched addresses, and when
          -- the cut moves, the last one if it stopped short, and the new
          dirty =
            HashSet.fromList $
              [i `div` pageSize | i <- HashMap.keys fresh]
                <> (if n /= oc then [oc `div` pageSize .. pageCount - 1] else [])
          oldPages = [(k, c) | (k, c) <- zip [0 ..] pages, HashSet.member k dirty]
      fetched <- if null oldPages then return (Just []) else fetch [c.name | (_, c) <- oldPages]
      let decoded = case fetched of
            Nothing -> Left "a page that is gone"
            Just bytes -> sequence [(k,) <$> decodePage (slice k) b | ((k, _), b) <- zip oldPages bytes]
          slice k = take pageSize (drop (k * pageSize) (take oc as))
      case decoded of
        Left err -> return (Left err)
        Right olds -> do
          -- past the old cut: what the scan read, and the rest, unused
          -- addresses between the last read and the new cut, read now
          let unread = [(i, a) | (i, a) <- zip [oc .. n - 1] (drop oc as), not (HashMap.member i got)]
          more <- if null unread then return [] else balances (map snd unread)
          let readPast = HashMap.union got (HashMap.fromList (zip (map fst unread) more))
              past = HashMap.filterWithKey (\i _ -> i < n) readPast
              changed = HashMap.union fresh past
          slots <- slotsOf heads (HashMap.elems changed)
          let byAddr = HashMap.fromList [(s.balance.address, s) | s <- slots]
              oldSlots = HashMap.fromList olds
              slotAt i a
                | HashMap.member i changed = HashMap.lookup a byAddr
                | otherwise = HashMap.lookup (i `div` pageSize) oldSlots >>= listToMaybe . drop (i `mod` pageSize)
              rebuilt k =
                let first = k * pageSize
                 in mapM (uncurry slotAt) (zip [first .. min n (first + pageSize) - 1] (drop first as))
              child (k, mc) = case mc of
                Just c | not (HashSet.member k dirty) -> Right (c, Nothing)
                _ -> case rebuilt k of
                  Just ss -> Right (fmap Just (pageChild (fromIntegral (k * pageSize)) ss))
                  Nothing -> Left "a slot that no page has"
          return $ do
            cs <- mapM child (zip [0 .. pageCount - 1] (map Just pages <> repeat Nothing))
            let (top, nodes) = chainOf nc (map fst cs)
            return (top, [(c.name, b) | (c, Just b) <- cs] <> nodes)

-- | A page found by a descent, with its chain, first index and slots.
data PageAt (n :: Net) = PageAt {chain :: !Word32, first :: !Word32, slots :: ![Slot n]}
  deriving (Eq, Show)

-- | Which pages a read of a tree takes.
data Want
  = -- | the newest pages for so many addresses, from a start if there is
    -- one: every page with a number above the start, and then so many
    -- addresses whose newest number is at or below it
    Newest !Int !(Maybe Word64)
  | -- | the pages that a read of 'Newest' from the same start left out,
    -- whose bound is the last number: as 'Newest', for so many more
    -- addresses, without the pages with a number above the bound, which
    -- that read gave
    Below !Int !(Maybe Word64) !Word64
  | -- | every page below a child whose sum of coins is not zero
    Funded
  | -- | every page
    EveryPage
  deriving (Eq, Show)

-- | The pages of a tree that a t'Want' asks for, as the script @wallet@
-- finds them. The newest: down from the tops by the newest number, the
-- greatest first (on a tie, external before change, a lower index first),
-- until the pages taken hold @p@ addresses whose newest number is above
-- that of everything left out, or nothing with a transaction is left out;
-- from a start, every page with a number above it is taken first, and
-- only the addresses at or below it count. 'Below' passes over the pages
-- above its bound unread. With the bound: the newest number left out,
-- 'Nothing' for none. The others: external chain first, by index, without
-- a bound. 'Left' if a field is missing or does not decode.
--
-- The frontier and the numbers of the pages taken are ordered sets, so
-- that a descent costs in proportion to what it reads.
descend ::
  (Monad m) =>
  -- | a field by name
  (Name -> m (Maybe ByteString)) ->
  -- | the addresses of a chain from an index, so many
  (Word32 -> Word32 -> Int -> [Address n]) ->
  Want ->
  Root ->
  m (Either String ([PageAt n], Maybe Word64))
descend field addrs want root = case want of
  Newest p start -> newest p start maxBound
  Below p start b -> newest p start (b + 1)
  Funded -> every True
  EveryPage -> every False
  where
    -- the numbers below are the newest plus one, as the script has them;
    -- the frontier is ordered as the descent takes it
    newest p start below =
      go p (maybe maxBound (+ 1) start) below (Set.fromList (tops root)) [] Map.empty 0
    tops r =
      [ (Down n, c, 0 :: Word32, levelsOf t.cut, ch.name)
      | (c, t) <- [(0, r.external), (1, r.change)],
        Just ch <- [t.top],
        Just n <- [plusOne ch.summary.newest]
      ]
    plusOne = fmap (+ 1)
    page c first bytes = PageAt c first <$> decodePage (addrs c first (pageCount bytes)) bytes
    go p top below frontier taken pending counted =
      let next = Set.lookupMin frontier
          bound = fmap (\(Down n, _, _, _, _) -> n) next
          -- the numbers of the pages taken that are above the bound now
          (still, now) = maybe (Map.empty, pending) (\b -> Map.spanAntitone (<= b) pending) bound
          counted' = counted + sum [k | (n, k) <- Map.toList now, n <= top]
       in case next of
            Nothing -> return (Right (reverse taken, Nothing))
            Just f@(Down n, c, first, level, name)
              | counted' >= p && n <= top -> return (Right (reverse taken, fmap (subtract 1) bound))
              | level == 0 && n > below -> go p top below (Set.delete f frontier) taken still counted'
              | otherwise -> do
                  let rest = Set.delete f frontier
                  field name >>= \case
                    Nothing -> return (Left "a field that is missing")
                    Just bytes
                      | level == 0 -> case page c first bytes of
                          Left e -> return (Left e)
                          Right pg ->
                            let heads = [e.number + 1 | s <- pg.slots, e <- take 1 s.entries]
                                news = Map.fromListWith (+) [(h, 1 :: Int) | h <- heads]
                             in go p top below rest (pg : taken) (Map.unionWith (+) still news) counted'
                      | otherwise -> case decodeNode bytes of
                          Left e -> return (Left e)
                          Right cs ->
                            let span64 = 64 ^ level :: Word32
                                kids =
                                  [ (Down m, c, first + j * span64, level - 1, ch.name)
                                  | (j, ch) <- zip [0 ..] cs,
                                    Just m <- [plusOne ch.summary.newest]
                                  ]
                             in go p top below (foldr Set.insert rest kids) taken still counted'
    every funded =
      fmap (fmap (,Nothing) . fmap concat . sequence) . mapM (down funded) $
        [ (c, 0, levelsOf t.cut, ch)
        | (c, t) <- [(0, root.external), (1, root.change)],
          Just ch <- [t.top]
        ]
    down funded (c, first, level, ch)
      | funded && ch.summary.utxo == 0 = return (Right [])
      | otherwise =
          field ch.name >>= \case
            Nothing -> return (Left "a field that is missing")
            Just bytes
              | level == 0 -> return ((: []) <$> page c first bytes)
              | otherwise -> case decodeNode bytes of
                  Left e -> return (Left e)
                  Right cs -> do
                    let span64 = 64 ^ level :: Word32
                    got <- mapM (down funded) [(c, first + j * span64, level - 1, k) | (j, k) <- zip [0 ..] cs]
                    return (concat <$> sequence got)
    pageCount bytes = if B.length bytes > 1 then fromIntegral (B.index bytes 1) else 0

-------------------------------------------------------------------------------
-- Address lists
-------------------------------------------------------------------------------

-- | The bytes of an address list: each address as it is serialized.
addressList :: (KnownNetwork n) => [Address n] -> ByteString
addressList = B.concat . map encode

-- | The addresses of a list of a width, or why it is none.
decodeAddresses :: (KnownNetwork n) => Word8 -> ByteString -> Either String [Address n]
decodeAddresses w bytes
  | w == 0 = if B.null bytes then Right [] else Left "addresses of width 0"
  | otherwise = mapM decodeSmall (cut bytes)
  where
    cut b
      | B.null b = []
      | otherwise = let (a, r) = B.splitAt (fromIntegral w) b in a : cut r

-------------------------------------------------------------------------------
-- Redis
-------------------------------------------------------------------------------

-- | The id of a key in the cache: 16 bytes of the hash of the key, the
-- kind of its addresses and the gaps of the scan, in hexadecimal. The hash
-- of its trees is named by it ('treeKey').
layerId :: Word32 -> Word32 -> XPubSpec -> ByteString
layerId initGap gap x =
  encodeUtf8 . encodeHex . B.take 16 . encode . sha256 $
    encode x <> runPut (putBE initGap >> putBE gap)

-- | Of how many blocks the cache keeps the versions of the tree of a key:
-- the two highest, so that the version of a new block does not take away
-- the one that requests answering from the block before it still read.
layersKept :: Int
layersKept = 2

-- | A block whose version of the tree of a key the cache has, with its
-- height.
data Written = Written
  { height :: !Word32,
    -- | the hash of the block, as its 32 bytes
    block :: !ByteString
  }
  deriving (Eq, Show)

-- | How long the hash of the trees of a key lives after the last put of
-- one of its versions, in seconds: 30 days. A key that is asked about at
-- each block is put at each block and does not run out. The expiry marks
-- the hash as one that Valkey may evict; it does not choose which.
layerExpiry :: Int
layerExpiry = 30 * 24 * 3600

-- | The format of the hashes of trees: in their key, so that a release
-- that writes other bytes never shares a hash with this one.
treeFormat :: ByteString
treeFormat = "3"

-- | The prefix of the hashes of trees under the prefix of a fleet.
treeBase :: ByteString -> ByteString
treeBase prefix = prefix <> "xt" <> treeFormat <> ":"

-- | The hash of the trees of a key: its id is 'layerId'.
treeKey :: ByteString -> ByteString -> ByteString
treeKey prefix i = treeBase prefix <> i

treeScript :: Script
treeScript = script $(makeRelativeToProject "src/Haskoin/Store/XPub/lua/tree.lua" >>= embedFile)
{-# NOINLINE treeScript #-}

-- | What read one gives of a key at the block of a request, from the
-- cache or from a tree made in memory.
data KeyRead (n :: Net) = KeyRead
  { root :: !Root,
    -- | the pages asked for ('descend')
    pages :: ![PageAt n],
    -- | the newest number of what the pages leave out, 'Nothing' if they
    -- leave out nothing with a transaction
    bound :: !(Maybe Word64),
    -- | the addresses below a cut that the pool's set of addresses has:
    -- chain, index and address
    pooled :: ![(Word32, Word32, Address n)],
    -- | the loose addresses of the request that are the key's, below a
    -- cut: the address, chain and index
    loose :: ![(Address n, Word32, Word32)]
  }
  deriving (Eq, Show)

-- | What the cache has of a key at a block: the blocks whose trees it
-- keeps, and the read of the tree at the block, if it has it.
data Found (n :: Net) = Found {written :: ![Written], keyRead :: !(Maybe (KeyRead n))}
  deriving (Eq, Show)

redisError :: (Show e) => String -> Either e a -> IO a
redisError what = either (\e -> fail ("Redis, " <> what <> ": " <> show e)) return

bulks :: Reply -> Maybe [ByteString]
bulks (MultiBulk (Just rs)) = mapM one rs
  where
    one (Bulk (Just b)) = Just b
    one (Integer n) = Just (C.pack (show n))
    one _ = Nothing
bulks _ = Nothing

num :: (Show a) => a -> ByteString
num = C.pack . show

readNum :: (Read a) => ByteString -> Either String a
readNum b = case reads (C.unpack b) of
  [(n, "")] -> Right n
  _ -> Left ("not a number: " <> show b)

-- | The blocks of a list @o@, by height, lowest first.
writtenOf :: ByteString -> [Written]
writtenOf bytes
  | B.length bytes < 36 = []
  | otherwise =
      let (one, rest) = B.splitAt 36 bytes
          (h, block) = B.splitAt 4 one
       in Written {height = B.foldl' (\n b -> n * 256 + fromIntegral b) 0 h, block} : writtenOf rest

-- | Read one: for each key, by its id, what the cache has at a block
-- as a t'Found', with the pages that a t'Want' asks for, and if @touch@, the
-- test of the pool and the loose addresses of the request. One call.
treeWallet ::
  (KnownNetwork n) =>
  Connection ->
  -- | the prefix of the fleet
  ByteString ->
  -- | the block, 32 bytes
  ByteString ->
  Want ->
  Bool ->
  [ByteString] ->
  [Address n] ->
  IO [Either String (Found n)]
treeWallet _ _ _ _ _ [] _ = return []
treeWallet conn prefix block want touch ids loose = do
  reply <-
    R.runRedis conn (evalScript treeScript [] args) >>= redisError "wallet"
  case reply of
    MultiBulk (Just ks) | length ks == length ids -> do
      let found = map key ks
          pages = sum [length k.pages | Right Found {keyRead = Just k} <- found]
      atomicModifyIORef' pagesCounter (\n -> (n + fromIntegral pages, ()))
      return found
    other -> fail ("Redis, wallet: an answer of another shape: " <> show other)
  where
    args =
      ["wallet", treeBase prefix, prefix <> "pool:addrs", block]
        <> ( case want of
               Newest p start -> ["n", num p, maybe "" num start, ""]
               Below p start b -> ["n", num p, maybe "" num start, num b]
               Funded -> ["c", "0", "", ""]
               EveryPage -> ["a", "0", "", ""]
           )
        <> [if touch then "1" else "0", "4000"]
        <> [num (length ids)]
        <> ids
        <> map encode loose
    looseAt = HashMap.fromList (zip [0 :: Int ..] loose)
    key (MultiBulk (Just [Bulk (Just "miss"), Bulk o])) =
      Right Found {written = maybe [] writtenOf o, keyRead = Nothing}
    key (MultiBulk (Just [Bulk (Just "hit"), Bulk o, Bulk (Just r), Bulk (Just b), ps, pl, lo])) = do
      root <- decodeRoot r
      bound <- runGetSmall (getBE @Word64) b
      pages <- maybe (Left "pages") Right (bulks ps) >>= pagesOf root.width
      pooled <-
        maybe (Left "pooled") Right (bulks pl)
          >>= triples (\c i a -> (,,) <$> readNum c <*> readNum i <*> decodeSmall a)
      mine <-
        maybe (Left "loose") Right (bulks lo)
          >>= triples
            ( \at c i -> do
                k <- readNum at
                a <- maybe (Left "a loose address out of range") Right (HashMap.lookup k looseAt)
                (a,,) <$> readNum c <*> readNum i
            )
      return
        Found
          { written = maybe [] writtenOf o,
            keyRead =
              Just
                KeyRead
                  { root,
                    pages,
                    bound = if bound == 0 then Nothing else Just (bound - 1),
                    pooled,
                    loose = mine
                  }
          }
    key other = Left ("an answer of another shape: " <> show other)
    triples f (a : b : c : rest) = (:) <$> f a b c <*> triples f rest
    triples _ [] = Right []
    triples _ _ = Left "a list that is not of triples"
    pagesOf w (c : i : bytes : as : rest) = do
      chain <- readNum c
      first <- readNum i
      addrs <- decodeAddresses w as
      slots <- decodePage addrs bytes
      (PageAt {chain, first, slots} :) <$> pagesOf w rest
    pagesOf _ [] = Right []
    pagesOf _ _ = Left "a list of pages that is not one"

-- | How many pages of trees the reads of wallets ('treeWallet') have
-- fetched from Redis in this process since it started: what a benchmark
-- reads before and after a request to count the pages that the request
-- read. The reads of an advance, and the groups of ranges, are not pages
-- of a wallet and are not counted.
pagesRead :: IO Word64
pagesRead = readIORef pagesCounter

-- | The count of 'pagesRead'.
pagesCounter :: IORef Word64
pagesCounter = unsafePerformIO (newIORef 0)
{-# NOINLINE pagesCounter #-}

-- | The root and every node of the tree of a key at a block, by name, the
-- root among them; 'Nothing' if the cache has none at the block.
treeNodes :: Connection -> ByteString -> ByteString -> ByteString -> IO (Maybe (Name, HashMap Name ByteString))
treeNodes conn prefix i block = do
  reply <- R.runRedis conn (evalScript treeScript [] ["nodes", treeKey prefix i, block]) >>= redisError "nodes"
  case bulks reply of
    Just ("ok" : name : rest) -> return (Just (Name name, HashMap.fromList (pairs ((name : rest)))))
    Just ["gone"] -> return Nothing
    _ -> fail ("Redis, nodes: an answer of another shape: " <> show reply)
  where
    pairs (a : b : r) = (Name a, b) : pairs r
    pairs _ = []

-- | Pages of the tree of a key by name, as long as the cache has the tree
-- at the block; 'Nothing' if not.
treePages :: Connection -> ByteString -> ByteString -> ByteString -> [Name] -> IO (Maybe [ByteString])
treePages conn prefix i block ns = do
  reply <-
    R.runRedis conn (evalScript treeScript [] (["pages", treeKey prefix i, block] <> [n | Name n <- ns]))
      >>= redisError "pages"
  case bulks reply of
    Just ("ok" : rest) | length rest == length ns -> return (Just rest)
    Just ["gone"] -> return Nothing
    _ -> fail ("Redis, pages: an answer of another shape: " <> show reply)

-- | Put the ranges of the tree of a key at a block: its root with them in
-- place of its root without (named), and the groups. 'True' if the cache
-- had that root at the block and has the new one now; 'False' and nothing
-- written if it had another, or none.
treeRanges :: Connection -> ByteString -> ByteString -> ByteString -> Name -> Root -> [(Name, ByteString)] -> IO Bool
treeRanges conn prefix i block (Name old) root groups = do
  let bytes = encodeRoot root
      Name new = nameOf bytes
  reply <-
    R.runRedis conn (evalScript treeScript [] (["ranges", treeKey prefix i, block, old, new, bytes] <> args))
      >>= redisError "ranges"
  case bulks reply of
    Just ["1"] -> return True
    Just ["0"] -> return False
    _ -> fail ("Redis, ranges: an answer of another shape: " <> show reply)
  where
    args = concat [[n, b] | (Name n, b) <- groups]

-- | What a put did.
data Stored
  = -- | the cache has the tree at the block now, or the block is below
    -- those that it keeps
    Stored
  | -- | it lacks a page, node or address that the tree needs, and wrote
    -- nothing: the blocks that it keeps
    Missing ![Written]
  | -- | Redis refused it (no memory)
    Refused !String
  deriving (Eq, Show)

-- | Offer the tree of a key at a block of a height to the cache. The hash
-- keeps the versions of the two highest blocks and is set to expire in
-- the seconds given.
treePut ::
  (KnownNetwork n) =>
  Connection ->
  ByteString ->
  ByteString ->
  Int ->
  Int ->
  Word32 ->
  ByteString ->
  Offer n ->
  IO Stored
treePut conn prefix i keep ttl height block o = do
  reply <- R.runRedis conn (evalScript treeScript [] args)
  return $ case reply of
    Right r -> case bulks r of
      Just ["1"] -> Stored
      Just ["0", order] -> Missing (writtenOf order)
      _ -> Refused ("an answer of another shape: " <> show r)
    Left e -> Refused (show e)
  where
    Name rn = o.tree.rootName
    from n as = addressList (drop (fromIntegral n) as)
    args =
      [ "put",
        treeKey prefix i,
        num keep,
        num ttl,
        runPut (putBE @Word32 height >> putByteString block),
        rn,
        num o.fromExternal,
        from o.fromExternal o.tree.external,
        num o.fromChange,
        from o.fromChange o.tree.change
      ]
        <> concat [[n, b] | (Name n, b) <- o.send]

-- | The address lists of a key in the cache, external and change: each as
-- long as the cache has it, maybe empty.
treeAddresses :: Connection -> ByteString -> ByteString -> IO (ByteString, ByteString)
treeAddresses conn prefix i =
  R.runRedis conn (R.hmget (treeKey prefix i) ("a0" :| ["a1"])) >>= redisError "addresses" >>= \case
    [a, b] -> return (fromMaybe B.empty a, fromMaybe B.empty b)
    other -> fail ("Redis answered a read of two fields with " <> show (length other))

-- | Of some addresses, those that the pool's set of addresses has, many
-- at a time: the test of read one, for a tree made in memory.
poolMembers :: (KnownNetwork n) => Connection -> ByteString -> [Address n] -> IO (HashSet.HashSet (Address n))
poolMembers conn prefix as = fmap (HashSet.fromList . concat) . forM (chunks4000 as) $ \cs -> do
  reply <- R.runRedis conn (R.sendRequest ("SMISMEMBER" : (prefix <> "pool:addrs") : map encode cs))
  ns <- redisError "SMISMEMBER" reply :: IO [Integer]
  return [a | (a, 1) <- zip cs ns]
  where
    chunks4000 [] = []
    chunks4000 xs = let (a, b) = splitAt 4000 xs in a : chunks4000 b

-------------------------------------------------------------------------------
-- In memory
-------------------------------------------------------------------------------

-- | The address lists of the keys that a store served last, by id, as
-- their bytes: a list follows from the key alone, so it is never wrong.
-- Bounded in bytes: the oldest put go first.
data AddrLists = AddrLists
  { most :: !Int,
    held :: !(MVar (HashMap ByteString (ByteString, ByteString), Seq ByteString, Int))
  }

-- | Lists of at most so many bytes in all.
newAddrLists :: Int -> IO AddrLists
newAddrLists most = AddrLists most <$> newMVar (HashMap.empty, Seq.empty, 0)

-- | The lists of a key, if held.
addrListGet :: AddrLists -> ByteString -> IO (Maybe (ByteString, ByteString))
addrListGet l i = (\(m, _, _) -> HashMap.lookup i m) <$> readMVar l.held

-- | Hold the lists of a key, if longer than those held.
addrListPut :: AddrLists -> ByteString -> (ByteString, ByteString) -> IO ()
addrListPut l i (e, c) = modifyMVar_ l.held $ \(m, order, size) ->
  case HashMap.lookup i m of
    Just (e0, c0)
      | B.length e0 >= B.length e && B.length c0 >= B.length c -> return (m, order, size)
      | otherwise ->
          let grow = B.length e + B.length c - B.length e0 - B.length c0
           in return (trim (HashMap.insert i (e, c) m, order, size + grow))
    Nothing -> return (trim (HashMap.insert i (e, c) m, order |> i, size + B.length e + B.length c))
  where
    trim (m, order, size)
      | size > l.most,
        old :< rest <- viewl order =
          let gone = maybe 0 (\(a, b) -> B.length a + B.length b) (HashMap.lookup old m)
           in trim (HashMap.delete old m, rest, size - gone)
      | otherwise = (m, order, size)
