-- |
-- Module      : Haskoin.Store.Mirror.Run
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The mirror of the node's mempool ("Haskoin.Store.Mirror") at work in a
-- store that follows a node: what feeds the machine its inputs, and what
-- carries out what it says. @docs\/mempool-mirror.md@ says why, in plain
-- words.
--
-- = Who mirrors
--
-- One store of a fleet writes the pool in Redis: the keeper, which holds
-- the lease ("Haskoin.Store.Fleet.Lease"). Only the keeper runs the
-- machine; the pool it writes is the mempool of its own node. Every other
-- store hears its node's blocks only, and reads the pool when it answers.
-- The lease is renewed at each turn of the store's member
-- ('Haskoin.Store.Fleet.Member.turns'), the clock that the reports of the
-- fleet already have. A lease cannot exist without a clock: this one
-- reads nothing of the node, and bounds how long a pool goes without a
-- keeper once its keeper stops, by the length of a lease and a turn.
--
-- A store that stops gives the keeping up once its mirror's threads have
-- stopped ('Haskoin.Store.Fleet.Lease.releaseLease'), so that the next
-- store takes it at its next turn and not a lease later.
--
-- A keeper that misses its turns (its store is unwell and takes none)
-- lets the keeping go when the lease it last renewed runs out, by a timer
-- of the length of that lease: by then another store may have taken it,
-- and two keepers would write two mempools into one pool.
--
-- = What feeds the machine
--
-- * The link to the node ("Haskoin.Store.Node.Link"): the subscription
--   made ('runnerSubscribed', the machine's @Linked@ while the store
--   keeps), the subscription gone ('runnerUnsubscribed', @Unlinked@), and
--   what the node publishes ('runnerHeard'): on Bitcoin Core the messages
--   of @sequence@, on Bitcoin Cash Node those of @hashtx@. A counter that
--   skipped is a message heard with a break before it, and the first
--   message of that topic in the session, whose counter shows nothing
--   before it, is heard as the first (@First@).
-- * The fleet tip ('Haskoin.Store.Fleet.Member.tip'): the pool in Redis is
--   at the fleet tip, so a move of it is the machine's @StoreMoved@,
--   forward or back as the blocks between say ('wayBetween').
-- * The count of refills of the member: the pool lost what it had (Redis
--   lost its data, or the pool started again), the machine's @PoolLost@.
-- * The answers to the machine's requests, from a worker that asks the
--   node one request at a time, in the order in which they were made, so
--   that the node answers them in that order.
--
-- = What it carries out
--
-- * __A request__: to the worker ("Haskoin.Store.Mirror.Node"). A call
--   that fails is the machine's @Failed@; the machine then says
--   @Resubscribe@, which ends the session of the link
--   ('awaitResubscribe'), and the link makes another.
-- * __Add__: an offer to the pool
--   ('Haskoin.Store.Fleet.Member.memberOffer'), and a record of
--   the transaction in the store's database ("Haskoin.Store.Fleet.Records")
--   if the pool took it. The machine is told whether it did.
-- * __Remove__: a withdrawal from the pool, with what spends from it, and
--   the record deleted.
--
-- = The store's pool, as the machine sees it
--
-- A reading lists what the store keeps: its records and the pool at the
-- fleet tip, each once. The fleet tip can be behind the keeper's own best
-- block, while another store of the fleet has not taken a block yet. A
-- transaction that the keeper's database has in a block, and the fleet
-- tip does not, is then left out of what the store keeps: the node no
-- longer has it in its mempool, but the pool must keep it until the fleet
-- tip moves to that block, which takes it out.
--
-- A transaction enters the pool only if the node has it in its mempool
-- when it is fetched, with the time at which the node took it
-- ("Haskoin.Store.Mirror.Node", t'NodeTx'). One that a block confirmed
-- between its announcement and its fetch is not offered, even while the
-- fleet tip is behind that block: the pool lacks it until the fleet tip
-- moves to the block, which confirms it, as it would lack a transaction
-- that the node took and confirmed while the stores were apart. The pool
-- once took such a transaction from the keeper's database, with the
-- store's clock for its time; on Bitcoin Cash Node, which announces every
-- transaction of a block, that put into the pool transactions of a block
-- that the node never had in its mempool.
--
-- = Double-spend proofs
--
-- On Bitcoin Cash Node, the keeper reads the node's proofs
-- (@getdsprooflist 3@) when the node publishes one (@hashds@) and after
-- each reading of the mempool, which a block causes, and writes them to
-- Redis whole, as the node shows them ("Haskoin.Store.Fleet.Proofs"),
-- where @\/dsproof@ reads them.
module Haskoin.Store.Mirror.Run
  ( RunConfig (..),
    Runner,
    withRunner,
    runnerSubscribed,
    runnerUnsubscribed,
    runnerHeard,
    awaitResubscribe,
    runnerHealth,
    runnerPending,
    runnerKeeps,
    runnerSynced,

    -- * For the tests
    Rest (..),
    runnerRest,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM
  ( STM,
    TBQueue,
    TQueue,
    TVar,
    atomically,
    check,
    isEmptyTBQueue,
    isEmptyTQueue,
    modifyTVar',
    newTBQueueIO,
    newTQueueIO,
    newTVarIO,
    orElse,
    readTBQueue,
    readTQueue,
    readTVar,
    readTVarIO,
    registerDelay,
    retry,
    writeTBQueue,
    writeTQueue,
    writeTVar,
  )
import Control.Exception (finally, fromException)
import Control.Monad (forM, forever, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Maybe (isJust, isNothing)
import Data.Serialize (encode)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import Database.Redis qualified as R
import Database.RocksDB qualified as RocksDB
import Haskoin (BlockHash, OutPoint (..), Tx (..), TxHash, TxIn (..), nullOutPoint, txHash)
import Haskoin.Store.Data (BlockData (..), MempoolHealth (..), TxData (..), confirmed)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..))
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Exception (handleAny, tryAny)
import Haskoin.Store.Fleet.Lease (Lease (..), holdLease, releaseLease)
import Haskoin.Store.Fleet.Member
  ( Between (..),
    Member (..),
    MemberConfig (..),
    Way (..),
    OfferResult (..),
    memberOffer,
    memberTip,
    redisPool,
    wayBetween,
  )
import Haskoin.Store.Fleet.Proofs (ProofEntry, writeProofSet)
import Haskoin.Store.Fleet.Records (Record (..), changeOps, readRecord, readRecords)
import Haskoin.Store.Fleet.Redis (FleetKeys (..), TipMoved (..), poolWithdrawGone, poolWithdrawNow)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Mirror (Chain (..), Input (..), Kept (..), Listing (..), Output (..), Request (..))
import Haskoin.Store.Mirror qualified as M
import Haskoin.Store.Mirror.Node (NodeTx (..), PoolRead (..), fetchTxs, proofList, readPool, sendBack, sequenceHeard)
import Haskoin.Store.Node.Link (Heard (..), NodeLink)

-- | What the runner needs.
data RunConfig = RunConfig
  { -- | the node's kind and the bounds of the machine
    bounds :: !M.Config,
    -- | the link to the node, whose calls the worker makes
    link :: !NodeLink,
    -- | the store as a member of its fleet: the pool, the tip, the lease
    member :: !Member,
    -- | whether the store has the node's best block: the machine is linked
    -- only once it had it. Before that, while the store takes the node's
    -- chain, the pool is at a tip far below the node's mempool, and could
    -- place almost none of it; each move of the tip would fetch it again
    ready :: !(IO Bool),
    logger :: !Logger
  }

-- | A request of the machine, as the worker carries it out.
data Job
  = JobRead !M.Req
  | JobFetch !M.Req ![TxHash]
  | -- | the transactions to send back, and the ids of those whose body
    -- the store no longer has, which are 'M.Unsent'
    JobSend !M.Req ![Tx] ![TxHash]
  | JobProofs

-- | What the node answered.
data Answer
  = AnsListed !M.Req !PoolRead
  | AnsFetched !M.Req ![(TxHash, Maybe NodeTx)]
  | AnsSent !M.Req ![(TxHash, M.Sent)]
  | AnsFailed !M.Req !T.Text
  | AnsProofs ![ProofEntry]
  | AnsProofsFailed !T.Text

-- | The mirror of a store that follows a node.
data Runner = Runner
  { config :: !RunConfig,
    -- | what the node published, with the number of the session it was
    -- heard in: bounded, so that a store that cannot keep up makes its
    -- link wait, and the node drops what it cannot send, which the
    -- counter of the topic then shows
    heard :: !(TBQueue (Int, Heard)),
    answers :: !(TQueue Answer),
    jobs :: !(TQueue Job),
    -- | the session of the link that is subscribed now
    session :: !(TVar (Maybe Int)),
    -- | how many sessions were subscribed
    sessions :: !(TVar Int),
    -- | how many times the machine said to subscribe again
    resubscribe :: !(TVar Int),
    -- | whether this store keeps the pool now
    keeping :: !(TVar Bool),
    -- | how the mempool stands, as @\/health@ reads it
    health :: !(TVar MempoolHealth),
    -- | the ids of the fetch out
    pending :: !(TVar Int),
    -- | the state of the machine's thread as it left its last event,
    -- once it has one, and whether it is taking an event now: what
    -- 'runnerRest' reads
    loopNow :: !(TVar (Maybe Loop)),
    taking :: !(TVar Bool),
    -- | how many events the thread has taken
    steps :: !(TVar Word64)
  }

-- | What the machine's thread keeps between two events.
data Loop = Loop
  { machine :: !(M.Mirror TxHash),
    -- | whether the machine is linked: the store keeps, is subscribed, and
    -- caught up
    up :: !Bool,
    -- | whether the store has had the node's best block since it started
    caughtUp :: !Bool,
    seenSession :: !(Maybe Int),
    atTip :: !(Maybe BlockHash),
    refillCount :: !Int,
    turnCount :: !Word64,
    -- | when the lease last renewed runs out
    deadline :: !(Maybe (TVar Bool)),
    everSynced :: !Bool,
    -- | a reading of the proofs is out, and whether another is owed
    proofsOut :: !Bool,
    proofsAgain :: !Bool,
    -- | the status last written to Redis
    written :: !(Maybe ByteString),
    -- | whether the next message of the machine's topic is the first of
    -- the subscription ('Haskoin.Store.Node.Link.HeardFirst'), heard since
    -- the machine was linked
    firstNext :: !Bool
  }

-- | What wakes the machine's thread.
data Event
  = SessionChanged !(Maybe Int)
  | LeaseOver
  | Turn !Word64
  | Answered !Answer
  | Moved !(Maybe BlockHash) !(Maybe BlockHash)
  | Refilled !Int
  | Message !Int !Heard

-- | The health of a mempool that is not mirrored: not in sync, and dirty.
-- It is never unknown.
unsynced :: MempoolHealth
unsynced =
  MempoolHealth
    { dirty = True,
      known = 0,
      held = 0,
      synced = False,
      primed = False
    }

-- | Run the mirror of a store while an action runs.
withRunner :: RunConfig -> (Runner -> IO a) -> IO a
withRunner config action = do
  heard <- newTBQueueIO 10000
  answers <- newTQueueIO
  jobs <- newTQueueIO
  session <- newTVarIO Nothing
  sessions <- newTVarIO 0
  resubscribe <- newTVarIO 0
  keeping <- newTVarIO False
  health <- newTVarIO unsynced
  pending <- newTVarIO 0
  loopNow <- newTVarIO Nothing
  taking <- newTVarIO False
  steps <- newTVarIO 0
  let r =
        Runner
          { config,
            heard,
            answers,
            jobs,
            session,
            sessions,
            resubscribe,
            keeping,
            health,
            pending,
            loopNow,
            taking,
            steps
          }
  -- the keeping is given up once both threads have stopped, so that
  -- nothing of this store writes the pool after it ('releaseLease')
  ( withAsync (worker r) $ \w ->
      withAsync (machineThread r) $ \t -> link w >> link t >> action r
    )
    `finally` letGo r
  where
    letGo runner = do
      keeps <- readTVarIO runner.keeping
      when keeps $ releaseLease m.redis m.keys m.config.name
    m = config.member

-- | The subscription of a session of the link is made: the first thing
-- heard in it.
runnerSubscribed :: Runner -> IO ()
runnerSubscribed r = atomically $ do
  n <- (+ 1) <$> readTVar r.sessions
  writeTVar r.sessions n
  writeTVar r.session (Just n)

-- | The session of the link ended.
runnerUnsubscribed :: Runner -> IO ()
runnerUnsubscribed r = atomically (writeTVar r.session Nothing)

-- | Something that the node published, in the session subscribed now.
-- Kept for the machine only while the store keeps the pool; it waits
-- while the machine is a bounded number of messages behind.
runnerHeard :: Runner -> Heard -> IO ()
runnerHeard r h = atomically $ do
  keeps <- readTVar r.keeping
  s <- readTVar r.session
  case s of
    Just n | keeps -> writeTBQueue r.heard (n, h)
    _ -> return ()

-- | An action that waits until the machine says to subscribe again after
-- now: the session of the link ends then.
awaitResubscribe :: Runner -> IO (STM ())
awaitResubscribe r = do
  n <- readTVarIO r.resubscribe
  return (readTVar r.resubscribe >>= check . (/= n))

-- | How the mempool stands, for @\/health@.
runnerHealth :: Runner -> STM MempoolHealth
runnerHealth r = readTVar r.health

-- | The ids of the fetch out, for @pending-txs@ of @\/health@.
runnerPending :: Runner -> STM Int
runnerPending r = readTVar r.pending

-- | Whether this store keeps the pool now.
runnerKeeps :: Runner -> STM Bool
runnerKeeps r = readTVar r.keeping

-- | Whether the mempool is in sync now, as @\/health@ says.
runnerSynced :: Runner -> STM Bool
runnerSynced r = (.synced) <$> readTVar r.health

-- | How the mirror stands between two events: what a test reads to know,
-- without a clock, that the store will not change its pool any more while
-- its node stays as it is.
--
-- The pool of a fleet changes only by what its keeper's machine says and
-- by moves of the fleet tip, and each of those reaches the keeper's
-- thread as an event. So a keeper that is 'quiet' (it takes no event, none
-- waits for it, and its machine waits on no request: 'Haskoin.Store.Mirror.isIdle'), whose
-- machine was last told of the fleet tip that the node's best block is,
-- will change nothing until the node publishes something or the tip
-- moves. Two readings with the same @steps@ and nothing taken between
-- them are one state, whatever was read in between: so a test reads this,
-- then the store's pool, then this again.
--
-- What it cannot see is a message of the node still on its way in the
-- socket of ZeroMQ, between the node and the link: a test first makes the
-- node hand over everything it has to publish
-- (@syncwithvalidationinterfacequeue@), and the rest is the time that
-- the socket takes to carry it.
data Rest = Rest
  { -- | whether this store keeps the pool
    keeps :: !Bool,
    -- | whether the thread takes no event and has none waiting, and the
    -- machine is linked and waits on no request, and no reading of the
    -- double-spend proofs is out
    quiet :: !Bool,
    -- | the fleet tip that the machine was last told of
    tip :: !(Maybe BlockHash),
    -- | how many events the thread has taken
    steps :: !Word64
  }
  deriving (Eq, Show)

-- | How the mirror stands now, as a t'Rest' says it.
runnerRest :: Runner -> STM Rest
runnerRest r = do
  keeps <- readTVar r.keeping
  steps <- readTVar r.steps
  busy <- readTVar r.taking
  readTVar r.loopNow >>= \case
    Nothing -> return Rest {keeps, quiet = False, tip = Nothing, steps}
    Just st -> do
      waiting <- waitingFor r st
      let quiet = not busy && not waiting && st.up && M.isIdle st.machine && not st.proofsOut
      return Rest {keeps, quiet, tip = st.atTip, steps}

-------------------------------------------------------------------------------
-- The worker
-------------------------------------------------------------------------------

-- | Carry out the requests, one at a time, in their order.
worker :: Runner -> IO a
worker r = forever $ do
  job <- atomically (readTQueue r.jobs)
  said <- case job of
    JobRead q -> answered q (AnsListed q <$> readPool r.config.link chain)
    JobFetch q ids -> answered q (AnsFetched q <$> fetchTxs r.config.link ids)
    JobSend q txs missing ->
      answered q $ do
        sent <- sendBack r.config.link chain txs
        return (AnsSent q (sent <> [(h, M.Unsent) | h <- missing]))
    JobProofs -> either (AnsProofsFailed . T.pack . show) AnsProofs <$> tryAny (proofList r.config.link)
  atomically (writeTQueue r.answers said)
  where
    chain = M.chainOf r.config.bounds
    answered q act = either (AnsFailed q . T.pack . show) id <$> tryAny act

-------------------------------------------------------------------------------
-- The machine's thread
-------------------------------------------------------------------------------

-- | Take each event, in turn, for as long as the store runs.
machineThread :: Runner -> IO a
machineThread r = do
  tip0 <- readTVarIO m.tip
  refills0 <- readTVarIO m.refills
  turns0 <- readTVarIO m.turns
  let loop0 =
        Loop
        { machine = M.start r.config.bounds,
          up = False,
          caughtUp = False,
          seenSession = Nothing,
          atTip = tip0,
          refillCount = refills0,
          turnCount = turns0,
          deadline = Nothing,
          everSynced = False,
          proofsOut = False,
          proofsAgain = False,
          written = Nothing,
          firstNext = False
        }
  ref <- newIORef loop0
  atomically (writeTVar r.loopNow (Just loop0))
  forever $ do
    st <- readIORef ref
    -- taken with the mark that the thread is busy, in one transaction, so
    -- that 'runnerRest' never sees an event gone from its queue and not
    -- yet handled
    event <- atomically $ do
      e <- next st
      writeTVar r.taking True
      modifyTVar' r.steps (+ 1)
      return e
    st' <- handleEvent r st event
    writeIORef ref st'
    atomically (writeTVar r.loopNow (Just st') >> writeTVar r.taking False)
  where
    m = r.config.member
    -- the next event, in this order; 'waitingFor' reads the same
    -- conditions without taking anything, and changes with it
    next st =
      sessionChanged st
        `orElse` leaseOver st
        `orElse` turned st
        `orElse` (Answered <$> readTQueue r.answers)
        `orElse` moved st
        `orElse` refilled st
        `orElse` (uncurry Message <$> readTBQueue r.heard)
    sessionChanged st = do
      s <- readTVar r.session
      if s /= st.seenSession then return (SessionChanged s) else retry
    leaseOver st = case st.deadline of
      Just d -> readTVar d >>= check >> return LeaseOver
      Nothing -> retry
    turned st = do
      t <- readTVar m.turns
      if t /= st.turnCount then return (Turn t) else retry
    moved st = do
      t <- readTVar m.tip
      if t /= st.atTip then return (Moved st.atTip t) else retry
    refilled st = do
      n <- readTVar m.refills
      if n /= st.refillCount then return (Refilled n) else retry

-- | Whether an event waits for the machine's thread, as 'machineThread'
-- would take it from this state: the same conditions, read without
-- taking anything. A new kind of event is added to both.
waitingFor :: Runner -> Loop -> STM Bool
waitingFor r st = do
  s <- readTVar r.session
  over <- maybe (return False) readTVar st.deadline
  t <- readTVar m.turns
  noAnswer <- isEmptyTQueue r.answers
  tip <- readTVar m.tip
  n <- readTVar m.refills
  noMessage <- isEmptyTBQueue r.heard
  return $
    s /= st.seenSession
      || over
      || t /= st.turnCount
      || not noAnswer
      || tip /= st.atTip
      || n /= st.refillCount
      || not noMessage
  where
    m = r.config.member

-- | Take one event.
handleEvent :: Runner -> Loop -> Event -> IO Loop
handleEvent r st = \case
  SessionChanged s -> relink r st {seenSession = s}
  LeaseOver -> do
    say r LevelWarn "This store let the keeping of the pool go: it took no turn for as long as its lease"
    atomically (writeTVar r.keeping False)
    relink r st {deadline = Nothing}
  Turn t -> leaseTurn r st {turnCount = t}
  Answered a -> answer r st a
  Moved old new -> fleetMoved r st {atTip = new} old new >>= relink r
  Refilled n
    | st.up -> feed r st {refillCount = n} PoolLost
    | otherwise -> return st {refillCount = n}
  Message n h
    | st.up && Just n == st.seenSession -> heardFrom r st h
    | otherwise -> return st

-- | Tell the machine whether it is linked, if that changed: the store
-- keeps the pool, its link is subscribed, and it has had the node's best
-- block once since it started ('ready').
relink :: Runner -> Loop -> IO Loop
relink r st0 = do
  keeps <- readTVarIO r.keeping
  st <-
    if keeps && isJust st0.seenSession && not st0.caughtUp
      then (\ready -> st0 {caughtUp = ready}) <$> r.config.ready
      else return st0
  let up = keeps && isJust st.seenSession && st.caughtUp
  case (st.up, up) of
    -- what the node published before is seen by the reading that this
    -- asks for: a first message heard before it needs nothing more
    (False, True) -> feed r st {up, firstNext = False} Linked
    (True, False) -> feed r st {up} Unlinked
    _ -> return st

-- | A turn of the member: take or renew the keeping, or let it go.
leaseTurn :: Runner -> Loop -> IO Loop
leaseTurn r st = do
  was <- readTVarIO r.keeping
  lease <- holdLease m.redis m.keys m.config.name m.config.lease
  case lease of
    NotHeld -> do
      when was (say r LevelInfo "This store no longer keeps the pool")
      atomically (writeTVar r.keeping False)
      st' <- relink r st {deadline = Nothing}
      readStatus r
      return st'
    _ -> do
      -- measured from before the call: the lease in Redis runs out after
      -- this one does
      d <- registerDelay (fromIntegral m.config.lease * 1000)
      st1 <-
        if was && lease == TakenAnew
          then do
            -- lost unseen and taken anew: Redis lost its data, or the
            -- lease ran out. Start from the pool again
            say r LevelInfo $
              "The keeping of the pool was lost unseen and taken anew: \
              \the mirror reads the mempool again"
            atomically (writeTVar r.keeping False)
            relink r st
          else return st
      unless was (say r LevelInfo "This store keeps the pool now: it mirrors the mempool of its node")
      atomically (writeTVar r.keeping True)
      st2 <- relink r st1 {deadline = Just d}
      writeStatus r st2 {written = Nothing}
  where
    m = r.config.member

-- | The key of the keeper's status in Redis, read by the stores that do
-- not keep, for their @\/health@.
statusKey :: FleetKeys -> ByteString
statusKey keys = keys.prefix <> "fleet:mirror"

-- | Write the keeper's status to Redis, for as long as a lease, if it
-- changed or was never written in this lease.
writeStatus :: Runner -> Loop -> IO Loop
writeStatus r st = do
  h <- readTVarIO r.health
  let value =
        C.unwords
          [ flag h.synced,
            flag h.primed,
            flag h.dirty,
            C.pack (show h.known),
            C.pack (show h.held)
          ]
  if st.written == Just value
    then return st
    else do
      ok <-
        handleAny (\_ -> return False) $
          either (const False) (const True)
            <$> R.runRedis m.redis (R.psetex (statusKey m.keys) (fromIntegral m.config.lease) value)
      return st {written = if ok then Just value else Nothing}
  where
    m = r.config.member
    flag b = if b then "1" else "0"

-- | Read the keeper's status from Redis, for a store that does not keep:
-- a pool that no store keeps is not in sync, and dirty.
readStatus :: Runner -> IO ()
readStatus r = do
  got <- handleAny (\_ -> return Nothing) $ either (const Nothing) id <$> R.runRedis m.redis (R.get (statusKey m.keys))
  let h = case C.words <$> got of
        Just [s, p, d, k, hd]
          | Just known <- readNum k,
            Just held <- readNum hd ->
              MempoolHealth
                { dirty = d == "1",
                  known,
                  held,
                  synced = s == "1",
                  primed = p == "1"
                }
        _ -> unsynced
  atomically (writeTVar r.health h)
  where
    m = r.config.member
    readNum b = case C.readInt b of
      Just (n, rest) | C.null rest, n >= 0 -> Just (fromIntegral n)
      _ -> Nothing

-- | A message of the node, while the machine is linked.
heardFrom :: Runner -> Loop -> Heard -> IO Loop
heardFrom r st = \case
  Missed -> do
    say r LevelDebug "A message of the node was lost: the mirror reads its mempool again"
    feed r st (M.Heard M.Broken M.Other)
  HeardFirst topic
    | topic == ours -> return st {firstNext = True}
    | otherwise -> return st
  HeardTxs hs -> case chain of
    -- Bitcoin Core says what its mempool does on @sequence@
    BitcoinCore -> return st
    BitcoinCashNode -> feedAll r st {firstNext = False} (marked (map M.Announced hs))
  HeardSequence evs -> case chain of
    BitcoinCore -> feedAll r st {firstNext = False} (marked (map ofSequence evs))
    BitcoinCashNode -> return st
  HeardBlock _ -> return st
  HeardProof _ -> askProofs r st
  where
    chain = M.chainOf r.config.bounds
    -- the topic whose messages the machine hears
    ours = case chain of
      BitcoinCore -> "sequence"
      BitcoinCashNode -> "hashtx"
    ofSequence e = case sequenceHeard e of
      Just h -> h
      Nothing -> M.Other
    -- the first of a run is the first of the subscription, if it is
    marked = zipWith M.Heard ((if st.firstNext then M.First else M.Unbroken) : repeat M.Unbroken)

-- | Ask the node for its double-spend proofs, on Bitcoin Cash Node: once
-- at a time, and once more after it if asked meanwhile.
askProofs :: Runner -> Loop -> IO Loop
askProofs r st
  | M.chainOf r.config.bounds /= BitcoinCashNode = return st
  | st.proofsOut = return st {proofsAgain = True}
  | otherwise = do
      atomically (writeTQueue r.jobs JobProofs)
      return st {proofsOut = True, proofsAgain = False}

-- | A move of the fleet tip. While the store keeps the pool, its records
-- follow the pool: what the blocks confirmed leaves them, and what a
-- reorganisation gave back to the pool enters them. Then the machine is
-- told.
fleetMoved :: Runner -> Loop -> Maybe BlockHash -> Maybe BlockHash -> IO Loop
fleetMoved r st old new = do
  keeps <- readTVarIO r.keeping
  case (old, new) of
    _ | not keeps -> return st
    (_, Nothing) -> return st
    (Nothing, Just _) -> feed r st (StoreMoved M.Forward)
    (Just o, Just n) ->
      tryAny (wayBetween m.views m.db (Just o) n) >>= \case
        Right (Way b) -> do
          now <- seconds
          let gone = [txHash td.tx | td <- b.added]
              back = [(td.tx, now) | td <- b.abandoned, not (coinbase td.tx)]
          RocksDB.write m.db.db (changeOps back gone)
          feed r st (StoreMoved (if b.reorganised then M.Back else M.Forward))
        Right _ -> feed r st (StoreMoved M.Back)
        Left e -> do
          say r LevelWarn ("The way between two tips of the fleet could not be read: " <> T.pack (show e))
          feed r st (StoreMoved M.Back)
  where
    m = r.config.member

-- | An answer of the node.
answer :: Runner -> Loop -> Answer -> IO Loop
answer r st = \case
  AnsListed q got ->
    tryAny (keptNow r) >>= \case
      Right kept -> do
        say r LevelDebug . T.unwords $
          [ "The node lists",
            T.pack (show (length got.ids)),
            "transactions, and the store keeps",
            T.pack (show (length kept))
          ]
        -- the node's chain was the store's while it listed its mempool:
        -- its best block, before and after the list, is the fleet tip
        -- that the machine was last told of
        let onTip = got.before == got.after && Just got.before == st.atTip
        st' <- feed r st (Listed q Listing {node = got.ids, sequence = got.sequence, kept, onTip})
        askProofs r st'
      -- the fleet tip moved while the pool was read: nothing is wrong
      -- with the node, and the reading is made again at that move
      Left e | Just TipMoved <- fromException e -> do
        say r LevelDebug "The fleet tip moved while the mirror read the pool: it reads the node's mempool at the move"
        feed r st (Unread q)
      Left e -> do
        say r LevelWarn ("The mirror could not read what the store keeps: " <> T.pack (show e))
        feed r st (Failed q)
  AnsFetched q got -> feed r st (Fetched q got)
  AnsSent q got -> do
    let count outcome = length [() | (_, o) <- got, o == outcome]
        unsent = count M.Unsent
    unless (null got) . say r LevelInfo $
      T.unwords
        [ "The node was given back",
          T.pack (show (length got - unsent)),
          "transactions that the store keeps and it lacked, and refused",
          T.pack (show (count M.Refused)) <> ";",
          T.pack (show unsent),
          "more were not sent: the store no longer has them"
        ]
    feed r st (SentBack q got)
  AnsFailed q why -> do
    say r LevelWarn ("A request of the mirror to the node failed: " <> why)
    feed r st (Failed q)
  AnsProofs ps -> do
    ok <- handleAny (\_ -> return False) (writeProofSet m.redis m.keys ps)
    unless ok (say r LevelWarn "The double-spend proofs of the node could not be written to Redis")
    let st' = st {proofsOut = False}
    if st.proofsAgain then askProofs r st' else return st'
  AnsProofsFailed why -> do
    say r LevelWarn ("The double-spend proofs of the node could not be read: " <> why)
    return st {proofsOut = False}
  where
    m = r.config.member

-- | What the store keeps, for a reading: its records and the pool at the
-- fleet tip, each once, with whether the pool has it. A transaction that
-- the store's database has in a block, while the fleet tip is behind the
-- store's best block, is left out: the pool keeps it until the tip moves
-- to that block. At the store's best block, a record that a block
-- confirmed is deleted.
keptNow :: Runner -> IO [Kept TxHash]
keptNow r = do
  records <- readRecords m.db.db
  (poolIds, bodiesOf) <- poolAtTip r
  tip <- readTVarIO m.tip
  best <- Q.getBestBlock m.db
  let lagging = tip /= best
      inPool = HashSet.fromList (map snd poolIds)
      recorded = HashSet.fromList [txHash rec.tx | rec <- records]
      fromRecords =
        [ Kept {txid = txHash rec.tx, time = fromIntegral (max 0 rec.time), parents = parentsOf rec.tx, pooled}
        | rec <- records,
          let pooled = HashSet.member (txHash rec.tx) inPool
        ]
      poolOnly = [(t, h) | (t, h) <- poolIds, not (HashSet.member h recorded)]
  bodies <- bodiesOf (map snd poolOnly)
  let byId = HashMap.fromList [(txHash td.tx, td.tx) | Just td <- bodies]
      fromPool =
        [ Kept {txid = h, time = t, parents = maybe [] parentsOf (HashMap.lookup h byId), pooled = True}
        | (t, h) <- poolOnly
        ]
      everything = fromRecords <> fromPool
  if lagging
    then do
      ahead <- forM everything $ \k -> (k,) <$> confirmedHere k.txid
      return [k | (k, False) <- ahead]
    else do
      -- a record of a transaction that a block at the fleet tip or below
      -- confirmed, which the pool no longer has: written by this store
      -- when it last kept the pool, before that block. It is no longer
      -- the store's to keep, and goes
      stale <- forM [k | k <- fromRecords, not k.pooled] $ \k -> (k.txid,) <$> confirmedHere k.txid
      let gone = HashSet.fromList [h | (h, True) <- stale]
      unless (HashSet.null gone) (RocksDB.write m.db.db (changeOps [] (HashSet.toList gone)))
      return [k | k <- everything, not (HashSet.member k.txid gone)]
  where
    m = r.config.member
    confirmedHere h = maybe False (\td -> not td.deleted && confirmed td.block) <$> Q.getTxData m.db h

-- | The ids of the pool at the fleet tip as Redis has it, with the time
-- that each entered, and a way to read bodies at that tip. Empty if the
-- fleet has no tip.
poolAtTip :: Runner -> IO ([(Word64, TxHash)], [TxHash] -> IO [Maybe TxData])
poolAtTip r =
  memberTip m >>= \case
    Nothing -> return ([], \_ -> return [])
    Just tip -> do
      let pool = redisPool m.db.net m.redis m.keys tip (return ())
      ids <- pool.page 0 0
      return (ids, \hs -> map fst . concat <$> mapM pool.bodies (chunks hs))
  where
    m = r.config.member

-- | Pieces of a thousand.
chunks :: [a] -> [[a]]
chunks [] = []
chunks xs = let (a, b) = splitAt 1000 xs in a : chunks b

-- | The transactions that a transaction spends from.
parentsOf :: Tx -> [TxHash]
parentsOf tx = [i.outpoint.hash | i <- tx.inputs, i.outpoint /= nullOutPoint]

coinbase :: Tx -> Bool
coinbase tx = any ((== nullOutPoint) . (.outpoint)) tx.inputs

-- | Give the machine inputs, one after the other.
feedAll :: Runner -> Loop -> [Input TxHash NodeTx] -> IO Loop
feedAll r = go
  where
    go st [] = return st
    go st (i : is) = feed r st i >>= \st' -> go st' is

-- | Give the machine an input, and carry out what it says, in order.
feed :: Runner -> Loop -> Input TxHash NodeTx -> IO Loop
feed r st input = do
  let (machine, outs) = M.step input st.machine
  carry r st {machine} outs

-- | Carry out the outputs of the machine, in their order. The answer of
-- the pool to an offer is an input of its own, whose outputs are carried
-- out before those that came after the offer.
carry :: Runner -> Loop -> [Output TxHash NodeTx] -> IO Loop
carry r st = \case
  [] -> settled r st
  out : rest -> case out of
    Ask req -> do
      job <- case req of
        ReadPool q -> do
          say r LevelDebug "The mirror reads the mempool of the node"
          return (JobRead q)
        Fetch q ids -> return (JobFetch q ids)
        SendBack q ids -> do
          found <- forM ids $ \h -> (h,) <$> bodyOf r h
          return (JobSend q [tx | (_, Just tx) <- found] [h | (h, Nothing) <- found])
      atomically (writeTQueue r.jobs job)
      carry r st rest
    -- with the time at which the node took it, which every store and
    -- every fleet that follows the node shows alike
    Add h got -> do
      taken <-
        memberOffer m got.time got.tx >>= \case
          -- the pool has it: the store keeps a record of it
          Pooled -> M.Taken <$ RocksDB.write m.db.db (changeOps [(got.tx, fromIntegral got.time)] [])
          -- a block of the store's view has it: nothing enters the pool,
          -- and nothing is recorded, but nothing is owed either
          InBlock -> return M.InBlock
          Orphaned _ -> return M.NotTaken
          Coinbase -> return M.NotTaken
          Again -> return M.NotTaken
      let (machine, outs) = M.step (Offered h taken) st.machine
      carry r st {machine} (outs <> rest)
    Remove h why -> do
      -- what leaves is kept as gone at the height of the fleet tip, so
      -- that a block that spends what it spent marks it replaced; a tip
      -- that the database does not have yet keeps nothing, and says so
      height <- maybe (return Nothing) (fmap (fmap (.height)) . Q.getBlock m.db) st.atTip
      when (isNothing height) . say r LevelWarn . T.unwords $
        [ "The fleet tip is not in the database: what replaces",
          T.pack (show h),
          "will not be told for it"
        ]
      let withdraw = case height of
            Just at -> poolWithdrawGone m.redis m.keys 32 at
            Nothing -> poolWithdrawNow m.redis m.keys 32
      -- a move of the tip holds the pool: nothing changes, and the
      -- machine reads the node's mempool again at the move
      withdraw [encode h] >>= \case
        Nothing -> do
          say r LevelDebug ("A move of the tip held the pool: not taken out now, " <> T.pack (show h))
          let (machine, outs) = M.step (NotRemoved h) st.machine
          carry r st {machine} (outs <> rest)
        Just _ -> do
          RocksDB.write m.db.db (changeOps [] [h])
          say r LevelDebug ("A transaction left the pool, " <> T.pack (show why) <> ": " <> T.pack (show h))
          carry r st rest
    Resubscribe -> do
      say r LevelWarn "The mirror subscribes to the node again"
      atomically (modifyTVar' r.resubscribe (+ 1))
      carry r st rest
  where
    m = r.config.member

-- | The body of a transaction that the store keeps: its record, or the
-- pool's.
bodyOf :: Runner -> TxHash -> IO (Maybe Tx)
bodyOf r h =
  readRecord m.db.db h >>= \case
    Just rec -> return (Just rec.tx)
    Nothing -> do
      (_, bodies) <- poolAtTip r
      bodies [h] >>= \case
        [Just td] -> return (Just td.tx)
        _ -> return Nothing
  where
    m = r.config.member

-- | After a step: how the mempool stands now, for @\/health@, and for the
-- stores that do not keep.
settled :: Runner -> Loop -> IO Loop
settled r st = do
  let mach = st.machine
      dirty = not st.up || M.isDirty mach
      -- in sync once all that the last reading named is taken in, and
      -- not dirty since: what the node takes after that is fetched as it
      -- comes, which leaves it in sync ('M.isSynced')
      synced = not dirty && M.isSynced mach
      primed = st.everSynced || synced
      inFetch = maybe 0 (length . snd) (M.fetching mach)
      h =
        MempoolHealth
          { dirty,
            known = fromIntegral (length (M.wanted mach) + inFetch),
            held = fromIntegral (M.held mach),
            synced,
            primed
          }
  atomically $ do
    writeTVar r.health h
    writeTVar r.pending inFetch
  keeps <- readTVarIO r.keeping
  let st' = st {everSynced = primed}
  if keeps then writeStatus r st' else return st'

-- | The time, in seconds.
seconds :: IO Int64
seconds = round <$> getPOSIXTime

say :: Runner -> LogLevel -> T.Text -> IO ()
say r level = logAt level r.config.logger
