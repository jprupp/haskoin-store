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
-- of a fleet in its keys, and each change that has to be one step made
-- one.
--
-- = Why one step
--
-- The block that the tip moves to depends on every report and on the leases
-- of the others. Read and written in separate commands, each could change
-- in between: two
-- stores would both find themselves alone, or the tip would move to a block
-- that a store had just stopped reporting. Redis runs a script without
-- letting anything else in, so a rule that is a script sees one state and
-- changes it at once.
--
-- The reports, the changes to the shared mempool and the move of the tip
-- with the pool are decisions made in Haskell
-- ("Haskoin.Store.Fleet.Pool.Decide") and carried out by one script that
-- decides nothing ("Haskoin.Store.Fleet.Atomic").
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
-- The pool is in keys next to those of the tip. The keeper writes it in
-- batches ("Haskoin.Store.Fleet.Pool.Write"), and a move of the tip is a
-- decision of "Haskoin.Store.Fleet.Pool.Decide". A transaction is its id,
-- of one fixed size, and an output is the id of the transaction that made it and
-- four more bytes. Only the keeper writes the pool, one write at a time,
-- each under its tenure ('poolPut', 'poolWithdraw'). Moving the tip and
-- changing the pool for the blocks in between is one step ('fleetCommitTelling'),
-- so that no request finds a block without what it did to the pool.
--
-- A transaction comes with what it does at each address, a
-- t'Haskoin.Store.Fleet.Pool.Types.PoolEntry' for each, and with each output that holds tokens of Bitcoin Cash that
-- it makes or uses up, a t'PoolTokenOut'. The pool keeps them as
-- postings, and a balance is worked out when it is asked, at the version
-- that the request reads ("Haskoin.Store.Fleet.Pool.Layout").
-- @addresses@ and @tokenTotals@ of the tests'
-- @Haskoin.Store.Fleet.PoolSums@ say what the balances should be.
module Haskoin.Store.Fleet.Redis
  ( FleetKeys (..),
    fleetKeys,
    Moved (..),
    fleetNext,
    fleetTip,
    fleetState,

    -- * The shared mempool
    PoolChange (..),
    PoolTx (..),
    PoolEntry (..),
    PoolTokenOut (..),
    poolPut,
    poolWithdraw,
    Pin (..),
    newPin,
    newPinTelling,
    pinAt,
    pinned,
    fleetCommitTelling,
    Attempt (..),
    fleetRestart,
    fleetRestarts,
    fleetShortfall,
    FleetEvent (..),
    fleetEventsEnd,
    fleetEventsAfter,
    poolRead,
    poolIds,
    poolTouched,
    poolFolds,
    KeptFold (..),
    poolWallet,
    TipMoved (..),

    -- * The keeper
    Tenure (..),
    Lease (..),
    KeeperStatus (..),
    keeperStatus,
    keeperSay,
    keeperSaid,
    keeperRestored,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar)
import Control.Exception (Exception, throwIO)
import Control.Monad (unless, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (Get, Put, encode, get, put, runPut)
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Functor ((<&>))
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (fromMaybe, isJust)
import Database.Redis (Connection, Redis, Reply (..))
import Database.Redis qualified as R
import Haskoin (getLengthBytes, getList, putLengthBytes, putList)
import Haskoin.Store.Codec (decodeSmall, runGetSmall)
import Haskoin.Store.Database.Types (CategorySummary, MemSummary, PoolTokens)
import Haskoin.Store.Fleet (Held (..), Time, nextBlock)
import Haskoin.Store.Fleet.Atomic (Atomic)
import Haskoin.Store.Fleet.Atomic.Redis (Attempt (..), insist, transactTelling)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Layout (poolLua, poolNames)
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Fleet.Pool.Types
import Haskoin.Store.Fleet.Pool.Write qualified as W
import Haskoin.Store.Fleet.Script (Script, evalScript, script)

-- | The keys of a fleet in Redis, and the size of its blocks in bytes.
data FleetKeys = FleetKeys
  { -- | what every key of the fleet starts with
    prefix :: !ByteString,
    -- | the fleet tip: a block
    tip :: !ByteString,
    -- | a hash from each store to its recent blocks, newest first, one
    -- after the other
    recent :: !ByteString,
    -- | a hash from each store to its ballot, a
    -- t'Haskoin.Store.Fleet.Ballot':
    -- its vote on the block that the keeper holds next, and where its own
    -- newest block stands, written with each of its reports, taken or not,
    -- and the time it runs out ('Haskoin.Store.Fleet.readBallot')
    votes :: !ByteString,
    -- | bytes in a block
    size :: !Int
  }

-- | The keys of the fleet under a prefix, such as that of a
-- network, for blocks of a size.
fleetKeys :: ByteString -> Int -> FleetKeys
fleetKeys prefix size =
  FleetKeys
    { prefix,
      tip = prefix <> "fleet:tip",
      recent = prefix <> "fleet:recent",
      votes = prefix <> "fleet:votes",
      size
    }

-- | The block that the keeper holds next, with its height and the work of
-- its chain, if a keeper said one ('Haskoin.Store.Fleet.Pool.Decide.propose').
fleetNext :: Connection -> FleetKeys -> IO (Maybe (ByteString, Held))
fleetNext conn keys = (>>= nextBlock keys.size) <$> run conn (R.get (keys.prefix <> "fleet:next"))

-- | The fleet tip, if there is one.
fleetTip :: Connection -> FleetKeys -> IO (Maybe ByteString)
fleetTip conn keys = run conn (R.get keys.tip)

-- | The fleet tip, if there is one, with the word of the counter of
-- versions of the pool and the version that readers read: what a request
-- would take with them.
fleetState :: Connection -> FleetKeys -> IO (Maybe ByteString, ByteString, Integer)
fleetState conn keys =
  run conn (R.mget (keys.tip :| [n.epoch, n.published])) >>= \case
    [tip, word, published] -> return (tip, fromMaybe "" word, maybe 0 (maybe 0 fst . C.readInteger) published)
    _ -> fail "A read of the state of the fleet that did not answer three"
  where
    n = poolNames keys.prefix

-- | Put transactions in the pool, in batches
-- ('Haskoin.Store.Fleet.Pool.Write.batchSize'), each published, under
-- the keeper's tenure, given the size of a transaction id and the fleet
-- tip that they were planned at. Whether the tenure was still the
-- keeper's and the tip still that one; it stops at the first batch that
-- finds either changed (the fence of "Haskoin.Store.Fleet.Pool.Write").
poolPut :: Connection -> FleetKeys -> Int -> Tenure -> Maybe ByteString -> [PoolTx] -> IO Bool
poolPut conn keys tsize t tip txs =
  isJust <$> W.writeAll conn (poolNames keys.prefix) tsize t W.noChange {W.put = txs, W.at = W.AtTip tip}

-- | Take transactions out of the pool, with all that spends them: those
-- that left, or 'Nothing' when the tenure is not the keeper's.
poolWithdraw :: Connection -> FleetKeys -> Int -> Tenure -> [ByteString] -> IO (Maybe [ByteString])
poolWithdraw conn keys tsize t ts =
  fmap (\w -> [x | ("d", x) <- w.events])
    <$> W.writeAll conn (poolNames keys.prefix) tsize t W.noChange {W.withdraw = ts}

-- | Move the tip to a block and bring the pool there, in one step: the
-- commit of a move of the tip. Given the tip that the caller saw, the
-- block, which must be the keeper's own newest, and what the blocks in
-- between did.
--
-- What the blocks take out of the pool is written first, ahead of the
-- readers, in native transactions of Redis that a reader does not see
-- ("Haskoin.Store.Fleet.Pool.Write"); the step that moves the tip
-- publishes it. Once the tip moved, what no reader may read any more is
-- removed for good ('Haskoin.Store.Fleet.Pool.Write.cleanUp'); a move
-- that did not happen takes back what it wrote ahead
-- ('Haskoin.Store.Fleet.Pool.Write.discardAhead'). The answer is the move,
-- and how many transactions the clean-up removed.
--
-- Only the keeper moves the tip, under its tenure: another store's move
-- is 'NotKeeping', and changes nothing. A keeper that cannot say what
-- the blocks did, because it does not have the old tip, gives 'Nothing',
-- and the pool is emptied: no other store would say it instead. When the
-- way is known and too long, see 'fleetRestart'.
--
-- The last argument is the blocks that the tip moves through, oldest
-- first and the new tip last, for the events of the fleet ('FleetEvent'):
-- with none given, the new tip is the one block told.
--
-- The first argument is told of each time that the move was decided what
-- that cost and, if it was not carried out, which question had another
-- answer by then ('transactTelling'): what a store says of a tip that
-- does not move, or moves slowly.
fleetCommitTelling ::
  (Attempt -> IO ()) ->
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  Tenure ->
  Maybe ByteString ->
  ByteString ->
  Maybe PoolChange ->
  [ByteString] ->
  IO (Moved, Int)
fleetCommitTelling tell conn keys tsize clock t seen target known path = do
  moved <-
    ahead >>= \case
      Nothing -> return NotKeeping
      Just how -> advance tell conn keys clock t seen target how path
  case moved of
    MovedTo _ -> (moved,) <$> W.cleanUp conn n t
    _ -> (moved, 0) <$ W.discardAhead conn n t
  where
    n = poolNames keys.prefix
    ahead = case known of
      Nothing -> return (Just D.NotKnowing)
      Just change ->
        W.discardAhead conn n t >>= \case
          False -> return Nothing
          True ->
            W.writeAll
              conn
              n
              tsize
              t
              W.noChange {W.confirm = change.confirmed, W.spent = change.spent, W.publish = False}
              <&> fmap (kind change . \w -> D.Written {D.version = w.version, D.events = w.events})
    kind change = if change.abandons then D.Reorganising else D.Changing

-- | Move the tip to a block and empty the pool, for a store that has both
-- the tip and the block and finds the way between them longer than it
-- goes through.
--
-- The length of the way is the same for every store, so none would ever
-- say what the blocks did, and the tip would stay where it is for good,
-- waiting for a store that knew the way. Emptying the pool costs the
-- transactions that were in it until the stores fill it again: the
-- count of 'fleetRestarts' goes up, so that the keeper reads the mempool
-- of its node again.
fleetRestart :: Connection -> FleetKeys -> Maybe Time -> Tenure -> Maybe ByteString -> ByteString -> IO Moved
fleetRestart conn keys clock t seen target =
  advance (\_ -> return ()) conn keys clock t seen target D.TooLong []

-- | The keeper says how its mirror stands, under its tenure
-- ('Haskoin.Store.Fleet.Pool.Decide.say'): whether it still keeps.
keeperSay :: Connection -> FleetKeys -> Tenure -> KeeperStatus -> IO Bool
keeperSay conn keys t status = insist conn (D.say (D.poolKeys keys.prefix) t status)

-- | What the keeper says of its mirror, if a tenure runs and said
-- something ('Haskoin.Store.Fleet.Pool.Decide.keeperSaid'), by the clock of
-- Redis.
keeperSaid :: Connection -> FleetKeys -> IO (Maybe KeeperStatus)
keeperSaid conn keys = insist conn (D.keeperSaid (D.poolKeys keys.prefix) Nothing)

-- | The keeper says that its pool has taken back what the reorganisations
-- and the restarts up to these counts took out of it, under its tenure
-- ('Haskoin.Store.Fleet.Pool.Decide.sayRestored'): whether it still keeps.
keeperRestored :: Connection -> FleetKeys -> Tenure -> (Maybe Integer, Maybe Integer) -> IO Bool
keeperRestored conn keys t n = insist conn (D.sayRestored (D.poolKeys keys.prefix) t n)

-- | The counts that say whether the pool is short of what a reorganisation
-- or a restart took out of it
-- ('Haskoin.Store.Fleet.Pool.Decide.shortByReorganisation'), as Redis has them now:
-- with the word of the counter of versions that they count under: one @MGET@
-- of five keys, one round trip and one moment. A count that is absent is
-- nothing, and that of refills says by it that no keeper filled this pool.
-- A count that is no whole number is an error.
fleetShortfall :: Connection -> FleetKeys -> IO D.Shortfall
fleetShortfall conn keys =
  run conn (R.mget (fmap (keys.prefix <>) names)) >>= \case
    [reorganisations, restored, restarts, refilled, word] ->
      D.Shortfall
        <$> counted "fleet:reorganisations" reorganisations
        <*> counted "fleet:restored" restored
        <*> counted "fleet:restarts" restarts
        <*> counted "fleet:refilled" refilled
        <*> pure word
    got -> fail ("Redis answered " <> show (length got) <> " values to a read of five")
  where
    names = "fleet:reorganisations" :| ["fleet:restored", "fleet:restarts", "fleet:refilled", "pool:epoch"]

-- | The count that a key of Redis holds, nothing for a key that is not
-- there, and an error for bytes that are no whole number.
counted :: String -> Maybe ByteString -> IO (Maybe Integer)
counted _ Nothing = return Nothing
counted name (Just v) = case C.readInteger v of
  Just (n, rest) | B.null rest -> return (Just n)
  _ -> fail ("Redis holds " <> show v <> " in " <> name <> ", which is not a whole number")

-- | How many times the pool was emptied, by 'fleetRestart' or by a keeper
-- that did not have the old tip. A store that sees another number
-- than at its last turn fills the pool again: the emptied pool is shared,
-- so every store sees the same count and any of them that can read a
-- mempool helps. Nothing for a pool that was never emptied.
fleetRestarts :: Connection -> FleetKeys -> IO (Maybe Integer)
fleetRestarts conn keys =
  run conn (R.get (keys.prefix <> "fleet:restarts")) >>= counted "fleet:restarts"

-- | A move of the tip with the pool, as one decision
-- ('Haskoin.Store.Fleet.Pool.Decide.advance'), by the keeper. Another
-- store that changes what the decision asked about, as by a report, makes
-- it be decided again, three times at most: then the move is 'Raced', and
-- the keeper tries at its next turn.
advance ::
  (Attempt -> IO ()) ->
  Connection ->
  FleetKeys ->
  Maybe Time ->
  Tenure ->
  Maybe ByteString ->
  ByteString ->
  D.How ->
  [ByteString] ->
  IO Moved
advance tell conn keys clock t seen target how path =
  fromMaybe Raced <$> transactTelling conn 3 tell decision
  where
    decision :: (Monad m) => Atomic m Moved
    decision = D.advance (D.poolKeys keys.prefix) t seen target (fromIntegral <$> clock) keys.size how path

-- | What a read of the pool throws when the fleet tip is no longer the
-- block that the read answers from ('poolRead' gave 'Nothing').
--
-- It is an expected event, not a fault: every reorganisation, and every
-- block, moves the tip under the reads that are under way. Each reader
-- catches it where it reads, and gives it the meaning that it needs: a
-- request is answered again from the new tip, a put is told to come
-- again ('Haskoin.Store.Fleet.Member.Again'), the keeper tries at its next turn,
-- and a read of one body reads again at the new tip
-- ('Haskoin.Store.Fleet.Member.memberPoolBody'). A reader that lets it
-- out of a thread that is linked to the store stops the whole store.
--
-- It is here, with the read, and not with the member that throws it, so
-- that the keeper of the pool, which the member imports, can catch it.
data TipMoved = TipMoved
  deriving (Show)

instance Exception TipMoved

-- | The state of the fleet that one request answers from: the block of
-- the fleet tip, whose view of the database it reads the chain from, and
-- the version of the pool that its first read of the pool took, with the
-- word of the counter of versions (@pool:epoch@). Every later read of the
-- pool of the request is at that version
-- ("Haskoin.Store.Fleet.Pool.Layout"), so the request sees one chain and
-- one pool, whatever moves or writes come while it is answered.
--
-- The version is taken by the first read, in the script that reads, and
-- not when the request begins: the keeper publishes the tip and the
-- version together, so the version published while the tip is still the
-- block goes with it, and a request that reads nothing of the pool asks
-- Redis nothing more than before. The block alone would not do: the tip
-- can leave a block and come back to it with another pool.
data Pin = Pin
  { tip :: !ByteString,
    -- | the word and the version, once the first read took them; held
    -- by the first read while it reads, so that two reads of a request
    -- that run at once take one version
    taken :: !(MVar (Maybe (ByteString, Integer))),
    -- | told the word and the version when a read of Redis takes them,
    -- before that read gives anything back: how a store keeps the mark
    -- of the newest state that it read from Redis
    -- ("Haskoin.Store.Fleet.PoolView")
    onTake :: !((ByteString, Integer) -> IO ())
  }

-- | The state of a request that answers from a block, before its first
-- read of the pool.
newPin :: ByteString -> IO Pin
newPin tip = newPinTelling tip (\_ -> return ())

-- | The state of a request that answers from a block, before its first
-- read of the pool, which tells an action of the word and the version
-- that it takes.
newPinTelling :: ByteString -> ((ByteString, Integer) -> IO ()) -> IO Pin
newPinTelling tip told = Pin tip <$> newMVar Nothing <*> pure told

-- | The state of a request that answers from a block and a version of the
-- pool that it already has: from the view of the pool that the store
-- keeps in memory ("Haskoin.Store.Fleet.PoolView").
pinAt :: ByteString -> (ByteString, Integer) -> IO Pin
pinAt tip state = Pin tip <$> newMVar (Just state) <*> pure (\_ -> return ())

-- | The arguments that name the state of a request to a script that reads
-- the pool (@pool.pin@ of @pool.lua@), given to an action that reads, and
-- the version kept from the first part of its answer, @{\'ok\', word,
-- version}@, the first time; the other part is the result. A first part
-- @{\'raced\'}@ or @{\'gone\'}@ throws v'TipMoved', and the request is
-- answered again from the state of now.
pinned :: Pin -> ([ByteString] -> IO ([ByteString], a)) -> IO a
pinned p act =
  readMVar p.taken >>= \case
    Just taken -> act (pinArgs p.tip (Just taken)) >>= result
    Nothing -> modifyMVar p.taken $ \case
      Just taken -> (Just taken,) <$> (act (pinArgs p.tip (Just taken)) >>= result)
      Nothing ->
        act (pinArgs p.tip Nothing) >>= \case
          (["ok", word, version], a)
            | Just (v, "") <- C.readInteger version -> p.onTake (word, v) >> return (Just (word, v), a)
          answer -> (Nothing,) <$> result answer
  where
    result (state, a) = case state of
      ["ok", _, _] -> return a
      ["raced"] -> throwIO TipMoved
      ["gone"] -> throwIO TipMoved
      other -> fail ("Unexpected answer of a read of the pool: " <> show (take 1 other))

-- | The three arguments of a state: the block, and the word and the
-- version, or two empty ones before the first read.
pinArgs :: ByteString -> Maybe (ByteString, Integer) -> [ByteString]
pinArgs tip = \case
  Just (word, v) -> [tip, word, num v]
  Nothing -> [tip, "", ""]

-- | Read from the pool at the version of the state of a request, given the
-- size of a transaction id, what to read and its arguments, as @read.lua@
-- takes them; it throws v'TipMoved' if that state cannot be read any more
-- (@pinned@).
--
-- A request reads every part of the pool at the one version, so its
-- answer is of one chain and one pool: a balance and a list of
-- transactions agree, and an output is never listed with the transaction
-- that spends it.
poolRead :: Connection -> FleetKeys -> Int -> Pin -> ByteString -> [ByteString] -> IO [ByteString]
poolRead conn keys tsize p what args =
  pinned p $ \state ->
    splitAt 3 <$> run conn (evalScript readScript [] (what : keys.prefix : num tsize : state <> args))

-- | The ids of every transaction of the pool at the version of the state
-- of a request, in the order of their bytes, given the size of an id and
-- how many to read in one call: what the mirror of the keeper sets against
-- its node's mempool ("Haskoin.Store.Mirror.Run"). It throws v'TipMoved'
-- if that state cannot be read any more (@pinned@).
--
-- One call of @read.lua@ holds Redis for as long as it runs, and serves
-- nobody else meanwhile: a call for each piece, each from the id after
-- the last of the one before, holds it for a piece at a time. The pin
-- makes the pieces one version of the pool, whatever the keeper writes
-- between them. Only the ids are read, never a record.
poolIds :: Connection -> FleetKeys -> Int -> Pin -> Int -> IO [ByteString]
poolIds conn keys tsize p piece
  | piece < 1 = error ("A piece of the ids of the pool must hold one id at least, not " <> show piece)
  | otherwise = go ""
  where
    go from = do
      ids <- poolRead conn keys tsize p "after" [from, num piece]
      case reverse ids of
        final : _ | length ids >= piece -> (ids <>) <$> go final
        _ -> return ids

-- | Which of some addresses may have a posting at the version of the state
-- of a request, in their order, given the size of a transaction id: those
-- of the pool's set of addresses, which lacks none that has one. Many at a
-- time, for a call holds Redis for as long as it runs. It throws
-- v'TipMoved' if that state cannot be read any more (@pinned@).
poolTouched :: Connection -> FleetKeys -> Int -> Pin -> [ByteString] -> IO [Bool]
poolTouched _ _ _ _ [] = return []
poolTouched conn keys tsize p as = do
  let (these, more) = splitAt 4000 as
  rows <- poolRead conn keys tsize p "touched" these
  unless (length rows == length these) $
    throwIO (userError "Not one answer of the pool for each address")
  (map (== "1") rows <>) <$> poolTouched conn keys tsize p more

-- | Folds of the postings of some addresses (@a@) or categories (@c@) at
-- the version of the state of a request, in their order, by a fold named
-- by a letter ('Haskoin.Store.Fleet.Pool.Layout.memoFolds'), given the
-- size of a transaction id and how many postings a fold must read to be
-- kept.
--
-- A fold kept under the version of the last change of its address or
-- category is read as it is ("Haskoin.Store.Fleet.Pool.Layout", "Folds
-- kept once for each change"). Otherwise the postings are read and folded
-- here, and a fold of many postings, read at or above the version of the
-- last change, is kept for the next readers, after the answer is made:
-- one write for each change, which the readers of a busy address share.
--
-- The script answers only for the addresses that have a posting, each
-- with its place among those asked; the fold of no postings, worked out
-- once, is the answer for the others, and is never kept.
poolFolds ::
  (KeptFold r) =>
  Connection ->
  FleetKeys ->
  Int ->
  Pin ->
  Int ->
  ByteString ->
  ByteString ->
  ([L.Posting] -> r) ->
  [ByteString] ->
  IO [r]
poolFolds _ _ _ _ _ _ _ _ [] = return []
poolFolds conn keys tsize p above kind fold f ks = do
  rows <- poolRead conn keys tsize p "sums" (kind : fold : ks)
  answers <- each rows
  let empty = f []
      results = fill 0 ks answers
      -- an answer out of its place is a fault of the script, never a gap
      fill _ [] [] = []
      fill _ [] _ = misplaced
      fill n (_ : more) ((m, r) : rest)
        | m == n = r : fill (n + 1) more rest
        | m < n = misplaced
      fill n (_ : more) rest = Right ("", 0, empty) : fill (n + 1) more rest
      misplaced = error "An answer of the folds of the pool that is out of its place"
  let kept =
        concat
          [ [kind <> key, last', fold <> kind <> key, runPut (putFold r)]
          | not (B.null fold),
            (key, Right (last', n, r)) <- zip ks results,
            not (B.null last'),
            n >= above
          ]
  unless (null kept) $
    void (run conn (evalScript readScript [] ("remember" : keys.prefix : num tsize : kept)) :: IO [ByteString])
  return (map (either id (\(_, _, r) -> r)) results)
  where
    each (place : "=" : bytes : rest)
      | Just (m, "") <- C.readInt place = case runGetSmall getFold bytes of
          Right r -> ((m, Left r) :) <$> each rest
          Left e -> throwIO (userError ("A kept fold of the pool that does not read: " <> e))
    each (place : last' : count : rest)
      | Just (m, "") <- C.readInt place,
        Just (n, "") <- C.readInt count = do
          let (these, after) = splitAt n rest
          ps <- mapM posting these
          ((m, Right (last', n, f ps)) :) <$> each after
    each [] = return []
    each _ = throwIO (userError "Not an answer of the folds of the pool")
    posting m = either (throwIO . userError) return (readPosting tsize m)
    readPosting = if kind == "c" then L.readCategoryPosting else L.readAddressPosting

-- | A fold that 'poolFolds' keeps in Redis, in the bytes that every version
-- of the store reads and writes: the stores of a fleet are not all of one
-- version while it is deployed. Every count and length is 64 bits with its
-- high byte first.
class KeptFold r where
  putFold :: r -> Put ()
  getFold :: Get r

instance KeptFold (Maybe MemSummary) where
  putFold = put
  getFold = get

instance KeptFold (Maybe CategorySummary) where
  putFold = put
  getFold = get

-- | Tokens by category or by address ('L.tokenTotals'): how many there are,
-- then each name behind its length and its totals.
instance KeptFold [(ByteString, PoolTokens)] where
  putFold = putList (\(name, tokens) -> putLengthBytes name >> put tokens)
  getFold = getList ((,) <$> getLengthBytes <*> get)

-- | Read two of a wallet ("Haskoin.Store.XPub.Tree"): for each of some
-- addresses, at the version of the state of a request, in their order,
-- what the pool does at it and its newest postings, at most so many (all
-- for 0), newest first; given the size of a transaction id. One call of
-- @read.lua@ (@ranges@) for all of them: the summary of an address is its
-- kept fold if there is one, with its newest postings beside it, and
-- otherwise the fold of all its postings, which the call gives. An
-- address that the pool never touched is not answered: no summary and no
-- posting. A fold of many postings read here is kept for the next
-- readers, as 'poolFolds' keeps it, in a call after the answer. With no
-- address, the call is made only if the request has not taken its version
-- of the pool yet: it takes it, so that the reads that follow see the pool
-- as the read of the wallet did.
poolWallet ::
  Connection -> FleetKeys -> Int -> Pin -> Int -> [ByteString] -> IO [(Maybe MemSummary, [L.Posting])]
poolWallet conn keys tsize p many [] =
  readMVar p.taken >>= \case
    Just _ -> return []
    Nothing -> [] <$ poolRead conn keys tsize p "ranges" ["s", num many]
poolWallet conn keys tsize p many as = do
  rows <- poolRead conn keys tsize p "ranges" ("s" : num many : as)
  answers <- each rows
  let results = fill (0 :: Int) as answers
      fill _ [] [] = []
      fill _ [] _ = misplaced
      fill n (_ : more) ((m, r) : rest)
        | m == n = r : fill (n + 1) more rest
        | m < n = misplaced
      fill n (_ : more) rest = Right ("", 0, []) : fill (n + 1) more rest
      misplaced = error "An answer of read two of the pool that is out of its place"
      kept =
        concat
          [ ["a" <> a, last', "sa" <> a, encode (L.summarise ps)]
          | (a, Right (last', n, ps)) <- zip as results,
            not (B.null last'),
            n >= L.memoAbove
          ]
  unless (null kept) $
    void (run conn (evalScript readScript [] ("remember" : keys.prefix : num tsize : kept)) :: IO [ByteString])
  return
    [ case r of
        Left (s, ps) -> (s, ps)
        Right (_, _, ps) -> (L.summarise ps, newest ps)
    | r <- results
    ]
  where
    newest ps = if many > 0 then take many ps else ps
    each (place : "=" : bytes : count : rest)
      | Just (m, "") <- C.readInt place,
        Just (n, "") <- C.readInt count = do
          s <-
            either
              (throwIO . userError . ("A kept fold of the pool that does not read: " <>))
              return
              (decodeSmall bytes)
          let (these, after) = splitAt n rest
          ps <- mapM posting these
          ((m, Left (s, ps)) :) <$> each after
    each (place : last' : count : rest)
      | Just (m, "") <- C.readInt place,
        Just (n, "") <- C.readInt count = do
          let (these, after) = splitAt n rest
          ps <- mapM posting these
          ((m, Right (last', n, ps)) :) <$> each after
    each [] = return []
    each _ = throwIO (userError "Not an answer of read two of the pool")
    posting m = either (throwIO . userError) return (L.readAddressPosting tsize m)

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
-- waits until it runs again, as any client of it would.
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

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | Run Redis commands, throwing if Redis answers with an error.
run :: Connection -> Redis (Either Reply a) -> IO a
run conn f =
  R.runRedis conn f >>= \case
    Right x -> return x
    Left e -> fail ("Redis error: " <> show e)

-- | What a store reads from the pool, each read with a check that the tip
-- is the one that the store answers from.
readScript :: Script
readScript = script (poolLua <> $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/read.lua" >>= embedFile))
{-# NOINLINE readScript #-}
