{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Read.Addresses
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Ported from haskoin-indexer (MIT, the same authors), module
-- @Haskoin.Indexer.Settled.Addresses@, to the types and the files of the
-- store: see @docs\/settled-api.md@.
--
-- What the settled blocks say of an address: its totals, its
-- transactions and its unspent outputs, from its records in the address
-- files and the transactions that the records name.
--
-- == The problem
--
-- The address file says how much an address holds, and which transaction
-- numbers pay it or spend from it. An answer of the wallet wants ids, and
-- for an unspent output its index in its transaction and its script: they
-- are in the transactions, in the node's files.
--
-- == The design
--
-- An address has a record in the base file, in the recent file, or in
-- both: the recent file holds what the blocks of the folds since the
-- first build changed, and the outputs of the base record that they
-- spent ("Haskoin.Store.Settled.Files.Address.Join"). The totals are the start
-- of each record, one read for each file
-- ("Haskoin.Store.Settled.Files.Address.Lookup"). A list reads the records,
-- the recent one first, then each transaction that they name, several
-- at once ("Haskoin.Store.Settled.Read.Txs"). Each unspent output is checked against
-- its transaction: the transaction has the output, the script of the
-- output has the key of the address, and the amount is the one of the
-- record. A record that fails is a defect of the address file.
--
-- Of each transaction, only what the answer needs is kept, as soon as it
-- is read: an address can have millions of transactions and of unspent
-- outputs, and their transactions, kept whole, would not fit in the
-- memory of a small machine.
--
-- The script of an unspent output is the one of the transaction, and not
-- the script that the address gives: a script can name an address with
-- pushes that are not the shortest, and haskoin-store answers with the
-- script as it is.
--
-- == Two scripts with one key
--
-- A record is named by 12 bytes of the SHA-256 of a script. Two scripts
-- with the same 12 bytes share one record: its totals and its lists are
-- those of both. Nobody can find a second script for the key of a given
-- one (2^96 attempts), but anyone can make two scripts of his own that
-- share a key (2^48 attempts, a birthday search). Each output read is
-- compared with the address asked by its address, not by its key: an
-- output that has the key and pays another address is left out, and the
-- reader says that the record is shared. "Haskoin.Store.Settled.Read"
-- then answers from the exact path.
--
-- The manifest lists the keys whose record two scripts share
-- ("Haskoin.Store.Settled.Files.Manifest", "The keys of the exact
-- path"). The record of any other key holds the outputs of one script.
-- Whose script that is, 'recordWitness' tells from one output of the
-- record: an address that no settled block pays can have the key of one
-- that some block pays, and must not get its history.
module Haskoin.Store.Settled.Read.Addresses
  ( Records (..),
    findRecords,
    hasRecord,
    settledTotals,
    settledHistory,
    recordNumbers,
    historyPiece,
    recordWitness,
    txRefs,
    checkedTxRefs,
    foreignOutput,
    KeyOf,
    settledUnspent,
    newestOutputs,
    wholeGroups,
    UnspentOutput (..),
    unspentTxs,
  )
where

import Haskoin.Store.Attempt qualified as Attempt
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString)
import Data.ByteString.Short qualified as BSS
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing)
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Files.Address.Join (Totals (..), joinTotals, newestOfBoth)
import Haskoin.Store.Settled.Files.Address.Lookup
  ( Found (..),
    Page (..),
    findAddress,
    historyNumbers,
    newest,
    spentOutputs,
    unspentOutputs
  )
import Haskoin.Store.Settled.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Store.NodeFiles (File)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Store.Settled.Read.Confirmed (Confirmed (..))
import Haskoin.Store.Settled.Read.Index
import Haskoin.Store.Settled.Read.History (Numbers (..), noMore)
import Haskoin.Store.Settled.Read.Txs (SettledTx (..), readTx)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Transaction.Common (Tx (..), TxHash, TxOut (..))
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Network.Data (Network)
import Haskoin.Util (eitherToMaybe)
import Text.Printf (printf)

-- | The records of an address in the two address files, each with one
-- read: 'Nothing' for a file that has none.
data Records = Records
  { base :: !(Maybe Found),
    recent :: !(Maybe Found)
  }

-- | The records of an address in the address files: none for an address
-- that no settled block pays.
findRecords :: Index -> AddressKey -> Lookup Records
findRecords index key = do
  base <- findIn Base index.addresses.base
  recent <- maybe (pure Nothing) (findIn Recent) index.addresses.recent
  pure Records {base, recent}
  where
    findIn kind sorted = orDefect AddressFile =<< Attempt.io (findAddress kind sorted.keys sorted.file key)

-- | Whether an address file has a record of the key.
hasRecord :: Records -> Bool
hasRecord records = case (records.base, records.recent) of
  (Nothing, Nothing) -> False
  _ -> True

-- | The totals of an address in the settled blocks: all zero for an
-- address that none pays.
settledTotals :: Records -> Either String Totals
settledTotals records = fromMaybe zero <$> joinTotals (startOf records.base) (startOf records.recent)
  where
    startOf = fmap (\found -> found.start)
    zero = Totals {txCount = 0, unspentCount = 0, balance = 0, received = 0}

-- | The numbers of the transactions of the history of an address that a
-- page wants, newest first: those of the recent record, then those of the
-- base record.
--
-- A page from the newest entry takes the count of the recent history
-- from the start of its record, and asks each record only for its part
-- of the page: so a page deep in a long history does not decode the
-- recent numbers that it skips. A page from a transaction does not know
-- how many recent numbers are at or below it, and asks the recent
-- record for the numbers that it skips too ('newestOfBoth').
settledHistory :: Index -> Records -> Page -> Lookup [Word32]
settledHistory index records page = case page.from of
  Nothing -> do
    let recentCount = maybe 0 (\found -> found.start.txCount) records.recent
        skip = max 0 page.skip
        limit = max 0 page.limit
        inRecent = min limit (max 0 (recentCount - skip))
    newer <- if inRecent > 0 then recent page {skip, limit = inRecent} else pure []
    older <-
      if limit > length newer
        then base page {skip = max 0 (skip - recentCount), limit = limit - length newer}
        else pure []
    pure (newer <> older)
  Just _ -> newestOfBoth recent base page
  where
    recent = pageIn index.addresses.recent records.recent
    base = pageIn (Just index.addresses.base) records.base
    pageIn file found wanted = case (,) <$> file <*> found of
      Nothing -> pure []
      Just (sorted, record) -> orDefect AddressFile =<< Attempt.io (historyNumbers sorted.file record wanted)

-- | How many numbers of a history 'recordNumbers' reads at a time: four
-- blocks of the history, about 20 kB of the file at most.
historyPiece :: Int
historyPiece = 4096

-- | The history of an address in the settled blocks, at or below a
-- transaction number when one is given, pieces of so many numbers at a
-- time ("Haskoin.Store.Settled.Read.History"): 'historyPiece', or fewer
-- in a test of where pieces end. Each piece is checked to fall below the
-- one before: the join of histories depends on it.
recordNumbers :: Int -> Index -> Records -> Maybe Word32 -> Numbers Lookup
recordNumbers size index records from = piece 0 Nothing
  where
    piece rank before = Numbers $ do
      when (size <= 0) $ defect AddressFile "a history is read in pieces of no number"
      numbers <- settledHistory index records Page {from, skip = rank, limit = size}
      unless (falling (maybe id (:) before numbers)) $
        defect AddressFile "the history of an address record does not fall"
      pure $ case numbers of
        [] -> Nothing
        _ | length numbers < size -> Just (numbers, noMore)
        _ -> Just (numbers, piece (rank + size) (lastOf numbers))
    falling numbers = and (zipWith (>) numbers (drop 1 numbers))
    lastOf = foldl (\_ number -> Just number) Nothing

-- | The script of an output that a record names: the newest unspent
-- output of the recent record or of the base record, or else an output
-- of the base that the recent record spends, or else the first output
-- with the key of the oldest transactions of the history. Every record
-- has one: a history starts with a transaction that pays the address.
-- With a key that the manifest does not list, the record holds the
-- outputs of one script, and this is it.
--
-- It costs a read of a transaction, and rarely more: on Bitcoin Cash a
-- transaction can spend an output of a later one of its block, so the
-- oldest numbers of a history that has no unspent output can be spends.
-- A record whose outputs do not have its key is a defect of the file.
recordWitness :: Confirmed -> KeyOf -> AddressKey -> Records -> Lookup ByteString
recordWitness confirmed keyOf key records = do
  recentUnspent <- newestOf index.addresses.recent records.recent
  baseUnspent <- newestOf (Just index.addresses.base) records.base
  recentSpent <- spentOf index.addresses.recent records.recent
  case recentUnspent <> baseUnspent <> recentSpent of
    output : _ -> scriptOf output
    [] -> case oldest of
      Just (file, found) -> fromHistory file found (found.start.txCount - historyPiece)
      Nothing -> defect AddressFile "a record has neither a base part nor a recent part"
  where
    index = confirmed.index
    -- The record that holds the oldest transactions of the history
    oldest = case (records.base, records.recent) of
      (Just found, _) -> Just (index.addresses.base.file, found)
      (Nothing, Just found) -> (\sorted -> (sorted.file, found)) <$> index.addresses.recent
      (Nothing, Nothing) -> Nothing
    newestOf file found = case (,) <$> file <*> found of
      Just (sorted, record)
        | record.start.unspentCount > 0 ->
            orDefect AddressFile =<< Attempt.io (unspentOutputs sorted.file record (newest 1))
      _ -> pure []
    spentOf file found = case (,) <$> file <*> found of
      Just (sorted, record)
        | record.start.spentCount > 0 ->
            take 1 <$> (orDefect AddressFile =<< Attempt.io (spentOutputs sorted.file record))
      _ -> pure []
    scriptOf output = do
      tx <- readTx confirmed AddressFile output.tx
      case drop (fromIntegral (output.position - tx.firstOutput)) tx.tx.outputs of
        txOut : _ | output.position >= tx.firstOutput && keyOf txOut.script == Just key -> pure txOut.script
        _ ->
          defect AddressFile $
            printf "output %d of transaction %d does not have the key of its record" output.position output.tx
    -- The oldest numbers of a record, a piece at a time from the oldest,
    -- until a transaction pays the key
    fromHistory file found rank = do
      when (rank + historyPiece <= 0) $
        defect AddressFile "no transaction of the history of a record pays its key"
      let from = max 0 rank
      numbers <- orDefect AddressFile =<< Attempt.io
            (historyNumbers file found Page {from = Nothing, skip = from, limit = rank + historyPiece - from})
      paying <- firstPaying (reverse numbers)
      maybe (fromHistory file found (rank - historyPiece)) pure paying
    firstPaying = \case
      [] -> pure Nothing
      number : later -> do
        tx <- readTx confirmed AddressFile number
        case [txOut.script | txOut <- tx.tx.outputs, keyOf txOut.script == Just key] of
          script : _ -> pure (Just script)
          [] -> firstPaying later

-- | Transactions by their numbers, each by its id and its place in the
-- chain, in the order of the numbers.
txRefs :: Confirmed -> [Word32] -> Lookup [TxRef]
txRefs confirmed = fmap (map fst) . checkedTxRefs confirmed (addressKey confirmed.index.network) Nothing

-- | Transactions by their numbers, as 'txRefs', each with whether it
-- shows that the record is shared ("Two scripts with one key", above): an output of the
-- transaction has the key of the address, and pays another address. With
-- no address, nothing is looked at, and no transaction shows it.
checkedTxRefs :: Confirmed -> KeyOf -> Maybe (AddressKey, Address) -> [Word32] -> Lookup [(TxRef, Bool)]
checkedTxRefs confirmed keyOf owner = inParallel confirmed.index refOf
  where
    refOf number = do
      tx <- readTx confirmed AddressFile number
      let shared = maybe False
            (\(key, address) -> any (foreignOutput confirmed.index.network keyOf key address) tx.tx.outputs) owner
      Attempt.io (evaluate
            (force (TxRef {block = BlockRef {height = tx.height, position = tx.position}, txid = tx.txid}, shared)))

-- | The address key of an output script, or 'Nothing' for a script with
-- no address: 'addressKey' of the network, which the build used. A test
-- gives another, to make two scripts share a key.
type KeyOf = ByteString -> Maybe AddressKey

-- | Whether an output has the key of an address and pays another address:
-- the two scripts share their first 12 bytes of SHA-256 ("Two scripts with one key", above).
foreignOutput :: Network -> KeyOf -> AddressKey -> Address -> TxOut -> Bool
foreignOutput network keyOf key address output =
  keyOf output.script == Just key
    && eitherToMaybe (scriptToAddressBS network output.script) /= Just address

-- | The newest unspent outputs of an address in the settled blocks, at or
-- below a transaction number when one is given: so many at least, or all
-- of them, and with them every other output of the transaction of the
-- last one. Those of the recent record come first, all of them, then
-- those of the base record that the recent record does not spend: see
-- 'newestOutputs'.
settledUnspent :: Index -> Records -> Maybe Word32 -> Int -> Lookup [Output]
settledUnspent index records from atLeast = do
  (newer, spent) <- case (,) <$> index.addresses.recent <*> records.recent of
    Nothing -> pure ([], [])
    Just (sorted, found) -> do
      newer <- newestIn sorted.file found from found.start.unspentCount
      spent <- orDefect AddressFile =<< Attempt.io (spentOutputs sorted.file found)
      pure (newer, spent)
  newestOutputs newer spent older atLeast
  where
    older = case records.base of
      Nothing -> \_ -> pure []
      Just found -> newestIn index.addresses.base.file found from

-- | The newest outputs of two lists of an address, the newer list first:
-- so many at least, or all of them, with every other output of the
-- transaction of the last one, as 'wholeGroups' cuts them.
--
-- The newer list is whole, and its blocks are above those of the older
-- list. The older list is asked for as many more outputs as the newer
-- list spends of it, so that what is left after the spent ones are taken
-- out is still enough.
newestOutputs ::
  (Monad m) =>
  -- | the outputs of the newer list, all of them, newest first
  [Output] ->
  -- | the outputs of the older list that the newer one spends
  [Output] ->
  -- | the newest outputs of the older list, so many at least, with
  -- every other output of the transaction of the last one
  (Int -> m [Output]) ->
  -- | how many outputs at least
  Int ->
  m [Output]
newestOutputs newer spent older atLeast = do
  rest <- older (atLeast `plus` length spent)
  let gone = Set.fromList [(output.tx, output.position) | output <- spent]
      both = newer <> filter (\output -> (output.tx, output.position) `Set.notMember` gone) rest
  -- Every transaction of both lists is whole: the cut keeps it so
  pure (fromMaybe both (wholeGroups atLeast True both))
  where
    -- A sum that stops at the largest number, for a list asked whole
    plus a b = if a > maxBound - b then maxBound else a + b

-- | The newest unspent outputs of one record of an address, at or below
-- a transaction number when one is given: so many at least, or all of
-- them, and with them every other output of the transaction of the last
-- one.
--
-- haskoin-store orders the outputs of one transaction by the bytes of
-- their index, which puts output 256 before output 1, and the address
-- file by their index. A page of the address file that ends inside a
-- transaction may then lack an output that haskoin-store would put in the
-- page: the whole transaction is taken, and the answer orders and cuts
-- the outputs as haskoin-store does. When the outputs read end inside a
-- transaction, twice as many are read again: a transaction rarely pays
-- one address hundreds of times.
newestIn :: File IO -> Found -> Maybe Word32 -> Int -> Lookup [Output]
newestIn file found from atLeast = case from of
  -- From a transaction, the whole list is read in all cases
  Just _ -> wanted True =<< outputs Page {from, skip = 0, limit = count}
  -- One more than asked, which shows whether the last one ends its
  -- transaction
  Nothing -> grow (if atLeast >= count then count else atLeast + 1)
  where
    count = found.start.unspentCount
    outputs page = orDefect AddressFile =<< Attempt.io (unspentOutputs file found page)
    wanted whole got = maybe (grow (min count (2 * length got))) pure (wholeGroups atLeast whole got)
    grow size = wanted (size >= count) =<< outputs (newest size)

-- | The first outputs of a list, so many of them, with every other output
-- of the transaction of the last one: see 'settledUnspent'. 'Nothing'
-- when the outputs given end before that transaction does, and are not
-- the whole list.
wholeGroups ::
  -- | how many outputs at least
  Int ->
  -- | whether the outputs given are the whole list
  Bool ->
  [Output] ->
  Maybe [Output]
wholeGroups atLeast whole outputs
  | atLeast <= 0 = Just []
  | otherwise = case drop (atLeast - 1) outputs of
      [] | whole -> Just outputs
      [] -> Nothing
      boundary : after ->
        let (same, others) = span (\output -> output.tx == boundary.tx) after
         in if null others && not whole then Nothing else Just (take atLeast outputs <> same)

-- | An unspent output of an address, with what an answer needs of its
-- transaction.
data UnspentOutput = UnspentOutput
  { txid :: !TxHash,
    -- | the height of the block of its transaction
    height :: !BlockHeight,
    -- | the place of its transaction in its block
    position :: !Word32,
    -- | the index of the output in its transaction
    index :: !Word32,
    -- | its amount, in satoshis
    value :: !Word64,
    -- | its script, in memory that the collector moves. A slice of the
    -- transaction would keep the transaction, and a copy that is pinned
    -- keeps the block of memory that it shares with the transactions
    -- read meanwhile. For the 1.5 million unspent outputs of the largest
    -- record of mainnet, the most live data was 4.0 GB that way, and 1.1
    -- GB this way, the open index included.
    script :: !ShortByteString
  }

-- | The transactions of unspent outputs of an address, each read once,
-- several at once, and each output checked against its transaction: see
-- the head of the module. The outputs keep their order.
--
-- An output whose script has the key of the address and pays another
-- address is not a defect: the record is shared by two scripts
-- ("Two scripts with one key", above). It is left out, and the answer says that the record is
-- shared, so that the caller can answer from the exact path.
unspentTxs :: Confirmed -> KeyOf -> AddressKey -> Address -> [Output] -> Lookup ([(Word32, UnspentOutput)], Bool)
unspentTxs confirmed keyOf key address outputs = do
  let byTx = IntMap.fromListWith (flip (<>)) [(fromIntegral output.tx, [output]) | output <- outputs]
  checked <- Map.fromList . concat <$> inParallel confirmed.index checkTx (IntMap.toList byTx)
  found <- forM outputs $ \output ->
    -- Never Nothing: every output was checked
    maybe (defect AddressFile (printf "output %d of transaction %d was not read" output.position output.tx)) pure
          (Map.lookup (output.tx, output.position) checked)
  pure ([(output.tx, unspent) | (output, Just unspent) <- zip outputs found], any isNothing found)
  where
    network = confirmed.index.network
    checkTx (number, wanted) = do
      found <- readTx confirmed AddressFile (fromIntegral number)
      forM wanted $ \output -> do
        let at = output.position - found.firstOutput
        txOut <- case drop (fromIntegral at) found.tx.outputs of
          txOut : _ | output.position >= found.firstOutput -> pure txOut
          _ -> defect AddressFile
                (printf "it gives output %d of the block to transaction %d, which does not have it" output.position
                      output.tx)
        unless (keyOf txOut.script == Just key && txOut.value == output.amount) $
          defect AddressFile
                (printf "output %d of transaction %d does not pay the address the amount that the record gives" at
                      output.tx)
        if eitherToMaybe (scriptToAddressBS network txOut.script) /= Just address
          then pure ((output.tx, output.position), Nothing)
          else do
            -- Every field evaluated: the bytes of the transaction are not kept
            let !script = BSS.toShort txOut.script
            unspent <- Attempt.io
                  (evaluate UnspentOutput
                        {txid = found.txid, height = found.height, position = found.position, index = at, value =
                              txOut.value, script})
            pure ((output.tx, output.position), Just unspent)
