{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Integration.Work
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The work of a made-up block, for the tests and the benchmarks that mine
-- blocks of their own on regtest: whether a header meets the target that
-- its bits say.
--
-- The store checks no work: the node that it follows does. The tests and
-- the benchmarks still mine their blocks to the target of regtest, so that
-- the blocks are those that a node would take, and a test that gives them
-- to a node, or compares them with a node's, means what it says. The check
-- is that of the nodes (@CheckProofOfWork@ of Bitcoin Core) without the
-- limit of the network: on regtest the bits of a made-up block are those
-- of the limit already.
module Haskoin.Store.Integration.Work
  ( meetsTarget,
    mineHeader,
  )
where

import Data.ByteString qualified as B
import Data.List (find)
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Word (Word32)
import Haskoin (BlockHeader (..), bsToInteger, decodeCompact, headerHash)

-- | Whether the hash of a header, as a number, is at most the target of
-- its bits, and the target is positive and does not overflow.
meetsTarget :: BlockHeader -> Bool
meetsTarget h = target > 0 && not over && pow <= target
  where
    (target, over) = decodeCompact h.bits
    -- the hash is written with its least significant byte first
    pow = bsToInteger (B.reverse (encode (headerHash h)))

-- | The first header, from nonce zero up, of those that a function makes
-- of a nonce, that meets its target ('meetsTarget'). On regtest, one try
-- in two does.
mineHeader :: (Word32 -> BlockHeader) -> BlockHeader
mineHeader candidate =
  fromMaybe (error "No nonce of 32 bits meets the target") (find meetsTarget (map candidate [0 ..]))
