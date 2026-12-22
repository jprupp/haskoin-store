-- |
-- Module      : Haskoin.Store.Fleet
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- How stores that share one Redis agree on the block that they all answer
-- from, as pure decisions. "Haskoin.Store.Fleet.Redis" carries them out.
-- The design is in @docs\/one-fleet.md@, and every store runs it as a
-- member of a fleet ("Haskoin.Store.Fleet.Member"). The decisions are pure
-- so that they can be tested without Redis.
--
-- = The problem
--
-- Stores import the same blocks at slightly different times. Between the
-- moment the first of them has a block and the moment the last has it, the
-- same request gets different answers depending on which store a load
-- balancer picks. A block committed by all stores together would wait for
-- the slowest.
--
-- = The idea: one store leads
--
-- Redis holds the __fleet tip__: the block that every store answers from.
-- One store, the __keeper__, holds a lease in Redis
-- ("Haskoin.Store.Fleet.Lease"), and the tip is its newest block. Each
-- store imports blocks whenever it gets them, and keeps a view of its
-- database at each recent block. A request reads the fleet tip and is
-- answered from the view at that block. So every store gives the same
-- answer, and the fleet moves to a new block in one step, when the tip
-- moves, although no two stores imported it at the same time.
--
-- = The rules
--
-- * __A store reports its recent blocks__, newest first, under a lease that
--   it has to renew, in its turn (@memberTurn@ of
--   "Haskoin.Store.Fleet.Member"). A store that dies or hangs stops
--   counting when its lease runs out, and holds nobody up. It reports only
--   the blocks that it still has a view of: a view that was let go cannot
--   be had again.
--   A store that is alive but stuck on old blocks stops reporting when its
--   own health checks fail.
--
-- * __With each report a store votes__ on the block that the keeper holds
--   next, its node's best block ('vote'), and says how high and how heavy
--   its own chain is: its t'Ballot', which runs for a lease of its own.
--   Every report is taken, whatever the store has: one that lacks the
--   tip's block holds its requests until it has it.
--
-- * __The tip is the keeper's newest block__, and only the keeper moves
--   it, under its tenure, so no two moves race. The keeper also says what
--   the blocks in between did to the shared mempool; what happens when it
--   cannot is with the mempool, in "Haskoin.Store.Fleet.Redis".
--
-- * __A store that lacks the tip's block holds its requests__ until it
--   imports the block ("Haskoin.Store.Fleet.Member", @memberAwaitTip@).
--   The keeper imports each block as soon as its node has it, and moves
--   the tip at its next turn, so at each block every other store holds
--   the requests that come during its own import of it. A store two blocks
--   below the keeper's block or more is unwell instead ('ailment').
--
-- * __A store keeps the views of the blocks of its last report, and of the
--   tip that it read after making it__ ('keep').
--
-- The tip needs no rule of its own for a reorganisation. It is a block,
-- not a height: when the keeper's node goes over to the other branch, the
-- keeper's newest block is on it, and the tip goes there.
--
-- A move over a reorganisation is a move like any other: what it does to
-- the shared mempool, the transactions of the abandoned blocks and all
-- that spends from them, is written ahead and published with the tip
-- ("Haskoin.Store.Fleet.Pool.Types", @PoolChange@). No store holds its
-- requests for it.
--
-- The stores and the blocks can be of any type that can be compared, so
-- that the tests can run fleets of small numbers.
module Haskoin.Store.Fleet
  ( Time,

    -- * The keeper's next block
    Held (..),
    Vote (..),
    vote,
    voteText,
    readVote,
    Ailment (..),
    ailment,

    -- * Close to a block
    close,
    closeBlocks,

    -- * What a store says of itself
    Ballot (..),

    -- * When the keeper changes
    StepDown (..),
    stepsDown,
    mayTakeAfter,
    Refusal (..),

    -- * In Redis
    ballotValue,
    readBallot,
    nextValue,
    nextBlock,

    -- * In a store
    keep,

    -- * When a store takes a turn
    Wake (..),
    turn,
    Step (..),
    nextStep,
    castBallot,
    memberWell,
    farthest,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (getBE, getMaybeOf, putBE, putMaybeOf, runGet, runPut)
import Data.Word (Word32, Word64)
import Haskoin (getInteger, getLengthBytes, putInteger, putLengthBytes)

-- | Where a block stands in its chain: its height, and the work of the
-- chain up to it, as the node gives them (@getblockheader@). Of the block
-- that the keeper holds next, and of a store's newest block, for the
-- store's 'vote' and for 'close'.
data Held = Held
  { height :: !Word32,
    work :: !Integer
  }
  deriving (Eq, Show)

-- | What a store says of the block that the keeper holds next
-- (@propose@ of "Haskoin.Store.Fleet.Pool.Decide"), in each report: the
-- store's vote. A store that conflicts is unhealthy ('ailment').
data Vote
  = -- | the block is on the store's main chain
    Agrees
  | -- | the store's chain does not reach the block yet: it has less work,
    -- so that its node goes over to the keeper's branch as soon as it
    -- hears of it
    Behind
  | -- | the store's chain does not have the block, and has at least as much
    -- work: its node follows another branch, and will not go over to the
    -- keeper's by the rule of the most work
    Conflicts
  deriving (Eq, Show)

-- | A store's vote on the block that the keeper holds next, given whether
-- that block is on the store's main chain, and the store's newest block.
-- The work of each is the node's own figure (@chainwork@ of
-- @getblockheader@): the keeper's node's for its block, and the store's
-- node's for the store's newest block. The store never works it out.
--
-- It follows the rule by which every node chooses its chain: the most
-- work wins. A store whose chain has less work than the keeper's block is
-- 'Behind', even with another block at that height: its node has not
-- heard of the keeper's branch yet, as at each reorganisation, for the
-- moment that the news takes to reach it. Counted as in conflict, such
-- stores would outvote a keeper that reorganised first, and hand the
-- keeping back and forth as their nodes went over. Only a chain of equal
-- or more work is a real disagreement, which no node resolves by itself:
-- two blocks at one height, or a keeper on the weaker branch.
vote :: Held -> Bool -> Held -> Vote
vote next onMain best
  | onMain = Agrees
  | best.work < next.work = Behind
  | otherwise = Conflicts

-- | Whether a store whose newest block is @best@ is close to the block
-- @at@: fewer than 'closeBlocks' below it by height. The one figure of
-- the fleet, in its two places: a store that is not close to the
-- keeper's next block is unwell ('ailment', @Lagging@); and a keeper that
-- every other live store is past by as much, with at least as much work,
-- steps down ('stepsDown', 'Outpaced'). So a store that is well and lacks
-- the tip's block lacks that block alone, which its own import brings.
close :: Held -> Held -> Bool
close at best = toInteger at.height - toInteger best.height < toInteger closeBlocks

-- | How many blocks below a block a store is no longer close to it
-- ('close'): two, on every network, whatever the time between its blocks.
-- It is a fact of the protocol, not a span of time: the tip is the
-- keeper's newest block, at most its next block, so a store one block
-- below the next block lacks one block at most, which its own import
-- brings in a moment, and a store two blocks below it lacks the tip's
-- block and more. Such a store is better unwell at
-- once, its requests sent elsewhere, than well and holding them. The same
-- figure serves the keeping too. A burst of two blocks that a node hears
-- a few seconds late makes its store unwell for those seconds, and the
-- keeper step down if it is the keeper's (@docs\/one-fleet.md@, "Close to
-- the keeper's block").
closeBlocks :: Word32
closeBlocks = 2

-- | Which of the two rules of the keeper's next block makes a store unwell.
-- The store keeps taking its turns, and voting, so that the fleet counts
-- it; its health fails, so that a load balancer sends its requests
-- elsewhere.
data Ailment
  = -- | its node follows another branch ('Conflicts'): it cannot answer at
    -- the keeper's block
    InConflict
  | -- | its newest block is not 'close' to the keeper's block, two blocks
    -- below it or more: it may lack the tip's block and the one below it,
    -- a catch-up rather than one import
    Lagging
  deriving (Eq, Show)

-- | Which rule makes a store with this vote, 'close' to the keeper's next
-- block or not, unwell, if one does. A store in conflict is said to be so
-- whatever its height.
ailment :: Vote -> Bool -> Maybe Ailment
ailment v near
  | v == Conflicts = Just InConflict
  | not near = Just Lagging
  | otherwise = Nothing

-- | A vote as a report writes it in Redis: one letter.
voteText :: Vote -> ByteString
voteText = \case
  Agrees -> "a"
  Behind -> "b"
  Conflicts -> "c"

-- | A vote as 'voteText' wrote it.
readVote :: ByteString -> Maybe Vote
readVote = \case
  "a" -> Just Agrees
  "b" -> Just Behind
  "c" -> Just Conflicts
  _ -> Nothing

-- | A moment, in any unit that the stores share. In Redis it is the clock
-- of Redis, so that the stores do not have to agree on theirs.
type Time = Word64

-- | What a store last said of itself to the keeper's rules, with each of
-- its reports: its vote on the keeper's next block, if the keeper had
-- named one, together with that block (so that a vote on a block that the
-- keeper no longer holds next is told from one on the block it holds
-- now); where its own newest block stands; and until when this counts. It
-- runs for a lease of its own.
data Ballot b = Ballot
  { -- | the block that the keeper held next when the store voted, and the
    -- store's vote on it
    on :: !(Maybe (b, Vote)),
    -- | the height and the work of the store's newest block
    best :: !Held,
    -- | the moment the ballot runs out
    expires :: !Time
  }
  deriving (Eq, Show)

-- | Why a keeper gives the keeping up ('stepsDown').
data StepDown
  = -- | more live stores are in conflict with its next block than agree
    -- with it, the keeper counting as one that agrees
    Outnumbered
  | -- | every other live store is two blocks or more past its next block
    -- (not 'close'), with at least as much work, on its chain or another:
    -- its node lags
    Outpaced
  deriving (Eq, Show)

-- | Whether a store whose node's best block is this one, standing so,
-- would have to give the keeping up, given the other stores' ballots with
-- their recent blocks, at this time; and why. The keeper steps down when
-- it would ('Haskoin.Store.Fleet.Pool.Decide.hold'), and a store takes
-- the keeping, when nobody keeps, only when it would not: the same rule
-- on both sides, so that the keeping never changes while nothing changes.
-- The keeper loses its place only if most of the fleet breaks off to a
-- head that does not build on the keeper's chain, or all of the members
-- move well ahead of it.
--
-- * __Outnumbered__: more live stores in conflict with the block than
--   agreeing with it, the keeper counting as agreeing. A tie keeps the
--   keeper. A store that is behind (its node has not heard of the
--   keeper's branch yet) counts for neither side, so a keeper that took a
--   reorganisation first is never outvoted by the stores that follow it.
-- * __Outpaced__: every other live store's newest block is past the block
--   by two blocks or more (not 'close'), with at least as much work,
--   whether on the keeper's chain or on another. A store a block ahead is
--   not enough. A fleet of one never steps down. The chain need not be the
--   keeper's: a keeper whose node refuses a heavier chain that every
--   other node took steps down too. The store leaves validity to its
--   node, and a fleet follows what all its other nodes follow.
--
-- Each store's vote on the block is the one it cast on it, if it voted on
-- this very block; otherwise it is the 'vote' that the store would cast,
-- read from what it said: whether the block is among its recent blocks,
-- which are of its main chain, and where its newest block stands. Without
-- that reading, the keeping would go round the fleet during a
-- reorganisation, for as long as the nodes disagree. A store so far past
-- the block that its recent blocks no longer reach it is read as in
-- conflict, and outpaces the block anyway.
--
-- When the stores are split three ways, as two, two and one, every store
-- would be outnumbered: the fleet has no keeper until the next block
-- brings its nodes onto one branch (@docs\/one-fleet.md@, "When the keeper
-- changes").
stepsDown :: (Eq b) => Time -> b -> Held -> [(Ballot b, [b])] -> Maybe StepDown
stepsDown now block next others
  | count Conflicts > count Agrees + 1 = Just Outnumbered
  | not (null live) && all (outpaces . fst) live = Just Outpaced
  | otherwise = Nothing
  where
    live = filter ((> now) . (.expires) . fst) others
    count v = length (filter (== v) (map voteOf live))
    voteOf (b, recent)
      | Just (voted, v) <- b.on, voted == block = v
      | otherwise = vote next (block `elem` recent) b.best
    outpaces b = not (close b.best next) && b.best.work >= next.work

-- | Whether a store may take the keeping that nobody has, after the last
-- keeper: given where the block that the last keeper held next stands
-- (@fleet:next@, which stays when a keeper goes), if there is one; where
-- the store's own newest block stands, if its node said; and where its
-- node's best block stands. It may when
--
-- > last.work <= newest.work <= best.work
--
-- and a tie passes on both sides. The new keeper moves the tip to its
-- newest block and says its node's best block next, and neither may have
-- less work than what the fleet reached under the last keeper. A store
-- that lost power comes back some blocks below what it had, and its node
-- may have forgotten its newest blocks too. Alone, such a store would move
-- the tip of the fleet back and empty the pool, for blocks that its node
-- has again a moment later.
--
-- It compares work, not blocks: when the last keeper's block was abandoned
-- for good, the branch that won has at least its work, and a store on it
-- takes the keeping. With no last block (a new Redis, or one that lost its
-- data) only the second half asks something. A store whose newest block
-- its node does not know may not take the keeping: its node is behind it.
mayTakeAfter :: Maybe Held -> Maybe Held -> Held -> Bool
mayTakeAfter lastNext newest best = case newest of
  Nothing -> False
  Just mine -> maybe True (\l -> l.work <= mine.work) lastNext && mine.work <= best.work

-- | Why a store does not take a keeping that nobody has.
data Refusal
  = -- | it would have to give it up at once ('stepsDown'), or its node said
    -- no block and other stores run
    AtOnce
  | -- | its newest block, or its node's best block, is below what the fleet
    -- reached under the last keeper, or its node is behind the store itself
    -- ('mayTakeAfter')
    BelowLast
  deriving (Eq, Show)

-- | A ballot as a store gives it to its report: its vote on the keeper's
-- next block, with that block, if a keeper said one, and where the
-- store's newest block stands. The report puts the time it runs out in
-- front ('readBallot'). The vote, if any: the byte 1, then the block and the
-- vote's text, each as its length in 8 bytes, most significant first, and
-- its bytes (the byte 0 when there is none); then the height in 4 bytes,
-- most significant first, and the work ('putInteger').
ballotValue :: Maybe (ByteString, Vote) -> Held -> ByteString
ballotValue on best = runPut $ do
  putMaybeOf (\(b, v) -> putLengthBytes b >> putLengthBytes (voteText v)) on
  putBE @Word32 best.height
  putInteger best.work

-- | A ballot as the report wrote it: the time it runs out, in decimal, a
-- colon, and 'ballotValue'.
readBallot :: ByteString -> Maybe (Ballot ByteString)
readBallot value = case C.readInteger value of
  Just (expires, rest)
    | Just (':', given) <- C.uncons rest,
      Right (on, height, work) <- runGet ballot given,
      Just voted <- traverse (traverse readVote) on ->
        Just Ballot {on = voted, best = Held {height, work}, expires = fromInteger expires}
  _ -> Nothing
  where
    ballot = (,,) <$> getMaybeOf ((,) <$> getLengthBytes <*> getLengthBytes) <*> getBE @Word32 <*> getInteger

-- | The block, the height and the work of a value of @fleet:next@, with
-- blocks of this size: the block, then its height in 4 bytes, most
-- significant first, and its work ('putInteger'), as 'nextValue' writes
-- them.
nextBlock :: Int -> ByteString -> Maybe (ByteString, Held)
nextBlock size value = case runGet ((,) <$> getBE @Word32 <*> getInteger) rest of
  Right (height, work) | B.length block == size -> Just (block, Held {height, work})
  _ -> Nothing
  where
    (block, rest) = B.splitAt size value

-- | A value of @fleet:next@ ('nextBlock').
nextValue :: ByteString -> Held -> ByteString
nextValue block held = block <> runPut (putBE @Word32 held.height >> putInteger held.work)

-- | The blocks whose views a store must keep: those of its last report,
-- and the tip that it read after that report was made. It may let go of
-- every other view.
--
-- The order matters. A tip read before the report could have moved, in
-- between, to a block that only the earlier report had.
keep :: [b] -> Maybe b -> [b]
keep reported seen = maybe reported (: reported) seen

-- | What a store's member knows when it decides whether to take a turn:
-- whether the store is well, whether it has been in sync with its node
-- since it started, and what happened since its last turn.
data Wake = Wake
  { -- | the store's own health checks pass
    well :: !Bool,
    -- | the store was found unwell since its last turn
    owed :: !Bool,
    -- | the store has a new best block
    block :: !Bool,
    -- | two seconds went by since the last turn
    due :: !Bool,
    -- | the follower has ended a walk at the node's best block since the
    -- store started ('Haskoin.Store.Follow.InSync'); it stays so
    synced :: !Bool
  }
  deriving (Eq, Show)

-- | Whether a member takes a turn. A store that is unwell takes none, so
-- that its lease runs out. One that is well takes a turn when its best
-- block changed, when two seconds went by, and as soon as it is well
-- again after it was not.
--
-- None before its follower was first in sync with its node since the
-- store started ('synced'): no report, no vote, no keeping. A store that
-- starts again may be behind what it last reported, and replays the
-- blocks above what it kept; a lone store that took the keeping during
-- that replay would move the fleet tip back to an old block. A member
-- starts owing a turn, so it takes its first as soon as it is in sync
-- and well.
--
-- A turn reports and moves the tip. It puts no transaction: the mirror of
-- the node's mempool ("Haskoin.Store.Mirror") does that, as each comes.
turn :: Wake -> Bool
turn w = w.well && w.synced && (w.owed || w.block || w.due)

-- | One step of a store's turn ('Haskoin.Store.Fleet.Member.memberTick'),
-- in the order that 'nextStep' gives. 'StepTurn' and 'StepMove' are each
-- a step of Redis; 'StepLook' reads, and writes nothing. Anything
-- may happen between one step and the next.
data Step
  = -- | ask the node for its best block
    StepLook
  | -- | report, take, renew or give up the keeping, say the block held
    -- next, and vote on it, in one step
    -- ('Haskoin.Store.Fleet.Pool.Decide.turn')
    StepTurn
  | -- | move the tip to the store's own newest block
    -- ('Haskoin.Store.Fleet.Pool.Decide.advance')
    StepMove
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The step that comes after this one in a turn, if one does, given
-- whether the store may move the tip after it
-- (@Haskoin.Store.Fleet.Pool.Decide.moves@): a turn is 'StepLook' and
-- 'StepTurn', and the keeper goes on to 'StepMove'. The model of the fleet
-- takes the same steps (@Haskoin.Store.Fleet.KeepingSpec@).
nextStep :: Step -> Bool -> Maybe Step
nextStep step mayMove = case step of
  StepLook -> Just StepTurn
  StepTurn
    | mayMove -> Just StepMove
    | otherwise -> Nothing
  StepMove -> Nothing

-- | A store's ballot on the keeper's next block: the block, the store's
-- vote on it, and whether the store is 'close' to it. Given whether the
-- store keeps, its newest block, and the next block, where it stands, and
-- whether it is on the store's main chain. The keeper agrees with its own
-- block, whatever its store has imported: the keeper
-- counts as agreeing, and a keeper that its own block made unwell,
-- as when its store walks back over a reorganisation, would leave the
-- fleet with nobody well to answer.
castBallot :: Bool -> Held -> (b, Held, Bool) -> (b, Vote, Bool)
castBallot keeps mine (block, next, onMain)
  | keeps = (block, Agrees, True)
  | otherwise = (block, vote next onMain mine, close next mine)

-- | Whether a store is well enough to take its turns: it has heard its
-- node's best block since it started, its blocks are within the lag
-- allowed of it (@blocks@ of @\/health@), and it is no more than
-- 'farthest' blocks behind it, whatever lag is allowed of it
-- (@laggingBlocks@ of "Haskoin.Store.Web.Config"). Until the store has
-- heard that block it cannot tell how far behind it is, and the check of
-- its blocks measures it against its own best block, and passes.
--
-- The lag allowed is the operator's threshold for traffic: a store within
-- it answers requests, and @\/health@ passes. The turns have a bound of
-- their own, the distance at which the fleet starts its pool again
-- ('Haskoin.Store.Fleet.Member.TooFar'): a store that took a turn further
-- behind than that, with nobody else at the tip, would set the tip where
-- a move to the head is a restart.
memberWell ::
  -- | how many blocks the store is behind its node's best block,
  -- negative when ahead; 'Nothing' until it has heard that block since
  -- it started
  Maybe Integer ->
  -- | the check of its blocks passes
  Bool ->
  Bool
memberWell behind blocksOk = blocksOk && maybe False (<= toInteger farthest) behind

-- | The most blocks that 'Haskoin.Store.Fleet.Member.wayBetween' goes
-- through on either side of a fork. Beyond that, the keeper starts the
-- pool again, which costs a refill of the pool from the keeper's node;
-- going through a thousand blocks would cost a read of every transaction
-- in them. A store further than that behind its node takes no
-- turn ('memberWell').
farthest :: Int
farthest = 50
