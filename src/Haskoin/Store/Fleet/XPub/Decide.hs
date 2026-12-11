-- |
-- Module      : Haskoin.Store.Fleet.XPub.Decide
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Every change to the cache of extended public keys of a fleet, as
-- decisions of "Haskoin.Store.Fleet.Atomic": building an entry, moving
-- the chain's layer of the entries with the tip, in pieces, dropping
-- and evicting entries, and remembering that a key was refused as too
-- large ('refuse'). "Haskoin.Store.Fleet.XPub" says what an entry is
-- and why, and calls these.
--
-- = Why it is here and not in a script
--
-- These were commands of a Lua script, beside the reads of the cache. A
-- build writes thousands of rows for a large key, and a piece of a move
-- as many: a script that failed among them left an entry half written,
-- with addresses that its numbers did not count or rows of a block that
-- the tip had left, and Redis undoes nothing. As decisions, each is
-- carried out whole or not at all ("Haskoin.Store.Fleet.Atomic" says how),
-- and a fault in one is an exception in Haskell before Redis is told
-- anything.
--
-- The reads stay a script (@lua\/xpub.lua@). They change nothing, but for
-- noting that a key was used, and they are what every request for a key
-- costs: one call.
--
-- = A move that went quiet
--
-- A store that begins a move of the tip and then writes nothing for ten
-- seconds has its move ended by whoever comes across it here: the entries
-- that its pieces wrote are dropped, to be built again (@moving@). The
-- reads do not do that, as they once did: an entry that such a move marked
-- is a miss to them, and the build that follows a miss ends the move.
--
-- = How it is written
--
-- As the script was, a function for each of its functions, in its order
-- of reading and writing, so that the two can be compared line by line
-- and, in the tests, state by state against a Redis that runs the script.
module Haskoin.Store.Fleet.XPub.Decide
  ( Keys (..),
    changeStamp,
    cacheKeys,
    Addition (..),
    Piece (..),
    Row,
    Began (..),
    Step (..),
    build,
    begin,
    beat,
    piece,
    abort,
    drop,
    refuse,
    mostRefused,
    evict,
    sized,
    entryBytes,
  )
where

import Control.Monad (foldM, forM_, unless, when)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Store.Fleet.Atomic.Keys
import Haskoin.Store.Fleet.Pool.Decide qualified as P
import Prelude hiding (drop)

-- | The keys of the cache and of what it reads beside itself, under the
-- prefix of a fleet, each with the kind of what it holds.
data Keys = Keys
  { -- | the fleet tip
    fleet :: !(K 'Text),
    -- | how many times the tip moved
    moves :: !(K 'Number),
    -- | the place of the tip that the cache is at: a move and its block
    place :: !(K 'Text),
    -- | the entries by their priority, lowest first to go
    prio :: !(K 'Sorted),
    -- | the priority of the last entry that was evicted
    level :: !(K 'Number),
    -- | how many addresses the entries have between them
    addrs :: !(K 'Number),
    -- | the bytes that the entries take in Redis between them, as
    -- 'entryBytes' estimates them: the sum of the @size@ of every entry
    bytes :: !(K 'Number),
    -- | the entries that have each address
    watchers :: !(Family 'Group),
    -- | the keys of the pool, for those of each entry (@entryOf@)
    pool :: !P.Keys,
    -- | the move of the tip under way: its token
    moving :: !(K 'Text),
    -- | when the store that makes that move last said that it is at it
    beat :: !(K 'Number),
    -- | the entries that the move under way wrote
    marked :: !(K 'Group),
    -- | the keys whose entry was last refused as too large, each with the
    -- bytes that it would have taken ('refuse')
    refused :: !(K 'Counts)
  }

-- | The keys under a prefix. Those that the pool has too, the tip, the
-- count of its moves, the move under way and
-- the entries that have each address, are taken from the keys of the
-- pool: each has one name and one kind.
cacheKeys :: ByteString -> Keys
cacheKeys p =
  Keys
    { fleet = pool.tip,
      moves = pool.moves,
      place = pool.xtip,
      prio = inArea (cacheArea p) "prio",
      level = inArea (cacheArea p) "level",
      addrs = inArea (cacheArea p) "addrs",
      bytes = inArea (cacheArea p) "bytes",
      watchers = pool.watchers,
      pool,
      moving = pool.moving,
      beat = pool.beat,
      marked = pool.marked,
      refused = inArea (cacheArea p) "refused"
    }
  where
    -- the size of a transaction id is not asked of these keys
    pool = P.poolKeys p

-- | The keys of one entry: its addresses, each with its path and its
-- balance in the chain; the same addresses as a set, which the reads
-- intersect with the addresses of the pool (@SINTER@ in @xpub.lua@); its
-- numbers, which are how many addresses it has in each chain of the key,
-- its version and what it cost; its transactions and its outputs, in the
-- order of the lists; and what it keeps for each output.
data Entry = Entry
  { addrs :: !(K 'Hash),
    aset :: !(K 'Group),
    meta :: !(K 'Counts),
    txs :: !(K 'Sorted),
    outs :: !(K 'Sorted),
    oval :: !(K 'Hash)
  }

-- | The keys of the entry of a key.
entryOf :: Keys -> ByteString -> Entry
entryOf k i =
  Entry
    { addrs = P.entryKey k.pool (i <> ":addrs"),
      aset = P.entryKey k.pool (i <> ":aset"),
      meta = P.entryMeta k.pool i,
      txs = P.entryTxs k.pool i,
      outs = P.entryOuts k.pool i,
      oval = P.entryOval k.pool i
    }

-- | An output in a list of an entry: the output, its place in the list,
-- its amount in digits and its script.
type Row = (ByteString, Score, ByteString, ByteString)

-- | An address to add to an entry, with what the chain has for it.
data Addition = Addition
  { address :: !ByteString,
    -- | five bytes: the chain of the key that the address is in, and its
    -- number there
    path :: !ByteString,
    -- | its balance in the chain, or nothing
    balance :: !ByteString,
    -- | its transactions in the chain, each with its place in the list
    txs :: ![(ByteString, Score)],
    -- | its unspent outputs in the chain
    outs :: ![Row]
  }

-- | What a move of the tip does to the chain's layer of an address.
data Piece = Piece
  { address :: !ByteString,
    -- | its balance in the chain at the new block, or nothing
    balance :: !ByteString,
    -- | those of the new blocks, each with its place in the list
    added :: ![(ByteString, Score)],
    -- | the outputs that are no longer unspent in the chain
    gone :: ![ByteString],
    -- | those that are unspent in the chain at the new block
    unspent :: ![Row]
  }

-- | What became of an attempt to begin a move.
data Began
  = -- | the move is under way
    BeganMove
  | -- | another store is moving the tip
    OtherMoving
  | -- | the fleet tip is not the one that the store saw
    TipElsewhere
  deriving (Eq, Show)

-- | What became of one write of a build.
data Step
  = -- | the addresses are in the entry
    StepAdded
  | -- | the fleet tip is another block
    StepRaced
  | -- | the cache is at another place of the tip
    StepBehind
  | -- | the entry does not have the numbers of addresses that the store
    -- found
    StepChanged
  | -- | a move of the tip is under way
    StepBusy
  | -- | the entry would take more than the whole cache may: it was
    -- dropped, and the key is not cached
    StepTooLarge
  deriving (Eq, Show)

-- | The bytes that an entry takes in Redis, about, by what it holds: its
-- addresses, its rows of transactions (one for each transaction at each
-- of its addresses) and its unspent outputs. Measured in Valkey 9 with
-- @MEMORY USAGE@ (@Haskoin.Store.Fleet.FullSpec@ of the tests holds it
-- to five shapes of entries): about 300 bytes for an address (its row,
-- its member of the set of the entry, its set of the entries of the
-- address and that set's member of the index of the area), 110 for a row
-- of a transaction and 260 for an unspent output, and some 700 for the
-- keys of an entry, each times 1.5 for what Redis takes beside its keys,
-- so that the limit of the cache is memory of Redis.
--
-- It counts a transaction once for each address of the entry that it
-- touches, and does not count down what a block spends: it errs above,
-- never below, and an entry that a block changes only grows until it is
-- dropped or built again.
entryBytes :: Integer -> Integer -> Integer -> Integer
entryBytes addresses rows outputs = 450 * addresses + 165 * rows + 390 * outputs

-- | What the keys of an entry take, beside what it holds ('entryBytes').
entryBase :: Integer
entryBase = 1000

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | What an entry keeps for an output: its amount, the length of its
-- address, the address and the script.
keptFor :: ByteString -> ByteString -> ByteString -> ByteString
keptFor a amount script = amount <> " " <> num (B.length a) <> " " <> a <> script

-- | Delete the entry of a key, and the record of its refusal ('refuse'),
-- unless a store is moving the tip: the entry stays then, and whoever
-- wanted it gone finds it there and asks again
-- ('Haskoin.Store.Fleet.Pool.Decide.floorHeld').
drop :: (Monad m) => Keys -> ByteString -> Atomic m ()
drop k i = do
  held <- P.floorHeld k.pool
  unless held (dropped k i >> hdelCount k.refused i)

-- | Remember that the entry of a key would take so many bytes, more than
-- the whole cache of the store that built it may: a read that misses the
-- key gives that size (@xpub.lua@), and a store whose own bound is below
-- it refuses the request at once, without reading the wallet from the
-- database again. A wallet only grows, so the record does not go stale:
-- it goes with the next build that adds addresses to the key ('build'),
-- with a drop of the key ('drop') and with the cache ('wipe').
--
-- Past 'mostRefused' keys, a new one is not remembered, and its requests
-- are built and refused as if nothing were: the record is a saving, never
-- needed for an answer. Not while a store is moving the tip.
refuse :: (Monad m) => Keys -> ByteString -> Integer -> Atomic m ()
refuse k i size = do
  held <- P.floorHeld k.pool
  unless held (refusing k i size)

-- | 'refuse', whoever has the floor.
refusing :: (Monad m) => Keys -> ByteString -> Integer -> Atomic m ()
refusing k i size = do
  known <- hcountFields k.refused
  when (Set.size known < mostRefused || Set.member i known) (hsetNumber k.refused i size)

-- | The most keys whose refusal is remembered ('refuse'): some 100 bytes
-- of Redis each, half a megabyte in all. A refusal reads their names, so
-- they are kept few: a refusal follows a read of a whole wallet from the
-- database, and is rare.
mostRefused :: Int
mostRefused = 5000

-- | Delete the entry of a key, whoever has the floor.
dropped :: (Monad m) => Keys -> ByteString -> Atomic m ()
dropped k i = do
  let e = entryOf k i
  size <- fromMaybe 0 <$> hgetNumber e.meta "size"
  had <- Set.toList <$> hkeys e.addrs
  -- deletions first: a Redis at its limit carries out a script whose first
  -- write deletes, and refuses one whose first write needs memory
  -- ('evict'); the commands of a decision go in the order in which their
  -- keys are first written to ("Haskoin.Store.Fleet.Atomic.Redis")
  forM_ had $ \a -> srem (k.watchers `under` a) i
  del e.addrs
  del e.aset
  del e.meta
  del e.txs
  del e.outs
  del e.oval
  zrem k.prio i
  unless (null had) (incrBy k.addrs (negate (toInteger (length had))))
  when (size /= 0) (incrBy k.bytes (negate size))

-- | End a move of the tip that did not finish: what its pieces wrote is
-- dropped, entry by entry.
ended :: (Monad m) => Keys -> Atomic m ()
ended k = do
  ids <- smembers k.marked
  forM_ (Set.toList ids) (dropped k)
  del k.marked
  del k.moving
  del k.beat

-- | The token of the move of the tip under way, if there is one. A move
-- whose store said nothing for ten seconds is ended here, and there is
-- none then: the store stopped, or lost its way to Redis.
moving :: (Monad m) => Keys -> Atomic m (Maybe ByteString)
moving k =
  get k.moving >>= \case
    Nothing -> return Nothing
    Just token -> do
      now <- clock
      said <- getNumber k.beat
      if now - said > 10000
        then ended k >> return Nothing
        else return (Just token)

-- | Whether the move under way is that of a token: what the store that
-- makes the move asks. It does not ask when it last said that it is at
-- it, as @moving@ does: its move is its own until another decision ends
-- it, which takes the token away. So what it says (@beat@) changes no
-- answer of its own decisions.
mine :: (Monad m) => Keys -> ByteString -> Atomic m Bool
mine k token = (== Just token) <$> get k.moving

-- | Say that the store of a token is still at its move: whether the move
-- is still its own. It keeps the floor for ten seconds from here
-- ('Haskoin.Store.Fleet.Pool.Decide.floorHeld').
--
-- A store says it every two seconds for as long as it works at a move
-- (@moveTip@ in "Haskoin.Store.Fleet.Member"). Without it the floor was
-- the store's for ten seconds from its last piece, and a move that took
-- longer to decide was first raced by the offers that it had held back,
-- and then ended by the first request for a key.
beat :: (Monad m) => Keys -> ByteString -> Atomic m Bool
beat k token = do
  ours <- mine k token
  when ours (clock >>= setNumber k.beat)
  return ours

-- | A use of an entry: its priority is the level plus what it cost
-- (GreedyDual).
used :: (Monad m) => Keys -> ByteString -> Integer -> Atomic m ()
used k i cost = do
  lowest <- getNumber k.level
  zadd k.prio (fromIntegral (lowest + cost)) i

-- | Delete the entries of the lowest priority while there are more than
-- so many, or while they take more than so many bytes between them
-- ('entryBytes'), raising the level to that of each: how many were
-- deleted. None while a store is moving the tip.
--
-- Each entry is dropped before the level is raised: a Redis at its
-- @maxmemory@ refuses a script at its first write that needs memory, and
-- lets one that has deleted go on to its end, so an eviction frees memory
-- even then.
evict :: (Monad m) => Keys -> Int -> Integer -> Atomic m Integer
evict k most limit = do
  held <- P.floorHeld k.pool
  n <- zcard k.prio
  total <- getNumber k.bytes
  if held || (n <= toInteger most && total <= limit)
    then return 0
    else do
      start <- fromIntegral <$> getNumber k.level
      -- the lowest past the count, or all of them when the bytes are over
      -- too: a range is read once, before the entries are dropped
      lowest <-
        zrangeByScore k.prio $
          if total > limit then Nothing else Just (fromInteger n - most)
      drops start (0 :: Integer) n total lowest
  where
    drops bar gone n total = \case
      (i, p) : more | n > toInteger most || total > limit -> do
        size <- fromMaybe 0 <$> hgetNumber (entryOf k i).meta "size"
        dropped k i
        drops (max bar p) (gone + 1) (n - 1) (total - size) more
      _ -> do
        level <- getNumber k.level
        when (bar > fromIntegral level) (setNumber k.level (round bar))
        return gone

-- | Empty a cache that stores built before entries had sizes: one that
-- has entries and no count of bytes, which a store of this version never
-- leaves. Whether it emptied it; not while a store is moving the tip. The
-- entries are built again on demand, each with its size.
sized :: (Monad m) => Keys -> Atomic m Bool
sized k = do
  has <- exists k.bytes
  n <- zcard k.prio
  held <- P.floorHeld k.pool
  if has || n == 0 || held
    then return False
    else True <$ wipe (cacheArea k.pool.prefix)

-- | End the move of a token, if it is the one under way: for a store
-- whose commit was refused.
abort :: (Monad m) => Keys -> ByteString -> Atomic m ()
abort k token = do
  ours <- mine k token
  when ours (ended k)

-- | Begin a move of the tip under a token, from the tip that the store
-- saw. Builds wait until it is done, so that every entry is one that the
-- move brings along or one built after it.
begin :: (Monad m) => Keys -> ByteString -> ByteString -> Atomic m Began
begin k token saw = do
  at <- fromMaybe "" <$> get k.fleet
  if at /= saw
    then return TipElsewhere
    else do
      under' <- moving k
      if isJust under' && under' /= Just token
        then return OtherMoving
        else do
          set k.moving token
          clock >>= setNumber k.beat
          return BeganMove

-- | The version of one change of an entry, from 64 random bits: a number
-- from 2^62 to below 2^63. It differs from that of every other change of
-- the entry but for a chance of one in 2^62, and from that of every move
-- of the tip ('Haskoin.Store.Fleet.Pool.Decide.moveStamp', which says why a version is not counted).
-- The caller draws the bits once for a change: a decision is made again
-- with the same version.
changeStamp :: Word64 -> Integer
changeStamp bits = 2 ^ (62 :: Int) + toInteger (bits `shiftR` 2)

-- | Write what a move of the tip does at addresses into every entry that
-- has one of them, with a version for them ('changeStamp'), and mark
-- those entries: whether it was written, which
-- it is not if the tip is another block or the move another. An entry
-- holds the chain alone: what the pool adds is read with it, at the
-- version of the request (@xpub.lua@).
piece :: (Monad m) => Keys -> ByteString -> ByteString -> Integer -> [Piece] -> Atomic m Bool
piece k token saw version pieces = do
  at <- fromMaybe "" <$> get k.fleet
  own <- if at /= saw then return False else mine k token
  if not own
    then return False
    else do
      clock >>= setNumber k.beat
      forM_ pieces $ \p -> do
        ids <- smembers (k.watchers `under` p.address)
        forM_ (Set.toList ids) $ \i -> do
          let e = entryOf k i
              grown = entryBytes 0 (toInteger (length p.added)) (toInteger (length p.unspent))
          sadd k.marked i
          hsetNumber e.meta "ver" version
          when (grown > 0) $ do
            hincrBy e.meta "size" grown
            incrBy k.bytes grown
          row <- hget e.addrs p.address
          forM_ row $ \r -> hset e.addrs p.address (B.take 5 r <> p.balance)
          forM_ p.added $ \(t, s) -> zadd e.txs s t
          forM_ p.gone $ \o -> do
            zrem e.outs o
            hdel e.oval o
          forM_ p.unspent $ \(o, s, amount, script) -> do
            zadd e.outs s o
            hset e.oval o (keptFor p.address amount script)
      return True

-- | Add addresses to the entry of a key, with what the chain has for each.
--
-- Given are the tip that the store answers from, the key, the numbers of
-- addresses that the entry is to have before, in each of the two chains
-- of the key, what the addresses cost to read, the most bytes that the
-- whole cache may take, the version of this change ('changeStamp') and
-- the addresses. It is for a request that
-- missed, and so a use of the key, at the cost so far.
--
-- The entry's size grows by what the addresses take ('entryBytes'), and
-- the count of bytes of the cache with it. An entry that would take more
-- than the whole cache may is dropped, and is not cached: no eviction
-- could make room for it. Its refusal is remembered ('refuse'); a build
-- that adds addresses forgets it.
--
-- A cache with nothing in it starts at the place of the tip, here.
build ::
  (Monad m) =>
  Keys ->
  ByteString ->
  ByteString ->
  (Integer, Integer) ->
  Integer ->
  Integer ->
  Integer ->
  [Addition] ->
  Atomic m Step
build k tip i expected cost limit version additions = do
  at <- fromMaybe "" <$> get k.fleet
  if at /= tip
    then return StepRaced
    else do
      under' <- moving k
      if isJust under'
        then return StepBusy
        else do
          count <- getNumber k.moves
          let here = num count <> "@" <> at
          place <- get k.place
          when (isNothing place) (set k.place here)
          if maybe False (/= here) place
            then return StepBehind
            else do
              n0 <- fromMaybe 0 <$> hgetNumber e.meta "n0"
              n1 <- fromMaybe 0 <$> hgetNumber e.meta "n1"
              size <- fromMaybe 0 <$> hgetNumber e.meta "size"
              let grown = (if size == 0 then entryBase else 0) + additionBytes additions
              if (n0, n1) /= expected
                then return StepChanged
                else
                  if size + grown > limit
                    then StepTooLarge <$ (dropped k i >> refusing k i (size + grown))
                    else do
                      hdelCount k.refused i
                      hincrBy e.meta "size" grown
                      incrBy k.bytes grown
                      spent <- (+ cost) . fromMaybe 0 <$> hgetNumber e.meta "cost"
                      hincrBy e.meta "cost" cost
                      used k i spent
                      (m0, m1) <- foldM add (n0, n1) additions
                      hsetNumber e.meta "n0" m0
                      hsetNumber e.meta "n1" m1
                      hsetNumber e.meta "ver" version
                      incrBy k.addrs (toInteger (length additions))
                      return StepAdded
  where
    e = entryOf k i
    additionBytes as =
      entryBytes
        (toInteger (length as))
        (toInteger (sum [length a.txs | a <- as]))
        (toInteger (sum [length a.outs | a <- as]))
    add (n0, n1) a = do
      hset e.addrs a.address (a.path <> a.balance)
      sadd e.aset a.address
      sadd (k.watchers `under` a.address) i
      forM_ a.txs $ \(t, s) -> zadd e.txs s t
      forM_ a.outs $ \(o, s, amount, script) -> do
        zadd e.outs s o
        hset e.oval o (keptFor a.address amount script)
      return (if B.take 1 a.path == "\0" then (n0 + 1, n1) else (n0, n1 + 1))
