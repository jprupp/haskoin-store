-- |
-- Module      : Haskoin.Store.Ingest.Run
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The runner of "Haskoin.Store.Ingest": the thread that gives the machine
-- its inputs and carries out its outputs. Every decision about a
-- transaction on its way to the pool is the machine's
-- (@docs\/mempool-ingestion.md@); this module decides nothing, and is the
-- part of the path that no proof covers, so it is kept to what a reader
-- can check by eye.
--
-- = What it does
--
-- * __It takes what happens__ from the thread that reads the events of the
--   node (the functions ending in @STM@), and from the clock, once a
--   second, in one queue and so in their order.
--
-- * __It names each connection__ with a number of its own, never used
--   again: what the pool answers about what a peer named is for that
--   connection, never for a later one to the same node (U1).
--
-- * __It carries out each output__: a request or a question to a peer, a
--   question to the pool ('memberSettled'), an offer ('memberOfferJudged'), a
--   count of what left and why. An answer of the pool is an input, given
--   to the machine before the next thing that happened.
--
-- = What it does when it is behind
--
-- Its queue takes any number of the events that are few and must not be
-- lost: a peer that comes or goes, a pool that was emptied. Of the others,
-- what peers name and send, it takes 20,000 and drops the rest, and tells
-- the machine that something was lost, which makes it read its sources
-- again. Waiting instead would hold up the thread that reads the node's
-- events, and its blocks with it.
--
-- = What validation refuses
--
-- A store validates every transaction before it offers it
-- ('memberOfferJudged', @docs\/validation.md@). The machine is told of a
-- refusal in its own words ('Forged'), and the runner does the two things
-- that are not the machine's: it logs the reject string of the node, and,
-- where the node would hold the transaction against the peer that sent it
-- (Bitcoin Cash Node, for one that breaks a rule of the chain; Bitcoin
-- Core holds none), it disconnects that peer, unless it is a node of the
-- operator, which a node would have on its whitelist. Who sent a
-- transaction is remembered for that, for the last 20,000 that came.
--
-- While Redis does not answer, an offer fails, and the machine asks for it
-- again at each tick. The runner makes one such attempt a tick, not one
-- for each transaction that is held.
--
-- = A source that says when it has answered
--
-- The machine takes a peer to have named its whole mempool when as long
-- passed as it is given: the protocol has no word for the end of the
-- answer. The machine has an input for a source that says when it has
-- answered ('Answered'), which this runner never gives: no peer of the
-- network answers each message in the order that it came, so the pong of
-- a ping sent after @mempool@ is no such end (Bitcoin Core answers a ping
-- before the @mempool@ that came first). The RPC of the store's own node
-- was such a source, and is no longer one: a store that follows a node
-- mirrors that node's mempool instead ("Haskoin.Store.Mirror").
module Haskoin.Store.Ingest.Run
  ( Ingester,
    IngestConfig (..),
    IngestState (..),
    FleetPool (..),
    withIngest,
    ingestState,

    -- * What happens
    ingestPeerUpSTM,
    ingestPeerDownSTM,
    ingestNamedSTM,
    ingestNamedWitnessSTM,
    ingestTxSTM,
    Witnessed (..),
    noWitnessed,
    witnessName,
    witnessCame,
    witnessKind,
    ingestMissingSTM,
    ingestLookSTM,
    ingestEmptiedSTM,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM
  ( STM,
    TQueue,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTQueueIO,
    newTVarIO,
    orElse,
    readTQueue,
    readTVar,
    registerDelay,
    swapTVar,
    writeTQueue,
    writeTVar,
  )
import Control.Exception (evaluate)
import Control.Monad (forM_, unless, when)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (find, nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin
  ( GetData (..),
    InvType (..),
    InvVector (..),
    Message (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    nullOutPoint,
    txHash,
    txWitnessHash,
  )
import Haskoin.Node (Peer, killPeer, sendMessage)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Exception (catchAny)
import Haskoin.Store.Fleet.Member (Member, OfferCost (..), memberOfferJudged, memberSettled)
import Haskoin.Store.Validate (TxRefusal (..), notOfTheNetwork)
import Haskoin.Store.Ingest
import System.Metrics.StatsD (StatCounter, StatGauge, Stats, incrementCounter, newStatCounter, newStatGauge, setGauge)

-- | What the runner needs of the store.
data IngestConfig = IngestConfig
  { net :: !Network,
    -- | the bounds and the waits of the machine
    config :: !Config,
    -- | the store as a member of its fleet, which asks the pool and offers
    -- to it; without one, in tests, nothing is ever settled
    member :: !(Maybe Member),
    -- | whether the store has the blocks of its nodes now
    inSync :: !(IO Bool),
    -- | whether a peer gives its whole mempool when asked, and so is a
    -- source: what the model of its node says
    -- ('Haskoin.Node.judgeMessage')
    source :: !(Peer -> IO Bool),
    -- | whether a peer is a node of the operator, which is taken at its
    -- word ("Haskoin.Store.Ingest")
    own :: !(Peer -> IO Bool),
    -- | how many blocks the store has to take back and take in to have
    -- the best header of its node: 0 when it has it. A move of more than
    -- two blocks makes the store say that its mempool is syncing at once
    -- ('Moved').
    behind :: !(IO Int),
    -- | whether the store took back a block of its chain since this was
    -- last asked: the best block of its database is no ancestor of the
    -- one before ('Reverted')
    reverted :: !(IO Bool),
    -- | what the fleet says of its pool, a t'FleetPool', read when the
    -- runner looks at whether the store is in sync: 'Nothing' without a
    -- fleet, in tests
    fleet :: !(Maybe (IO FleetPool)),
    stats :: !(Maybe Stats),
    logger :: !Logger
  }

-- | What the fleet says of its pool, for the path into it: how many
-- times the store found it emptied ('Haskoin.Store.Fleet.Member.refills'),
-- and whether the fleet tip is the store's best block.
--
-- The runner turns a new count into 'Emptied', and a change of the
-- second into 'AtTip', in that order, in the same pass. A move of the tip
-- of more than 'Haskoin.Store.Fleet.Member.farthest' blocks empties the
-- pool, and the member counts that before it notes the tip that it moved
-- to. So the action reads the tip first and the count after: a tip read
-- at the best block comes with the count of the emptying that took it
-- there, and the machine never hears that the tip is there before it
-- hears that the pool was emptied on the way.
data FleetPool = FleetPool
  { emptied :: !Int,
    atTip :: !Bool
  }
  deriving (Eq, Show)

-- | Something that happened, for the runner.
data Event
  = PeerCame !Peer
  | PeerLeft !Peer
  | Names !Peer ![TxHash]
  | -- | a peer that relays by witness id (BIP 339) named these: they are
    -- witness ids, which the machine takes as ids until it has the
    -- transactions, as t'Witnessed' says
    NamesWitness !Peer ![TxHash]
  | Came !Peer !Tx
  | Lacks !Peer ![TxHash]
  | -- | the store may be in sync now, or no longer
    Look
  | PoolLost

-- | What the runner knows of witness ids, for the peers that relay by
-- them (BIP 339): the machine keeps one id for each transaction, and the
-- pool knows a transaction by its id. A witness id that the runner has
-- seen the transaction of is given to the machine as the id of that
-- transaction; one that it has not is given as it is, asked for by
-- witness id (@MSG_WTX@), and the transaction that comes for it is given
-- to the machine under that witness id. Each half holds 200,000 at most,
-- and starts again when full: a witness id forgotten is fetched once
-- more, or asked for by id and not found.
data Witnessed = Witnessed
  { -- | the id of each transaction seen, by its witness id, where the two
    -- differ
    ids :: !(HashMap TxHash TxHash),
    -- | the witness ids that the machine holds as ids
    asked :: !(HashSet TxHash),
    -- | the peers that named transactions by witness id, and so relay by
    -- them: the only ones asked for one (BIP 339)
    relaying :: ![Peer]
  }

-- | Nothing known of witness ids.
noWitnessed :: Witnessed
noWitnessed = Witnessed HashMap.empty HashSet.empty []

-- | The ids to give the machine for witness ids that a peer named, and
-- what the runner then knows.
witnessName :: [TxHash] -> Witnessed -> ([TxHash], Witnessed)
witnessName ws w = (map named ws, w {asked = foldl' (flip HashSet.insert) fresh unknown})
  where
    named x = HashMap.findWithDefault x x w.ids
    unknown = [x | x <- ws, not (HashMap.member x w.ids)]
    fresh = if HashSet.size w.asked >= 200000 then HashSet.empty else w.asked

-- | The id under which a transaction that came is given to the machine:
-- its witness id if the machine holds that as an id, its id otherwise;
-- and what the runner then knows.
witnessCame :: Tx -> Witnessed -> (TxHash, Witnessed)
witnessCame tx w
  | wid == tid = (tid, w)
  | HashSet.member wid w.asked = (wid, w' {asked = HashSet.delete wid w.asked})
  | otherwise = (tid, w')
  where
    tid = txHash tx
    wid = txWitnessHash tx
    known = if HashMap.size w.ids >= 200000 then HashMap.empty else w.ids
    w' = w {ids = HashMap.insert wid tid known}

-- | How to ask a peer for an id that the machine holds: by witness id
-- (@MSG_WTX@) for one that a peer named so, if the peer asked relays by
-- witness id; by id with the witness (@MSG_WITNESS_TX@) on a network with
-- SegWit, as Bitcoin Core asks for the parents of an orphan, and by id
-- (@MSG_TX@) on one without.
--
-- A peer that does not relay by witness id is never asked by one: BIP 339
-- allows @MSG_WTX@ only between peers that negotiated it, and a peer that
-- did not answers nothing to it: a transaction without a witness, whose
-- witness id is its id, that a node published and a peer named by witness
-- id, waited twenty seconds for the patience of the machine when the node
-- of the operator was such a peer.
witnessKind :: Network -> Bool -> Witnessed -> TxHash -> InvType
witnessKind net relays w h
  | relays && HashSet.member h w.asked = InvWTx
  | net.segWit = InvWitnessTx
  | otherwise = InvTx

-- | The way to tell the runner what happens, and to read what it knows.
data Ingester = Ingester
  { events :: !(TQueue Event),
    -- | how many of the events that may be dropped are in the queue
    waiting :: !(TVar Int),
    -- | how many were dropped since the machine was last told
    dropped :: !(TVar Int),
    state :: !(TVar IngestState),
    logger :: !Logger
  }

-- | What the path into the pool is at, for the health check of a store
-- and for whoever looks at it.
data IngestState = IngestState
  { -- | ids that the machine has a place for
    known :: !Int,
    -- | requests out to peers and not answered: what the health check
    -- counts as pending
    pending :: !Int,
    -- | transactions held, to offer or waiting for others
    held :: !Int,
    -- | whether something was given up that no source has been read for
    dirty :: !Bool,
    -- | how many peers give their whole mempool when asked. With none,
    -- what the store misses stays missed until a block has it.
    sources :: !Int,
    -- | how the pool stands with what its sources, or its peers, let it
    -- know ('Haskoin.Store.Ingest.standing')
    standing :: !Standing,
    -- | whether the pool has been synced at least once since the store
    -- started ('Haskoin.Store.Ingest.everSynced'): a store that lost its
    -- source, or whose Redis lost its data, is not a store that never
    -- had its mempool
    everSynced :: !Bool
  }
  deriving (Eq, Show)

-- | How many events of peers wait at most. Each is the ids that a peer
-- named in a message, or a transaction.
room :: Int
room = 20000

-- | What the path into the pool is at.
ingestState :: Ingester -> STM IngestState
ingestState ing = readTVar ing.state

always :: Event -> Ingester -> STM ()
always e ing = writeTQueue ing.events e

-- | An event that is dropped when @room@ of them wait already.
bulk :: Event -> Ingester -> STM ()
bulk e ing = do
  n <- readTVar ing.waiting
  if n >= room
    then modifyTVar' ing.dropped (+ 1)
    else writeTQueue ing.events e >> writeTVar ing.waiting (n + 1)

-- | A peer finished its handshake.
ingestPeerUpSTM :: Peer -> Ingester -> STM ()
ingestPeerUpSTM = always . PeerCame

-- | A peer is gone.
ingestPeerDownSTM :: Peer -> Ingester -> STM ()
ingestPeerDownSTM = always . PeerLeft

-- | A peer named transactions (@inv@).
ingestNamedSTM :: Peer -> [TxHash] -> Ingester -> STM ()
ingestNamedSTM p hs = bulk (Names p hs)

-- | A peer that relays by witness id (BIP 339, @wtxidrelay@) named these
-- transactions by their witness ids (@MSG_WTX@): Bitcoin Core does so to a
-- peer that negotiated it. They are asked for by witness id, and taken
-- for their ids once the store has seen the transactions, which
-- t'Witnessed' records.
ingestNamedWitnessSTM :: Peer -> [TxHash] -> Ingester -> STM ()
ingestNamedWitnessSTM p hs = bulk (NamesWitness p hs)

-- | A peer sent a transaction.
ingestTxSTM :: Peer -> Tx -> Ingester -> STM ()
ingestTxSTM p tx = bulk (Came p tx)

-- | A peer does not have transactions that it was asked for (@notfound@).
ingestMissingSTM :: Peer -> [TxHash] -> Ingester -> STM ()
ingestMissingSTM p hs = bulk (Lacks p hs)

-- | The store has a new best header or a new best block: it may be in
-- sync now, or no longer.
ingestLookSTM :: Ingester -> STM ()
ingestLookSTM = always Look

-- | The pool lost what it had. The machine is told the same when the
-- runner dropped events of peers: in both cases something may be missing
-- that only a reading of the sources brings back. What the fleet empties,
-- when Redis lost its data or the pool was started again, the runner
-- reads itself ('fleet'), in its order with the moves of the tip.
ingestEmptiedSTM :: Ingester -> STM ()
ingestEmptiedSTM = always PoolLost

-- | What the runner keeps beside the machine.
data Run = Run
  { machine :: !(Ingest Int TxHash Tx),
    -- | the connections, by the numbers that name them
    peers :: !(Map Int Peer),
    -- | the number of the next connection
    next :: !Int
  }

-- | StatsD metrics of the path, under @ingest@.
data Metrics = Metrics
  { settled :: !StatCounter,
    gaveUp :: !(Map Reason StatCounter),
    droppedEvents :: !StatCounter,
    knownG :: !StatGauge,
    pendingG :: !StatGauge,
    heldG :: !StatGauge
  }

newMetrics :: Stats -> IO Metrics
newMetrics s = do
  settled <- newStatCounter s "ingest.settled" 10
  gaveUp <- Map.fromList <$> mapM reason [minBound ..]
  droppedEvents <- newStatCounter s "ingest.dropped" 10
  knownG <- newStatGauge s "ingest.ids" 0
  pendingG <- newStatGauge s "ingest.pending" 0
  heldG <- newStatGauge s "ingest.held" 0
  return Metrics {settled, gaveUp, droppedEvents, knownG, pendingG, heldG}
  where
    reason r = (r,) <$> newStatCounter s ("ingest.given_up." <> reasonName r) 10

-- | The name of a reason in a metric and in the log.
reasonName :: Reason -> String
reasonName = \case
  NodeHasNot -> "node_has_not"
  Unanswered -> "unanswered"
  NoRoom -> "no_room"
  PeerGone -> "peer_gone"
  WaitedTooLong -> "waited_too_long"
  Unjudged -> "unjudged"
  IsForged -> "forged"
  NotVouched -> "not_vouched"

-- | Run the path into the pool while an action runs, and give the action
-- the way to tell it what happens.
withIngest :: IngestConfig -> (Ingester -> IO a) -> IO a
withIngest cfg action = do
  events <- newTQueueIO
  waiting <- newTVarIO 0
  dropped <- newTVarIO 0
  state <- newTVarIO (IngestState 0 0 0 False 0 PoolSyncing False)
  metrics <- mapM newMetrics cfg.stats
  now <- milliseconds
  -- With a fleet, the machine is not at its tip until the runner has
  -- read that it is: what it reads at its first look.
  seen <- fmap (\f -> f {atTip = False}) <$> sequence cfg.fleet
  let ing = Ingester {events, waiting, dropped, state, logger = cfg.logger}
      fresh = start cfg.config now
      machine0 = case seen of
        Just _ -> fst (step parentsOf (AtTip False) fresh)
        Nothing -> fresh
      run0 = Run {machine = machine0, peers = Map.empty, next = 0}
  withAsync (loop cfg ing metrics seen run0) $ \a -> link a >> action ing

-- | The clock of the machine.
milliseconds :: IO Tick
milliseconds = fromIntegral . (`div` 1000000) <$> getMonotonicTimeNSec

-- | The transactions that one spends from.
parentsOf :: Tx -> [TxHash]
parentsOf tx = nub [i.outpoint.hash | i <- tx.inputs, i.outpoint /= nullOutPoint]

-- | Where the time of the runner went since it last said, in nanoseconds,
-- and what it did meanwhile.
data Costs = Costs
  { -- | events taken in
    passes :: !Int,
    offersMade :: !Int,
    checksMade :: !Int,
    -- | waiting for an event
    idle :: !Word64,
    -- | in the steps of the machine
    inMachine :: !Word64,
    inOffers :: !Word64,
    -- | asking the pool which of the ids that a peer named it has
    inChecks :: !Word64,
    -- | sending requests to peers
    inSends :: !Word64,
    -- | saying the state of the machine, for @\/health@ and the metrics
    inPublish :: !Word64,
    offerParts :: !OfferCost
  }

noCosts :: Costs
noCosts = Costs 0 0 0 0 0 0 0 0 0 mempty

loop :: IngestConfig -> Ingester -> Maybe Metrics -> Maybe FleetPool -> Run -> IO a
loop cfg ing metrics seen run0 = do
  t <- milliseconds
  costs <- newIORef noCosts
  saidAt <- newIORef t
  senders <- newIORef Map.empty
  witness <- newIORef noWitnessed
  loopWith senders witness costs saidAt cfg ing metrics seen run0 t

-- | The blocks that a move of the chain may take, back and in, for the
-- store to go on saying that its mempool is in sync: a block found, or
-- two at one height. A longer move makes it say that it is syncing at
-- once ('Moved').
longMove :: Int
longMove = 2

loopWith ::
  -- | who sent each transaction last
  IORef (Map TxHash Peer) ->
  IORef Witnessed ->
  IORef Costs ->
  IORef Tick ->
  IngestConfig ->
  Ingester ->
  Maybe Metrics ->
  -- | what the fleet said of its pool when the runner last looked
  Maybe FleetPool ->
  Run ->
  Tick ->
  IO a
loopWith senders witness costs saidAt cfg ing metrics seen0 run0 t0 = go False seen0 t0 run0
  where
    -- who sent a transaction, for the last that came: all are dropped
    -- when there are too many, as none is needed for long
    sentBy who h = modifyIORef' senders (\m -> Map.insert h who (if Map.size m >= 20000 then Map.empty else m))
    -- validation refused a transaction: say why with the words of the
    -- node, and disconnect a stranger that the node would punish
    refused h r = do
      say LevelInfo ("Transaction " <> shown h <> " refused: " <> r.reason)
      when r.punish $
        Map.lookup h <$> readIORef senders >>= mapM_ punish
    punish p = do
      ours <- cfg.own p
      unless ours $ do
        say LevelWarn ("Disconnecting peer " <> shown p <> ": it sent a transaction that breaks the rules")
        killPeer p
    -- the time that an action takes, added to what the runner spent
    timed :: (Costs -> Word64 -> Costs) -> IO x -> IO x
    timed add act = do
      a <- getMonotonicTimeNSec
      r <- act
      b <- getMonotonicTimeNSec
      modifyIORef' costs (`add` (b - a))
      return r
    -- Say where the time went, every ten seconds in which the runner was
    -- busy for five or more: a store that is slow to fill its pool then
    -- says why, which nothing outside it can tell.
    account now m = do
      since <- readIORef saidAt
      when (now - since >= 10000) $ do
        c <- readIORef costs
        writeIORef costs noCosts
        writeIORef saidAt now
        let ms :: Word64 -> Text
            ms ns = shown (ns `div` 1000000)
            busy = c.inMachine + c.inOffers + c.inChecks + c.inSends + c.inPublish
            o = c.offerParts
        when (busy >= 5000000000) . say LevelInfo . T.unwords $
          [ "The path into the pool was busy for",
            ms busy,
            "of the last",
            shown (now - since) <> " ms:",
            shown c.passes,
            "events,",
            shown c.offersMade,
            "offers,",
            shown c.checksMade,
            "questions to the pool. In milliseconds: machine",
            ms c.inMachine <> ", offers",
            ms c.inOffers,
            "(whether a block has it",
            ms o.askedBlock <> ", outputs from the database",
            ms o.readDb <> ", outputs from the pool",
            ms o.readPool <> ", which are unspent",
            ms o.readUnspent <> ", the pool's decision",
            ms o.decided <> ", looking at what strangers sent",
            ms o.judged <> "), questions",
            ms c.inChecks <> ", sending",
            ms c.inSends <> ", saying its state",
            ms c.inPublish <> ", waiting",
            ms c.idle <> ". It knows",
            shown (idCount m),
            "ids and holds",
            shown (holding m) <> "."
          ]
    -- with whether the machine was last told that the store is in sync,
    -- what the fleet said of its pool, and when it was last told the time
    go wasSynced seen lastTick run = do
      before <- milliseconds
      timer <- registerDelay (1000 * max 0 (lastTick + 1000 - before))
      event <-
        timed (\c d -> c {idle = c.idle + d, passes = c.passes + 1}) . atomically $
          (Just <$> readTQueue ing.events) `orElse` (readTVar timer >>= check >> return Nothing)
      lost <- atomically (swapTVar ing.dropped 0)
      when (lost > 0) $ do
        forM_ metrics $ \m -> incrementCounter m.droppedEvents lost
        say LevelWarn $
          "Dropped " <> shown lost <> " messages of peers that waited for the pool: the sources are read again"
      (run', inputs) <- inputsOf run event
      now <- milliseconds
      -- the time is told once a second, however many events come
      let tick = now - lastTick >= 1000
          looks = case event of
            Just Look -> True
            _ -> tick
      -- whether the store is in sync is looked at when it may have changed,
      -- and at every tick; and when it is not, how far the chain moved
      synced <- if looks then cfg.inSync else return wasSynced
      -- and what the fleet says of its pool: an emptying, then where its
      -- tip is ('FleetPool')
      fleetNow <- case (looks, cfg.fleet) of
        (True, Just read') -> Just <$> read'
        _ -> return seen
      let fleetInputs = case (seen, fleetNow) of
            (Just was, Just is) -> [Emptied | is.emptied /= was.emptied] <> [AtTip is.atTip | is.atTip /= was.atTip]
            _ -> []
      distance <- if looks && not synced then cfg.behind else return 0
      tookBack <- if looks then cfg.reverted else return False
      when tookBack $
        say LevelInfo "The store took back a block: its sources are read once more, for what the block had"
      let moved = distance > longMove
      when (moved && standing run'.machine == PoolSynced) . say LevelInfo . T.unwords $
        [ "The chain moved by",
          shown distance,
          "blocks: the mempool is syncing until the store has them and has read its sources again"
        ]
      -- one attempt at the pool a pass while it fails
      failing <- newIORef False
      -- what the machine gives up in this pass, by reason
      lostNow <- newIORef Map.empty
      let all' =
            [Dropped | lost > 0]
              <> fleetInputs
              <> [Synced synced | synced /= wasSynced]
              <> [Moved | moved]
              <> [Reverted | tookBack]
              <> inputs
              <> [Tick now | tick]
      machine <- drive run'.peers failing lostNow run'.machine all'
      timed (\c d -> c {inPublish = c.inPublish + d}) (publish machine)
      -- The RPC of a node is read every thirty seconds while transactions
      -- come (@told@ in "Haskoin.Store.Ingest"), and a reading goes through
      -- every transaction of a mempool. What that costs is said when it
      -- is a second or more, so that a store for which it is too much
      -- shows it.
      done <- milliseconds
      case event of
        Just (Names _ hs)
          | done - now >= 1000,
            length hs >= 1000 ->
              say LevelInfo . T.unwords $
                [ "Went through",
                  shown (length hs),
                  "transactions that a node named at once in",
                  shown (done - now),
                  "ms"
                ]
        _ -> return ()
      -- what was given up and that a node may still have is said, once a
      -- pass: it makes the store read its sources again, and without the
      -- reason nobody can tell why it did
      gaveUp <- Map.toList . Map.delete NodeHasNot <$> readIORef lostNow
      unless (null gaveUp) . say LevelInfo $
        "Gave up transactions on their way to the pool, and will read the sources again: "
          <> T.intercalate ", " [shown n <> " " <> cs (reasonName why) | (why, n) <- gaveUp]
      account done machine
      go synced fleetNow (if tick then now else lastTick) run' {machine}
    -- what an event is to the machine, with the peers named
    inputsOf run = \case
      Nothing -> return (run, [])
      Just e -> do
        when (droppable e) (atomically (modifyTVar' ing.waiting (subtract 1)))
        case e of
          PeerCame p -> do
            src <- cfg.source p
            unless src . say LevelInfo . T.unwords $
              [ "Peer " <> shown p <> " does not give its mempool when asked:",
                "what the store misses of it stays missed"
              ]
            ours <- cfg.own p
            -- said for each peer, so that an operator sees that the
            -- store knows its node: a node taken for a stranger
            -- shows late what the store cannot verify
            say LevelInfo $
              if ours
                then "Peer " <> shown p <> " is a node of the operator: what it names is taken at its word"
                else "Peer " <> shown p <> " is a stranger: what only strangers name is verified first"
            return
              ( run {peers = Map.insert run.next p run.peers, next = run.next + 1},
                PeerUp run.next src : [Own run.next | ours]
              )
          PeerLeft p -> forgetRelaying p >> case keyOf run p of
            Just k -> return (run {peers = Map.delete k run.peers}, [PeerDown k])
            Nothing -> return (run, [])
          Names p hs -> return (run, [Named k hs | Just k <- [keyOf run p]])
          NamesWitness p ws -> do
            modifyIORef' witness (\w -> if p `elem` w.relaying then w else w {relaying = p : w.relaying})
            hs <- atomicModifyIORef' witness (\w -> let (hs, w') = witnessName ws w in (w', hs))
            return (run, [Named k hs | Just k <- [keyOf run p]])
          Came from tx
            -- Only a block has a coinbase, and no mempool: one is not
            -- taken in, whoever sent it. A node gives the coinbase of a
            -- block that is no longer in its chain, and publishes its id
            -- when it takes the block back ("Haskoin.Store.NodeZmq"). To
            -- the machine the peer does not have it, as if it had said so.
            | coinbase tx -> return (run, [Missing k [txHash tx] | Just k <- [keyOf run from]])
            -- A transaction with a witness, on a network that has none:
            -- its node reads other bytes than these, and refuses them.
            -- It is dropped here, and nothing is kept under its id,
            -- which is not the id that a node of the network gives
            -- those bytes ('notOfTheNetwork').
            | notOfTheNetwork cfg.net tx -> do
                say LevelInfo "Dropped a transaction with a witness, which this network does not have"
                return (run, [])
            | otherwise -> do
                h <- atomicModifyIORef' witness (\w -> let (h, w') = witnessCame tx w in (w', h))
                sentBy from h
                return (run, [Body (keyOf run from) h tx])
          Lacks p hs -> return (run, [Missing k hs | Just k <- [keyOf run p]])
          Look -> return (run, [])
          PoolLost -> return (run, [Emptied])
    coinbase tx = any ((== nullOutPoint) . (.outpoint)) tx.inputs
    forgetRelaying q = modifyIORef' witness (\w -> w {relaying = filter (/= q) w.relaying})
    droppable = \case
      Names {} -> True
      NamesWitness {} -> True
      Came {} -> True
      Lacks {} -> True
      _ -> False
    keyOf run p = fst <$> find ((== p) . snd) (Map.toList run.peers)
    -- give the machine inputs, and carry out what it says; what the pool
    -- answers goes in after the inputs that are there already
    drive _ _ _ m [] = return m
    drive peers failing lostNow m (i : is) = do
      -- the step is made here, and what it says counted, so that its
      -- time is not taken for that of what is done with it
      (m', outs) <- timed (\c d -> c {inMachine = c.inMachine + d}) $ do
        let (next, said) = step parentsOf i m
        _ <- evaluate (length said)
        next' <- evaluate next
        return (next', said)
      answers <- concat <$> mapM (perform m' peers failing lostNow) outs
      drive peers failing lostNow m' (is <> answers)
    perform m peers failing lostNow = \case
      Get k hs -> timed (\c d -> c {inSends = c.inSends + d}) $ do
        forM_ (Map.lookup k peers) $ \p -> do
          w <- readIORef witness
          let relays = p `elem` w.relaying
          MGetData (GetData [InvVector (witnessKind cfg.net relays w h) h.get | h <- hs]) `sendMessage` p
        return []
      Sweep k -> do
        forM_ (Map.lookup k peers) $ \p -> do
          say LevelInfo ("Asking peer " <> shown p <> " for its mempool")
          MMempool `sendMessage` p
        return []
      Check k hs -> case cfg.member of
        Nothing -> return [Unchecked k hs]
        Just member ->
          timed asked (memberSettled member hs) >>= \case
            Nothing -> return [Unchecked k hs]
            Just flags ->
              return [Checked k [h | (h, True) <- zip hs flags] [h | (h, False) <- zip hs flags]]
      Offer h tx -> do
        down <- readIORef failing
        case cfg.member of
          Just member | not down -> do
            time <- round <$> getPOSIXTime
            let offerIt = memberOfferJudged member (vouchedFor h m) time tx
            (verdict, parts, refusal) <-
              timed (\c d -> c {inOffers = c.inOffers + d, offersMade = c.offersMade + 1}) $
                offerIt `catchAny` \e -> do
                  writeIORef failing True
                  say LevelDebug ("Could not offer " <> shown h <> " to the pool: " <> shown e)
                  return (Again, mempty, Nothing)
            mapM_ (refused h) refusal
            modifyIORef' costs (\c -> c {offerParts = c.offerParts <> parts})
            return [Offered h verdict]
          _ -> return [Offered h Again]
      Gone h end -> do
        case end of
          Done -> forM_ metrics $ \mt -> incrementCounter mt.settled 1
          GaveUp why -> do
            modifyIORef' lostNow (Map.insertWith (+) why (1 :: Int))
            forM_ metrics $ \mt -> forM_ (Map.lookup why mt.gaveUp) (`incrementCounter` 1)
            say LevelDebug ("Gave up " <> shown h <> ": " <> cs (reasonName why))
        return []
    asked c d = c {inChecks = c.inChecks + d, checksMade = c.checksMade + 1}
    publish m = do
      st <- atomically $ do
        was <- readTVar ing.state
        let st =
              IngestState
                { known = idCount m,
                  pending = Haskoin.Store.Ingest.pending m,
                  held = holding m,
                  dirty = isDirty m,
                  sources = sourceCount m,
                  standing = Haskoin.Store.Ingest.standing m,
                  everSynced = Haskoin.Store.Ingest.everSynced was.everSynced m
                }
        -- written evaluated: a state left as a thunk holds the machine
        -- and the state before it, which holds the one before that.
        -- Nothing reads it while a store syncs without a client, and a
        -- sync of 5000 blocks kept two megabytes of them
        -- ("Haskoin.Store.DownloadSpec", "keeps the heap flat")
        writeTVar ing.state $! st
        return st
      forM_ metrics $ \x -> do
        setGauge x.knownG st.known
        setGauge x.pendingG st.pending
        setGauge x.heldG st.held
    say level = logAt level cfg.logger
    shown :: (Show x) => x -> Text
    shown = cs . show
