-- |
-- Module      : Haskoin.Store.Consensus
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Whether the store has refused a block that miners made, and has not yet
-- connected a valid block since: the @consensus@ section of @\/health@
-- ('consensusHealth').
--
-- = Why a refused block is a failure of the health
--
-- Miners spend real work on a block. A block whose header has that work,
-- and whose body breaks a rule of the chain, costs its miner the reward,
-- so miners make valid blocks. When the store refuses one, something went
-- badly wrong: a miner whose software is broken, a split of the network,
-- or a fault in Haskoin itself, which then disagrees with the nodes. In
-- each case the store may no longer follow the chain that the network
-- follows, and its answers may be wrong. So the health check fails, and a
-- load balancer stops sending it requests, until a later block passes
-- every check and is connected: the store and the network agree again.
--
-- A header that fails its proof of work is none of this. Anybody can send
-- one for free, and the node turns it away before it is a block that the
-- store could fetch. Nor is a block that is not what its header commits to
-- (@BLOCK_MUTATED@): those bytes may be a peer's forgery, and the block of
-- that header may come whole from another peer. Nor is a block that is
-- slow, or missing.
--
-- = What clears it
--
-- A block that is connected after the refusal, and that got every check:
-- the scripts too, from a peer of the network. A block that the hybrid
-- rule spares its scripts, or one of the node of @--node-rpc@, which the
-- store takes on its word, does not show that the store and the network
-- agree on every rule, and does not clear it.
--
-- = Where it is kept
--
-- In memory: the database has no place for it, and one would be a new
-- version of its format. A store that restarts forgets a refusal that was
-- not cleared. The block stays marked invalid in the header chain, so the
-- store does not follow it, and its log says why.
module Haskoin.Store.Consensus
  ( Consensus (..),
    Refusal (..),
    sound,
    refuse,
    validated,
    consensusHealth,
  )
where

import Data.Text (Text)
import Data.Time.Clock (UTCTime)
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Data (ConsensusHealth (..), RefusalHealth (..))

-- | A block that the store refused for breaking a rule of the chain.
data Refusal = Refusal
  { hash :: !BlockHash,
    height :: !BlockHeight,
    -- | the reject string of the node, such as @bad-cb-amount@
    reason :: !Text,
    -- | when the store refused it
    time :: !UTCTime
  }
  deriving (Eq, Show)

-- | What the store knows of its agreement with the network.
data Consensus = Consensus
  { -- | the last block refused for breaking a rule, if any since the
    -- store started, kept after a valid block cleared it
    refused :: !(Maybe Refusal),
    -- | whether a block that got every check was connected since that
    -- refusal
    cleared :: !Bool
  }
  deriving (Eq, Show)

-- | No unresolved refusal: none since the store started, or a block that
-- got every check was connected since the last one.
sound :: Consensus -> Bool
sound c = case c.refused of
  Nothing -> True
  Just _ -> c.cleared

-- | A block was refused for breaking a rule: the store is not sound
-- until a block that gets every check is connected.
refuse :: Refusal -> Consensus -> Consensus
refuse r _ = Consensus {refused = Just r, cleared = False}

-- | A block that got every check was connected: the last refusal, if any,
-- is resolved, and kept for the operator to read.
validated :: Consensus -> Consensus
validated c = c {cleared = True}

-- | The @consensus@ section of @\/health@, as the t'ConsensusHealth' that
-- haskoin-store-data defines, so that a client reads it: @sound@, and the
-- last refusal, if any.
consensusHealth :: Consensus -> ConsensusHealth
consensusHealth c =
  ConsensusHealth
    { sound = sound c,
      lastRefusal =
        fmap
          ( \r ->
              RefusalHealth
                { hash = r.hash,
                  height = r.height,
                  reason = r.reason,
                  time = r.time
                }
          )
          c.refused
    }
