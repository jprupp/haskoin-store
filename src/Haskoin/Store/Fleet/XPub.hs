{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Fleet.XPub
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The cache of extended public keys of a fleet of stores: what a store that
-- answers as a member of a fleet ("Haskoin.Store.Fleet.Member") keeps in
-- the Redis that the fleet shares, so that a request about a wallet is one
-- or two reads of Redis instead of a read of the database for each of its
-- addresses. It is built on the shared pool, and described in
-- @docs\/one-fleet.md@ and @docs\/xpub-indexing.md@.
--
-- = What an entry is
--
-- An entry belongs to one extended public key and has, for the addresses
-- that a scan of the key reads ('Haskoin.Store.Common.scanXPubBals'):
--
-- * __the chain's layer__: the balance of each address in the chain, the
--   transactions of all of them, and their unspent outputs, as they are at
--   one block, which is the same for every entry and is written next to
--   them;
--
-- * __its addresses again, as a set__, so that a read finds the addresses
--   of the entry that the pool touches with one intersection with the set
--   of the addresses of the pool (@SINTER@).
--
-- The entry holds nothing of the pool. Each read makes the pool's part,
-- in the same script, from the postings of those addresses at the version
-- of the pool that the request took ("Haskoin.Store.Fleet.Pool.Layout"):
-- what the pool does there is put before the lists of the chain, and its
-- sums on the balances. Until 3.0.0 the pool wrote its part into every
-- entry that had one of its addresses, in the step in which it changed,
-- which cost every put and every move writes for each cached wallet that
-- it touched, and a request read the pool of the moment of each read.
--
-- = Why it cannot give another answer than the database
--
-- A store of a fleet answers from the chain as it was at the fleet tip
-- with the pool on top ("Haskoin.Store.Database.Query.Pooled"). An entry is
-- that same answer worked out beforehand, and it is used only while that
-- holds:
--
-- * __The chain's layer follows from the chain__ at a block and the
--   addresses. Any store computes the same, so it does not matter which one
--   writes, and there is nothing for stores to disagree on.
--
-- * __A read answers only where the cache is__, which is a move of the
--   fleet tip and the block that it went to, and only while the tip is
--   there. A block alone would not do: the tip can leave a block and come
--   back to it, as when a block is reverted and mined again.
--
-- * __The tip and the cache move in one commit.__ The store that moves the
--   tip first writes what the blocks in between did at the addresses that
--   entries have ('tipMoves'), in pieces that mark the entries they touch
--   ('cachePieces'); readers wait for a marked entry. Then one step moves
--   the fleet tip and the cache together and publishes the pool, gives
--   each marked entry a new version and clears the marks
--   ('Haskoin.Store.Fleet.Redis.fleetCommitTelling').
--   No request finds the tip without its cache, or an entry half moved.
--
-- * __A reorganisation empties the cache__, with the pool: a move over a
--   way that abandons blocks starts both again, and entries are built
--   again on demand. A move over new blocks alone writes them into the
--   entries ('tipMoves').
--
-- * __The addresses of a key depend on which are used__, and the pool
--   counts. So every read of an entry runs the scan again over what the
--   entry has, with the pool at the version of the request, in the script
--   that reads it (@xpub.lua@). An entry also has its lookahead, the next
--   gap's worth of addresses, indexed at build time ('lookahead'), so that
--   a payment to one of them is read at once, through the pool, and the
--   entry still answers. A read misses only when the scan needs an
--   address that the entry lacks; when the lookahead runs low, the indexer
--   is asked to extend it, and reads go on meanwhile. The other reads say
--   how many addresses the entry has, and miss if it has another number.
--
-- = What it costs
--
-- An entry is built from the database by the store that missed, in the
-- background, a few addresses at a time ('cacheBuild'); when a key gains
-- addresses only those are read. Each move of the tip costs one question
-- to Redis about the addresses that its blocks touch, and a write for those
-- that entries have.
--
-- = Which entries stay
--
-- Every key that a request asks about is cached, and the cache evicts by
-- GreedyDual ('Haskoin.Store.XPub.greedyLua'): each
-- entry has what it cost to build ('Haskoin.Store.XPub.indexCost'), a use
-- gives it the level of the cache plus that cost, and the entry of the
-- lowest priority goes first, the level rising to it ('cacheEvict'). A
-- wallet of 40,000 addresses outlives an empty one used as recently, and
-- either goes once nobody asks for it.
module Haskoin.Store.Fleet.XPub
  ( -- * Reading
    Cached (..),
    Entry (..),
    cachedEntry,
    Outline (..),
    cachedOutline,
    cachedTxs,
    cachedTxsWith,
    cachedUnspents,
    cachedUnspentsWith,
    cachedCount,

    -- * Writing
    Built (..),
    cacheBuild,
    lookahead,
    cacheDrop,
    cacheHave,
    cacheEvict,
    cacheSized,
    cacheSize,

    -- * Moving the tip
    Begun (..),
    cacheBegin,
    cacheBeat,
    AddressMove (..),
    tipMoves,
    cachePieces,
    cacheAbort,

    -- * Encoding
    xpubId,
    score,
    position,
  )
where

import Control.Monad (forM, when)
import Data.Bits (shift, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Default (def)
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Serialize (decode, encode, runPut)
import Data.Serialize.Put (putWord32be, putWord8)
import Data.Set qualified as Set
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32, Word64)
import Database.Redis (Connection, Redis, Reply)
import Database.Redis qualified as R
import Haskoin
  ( Address (..),
    Network,
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    encodeHex,
    nullOutPoint,
    scriptToAddressBS,
    sha256,
    txHash,
  )
import Haskoin.Store.Common (Limits (..), StoreRead (..), nub')
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef (..),
    Prev (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    XPubUnspent (..),
    nullBalance,
    zeroBalance,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (From (..), PoolReads (..), applySummary, emptyPool, pooledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs)
import Haskoin.Store.Fleet.Atomic (Atomic)
import Haskoin.Store.Fleet.Atomic.Redis (insist, transact)
import Haskoin.Store.Fleet.Pool.Layout (poolLua)
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Fleet.Pool.Types (PoolEntry (..))
import Haskoin.Store.Fleet.Redis
  ( Cleared,
    FleetKeys (..),
    Pin,
    Script,
    announceCleared,
    awaitCleared,
    clearedCount,
    evalScript,
    markedWait,
    micros,
    pinned,
    script,
  )
import Haskoin.Store.Fleet.XPub.Decide qualified as X
import Haskoin.Store.XPub (greedyLua, indexCost)
import System.Random (randomIO)

-------------------------------------------------------------------------------
-- Encoding
-------------------------------------------------------------------------------

-- | What an extended public key is called in Redis: the start of a hash of
-- the key and of the kind of its addresses.
xpubId :: XPubSpec -> ByteString
xpubId = encodeUtf8 . encodeHex . B.take 16 . encode . sha256 . encode

-- | The score of a position in the sorted sets of an entry, such that
-- sorting by score puts the newest first, as the API lists transactions:
-- those of the pool have the negative of the time at which they entered
-- it, and those of the chain a positive number that goes down with height
-- and position in the block. Between equal scores Redis orders members by
-- their bytes, which for hashes and outputs is the order of the database
-- ('Haskoin.Store.Common.txRefKey', 'Haskoin.Store.Common.unspentKey').
--
-- It is a whole number: height and
-- position fit in the 53 bits that Redis keeps exactly.
score :: BlockRef -> Int64
score BlockRef {height = h, position = p} = 0x001fffffffffffff - (h' .|. p')
  where
    h' = (fromIntegral h .&. 0x07ffffff) `shift` 26
    p' = fromIntegral p .&. 0x03ffffff
score MemRef {timestamp = t} = negate (fromIntegral (t .&. 0x001fffffffffffff))

-- | The position that has a score: the inverse of 'score'.
position :: Int64 -> BlockRef
position s
  | s < 0 = MemRef {timestamp = fromIntegral (negate s)}
  | otherwise = BlockRef {height = fromIntegral (m `shift` (-26)), position = fromIntegral (m .&. 0x03ffffff)}
  where
    m = 0x001fffffffffffff - s

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | What a read of the cache gave.
data Cached a
  = -- | the answer, which is the one that the database gives at the fleet
    -- tip with the pool on top
    Hit !a
  | -- | the cache cannot answer: ask the indexer
    Miss
  | -- | the fleet tip is another block than the one that the request
    -- answers from: answer again from the new tip
    Moved
  | -- | a miss of a key whose last build was refused for an entry of so
    -- many bytes, more than the cache of the store that built it may take
    -- ('Haskoin.Store.Fleet.XPub.Decide.refuse'): a store whose own bound
    -- is below it refuses the request, and one whose bound is above asks
    -- the indexer. Only 'cachedEntry' and 'cachedOutline' say it
    MissTooLarge !Integer
  deriving (Eq, Show, Functor)

-- | The balances of a cached key, and what the other reads need of them.
data Entry = Entry
  { -- | the balances, as 'Haskoin.Store.Common.StoreRead' gives them
    balances :: ![XPubBal],
    outline :: !Outline
  }
  deriving (Eq, Show)

-- | What the reads of the lists of a cached key need of its entry, without
-- the balances ('cachedOutline').
data Outline = Outline
  { -- | the number of addresses in each of the two chains of the key
    sizes :: !(Int, Int),
    -- | the version of the entry: every change of it stamps a new one
    version :: !ByteString,
    -- | whether the lookahead of the entry is less than half the gap in a
    -- chain: payments used it up, and the indexer is to extend it
    short :: !Bool,
    -- | whether an address that a scan of the key reads has a transaction,
    -- which the check of the kind of its addresses needs (@checkDerive@ of
    -- "Haskoin.Store.Web.State")
    had :: !Bool
  }
  deriving (Eq, Show)

-- | The balances of a key at the fleet tip, with the pool at the version
-- of the request applied, if the cache has the key with exactly the
-- addresses that a scan of it reads now. Arguments: the state that the
-- request answers from, the initial gap and the gap of the store, and
-- whether the read is a use of the key, which renews its priority in the
-- cache (GreedyDual).
cachedEntry ::
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  Word32 ->
  Word32 ->
  Bool ->
  XPubSpec ->
  IO (Cached Entry)
cachedEntry conn keys cleared pin igap gap used spec =
  ask conn keys cleared pin "bals" (reading igap gap used spec) <&> \case
    -- the script ran the scan, and gives the addresses that it reads; it
    -- takes an address for used if the entry keeps a balance for it, which
    -- relies on a balance that is not null having a transaction
    Hit (ver : n0 : n1 : short : had : rows) ->
      maybe Miss (\balances -> Hit Entry {balances, outline = outlineOf ver n0 n1 short had}) $
        sortOn (.path) <$> (addresses rows >>= mapM row)
    Hit _ -> Miss
    Miss -> Miss
    Moved -> Moved
    MissTooLarge n -> MissTooLarge n
  where
    addresses = \case
      [] -> Just []
      rows -> do
        (one, rest) <- pooledAddress rows
        (one :) <$> addresses rest
    row (a, kept, postings) = do
      (address, path) <- pathOf a kept
      let bal = B.drop 5 kept
          stored = if B.null bal then Nothing else either (const Nothing) Just (decode bal)
          chain = fromMaybe (zeroBalance address) stored
      return XPubBal {path, balance = maybe chain (applySummary chain) (L.summarise postings)}

-- | An address with what an entry keeps for it, the number of its
-- postings in the pool and the postings, as @xpub.lua@ gives them, and
-- the rows after it.
pooledAddress :: [ByteString] -> Maybe ((ByteString, ByteString, [L.Posting]), [ByteString])
pooledAddress = \case
  a : kept : n : rows -> do
    (count, "") <- C.readInt n
    let (these, rest) = splitAt count rows
    postings <- either (const Nothing) Just (mapM (L.readAddressPosting 32) these)
    return ((a, kept, postings), rest)
  _ -> Nothing

-- | What the pool has at the addresses of an entry, as @xpub.lua@ gives
-- it: the number of those addresses, then each ('pooledAddress'); and
-- the rows after it.
pooledAddresses :: [ByteString] -> Maybe ([(ByteString, ByteString, [L.Posting])], [ByteString])
pooledAddresses = \case
  n : rows ->
    C.readInt n >>= \case
      (count, "") -> go count rows
      _ -> Nothing
  [] -> Nothing
  where
    go 0 rows = Just ([], rows)
    go count rows = do
      (one, rest) <- pooledAddress rows
      (others, after) <- go (count - 1 :: Int) rest
      return (one : others, after)

-- | An address and its path in the key, from what an entry keeps for it.
pathOf :: ByteString -> ByteString -> Maybe (Address, [Word32])
pathOf a kept = do
  address <- either (const Nothing) Just (decode a)
  m : n@[_, _, _, _] <- Just (B.unpack (B.take 5 kept))
  return (address, [fromIntegral m, foldl (\x y -> x * 256 + fromIntegral y) 0 n])

-- | What the two reads of an entry give for 'cachedEntry' and
-- 'cachedOutline': the key, whether it is a use of the key, and the gaps
-- with which the script scans the key.
reading :: Word32 -> Word32 -> Bool -> XPubSpec -> [ByteString]
reading igap gap used spec = [xpubId spec, if used then "1" else "", num igap, num gap]

-- | The outline of an entry as the script gives it: its version, its two
-- numbers of addresses, and the flags short and had.
outlineOf :: ByteString -> ByteString -> ByteString -> ByteString -> ByteString -> Outline
outlineOf version n0 n1 short had =
  Outline {sizes = (number n0, number n1), version, short = short == "1", had = had == "1"}

-- | What 'cachedEntry' says of a key but its balances (the mode @page@ of
-- @xpub.lua@), so that a page of the lists of a key of 5,000 used
-- addresses moves a few bytes rather than half a megabyte. It takes the
-- arguments of 'cachedEntry', and a page needs no more.
cachedOutline ::
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  Word32 ->
  Word32 ->
  Bool ->
  XPubSpec ->
  IO (Cached Outline)
cachedOutline conn keys cleared pin igap gap used spec =
  ask conn keys cleared pin "page" (reading igap gap used spec) <&> \case
    Hit [version, n0, n1, short, had] -> Hit (outlineOf version n0 n1 short had)
    Hit _ -> Miss
    Miss -> Miss
    Moved -> Moved
    MissTooLarge n -> MissTooLarge n

-- | A page of a list of a cached key, newest first: what the pool has
-- comes first, made here from its postings at the version of the request,
-- then the list of the chain from the entry.
--
-- The script cannot tell how many items of a page the pool fills, or
-- which outputs of the chain it spends: those are worked out here, from
-- the postings. So the first call gives what the pool has at the
-- addresses of the key, and the page of the chain only when that is
-- nothing, as for most keys; otherwise a second call asks for the chain
-- past the offset less what the pool has, without the outputs that the
-- pool spends. Both read the state that the request took, so they are one
-- state; an entry that changed between them has the request answered
-- again. Until 3.0.0 the script sent the whole list of the chain up to
-- the page, half a megabyte at the last page of a key of 5,000 addresses.
listed ::
  -- | the order of an item of the pool among the others: its score and
  -- its bytes, as Redis orders the lists of an entry
  (a -> (Int64, ByteString)) ->
  -- | the items of the pool, from what the pool has at the addresses
  ([(ByteString, ByteString, [L.Posting])] -> [a]) ->
  -- | what of the chain the pool leaves out of the list, from the same
  ([(ByteString, ByteString, [L.Posting])] -> [ByteString]) ->
  -- | an item of the chain, from its rows
  ([ByteString] -> Maybe a) ->
  -- | how many rows an item of the chain has
  Int ->
  -- | the bytes of the start of a page in the pool, for its transaction
  (TxHash -> ByteString) ->
  From ->
  Limits ->
  -- | ask the script: whether again, how many of the chain to skip and to
  -- give, and what to leave out
  (Bool -> Int -> Int -> [ByteString] -> IO (Cached [ByteString])) ->
  IO (Cached (ByteString, [a]))
listed order items hidden chain width bytes from limits asked =
  asked False offset limit [] >>= \case
    Hit (v : rows)
      | Just (pooled, rest) <- pooledAddresses rows,
        Just chained <- mapM chain (groups width rest) ->
          if null pooled
            then return (Hit (v, page chained))
            else do
              let mine = filter fresh (sortOn order (items pooled))
                  p = length mine
                  skip = max 0 (offset - p)
                  needed = offset + limit - p - skip
              if limit > 0 && needed <= 0
                then return (Hit (v, page (drop offset mine)))
                else again v mine skip <$> asked True skip (if limit == 0 then 0 else needed) (hidden pooled)
    Hit _ -> return Miss
    Miss -> return Miss
    Moved -> return Moved
    MissTooLarge n -> return (MissTooLarge n)
  where
    offset = fromIntegral limits.offset
    limit = fromIntegral limits.limit
    page = if limit == 0 then id else take limit
    fresh = case from of
      Top -> const True
      InMempool time h -> \x -> order x >= (score (MemRef time), bytes h)
      InChain _ -> const False
    -- the second call, which must read the same version of the entry
    again v mine skip = \case
      Hit (v' : rows)
        | v' /= v -> Moved
        | Just ([], rest) <- pooledAddresses rows,
          Just chained <- mapM chain (groups width rest) ->
            Hit (v, page (drop (offset - skip) (mine <> chained)))
      Hit _ -> Miss
      Miss -> Miss
      Moved -> Moved
      MissTooLarge n -> MissTooLarge n

-- | What a page asks the script for, after where it starts: whether again,
-- how many of the chain to skip and to give, and what to leave out.
listArgs :: Bool -> Int -> Int -> [ByteString] -> [ByteString]
listArgs second skip many out = [if second then "again" else "first", num skip, num many] <> out

-- | A page of the transactions of a cached key, newest first, from where
-- the page starts, given the numbers of addresses that the caller has for
-- the key ('sizes').
cachedTxs ::
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  XPubSpec ->
  (Int, Int) ->
  From ->
  Limits ->
  IO (Cached (ByteString, [TxRef]))
cachedTxs = cachedTxsWith (return ())

-- | 'cachedTxs', running an action before the second call of a page, as
-- 'cachedUnspentsWith' does.
cachedTxsWith ::
  IO () ->
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  XPubSpec ->
  (Int, Int) ->
  From ->
  Limits ->
  IO (Cached (ByteString, [TxRef]))
cachedTxsWith between conn keys cleared pin spec (n0, n1) from limits =
  listed order pooled (const []) chain 2 encode from limits $ \second skip many out -> do
    when second between
    ask conn keys cleared pin "txs" (who <> place from encode <> listArgs second skip many out)
  where
    who = [xpubId spec, num n0, num n1]
    order t = (score t.block, encode t.txid)
    pooled hits = map snd (HashMap.toList (HashMap.fromList (concatMap refs hits)))
    refs (_, _, postings) =
      [ (p.txid, TxRef {block = MemRef p.time, txid = h})
      | p <- postings,
        Right h <- [decode p.txid]
      ]
    chain = \case
      [m, sc] -> TxRef <$> (position <$> integer sc) <*> either (const Nothing) Just (decode m)
      _ -> Nothing

-- | A page of the unspent outputs of a cached key, newest first, each with
-- where its address is in the key, given the numbers of addresses that the
-- caller has for the key ('sizes').
cachedUnspents ::
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  XPubSpec ->
  (Int, Int) ->
  From ->
  Limits ->
  IO (Cached (ByteString, [XPubUnspent]))
cachedUnspents = cachedUnspentsWith (return ())

-- | 'cachedUnspents', running an action before the second call of a page,
-- when there is one: the tests change the entry there, to see that the
-- page is then 'Moved' and not made of two states.
cachedUnspentsWith ::
  IO () ->
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  XPubSpec ->
  (Int, Int) ->
  From ->
  Limits ->
  IO (Cached (ByteString, [XPubUnspent]))
cachedUnspentsWith between conn keys cleared pin spec (n0, n1) from limits =
  listed order pooled spentHere output 4 first from limits $ \second skip many out -> do
    when second between
    ask conn keys cleared pin "outs" (who <> place from first <> listArgs second skip many out)
  where
    who = [xpubId spec, num n0, num n1]
    order x = (score x.unspent.block, encode x.unspent.outpoint)
    -- the outputs of the transaction that a page starts at come first
    -- among those of its second
    first h = encode (OutPoint h 0)
    -- the outputs that the pool spends at the addresses: what spends an
    -- output spends from its address, so its posting is there
    spentHere hits = [o | (_, _, postings) <- hits, p <- postings, PoolSpends _ o _ <- p.entries]
    -- what the pool pays to each address and does not spend: what spends
    -- an output of an address spends from it, so its posting is there
    pooled hits =
      [ XPubUnspent
          { path,
            unspent = Unspent {block = MemRef time, outpoint, value, script = pk, address = Just address}
          }
      | (a, kept, postings) <- hits,
        Just (address, path) <- [pathOf a kept],
        (time, o, value, pk, False) <- L.paidOutputs postings,
        Right outpoint <- [decode o]
      ]
    output = \case
      [o, sc, kept, at] -> do
        outpoint <- either (const Nothing) Just (decode o)
        s <- integer sc
        let (value, more) = C.break (== ' ') kept
            (size, rest) = C.break (== ' ') (B.drop 1 more)
            (a, pk) = B.splitAt (number size) (B.drop 1 rest)
        (address, path) <- pathOf a at
        return
          XPubUnspent
            { path,
              unspent =
                Unspent {block = position s, outpoint, value = number value, script = pk, address = Just address}
            }
      _ -> Nothing

-- | The number of transactions of a cached key: those of the chain, and
-- those of the pool at the version of the request.
cachedCount ::
  Connection ->
  FleetKeys ->
  Cleared ->
  Pin ->
  XPubSpec ->
  (Int, Int) ->
  IO (Cached (ByteString, Word32))
cachedCount conn keys cleared pin spec (n0, n1) =
  ask conn keys cleared pin "count" [xpubId spec, num n0, num n1] <&> \case
    Hit (v : rows)
      | Just (pooled, [n]) <- pooledAddresses rows ->
          let mine = Set.size (Set.fromList [p.txid | (_, _, ps) <- pooled, p <- ps])
           in Hit (v, number n + fromIntegral mine)
    Hit _ -> Miss
    Miss -> Miss
    Moved -> Moved
    MissTooLarge n -> MissTooLarge n

-- | Where a page starts, as the arguments of the script, given the bytes
-- that the members of the score of a transaction are to be no smaller
-- than.
place :: From -> (TxHash -> ByteString) -> [ByteString]
place from bytes = case from of
  Top -> ["top", "", ""]
  InMempool time h -> ["at", num (score (MemRef time)), bytes h]
  InChain ref -> ["score", num (score ref), ""]

-- | Ask the script something that it answers with rows.
--
-- An entry that a move of the tip is writing ('cachePieces') is read when
-- the move is done: the read waits for the end of a move to be announced
-- ('Haskoin.Store.Fleet.Redis.awaitCleared'), and asks again, for two
-- seconds at most ('markedWait'), and then says that the tip moved, which
-- has the request answered again. The count of announcements is read
-- before each look, so one that comes between the look and the wait ends
-- the wait at once.
ask :: Connection -> FleetKeys -> Cleared -> Pin -> ByteString -> [ByteString] -> IO (Cached [ByteString])
ask conn keys cleared pin what args = do
  deadline <- (+ markedWait) <$> micros
  go deadline
  where
    go deadline = do
      heard <- clearedCount cleared
      pinned pin (\state -> run conn (evalScript xpubScript [] (what : keys.prefix : "32" : state <> args))) >>= \case
        "hit" : rows -> return (Hit rows)
        ["miss"] -> return Miss
        ["miss", n] -> return (MissTooLarge (number n))
        ["moved"] -> return Moved
        ["marked"] -> do
          left <- subtract <$> micros <*> pure deadline
          if left <= 0
            then return Moved
            else awaitCleared cleared heard left >> go deadline
        other -> fail ("Unexpected answer of the xpub script: " <> show (take 1 other))

-------------------------------------------------------------------------------
-- Writing
-------------------------------------------------------------------------------

-- | What became of an attempt to build an entry.
data Built
  = -- | the entry has the addresses of the key now, of which so many were
    -- added
    Built !Int
  | -- | the fleet tip moved, the cache is not at the tip, or another store
    -- wrote the entry meanwhile: nothing more was written
    Abandoned
  | -- | a move of the tip is under way: the build is to be tried again
    -- when it is done
    Busy
  | -- | the entry would take more than the whole cache may
    -- ('Haskoin.Store.Fleet.XPub.Decide.entryBytes'), with this many bytes
    -- of addresses that it lacked: it is not cached
    TooLarge !Integer
  deriving (Eq, Show)

-- | The numbers of addresses that the cache has for a key in each of its
-- two chains, both zero if it does not have the key.
cacheHave :: Connection -> FleetKeys -> XPubSpec -> IO (Int, Int)
cacheHave conn keys spec =
  run conn (evalScript xpubScript [] ["have", keys.prefix, "32", xpubId spec]) >>= \case
    [n0, n1] -> return (fromInteger n0, fromInteger n1)
    other -> fail ("Unexpected answer of the xpub script: " <> show (other :: [Integer]))

-- | Delete the entry of a key.
cacheDrop :: Connection -> FleetKeys -> XPubSpec -> IO ()
cacheDrop conn keys spec = insist conn (X.drop (X.cacheKeys keys.prefix) (xpubId spec))

-- | Build the entry of a key, or add to it the addresses that the key has
-- gained, or say that it would take more than the whole cache may and
-- remember that ('Haskoin.Store.Fleet.XPub.Decide.refuse'): given the
-- tip that the fleet is at, the database as it was at that block, and the
-- pool. A build is for a request that missed, and is a
-- use of the key: its priority in the cache becomes the level plus what the
-- entry cost to read, its addresses, transactions and outputs at the
-- prices of 'Haskoin.Store.XPub.indexCost', added up over its writes.
--
-- The addresses of the key are read as a request reads them, from the
-- chain with the pool on top. An entry that has some of them keeps what it
-- has and gets the others; one that has an address that the key no longer
-- has is deleted and built again. The chain's part of each new address is
-- read from the database, and sent a few addresses at a time, so that no
-- one write holds Redis for long: until the last is in, the entry has
-- fewer addresses than the key, and every read of it misses.
--
-- Each write is taken only while the fleet tip, the block of the cache
-- and the addresses of the entry are what this store found.
--
-- As soon as it knows which addresses it has to read, it tells the size of
-- the job through @tell@, in the units of 'Haskoin.Store.XPub.indexCost':
-- the cost of those addresses, from the counts of transactions and unspent
-- outputs in their balances, with no read of its own. The indexer
-- estimates the job from it ("Haskoin.Store.XPub.Indexer").
cacheBuild ::
  Connection ->
  FleetKeys ->
  Integer ->
  ByteString ->
  DatabaseReader ->
  PoolReads ->
  (Int -> IO ()) ->
  XPubSpec ->
  IO Built
cacheBuild conn keys limit tip r pool tell spec = do
  let pooled = pooledRead r pool
      chain = pooledRead r emptyPool
  bals <- pooled.xPubBals spec >>= lookahead r pool spec
  let wanted m = [b | b@XPubBal {path = m' : _} <- bals, m' == m]
      (w0, w1) = (length (wanted 0), length (wanted 1))
  (h0, h1) <- cacheHave conn keys spec
  (n0, n1) <-
    if h0 > w0 || h1 > w1
      then cacheDrop conn keys spec >> return (0, 0)
      else return (h0, h1)
  let new = drop n0 (wanted 0) <> drop n1 (wanted 1)
  -- the size of the job, from the records of the balances that it has
  -- already read: the indexer tells the requests that wait what is left
  tell $
    indexCost
      (length new)
      (sum [fromIntegral b.balance.txs | b <- new])
      (sum [fromIntegral b.balance.utxo | b <- new])
      0
  read' <- chainOf chain new
  -- a new entry that would take more than the whole cache may is not
  -- written at all; one that grows past it is dropped by its write
  let whole =
        X.entryBytes
          (toInteger (length read'))
          (toInteger (sum [length txs | (_, _, txs, _) <- read']))
          (toInteger (sum [length outs | (_, _, _, outs) <- read']))
  if (n0, n1) == (0, 0) && whole > limit
    then TooLarge whole <$ transact conn 5 (X.refuse (X.cacheKeys keys.prefix) (xpubId spec) whole)
    else go whole (n0, n1) 0 read'
  where
    -- What the chain has at the new addresses. Their balances are one
    -- read, and say which of them have transactions and which have
    -- outputs to read: most addresses of a small wallet are its gap and
    -- its lookahead, which have neither, and cost nothing more.
    chainOf chain bs = do
      bals <- chain.getBalances [b.balance.address | b <- bs]
      forM (zip bs bals) $ \(b, bal) -> do
        let a = b.balance.address
        txs <- if bal.txs > 0 then chain.getAddressTxs a def else return []
        outs <- if bal.utxo > 0 then chain.getAddressUnspents a def else return []
        return (b, Just bal, txs, outs)
    weight (_, _, txs, outs) = 1 + length txs + length outs
    -- as many addresses as hold about 'chunk' rows between them
    batch _ [] = ([], [])
    batch room (x : xs)
      | room <= 0 = ([], x : xs)
      | otherwise = let (now', later) = batch (room - weight x) xs in (x : now', later)
    go _ _ added [] = return (Built added)
    go whole (n0, n1) added todo = do
      let (now', later) = batch chunk todo
          cost =
            indexCost
              (length now')
              (sum [length txs | (_, _, txs, _) <- now'])
              (sum [length outs | (_, _, _, outs) <- now'])
              0
          additions = map address now'
          count m = length [() | (XPubBal {path = m' : _}, _, _, _) <- now', m' == m]
          step :: Integer -> (forall m. (Monad m) => Atomic m X.Step)
          step version =
            X.build
              (X.cacheKeys keys.prefix)
              tip
              (xpubId spec)
              (toInteger n0, toInteger n1)
              (toInteger cost)
              limit
              version
              additions
      -- one that other stores change the ground of five times is given up,
      -- as one that found the entry changed
      version <- X.changeStamp <$> randomIO
      transact conn 5 (step version) >>= \case
        Just X.StepAdded -> go whole (n0 + count 0, n1 + count 1) (added + length now') later
        Just X.StepBusy -> return Busy
        Just X.StepTooLarge -> return (TooLarge whole)
        _ -> return Abandoned
    address (b, bal, txs, outs) =
      X.Addition
        { address = encode b.balance.address,
          path = path b.path,
          balance = maybe "" encode (bal >>= real),
          txs = [(encode t.txid, fromIntegral (score t.block)) | t <- txs],
          outs = [(encode u.outpoint, fromIntegral (score u.block), num u.value, u.script) | u <- outs]
        }
    real b = if nullBalance b then Nothing else Just b
    path = \case
      [m, n] -> runPut (putWord8 (fromIntegral m) >> putWord32be n)
      _ -> ""

-- | The addresses of a key as a scan gives them, with its lookahead: in
-- each chain, the next gap's worth of addresses after them, up to the first
-- that is used. Those are indexed with the others, so that a payment in the
-- pool to one of them is in the entry at once, and the entry still answers
-- when the payment moves the gap (the scan of a read, in @xpub.lua@). A
-- used address past the gap is not one that the key has, and stops the
-- lookahead.
lookahead :: DatabaseReader -> PoolReads -> XPubSpec -> [XPubBal] -> IO [XPubBal]
lookahead r pool spec bals = do
  Derived ext chg <- derivedAddrs r spec
  more <- forM [(0, ext), (1, chg)] $ \(m, derived) -> do
    let have = length [() | XPubBal {path = m' : _} <- bals, m' == m]
        next = take (fromIntegral r.maxGap) (drop have derived)
    found <- (pooledRead r pool).getBalances (map snd next)
    return
      . takeWhile ((== 0) . (.balance.txs))
      $ zipWith (\(n, _) b -> XPubBal {path = [m, n], balance = b}) next found
  return (bals <> concat more)

-- | About how many transactions and outputs one write of 'cacheBuild'
-- carries.
chunk :: Int
chunk = 5000

-- | What blocks did at an address: the transactions that they added to
-- it, the outputs that they paid to it, and its outputs that they spent.
data AddressChange = AddressChange
  { txs :: ![(TxHash, BlockRef)],
    paid :: ![(OutPoint, BlockRef, Word64, ByteString)],
    spent :: ![OutPoint]
  }
  deriving (Eq, Show)

instance Semigroup AddressChange where
  a <> b = AddressChange {txs = a.txs <> b.txs, paid = a.paid <> b.paid, spent = a.spent <> b.spent}

-- | What the transactions of some blocks, in their order, did at each
-- address that they touch. An output that one of them pays and a later one
-- spends is in both lists of its address ('tipMoves' looks each up at the
-- new tip).
blockChanges :: Network -> [TxData] -> HashMap Address AddressChange
blockChanges net tds = HashMap.fromListWith (flip (<>)) (concatMap one tds)
  where
    one td =
      let h = txHash td.tx
          address = either (const Nothing) Just . scriptToAddressBS net
          ins =
            [ (a, AddressChange {txs = [], paid = [], spent = [i.outpoint]})
            | (n, i) <- zip [0 ..] td.tx.inputs,
              i.outpoint /= nullOutPoint,
              Just prev <- [IntMap.lookup n td.prevs],
              Just a <- [address prev.script]
            ]
          outs =
            [ (a, AddressChange {txs = [], paid = [(OutPoint h n, td.block, o.value, o.script)], spent = []})
            | (n, o) <- zip [0 ..] td.tx.outputs,
              Just a <- [address o.script]
            ]
          touched = HashMap.keys (HashMap.fromList [(a, ()) | (a, _) <- ins <> outs])
       in [(a, AddressChange {txs = [(h, td.block)], paid = [], spent = []}) | a <- touched] <> ins <> outs

-- | Which of some addresses an entry of the cache has, in their order.
cacheTracked :: Connection -> FleetKeys -> [Address] -> IO [Bool]
cacheTracked conn keys as = concat <$> forM (pieces as) asked
  where
    asked some =
      map (== '1') . C.unpack
        <$> run conn (evalScript xpubScript [] ("tracked" : keys.prefix : "32" : map encode some))
    pieces [] = []
    pieces xs = let (now, later) = splitAt 4000 xs in now : pieces later

-- | What became of an attempt to begin a move of the cache.
data Begun
  = -- | the move is under way, under its token: builds wait for it
    Begun
  | -- | another store is moving the tip
    Moving
  | -- | the fleet tip is not the one that the store saw
    BeginRaced
  deriving (Eq, Show)

-- | Begin a move of the tip with the cache, under a token, from the tip
-- that the store saw: from here until the commit (@fleetCommitTelling@ in
-- "Haskoin.Store.Fleet.Redis") or 'cacheAbort', builds wait, so that every
-- entry is either one that the move brings along or one built after it. A
-- move whose store said nothing for ten seconds ('cacheBeat') is aborted
-- by whoever comes across it.
cacheBegin :: Connection -> FleetKeys -> ByteString -> ByteString -> IO Begun
cacheBegin conn keys token seen =
  transact conn 5 (X.begin (X.cacheKeys keys.prefix) token seen) <&> \case
    Just X.BeganMove -> Begun
    Just X.TipElsewhere -> BeginRaced
    -- another store moves the tip, or others kept changing what this
    -- asked about: the store tries at its next turn
    _ -> Moving

-- | Say that the store is still at the move of a token: whether the move
-- is still its own. A store says so every two seconds while it works at a
-- move, and has the floor for ten seconds from each time
-- ('Haskoin.Store.Fleet.Pool.Decide.floorHeld'): for as long as the move
-- takes, and no longer than ten seconds after the store stops.
cacheBeat :: Connection -> FleetKeys -> ByteString -> IO Bool
cacheBeat conn keys token = fromMaybe False <$> transact conn 3 (X.beat (X.cacheKeys keys.prefix) token)

-- | End a move of the cache that will not be committed, dropping the
-- entries that its pieces wrote, to be built again.
--
-- The end of the move is announced ('Haskoin.Store.Fleet.Redis.announceCleared').
cacheAbort :: Connection -> FleetKeys -> ByteString -> IO ()
cacheAbort conn keys token = do
  insist conn (X.abort (X.cacheKeys keys.prefix) token)
  announceCleared conn keys

-- | What a move of the tip does to the chain's layer of an address that
-- entries have: its balance in the chain at the new tip, the transactions
-- of the new blocks that touch it with where they are, and, of the
-- outputs that they touch, those that are not unspent in the chain at the
-- new tip and those that are.
data AddressMove = AddressMove
  { address :: !Address,
    balance :: !(Maybe Balance),
    added :: ![(TxHash, BlockRef)],
    gone :: ![OutPoint],
    unspent :: ![Unspent]
  }
  deriving (Eq, Show)

-- | What a move of the tip does at the addresses that entries have, worked
-- out from the view of the database at the new tip and the transactions
-- of the new blocks, in the order of their blocks. A move over a way that
-- abandons blocks empties the cache instead
-- ('Haskoin.Store.Fleet.Pool.Decide.TooLong').
--
-- The new transactions go in, and every output that they touch is looked
-- up at the new tip, so that what they pay and do not spend comes in, and
-- what they spend goes. The balance is read at the new tip. Nothing else
-- of an entry changes, so no entry has to be emptied or built again.
tipMoves :: Connection -> FleetKeys -> DatabaseReader -> [TxData] -> IO [AddressMove]
tipMoves conn keys r new = do
  let done = blockChanges r.net new
      touched = HashMap.keys done
  flags <- cacheTracked conn keys touched
  forM [a | (a, True) <- zip touched flags] $ \a -> do
    let d = HashMap.lookupDefault (AddressChange [] [] []) a done
        outs = nub' ([p | (p, _, _, _) <- d.paid] <> d.spent)
    bal <- Q.getBalance r a
    found <- forM outs $ \p -> (p,) <$> Q.getUnspent r p
    return
      AddressMove
        { address = a,
          balance = bal,
          added = d.txs,
          gone = [p | (p, Nothing) <- found],
          unspent = [x | (_, Just x) <- found]
        }

-- | Write the moves of the addresses into their entries, a few at a time,
-- each piece marking the entries that it writes, which readers then wait
-- for until the commit. 'False' if the move was taken over or the tip
-- moved meanwhile: the caller aborts it.
cachePieces :: Connection -> FleetKeys -> ByteString -> ByteString -> [AddressMove] -> IO Bool
cachePieces conn keys token seen = go
  where
    go [] = return True
    go moves = do
      let (now', later) = batch chunk moves
          pieces = map one now'
          written :: Integer -> (forall m. (Monad m) => Atomic m Bool)
          written version = X.piece (X.cacheKeys keys.prefix) token seen version pieces
      -- a piece that other stores change the ground of five times is not
      -- written, and the caller aborts the move
      version <- X.changeStamp <$> randomIO
      transact conn 5 (written version) >>= \case
        Just True -> go later
        _ -> return False
    weight x = 1 + length x.added + length x.gone + length x.unspent
    batch _ [] = ([], [])
    batch room (x : xs)
      | room <= 0 = ([], x : xs)
      | otherwise = let (now', later) = batch (room - weight x) xs in (x : now', later)
    one x =
      X.Piece
        { address = encode x.address,
          balance = maybe "" encode (x.balance >>= real),
          added = [(encode h, fromIntegral (score ref)) | (h, ref) <- x.added],
          gone = map encode x.gone,
          unspent = [(encode o.outpoint, fromIntegral (score o.block), num o.value, o.script) | o <- x.unspent]
        }
    real b = if nullBalance b then Nothing else Just b

-- | Delete entries past so many, or past so many bytes between them, by
-- GreedyDual, those of the lowest priority first, raising the level to
-- each ('Haskoin.Store.Fleet.XPub.Decide.evict'). A use of an entry gave
-- it the level plus its cost, so a large key outlives small ones used as
-- recently, and any key goes once it is not used for long enough. Says
-- how many it deleted.
cacheEvict :: Connection -> FleetKeys -> Int -> Integer -> IO Int
cacheEvict conn keys most limit = fromInteger <$> insist conn (X.evict (X.cacheKeys keys.prefix) most limit)

-- | Empty a cache that stores before this version built, whose entries
-- have no size ('Haskoin.Store.Fleet.XPub.Decide.sized'), once, as a
-- store starts: whether it did.
cacheSized :: Connection -> FleetKeys -> IO Bool
cacheSized conn keys = insist conn (X.sized (X.cacheKeys keys.prefix))

-- | How large the cache is: the number of its entries, one for each
-- extended public key, and the number of addresses that they have between
-- them, which is what its memory in Redis goes with, together with the
-- transactions of those addresses.
cacheSize :: Connection -> FleetKeys -> IO (Int, Int)
cacheSize conn keys =
  run conn (evalScript xpubScript [] ["size", keys.prefix, "32"]) >>= \case
    [entries, addresses] -> return (fromInteger entries, fromInteger addresses)
    other -> fail ("Unexpected answer of the xpub script: " <> show (other :: [Integer]))

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | A number of an answer of the script, which never gives another.
number :: (Num a) => ByteString -> a
number b = case C.readInteger b of
  Just (x, "") -> fromInteger x
  _ -> error ("Not a number in an answer of the xpub script: " <> show b)

-- | A score as Redis prints it: a whole number, which every score of an
-- entry is, or, should Redis ever print a large one that way, a number in
-- the notation of floating point numbers. The first is read as a whole
-- number, since reading a floating point number from text takes several
-- microseconds, and a page has a score for each row.
integer :: ByteString -> Maybe Int64
integer bytes = case C.readInteger bytes of
  Just (n, rest) | B.null rest -> Just (fromInteger n)
  _ -> case reads (C.unpack bytes) :: [(Double, String)] of
    [(d, "")] -> Just (round d)
    _ -> Nothing

groups :: Int -> [a] -> [[a]]
groups n rows
  | null rows = []
  | otherwise = take n rows : groups n (drop n rows)

-- | Run Redis commands, throwing if Redis answers with an error.
run :: Connection -> Redis (Either Reply a) -> IO a
run conn f =
  R.runRedis conn f >>= \case
    Right x -> return x
    Left e -> fail ("Redis error: " <> show e)

-- | The script of the reads of the cache; see its header for what it
-- takes and gives. What writes the cache is
-- "Haskoin.Store.Fleet.XPub.Decide".
xpubScript :: Script
xpubScript =
  script (greedyLua <> poolLua <> $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/xpub.lua" >>= embedFile))
{-# NOINLINE xpubScript #-}
