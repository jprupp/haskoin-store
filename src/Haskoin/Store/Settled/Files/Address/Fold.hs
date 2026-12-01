{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Address.Fold
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the recent address file after a fold: the records of
-- the recent file before it, with what the blocks of the fold change.
--
-- == The design
--
-- A recent record says what the blocks after the base did to an address
-- ("Haskoin.Store.Settled.Files.Address.Join"): its transactions, the outputs
-- that these blocks made and did not spend, what they paid it, and the
-- outputs of the base that they spent. A fold adds blocks to these, so
-- the new record of an address is its record before the fold, if it had
-- one, with the blocks of the fold on top:
--
-- * the transactions of the fold come first in the history: their
--   numbers are above all others;
-- * the outputs of the fold that the fold does not spend come first in
--   the unspent outputs, and the unspent outputs of the record before
--   lose those that the fold spends;
-- * an output that the fold spends, from before the fold, and that the
--   record before does not have as unspent, is an output of the base: it
--   joins the spent outputs of the record.
--
-- An address that the fold does not touch keeps its record, byte for
-- byte. The records are in the order of their keys, as the records of
-- the file before and the changes are.
module Haskoin.Store.Settled.Files.Address.Fold
  ( Changes (..),
    foldRecords,
    changedData,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Short (fromShort)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Store.Settled.Files.Address.Record (AddressData (..), Kind (..), Output (..), decodeRecord, encodeRecord, recordFrame)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..))

-- | What the blocks of a fold change for one address.
data Changes = Changes
  { key :: !AddressKey,
    -- | the outputs of the blocks that pay the address
    funded :: ![Output],
    -- | the outputs of the address that the blocks spend, each with the
    -- number of its spender
    spent :: ![(Output, Word32)]
  }
  deriving (Eq, Show)

-- | The records of the recent file after a fold, in the order of their
-- keys, from the records before it and the changes of the fold, both in
-- the order of their keys. The fold starts at the transaction of this
-- number: an output below it was made before the fold. The records before
-- are read from their file, one at a time
-- ('Haskoin.Store.Settled.Files.Sorted.chunkRecords'), and a failure among them
-- comes through. A record that does not decode, or that the changes would
-- make wrong, ends the list with the reason.
foldRecords :: Word32 -> [Changes] -> [Either String ByteString] -> [Either String ByteString]
foldRecords first = go
  where
    go [] before = before
    go changes [] = map (record Nothing) changes
    go _ (Left why : _) = [Left why]
    go (changes : more) (Right old : before) = case compare (keyBytes changes.key) . fst <$> recordFrame old of
      Left problem -> [Left problem]
      Right LT -> record Nothing changes : go more (Right old : before)
      Right GT -> Right old : go (changes : more) before
      Right EQ -> record (Just old) changes : go more before
    record old changes = case traverse (fmap fst . decodeRecord Recent) old of
      Left problem -> Left problem
      Right decoded -> encodeRecord Recent (changedData first decoded changes)
    keyBytes (AddressKey bytes) = fromShort bytes

-- | The recent record of an address after a fold: its record before, if
-- it had one, with the changes of the fold: see the head of the module.
changedData :: Word32 -> Maybe AddressData -> Changes -> AddressData
changedData first before changes =
  AddressData
    { key = changes.key,
      received = maybe 0 (\old -> old.received) before + sum [output.amount | output <- changes.funded],
      history = VU.fromList (Set.toDescList (Set.fromList (map (\output -> output.tx) changes.funded <> map snd changes.spent))) <> maybe VU.empty (\old -> old.history) before,
      unspent = VU.fromList (newestFirst [output | output <- changes.funded, Set.notMember (point output) gone] <> [output | output <- unspentBefore, Set.notMember (point output) gone]),
      spent = VU.fromList (newestFirst (maybe [] (\old -> VU.toList old.spent) before <> [output | output <- spentBefore, Set.notMember (point output) unspentPoints]))
    }
  where
    point output = (output.tx, output.position)
    gone = Set.fromList [point output | (output, _) <- changes.spent]
    unspentBefore = maybe [] (\old -> VU.toList old.unspent) before
    unspentPoints = Set.fromList (map point unspentBefore)
    -- The outputs that the fold spends and that were made before it
    spentBefore = [output | (output, _) <- changes.spent, output.tx < first]
    -- The order of the outputs of a record: newest transaction first, then
    -- by position
    newestFirst = sortOn (\output -> (Down output.tx, output.position))
