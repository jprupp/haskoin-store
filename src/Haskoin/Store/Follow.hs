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
-- and the node going from one to the other, a block that the node was told
-- to forget. The store must end on the node's best chain, one block at a
-- time, and never import a block that does not build on its own best
-- block.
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
-- * __The settled block__: the last block of the settled files, which the
--   store cannot take back (@docs\/tip-layer.md@).
--
-- = The steps
--
-- 'next' decides one step, from the settled block, whether the node has
-- it on its best chain, the tip, what the node says of the tip, and the
-- node's best block:
--
-- 1. The node does not have the tip on its best chain: take the tip back
--    ('Revert'), unless it is the settled block or below it, or the node
--    does not have the settled block on its best chain either ('Stop').
--    The second is checked before anything is taken back: a node whose
--    best chain leaves the settled block, for a moment or for good, would
--    otherwise have the store take back its tip layer down to the settled
--    block, and then stop there, with a chain that is neither its own nor
--    the node's.
-- 2. The tip is the node's best block: nothing to do ('InSync').
-- 3. The tip is on the best chain, below the best block: take in the
--    blocks at the next heights ('Import'), at most so many at once.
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
-- = Why one step at a time
--
-- A plan of every step from one set of answers would be stale as soon as
-- the node moves, and the store would then have to tell which part of the
-- plan still holds. Deciding each step from fresh answers costs one more
-- question to the node for each block taken back, and none for a block
-- taken in: the hashes of the next heights come in one batch.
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

import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, blockHashToHex, headerHash)

-- | A block of the store's chain: its hash and its height. The tip, and
-- the settled block.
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
  | -- | take the tip back: the node does not have it on its best chain
    Revert !BlockHash
  | -- | take in the blocks of the best chain at these heights, in order
    Import ![BlockHeight]
  | -- | the node's answers do not agree with each other: its chain moved
    -- between them, and the store asks again
    Again
  | -- | following would take the settled block back
    Stop !Problem
  deriving (Eq, Show)

-- | The next step, from the settled block (if the store has settled
-- files), whether the node has it on its best chain (asked only when the
-- tip is not on it: 'True' otherwise, and without settled files), the
-- tip, what the node says of the tip ('Nothing' for a block that it does
-- not have), and the node's best block. At most so many blocks are taken
-- in at once.
next :: Int -> Maybe Tip -> Bool -> Tip -> Maybe Seen -> Seen -> Step
next batch settled settledOnBest tip ours best = case ours of
  Just seen | seen.onBest -> forward
  _
    | Just s <- settled,
      tip.height <= s.height || not settledOnBest ->
        Stop (LeavesSettled s best.hash best.height)
    | otherwise -> Revert tip.hash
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

-- | Why the store stops following its node: what the node says cannot be
-- followed without losing what the store must keep, or cannot be
-- believed.
data Problem
  = -- | the node's best chain leaves the settled block: the settled block,
    -- then the node's best block and its height
    LeavesSettled !Tip !BlockHash !BlockHeight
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
  LeavesSettled s best height ->
    T.unwords
      [ "The best chain of the node, at block",
        blockHashToHex best,
        "of height",
        T.pack (show height) <> ",",
        "leaves the settled block",
        blockHashToHex s.hash,
        "of height",
        T.pack (show s.height) <> ":",
        "the settled files cannot follow a reorganisation that deep.",
        "The store follows no block and goes on answering from its own chain.",
        "To follow the new chain, make a new bootstrap from a node on that chain."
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
    -- | the settled block, if the store has settled files
    settled :: !(m (Maybe Tip)),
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
    -- | take the tip back
    revert :: !(BlockHash -> m ()),
    -- | take a block in, on the tip given
    import' :: !(Tip -> block -> m ())
  }

-- | How a walk ended.
data Outcome
  = -- | the tip is the node's best block, with how many blocks were taken
    -- back and in on the way
    Followed !Int !Int
  | -- | the store follows the node no more
    Refused !Problem
  deriving (Eq, Show)

-- | Follow the node until the tip is its best block, at most so many
-- blocks taken in to a round: see the head of the module.
walk :: (Monad m) => Int -> Walk m block -> m Outcome
walk batch w = go 0 0
  where
    go reverted imported = do
      t <- w.tip
      s <- w.settled
      b <- w.best
      ours <- if t.hash == b.hash then return (Just b) else w.seen t.hash
      -- whether the settled block is on the node's best chain, asked only
      -- before a block would be taken back
      settledOn <- case (ours, s) of
        (Just o, _) | o.onBest -> return True
        (_, Just st) | st.hash /= t.hash -> maybe False (.onBest) <$> w.seen st.hash
        _ -> return True
      case next batch s settledOn t ours b of
        InSync -> return (Followed reverted imported)
        Again -> go reverted imported
        Stop p -> return (Refused p)
        Revert h -> w.revert h >> go (reverted + 1) imported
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
