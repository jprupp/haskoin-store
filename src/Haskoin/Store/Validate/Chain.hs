-- |
-- Module      : Haskoin.Store.Validate.Chain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The best chain of headers that holds no block that failed validation:
-- the chain that a store follows.
--
-- = Why the store keeps this, and not the node
--
-- haskoin-node keeps the chain of headers, and its best header is the one
-- with the most work. It has no way to be told that a block is invalid:
-- nothing in "Haskoin.Node.Chain" marks a header, so the node goes on
-- naming a chain as the best after the store refused one of its blocks.
-- This module is the smallest thing that stands in for that: the set of
-- the blocks that failed, kept in the database
-- ("Haskoin.Store.Validate.State"), and the choice of the tip to follow
-- given that set.
--
-- When the node marks blocks invalid itself, this module goes: 'validBest'
-- becomes the best header of the node, and 'markInvalid' its call. The
-- head of 'validBest' says what is lost until then.
--
-- = The choice
--
-- A block that failed is invalid for good, and so is every block that
-- builds on it. So the tip to follow is the one with the most work among
-- the headers that have no such block below them. The node gives one
-- header, its best, and none of the others that it has: there is no list
-- of the tips of its tree. So the store takes the best of the tips that
-- it knows of:
--
-- * the best header of the node, when no block below it failed: the usual
--   case, with no failed block at all, costs one read of a set that is
--   empty;
-- * otherwise the parent of the lowest block that failed below the best
--   header;
-- * the tips that the store itself was on before it left them for a
--   branch with more work ('rememberTip'): it goes back to one of them
--   when the branch fails, as the nodes do;
-- * the header with the most work that a peer announced since the store
--   started ('hint'): how the store hears that a branch other than the
--   node's best has grown.
--
-- Each is cut below the lowest failed block under it. Of two with the same
-- work the first in that order wins, where the nodes keep the one whose
-- block they had first: a tip that the store was on comes before the rest
-- of a branch that it only tried.
module Haskoin.Store.Validate.Chain
  ( ValidChain (..),
    HeaderReads (..),
    newValidChain,
    validBest,
    onValidChain,
    markInvalid,
    isInvalid,
    invalidBlocks,
    rememberTip,
    forgetTips,
    hint,
    validHeaders,
    chainReads,
  )
where

import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVarIO)
import Control.Monad (unless)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Maybe (catMaybes, maybeToList)
import Data.Text (Text)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Database.RocksDB.Query (writeBatch)
import Haskoin (BlockHash, BlockHeight, BlockNode (..), headerHash)
import Haskoin.Node (Chain, chainGetAncestor, chainGetBest, chainGetBlock, chainRunHeaders)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Validate (Headers (..))
import Haskoin.Store.Validate.State
import Haskoin.Validation (chainContextAt)

-- | What the choice reads of the chain of headers: the header chain of
-- the node for a store ('chainReads'), a chain in memory for a test.
data HeaderReads = HeaderReads
  { -- | the header with the most work
    best :: !(IO BlockNode),
    -- | a header by its hash, on any branch
    node :: !(BlockHash -> IO (Maybe BlockNode)),
    -- | the block of the chain of a header at a height
    ancestor :: !(BlockHeight -> BlockNode -> IO (Maybe BlockNode))
  }

-- | The header chain of a node, as the choice reads it.
chainReads :: Chain -> HeaderReads
chainReads ch = HeaderReads {best = chainGetBest ch, node = chainGetBlock ch, ancestor = chainGetAncestor ch}

-- | The chain that a store follows: the headers, the database that keeps
-- the blocks that failed and the tips left behind, and what is in memory
-- of both.
data ValidChain = ValidChain
  { headers :: !HeaderReads,
    db :: !DatabaseReader,
    -- | the blocks that failed, with their heights: what the database
    -- holds, read once
    failed :: !(TVar (HashMap BlockHash BlockHeight)),
    -- | the header with the most work that a peer announced
    hinted :: !(TVar (Maybe BlockNode))
  }

-- | The chain of a store, with the blocks that its database says failed.
newValidChain :: HeaderReads -> DatabaseReader -> IO ValidChain
newValidChain headers db = do
  marked <- listInvalid db
  failed <- newTVarIO (HashMap.fromList [(h, v.height) | (h, v) <- marked])
  hinted <- newTVarIO Nothing
  return ValidChain {headers, db, failed, hinted}

-- | A header cut below the lowest block of its chain that failed, and
-- whether it was cut.
validPart :: ValidChain -> HashMap BlockHash BlockHeight -> BlockNode -> IO (Maybe BlockNode, Bool)
validPart vc bad n = do
  below <- mapM under (HashMap.toList bad)
  case catMaybes below of
    [] -> return (Just n, False)
    heights -> do
      -- the genesis block cannot fail: a height is at least 1
      cut <- vc.headers.ancestor (minimum heights - 1) n
      return (cut, True)
  where
    under (h, height)
      | height > n.height || height == 0 = return Nothing
      | otherwise =
          vc.headers.ancestor height n >>= \case
            Just a | headerHash a.header == h -> return (Just height)
            _ -> return Nothing

-- | The tip of the best chain of headers with no block that failed, of
-- those that the store knows (see the head of the module).
--
-- What is lost against a node that marks its own headers: a branch that
-- neither the node calls best, nor the store was on, nor a peer announced
-- since the store started is not seen, however much work it has. The store
-- then stays on the best valid tip that it knows until that branch has
-- the most work of all, or a peer announces it.
validBest :: ValidChain -> IO BlockNode
validBest vc = do
  top <- vc.headers.best
  bad <- readTVarIO vc.failed
  if HashMap.null bad
    then return top
    else
      validPart vc bad top >>= \case
        (Just n, False) -> return n
        (cut, _) -> do
          former <- catMaybes <$> (mapM vc.headers.node =<< getFormerTips vc.db)
          hinted <- readTVarIO vc.hinted
          others <- mapM (fmap fst . validPart vc bad) (former <> maybeToList hinted)
          return (choose top (catMaybes others <> maybeToList cut))
  where
    -- the most work, the first of two with as much; the best header of
    -- the node only if nothing else is known, which the genesis block
    -- rules out
    choose top = \case
      [] -> top
      n : ns -> foldl (\a b -> if b.work > a.work then b else a) n ns

-- | Whether a block is on the chain of 'validBest'.
onValidChain :: ValidChain -> BlockHash -> IO Bool
onValidChain vc h = do
  top <- validBest vc
  vc.headers.node h >>= \case
    Nothing -> return False
    Just n -> (== Just n) <$> vc.headers.ancestor n.height top

-- | Mark a block as failed, with the reject string of the node: neither it
-- nor a block that builds on it is followed or asked for again. Written
-- to the database at once, so that a store that starts again knows it.
markInvalid :: ValidChain -> BlockNode -> Text -> IO ()
markInvalid vc n reason = unless (n.height == 0) $ do
  time <- round <$> getPOSIXTime
  let h = headerHash n.header
  writeBatch vc.db.db [invalidOp h InvalidVal {height = n.height, reason, time}]
  atomically (modifyTVar' vc.failed (HashMap.insert h n.height))

-- | Whether a block was marked as failed.
isInvalid :: ValidChain -> BlockHash -> IO Bool
isInvalid vc h = HashMap.member h <$> readTVarIO vc.failed

-- | How many blocks are marked as failed.
invalidBlocks :: ValidChain -> IO Int
invalidBlocks vc = HashMap.size <$> readTVarIO vc.failed

-- | Remember a tip that the store is about to leave for another branch,
-- the newest last, eight at most.
rememberTip :: ValidChain -> BlockHash -> IO ()
rememberTip vc h = do
  tips <- getFormerTips vc.db
  unless (h `elem` tips) $
    writeBatch vc.db.db [formerTipsOp (reverse (take 8 (reverse (tips <> [h]))))]

-- | Forget the tips left behind: the store is on the best header of the
-- node, which has no failed block below it.
forgetTips :: ValidChain -> IO ()
forgetTips vc = do
  tips <- getFormerTips vc.db
  unless (null tips) $ do
    top <- vc.headers.best
    bad <- readTVarIO vc.failed
    (_, cut) <- validPart vc bad top
    unless cut (writeBatch vc.db.db [formerTipsOp []])

-- | A peer announced a header: keep it if it has more work than the last
-- one kept.
hint :: ValidChain -> BlockNode -> IO ()
hint vc n = atomically . modifyTVar' vc.hinted $ \case
  Just old | old.work >= n.work -> Just old
  _ -> Just n

-- | What validation reads of the headers of a node: where the chain
-- stands for a child of a block, and the height of the tip of the best
-- valid chain.
validHeaders :: Chain -> ValidChain -> Headers
validHeaders ch vc =
  Headers
    { contextAfter = \prev heights ->
        chainGetBlock ch prev >>= \case
          Nothing -> return (Left "The header chain does not have the parent of the block")
          Just p -> chainRunHeaders ch (chainContextAt p heights),
      tipHeight = (.height) <$> validBest vc
    }
