-- |
-- Module      : Haskoin.Store.Database.Rocks.Merge
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The merge operator of the database: how RocksDB works out an address
-- balance from the merge records that the import of a block writes.
--
-- = The problem
--
-- A block changes the balance of every address that it pays or spends
-- from, and adds a spender to the group of every output that it spends.
-- Read, changed and written back, each would be most of the reads of a
-- block, and read only to be changed.
--
-- = Merge records
--
-- RocksDB has a third kind of write besides a put and a delete: a merge
-- record, which says how a value changes and is written without reading
-- anything. The __merge operator__ of the column family works out the value
-- later, from the value that the key had and the records written since:
-- when the key is read, and when a compaction brings them together, after
-- which the key holds a plain value again.
--
-- So the import of a block writes, for each address, the differences to
-- its balance ('Haskoin.Store.Database.Rocks.Writer.mergeBalance'), and does
-- not read it.
--
-- = The operator
--
-- It is a C function, in @cbits\/haskoin_store_merge.c@, because RocksDB
-- calls it from its own threads. A merge record has the format of a
-- value, so that applying records to a value and combining records with
-- each other are one operation: a record is five differences in the forty
-- bytes of a 'Haskoin.Store.Database.Types.BalVal', and merging adds each
-- of the five numbers modulo 2^64 ('balanceOperator'). A key without a
-- value counts from zero.
--
-- The token balances have records of the same format and an operator of
-- their own, 'tokenOperator', which adds the same way but for the last
-- number, the amount of tokens received: it stops at 2^64 - 1 instead of
-- wrapping around ('Haskoin.Store.Database.Types.addReceived').
--
-- = What it asks
--
-- * __Every program that opens the database sets the operator__: it is
--   in the configuration of the column families of the balances
--   ('Haskoin.Store.Database.Rocks.Reader.columnFamilyConfig'), so nothing in
--   this package can open it without. RocksDB itself does not refuse to:
--   it then drops the merge records that are still in its write-ahead log,
--   and cannot read the others
--   ('Haskoin.Store.Database.Rocks.Reader.layeredFamilyConfig').
--
-- * __Readers pay for the merge.__ A read of a key with merge records
--   pending looks into every table file that has one of them, down to the
--   value, and merges: a few microseconds a key, which
--   @haskoin-store-bench merge@ measures (@docs\/block-import.md@).
--
-- * __Reverts read.__ Only the import of a block writes merge records.
--   Taking a block out of the chain, and everything else that changes a
--   balance, reads the value and writes it whole, or deletes it: a put or
--   a delete hides the merge records under it.
module Haskoin.Store.Database.Rocks.Merge
  ( balanceOperator,
    tokenOperator,
    historyOperator,
  )
where

import Database.RocksDB (FullMerge, MergeOperator (..), PartialMerge)
import Foreign.Ptr (FunPtr)

foreign import ccall "&haskoin_store_balance_full_merge" balanceFullMerge :: FunPtr FullMerge

foreign import ccall "&haskoin_store_balance_partial_merge" balancePartialMerge :: FunPtr PartialMerge

foreign import ccall "&haskoin_store_token_full_merge" tokenFullMerge :: FunPtr FullMerge

foreign import ccall "&haskoin_store_token_partial_merge" tokenPartialMerge :: FunPtr PartialMerge

foreign import ccall "&haskoin_store_history_full_merge" historyFullMerge :: FunPtr FullMerge

foreign import ccall "&haskoin_store_history_partial_merge" historyPartialMerge :: FunPtr PartialMerge

-- | The merge operator of the column family of address balances. A merge
-- record is a 'Haskoin.Store.Database.Types.BalVal' of five differences,
-- each added to its number modulo 2^64, so that a number goes down by
-- adding its two's complement. A balance that is not there counts from
-- zero.
balanceOperator :: MergeOperator
balanceOperator =
  MergeFunctions
    { mergeName = "haskoin-store-balance-1",
      fullMerge = balanceFullMerge,
      partialMerge = balancePartialMerge
    }

-- | The merge operator of the column families of token balances (@tok-bal@
-- and @holder@). A record is a 'Haskoin.Store.Database.Types.TokBalVal' of
-- five differences, added as 'balanceOperator' adds them, but for the
-- amount received, which stops at 2^64 - 1
-- ('Haskoin.Store.Database.Types.addTokBalVal').
--
-- = Why an operator of its own
--
-- A category has at most 2^63 - 1 tokens, but the amount that an address
-- received counts them each time they come back, and can pass what 64 bits
-- hold. Stopped at the ceiling, it is exact below it and a lower bound
-- above, with the format of the database unchanged. The balances in
-- satoshis keep 'balanceOperator': no amount of coins comes near the
-- ceiling, and they keep the operator that their table files name.
--
-- Its numbers for the amount received are never below zero (no record
-- takes from it), so the sum is the same in any grouping and order: the
-- smaller of the true sum and the ceiling.
tokenOperator :: MergeOperator
tokenOperator =
  MergeFunctions
    { mergeName = "haskoin-store-token-1",
      fullMerge = tokenFullMerge,
      partialMerge = tokenPartialMerge
    }

-- | The merge operator of the column family of address histories
-- (@addr-tx@). A value is a row of the history of an address, its entries
-- newest first ('Haskoin.Store.Database.Types.encodeEntries'), so that a
-- page of the newest reads only the front of a row, and a merge record is
-- entries newer than all those of the row: the full merge puts the
-- records in front of the value, the newest first, and the partial merge
-- puts records one after another, the newest first. It reads nothing of
-- what it joins, and so refuses nothing.
--
-- The import of a block writes the entries that it adds to a row as one
-- merge record, and does not read the row. Every other change, such as a
-- revert, reads the row and writes it whole.
historyOperator :: MergeOperator
historyOperator =
  MergeFunctions
    { mergeName = "haskoin-store-history-1",
      fullMerge = historyFullMerge,
      partialMerge = historyPartialMerge
    }
