-- |
-- Module      : Haskoin.Store.Bootstrap.Numbers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The tx number of a transaction from its place in the chain: what the
-- temporary files of a bootstrap hold is a height and a position, and
-- what the sediment folder holds is a number in 4 bytes.
module Haskoin.Store.Bootstrap.Numbers (placeNumber) where

import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Store.Database.Records (txNumber32)

-- | The tx number of the transaction at a height and a position in its
-- block, from the number of the first transaction of each height, then
-- the count of the chain. 'Left' for a place that the chain does not
-- have, or a number that the tables cannot keep ('txNumber32').
placeNumber :: VS.Vector Word64 -> Word32 -> Word32 -> Either String Word32
placeNumber firsts height position
  | at + 1 >= VS.length firsts = Left "a place outside the chain"
  | number >= firsts VS.! (at + 1) = Left "a place outside its block"
  | otherwise = txNumber32 number
  where
    at = fromIntegral height
    number = firsts VS.! at + fromIntegral position
{-# INLINE placeNumber #-}
