-- |
-- Module      : Haskoin.Store.BlockNode
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A block of the chain that the store follows, as an import needs it: its
-- header, its height and the work of the chain up to it. The follower
-- makes one from what the node gives ("Haskoin.Store.Follower"), and the
-- import writes its height and work with the block
-- ("Haskoin.Store.Logic").
--
-- = Why the store has its own
--
-- haskoin-core had a record of this name in its chain of headers, which
-- the store's peer-to-peer node kept. That chain is gone with the node:
-- the node that the store follows keeps the headers. What the store needs
-- of it is three fields and the work of a header, plain arithmetic on its
-- @bits@ that checks nothing ('headerWork').
module Haskoin.Store.BlockNode
  ( BlockNode (..),
    genesisNode,
    isGenesis,
    headerWork,
  )
where

import Haskoin (BlockHeader (..), BlockHeight, Network (..))
import Haskoin.Store.NodeFiles.ChainMap (compactWork)

-- | A block of the chain, with its height and the work of the chain up to
-- it, its own included.
data BlockNode = BlockNode
  { header :: !BlockHeader,
    height :: !BlockHeight,
    work :: !Integer
  }
  deriving (Eq, Show)

-- | The first block of a network.
genesisNode :: Network -> BlockNode
genesisNode net =
  BlockNode
    { header = net.genesisHeader,
      height = 0,
      work = headerWork net.genesisHeader
    }

-- | Whether a block is the first of its network.
isGenesis :: BlockNode -> Bool
isGenesis n = n.height == 0

-- | The work of a header, from its target in compact form: @GetBlockProof@
-- of @chain.cpp@ of both nodes ('compactWork').
headerWork :: BlockHeader -> Integer
headerWork h = compactWork h.bits
