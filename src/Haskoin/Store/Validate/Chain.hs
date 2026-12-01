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
-- = Who keeps the marks
--
-- The node does. haskoin-node 2.9.0 keeps the marks of invalid blocks in
-- its header database, as the reference nodes keep @BLOCK_FAILED_VALID@
-- in their block index: 'markInvalid' calls
-- 'Haskoin.Node.chainMarkInvalid', and from then on the best header of the
-- node is the tip with the most work of the branches that no mark covers
-- (@InvalidChainFound@ of Bitcoin Core), chosen from every tip of its tree
-- of headers. A peer that sends a header on a marked branch is judged as
-- the reference node judges it.
--
-- Until then the store kept its own marks in its database, and chose a tip
-- among the few that it knew of, since the node had no list of its tips.
-- That stand-in is gone. A database that still has its marks (keys @0x41@
-- and @0x43@ of "Haskoin.Store.Validate.State") has them deleted when the
-- store starts ('newValidChain'): the header database of the older node is
-- purged and synced again at the same time, so the headers that they name
-- are not there to be marked. A block that failed before fails again when
-- a peer offers it, and is marked then; what is lost is one download of
-- it.
--
-- = What is left here
--
-- The few questions that the block store and the validation ask, in the
-- words of the store: the tip to follow ('validBest'), whether a block is
-- on its chain ('onValidChain'), the mark ('markInvalid'; the reject
-- string is logged by the caller and kept in the totals of the
-- validation), and what the rules read of the headers ('validHeaders').
module Haskoin.Store.Validate.Chain
  ( ValidChain (..),
    newValidChain,
    validBest,
    onValidChain,
    markInvalid,
    isInvalid,
    invalidBlocks,
    validHeaders,
  )
where

import Control.Monad (unless, void)
import Database.RocksDB.Query (writeBatch)
import Haskoin (BlockHash, BlockNode (..), headerHash)
import Haskoin.Node
  ( Chain,
    ChainTip (..),
    chainGetAncestor,
    chainGetBest,
    chainGetBlock,
    chainIsInvalid,
    chainMarkInvalid,
    chainRunHeaders,
    chainTips,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Validate (ChainFacts (..))
import Haskoin.Store.Validate.State (forgetFormerTipsOp, forgetInvalidOp, listInvalid)
import Haskoin.Validation (chainContextAt)

-- | The chain that a store follows: the header chain of its node, which
-- keeps the marks.
newtype ValidChain = ValidChain
  { chain :: Chain
  }

-- | The chain of a store. The marks that a database of an earlier version
-- kept itself are deleted (see the head of the module).
newValidChain :: Chain -> DatabaseReader -> IO ValidChain
newValidChain chain db = do
  old <- listInvalid db
  writeBatch db.db (forgetFormerTipsOp : map (forgetInvalidOp . fst) old)
  return ValidChain {chain}

-- | The tip of the best chain of headers with no block that failed: the
-- best header of the node, which avoids every mark.
validBest :: ValidChain -> IO BlockNode
validBest vc = chainGetBest vc.chain

-- | Whether a block is on the chain of 'validBest'.
onValidChain :: ValidChain -> BlockHash -> IO Bool
onValidChain vc h = do
  top <- validBest vc
  chainGetBlock vc.chain h >>= \case
    Nothing -> return False
    Just n -> (== Just n) <$> chainGetAncestor vc.chain n.height top

-- | Mark a block as failed: neither it nor a block that builds on it is
-- followed or asked for again. The node keeps the mark in its database,
-- so that a store that starts again knows it, and has moved its best
-- header off the block when this returns. The genesis block is never
-- marked.
markInvalid :: ValidChain -> BlockNode -> IO ()
markInvalid vc n = unless (n.height == 0) $ void (chainMarkInvalid vc.chain (headerHash n.header))

-- | Whether a block was marked as failed, or builds on one that was.
isInvalid :: ValidChain -> BlockHash -> IO Bool
isInvalid vc = chainIsInvalid vc.chain

-- | How many tips of the tree of headers are on a branch marked as
-- failed, as @getchaintips@ lists them @invalid@: a refused block with
-- nothing on top of it counts once, and so does a branch built on it.
invalidBlocks :: ValidChain -> IO Int
invalidBlocks vc = length . filter (.invalid) <$> chainTips vc.chain

-- | What validation reads of the headers of a node: where the chain
-- stands for a child of a block, and the height of the tip of the best
-- valid chain.
validHeaders :: ValidChain -> ChainFacts
validHeaders vc =
  ChainFacts
    { contextAfter = \prev heights ->
        chainGetBlock vc.chain prev >>= \case
          Nothing -> return (Left "The header chain does not have the parent of the block")
          Just p -> chainRunHeaders vc.chain (chainContextAt p heights),
      tipHeight = (.height) <$> validBest vc
    }
