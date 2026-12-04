{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Tip
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The chain that a first build works on, from its first step to its
-- last.
--
-- == The problem
--
-- A first build takes minutes, and the node gets a new block every ten
-- minutes. Each run of the indexer maps the node's files again, and the
-- best chain of the new map is not the one of the map before. A step
-- that took the best chain of the moment would join the files of step
-- 2, which describe one chain, with the blocks of another. And a run
-- that gave step 2 the new chain would have it delete its files, since
-- their marker names another tip, and scan 900 GB again: a build that
-- stops and starts would never end.
--
-- == The design
--
-- The marker of step 2 names the tip of the chain that it scanned
-- ("Haskoin.Store.Settled.Build.ScanFiles"). That tip is the tip of the whole
-- build. The steps after step 2 take the chain that ends there, with
-- 'markedChain', from the newest map: the blocks above the tip are in
-- the map and are not read. A new run of the build takes its chain with
-- 'buildChain', which gives the chain of the marker as long as there is
-- one, so step 2 finds its own marker and does nothing. The blocks that
-- came since are for the indexer to follow when the build is complete.
--
-- A build that starts takes the chain of the node less its last
-- 'unsettled' blocks ('settledChain'): the files of the index hold the
-- settled blocks only, and the indexer keeps the others in memory.
--
-- == The node's files of the build
--
-- A hash names a block with all the blocks before it, so the chain of
-- the marker is the same in every map that holds its tip. A map that
-- does not hold it is the map of other files, such as those of another
-- node. 'markedChain' then gives 'TipGone', and the build starts again
-- from step 2.
--
-- A node that was reindexed (@-reindex@) has every block of the chain
-- under the same hash, and its blocks and undo records can be at other
-- places in its files: it writes its undo files again, in the order in
-- which it connects the blocks this time. The files of the build hold
-- such places: the table of blocks names the place of each block and of
-- its undo data, and step 2 leaves the undo records that it chose for
-- the blocks of doubts. So the marker of step 2 also holds the SHA-256
-- of the places of the blocks and of the undo records of its chain
-- ('chainPlaces'), and 'markedChain' gives 'PlacesMoved' when the map
-- of now gives other places. The whole build then starts again from
-- step 2, as for another node. The digest costs a read of the map:
-- about 24 MB to hash for a chain of a million blocks.
--
-- Rejected: the place of the tip alone. A reindex can leave the blocks
-- where they are and move the undo records only.
--
-- The tip of the marker can have left the main chain of the node since
-- step 2. The build goes on for it all the same: its files describe a
-- chain that was the main chain, and a build of settled blocks never
-- sees the case. Whoever follows the chain after the build handles it
-- as any reorganisation.
module Haskoin.Store.Settled.Build.Tip
  ( -- * The chain of a build that goes on
    markedChain,
    ChainGone (..),
    buildChain,
    chainPlaces,

    -- * The chain of a build that starts
    unsettled,
    settledChain,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, toLazyByteString, word32LE)
import Data.ByteString.Lazy qualified as BL
import Haskoin.Block.Common (BlockHash)
import Haskoin.Store.Settled.Build.ScanFiles (Marker (..))
import Haskoin.Store.Settled.Kernel.Sha256 (sha256Pieces)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap
  ( BlockTree,
    ChainBlock (..),
    ChainMap,
    LinkedBlock (..),
    MapError,
    Pairing,
    bestChain,
    chainBlock,
    chainBlocks,
    chainLength,
    chainTo,
  )

-- | Why the map of the node's files of now does not hold the chain of a
-- marker of step 2.
data ChainGone
  = -- | the tip of the marker is not in the files, or a block before it
    -- has no undo record there
    TipGone !MapError
  | -- | The chain is in the files, and a block or an undo record of it
    -- is at another place than when step 2 read it: a reindex.
    PlacesMoved
  deriving (Eq, Show)

-- | The chain that the files of a complete step 2 describe, in a map of
-- the node's files as they are now: the chain that ends with the tip of
-- the marker, whatever the best chain of the map is, with each block
-- and each undo record where step 2 read it.
markedChain :: Marker -> BlockTree -> Pairing -> Either ChainGone ChainMap
markedChain marker tree pairing = do
  chain <- either (Left . TipGone) Right (chainTo marker.tipHash tree pairing)
  if chainPlaces chain == marker.places then Right chain else Left PlacesMoved

-- | The chain that a run of the first build takes: the chain of the
-- marker of step 2 when there is a marker and the files still hold its
-- chain, and the best chain of the map when not, for a build that
-- starts. For a measure: the first build itself takes the settled
-- blocks of a build that starts ("Haskoin.Store.Settled.Build.FirstBuild").
buildChain :: Maybe Marker -> BlockTree -> Pairing -> ChainMap
buildChain marker tree pairing = case marker of
  Just found | Right chain <- markedChain found tree pairing -> chain
  _ -> bestChain tree pairing

-- | The SHA-256 of the places of a chain: for each block from the
-- first, the number of its block file, its offset and its size, then
-- the same three numbers for its undo data, or three zeros for the
-- first block, which has none. Each number is 4 bytes, least
-- significant byte first: a block file is far below 4 GB.
chainPlaces :: ChainMap -> ByteString
chainPlaces chain = sha256Pieces (BL.toChunks (toLazyByteString (foldMap places (chainBlocks chain))))
  where
    places :: ChainBlock -> Builder
    places b = place b.block.place <> maybe (place (Place 0 0 0)) place b.undo
    place p = foldMap (word32LE . fromIntegral) [p.file, p.offset, p.size]

-- | The blocks at the top of the best chain that a first build leaves
-- out, which the indexer holds in memory: 100, the count after which
-- @hw@ calls a block settled.
unsettled :: Int
unsettled = 100

-- | The chain of a first build that starts: the chain that ends with
-- the node's best block, or the best chain of the files when the node
-- does not say ('bestChain'), less its last blocks, this many. A chain
-- of fewer blocks gives its first block alone.
settledChain :: Int -> Maybe BlockHash -> BlockTree -> Pairing -> Either MapError ChainMap
settledChain left best tree pairing = do
  chain <- maybe (Right (bestChain tree pairing)) (\hash -> chainTo hash tree pairing) best
  case chainBlock chain (fromIntegral (max 0 (chainLength chain - 1 - left))) of
    Just settled | left > 0 -> chainTo settled.block.hash tree pairing
    _ -> Right chain
