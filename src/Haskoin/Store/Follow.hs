-- |
-- Module      : Haskoin.Store.Follow
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- How a store follows the best chain of its node: which blocks to take
-- back, and which to take in, from what the node answers.
--
-- = The problem
--
-- The store has a chain of its own, in its database. The node has a best
-- chain, which can change at any moment: a block found, two at one height
-- and the node going from one to the other, a reorganisation of any
-- depth, a block that the node was told to forget, newest blocks that the
-- node forgot in a crash. The store must end on the node's best chain, one
-- block at a time, and never import a block that does not build on its own
-- best block.
--
-- The node says what it has through its RPC, one answer at a time. Between
-- two answers its chain may move. So no answer is taken as true for long:
-- each step is planned from the latest answers, and a block that does not
-- fit when it comes makes the store ask again.
--
-- = Words used here
--
-- * __The tip__: the best block of the store's database, a t'Tip'.
-- * __The best chain__: the chain of the node's best block. The node
--   says of a block whether it is on it: @confirmations@ of 1 or more in
--   the answer to @getblockheader@, and -1 for a block that it has off
--   that chain. A t'Seen' holds that word.
--
-- = The rule
--
-- The store takes a block back only when the node says that its best
-- chain does not have it: the node has the block off that chain, or its
-- best chain has another block at its height. Never because the node is
-- behind: a node that does not have the store's tip at all, and whose
-- best chain does not reach its height, is waited for.
--
-- = The steps
--
-- 'next' decides one step, from the tip, what the node says of the tip,
-- the block of the node's best chain at the tip's height (asked only when
-- the tip is not on that chain), and the node's best block:
--
-- 1. The tip is on the best chain, and is the node's best block: nothing
--    to do ('InSync').
-- 2. The tip is on the best chain, below the best block: take in the
--    blocks at the next heights ('Import'), at most so many at once.
-- 3. The best chain has another block at the tip's height: take the tip
--    back ('Revert', 'Replaced'), whether the node has the tip off its
--    best chain or does not have it at all. This is a reorganisation, of
--    any depth: the next step looks at the new tip, one block lower, and
--    the walk goes down until the tip is on the best chain.
-- 4. The best chain is shorter than the store's, and the node has the tip
--    off it: take the tip back ('Revert', 'Shortened'). That is a node
--    told to forget blocks (@invalidateblock@, @parkblock@), or one that
--    knows the block and is still connecting it, as a node started again
--    after a crash may be.
-- 5. The best chain is shorter, and the node does not have the tip: a
--    node that crashed before it flushed forgets its newest blocks, and a
--    node may still be downloading. The store takes nothing back, and the
--    walk ends refused ('Behind'). It is looked at again at the node's
--    next block, or when its files change ("Haskoin.Store.Follower").
--
-- 'walk' carries the steps out, against any source of answers, a t'Walk':
-- the store's RPC client and database, or a model of a node in the tests.
-- It asks for the hashes at the heights to take in, then for each block in
-- turn, and checks each before it imports it ('fits'):
--
-- * bytes that do not hash to the block that was asked for stop the walk:
--   the node is broken or hostile, and the store takes nothing more of it;
-- * a block whose parent is not the tip starts a new round of questions:
--   the node changed its best chain while the store walked it.
--
-- A round that took a block in or back is followed by another, so the
-- walk ends only once the node said that the tip is its best block. That
-- is the event "the end of its own import": a block that the node found
-- while the store imported is not left behind.
--
-- = A block that cannot be taken back
--
-- The store keeps no copy of a block: it takes a block back from the
-- node's block and undo files, at the places that its import recorded
-- ("Haskoin.Store.Logic"). A node that crashed before it flushed its
-- files forgets its newest blocks, and writes other blocks over their
-- places. If the store had taken such a block in, the files may no longer
-- hold it ('revert' gives 'False', and nothing changed):
--
-- * after step 4, the node is behind ('Behind'): it may connect the block
--   again, and the store waits for it;
-- * after step 3, the node left the block for good, and nothing will
--   give the store the block back ('Gone'). The store follows the node no
--   more: only a new database mends it. That is the cost of keeping no
--   copy of the newest blocks, for a case that needs a crash of the node
--   and then a reorganisation that leaves the blocks that it forgot.
--
-- = Why one step at a time
--
-- A plan of every step from one set of answers would be stale as soon as
-- the node moves, and the store would then have to tell which part of the
-- plan still holds. Deciding each step from fresh answers costs two more
-- questions to the node for each block taken back, and none for a block
-- taken in: the hashes of the next heights come in one batch. Taking a
-- block back is rare, and need not be fast; taking one in is what the
-- store does all day.
--
-- = What is not checked
--
-- Nothing of the rules of the chain: the node is the judge of its blocks.
-- The store stops only for what following needs ('Problem').
module Haskoin.Store.Follow
  ( -- * What the store and the node say
    Tip (..),
    Seen (..),

    -- * One step
    Step (..),
    Leaving (..),
    next,
    Misfit (..),
    fits,

    -- * The walk
    Walk (..),
    Outcome (..),
    Problem (..),
    describeProblem,
    walk,
  )
where

import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, blockHashToHex, headerHash)

-- | A block of the store's chain: its hash and its height.
data Tip = Tip
  { hash :: !BlockHash,
    height :: !BlockHeight
  }
  deriving (Eq, Show)

-- | What the node says of a block that it has, as @getblockheader@
-- answers: its height, and whether it is on the node's best chain.
data Seen = Seen
  { hash :: !BlockHash,
    height :: !BlockHeight,
    -- | @confirmations@ of 1 or more; -1 is a block off the best chain
    onBest :: !Bool
  }
  deriving (Eq, Show)

-- | The next step of the store.
data Step
  = -- | the tip is the node's best block
    InSync
  | -- | take the tip back: the node's best chain does not have it
    Revert !Leaving !BlockHash
  | -- | take in the blocks of the best chain at these heights, in order
    Import ![BlockHeight]
  | -- | the node's answers do not agree with each other: its chain moved
    -- between them, and the store asks again
    Again
  | -- | the store does not follow the node for now
    Stop !Problem
  deriving (Eq, Show)

-- | How the node's best chain left the tip, which says what to do if the
-- node's files no longer hold the tip (see the head of the module).
data Leaving
  = -- | it has this other block at the tip's height
    Replaced !BlockHash
  | -- | it is shorter than the store's chain, and the node has the tip off
    -- it
    Shortened
  deriving (Eq, Show)

-- | The next step, from the tip, what the node says of the tip ('Nothing'
-- for a block that it does not have), the block of the node's best chain
-- at the tip's height ('Nothing' if that chain is shorter; asked only when
-- the tip is not on it, and not looked at otherwise), and the node's best
-- block. At most so many blocks are taken in at once. See the head of the
-- module.
next :: Int -> Tip -> Maybe Seen -> Maybe BlockHash -> Seen -> Step
next batch tip ours there best = case ours of
  Just seen | seen.onBest -> forward
  _ -> case there of
    Just h
      -- the node said that the tip is not on its best chain, and then that
      -- it is: its chain moved between the answers
      | h == tip.hash -> Again
      -- the genesis block is never taken back: a node of another network,
      -- which the link refuses before any walk
      | tip.height == 0 -> Stop (Genesis tip.hash h)
      | otherwise -> Revert (Replaced h) tip.hash
    Nothing
      | tip.height == 0 -> Stop (Behind tip best.hash best.height)
      | Just _ <- ours -> Revert Shortened tip.hash
      | otherwise -> Stop (Behind tip best.hash best.height)
  where
    forward
      | best.hash == tip.hash = InSync
      | best.height <= tip.height = Again
      | otherwise = Import [tip.height + 1 .. min best.height (tip.height + fromIntegral (max 1 batch))]

-- | Why a block that came does not fit on the tip.
data Misfit
  = -- | its bytes do not hash to the block that was asked for, but to this
    Forged !BlockHash
  | -- | it does not build on the tip: the node moved
    Moved
  deriving (Eq, Show)

-- | Whether a block, by its header, is the block asked for and builds on
-- the tip. The hash is checked first: bytes that are not the block named
-- say nothing of where the block is.
fits :: Tip -> BlockHash -> BlockHeader -> Either Misfit ()
fits tip asked header
  | headerHash header /= asked = Left (Forged (headerHash header))
  | header.prev /= tip.hash = Left Moved
  | otherwise = Right ()

-- | Why the store does not follow its node: what the node says cannot be
-- followed yet, or without what the store no longer has, or cannot be
-- believed.
data Problem
  = -- | the node does not have the tip on its best chain, which does not
    -- reach the tip's height, and the store took nothing back that the
    -- node's files do not hold: the tip, then the node's best block and
    -- its height
    Behind !Tip !BlockHash !BlockHeight
  | -- | the node's best chain has another block at the tip's height, and
    -- the node's files no longer hold the tip, or its undo record, to take
    -- it back: the tip, and the node's block at its height
    Gone !Tip !BlockHash
  | -- | the node's best chain has another block at height 0 than the
    -- store's genesis block: the store's, then the node's
    Genesis !BlockHash !BlockHash
  | -- | the node gave, for the block asked for at this height, bytes that
    -- hash to another block
    WrongBytes !BlockHash !BlockHeight !BlockHash
  | -- | the node's files do not give the block asked for at this height,
    -- which the node has: why (a store that shares them,
    -- @docs\/shared-files.md@)
    FilesWrong !BlockHash !BlockHeight !Text
  deriving (Eq, Show)

-- | What an operator reads of a problem, with what to do.
describeProblem :: Problem -> Text
describeProblem = \case
  Behind tip best height ->
    T.unwords
      [ "The node's best chain ends at block",
        blockHashToHex best,
        "of height",
        T.pack (show height) <> ",",
        "below the best block of the store,",
        blockHashToHex tip.hash,
        "of height",
        T.pack (show tip.height) <> ",",
        "which the node does not have on that chain:",
        "the node is behind the store, as after a crash before it flushed its files,",
        "or while it downloads or connects blocks.",
        "The store takes no block back because its node is behind.",
        "It follows the node again once the node's chain reaches that height."
      ]
  Gone tip other ->
    T.unwords
      [ "The best chain of the node has block",
        blockHashToHex other,
        "at height",
        T.pack (show tip.height) <> ",",
        "where the store has block",
        blockHashToHex tip.hash <> ",",
        "and the node's files no longer hold that block or its undo record:",
        "the node crashed before it flushed them, wrote other blocks over them,",
        "and then left the block.",
        "The store keeps no copy of a block, and cannot take it back.",
        "Only a new database mends this: delete the store's database, and start the store again.",
        "The store follows the node no more, and goes on answering from its own chain."
      ]
  Genesis ours theirs ->
    T.unwords
      [ "The node's best chain starts at block",
        blockHashToHex theirs <> ",",
        "and the store's at block",
        blockHashToHex ours <> ":",
        "the node is of another network."
      ]
  WrongBytes asked height got ->
    T.unwords
      [ "The node gave, for block",
        blockHashToHex asked,
        "at height",
        T.pack (show height) <> ",",
        "bytes that hash to block",
        blockHashToHex got <> ":",
        "the node is broken or not the node it seems, and the store follows it no more."
      ]
  FilesWrong _ _ why -> why

-- | The answers that the walk needs, and what it does with them, in any
-- monad: the RPC client and the database of a store, or a model in the
-- tests.
data Walk m block = Walk
  { -- | the tip of the store, now
    tip :: !(m Tip),
    -- | the node's best block (@getbestblockhash@, then @getblockheader@)
    best :: !(m Seen),
    -- | what the node says of a block (@getblockheader@): 'Nothing' if it
    -- does not have it
    seen :: !(BlockHash -> m (Maybe Seen)),
    -- | the hashes of the best chain at heights, in order, up to the first
    -- height that the node does not have (@getblockhash@)
    hashesAt :: !([BlockHeight] -> m [BlockHash]),
    -- | a block (@getblock HASH 0@, or the node's files): 'Nothing' if the
    -- node does not have it, an error if its files do not give a block
    -- that it has
    block :: !(BlockHash -> m (Either Text (Maybe block))),
    -- | the header of a block that came
    headerOf :: !(block -> BlockHeader),
    -- | take the tip back: 'False', with nothing changed, if the node's
    -- files no longer hold it or its undo record
    revert :: !(BlockHash -> m Bool),
    -- | take a block in, on the tip given
    import' :: !(Tip -> block -> m ())
  }

-- | How a walk ended.
data Outcome
  = -- | the tip is the node's best block, with how many blocks were taken
    -- back and in on the way
    Followed !Int !Int
  | -- | the store does not follow the node, for now or for good
    Refused !Problem
  deriving (Eq, Show)

-- | Follow the node until the tip is its best block, at most so many
-- blocks taken in to a round: see the head of the module.
walk :: (Monad m) => Int -> Walk m block -> m Outcome
walk batch w = go 0 0
  where
    go reverted imported = do
      t <- w.tip
      b <- w.best
      ours <- if t.hash == b.hash then return (Just b) else w.seen t.hash
      -- the block of the best chain at the tip's height, asked only when
      -- the tip is not on that chain
      there <- case ours of
        Just o | o.onBest -> return Nothing
        _ -> listToMaybe <$> w.hashesAt [t.height]
      case next batch t ours there b of
        InSync -> return (Followed reverted imported)
        Again -> go reverted imported
        Stop p -> return (Refused p)
        Revert leaving h ->
          w.revert h >>= \case
            True -> go (reverted + 1) imported
            False -> return . Refused $ case leaving of
              Replaced other -> Gone t other
              Shortened -> Behind t b.hash b.height
        Import hs -> do
          hashes <- w.hashesAt hs
          r <- along t (zip hs hashes) 0
          case r of
            Left p -> return (Refused p)
            Right n -> go reverted (imported + n)
    -- take the blocks in while they fit, and say how many were
    along _ [] n = return (Right n)
    along t ((height, h) : rest) n =
      w.block h >>= \case
        Left why -> return (Left (FilesWrong h height why))
        -- the node no longer has it: ask again
        Right Nothing -> return (Right n)
        Right (Just blk) -> case fits t h (w.headerOf blk) of
          Left (Forged got) -> return (Left (WrongBytes h height got))
          Left Moved -> return (Right n)
          Right () -> do
            w.import' t blk
            along (Tip h height) rest (n + 1)
