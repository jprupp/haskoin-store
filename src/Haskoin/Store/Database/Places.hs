-- |
-- Module      : Haskoin.Store.Database.Places
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where the transactions of a block start in the records of the node's
-- files.
module Haskoin.Store.Database.Places (blockTxPlaces) where

import Control.Monad (unless)
import Data.Bifunctor qualified as Bifunctor
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Haskoin (Network)
import Haskoin.Store.Database.Types (TxPlaces, txPlaces)
import Haskoin.Store.NodeFiles (UndoError (..), undoListOffsets)

-- | Where each transaction of a block starts, for its t'TxPlaces': the
-- offset of the first transaction in the block (after the header and the
-- count), the size of each transaction with its witness, in the order of
-- the block, and the undo data of the block without its checksum, which a
-- block of only a coinbase may lack. 'Left' for undo data that does not
-- decode, or that has not one list of coins for each transaction but the
-- coinbase.
blockTxPlaces :: Network n -> Int -> [Int] -> Maybe ByteString -> Either String TxPlaces
blockTxPlaces net first sizes undo = do
  let starts = take (length sizes) (scanl (+) first sizes)
  coins <- case undo of
    Nothing
      | length sizes <= 1 -> return [0]
      | otherwise -> Left "a block that spends coins has no undo data"
    Just bytes -> do
      lists <- Bifunctor.first (\(BadUndoData e) -> e) (undoListOffsets net bytes)
      unless (length lists + 1 == length sizes) $
        Left "the undo data has not one list of coins for each transaction but the coinbase"
      -- the coinbase has none: its list ends where it starts
      return (take 1 (lists <> [B.length bytes]) <> lists)
  return (txPlaces (zip (map fromIntegral starts) (map fromIntegral coins)))
