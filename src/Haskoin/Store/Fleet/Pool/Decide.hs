-- |
-- Module      : Haskoin.Store.Fleet.Pool.Decide
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The decisions of "Haskoin.Store.Fleet.Atomic" that go with the shared
-- mempool of a fleet: who keeps it (the tenure: 'hold', 'release',
-- 'fenced'), what the keeper says of its mirror and of its next block
-- ('say', 'propose'), what the pool took back after a reorganisation
-- or a restart ('sayRestored', t'Shortfall'), the double-spend proofs ('prove'), the
-- move of the tip with the cache of extended public keys ('advance').
--
-- = What is not here
--
-- The transactions of the pool are written by
-- "Haskoin.Store.Fleet.Pool.Write", in native transactions of Redis, and
-- laid out as "Haskoin.Store.Fleet.Pool.Layout" says. A move of the tip
-- publishes what the keeper wrote ahead for it, in the step that moves
-- the tip, and empties the pool when the way is not known. Until 3.0.0
-- every put, withdrawal and move was a decision here, which kept a sum
-- for each address and each category and the lists of every cached key
-- up to date, thirty writes or more for each transaction.
--
-- = Why decisions
--
-- A decision is made in Haskell from what Redis says, and carried out
-- only if Redis still says the same, by a script that decides nothing
-- ("Haskoin.Store.Fleet.Atomic"): the rules are written once, and tested
-- state by state against a Redis that runs the script. One Lua script
-- that held the rules was rejected: a script that fails after its first
-- write leaves the pool half changed.
module Haskoin.Store.Fleet.Pool.Decide
  ( Keys (..),
    poolKeys,
    entryTxs,
    entryOuts,
    entryKey,
    entryOval,
    entryMeta,
    moveStamp,
    floorHeld,
    report,
    turn,
    Turned (..),
    hold,
    release,
    fenced,
    keeperSaid,
    propose,
    say,
    sayRestored,
    Shortfall (..),
    shortByReorganisation,
    shortByRestart,
    prove,
    How (..),
    Written (..),
    advance,
    keeperBlock,
  )
where

import Control.Monad (forM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing, listToMaybe, mapMaybe)
import Data.Set qualified as Set
import Haskoin.Store.Fleet
  ( Ballot (..),
    Held,
    Vote,
    ballotValue,
    castBallot,
    nextBlock,
    nextValue,
    readBallot,
    stepsDown,
  )
import Haskoin.Store.Fleet.Atomic.Keys
import Haskoin.Store.Fleet.Pool.Layout (poolNames, readableTips)
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Fleet.Pool.Types

-- | The keys of the pool and of what goes with it, under the prefix of a
-- fleet, each with the kind of what it holds. A family is the start of a
-- key for each address, category or transaction.
data Keys = Keys
  { prefix :: !ByteString,
    tip :: !(K 'Text),
    -- | how many times the tip moved
    moves :: !(K 'Number),
    -- | how many times the pool was emptied
    restarts :: !(K 'Number),
    -- | how many moves of the tip abandoned blocks and took out of the pool
    -- what spent from them ('advance'): never set back
    reorganisations :: !(K 'Number),
    -- | how many of them the pool has taken back from since: the count of
    -- reorganisations that the keeper read before a whole reading of its
    -- node's mempool that it then took in ('sayRestored'). The pool is
    -- short of what a reorganisation took out while it is below
    -- @reorganisations@ ('shortByReorganisation')
    restored :: !(K 'Number),
    -- | the same for @restarts@: the count of restarts that the keeper
    -- read before a whole reading that it then took in. Absent until a
    -- keeper first said it, as in a Redis that is new or lost its data,
    -- whose pool no keeper has filled yet ('shortByRestart')
    refilled :: !(K 'Number),
    -- | until when each store is live
    lease :: !(K 'Counts),
    -- | the recent blocks of each store, newest first
    recent :: !(K 'Hash),
    -- | the ballot of each store: the time it runs out, a colon, and
    -- 'Haskoin.Store.Fleet.ballotValue' ('report')
    votes :: !(K 'Hash),
    -- | the tenure of the keeper of the pool
    -- (@Tenure@ of "Haskoin.Store.Fleet.Pool.Types"), which every
    -- write of the keeper asks for ('fenced')
    tenure :: !(K 'Text),
    -- | until when the keeper's tenure runs, by the clock of Redis
    tenureEnds :: !(K 'Number),
    -- | the block that the keeper holds next, its hash and then its
    -- height and work ('Haskoin.Store.Fleet.nextValue', 'propose'): what
    -- every store votes on in its report. It stays when the keeper steps
    -- down or stops, until the next keeper says its own
    next :: !(K 'Text),
    -- | what the keeper says of its mirror (the type t'KeeperStatus'), by
    -- its tenure: only the word of the tenure that runs counts ('keeperSaid')
    mirror :: !(K 'Hash),
    -- | the double-spend proofs of Bitcoin Cash Node, by their ids, and
    -- the id of the proof of each transaction ("Haskoin.Store.Fleet.Proofs")
    proofs :: !(K 'Hash),
    proofTx :: !(K 'Hash),
    events :: !(K 'Stream),
    -- | the counter of the keeper's writes to the pool
    -- ("Haskoin.Store.Fleet.Pool.Write"): no emptying sets it back, so
    -- that a version names one state of the pool
    ver :: !(K 'Number),
    -- | the version that readers read, which a move publishes
    published :: !(K 'Number),
    -- | the lowest version that a reader may read
    floor :: !(K 'Number),
    -- | the versions at which the last tips began, newest first
    tips :: !(K 'Text),
    -- | the word of the counter of versions: the tenure that first
    -- counted, which stays until Redis loses its data
    epoch :: !(K 'Text),
    -- | the keys that hold the transactions of the pool
    -- ("Haskoin.Store.Fleet.Pool.Layout"), which an emptying deletes
    held :: ![K 'Text],
    -- | the place of the tip that the cache of extended public keys is at
    xtip :: !(K 'Text),
    -- | the move of the cache that is under way: its token
    moving :: !(K 'Text),
    -- | when the store that makes that move last said that it is at it
    beat :: !(K 'Number),
    -- | the entries of the cache that the move changed
    marked :: !(K 'Group),
    -- | the cached keys that have each address
    watchers :: !(Family 'Group)
  }

-- | The keys under a prefix.
poolKeys :: ByteString -> Keys
poolKeys p =
  Keys
    { prefix = p,
      tip = named (p <> "fleet:tip"),
      moves = named (p <> "fleet:moves"),
      restarts = named (p <> "fleet:restarts"),
      reorganisations = named (p <> "fleet:reorganisations"),
      restored = named (p <> "fleet:restored"),
      refilled = named (p <> "fleet:refilled"),
      lease = named (p <> "fleet:lease"),
      recent = named (p <> "fleet:recent"),
      votes = named (p <> "fleet:votes"),
      tenure = named (p <> "fleet:tenure"),
      tenureEnds = named (p <> "fleet:tenure-ends"),
      next = named (p <> "fleet:next"),
      mirror = named (p <> "fleet:says"),
      proofs = named (p <> "fleet:dsproofs"),
      proofTx = named (p <> "fleet:dsproof-tx"),
      events = named (p <> "fleet:events"),
      ver = named n.ver,
      published = named n.published,
      floor = named n.floor,
      tips = named n.tips,
      epoch = named n.epoch,
      held = map named [n.tx, n.life, n.addr, n.cat, n.spent, n.time, n.ids, n.addrs, n.died, n.changed, n.memo],
      xtip = cached "tip",
      moving = cached "moving",
      beat = cached "beat",
      marked = cached "marked",
      watchers = cachedFamily "of:"
    }
  where
    n = poolNames p
    -- A key of an area has what follows the start of the area in its
    -- name, and nothing of the rest of Redis.
    cached :: ByteString -> K kind
    cached = inArea (cacheArea p)
    cachedFamily :: ByteString -> Family kind
    cachedFamily = inAreaFamily (cacheArea p)

-- | The two lists of the entry of a cached key: its transactions and its
-- unspent outputs in the chain. What the pool adds is read with them, at
-- the version of the request (@xpub.lua@).
entryTxs, entryOuts :: Keys -> ByteString -> K 'Sorted
entryTxs k i = entryKey k (i <> ":txs")
entryOuts k i = entryKey k (i <> ":outs")

-- | What the entry of a cached key keeps for each of its outputs in the
-- chain, by the output: the amount, the address and the script, so that a
-- list of unspent outputs needs no other read.
entryOval :: Keys -> ByteString -> K 'Hash
entryOval k i = entryKey k (i <> ":oval")

-- | The numbers of the entry of a cached key. Among them is its version,
-- which each change of its part of the chain sets anew: a request that
-- read the entry at an older version reads it again.
entryMeta :: Keys -> ByteString -> K 'Counts
entryMeta k i = entryKey k (i <> ":meta")

-- | The version that a move of the tip gives the entries that it changed,
-- from the count of the moves before it: 2^61 and the count, which no
-- other move has.
--
-- A version says one thing: that the entry is not what a request read
-- before. Readers compare it and never order it (@xpub.lua@), so it need
-- only differ from every other version of the entry. The versions of a
-- build are random numbers from 2^62
-- ('Haskoin.Store.Fleet.XPub.Decide.changeStamp'), and no move is one of
-- those.
--
-- The versions came from a counter in Redis that every change read and
-- raised. So every build of an entry depended on a key that every other
-- build wrote, and of the builds that ran at once all but one were
-- refused and made again. A build of a large key, which is written in
-- many steps, lost a step five times running and was given up.
moveStamp :: Integer -> Integer
moveStamp count = 2 ^ (61 :: Int) + count

-- | A key of an entry of the cache, by what follows the start of the
-- entries in its name.
entryKey :: Keys -> ByteString -> K kind
entryKey k rest = inArea (cacheArea k.prefix) ("e:" <> rest)

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | Tell every store of the fleet that something happened: @t@ and a
-- transaction that entered the pool, @d@ and one that left it
-- unconfirmed. The events go in a stream, with the change, so that every
-- store serves the same events in the same order.
emit :: (Monad m) => Keys -> ByteString -> ByteString -> Atomic m ()
emit k kind what = xadd k.events 10000 [("k", kind), ("h", what)]

-- | Whether a store has the floor: it began a move of the tip
-- ('Haskoin.Store.Fleet.XPub.Decide.begin'), and said in the last ten
-- seconds that it is at it ('Haskoin.Store.Fleet.XPub.Decide.beat').
--
-- A move of the tip is one decision that reads what tens of thousands of
-- questions say, over seconds, and is carried out only if every answer
-- still holds. Entries of the cache of extended public keys are built
-- several times a second by every store, and each build changes some of
-- those answers: left to themselves, builds would have every move
-- refused, and the tip would never move. So the builders give way while a
-- store has the floor ("Haskoin.Store.Fleet.XPub.Decide"), and are tried
-- again. The keeper's own writes to the pool need no floor: it makes them
-- one after the other, never during its move.
--
-- The floor is the store's for as long as it says so, and not for ten
-- seconds from when it took it: the move over a block of Bitcoin was
-- decided in more than ten seconds on a server, lost the floor before it
-- was carried out, and was refused at every turn. What the store says is
-- written to a key of its own, which the move does not read, so that
-- saying it changes no answer of the move.
--
-- Giving way for no reason costs a moment, and the clock can only do
-- that: a move that looks under way and has just gone quiet. A move that
-- has gone quiet at the clock of this decision has still gone quiet when
-- the decision is carried out, if its store said nothing since, which the
-- script checks.
floorHeld :: (Monad m) => Keys -> Atomic m Bool
floorHeld k =
  get k.moving >>= \case
    Nothing -> return False
    Just _ -> do
      now <- clock
      said <- getNumber k.beat
      return (now - said <= 10000)

-------------------------------------------------------------------------------
-- The keeper
-------------------------------------------------------------------------------

-- | Note a store's report: its recent blocks, its ballot, and its lease,
-- which runs while it reports. Given the store's name, the length of a
-- lease in milliseconds, the time in milliseconds or 'Nothing' for the
-- clock of Redis, the store's recent blocks, newest first, each as hashes
-- one after the other, and its ballot
-- ('Haskoin.Store.Fleet.ballotValue'), if it has one.
--
-- Every report is taken, whatever views the store has: a store that lacks
-- the tip's block holds its requests until it has it
-- ('Haskoin.Store.Fleet.Member.memberAwaitTip'), and a keeper that lacks
-- it can still move the tip, over a way that it does not know
-- ('Haskoin.Store.Fleet.Member.wayBetween'). A rule that refused such a
-- report, and with it the keeping, was rejected: in a fleet of three, a keeper
-- on the old branch of a reorganisation that its node never leaves is
-- outnumbered, and the two stores on the new branch, refused, could never
-- take the keeping, so nothing moved again (the checker of @docs\/keeper.md@
-- found it). A ballot is kept as the time it runs out, a colon, and what
-- the store gave; a store that gives none has its old one taken away.
-- Leases and ballots that ran out are forgotten, and so are the recent
-- blocks of a store that has neither.
report ::
  (Monad m) =>
  Keys ->
  ByteString ->
  Integer ->
  Maybe Integer ->
  ByteString ->
  Maybe ByteString ->
  Atomic m ()
report k store lease given recent ballot = do
  now <- maybe clock return given
  noteReport k store lease now recent
  writeBallot k store lease now ballot

-- | The part of a report that comes before its ballot: forget what ran
-- out, write the recent blocks, and renew the lease.
noteReport :: (Monad m) => Keys -> ByteString -> Integer -> Integer -> ByteString -> Atomic m ()
noteReport k store lease now recent = do
  leases <- hcountFields k.lease
  live <- hfieldsAbove k.lease now
  votes <- hgetall k.votes
  recents <- hgetall k.recent
  let running v = maybe False ((> now) . fst) (C.readInteger (C.takeWhile (/= ':') v))
      counted = Map.keysSet (Map.filter running votes)
      stays s = Set.member s counted || Set.member s live
  forM_ (Set.toList (leases `Set.difference` live)) (hdelCount k.lease)
  forM_ (Map.keys votes) $ \s -> unless (Set.member s counted) (hdel k.votes s)
  forM_ (Map.keys recents) $ \s -> unless (stays s) (hdel k.recent s)
  hset k.recent store recent
  hsetNumber k.lease store (now + lease)

-- | Write a store's ballot, which runs for a lease, or take its old one
-- away if it gives none.
writeBallot :: (Monad m) => Keys -> ByteString -> Integer -> Integer -> Maybe ByteString -> Atomic m ()
writeBallot k store lease now = \case
  Nothing -> hdel k.votes store
  Just b -> hset k.votes store (num (now + lease) <> ":" <> b)

-- | What a store's turn decided ('turn').
data Turned = Turned
  { -- | what became of the keeping
    lease :: !Lease,
    -- | the store's ballot: the keeper's next block, the store's vote on
    -- it, and whether the store is close to it, if a keeper said a block
    -- and the store said where its newest block stands
    standing :: !(Maybe (ByteString, Vote, Bool))
  }
  deriving (Eq, Show)

-- | A store's turn, in one step: its report ('report'), the keeping
-- ('hold'), the block that the keeper holds next ('propose'), and the
-- store's ballot on that block ('Haskoin.Store.Fleet.castBallot'). Given
-- the store's name, the length of a lease, the time or 'Nothing' for the
-- clock of Redis, the size of a block hash, the store's recent blocks (as
-- for 'report'), the tenure that it holds, if any, a word drawn at
-- random for a new one, its node's best block and where it stands, if its
-- node said one, where the store's own newest block stands, if its node
-- said, and the next block that the store read before the turn with
-- whether its main chain has it.
--
-- One step and not four, because each of the four reads what the others
-- write, and every order of them with the steps of other stores in
-- between was a race: a store took the keeping after another keeper had
-- moved the tip past what its report said, and a ballot
-- was cast on a block that had changed. In one step, the keeping is taken
-- on the tip of the moment, the keeper's block is said in the step that
-- gives it the keeping, and the ballot is on the next block of the moment.
-- The machine of the keeping and its checker are in @docs\/keeper.md@.
-- The vote on a next block other than the one that the store read is told
-- by the store's recent blocks, as the rules read a ballot cast on another
-- block ('Haskoin.Store.Fleet.stepsDown').
turn ::
  (Monad m) =>
  Keys ->
  ByteString ->
  Integer ->
  Maybe Integer ->
  Int ->
  ByteString ->
  Maybe Tenure ->
  ByteString ->
  Maybe (ByteString, Held) ->
  Maybe Held ->
  Maybe (ByteString, Bool) ->
  Atomic m Turned
turn k store lease given bsize recent mine fresh best newest seen = do
  now <- maybe clock return given
  noteReport k store lease now recent
  l <- hold k store mine fresh lease (Just now) bsize best
  case (l, best) of
    (Renewed, Just (b, h)) | Just t <- mine -> void (propose k t (nextValue b h))
    (TakenAnew t, Just (b, h)) -> void (propose k t (nextValue b h))
    _ -> return ()
  next <- (>>= nextBlock bsize) <$> get k.next
  let keeps = case l of
        Renewed -> True
        TakenAnew _ -> True
        _ -> False
      onMain nb = case seen of
        Just (sb, yes) | sb == nb -> yes
        _ -> nb `elem` pieces bsize recent
      standing = do
        mine' <- newest
        (nb, nh) <- next
        return (castBallot keeps mine' (nb, nh, onMain nb))
      ballot = ballotValue ((\(b, v, _) -> (b, v)) <$> standing) <$> newest
  writeBallot k store lease now ballot
  return
    Turned
      { lease = l,
        standing
      }

-- | Take the keeping of the pool, renew it, or give it up, for a store of
-- this name that holds this tenure or none, given a word that it drew at
-- random, the length of a lease in milliseconds, the time in milliseconds
-- or 'Nothing' for the clock of Redis, the size of a block hash, and the
-- store's node's best block and where it stands, if its node said one.
--
-- The keeper that names the tenure that runs renews it, unless it must
-- step down ('Haskoin.Store.Fleet.stepsDown', on its node's best block,
-- or on the block that it said last if its node said none, by the other
-- stores' ballots): then it gives the keeping up, as 'release' does, and
-- hears why ('SteppedDown'). When no tenure runs (there was none, the
-- last ran out, or its store gave it up or stepped down), a store takes it
-- only if the same rule would not make it step down at once, and hears
-- otherwise that it may not ('Declined'); a store whose node said no block
-- takes it only when no other store's ballot runs, as in a fleet of one.
-- The new tenure is the name and the word, and it runs for a lease. Any
-- other store is told that another has it. All of it is one
-- decision: the ballots that it reads are those of the moment it is
-- carried out, so two stores never both take the keeping, and a store
-- never takes it on ballots that changed before the step.
--
-- A renewal writes only when the tenure ends, which no write of the
-- keeper asks ('fenced'): renewing never makes a write of the keeper be
-- decided again.
--
-- A new tenure is the one event of a change of keeper ('TakenAnew'): the
-- store that takes it starts its keeping there
-- ('Haskoin.Store.Fleet.Member.keepingBegins').
hold ::
  (Monad m) =>
  Keys ->
  ByteString ->
  Maybe Tenure ->
  ByteString ->
  Integer ->
  Maybe Integer ->
  Int ->
  Maybe (ByteString, Held) ->
  Atomic m Lease
hold k name mine fresh lease given bsize best = do
  now <- maybe clock return given
  current <- get k.tenure
  ends <- getNumber k.tenureEnds
  case current of
    Just t
      | ends > now,
        Just t == fmap (.word) mine -> do
          ballots <- readBallots now
          -- the block that the keeper's node has now: the ballots cast on
          -- the one it held before say nothing of it, and a keeper whose
          -- node moved on is not judged by a block it left. Without word
          -- from its node, the block that it said last
          said <- (>>= nextBlock bsize) <$> get k.next
          let held = maybe said Just best
              others = [b | (s, b) <- ballots, s /= name]
          case held >>= \(block, next) -> stepsDown (fromInteger now) block next others of
            Just why -> SteppedDown why <$ giveUp
            Nothing -> Renewed <$ setNumber k.tenureEnds (now + lease)
      | ends > now -> return NotHeld
    _ -> do
      ballots <- readBallots now
      let others = [b | (s, b) <- ballots, s /= name]
          mayTake (block, next) = isNothing (stepsDown (fromInteger now) block next others)
      if not (maybe (null others) mayTake best)
        then return Declined
        else do
          let t = name <> ":" <> fresh
          set k.tenure t
          setNumber k.tenureEnds (now + lease)
          -- what the last keeper said is its own, and says nothing of this one
          del k.mirror
          del k.next
          return (TakenAnew (Tenure t))
  where
    -- the block that it held next stays, until another store takes the
    -- keeping ('propose')
    giveUp = del k.tenure >> del k.tenureEnds >> del k.mirror
    -- each store's ballot with its recent blocks; one that does not read
    -- is a fault of the store that wrote it
    readBallots now = do
      votes <- hgetall k.votes
      recents <- hgetall k.recent
      return
        [ (s, (ballot, maybe [] (pieces bsize) (Map.lookup s recents)))
        | (s, v) <- Map.toList votes,
          let ballot = fromMaybe (unreadable s v) (readBallot v),
          ballot.expires > fromInteger now
        ]
    unreadable s v = error ("A ballot that does not read, of " <> show s <> ": " <> show v)

-- | Give the keeping up, if this tenure has it: the next store to ask takes
-- it at once. Whether it had it. The block that it held next stays
-- ('propose').
release :: (Monad m) => Keys -> Tenure -> Atomic m Bool
release k t = do
  current <- get k.tenure
  if current == Just t.word
    then True <$ (del k.tenure >> del k.tenureEnds >> del k.mirror)
    else return False

-- | The keeper says which block it holds next, under its tenure: the
-- best block of its node, its hash followed by its height and the work of
-- its chain ('Haskoin.Store.Fleet.Redis.nextValue'). Every store votes on
-- it in its report: whether its own chain has it, is behind it, or follows
-- another branch of at least as much work
-- (@Vote@ of "Haskoin.Store.Fleet"). Whether the keeper still had the
-- keeping.
--
-- A new tenure takes the block of the last one away ('hold'): what a
-- keeper that stopped held says nothing of what the next one holds. A
-- tenure that ends leaves it, by any way it ends: stepped down, given up
-- ('release'), or run out. Until another store keeps, the stores go on
-- voting on the last keeper's block, so that one on another branch stays
-- in conflict, and unwell, rather than well and waiting for a tip block
-- that its node will never take; the stores on the last keeper's branch
-- go on answering from the last tip.
propose :: (Monad m) => Keys -> Tenure -> ByteString -> Atomic m Bool
propose k t block = do
  ok <- fenced k t
  when ok $ do
    was <- get k.next
    unless (was == Just block) (set k.next block)
  return ok

-- | Whether this tenure is the keeper's: every write of the keeper asks it,
-- in the decision that writes, so that the answer and the writes are of
-- one moment. A keeper that stalled past its lease while another store
-- took the keeping finds another tenure, and writes nothing.
--
-- It asks which tenure there is, and not whether it still runs: a tenure
-- that ran out with nobody after it harms nobody by writing, and asking
-- the clock would make every write wait for a round trip more. The store
-- that takes the keeping after it writes a tenure of its own, which ends
-- the old one's writes at once.
fenced :: (Monad m) => Keys -> Tenure -> Atomic m Bool
fenced k t = (== Just t.word) <$> get k.tenure

-- | What the keeper says of its mirror, if a tenure runs and has said
-- something, given the time in milliseconds or 'Nothing' for the clock of
-- Redis.
keeperSaid :: (Monad m) => Keys -> Maybe Integer -> Atomic m (Maybe KeeperStatus)
keeperSaid k given = do
  now <- maybe clock return given
  current <- get k.tenure
  ends <- getNumber k.tenureEnds
  case current of
    Just t | ends > now -> (>>= readKeeperStatus) <$> hget k.mirror t
    _ -> return Nothing

-- | The keeper says how its mirror stands, under its tenure: whether it
-- still had it.
say :: (Monad m) => Keys -> Tenure -> KeeperStatus -> Atomic m Bool
say k t status = do
  ok <- fenced k t
  when ok (hset k.mirror t.word (keeperStatus status))
  return ok

-- | The keeper says that its pool has taken back what the reorganisations
-- and the restarts up to these counts took out of it, under its tenure:
-- whether it still had it. Each count only rises: a keeper whose reading
-- began before a count that another keeper wrote leaves it. The count of
-- restarts is written even when it is not higher, if there was none: a
-- Redis that is new, or lost its data, has its pool filled then.
--
-- The counts are those that the keeper read before it asked its node for
-- a whole reading of its mempool, which it then took in
-- ("Haskoin.Store.Mirror.Run", @restoredBy@): each of those moves and
-- restarts was made before, with what it took out of the pool, so the
-- reading was made after all of them.
sayRestored :: (Monad m) => Keys -> Tenure -> (Integer, Integer) -> Atomic m Bool
sayRestored k t (n, r) = do
  ok <- fenced k t
  when ok $ do
    was <- getNumber k.restored
    when (n > was) (setNumber k.restored n)
    had <- exists k.refilled
    filled <- getNumber k.refilled
    when (not had || r > filled) (setNumber k.refilled r)
  return ok

-- | The counts in Redis that say whether the pool is short of what a move
-- of the tip or a restart took out of it: 'shortByReorganisation' and
-- 'shortByRestart'. Read together, at the moment that @\/health@ answers
-- ("Haskoin.Store.Fleet.Redis", @fleetShortfall@).
data Shortfall = Shortfall
  { -- | moves of the tip that abandoned blocks (@fleet:reorganisations@)
    reorganisations :: !Integer,
    -- | how many of them the pool took back from (@fleet:restored@)
    restored :: !Integer,
    -- | times the pool was emptied (@fleet:restarts@)
    restarts :: !Integer,
    -- | how many of them the pool was filled again after, if a keeper ever
    -- said so in this Redis (@fleet:refilled@)
    refilled :: !(Maybe Integer)
  }
  deriving (Eq, Show)

-- | The pool lacks some of what a reorganisation took out of it: a move of
-- the tip that abandoned blocks counted itself in the step that took them
-- out ('advance'), and no keeper has said since that it took in a whole
-- reading that began after it.
shortByReorganisation :: Shortfall -> Bool
shortByReorganisation c = c.reorganisations > c.restored

-- | The pool fills again: it was emptied, and no keeper has said since that
-- it took in a whole reading that began after; or no keeper ever said so
-- in this Redis, which is new or lost its data.
shortByRestart :: Shortfall -> Bool
shortByRestart c = maybe True (c.restarts >) c.refilled

-- | The keeper replaces the double-spend proofs of the pool by these, under
-- its tenure: each proof by its id, and the id of the proof of each
-- transaction. Whether it still had it.
prove :: (Monad m) => Keys -> Tenure -> [(ByteString, ByteString)] -> [(ByteString, ByteString)] -> Atomic m Bool
prove k t byId byTx = do
  ok <- fenced k t
  when ok $ do
    del k.proofs
    del k.proofTx
    forM_ byId (uncurry (hset k.proofs))
    forM_ byTx (uncurry (hset k.proofTx))
  return ok

-------------------------------------------------------------------------------
-- The tip moves
-------------------------------------------------------------------------------

-- | What the keeper, which moves the tip, knows of the way.
data How
  = -- | what the new blocks between the two tips did to the pool, on a
    -- way that abandons none, written ahead of the readers
    -- ("Haskoin.Store.Fleet.Pool.Write"): the move publishes it
    Changing !Written
  | -- | the same, on a way that abandons blocks: the pool loses what spends
    -- from their transactions too ('Haskoin.Store.Fleet.Pool.Types.PoolChange'),
    -- and the cache of extended public keys starts again, for what those
    -- blocks did at its addresses is not read
    Reorganising !Written
  | -- | nothing, for the keeper does not have the old tip, or the blocks
    -- between do not connect in its database: the pool is emptied, and
    -- the keeper's mirror fills it again. Only the keeper moves the tip,
    -- so no other store would say the way instead
    NotKnowing
  | -- | that the way is longer than a store goes through, which is so for
    -- every store: the pool is emptied, or the tip would never move again
    TooLong

-- | What the keeper wrote to the pool ahead of the readers for a move of
-- the tip: what the new blocks confirmed, and what spent the outputs that
-- they spent, with all that spent from that.
data Written = Written
  { -- | the version of its last write, which the move publishes; the
    -- move is 'Raced' if the counter is another one by then
    version :: !Integer,
    -- | its events, which the move appends with its own
    events :: ![(ByteString, ByteString)]
  }
  deriving (Eq, Show)

-- | Pieces of so many bytes.
pieces :: Int -> ByteString -> [ByteString]
pieces n s
  | B.null s || n <= 0 = []
  | otherwise = let (a, rest) = B.splitAt n s in a : pieces n rest

-- | The block that the keeper of this tenure moves the tip to: its own
-- newest, the first of its last report, while its lease runs, at this
-- time or the clock of Redis, with blocks of this size. The other stores'
-- reports are not read, so that a store that reports while a move is
-- decided changes nothing for it. This is the choice of the block alone,
-- apart from the write of the move ('advance').
keeperBlock :: (Monad m) => Keys -> Tenure -> Maybe Integer -> Int -> Atomic m (Maybe ByteString)
keeperBlock k keeper given bsize = do
  now <- maybe clock return given
  let me = tenureStore keeper
  running <- maybe False (> now) <$> hgetNumber k.lease me
  newest <- listToMaybe . pieces bsize . fromMaybe "" <$> hget k.recent me
  return (if running then newest else Nothing)

-- | Move the tip, and the pool and the cache of extended public keys with
-- it, in one step: the commit of a move.
--
-- Only the keeper moves the tip: given are first its tenure, which the
-- decision checks in the step of its writes ('fenced', and 'NotKeeping'
-- otherwise), then the tip that it saw or nothing, the block to move to,
-- the time in milliseconds or nothing for the clock of Redis, the size of
-- a block in bytes, what the store knows of the way, the blocks that the
-- tip moves through, oldest first, and the token of the move of the cache
-- that the store began, or none.
--
-- The tip moves only to the keeper's own newest block: the first of its
-- last report, while its lease runs (@docs\/one-fleet.md@). A store that
-- has not imported the block by then holds its requests until it has
-- ('Haskoin.Store.Fleet.Member.memberAwaitTip'). It says 'Raced' when the tip is not the one that the
-- keeper saw, when the keeper's lease ran out, when the block is not its
-- newest, and when the move of the cache is not the one that the keeper
-- began; and it has changed nothing then.
--
-- With one store alone moving the tip, two moves never race. 'Raced' is
-- what a keeper sees when its view of the tip is stale, or when its own
-- report changed between its reading and its move.
--
-- With the way known, the keeper has written what leaves the pool ahead
-- of the readers: what the new blocks confirm, quietly, and what spends
-- what they spend or what the blocks that the way abandons held, with all
-- that spends it (@Written@). The move publishes it, in the same step as
-- the tip: the version that readers read, the floor below which they may
-- not, and the events. A way that is not known, or too long, empties the
-- pool.
--
-- The check of the target block is apart from the writes of the move:
-- 'keeperBlock' says which block the keeper may move the tip to, and the
-- rest of the move says what the pool does there.
advance ::
  (Monad m) =>
  Keys ->
  Tenure ->
  Maybe ByteString ->
  ByteString ->
  Maybe Integer ->
  Int ->
  How ->
  [ByteString] ->
  ByteString ->
  Atomic m Moved
advance k keeper saw target given bsize how path token = do
  keeps <- fenced k keeper
  if keeps then moving else return NotKeeping
  where
    moving = do
      at <- fromMaybe "" <$> get k.tip
      if at /= fromMaybe "" saw
        then return Raced
        else
          if target == at
            then return Stays
            else do
              chosen <- keeperBlock k keeper given bsize
              if chosen /= Just target
                then return Raced
                else do
                  count <- getNumber k.moves
                  let before = num count <> "@" <> at
                      after = num (count + 1) <> "@" <> target
                  case how of
                    NotKnowing -> emptied count at after
                    TooLong -> emptied count at after
                    Changing written -> floored (changed count False written before after)
                    Reorganising written -> floored (changed count True written before after)
    -- A move over blocks is for the store that began the move of the
    -- cache.
    floored go = do
      current <- get k.moving
      let other = maybe False (/= token) current
      if other || (isNothing current && not (B.null token))
        then return Raced
        else go
    -- the cache of extended public keys at the new place of the tip: its
    -- entries gone if the pool is, or the way abandons blocks, or if it
    -- was not at the place before;
    -- and otherwise every entry that the move marked with a new version
    settle count emptying before after = do
      place <- get k.xtip
      if emptying || maybe False (/= before) place
        then wipe (cacheArea k.prefix)
        else do
          ids <- Set.toList <$> smembers k.marked
          unless (null ids) $ do
            forM_ ids $ \i -> do
              there <- exists (entryMeta k i)
              when there (hsetNumber (entryMeta k i) "ver" (moveStamp count))
          del k.marked
          del k.moving
          del k.beat
      set k.xtip after
    -- the pool starts again, and a counter tells the stores to fill it
    -- again; the first tip of a fleet empties nothing. The counter of
    -- versions goes on, and the floor rises to it: a request that took a
    -- version before reads nothing of a pool that is gone, and is
    -- answered again.
    emptied count at after = do
      mapM_ del k.held
      incrBy k.ver 1
      -- a counter that counts has a word, as the writes of the pool give
      -- it ("Haskoin.Store.Fleet.Pool.Write")
      get k.epoch >>= \case
        Nothing -> set k.epoch keeper.word
        Just _ -> return ()
      v <- getNumber k.ver
      setNumber k.published v
      setNumber k.floor v
      set k.tips (num v)
      unless (B.null at) (incrBy k.restarts 1)
      settle count True "" after
      set k.tip target
      incrBy k.moves 1
      emit k "b" target
      return (MovedTo target)
    changed count restart written before after = do
      ver <- getNumber k.ver
      if ver /= written.version then return Raced else publish written >> moved count restart before after
    -- what the keeper wrote ahead becomes what readers read, and the
    -- floor rises to where the oldest of the last 'readableTips' tips
    -- began: what died below it may go
    publish written = do
      tips <- maybe [] (mapMaybe readNumber . C.words) <$> get k.tips
      let kept = take readableTips (written.version : tips)
      set k.tips (C.unwords (map num kept))
      setNumber k.published written.version
      setNumber k.floor (last (written.version : kept))
      forM_ written.events (uncurry (emit k))
    readNumber w = case C.readInteger w of
      Just (x, "") -> Just x
      _ -> Nothing
    moved count restart before after = do
      settle count restart before after
      set k.tip target
      incrBy k.moves 1
      -- a way that abandons blocks took out of the pool what spent from
      -- them, in this step: the pool is short of what the node takes
      -- back until the keeper says that a reading after it is taken in
      -- ('sayRestored')
      when restart (incrBy k.reorganisations 1)
      -- the blocks that the tip moved through, oldest first, if the store
      -- that moves it gave them, and the block that it is at now otherwise
      forM_ (if null path then [target] else path) (emit k "b")
      return (MovedTo target)
