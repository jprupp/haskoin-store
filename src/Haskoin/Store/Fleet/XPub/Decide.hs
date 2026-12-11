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
-- the chain's layer of the entries with the tip, in pieces, and dropping
-- and evicting entries. "Haskoin.Store.Fleet.XPub" says what an entry is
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
    evict,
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
    -- | the transactions of the pool at each address, the outputs that it
    -- pays to each, and what it keeps for each output
    atx :: !(Family 'Sorted),
    aout :: !(Family 'Sorted),
    aval :: !(Family 'Hash)
  }

-- | The keys under a prefix. Those that the pool has too, the tip, the
-- count of its moves, the move under way, the
-- entries that have each address and what the pool holds at each, are
-- taken from the keys of the pool: each has one name and one kind.
cacheKeys :: ByteString -> Keys
cacheKeys p =
  Keys
    { fleet = pool.tip,
      moves = pool.moves,
      place = pool.xtip,
      prio = named (p <> "fx:prio"),
      level = named (p <> "fx:level"),
      addrs = named (p <> "fx:addrs"),
      watchers = pool.watchers,
      pool,
      moving = pool.moving,
      beat = pool.beat,
      marked = pool.marked,
      atx = pool.atx,
      aout = pool.aout,
      aval = pool.aval
    }
  where
    -- the size of a transaction id is not asked of these keys
    pool = P.poolKeys p 0

-- | The keys of one entry: its addresses, each with its path and its
-- balance in the chain; its numbers, which are how many addresses it has
-- in each chain of the key, its version and what it cost; its
-- transactions and its outputs, in the order of the lists; and what it
-- keeps for each output.
data Entry = Entry
  { addrs :: !(K 'Hash),
    meta :: !(K 'Counts),
    txs :: !(K 'Sorted),
    outs :: !(K 'Sorted),
    oval :: !(K 'Hash)
  }

-- | The keys of the entry of a key. The pool writes four of them too, and
-- they are its keys.
entryOf :: Keys -> ByteString -> Entry
entryOf k i =
  Entry
    { addrs = P.entryKey k.pool (i <> ":addrs"),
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
    -- | the transactions of the abandoned blocks
    abandoned :: ![ByteString],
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
  deriving (Eq, Show)

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | What an entry keeps for an output: its amount, the length of its
-- address, the address and the script.
keptFor :: ByteString -> ByteString -> ByteString -> ByteString
keptFor a amount script = amount <> " " <> num (B.length a) <> " " <> a <> script

-- | Delete the entry of a key, unless a store is moving the tip: the
-- entry stays then, and whoever wanted it gone finds it there and asks
-- again ('Haskoin.Store.Fleet.Pool.Decide.floorHeld').
drop :: (Monad m) => Keys -> ByteString -> Atomic m ()
drop k i = do
  held <- P.floorHeld k.pool
  busy <- P.leavingHeld k.pool
  unless (held || busy) (dropped k i)

-- | Delete the entry of a key, whoever has the floor.
dropped :: (Monad m) => Keys -> ByteString -> Atomic m ()
dropped k i = do
  let e = entryOf k i
  had <- Set.toList <$> hkeys e.addrs
  forM_ had $ \a -> srem (k.watchers `under` a) i
  unless (null had) (incrBy k.addrs (negate (toInteger (length had))))
  del e.addrs
  del e.meta
  del e.txs
  del e.outs
  del e.oval
  zrem k.prio i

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

-- | Delete the entries of the lowest priority past so many, raising the
-- level to that of each: how many were deleted. None while a store is
-- moving the tip.
evict :: (Monad m) => Keys -> Int -> Atomic m Integer
evict k most = do
  held <- P.floorHeld k.pool
  busy <- P.leavingHeld k.pool
  n <- zcard k.prio
  if held || busy || n <= toInteger most
    then return 0
    else do
      lowest <- zrangeByScore k.prio MinusInf PlusInf (Just (fromInteger n - most))
      start <- fromIntegral <$> getNumber k.level
      let go bar (i, p) = do
            when (p > bar) (setNumber k.level (round p))
            dropped k i
            return (max bar p)
      _ <- foldM go (start :: Score) lowest
      return (toInteger (length lowest))

-- | End the move of a token, if it is the one under way: for a store
-- whose commit was refused.
abort :: (Monad m) => Keys -> ByteString -> Atomic m ()
abort k token = do
  ours <- mine k token
  when ours (ended k)

-- | Begin a move of the tip under a token, from the tip that the store
-- saw. Builds wait until it is done, so that every entry is one that the
-- move brings along or one built after it.
--
-- It does not begin while the pool has what the move before it marked as
-- leaving ('Haskoin.Store.Fleet.Pool.Decide.leavingHeld'), and says that another store is moving the
-- tip, which is what the store has to do then: wait a turn. The pieces
-- of a move write to the entries, and nothing but the taking out writes
-- to the pool or to the cache until everything is out. The move would be
-- refused at its end anyway, and its pieces dropped.
begin :: (Monad m) => Keys -> ByteString -> ByteString -> Atomic m Began
begin k token saw = do
  at <- fromMaybe "" <$> get k.fleet
  if at /= saw
    then return TipElsewhere
    else do
      under' <- moving k
      busy <- P.leavingHeld k.pool
      if busy || (isJust under' && under' /= Just token)
        then return OtherMoving
        else do
          set k.moving token
          clock >>= setNumber k.beat
          return BeganMove

-- | The version of one change of an entry, from 64 random bits: a number
-- from 2^62 to below 2^63. It differs from that of every other change of
-- the entry but for a chance of one in 2^62, and from that of every move
-- of the tip ('Haskoin.Store.Fleet.Pool.Decide.moveStamp', which says why
-- a version is not counted). The caller draws the bits once for a change:
-- a decision is made again with the same version.
changeStamp :: Word64 -> Integer
changeStamp bits = 2 ^ (62 :: Int) + toInteger (bits `shiftR` 2)

-- | Write what a move of the tip does at addresses into every entry that
-- has one of them, with a version for them ('changeStamp'), and mark
-- those entries: whether it was written, which
-- it is not if the tip is another block or the move another.
--
-- What is taken out of an entry is only what has a score of the chain, at
-- or above zero, so that the pool's layer stays as it is.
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
          sadd k.marked i
          hsetNumber e.meta "ver" version
          row <- hget e.addrs p.address
          forM_ row $ \r -> hset e.addrs p.address (B.take 5 r <> p.balance)
          forM_ p.abandoned $ \t -> do
            ours <- chained e.txs t
            when ours (zrem e.txs t)
          forM_ p.added $ \(t, s) -> zadd e.txs s t
          forM_ p.gone $ \o -> do
            ours <- chained e.outs o
            when ours $ do
              zrem e.outs o
              hdel e.oval o
          forM_ p.unspent $ \(o, s, amount, script) -> do
            zadd e.outs s o
            hset e.oval o (keptFor p.address amount script)
      return True
  where
    chained z x = maybe False (>= 0) <$> zscore z x

-- | Add addresses to the entry of a key, with what the chain has for each
-- and what the pool has for it now, which the pool keeps up from here on.
--
-- Given are the tip that the store answers from, the key, the numbers of
-- addresses that the entry is to have before, in each of the two chains
-- of the key, what the addresses cost to read, the version of this change
-- ('changeStamp') and the addresses. It is
-- for a request that missed, and so a use of the key, at the cost so far.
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
  [Addition] ->
  Atomic m Step
build k tip i expected cost version additions = do
  at <- fromMaybe "" <$> get k.fleet
  if at /= tip
    then return StepRaced
    else do
      under' <- moving k
      -- nor while the pool has what the last move marked as leaving:
      -- nothing but the taking out writes to the pool or to the cache
      -- until it is out ('P.leavingHeld')
      busy <- P.leavingHeld k.pool
      if isJust under' || busy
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
              if (n0, n1) /= expected
                then return StepChanged
                else do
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
    add (n0, n1) a = do
      hset e.addrs a.address (a.path <> a.balance)
      sadd (k.watchers `under` a.address) i
      forM_ a.txs $ \(t, s) -> zadd e.txs s t
      forM_ a.outs $ \(o, s, amount, script) -> do
        zadd e.outs s o
        hset e.oval o (keptFor a.address amount script)
      -- what the pool has for the address
      theirs <- zrangeByScore (k.atx `under` a.address) MinusInf PlusInf Nothing
      forM_ theirs $ \(t, s) -> zadd e.txs s t
      paid <- zrangeByScore (k.aout `under` a.address) MinusInf PlusInf Nothing
      forM_ paid $ \(o, s) -> do
        value <- hget (k.aval `under` a.address) o
        forM_ value $ \v -> do
          let (amount, script) = B.breakSubstring " " v
          zadd e.outs s o
          hset e.oval o (keptFor a.address amount (B.drop 1 script))
      return (if B.take 1 a.path == "\0" then (n0 + 1, n1) else (n0, n1 + 1))
