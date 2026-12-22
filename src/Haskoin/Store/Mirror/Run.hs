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
-- The lease is taken or renewed at each turn of the store's member
-- ('Haskoin.Store.Fleet.Member.memberTurn'), the clock that the reports
-- of the fleet already have, and the keeper moves the fleet tip in the
-- same turn; the mirror hears after each turn whether its store keeps. A
-- lease cannot exist without a clock: this one reads nothing of the node,
-- and bounds how long a pool goes without a keeper once its keeper stops,
-- by the length of a lease and a turn.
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
-- * The count of refills of the member: the pool lost what it had, as the
--   pool started again, the machine's @PoolLost@.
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
-- * __Add__: a put into the pool
--   ('Haskoin.Store.Fleet.Member.memberPut'). The machine is told
--   whether the pool took it: it takes all that the keeper gives it,
--   unless the keeper finds no output that the transaction spends.
-- * __Remove__: a withdrawal from the pool, with what spends from it.
--   What left beyond the ids removed is told to the machine
--   (@Dragged@), which fetches it again: the node may still have some.
--
-- Nothing of the pool is kept in the store's own database: the node keeps
-- its mempool, and after any loss the pool is mirrored from it again.
--
-- = The store's pool, as the machine sees it
--
-- A reading lists what the store keeps: the ids of the pool at the fleet
-- tip, and nothing else of it, read in pieces at one version
-- ('Haskoin.Store.Fleet.Redis.poolIds'). The fleet tip can be behind the
-- keeper's own best block, while another store of the fleet has not taken a
-- block yet. A transaction that the keeper's database has in a block, and the fleet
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
-- that the node took and confirmed while the stores were apart. Nothing is
-- taken from the keeper's database: on Bitcoin Cash Node, which announces
-- every transaction of a block, that would put into the pool transactions
-- of a block that the node never had in its mempool.
--
-- = Double-spend proofs
--
-- On Bitcoin Cash Node, the keeper reads the node's proofs
-- (@getdsprooflist 3@) when the node publishes one (@hashds@) and after
-- each reading of the mempool, which a block causes, and writes them to
-- Redis whole, as the node shows them ("Haskoin.Store.Fleet.Proofs"),
-- where @\/dsproof@ reads them.
--
-- = The timing of the pool after a block
--
-- The keeper measures how long the pool takes to be in step with its node
-- again after each block, and sends it to StatsD (@BlockTimings@): from
-- the end of the import ('Haskoin.Store.Fleet.Member.noteBest') to the
-- first state after a step at which the fleet tip is at that block and the
-- machine is in sync and quiet ('blockTimed'). It only observes: nothing
-- that the machine or the fleet does reads it, and it waits on nothing.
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

    -- * For the tests
    Rest (..),
    runnerRest,
    Timed (..),
    blockTimed,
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
import Control.Exception (finally, try)
import Control.Monad (forM, forM_, forever, unless, when)
import Data.ByteString (ByteString)
import Data.Bytewise (decode)
import Data.HashSet qualified as HashSet
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin (BlockHash, KnownNetwork, Net, TxHash)
import Haskoin.Store.Data (confirmed)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Fleet.Lease (Lease (..), Tenure, releaseLease)
import Haskoin.Store.Fleet.Member
  ( Between (..),
    BlockStart (..),
    Member (..),
    MemberConfig (..),
    PutResult (..),
    Way (..),
    memberPut,
    memberTip,
    memberWithdraw,
    wayBetween,
  )
import Haskoin.Store.Fleet.Pool.Decide (Shortfall (..))
import Haskoin.Store.Fleet.Proofs (ProofEntry, writeProofSet)
import Haskoin.Store.Fleet.Redis
  ( KeeperStatus (..),
    TipMoved (..),
    fleetShortfall,
    keeperRestored,
    keeperSaid,
    keeperSay,
    keeperStatus,
    newPin,
    poolIds,
  )
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Mirror (Chain (..), Input (..), Listing (..), Output (..), Request (..))
import Haskoin.Store.Mirror qualified as M
import Haskoin.Store.Mirror.Node (NodeTx (..), PoolRead (..), fetchTxs, proofList, readPool, sequenceHeard)
import Haskoin.Store.Node.Link (Heard (..), NodeLink)
import Haskoin.Store.NodeHealth (MirrorHealth (..))
import System.Metrics.StatsD
  ( StatCounter,
    StatGauge,
    StatTiming,
    Stats,
    addTiming,
    incrementCounter,
    newStatCounter,
    newStatGauge,
    newStatTiming,
    setGauge,
  )

-- | What the runner needs.
data RunConfig (n :: Net) = RunConfig
  { -- | the node's kind and the bounds of the machine
    bounds :: !M.Config,
    -- | the link to the node, whose calls the worker makes
    link :: !(NodeLink n),
    -- | the store as a member of its fleet: the pool, the tip, the lease
    member :: !(Member n),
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
  | JobProofs

-- | What the node answered.
data Answer (n :: Net)
  = AnsListed !M.Req !PoolRead
  | AnsFetched !M.Req ![(TxHash, Maybe (NodeTx n))]
  | AnsFailed !M.Req !T.Text
  | AnsProofs ![ProofEntry]
  | AnsProofsFailed !T.Text

-- | The mirror of a store that follows a node.
data Runner (n :: Net) = Runner
  { config :: !(RunConfig n),
    -- | what the node published, with the number of the session it was
    -- heard in: bounded, so that a store that cannot keep up makes its
    -- link wait, and the node drops what it cannot send, which the
    -- counter of the topic then shows
    heard :: !(TBQueue (Int, Heard)),
    answers :: !(TQueue (Answer n)),
    jobs :: !(TQueue Job),
    -- | the session of the link that is subscribed now
    session :: !(TVar (Maybe Int)),
    -- | how many sessions were subscribed
    sessions :: !(TVar Int),
    -- | how many times the machine said to subscribe again
    resubscribe :: !(TVar Int),
    -- | the tenure in which this store keeps the pool now, if it does
    -- ("Haskoin.Store.Fleet.Lease"): every write of the keeper names it
    keeping :: !(TVar (Maybe Tenure)),
    -- | how the mempool stands, as @\/health@ reads it
    health :: !(TVar MirrorHealth),
    -- | the ids of the fetch out
    pending :: !(TVar Int),
    -- | the state of the machine's thread as it left its last event,
    -- once it has one, and whether it is taking an event now: what
    -- 'runnerRest' reads
    loopNow :: !(TVar (Maybe Loop)),
    taking :: !(TVar Bool),
    -- | how many events the thread has taken
    steps :: !(TVar Word64),
    -- | how many whole readings of the node's mempool the machine asked
    -- for, sweeps left out ('M.sweeping')
    readings :: !(TVar Word64),
    -- | how many losses of the topic that the machine hears it was told
    -- of, the first of each session left out ('M.Broken')
    losses :: !(TVar Word64),
    -- | the same, sent to StatsD (@store.mempool_lost@), if the member
    -- has a client
    lostCount :: !(Maybe StatCounter),
    -- | the timing of the pool after a block, if the member has a StatsD
    -- client
    timings :: !(Maybe BlockTimings)
  }

-- | StatsD metrics of the pool after a block, which the keeper alone
-- sends, one sample for each measure that it ends (see t'BlockStart'). Both
-- start at the end of the import of the block.
data BlockTimings = BlockTimings
  { -- | milliseconds until the pool is in step with the node again
    -- (@store.block_pool@)
    pool :: !StatTiming,
    -- | milliseconds until the keeper moved the fleet tip to the block,
    -- which took out of the pool what the block confirmed: the first part
    -- of the time of the pool (@store.block_tip@)
    tip :: !StatTiming,
    -- | the same times of the latest measure, as gauges that keep their
    -- value until the next one (@store.last_block_pool_ms@ and
    -- @store.last_block_tip_ms@), as @store.last_block_ms@ is to the import
    -- ("Haskoin.Store.BlockStore.Import", @StoreMetrics@): a timing has a
    -- value only in the second of its block
    lastPool :: !StatGauge,
    lastTip :: !StatGauge
  }

-- | Register the metrics of the pool after a block. Every sample is sent:
-- there is one a block at most.
newBlockTimings :: Stats -> IO BlockTimings
newBlockTimings s = do
  pool <- newStatTiming s "store.block_pool" 1
  tip <- newStatTiming s "store.block_tip" 1
  lastPool <- newStatGauge s "store.last_block_pool_ms" 0
  lastTip <- newStatGauge s "store.last_block_tip_ms" 0
  return BlockTimings {pool, tip, lastPool, lastTip}

-- | What becomes of the measure of the pool after a block at a state after
-- a step ('blockTimed').
data Timed
  = -- | it goes on
    Wait
  | -- | it is given up, and nothing is sent
    Drop
  | -- | it ends now, and the fleet tip moved to its block at this instant
    -- of the monotonic clock
    Done !Word64
  deriving (Eq, Show)

-- | What becomes of the measure of the pool after a block, at a state after
-- a step: the tenure in which the store keeps, if it does; whether the
-- machine is linked; whether it is in step; the fleet tip that it was
-- last told of; and the measure.
--
-- * Another tenure than the measure's, or none, or a machine that is not
--   linked, drops it: what the pool does then is not the keeper's work
--   after a block, and a measure across it would mix the two.
-- * Until the fleet tip is at the measure's block, it goes on.
-- * At that block, it ends at the first state in step: linked, in sync
--   ('Haskoin.Store.Mirror.isSynced') and quiet
--   ('Haskoin.Store.Mirror.isQuiet'). In sync alone would end it at once
--   on Bitcoin Core, where a forward move owes no reading; quiet adds
--   that nothing is left to fetch, refused or asked for. Under traffic
--   that never pauses, a fetch is out at almost every state, and the
--   measure ends late, at the first pause.
-- * A fleet tip at the measure's block that this keeper did not move
--   there drops it: it was there before the import, and no move is
--   measured.
blockTimed :: Maybe Tenure -> Bool -> Bool -> Maybe BlockHash -> BlockStart -> Timed
blockTimed keeping linked inStep atTip s
  | keeping /= Just s.tenure || not linked = Drop
  | atTip /= Just s.block = Wait
  | otherwise = case s.moved of
      Nothing -> Drop
      Just t
        | inStep -> Done t
        | otherwise -> Wait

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
    -- | whether the pool was emptied, or the store took the keeping,
    -- since the machine was last in sync (@refilling@ of t'MirrorHealth')
    filling :: !Bool,
    -- | a reading of the proofs is out, and whether another is owed
    proofsOut :: !Bool,
    proofsAgain :: !Bool,
    -- | the status last written to Redis
    written :: !(Maybe ByteString),
    -- | the whole reading last asked in this tenure, with the counts of
    -- reorganisations and of restarts that Redis had before it was asked
    -- ('askRead')
    readAfter :: !(Maybe (M.Req, (Maybe Integer, Maybe Integer))),
    -- | those counts for the last whole reading that the machine took in
    -- this tenure ('restoredBy')
    covered :: !(Maybe (Maybe Integer, Maybe Integer)),
    -- | the counts last said restored in Redis in this lease
    -- ('sayRestoredBy')
    restoredSaid :: !(Maybe (Maybe Integer, Maybe Integer)),
    -- | whether the next message of the machine's topic is the first of
    -- the subscription ('Haskoin.Store.Node.Link.HeardFirst'), heard since
    -- the machine was linked
    firstNext :: !Bool
  }

-- | What wakes the machine's thread.
data Event (n :: Net)
  = SessionChanged !(Maybe Int)
  | LeaseOver
  | Turn !Word64
  | Answered !(Answer n)
  | Moved !(Maybe BlockHash) !(Maybe BlockHash)
  | Refilled !Int
  | Message !Int !Heard

-- | The health of a mempool that is not mirrored: not in sync, and dirty.
-- It is never unknown.
unsynced :: MirrorHealth
unsynced =
  MirrorHealth
    { dirty = True,
      known = 0,
      held = 0,
      synced = False,
      primed = False,
      refilling = False
    }

-- | Run the mirror of a store while an action runs.
withRunner :: (KnownNetwork n) => RunConfig n -> (Runner n -> IO a) -> IO a
withRunner config action = do
  heard <- newTBQueueIO 10000
  answers <- newTQueueIO
  jobs <- newTQueueIO
  session <- newTVarIO Nothing
  sessions <- newTVarIO 0
  resubscribe <- newTVarIO 0
  keeping <- newTVarIO Nothing
  health <- newTVarIO unsynced
  pending <- newTVarIO 0
  loopNow <- newTVarIO Nothing
  taking <- newTVarIO False
  steps <- newTVarIO 0
  readings <- newTVarIO 0
  losses <- newTVarIO 0
  lostCount <- mapM (\s -> newStatCounter s "store.mempool_lost" 1) m.config.stats
  timings <- mapM newBlockTimings m.config.stats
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
            steps,
            readings,
            losses,
            lostCount,
            timings
          }
  -- the keeping is given up once both threads have stopped, so that
  -- nothing of this store writes the pool after it ('releaseLease')
  ( withAsync (worker r) $ \w ->
      withAsync (machineThread r) $ \t -> link w >> link t >> action r
    )
    `finally` letGo r
  where
    letGo _ = do
      tenure <- readTVarIO m.keeping
      forM_ tenure $ \t -> releaseLease m.redis m.keys t m.config.lease
    m = config.member

-- | The subscription of a session of the link is made: the first thing
-- heard in it.
runnerSubscribed :: Runner n -> IO ()
runnerSubscribed r = atomically $ do
  n <- (+ 1) <$> readTVar r.sessions
  writeTVar r.sessions n
  writeTVar r.session (Just n)

-- | The session of the link ended.
runnerUnsubscribed :: Runner n -> IO ()
runnerUnsubscribed r = atomically (writeTVar r.session Nothing)

-- | Something that the node published, in the session subscribed now.
-- Kept for the machine only while the store keeps the pool; it waits
-- while the machine is a bounded number of messages behind.
runnerHeard :: Runner n -> Heard -> IO ()
runnerHeard r h = atomically $ do
  keeps <- isJust <$> readTVar r.keeping
  s <- readTVar r.session
  case s of
    Just n | keeps -> writeTBQueue r.heard (n, h)
    _ -> return ()

-- | An action that waits until the machine says to subscribe again after
-- now: the session of the link ends then.
awaitResubscribe :: Runner n -> IO (STM ())
awaitResubscribe r = do
  n <- readTVarIO r.resubscribe
  return (readTVar r.resubscribe >>= check . (/= n))

-- | How the mempool stands, for @\/health@.
runnerHealth :: Runner n -> STM MirrorHealth
runnerHealth r = readTVar r.health

-- | The ids of the fetch out, for @pending@ of the check @mempool@ of @\/health@.
runnerPending :: Runner n -> STM Int
runnerPending r = readTVar r.pending

-- | Whether this store keeps the pool now.
runnerKeeps :: Runner n -> STM Bool
runnerKeeps r = isJust <$> readTVar r.keeping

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
    steps :: !Word64,
    -- | how many whole readings of the node's mempool the machine asked
    -- for: a test sees by it that a block made none
    readings :: !Word64,
    -- | how many losses of its topic the machine was told of, each of
    -- which owes a reading: a test sees by it which readings a loss made
    losses :: !Word64
  }
  deriving (Eq, Show)

-- | How the mirror stands now, as a t'Rest' says it.
runnerRest :: Runner n -> STM Rest
runnerRest r = do
  keeps <- isJust <$> readTVar r.keeping
  steps <- readTVar r.steps
  readings <- readTVar r.readings
  losses <- readTVar r.losses
  busy <- readTVar r.taking
  readTVar r.loopNow >>= \case
    Nothing -> return Rest {keeps, quiet = False, tip = Nothing, steps, readings, losses}
    Just st -> do
      waiting <- waitingFor r st
      let quiet = not busy && not waiting && st.up && M.isIdle st.machine && not st.proofsOut
      return Rest {keeps, quiet, tip = st.atTip, steps, readings, losses}

-------------------------------------------------------------------------------
-- The worker
-------------------------------------------------------------------------------

-- | Carry out the requests, one at a time, in their order.
worker :: (KnownNetwork n) => Runner n -> IO a
worker r = forever $ do
  job <- atomically (readTQueue r.jobs)
  began <- getMonotonicTimeNSec
  said <- case job of
    JobRead q -> answered q (AnsListed q <$> readPool r.config.link chain)
    JobFetch q ids -> answered q (AnsFetched q <$> fetchTxs r.config.link ids)
    JobProofs -> either (AnsProofsFailed . T.pack . show) AnsProofs <$> tryAny (proofList r.config.link)
  ended <- getMonotonicTimeNSec
  -- what each call of the mirror costs the node: where the time of the
  -- pool after a block goes (@docs\/mempool-mirror.md@)
  let took = T.pack (show ((ended - began) `div` 1000000)) <> " ms"
  case said of
    AnsListed _ got ->
      say r LevelDebug . T.unwords $
        ["The node listed", T.pack (show (length got.ids)), "transactions of its mempool in", took]
    AnsFetched _ got ->
      say r LevelDebug . T.unwords $
        [ "The node gave",
          T.pack (show (length [() | (_, Just _) <- got])),
          "of",
          T.pack (show (length got)),
          "transactions fetched in",
          took
        ]
    _ -> return ()
  atomically (writeTQueue r.answers said)
  where
    chain = M.chainOf r.config.bounds
    answered q act = either (AnsFailed q . T.pack . show) id <$> tryAny act

-------------------------------------------------------------------------------
-- The machine's thread
-------------------------------------------------------------------------------

-- | Take each event, in turn, for as long as the store runs.
machineThread :: (KnownNetwork n) => Runner n -> IO a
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
            filling = False,
            proofsOut = False,
            proofsAgain = False,
            written = Nothing,
            readAfter = Nothing,
            covered = Nothing,
            restoredSaid = Nothing,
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
waitingFor :: Runner n -> Loop -> STM Bool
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
handleEvent :: (KnownNetwork n) => Runner n -> Loop -> Event n -> IO Loop
handleEvent r st = \case
  SessionChanged s -> relink r st {seenSession = s}
  LeaseOver -> do
    say r LevelWarn "This store let the keeping of the pool go: it took no turn for as long as its lease"
    atomically (writeTVar r.keeping Nothing)
    relink r st {deadline = Nothing}
  Turn t -> leaseTurn r st {turnCount = t}
  Answered a -> answer r st a
  Moved old new -> fleetMoved r st {atTip = new} old new >>= relink r
  Refilled n
    | st.up -> feed r st {refillCount = n, filling = True} PoolLost
    | otherwise -> return st {refillCount = n, filling = True}
  Message n h
    | st.up && Just n == st.seenSession -> heardFrom r st h
    | otherwise -> return st

-- | Tell the machine whether it is linked, if that changed: the store
-- keeps the pool, its link is subscribed, and it has had the node's best
-- block once since it started ('ready').
relink :: (KnownNetwork n) => Runner n -> Loop -> IO Loop
relink r st0 = do
  keeps <- isJust <$> readTVarIO r.keeping
  st <-
    if keeps && isJust st0.seenSession && not st0.caughtUp
      then (\ready -> st0 {caughtUp = ready}) <$> r.config.ready
      else return st0
  let up = keeps && isJust st.seenSession && st.caughtUp
  case (st.up, up) of
    -- what the node published before is seen by the reading that this
    -- asks for: a first message heard before it needs nothing more
    (False, True) -> do
      -- a measure of the pool after a block that started before the link
      -- is not the work of this link ('blockTimed')
      atomically (writeTVar r.config.member.started Nothing)
      feed r st {up, firstNext = False} Linked
    (True, False) -> feed r st {up} Unlinked
    _ -> return st

-- | A turn of the member, which took or renewed the keeping, or let it go
-- ('Haskoin.Store.Fleet.Member.memberTurn'): the mirror runs while its
-- store keeps.
leaseTurn :: (KnownNetwork n) => Runner n -> Loop -> IO Loop
leaseTurn r st = do
  mine <- readTVarIO r.keeping
  held <- readTVarIO m.keeping
  let was = isJust mine
      lease = case held of
        Nothing -> NotHeld
        Just t
          | Just t == mine -> Renewed
          | otherwise -> TakenAnew t
  case lease of
    NotHeld -> do
      when was (say r LevelInfo "This store no longer keeps the pool")
      atomically (writeTVar r.keeping Nothing)
      st' <- relink r st {deadline = Nothing}
      readStatus r
      return st'
    _ -> do
      -- measured from after the member's turn, which took or renewed the
      -- lease in Redis before it moved the tip: this one may run out
      -- after the one in Redis, by as long as the turn took. A write of
      -- the mirror meanwhile is refused once another store keeps, by the
      -- tenure that it names
      d <- registerDelay (fromIntegral m.config.lease * 1000)
      st1 <-
        if was && lease /= Renewed
          then do
            -- lost unseen and taken anew: the lease ran out, or Redis was
            -- emptied under it. Start from the pool again
            say r LevelInfo $
              "The keeping of the pool was lost unseen and taken anew: \
              \the mirror reads the mempool again"
            atomically (writeTVar r.keeping Nothing)
            relink r st
          else return st
      unless was (say r LevelInfo "This store keeps the pool now: it mirrors the mempool of its node")
      -- a new tenure fills the pool from its node's mempool until it is in
      -- sync: Redis may have lost it, and another keeper's node had
      -- another mempool (@filling@)
      st1' <- case lease of
        -- and counts read before it no longer count: they may be those of
        -- a Redis that lost its data since ('sayRestoredBy')
        TakenAnew t ->
          st1 {filling = True, readAfter = Nothing, covered = Nothing}
            <$ atomically (writeTVar r.keeping (Just t))
        _ -> return st1
      st2 <- relink r st1' {deadline = Just d}
      shown <- readTVarIO r.health
      st3 <- sayRestoredBy r shown.synced st2 {restoredSaid = Nothing}
      writeStatus r st3 {written = Nothing}
  where
    m = r.config.member

-- | Write the keeper's status to Redis (the type t'KeeperStatus',
-- @fleet:says@), under its tenure, if it changed or was never written in
-- this lease. Only the status of the tenure that runs is read
-- ('Haskoin.Store.Fleet.Redis.keeperSaid'): the status of a keeper that
-- stopped goes with its tenure.
writeStatus :: Runner n -> Loop -> IO Loop
writeStatus r st = do
  h <- readTVarIO r.health
  tenure <- readTVarIO r.keeping
  let status =
        KeeperStatus
          { synced = h.synced,
            primed = h.primed,
            dirty = h.dirty,
            known = fromIntegral h.known,
            held = fromIntegral h.held,
            refilling = h.refilling
          }
      value = keeperStatus status
  case tenure of
    Nothing -> return st
    Just _ | st.written == Just value -> return st
    Just t -> do
      ok <- keeperSay m.redis m.keys t status
      return st {written = if ok then Just value else Nothing}
  where
    m = r.config.member

-- | Read the keeper's status from Redis, for a store that does not keep:
-- a pool that no store keeps is not in sync, and dirty.
readStatus :: Runner n -> IO ()
readStatus r = do
  got <- keeperSaid m.redis m.keys
  let h = case got of
        Just s ->
          MirrorHealth
            { dirty = s.dirty,
              known = fromIntegral s.known,
              held = fromIntegral s.held,
              synced = s.synced,
              primed = s.primed,
              refilling = s.refilling
            }
        Nothing -> unsynced
  atomically (writeTVar r.health h)
  where
    m = r.config.member

-- | A message of the node, while the machine is linked.
heardFrom :: (KnownNetwork n) => Runner n -> Loop -> Heard -> IO Loop
heardFrom r st = \case
  -- a loss of another topic says nothing of the machine's: each topic
  -- has its own counter, and a lost block is the follower's. A lost
  -- proof is read again at once, without a reading of the mempool
  Missed (Just topic)
    | topic == "hashds" -> do
        say r LevelDebug "Double-spend proofs of the node were lost: the mirror reads its proofs again"
        askProofs r st
    | topic /= ours -> do
        say r LevelDebug . T.unwords $
          ["Messages of the topic", T.pack (show topic), "were lost, which the mirror does not hear"]
        return st
  Missed _ -> do
    say r LevelDebug "A message of the node was lost: the mirror reads its mempool again"
    atomically (modifyTVar' r.losses (+ 1))
    forM_ r.lostCount (`incrementCounter` 1)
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
askProofs :: Runner n -> Loop -> IO Loop
askProofs r st
  | M.chainOf r.config.bounds /= BitcoinCashNode = return st
  | st.proofsOut = return st {proofsAgain = True}
  | otherwise = do
      atomically (writeTQueue r.jobs JobProofs)
      return st {proofsOut = True, proofsAgain = False}

-- | A move of the fleet tip, told to the machine while the store keeps the
-- pool: back if the blocks between abandoned any, or cannot be read.
fleetMoved :: (KnownNetwork n) => Runner n -> Loop -> Maybe BlockHash -> Maybe BlockHash -> IO Loop
fleetMoved r st old new = do
  keeps <- isJust <$> readTVarIO r.keeping
  case (old, new) of
    _ | not keeps -> return st
    (_, Nothing) -> return st
    (Nothing, Just _) -> feed r st (StoreMoved M.Forward)
    (Just o, Just n) -> do
      began <- getMonotonicTimeNSec
      way <- tryAny (wayBetween m.db (Just o) n)
      ended <- getMonotonicTimeNSec
      say r LevelDebug . T.unwords $
        ["The mirror read the way of the fleet tip in", T.pack (show ((ended - began) `div` 1000000)), "ms"]
      case way of
        Right (Way b) -> feed r st (StoreMoved (if b.reorganised then M.Back else M.Forward))
        Right _ -> feed r st (StoreMoved M.Back)
        Left e -> do
          say r LevelWarn ("The way between two tips of the fleet could not be read: " <> T.pack (show e))
          feed r st (StoreMoved M.Back)
  where
    m = r.config.member

-- | An answer of the node.
answer :: (KnownNetwork n) => Runner n -> Loop -> Answer n -> IO Loop
answer r st = \case
  AnsListed q got -> do
    began <- getMonotonicTimeNSec
    try (keptNow r) >>= \case
      Right kept -> do
        ended <- getMonotonicTimeNSec
        say r LevelDebug . T.unwords $
          [ "The node lists",
            T.pack (show (length got.ids)),
            "transactions, and the store keeps",
            T.pack (show (length kept)),
            "read in",
            T.pack (show ((ended - began) `div` 1000000)),
            "ms"
          ]
        -- the node's chain was the store's while it listed its mempool:
        -- its best block, before and after the list, is the fleet tip
        -- that the machine was last told of
        let onTip = got.before == got.after && Just got.before == st.atTip
        st' <- feed r (restoredBy q st) (Listed q Listing {node = got.ids, sequence = got.sequence, kept, onTip})
        askProofs r st'
      -- the fleet tip moved while the pool was read: nothing is wrong
      -- with the node, and the reading is made again at that move
      Left TipMoved -> do
        say r LevelDebug "The fleet tip moved while the mirror read the pool: it reads the node's mempool at the move"
        feed r st (Unread q)
  AnsFetched q got -> feed r st (Fetched q got)
  AnsFailed q why -> do
    say r LevelWarn ("A request of the mirror to the node failed: " <> why)
    feed r st (Failed q)
  AnsProofs ps -> do
    ok <- readTVarIO r.keeping >>= maybe (return False) (\t -> writeProofSet m.redis m.keys t ps)
    unless ok (say r LevelWarn "The double-spend proofs of the node could not be written to Redis")
    let st' = st {proofsOut = False}
    if st.proofsAgain then askProofs r st' else return st'
  AnsProofsFailed why -> do
    say r LevelWarn ("The double-spend proofs of the node could not be read: " <> why)
    return st {proofsOut = False}
  where
    m = r.config.member

-- | What the store keeps, for a reading: the ids of the pool at the fleet
-- tip, in pieces of ten thousand at one version ('poolIds'), and nothing
-- else of the pool. A transaction that the store's database has in a
-- block, while the fleet tip is behind the store's best block, is left
-- out: the pool keeps it until the tip moves to that block.
keptNow :: Runner n -> IO [TxHash]
keptNow r =
  memberTip m >>= \case
    Nothing -> return []
    Just tip -> do
      pin <- newPin tip
      everything <- map txid <$> poolIds m.redis m.keys 32 pin 10000
      fleetTip <- readTVarIO m.tip
      best <- Q.getBestBlock m.db
      if fleetTip /= best
        then do
          began <- getMonotonicTimeNSec
          ahead <- forM everything $ \h -> (h,) <$> confirmedHere h
          ended <- getMonotonicTimeNSec
          say r LevelDebug . T.unwords $
            [ "The store is ahead of the fleet tip: it looked up the",
              T.pack (show (length everything)),
              "transactions of the pool in its database in",
              T.pack (show ((ended - began) `div` 1000000)),
              "ms"
            ]
          return [h | (h, False) <- ahead]
        else return everything
  where
    m = r.config.member
    confirmedHere h = maybe False confirmed <$> Q.getTxRef m.db h

-- | A transaction id as the pool keeps it. The pool holds nothing else
-- under those keys, so one that does not read is a fault of the pool.
txid :: ByteString -> TxHash
txid b = either (\e -> error ("A transaction id of the pool that does not read: " <> e)) id (decode b)

-- | Pieces of a thousand.
chunks :: [a] -> [[a]]
chunks [] = []
chunks xs = let (a, b) = splitAt 1000 xs in a : chunks b

-- | Give the machine inputs, one after the other.
feedAll :: (KnownNetwork n) => Runner n -> Loop -> [Input TxHash (NodeTx n)] -> IO Loop
feedAll r = go
  where
    go st [] = return st
    go st (i : is) = feed r st i >>= \st' -> go st' is

-- | Give the machine an input, and carry out what it says, in order.
feed :: (KnownNetwork n) => Runner n -> Loop -> Input TxHash (NodeTx n) -> IO Loop
feed r st input = do
  let (machine, outs) = M.step input st.machine
  carry r st {machine} outs

-- | Carry out the outputs of the machine, in their order. The answer of
-- the pool to an offer is an input of its own, whose outputs are carried
-- out before those that came after the offer.
carry :: (KnownNetwork n) => Runner n -> Loop -> [Output TxHash (NodeTx n)] -> IO Loop
carry r st = \case
  [] -> settled r st
  out : rest -> case out of
    Ask req -> do
      job <- case req of
        ReadPool q
          | M.sweeping st.machine -> do
              say r LevelDebug "The mirror sweeps the pool: it reads the mempool of the node for what left it silently"
              return (JobRead q)
          | otherwise -> do
              say r LevelDebug "The mirror reads the mempool of the node"
              atomically (modifyTVar' r.readings (+ 1))
              return (JobRead q)
        Fetch q ids -> return (JobFetch q ids)
      st' <- case req of
        ReadPool q | not (M.sweeping st.machine) -> askRead r q st
        _ -> return st
      atomically (writeTQueue r.jobs job)
      carry r st' rest
    -- An add puts the transaction in the pool with the time at which the
    -- node took it, which every store and every fleet that follows the
    -- node shows alike.
    --
    -- The adds that follow one another, the answer to a fetch, are
    -- put in one write of the keeper ('memberPut'), as if one after
    -- the other with nothing between them. The machine is then told of
    -- each in their order, and what it says to that is carried out after
    -- all of them: it says nothing to an answer but to ask the node
    -- (@settle@ of "Haskoin.Store.Mirror"), and such a request is only
    -- sent a moment later, after changes to the pool that came before it
    -- in the machine's order too.
    --
    -- A fetch that the machine asked for right after the adds, the next
    -- piece of what the store lacks, is sent before they are put: the
    -- worker fetches it while the pool takes these. A fetch only reads
    -- the node, and its answer is told to the machine after all of this,
    -- as it would be, so nothing changes but the time.
    Add {} -> do
      let (adds, after) = spanAdds (out : rest)
      others <- case after of
        Ask (Fetch q ids) : more -> more <$ atomically (writeTQueue r.jobs (JobFetch q ids))
        _ -> return after
      tenure <- readTVarIO r.keeping
      -- a store that no longer keeps puts nothing: its machine is told
      -- so at once, and is unlinked at the next turn
      results <- case tenure of
        Just t -> map Just <$> memberPut m t [(got.time, got.tx) | (_, got) <- adds]
        Nothing -> return (Nothing <$ adds)
      let verdicts = map (maybe M.NotTaken verdict) results
          -- what the pool did not take, and why: the mirror reads the
          -- node's mempool again at the next move of the tip, or sooner
          refused =
            [ show (h, result)
            | ((h, _), result) <- zip adds results,
              maybe True (`notElem` [Pooled, InBlock]) result
            ]
      unless (null refused) . say r LevelDebug . T.unwords $
        ["The pool did not take", T.pack (show (length refused)), "of", T.pack (show (length adds)), "transactions:"]
          <> map T.pack (take 5 refused)
      let told (s, said) (h, v) =
            let (machine, more) = M.step (Offered h v) s.machine
             in (s {machine}, said <> more)
          (st', outs) = foldl' told (st, []) (zip (map fst adds) verdicts)
      carry r st' (outs <> others)
    -- The removals that follow one another, as a reading says them, are
    -- taken out in writes of the keeper of a thousand each, as a fetch
    -- brings the adds ('memberWithdraw'), so that a move of the tip waits
    -- for no more than one of them. Each batch is one version, as with the
    -- adds: one write for each removal would make a change of keeper over
    -- a whole mempool slow, and show the readers every state between.
    --
    -- The withdrawals say what left, which is more than the ids removed
    -- when something of the pool spent from them: that is told to the
    -- machine (@Dragged@), which fetches it again, and what it says to
    -- that is carried out before the outputs after the removals, as for
    -- the adds.
    Remove {} -> do
      let (removes, others) = spanRemoves (out : rest)
          withdraw t = fmap (fmap concat . sequence) . mapM (memberWithdraw m t) . chunks . map fst
      tenure <- readTVarIO r.keeping
      -- a store that no longer keeps takes nothing out: its machine is
      -- unlinked at the next turn
      left <- maybe (return Nothing) (`withdraw` removes) tenure
      let roots = HashSet.fromList (map fst removes)
          dragged = [h | h <- maybe [] (map txid) left, not (HashSet.member h roots)]
      say r LevelDebug . T.unwords $ case left of
        Nothing -> ["Not taken out, the store no longer keeps:", T.pack (show (length removes)), "transactions"]
        Just gone ->
          [ T.pack (show (length removes)),
            "transactions left the pool, and",
            T.pack (show (length gone)),
            "with what spends from them:"
          ]
            <> map (T.pack . show) (take 5 removes)
      let (machine, more) = M.step (Dragged dragged) st.machine
      carry r st {machine} (more <> others)
    Resubscribe -> do
      say r LevelWarn "The mirror subscribes to the node again"
      atomically (modifyTVar' r.resubscribe (+ 1))
      carry r st rest
  where
    m = r.config.member

-- | The removals at the head of the outputs, each with why, and the
-- outputs after them.
spanRemoves :: [Output TxHash (NodeTx n)] -> ([(TxHash, M.Reason)], [Output TxHash (NodeTx n)])
spanRemoves = \case
  Remove h why : outs -> let (removes, others) = spanRemoves outs in ((h, why) : removes, others)
  outs -> ([], outs)

-- | The adds at the head of the outputs, and the outputs after them.
spanAdds :: [Output TxHash (NodeTx n)] -> ([(TxHash, NodeTx n)], [Output TxHash (NodeTx n)])
spanAdds = \case
  Add h got : outs -> let (adds, others) = spanAdds outs in ((h, got) : adds, others)
  outs -> ([], outs)

-- | What the pool did with a put, as the machine knows it.
verdict :: PutResult -> M.Verdict
verdict = \case
  Pooled -> M.Taken
  -- a block of the store's view has it: nothing enters the pool, but
  -- nothing is owed either
  InBlock -> M.InBlock
  Orphaned _ -> M.NotTaken
  Coinbase -> M.NotTaken
  Again -> M.NotTaken

-- | After a step: how the mempool stands now, for @\/health@, and for the
-- stores that do not keep.
settled :: Runner n -> Loop -> IO Loop
settled r st = do
  let mach = st.machine
      dirty = not st.up || M.isDirty mach
      -- in sync once all that the last reading named is taken in, and
      -- not dirty since: what the node takes after that is fetched as it
      -- comes, which leaves it in sync ('M.isSynced')
      synced = not dirty && M.isSynced mach
      primed = st.everSynced || synced
      refilling = st.filling && not synced
      inFetch = maybe 0 (length . snd) (M.fetching mach)
      (nKnown, nHeld) = M.counts mach
      h =
        MirrorHealth
          { dirty,
            known = fromIntegral nKnown,
            held = fromIntegral nHeld,
            synced,
            primed,
            refilling
          }
  -- the counts restored are said before the health that is in sync is
  -- shown, here and to the other stores: no @\/health@ says @synced@
  -- while Redis still says that the pool is short
  st0 <- sayRestoredBy r synced st
  atomically $ do
    writeTVar r.health h
    writeTVar r.pending inFetch
  timeBlock r st0 (synced && M.isQuiet mach)
  keeps <- isJust <$> readTVarIO r.keeping
  let st' = st0 {everSynced = primed, filling = refilling}
  if keeps then writeStatus r st' else return st'

-- | Note the counts of reorganisations and of restarts that Redis has now,
-- before the whole reading @q@ goes to the worker, which asks the node for
-- it after ('restoredBy').
askRead :: Runner n -> M.Req -> Loop -> IO Loop
askRead r q st = do
  c <- fleetShortfall m.redis m.keys
  return st {readAfter = Just (q, (c.reorganisations, c.restarts))}
  where
    m = r.config.member

-- | Before the machine takes the listing of reading @q@: if that is the
-- whole reading out, the counts noted before it was asked ('askRead') are
-- what its being taken in will restore ('sayRestoredBy').
restoredBy :: M.Req -> Loop -> Loop
restoredBy q st = case st.readAfter of
  Just (asked, count)
    | asked == q,
      M.reading st.machine == Just q,
      not (M.sweeping st.machine) ->
        st {covered = Just count}
  _ -> st

-- | Say in Redis that the pool has taken back what the reorganisations and
-- the restarts up to the counts of the last whole reading took out of it,
-- once the machine is in sync (the second argument): @restoring@ of the
-- check @mempool@ and @rebuilding@ of the check @fleet@ of @\/health@ of
-- every store of the fleet, which reads the counts when it answers
-- ('Haskoin.Store.Fleet.Member.memberShortfall'). Said once in each lease,
-- under the keeper's tenure, as its status is.
--
-- __Why it is said only when it is true.__ A move of the fleet tip that
-- abandons blocks takes out of the pool what spent from them and counts
-- the reorganisation, as number @n@
-- ('Haskoin.Store.Fleet.Pool.Decide.advance'). A count of @n@ or more is
-- said here only for a reading whose count, read before the reading went
-- to the worker, was @n@ or more ('askRead'): a reading that the node made
-- after the move. It is said only while the machine is in sync, with that
-- reading as the last whole one that it took ('restoredBy'): in sync means
-- that every id that the last reading named was taken in, and the machine
-- has not been dirty since ('Haskoin.Store.Mirror.isSynced'). So the pool
-- holds then all that the node took back of the abandoned blocks and
-- still had at the reading. A restart, which empties the pool and counts
-- itself in one step, is the same with the count of restarts.
--
-- * __Another reorganisation during the reading__ counts @n + 1@, above
--   the reading's count, and is not said; the move back owes a reading of
--   its own.
-- * __A reading that takes nothing out__ (the node's chain was not the
--   store's, @onTip@) leaves the machine dirty if it found anything to
--   take out, until the reading of the next move; one that cannot read
--   the pool ('M.Unread') owes a reading at the next move.
-- * __A sweep__ of Bitcoin Cash Node is no whole reading: it notes no
--   count.
-- * __A pool that is lost__ owes a reading at once ('M.PoolLost'), which
--   makes the machine dirty until it is taken in.
-- * __A keeper that changes or restarts__ starts its machine afresh, and
--   says nothing until its own first reading is taken in. The counts are
--   in Redis, so a fleet whose keeper stopped stays short until another
--   keeper's first reading is in.
-- * __A Redis that lost its data__ lost its counts and the tenure: a
--   keeper that takes the keeping anew drops the counts that it noted
--   before ('leaseTurn'), so no count of the old Redis is written into
--   the new one.
-- * __A count said by a keeper whose tenure ended__ is refused by the
--   fence, and a lower count never replaces a higher one.
sayRestoredBy :: Runner n -> Bool -> Loop -> IO Loop
sayRestoredBy r synced st = do
  tenure <- readTVarIO r.keeping
  case (tenure, st.covered) of
    (Just t, Just n)
      | synced,
        st.restoredSaid /= Just n -> do
          ok <- keeperRestored m.redis m.keys t n
          return st {restoredSaid = if ok then Just n else Nothing}
    _ -> return st
  where
    m = r.config.member

-- | End or drop the measure of the pool after a block at a state after a
-- step, as 'blockTimed' says, given whether the machine is in step, and
-- send what ended. The measure is read, judged and taken away in one
-- transaction, so that an import meanwhile starts a measure of its own.
timeBlock :: Runner n -> Loop -> Bool -> IO ()
timeBlock r st inStep = do
  open <- isJust <$> readTVarIO m.started
  when open $ do
    done <- atomically $ do
      keeping <- readTVar r.keeping
      readTVar m.started >>= \case
        Nothing -> return Nothing
        Just s -> case blockTimed keeping st.up inStep st.atTip s of
          Wait -> return Nothing
          Drop -> Nothing <$ writeTVar m.started Nothing
          Done moved -> Just (s, moved) <$ writeTVar m.started Nothing
    forM_ done $ \(s, moved) -> do
      now <- getMonotonicTimeNSec
      let millis t = fromIntegral ((t - s.since) `div` 1000000)
          poolMs = millis now
          tipMs = millis moved
      forM_ r.timings $ \t -> do
        addTiming t.pool poolMs
        setGauge t.lastPool poolMs
        addTiming t.tip tipMs
        setGauge t.lastTip tipMs
      say r LevelDebug . T.unwords $
        [ "The pool was in step with the node",
          T.pack (show poolMs),
          "ms after the import of a block, and the fleet tip moved to it after",
          T.pack (show tipMs),
          "ms"
        ]
  where
    m = r.config.member

say :: Runner n -> LogLevel -> T.Text -> IO ()
say r level = logAt level r.config.logger
