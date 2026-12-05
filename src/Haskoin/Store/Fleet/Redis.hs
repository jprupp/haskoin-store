{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Fleet.Redis
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The rules of "Haskoin.Store.Fleet" carried out against Redis: the state
-- of a fleet in three keys, and each change that has to be one step made
-- one.
--
-- = Why one step
--
-- Whether a store may report depends on the tip and on the leases of the
-- others, and the block that the tip moves to depends on every report. Read
-- and written in separate commands, each could change in between: two
-- stores would both find themselves alone, or the tip would move to a block
-- that a store had just stopped reporting. Redis runs a script without
-- letting anything else in, so a rule that is a script sees one state and
-- changes it at once.
--
-- The reports and the move of the tip alone are short Lua scripts. The
-- changes to the shared mempool, and the move of the tip with the pool,
-- are decisions made in Haskell ("Haskoin.Store.Fleet.Pool.Decide") and
-- carried out by one script that decides nothing
-- ("Haskoin.Store.Fleet.Atomic"): a script of eight hundred lines that
-- failed half way left the pool half changed, and its rules had to be kept
-- twice.
--
-- = Whose clock
--
-- Leases are measured on the clock of Redis, read inside the scripts. The
-- stores then need not agree on the time, only on which Redis they share. A
-- time can be given instead, which is how the tests make leases run out
-- without waiting.
--
-- = Blocks and stores
--
-- A block is its hash, or any bytes of one fixed size, and a store is a
-- name that no other store of the fleet has.
--
-- = The shared mempool
--
-- The rules of "Haskoin.Store.Fleet.Pool" are the decisions of
-- "Haskoin.Store.Fleet.Pool.Decide", with the pool in keys next to those
-- of the tip. A transaction is its id, of one
-- fixed size, and an output is the id of the transaction that made it and
-- four more bytes. An offer says which tip the store checked the
-- transaction against, and is turned away if the tip has moved since: what
-- was unspent at one block may be spent at the next. Moving the tip and
-- changing the pool for the blocks in between is one step ('fleetAdvance'),
-- so that no request finds a block without what it did to the pool.
--
-- A transaction comes with what it does at each address, a t'PoolEntry'
-- for each, and the pool keeps what it holds for each address in step: its
-- transactions and the outputs paid to it, each in a sorted set ordered as
-- queries list them, the outputs of it that are spent, and the sums that a
-- balance needs. 'Haskoin.Store.Fleet.Pool.addresses' says what those
-- should be. Kept as the transactions come and go, they cost a few commands
-- for each entry; worked out when asked, a balance would cost a read of
-- every entry of the address, which is what the store's own mempool area
-- did at first and was measured to be thousands of times too slow for a
-- busy address.
--
-- The tokens of Bitcoin Cash come the same way: each output that holds
-- some and that a transaction makes or uses up is an entry, a
-- t'PoolTokenOut' with its category and amounts read by the store, and
-- the script keeps for each category its transactions and outputs, and for
-- each address and category the sums that a token balance needs.
-- 'Haskoin.Store.Fleet.Pool.tokenTotals' says what those should be.
module Haskoin.Store.Fleet.Redis
  ( FleetKeys (..),
    fleetKeys,
    Moved (..),
    fleetReport,
    fleetMove,
    fleetTip,
    fleetLive,

    -- * The shared mempool
    Offered (..),
    PoolChange (..),
    PoolTx (..),
    PoolEntry (..),
    PoolTokenOut (..),
    poolOffer,
    poolWithdraw,
    poolWithdrawNow,
    poolWithdrawGone,
    poolExpire,
    poolLeaving,
    poolTakeOut,
    fleetAdvance,
    fleetCommit,
    fleetCommitTelling,
    Attempt (..),
    fleetRestart,
    fleetRestarts,
    FleetEvent (..),
    fleetEventsEnd,
    fleetEventsAfter,
    poolSpends,
    poolBody,
    poolRead,
    TipMoved (..),

    -- * What is settled
    fleetSettled,

    -- * The end of a move
    Cleared,
    newCleared,
    clearedChannel,
    heardCleared,
    announceCleared,
    clearedCount,
    awaitCleared,

    -- * Scripts
    Script,
    script,
    evalScript,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO)
import Control.Exception (Exception)
import Control.Monad (void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Maybe (fromMaybe, isJust)
import Data.Word (Word32)
import Database.Redis (Connection, Redis, Reply (..))
import Database.Redis qualified as R
import Haskoin.Store.Exception (catchAny)
import Haskoin.Store.Fleet (Time)
import Haskoin.Store.Fleet.Atomic (Atomic)
import Haskoin.Store.Fleet.Atomic.Redis (Attempt (..), insist, transact, transactTelling)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Types
import Haskoin.Store.Fleet.Script (Script, evalScript, script)
import System.Timeout (timeout)

-- | The keys of a fleet in Redis, and the size of its blocks in bytes.
data FleetKeys = FleetKeys
  { -- | what every key of the fleet starts with
    prefix :: !ByteString,
    -- | the fleet tip: a block
    tip :: !ByteString,
    -- | a hash from each store to the time its lease runs out, in
    -- milliseconds
    lease :: !ByteString,
    -- | a hash from each store to its recent blocks, newest first, one
    -- after the other
    recent :: !ByteString,
    -- | bytes in a block
    size :: !Int
  }

-- | The keys of the fleet under a prefix, such as that of the cache of a
-- network, for blocks of a size.
fleetKeys :: ByteString -> Int -> FleetKeys
fleetKeys prefix size =
  FleetKeys
    { prefix,
      tip = prefix <> "fleet:tip",
      lease = prefix <> "fleet:lease",
      recent = prefix <> "fleet:recent",
      size
    }

-- | Report the recent blocks of a store, newest first, under a lease of so
-- many milliseconds, given the blocks that the store has views of. Says
-- whether the report was taken: it is not when the store has no view of the
-- tip and another store is live ('Haskoin.Store.Fleet.mayReport').
fleetReport :: Connection -> FleetKeys -> Maybe Time -> Time -> ByteString -> [ByteString] -> [ByteString] -> IO Bool
fleetReport conn keys clock term store blocks views =
  (== 1) <$> run conn (evalScript reportScript (scriptKeys keys) args :: Redis (Either Reply Integer))
  where
    args = [store, num term, maybe "" num clock, num keys.size, B.concat blocks, B.concat views]

-- | Move the tip to the newest block that every live store reported, given
-- the tip that the caller saw.
fleetMove :: Connection -> FleetKeys -> Maybe Time -> Maybe ByteString -> IO Moved
fleetMove conn keys clock seen =
  run conn (evalScript moveScript (scriptKeys keys) args) >>= \case
    ["moved", block] -> return (MovedTo block)
    ["stays"] -> return Stays
    ["raced"] -> return Raced
    other -> fail ("Unexpected answer of the fleet script: " <> show (other :: [ByteString]))
  where
    args = [maybe "" id seen, maybe "" num clock, num keys.size]

-- | The fleet tip, if there is one.
fleetTip :: Connection -> FleetKeys -> IO (Maybe ByteString)
fleetTip conn keys = run conn (R.get keys.tip)

-- | The stores that have a lease, with the time each runs out, in
-- milliseconds. Leases that ran out are in it until the next report.
fleetLive :: Connection -> FleetKeys -> IO [(ByteString, Time)]
fleetLive conn keys = map (fmap (maybe 0 (fromIntegral . fst) . C.readInteger)) <$> run conn (R.hgetall keys.lease)

-- | Offer a transaction to the pool: given the size of a transaction id,
-- the tip that the store checked against, the transaction, whether the
-- store finds each output that it spends unspent at that tip, in the order
-- of its inputs, and the transactions that it replaces.
poolOffer ::
  Connection ->
  FleetKeys ->
  Int ->
  Maybe ByteString ->
  PoolTx ->
  [Bool] ->
  [ByteString] ->
  IO Offered
poolOffer conn keys tsize seen tx unspents replaced =
  fromMaybe Late <$> transact conn 5 (D.offer (D.poolKeys keys.prefix tsize) seen unspents replaced tx)

-- | Take transactions out of the pool, with all that spends them. Gives
-- those that left.
poolWithdraw :: Connection -> FleetKeys -> Int -> [ByteString] -> IO [ByteString]
poolWithdraw conn keys tsize ts = insist conn (D.withdraw (D.poolKeys keys.prefix tsize) ts)

-- | 'poolWithdraw', with 'Nothing' when the pool refused because a move of
-- the tip holds it ('Haskoin.Store.Fleet.Pool.Decide.withdrawNow').
poolWithdrawNow :: Connection -> FleetKeys -> Int -> [ByteString] -> IO (Maybe [ByteString])
poolWithdrawNow conn keys tsize ts = insist conn (D.withdrawNow (D.poolKeys keys.prefix tsize) ts)

-- | 'poolWithdrawNow' for the mirror of a node's mempool: what leaves is
-- kept as gone, at a height of the tip, and a block that later spends
-- what it spent replaced it ('Haskoin.Store.Fleet.Pool.Decide.withdrawGone').
poolWithdrawGone :: Connection -> FleetKeys -> Int -> Word32 -> [ByteString] -> IO (Maybe [ByteString])
poolWithdrawGone conn keys tsize height ts = insist conn (D.withdrawGone (D.poolKeys keys.prefix tsize) height ts)

-- | Take out of the pool what has been in it since before a time, in
-- seconds of the clock of Redis, so many at most, with all that spends
-- them, choosing and withdrawing them in one call. Gives those that left.
poolExpire :: Connection -> FleetKeys -> Int -> Integer -> Int -> IO [ByteString]
poolExpire conn keys tsize before most = insist conn (D.expire (D.poolKeys keys.prefix tsize) before most)

-- | The transactions that a move of the tip marked as leaving and that
-- the pool still has ('Haskoin.Store.Fleet.Pool.Decide.takeOut').
poolLeaving :: Connection -> FleetKeys -> IO [ByteString]
poolLeaving conn keys = run conn (R.hkeys (keys.prefix <> "pool:leaving"))

-- | Take some of them out of the pool: how many of these were marked.
-- One that another store took out first counts for nothing.
--
-- One that took some out announces it ('announceCleared'): a build of the
-- cache that the marks held back tries again.
poolTakeOut :: Connection -> FleetKeys -> Int -> [ByteString] -> IO Int
poolTakeOut conn keys tsize ts = do
  n <- insist conn (D.takeOut (D.poolKeys keys.prefix tsize) ts)
  when (n > 0) (announceCleared conn keys)
  return n

-- | Of these transactions, which are settled: those that the pool has.
--
-- A node names a transaction because it has it, and the pool is to have
-- what the nodes of its stores have. So a transaction that a node names
-- and that the pool has not is fetched and offered, whatever became of it
-- before: the pool, with the chain as the store has it, then says what it
-- is ('Haskoin.Store.Fleet.Member.memberOffer').
--
-- The fleet kept a set of what its pool had decided on, once, the newest
-- hundred thousand (@fleet:seen@), and what was in it counted as settled
-- too, so that no store fetched it again. A transaction that was
-- remembered and that the pool did not have was then never fetched,
-- whichever way it had come to that: a server did not take a transaction
-- that its own node held for hours, and read the whole mempool of the
-- node again without taking it. The set is no longer kept.
fleetSettled :: Connection -> FleetKeys -> [ByteString] -> IO [Bool]
fleetSettled _ _ [] = return []
fleetSettled conn keys ts = map isJust <$> run conn held
  where
    held :: Redis (Either Reply [Maybe ByteString])
    held = R.sendRequest ("ZMSCORE" : keys.prefix <> "pool:time" : ts)

-- | Move the tip to a block and bring the pool there, in one step: given
-- the tip that the caller saw, the block, which must be the one that the
-- live stores agree on, and what the blocks in between did.
--
-- A store that cannot say what they did, because it does not have the old
-- tip, gives 'Nothing', and the pool is emptied: but only if no other
-- store is live, as when a fleet comes back after all its stores were
-- away. With another store live the answer is 'Raced', and the tip waits
-- for a store that knows the way. When the way is known and too long,
-- see 'fleetRestart'.
--
-- The last argument is the blocks that the tip moves through, oldest
-- first and the new tip last, for the events of the fleet ('FleetEvent'):
-- with none given, the new tip is the one block told.
fleetAdvance ::
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  -- | the name of the store that moves the tip
  ByteString ->
  Maybe ByteString ->
  ByteString ->
  Maybe PoolChange ->
  [ByteString] ->
  IO Moved
fleetAdvance conn keys tsize clock store seen target known path =
  fleetCommit conn keys tsize clock store seen target known path ""

-- | 'fleetAdvance' as the commit of a move of the tip with the cache of
-- extended public keys: given also the token of the move of the cache that
-- the store began ('Haskoin.Store.Fleet.XPub.cacheBegin'), whose pieces
-- marked the entries that it wrote. The cache is never emptied here: a
-- store that cannot say what the abandoned blocks held does not move the
-- tip. The pool, the tip and the cache change together: every marked entry gets
-- a new version and the cache is at the new tip, in the same script. The
-- answer is 'Raced' if another move of the cache is under way, or if the
-- store's was aborted.
fleetCommit ::
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  -- | the name of the store that moves the tip: without a change of the
  -- pool, it empties the pool only if it is the one store that is live
  ByteString ->
  Maybe ByteString ->
  ByteString ->
  Maybe PoolChange ->
  [ByteString] ->
  ByteString ->
  IO Moved
fleetCommit = fleetCommitTelling (\_ -> return ())

-- | 'fleetCommit', telling of each time that the move was decided what
-- that cost and, if it was not carried out, which question had another
-- answer by then ('transactTelling'): what a store says of a tip that
-- does not move, or moves slowly.
fleetCommitTelling ::
  (Attempt -> IO ()) ->
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  ByteString ->
  Maybe ByteString ->
  ByteString ->
  Maybe PoolChange ->
  [ByteString] ->
  ByteString ->
  IO Moved
fleetCommitTelling tell conn keys tsize clock store seen target known path token =
  advance tell conn keys tsize clock seen target (maybe (D.AloneNotKnowing store) D.Changing known) (path, token)

-- | Move the tip to a block and empty the pool, for a store that has both
-- the tip and the block and finds the way between them longer than it
-- goes through.
--
-- Unlike a store that does not have the old tip, it may do this with
-- other stores live. The length of the way is the same for all of them, so
-- none would ever say what the blocks did, and the tip would stay where it
-- is for good: a fleet whose stores came back together after half a day
-- away answered nothing from then on. Emptying the pool costs the
-- transactions that were in it until the stores fill it again: the
-- count of 'fleetRestarts' goes up, so that the keeper reads the mempool
-- of its node again.
fleetRestart :: Connection -> FleetKeys -> Int -> Maybe Time -> Maybe ByteString -> ByteString -> IO Moved
fleetRestart conn keys tsize clock seen target =
  advance (\_ -> return ()) conn keys tsize clock seen target D.TooLong ([], "")

-- | How many times the pool was emptied, by 'fleetRestart' or by a store
-- alone that did not have the old tip. A store that sees another number
-- than at its last turn fills the pool again, as after Redis lost its
-- data: the emptied pool is shared, so every store sees the same count
-- and any of them that can read a mempool helps.
fleetRestarts :: Connection -> FleetKeys -> IO Integer
fleetRestarts conn keys =
  maybe 0 (maybe 0 fst . C.readInteger) <$> run conn (R.get (keys.prefix <> "fleet:restarts"))

-- | A move of the tip with the pool and the cache, as one decision
-- ('Haskoin.Store.Fleet.Pool.Decide.advance'). Another store that changes
-- what the decision asked about makes it be decided again, three times at
-- most: then the move is 'Raced', and the store tries at its next turn.
advance ::
  (Attempt -> IO ()) ->
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  Maybe ByteString ->
  ByteString ->
  D.How ->
  ([ByteString], ByteString) ->
  IO Moved
advance tell conn keys tsize clock seen target how (path, token) = do
  moved <- fromMaybe Raced <$> transactTelling conn 3 tell decision
  -- carried out or not, the move of this store is over, or never held the
  -- floor ('announceCleared')
  announceCleared conn keys
  return moved
  where
    decision :: (Monad m) => Atomic m Moved
    decision = D.advance (D.poolKeys keys.prefix tsize) seen target (fromIntegral <$> clock) keys.size how path token

-- | How many times a store heard that a move of the tip ended, or that
-- marks of a move were taken out of the pool: the two things that hold
-- back a build of the cache (@Busy@) and a read
-- of an entry that a move is writing (@marked@ of @xpub.lua@).
--
-- = Why an announcement
--
-- What ends either is a write to Redis by any store of the fleet, and
-- Redis says nothing of a write to whoever waits for it. A builder or a
-- reader polled every 25 or 5 ms instead, for up to five or two seconds.
-- Each store that ends a move (@advance@, which carries out a commit and
-- a start of the pool again, and 'Haskoin.Store.Fleet.XPub.cacheAbort'),
-- or that takes marks out ('poolTakeOut'), publishes on 'clearedChannel'.
-- It costs one @PUBLISH@ to the end of a move and to each taking out of up
-- to two hundred transactions, against two hundred tries of a build that
-- each read the whole xpub from the database. The member hears it on the
-- connection on which it hears builds ('heardCleared').
--
-- = What it does not promise
--
-- An announcement can be lost, while the member's connection is down, and
-- one is not made when a move ends because its store stopped (its floor is
-- free ten seconds after its last beat), or when a read took the last
-- marks out (it takes them out with 'poolTakeOut', which announces, but a
-- decision of another kind could end them). So whoever waits for one
-- waits for at most the time that it polled for before, and looks again
-- then: an announcement makes it look sooner, never later.
newtype Cleared = Cleared (TVar Int)

-- | Nothing heard yet.
newCleared :: IO Cleared
newCleared = Cleared <$> newTVarIO 0

-- | The channel of Redis on which the end of a move is announced.
clearedChannel :: FleetKeys -> ByteString
clearedChannel keys = keys.prefix <> "fleet:cleared"

-- | An announcement was heard.
heardCleared :: Cleared -> STM ()
heardCleared (Cleared v) = modifyTVar' v (+ 1)

-- | Announce that a move ended, or that marks were taken out. A failure to
-- announce fails nothing: those that wait look again at the end of their
-- wait.
announceCleared :: Connection -> FleetKeys -> IO ()
announceCleared conn keys = void (R.runRedis conn (R.publish (clearedChannel keys) "")) `catchAny` \_ -> return ()

-- | The announcements heard so far: read before the look that may find the
-- move under way, and given to 'awaitCleared' after it.
clearedCount :: Cleared -> IO Int
clearedCount (Cleared v) = readTVarIO v

-- | Wait, up to so many microseconds, for an announcement after the count
-- read before the look; whether one came. One that came between the look
-- and this wait is counted already, and ends it at once: none is lost.
awaitCleared :: Cleared -> Int -> Int -> IO Bool
awaitCleared (Cleared v) n us =
  maybe False (const True) <$> timeout (max 0 us) (atomically (readTVar v >>= check . (> n)))

-- | What a read of the pool throws when the fleet tip is no longer the
-- block that the read answers from ('poolRead' gave 'Nothing').
--
-- It is an expected event, not a fault: every reorganisation, and every
-- block, moves the tip under the reads that are under way. Each reader
-- catches it where it reads, and gives it the meaning that it needs: a
-- request is answered again from the new tip, an offer is told to come
-- again ('Haskoin.Store.Fleet.Member.Again'), the keeper tries at its next turn,
-- and a read of one body reads again at the new tip
-- ('Haskoin.Store.Fleet.Member.memberPoolBody'). A reader that lets it
-- out of a thread that is linked to the store stops the whole store, as
-- happened on testnet4 at a reorganisation of one block.
--
-- It is here, with the read, and not with the member that throws it, so
-- that the keeper of the pool, which the member imports, can catch it.
data TipMoved = TipMoved
  deriving (Show)

instance Exception TipMoved

-- | Read from the pool as it is at a tip: given the size of a transaction
-- id, the tip that the caller answers from, what to read and its arguments,
-- as @read.lua@ takes them. 'Nothing' if the tip is another one by now.
poolRead :: Connection -> FleetKeys -> Int -> Maybe ByteString -> ByteString -> [ByteString] -> IO (Maybe [ByteString])
--
-- A read that would go by transactions that a move of the tip marked as
-- leaving takes those out first ('poolTakeOut'), and reads again: the
-- chain has them at that tip, and the pool is read as it is without them.
poolRead conn keys tsize tip what args = go (1000 :: Int)
  where
    go tries =
      run conn (evalScript readScript [] (what : keys.prefix : num tsize : maybe "" id tip : args)) >>= \case
        "ok" : rows -> return (Just rows)
        ["raced"] -> return Nothing
        "leaving" : ts
          | tries > 0 -> poolTakeOut conn keys tsize ts >> go (tries - 1)
          | otherwise -> fail "The shared mempool does not let go of what a block took out of it"
        other -> fail ("Unexpected answer of the read script: " <> show (take 1 other))

-- | Something that happened to the fleet, as every store of it tells its
-- clients.
--
-- Every store is a member of a fleet, even a fleet of one. The stores of a
-- fleet answer from one tip and one pool, and their events have to be those
-- of that tip and that pool, not what each store's own node saw: otherwise
-- a client would hear of a transaction from one server and find that the
-- next does not have it. So the script that
-- changes the pool or moves the tip appends what it did to a stream in
-- Redis, in the same step, and every store reads the stream.
data FleetEvent
  = -- | the fleet tip moved to this block, or through it
    FleetBlock !ByteString
  | -- | a transaction entered the pool
    FleetEntered !ByteString
  | -- | a transaction left the pool unconfirmed
    FleetLeft !ByteString
  deriving (Eq, Ord, Show)

-- | The place in the stream of events after the last event that there is:
-- where a store that starts listening now begins.
fleetEventsEnd :: Connection -> FleetKeys -> IO ByteString
fleetEventsEnd conn keys =
  run conn (R.sendRequest ["XREVRANGE", keys.prefix <> "fleet:events", "+", "-", "COUNT", "1"]) >>= \case
    R.MultiBulk (Just [R.MultiBulk (Just (R.Bulk (Just at) : _))]) -> return at
    _ -> return "0-0"

-- | The events after a place in the stream, each with its place, waiting
-- up to so many milliseconds for one if there is none yet, or, with 0,
-- until there is one.
--
-- A read that waits without end holds its connection until an event comes
-- or the connection ends, and the end of the connection ends the read: it
-- throws in the thread that waits (hedis's @ConnectionLost@). A Redis
-- that dies closes a Unix socket at once, and a TCP connection too when
-- its machine lives. A peer that vanishes with its machine or its network
-- is found by TCP keepalive, which hedis turns on for every connection
-- that it opens (@SO_KEEPALIVE@), at the system's timing
-- (@net.ipv4.tcp_keepalive_time@ and the two after it, which the operator
-- sets): the store states no time of its own. A Redis that is stopped
-- (@SIGSTOP@) is alive to its kernel, which answers the probes; the read
-- waits until it runs again, as any client of it would. Measured on
-- 2026-12-05 in a network namespace of its own: a server killed with
-- @SIGKILL@ ended a read within 0.2 s, by a Unix socket or by TCP; every
-- packet dropped ended it in 3 s with probes after 1 s, 1 s apart, two of
-- them, set on the socket; a server stopped left it waiting.
fleetEventsAfter :: Connection -> FleetKeys -> ByteString -> Integer -> IO [(ByteString, FleetEvent)]
fleetEventsAfter conn keys from wait =
  run conn (R.sendRequest ["XREAD", "BLOCK", num wait, "STREAMS", keys.prefix <> "fleet:events", from]) >>= \case
    R.MultiBulk (Just [R.MultiBulk (Just [_, R.MultiBulk (Just records)])]) -> return (concatMap record records)
    _ -> return []
  where
    record = \case
      R.MultiBulk (Just [R.Bulk (Just at), R.MultiBulk (Just fields)]) ->
        case (lookup "k" (pairs fields), lookup "h" (pairs fields)) of
          (Just "b", Just h) -> [(at, FleetBlock h)]
          (Just "t", Just h) -> [(at, FleetEntered h)]
          (Just "d", Just h) -> [(at, FleetLeft h)]
          _ -> []
      _ -> []
    pairs (R.Bulk (Just k) : R.Bulk (Just v) : more) = (k, v) : pairs more
    pairs _ = []

-- | The transactions of the pool, each with the outputs that it spends one
-- after the other.
poolSpends :: Connection -> FleetKeys -> IO [(ByteString, ByteString)]
poolSpends conn keys = run conn (R.hgetall (keys.prefix <> "pool:spends"))

-- | The body of a transaction of the pool.
poolBody :: Connection -> FleetKeys -> ByteString -> IO (Maybe ByteString)
poolBody conn keys t = run conn (R.hget (keys.prefix <> "pool:body") t)

scriptKeys :: FleetKeys -> [ByteString]
scriptKeys keys = [keys.tip, keys.lease, keys.recent]

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | Run Redis commands, throwing if Redis answers with an error.
run :: Connection -> Redis (Either Reply a) -> IO a
run conn f =
  R.runRedis conn f >>= \case
    Right x -> return x
    Left e -> fail ("Redis error: " <> show e)

-- | 'Haskoin.Store.Fleet.mayReport' and 'Haskoin.Store.Fleet.report' in one
-- step.
reportScript :: Script
reportScript = script $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/report.lua" >>= embedFile)
{-# NOINLINE reportScript #-}

-- | 'Haskoin.Store.Fleet.move'.
moveScript :: Script
moveScript = script $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/move.lua" >>= embedFile)
{-# NOINLINE moveScript #-}

-- | What a store reads from the pool, each read with a check that the tip
-- is the one that the store answers from.
readScript :: Script
readScript = script $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/read.lua" >>= embedFile)
{-# NOINLINE readScript #-}
