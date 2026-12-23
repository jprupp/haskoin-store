{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Web.Admission
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A limit on the long requests that are answered at once, so that a server
-- with more work than it can do stays quick at what is quick. The limit
-- moves with how busy the cores are ("Haskoin.Store.Web.Congestion"); the
-- requests over it wait in a line that refuses them when it stops moving
-- (CoDel). @docs\/congestion-control.md@ explains the design for a reader
-- new to congestion control.
--
-- The web server answers requests in many threads, and GHC gives every
-- thread a turn, with no priorities. A server that is asked for more
-- than its cores can do therefore slows down for everyone at once: each
-- request takes longer, so more of them are in flight, so each gets fewer
-- turns. Then @\/health@, which only reads memory, takes as long as a path
-- that does not exist. Nothing is wrong with either: they wait for their
-- turn behind everything else.
--
-- Here only so many long requests are answered at once: those for a list,
-- for all of a block, for an extended public key. Each holds a slot, and
-- the controller of "Haskoin.Store.Web.Congestion" sets how many slots
-- there are ('regulate'), between a floor and a ceiling. The next requests
-- wait in line, in the order that they came, and are answered as slots come
-- free. A request that the line cannot take is refused, and its client is
-- told to try again, which costs the server nearly nothing. The work in
-- flight stays within what the cores can do, a request that is let in is
-- answered at the speed of a server that is not overloaded, and a load
-- balancer hears at once that this server is full.
--
-- = What is limited
--
-- Each route has a cost, a t'Haskoin.Store.Web.Cost', and only the
-- long ones take a slot. Those that answer from memory, like the health
-- check, and those that look up one thing by its key, like a transaction or
-- a balance, are answered at once: they are what tells an operator, or a
-- load balancer, how the server is, and what most clients ask for most.
--
-- = The line: CoDel
--
-- A line is good when it absorbs a burst and empties again, and bad when it
-- stands: every request waits, and none is the better for it. CoDel, as
-- folly and Facebook's servers use it, tells the two apart by the shortest
-- wait of the requests let in during an interval of 100 ms. A line that
-- emptied even once in the interval let someone in at once; one whose
-- shortest wait was over 5 ms stood all along, and is /overloaded/ until
-- the end of the next interval. While it is overloaded, a request that
-- finds no free slot is refused at once, and one that has waited more than
-- 10 ms is refused: when its slot comes, which goes to the next, or before,
-- at the next request or sweep ('sweep'). The line drains in a moment, and
-- the clients that it refuses learn so at once, rather than after waiting
-- for nothing.
--
-- CoDel holds its fire while the controller is free to raise the limit,
-- with the cores under 90% and the limit under its ceiling ('rising'). A
-- line that stands then waits for the limit to catch up with the load, as
-- it does after a quiet spell, and is not a sign that the store is behind.
-- Refused, its clients would wait a second each (@Retry-After@) while the
-- limit climbed.
--
-- While the line is not overloaded, a request waits until it is given a
-- slot, or for at most a limit ('patience'), and a line already holding so
-- many requests ('room') takes no more. Both are bounds for safety, which
-- CoDel should leave untouched.
--
-- A request that waits sets no timer of its own: those that have waited
-- too long are at the front of the line, and are refused there at each
-- request, and ten times a second while long requests run or wait
-- ('regulate'). Every timer of the program,
-- @threadDelay@ and @registerDelay@ included, goes through one thread of
-- GHC, its timer manager, which a busy program can leave blocked for
-- seconds: no timer of the program fires meanwhile, the health check's
-- included.
--
-- An interval ends at the first request, or sweep, after its end, and one
-- in which nobody was let in counts the wait of the first in line so far:
-- the next one in will have waited at least that long, and a line whose
-- slots are all held by requests of many seconds stands as surely as one
-- that moves slowly.
--
-- = A slot goes from hand to hand
--
-- A request that ends gives its slot to the first in line, who alone is
-- woken, and the slot counts as taken from then on. No slot stays empty
-- until the first in line is given a core, and no change wakes the whole
-- line to find that all but one have to wait again. What a waiting request
-- waits for, once it has its slot, is still its turn on a core, which GHC
-- gives to every thread alike.
--
-- That turn is the price of a limit: a slot handed to a thread that has
-- yet to run is idle until it does, and fewer slots leave less to fill the
-- gap.
--
-- When the controller cuts the limit, the requests in flight run to their
-- end, and the slots that they leave are not handed on until fewer run than
-- the limit. When it raises the limit, the new slot goes to the first in
-- line at once.
--
-- = A slot is held until the response is sent
--
-- A long response is read and encoded while it is sent
-- ("Haskoin.Store.Web.Pieces"), so the work of a request ends with its last
-- byte, and that is when its slot comes free. The price is that a client
-- that reads slowly holds a slot while it does. A proxy in front that
-- buffers responses, as nginx does by default, takes them at the speed of
-- the server; a server that faces slow clients by itself should have a
-- higher floor.
--
-- = Huge lists take turns
--
-- A list of thousands of entries holds its slot for a tenth of a second or
-- more and a few pages of its items all along, some ten megabytes. A few
-- of them use every core, and more at once make none of them faster: they
-- only hold more memory, and keep the slots from the quick lists. So the
-- huge ones are answered in a lane of their own ('turned'), about one a
-- core at a time, with nothing in common with the slots: a quick list
-- never waits behind a huge one.
--
-- That a list is huge is known only once its first entries are read. Its
-- request begins in a slot like any other, and says by throwing
-- t'NeedsTurn' that it needs a turn; the slot is given back, with all that
-- the request held, and it is answered from the start in a turn
-- ('orTurned').
--
-- The lane has no CoDel and no controller. Its line is served first come
-- first, and its requests may wait far longer than for a slot
-- ('longest'): each waits for a few answers of a fraction of a second, and
-- one refused after the wait of a slot would be asked again, for nothing.
--
-- A turn is held until the last byte is sent, as a slot is, but a client
-- that reads slowly cannot keep it from the others: once a turn is so old
-- ('keep') and another request waits, it /lapses/ and goes to the first in
-- line. The answer that had it goes on without one. The oldest turn lapses
-- as well, whatever its age, for a request that has waited as long as it
-- may: many slow readers who come at once would otherwise have each other
-- refused, with the cores idle.
--
-- Only so many answers may go on so ('places'), which bounds the memory of
-- all of them. While every place is taken, no turn lapses, and a request
-- that has waited as long as it may is refused. 'sweep' does all this: no
-- request sets a timer.
module Haskoin.Store.Web.Admission
  ( -- * Admission
    Admission,
    Settings (..),
    newAdmission,
    admitted,
    Refusal (..),

    -- * Turns for huge lists
    Turns (..),
    turned,
    NeedsTurn (..),
    orTurned,

    -- * Long work apart from the connection
    apart,

    -- * The controller
    regulate,
    Report (..),
    setLimit,
    setClimbing,

    -- * How full the server is
    Load (..),
    Refusals (..),
    load,
    loadNow,

    -- * Time, for tests and tools
    newAdmissionWith,
    sweep,
    interval,
    awaitLong,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (wait, withAsync)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    modifyTVar',
    newTVar,
    newTVarIO,
    readTVar,
    retry,
    writeTVar,
  )
import Control.Exception (Exception, finally, mask, onException, try)
import Control.Monad (replicateM_, when)
import Data.Sequence (Seq, ViewL (..), (|>))
import Data.Sequence qualified as Seq
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Store.Web.Congestion
  ( Control (..),
    Delays (..),
    Observation (..),
    Window (..),
    control,
    cpuTime,
    delays,
    rising,
    snooze,
    window,
    withProbes,
  )

-- | How the long requests are let in.
data Settings = Settings
  { -- | most requests answered at once, the ceiling of the limit; none or
    -- fewer is no admission control at all
    ceiling :: !Int,
    -- | fewest: the floor of the limit, where it starts; at least one,
    -- and at most the ceiling
    floor :: !Int,
    -- | microseconds that a thread ready to run may wait for its turn
    -- before the limit comes down ("Haskoin.Store.Web.Congestion")
    target :: !Int,
    -- | requests that may wait in line
    room :: !Int,
    -- | microseconds that a request may wait while the line is not
    -- overloaded
    patience :: !Int,
    -- | how the huge lists are let in
    huge :: !Turns
  }
  deriving stock (Eq, Show)

-- | How the huge lists are let in, apart from the other long requests.
data Turns = Turns
  { -- | turns: huge lists answered at once, those whose turn lapsed aside
    atOnce :: !Int,
    -- | most answers that go on after their turn lapsed
    places :: !Int,
    -- | requests that may wait for a turn
    askers :: !Int,
    -- | microseconds that a request may wait for a turn: then the oldest
    -- turn lapses for it, or, with every place taken, it is refused
    longest :: !Int,
    -- | microseconds that a turn is kept once another request waits for one
    keep :: !Int
  }
  deriving stock (Eq, Show)

-- | The requests being answered and those that wait, and the limits of both.
data Admission = Admission
  { settings :: !Settings,
    -- | now, in nanoseconds of a monotonic clock; the tests have one that
    -- they move by hand, to test CoDel without waiting for it
    clock :: !(IO Int),
    -- | the slots and their line, all in one variable: a request that finds
    -- a free slot reads and writes this one as it begins, and again as it
    -- ends, and no other
    state :: !(TVar State),
    lane :: !Lane
  }

-- | The slots, the line for them, and what the controller and CoDel know.
data State = State
  { -- | how many slots there are, the limit: requests answered at once,
    -- which the controller sets
    slots :: !Int,
    -- | slots taken: by a request being answered, or given to one that
    -- waited and has yet to run; more than there are after a cut
    running :: !Int,
    -- | the requests that wait, first come first
    line :: !(Seq Waiter),
    -- | whether every slot was taken, or a request waited or was refused,
    -- since the last step of the controller
    filled :: !Bool,
    codel :: !Codel,
    -- | whether the controller is free to raise the limit, as of its last
    -- step; CoDel does not refuse while it is
    climbing :: !Bool,
    refusals :: !Refusals,
    -- | the slots given back since the last step of the controller
    ended :: !Int,
    -- | nanoseconds that those were held, in all
    held :: !Int
  }

-- | The huge lists being answered, and the requests for one that wait.
data Lane = Lane
  { -- | the turns taken, the oldest first, with when each was given
    holders :: !(TVar (Seq (Int, Waiter))),
    -- | the answers that go on after their turn lapsed
    lapsed :: !(TVar Int),
    -- | the requests that wait for a turn, first come first
    asking :: !(TVar (Seq Waiter))
  }

-- | A request in line: when it came, and where it is told what became of
-- it.
data Waiter = Waiter
  { arrived :: !Int,
    verdict :: !(TVar Verdict)
  }

-- | What became of a request in line: still waiting, given a slot or a
-- turn, going on after its turn lapsed, refused by CoDel, or refused for
-- waiting too long.
data Verdict = Waiting | Given | Lapsed | Shed | Expired

-- | The state of CoDel.
data Codel = Codel
  { -- | when the interval ends, in nanoseconds
    ends :: !Int,
    -- | the shortest wait of the requests let in during the interval, in
    -- nanoseconds; 'maxBound' while there is none
    least :: !Int,
    -- | whether the line stood during the last interval
    overloaded :: !Bool
  }

-- | Why a request was refused.
data Refusal
  = -- | the line already held as many requests as it may
    LineFull
  | -- | it waited as long as a request may
    WaitedTooLong
  | -- | the line is overloaded (CoDel): it found no free slot, or it had
    -- waited more than twice @sojournTarget@
    Overloaded
  deriving stock (Eq, Show)

-- | Requests refused since the start, by why.
data Refusals = Refusals
  { full :: !Int,
    waited :: !Int,
    shed :: !Int
  }
  deriving stock (Eq, Show)

-- | Nanoseconds of an interval of CoDel: 100 ms, as in CoDel and folly.
-- It should be about the time that a request takes, which for the long
-- requests of a store is tens to hundreds of milliseconds.
interval :: Int
interval = 100_000_000

-- | Nanoseconds that requests may wait in a line that works: 5 ms, as in
-- CoDel and folly. While the line is overloaded a request that waited
-- twice as long is refused.
sojournTarget :: Int
sojournTarget = 5_000_000

-- | Intervals of CoDel between two steps of the controller: half a second,
-- which holds fifty sleeps of each probe, and a few long requests.
stepIntervals :: Int
stepIntervals = 5

-- | Admission with these settings, on the monotonic clock of the system.
newAdmission :: Settings -> IO Admission
newAdmission = newAdmissionWith (fromIntegral <$> getMonotonicTimeNSec)

-- | Admission with these settings, on this clock, which gives nanoseconds.
-- The limit starts at the floor.
newAdmissionWith :: IO Int -> Settings -> IO Admission
newAdmissionWith clock given = do
  t <- clock
  Admission s clock
    <$> newTVarIO
      State
        { slots = s.floor,
          running = 0,
          line = Seq.empty,
          filled = False,
          codel = Codel {ends = t + interval, least = maxBound, overloaded = False},
          climbing = False,
          refusals = Refusals 0 0 0,
          ended = 0,
          held = 0
        }
    <*> (Lane <$> newTVarIO Seq.empty <*> newTVarIO 0 <*> newTVarIO Seq.empty)
  where
    s =
      given
        { floor = max 1 (min given.floor given.ceiling),
          room = max 0 given.room,
          patience = max 0 given.patience
        }

-- | What a request is told when it asks for a slot.
data Entry = Enter | Refuse !Refusal | Wait !Waiter

-- | Answer a request in a slot, waiting in line for one if need be; or, if
-- it is refused, do the first action instead, which should cost little: it
-- runs without a slot. The slot is given back when the second action ends,
-- however it ends, and a request that is stopped while it waits leaves the
-- line.
admitted :: Admission -> (Refusal -> IO a) -> IO a -> IO a
admitted a refused action
  | a.settings.ceiling <= 0 = action
  | otherwise = mask $ \restore -> do
      let answer t = do
            let out = do
                  t' <- a.clock
                  atomically (change a (release a t' . hold (t' - t)))
            restore action `finally` out
      t <- a.clock
      atomically (entry a t) >>= \case
        Enter -> answer t
        Refuse why -> restore (refused why)
        Wait w ->
          restore (await w) `onException` (a.clock >>= atomically . abandon a w) >>= \case
            Nothing -> a.clock >>= answer
            Just why -> restore (refused why)

-- | Change the slots and their line. The new state is made here, and not
-- left for the next request to make.
change :: Admission -> (State -> STM State) -> STM ()
change a f = readTVar a.state >>= f >>= (writeTVar a.state $!)

-- | A slot was held so many nanoseconds.
hold :: Int -> State -> State
hold ns s = s {held = s.held + max 0 ns, ended = s.ended + 1}

-- | Ask for a slot at the given time.
entry :: Admission -> Int -> STM Entry
entry a t = do
  s <- readTVar a.state >>= tick a t
  let becomes told s' = told <$ (writeTVar a.state $! s')
      busy = s.running + 1
  if
    -- nobody waits unless every slot is taken: 'release' and 'resize' see
    -- to it
    | busy <= s.slots -> becomes Enter (seen 0 s {running = busy, filled = s.filled || busy >= s.slots})
    | s.codel.overloaded -> becomes (Refuse Overloaded) (refusing Overloaded s {filled = True})
    | Seq.length s.line >= a.settings.room -> becomes (Refuse LineFull) (refusing LineFull s {filled = True})
    | otherwise -> do
        w <- Waiter t <$> newTVar Waiting
        becomes (Wait w) s {line = s.line |> w, filled = True}

-- | Wait to be given a slot or a turn, or to be refused: 'Nothing' once
-- given one.
await :: Waiter -> IO (Maybe Refusal)
await w =
  atomically $
    readTVar w.verdict >>= \case
      Waiting -> retry
      Given -> return Nothing
      Lapsed -> return Nothing
      Shed -> return (Just Overloaded)
      Expired -> return (Just WaitedTooLong)

-- | Stopped while waiting: out of the line, or, if a slot had just been
-- given, the slot goes to the next.
abandon :: Admission -> Waiter -> Int -> STM ()
abandon a w t =
  readTVar w.verdict >>= \case
    Given -> change a (release a t)
    _ -> change a (return . leave w)

-- | Out of the line.
leave :: Waiter -> State -> State
leave w s = s {line = Seq.filter ((/= w.verdict) . (.verdict)) s.line}

-- | A request ends: its slot goes on, unless more run than the limit.
release :: Admission -> Int -> State -> STM State
release a t before = do
  s <- tick a t before
  if s.running > s.slots then return (freed s) else handOff t s

-- | A slot comes free.
freed :: State -> State
freed s = s {running = s.running - 1}

-- | The slot of a request that ends, or a new one, goes to the first in
-- line, who alone is woken; while the line is overloaded, to the first who
-- has not waited too long, the others being refused; or it comes free.
handOff :: Int -> State -> STM State
handOff t s = case Seq.viewl s.line of
  w :< rest
    | s.codel.overloaded && sojourn > 2 * sojournTarget ->
        writeTVar w.verdict Shed >> handOff t (refusing Overloaded out)
    | otherwise -> out <$ writeTVar w.verdict Given
    where
      -- the clock of another thread may have been read a moment after
      -- this one
      sojourn = max 0 (t - w.arrived)
      out = seen sojourn s {line = rest}
  EmptyL -> return (freed s)

-- | A request was let in after waiting so many nanoseconds.
seen :: Int -> State -> State
seen sojourn s
  | sojourn < s.codel.least = s {codel = s.codel {least = sojourn}}
  | otherwise = s

-- | End the interval of CoDel if its time has come, and refuse those that
-- have waited too long: for the line, or, while it is overloaded, for
-- CoDel.
tick :: Admission -> Int -> State -> STM State
tick a t before
  | t >= before.codel.ends = front before {codel = Codel {ends = t + interval, least = maxBound, overloaded = stood}}
  | otherwise = front before
  where
    stood = shortest > sojournTarget && not before.climbing
    shortest
      | before.codel.least < maxBound = before.codel.least
      -- nobody was let in: the next one will have waited at least as long
      -- as the first in line has
      | otherwise = case Seq.viewl before.line of
          w :< _ -> waited w
          EmptyL -> 0
    -- the line is in the order of arrival, so those who waited longest
    -- are at its front
    front s = case Seq.viewl s.line of
      w :< rest
        | waited w >= a.settings.patience * 1000 ->
            writeTVar w.verdict Expired >> front (refusing WaitedTooLong s {line = rest})
        | s.codel.overloaded && waited w > 2 * sojournTarget ->
            writeTVar w.verdict Shed >> front (refusing Overloaded (seen (waited w) s {line = rest}))
      _ -> return s
    waited w = max 0 (t - w.arrived)

-- | Thrown by a request that finds, before it answers, that its list is
-- huge and that it has no turn: it is then answered from the start in one
-- ('orTurned').
data NeedsTurn = NeedsTurn
  deriving stock (Show)

instance Exception NeedsTurn

-- | Answer a request that may need a turn: first without one, and then, if
-- it throws t'NeedsTurn', from the start with one, which 'turned' gives.
-- The argument says whether it is to have one. With no admission control
-- there are no turns to wait for, and the request is answered once, as with
-- one.
orTurned :: Admission -> (Bool -> IO a) -> IO a
orTurned a answer
  | a.settings.ceiling <= 0 = answer True
  | otherwise = try (answer False) >>= either (\NeedsTurn -> answer True) return

-- | Run an action in a thread of its own, which GHC may move to any core
-- that is idle, and wait for it. It costs two wakes of a thread, so it is
-- for work that may compute for long.
--
-- An exception of the action comes out as itself. A caller that is stopped
-- stops the action, and goes on only once it has ended: whatever the caller
-- gives back afterwards, a slot or a connection, the action uses no more.
apart :: IO a -> IO a
apart action = withAsync action wait

-- | Answer a request for a huge list in a turn, waiting in line for one if
-- need be; or, if it is refused, do the first action instead. The turn, or
-- the place that the answer has once its turn lapsed, is given back when
-- the second action ends, however it ends, and a request that is stopped
-- while it waits leaves the line.
turned :: Admission -> (Refusal -> IO a) -> IO a -> IO a
turned a refused action
  | a.settings.ceiling <= 0 = action
  | otherwise = mask $ \restore -> do
      t <- a.clock
      w <- Waiter t <$> newTVarIO Waiting
      let end = a.clock >>= atomically . endTurn a w
      atomically (askTurn a w) >>= \case
        Just why -> restore (refused why)
        Nothing ->
          restore (await w) `onException` end >>= \case
            Nothing -> restore action `finally` end
            Just why -> restore (refused why)

-- | Ask for a turn: it is given at once, or the request waits in line, or
-- it is refused.
askTurn :: Admission -> Waiter -> STM (Maybe Refusal)
askTurn a w = do
  taken <- readTVar a.lane.holders
  waiting <- readTVar a.lane.asking
  -- nobody waits unless every turn is taken: 'callNext' sees to it
  if
    | Seq.length taken < a.settings.huge.atOnce -> Nothing <$ giveTurn a w w.arrived
    | Seq.length waiting >= a.settings.huge.askers -> Just LineFull <$ refuse a LineFull
    | otherwise -> Nothing <$ writeTVar a.lane.asking (waiting |> w)

-- | A turn is taken at the given time.
giveTurn :: Admission -> Waiter -> Int -> STM ()
giveTurn a w t = do
  modifyTVar' a.lane.holders (|> (t, w))
  writeTVar w.verdict Given

-- | The free turns go to the first in line.
callNext :: Admission -> Int -> STM ()
callNext a t = do
  taken <- readTVar a.lane.holders
  when (Seq.length taken < a.settings.huge.atOnce) $
    (Seq.viewl <$> readTVar a.lane.asking) >>= \case
      w :< rest -> writeTVar a.lane.asking rest >> giveTurn a w t >> callNext a t
      EmptyL -> return ()

-- | A request that asked for a turn ends, or is stopped while it waits: it
-- leaves the line, or its turn goes to the next, or, if its turn had
-- lapsed, its place comes free and no turn does.
endTurn :: Admission -> Waiter -> Int -> STM ()
endTurn a w t =
  readTVar w.verdict >>= \case
    Waiting -> modifyTVar' a.lane.asking (Seq.filter (not . same))
    Given -> modifyTVar' a.lane.holders (Seq.filter (not . same . snd)) >> callNext a t
    Lapsed -> modifyTVar' a.lane.lapsed (subtract 1)
    _ -> return ()
  where
    same other = other.verdict == w.verdict

-- | While requests wait for a turn, pass on the turns that are too old, and
-- the oldest to each request that has waited as long as it may, as far as
-- there are places for the answers that had them; then refuse the requests
-- that have waited so long and got none.
sweepTurns :: Admission -> Int -> STM ()
sweepTurns a t = lapse >> expire
  where
    old since most = t - since >= most * 1000
    overdue w = old w.arrived a.settings.huge.longest
    lapse = do
      gone <- readTVar a.lane.lapsed
      waiting <- readTVar a.lane.asking
      taken <- readTVar a.lane.holders
      case (Seq.viewl waiting, Seq.viewl taken) of
        (next :< _, (since, w) :< rest)
          | gone < a.settings.huge.places && (old since a.settings.huge.keep || overdue next) -> do
              writeTVar a.lane.holders rest
              writeTVar w.verdict Lapsed
              writeTVar a.lane.lapsed (gone + 1)
              callNext a t
              lapse
        _ -> return ()
    expire =
      (Seq.viewl <$> readTVar a.lane.asking) >>= \case
        w :< rest | overdue w -> do
          writeTVar a.lane.asking rest
          writeTVar w.verdict Expired
          refuse a WaitedTooLong
          expire
        _ -> return ()

-- | Wait until a long request runs or waits for a slot, or one for a huge
-- list waits for a turn. The turns taken need no controller, and no sweep
-- while nobody waits for one.
awaitLong :: Admission -> STM ()
awaitLong a = do
  s <- readTVar a.state
  asking <- readTVar a.lane.asking
  when (s.running <= 0 && Seq.null s.line && Seq.null asking) retry

-- | End the interval of CoDel if its time has come, and refuse those that
-- have waited too long, as every request does; and pass on the turns that
-- are too old, and refuse those that waited too long for one. 'regulate'
-- does it ten times a second while long requests run or wait.
sweep :: Admission -> IO ()
sweep a = a.clock >>= \t -> atomically (change a (tick a t) >> sweepTurns a t)

-- | Count a refusal of a request for a turn.
refuse :: Admission -> Refusal -> STM ()
refuse a why = change a (return . refusing why)

-- | Count a refusal.
refusing :: Refusal -> State -> State
refusing why s = s {refusals = more s.refusals}
  where
    more r = case why of
      LineFull -> r {full = r.full + 1}
      WaitedTooLong -> r {waited = r.waited + 1}
      Overloaded -> r {shed = r.shed + 1}

-- | Set the limit, as the controller does. Slots that it adds go to those
-- in line at once. The limit is kept between the floor and the ceiling.
setLimit :: Admission -> Int -> IO ()
setLimit a n = a.clock >>= \t -> atomically (change a (resize a n t))

-- | Say whether the limit is free to rise, as the controller does after
-- each step. While it is, CoDel does not refuse: a line that stands is
-- waiting for the limit to grow.
setClimbing :: Admission -> Bool -> IO ()
setClimbing a up = atomically (change a (\s -> return s {climbing = up}))

-- | Set the limit at the given time.
resize :: Admission -> Int -> Int -> State -> STM State
resize a n t before = do
  s <- tick a t before
  fillLine t s {slots = max a.settings.floor (min a.settings.ceiling n)}

-- | Give the free slots to those in line, in order.
fillLine :: Int -> State -> STM State
fillLine t s
  | s.running < s.slots && not (Seq.null s.line) = handOff t s {running = s.running + 1} >>= fillLine t
  | otherwise = return s

-- | What a step of the controller did.
data Report = Report
  { -- | the limit after the step
    limit :: !Int,
    -- | the 90th percentile of the probes' lateness during the step,
    -- without the pauses of GHC's collector, in microseconds: what the
    -- controller follows
    delay :: !Int,
    -- | the same with the collector's pauses, in microseconds
    lateness :: !Int,
    -- | the use of the cores, smoothed over about two seconds, in
    -- hundredths of the capabilities
    used :: !Int,
    -- | microseconds that a request held its slot, smoothed
    roundTrip :: !Int,
    -- | whether the line is overloaded
    overloaded :: !Bool
  }
  deriving stock (Eq, Show)

-- | Run the controller and its probes, a step every half second while long
-- requests run or wait, giving each t'Report' to the function, and 'sweep'
-- every interval of CoDel in between. It returns at once when admission
-- control is off, and starts no probe.
--
-- __Nothing while no long request runs or waits.__ After a step in which
-- none ran, waited or ended, the probes stop, and the controller waits for
-- the event of the next one: a slot taken or a request in a line
-- ('awaitLong'), which every request makes in 'admitted'. Then the
-- probes start again, and the steps with them. Nothing is decided from
-- the probes while no request is admitted, and nothing waits to be swept.
-- Probes on an idle store would keep GHC from collecting an idle program,
-- which it does only after 0.3 s with nothing to run (@-I@). The
-- limit, its window and the round trip are kept from one busy spell to
-- the next; the use of the cores starts from zero, which is what its
-- smoothing would have decayed to while the store was idle. While idle
-- there is no report, and the gauges keep the last one.
--
-- The use of the cores is the time of the cores that the program used, all
-- of its threads included, over that of its capabilities, smoothed with a
-- time constant of two seconds: long enough to see through the bursts of a
-- few requests, short enough to follow a change of load. The round trip
-- is the time that a slot is held, smoothed with a gain of a quarter, as
-- TCP smooths its round trip.
regulate :: Admission -> (Report -> IO ()) -> IO ()
regulate a report
  | a.settings.ceiling <= 0 = return ()
  | otherwise = do
      caps <- getNumCapabilities
      let spells w rtt = do
            atomically (awaitLong a)
            (w', rtt') <- withProbes $ \probes -> do
              t0 <- a.clock
              c0 <- cpuTime
              go caps probes w 0 rtt t0 c0
            spells w' rtt'
      spells (window settings) 0
  where
    -- the steps of a busy spell, up to one in which no long request ran
    go caps probes w used rtt before cpuBefore = do
      replicateM_ (stepIntervals - 1) (snooze (interval `div` 1000) >> sweep a)
      snooze (interval `div` 1000)
      d <- delays probes
      t <- a.clock
      cpu <- cpuTime
      let dt = max 1 (t - before)
          now = fromIntegral (cpu - cpuBefore) / fromIntegral (dt * caps) :: Double
          used' = used + (1 - exp (negate (fromIntegral dt / 2e9))) * (now - used)
      (w', rtt', r, busy) <- atomically (step d t dt used' rtt w)
      report r
      if busy then go caps probes w' used' rtt' t cpu else return (w', rtt')
    settings = Control {floor = a.settings.floor, ceiling = a.settings.ceiling, target = a.settings.target}
    step d t dt used rtt w = do
      s <- readTVar a.state
      let rtt'
            | s.ended > 0 = rtt + (fromIntegral (s.held `div` s.ended) / 1000 - rtt) / 4 :: Double
            | otherwise = rtt
          seenNow =
            Observation
              { delay = d.scheduling,
                used = round (100 * used),
                saturated = s.filled || s.running >= s.slots,
                roundTrip = round rtt',
                elapsed = dt `div` 1000
              }
          -- from the limit set by hand since the step before, if it was
          from
            | s.slots == w.limit = w
            | otherwise = (window settings) {limit = s.slots, level = fromIntegral s.slots}
          w' = control settings seenNow from
      s' <- resize a w'.limit t s {filled = False, ended = 0, held = 0}
      writeTVar a.state $! s' {climbing = rising settings seenNow w'}
      asking <- readTVar a.lane.asking
      return
        ( w',
          rtt',
          Report
            { limit = w'.limit,
              delay = d.scheduling,
              lateness = d.raw,
              used = round (100 * used),
              roundTrip = round rtt',
              overloaded = s'.codel.overloaded
            },
          -- a long request ran in this step, or waits for a slot or a
          -- turn
          s.running > 0 || s.ended > 0 || s.filled || not (Seq.null s'.line) || not (Seq.null asking)
        )

-- | How full the server is.
data Load = Load
  { -- | requests that may be answered at once
    limit :: !Int,
    -- | requests being answered in a slot
    busy :: !Int,
    -- | requests waiting for a slot
    waiting :: !Int,
    -- | whether the line is overloaded (CoDel)
    overloaded :: !Bool,
    -- | requests refused since the start
    refused :: !Refusals,
    -- | turns taken by huge lists
    turns :: !Int,
    -- | huge lists that go on after their turn lapsed
    lapsed :: !Int,
    -- | requests for huge lists that wait for a turn
    asking :: !Int
  }
  deriving stock (Eq, Show)

-- | How full the server is now.
load :: Admission -> IO Load
load = atomically . loadNow

-- | 'load', in a transaction: for a reader that waits for it to change.
loadNow :: Admission -> STM Load
loadNow a = do
  s <- readTVar a.state
  Load s.slots s.running (Seq.length s.line) s.codel.overloaded s.refusals . Seq.length
    <$> readTVar a.lane.holders
    <*> readTVar a.lane.lapsed
    <*> (Seq.length <$> readTVar a.lane.asking)
