{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Read.Txs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Ported from haskoin-indexer (MIT, the same authors), module
-- @Haskoin.Indexer.Settled.Txs@, to the types and the files of the
-- store: see @docs\/settled-api.md@.
--
-- The transactions of the confirmed chain, read from the node's files by
-- their number or by their id, with what an answer adds to them: the
-- output that each input spends, and the input that spends each output.
-- The facts of the chain come from a t'Confirmed': the settled files
-- alone, or with the tip layer joined, whose transactions are read in
-- the node's files as the settled ones are.
--
-- == The problem
--
-- Inside the index a transaction is a number, and the wallet asks for it
-- by its id, or for the transactions of an address, which the address
-- file gives as numbers. The transaction itself is in a block file of the
-- node, and nowhere else. What haskoin-store keeps with a transaction,
-- a t'TxData', is spread over three places: the outputs that its inputs
-- spend are in the undo data of its block, and the inputs that spend its
-- outputs are in the file of spenders, as numbers of other transactions.
--
-- == The design
--
-- 'readTx' turns a number into a transaction with two reads of the disk:
-- the table of blocks, in memory, gives its block; one read of 16 bytes of
-- the file of transactions gives where it starts and where the next one
-- starts; one read of the block file gives its bytes. 'findTx' first
-- reads the candidates of an id in the file of ids, and keeps the one
-- whose id is the one asked: the file holds 8 bytes of each id only
-- (@architecture.md@, edge case 7).
--
-- 'fullTx' adds the two other places, read at once: the undo data of
-- the block, whole, with one read, of which only the entry of the
-- transaction is decoded, and the spenders of the outputs, with one read,
-- then the transaction of each spender, which says which of its inputs
-- spends the output. 'fullTxs' does the same for several transactions
-- at once, and reads and decodes the undo data of each block once for
-- all the transactions of that block that it has ('prevsMany'). Every
-- lookup that reads a transaction checks
-- what it read against the index:
--
-- * the bytes from one record to the next are one whole transaction;
-- * it has as many outputs as the file of transactions gives it;
-- * read by an id, its id is the id asked, and the 8 bytes of its id
--   are those that the file of ids gives it;
-- * the undo data has the checksum of its block, and one spent output for
--   each input;
-- * the transaction that the file of spenders names spends the output.
--
-- A lookup by a number cannot check that the bytes are the transaction of
-- that number: only the hash of the block covers its transactions, and
-- that costs a read of the whole block. A node that the user reindexed
-- writes its blocks at other places, and the bytes would be another
-- transaction, or none. 'Haskoin.Store.Settled.Read.Index.withIndex'
-- checks the place of the last settled block, which finds most of these
-- nodes, and the checks above find the rest of them, but for a
-- transaction that would have the same count of outputs at the same
-- place.
--
-- The answer is a t'TxData' and not a t'Haskoin.Store.Data.Transaction':
-- the mempool layer of build-order step 5 can spend the outputs of a
-- confirmed transaction, and its spenders are to join those of the
-- confirmed chain before the transaction is built.
module Haskoin.Store.Settled.Read.Txs
  ( -- * A transaction
    SettledTx (..),
    readTx,
    findTx,
    decodeSettledTx,
    decodeCounted,
    txidOf,

    -- * Where a transaction is
    Located (..),
    locateTx,
    settledTx,

    -- * What an answer adds to it
    fullTx,
    fullTxs,
    settledTxData,
    blockUndo,
    prevsOf,
    prevsMany,
    restorePrevs,
    spendersOf,
    spendersFrom,
  )
where

import Haskoin.Store.Attempt qualified as Attempt
import Control.Monad (forM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Vector qualified as V
import Data.Bifunctor (first)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Serialize (decode, encode)
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeader (..), BlockHeight)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..))
import Haskoin.Store.Settled.Files.Txids (idPrefix)
import Haskoin.Store.Settled.Kernel.Sha256 (doubleSha256)
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Validation.NodeFiles (Place (..), checkUndo, decodeUndo)
import Haskoin.Store.Settled.Scan.BuildRecord (TxPlace (..))
import Haskoin.Store.Settled.Read.Confirmed (Confirmed (..))
import Haskoin.Store.Settled.Read.Index
import Haskoin.Store.Data (BlockRef (..), Prev (..), Spender (..), TxData (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxIn (..), TxOut (..), decodeTx, txHashToHex)
import Text.Printf (printf)

-- | A transaction of a settled block, as it was read.
data SettledTx = SettledTx
  { -- | its number: its rank in the main chain
    number :: !Word32,
    -- | the height of its block
    height :: !BlockHeight,
    -- | its block, as the table of blocks has it
    block :: !BlockEntry,
    -- | its index in its block
    position :: !Word32,
    -- | the position of its first output among the outputs of its block
    firstOutput :: !Word32,
    -- | its bytes, as they are in its block
    raw :: !ByteString,
    tx :: !Tx,
    txid :: !TxHash
  }

-- | The transaction of a number, with a read of the file of transactions
-- and one of a block file.
--
-- The number comes from a file of the index, which the failure names
-- when the number is past the settled transactions.
readTx :: Confirmed -> IndexFile -> Word32 -> Lookup SettledTx
readTx confirmed source number = do
  located <- locateTx confirmed source number
  settledTx located =<< nodeBlock confirmed.index located.place

-- | Where a transaction is in the node's files, as the index gives it.
data Located = Located
  { number :: !Word32,
    height :: !BlockHeight,
    block :: !BlockEntry,
    position :: !Word32,
    firstOutput :: !Word32,
    -- | its place in a block file
    place :: !Place,
    -- | its count of outputs
    outputs :: !Int
  }

-- | Where a transaction is, with one read of the file of transactions:
-- its record, and the record of the next transaction of its block, which
-- says where it ends. See 'readTx'.
locateTx :: Confirmed -> IndexFile -> Word32 -> Lookup Located
locateTx confirmed source number = do
  height <- maybe (defect source (printf "it names transaction %d, and the chain has %d" number confirmed.txCount))
        pure (confirmed.heightOfTx number)
  entry <- maybe (defect TableOfBlocks (printf "it has no block at height %d" height)) pure (confirmed.entryAt height)
  let position = number - entry.firstTx
      isLast = position + 1 == entry.txCount
  places <- confirmed.txPlaces number (if isLast then 1 else 2)
  (start, end, outputsEnd) <- case places of
    [start] | isLast -> pure (start, fromIntegral entry.block.size, entry.outputCount)
    [start, next] -> pure (start, next.offset, next.firstOutput)
    _ -> defect TxsFile (printf "it has no record for transaction %d" number)
  when (start.offset >= end || fromIntegral end > entry.block.size || start.firstOutput >= outputsEnd) $
    defect TxsFile (printf "the records of transaction %d do not give a place in its block" number)
  pure
    Located
      { number,
        height,
        block = entry,
        position,
        firstOutput = start.firstOutput,
        place = Place
              {file = entry.block.file, offset = entry.block.offset + fromIntegral start.offset, size = fromIntegral
                    (end - start.offset)},
        outputs = fromIntegral (outputsEnd - start.firstOutput)
      }

-- | The transaction at a place, from the bytes there.
settledTx :: Located -> ByteString -> Lookup SettledTx
settledTx located raw = do
  (tx, txid) <- orNodeDefect located.place (decodeSettledTx located.outputs raw)
  pure SettledTx
        {number = located.number, height = located.height, block = located.block, position = located.position,
              firstOutput = located.firstOutput, raw, tx, txid}

-- | A transaction and its id, from its bytes in a block and the count of
-- outputs that the index gives it: see 'decodeCounted' and 'txidOf'.
decodeSettledTx :: Int -> ByteString -> Either String (Tx, TxHash)
decodeSettledTx outputs raw = do
  tx <- decodeCounted outputs raw
  txid <- txidOf raw tx
  pure (tx, txid)

-- | A transaction from its bytes in a block and the count of outputs
-- that the index gives it. Refused: bytes that are not one whole
-- transaction, and another count of outputs.
decodeCounted :: Int -> ByteString -> Either String Tx
decodeCounted outputs raw = do
  tx <- decodeTx raw
  unless (length tx.outputs == outputs) $
    Left (printf "the transaction has %d outputs, and the index gives it %d" (length tx.outputs) outputs)
  pure tx

-- | The id of a transaction from its bytes: the hash of the bytes without
-- the witness. The bytes of a transaction with no witness are hashed as
-- they are, and the others are written again without it. The hash is the
-- kernel of SHA-256 in C: haskoin-core hashes without the instructions of
-- the processor.
txidOf :: ByteString -> Tx -> Either String TxHash
txidOf raw tx = decode (doubleSha256 (if hasMarker then encode withoutWitness else raw))
  where
    -- The marker of BIP 144, a zero where the count of inputs would be
    hasMarker = BS.length raw > 4 && BS.index raw 4 == 0
    withoutWitness = Tx
          {version = tx.version, inputs = tx.inputs, outputs = tx.outputs, witness = [], locktime = tx.locktime}

-- | The settled transaction of an id, or 'Nothing' when the settled
-- blocks have none.
--
-- The file of ids gives the numbers of the transactions whose ids start
-- with the same 8 bytes, newest first, and each is read until one has the
-- whole id. The newest first: for the two pairs of coinbases of mainnet
-- that have the same id (@architecture.md@, edge case 6), the answer is
-- the later one, as in haskoin-store.
findTx :: Confirmed -> TxHash -> Lookup (Maybe SettledTx)
findTx confirmed txid = firstOf =<< confirmed.txids (idPrefix txid)
  where
    firstOf [] = pure Nothing
    firstOf (number : others) = readTx confirmed TxidsFile number >>= checked number others
    checked number others found
      | found.txid == txid = pure (Just found)
      -- Another id that starts with the same 8 bytes: edge case 7
      | idPrefix found.txid == idPrefix txid = firstOf others
      | otherwise = defect TxidsFile
            (printf
              "it gives transaction %d for the id %s, and the id of that transaction \
              \does not start with the same 8 bytes"
              number (show (txHashToHex txid)))

-- | A transaction with the output that each of its inputs spends and the
-- input that spends each of its outputs: two reads at once, then two for
-- each transaction that spends an output.
fullTx :: Confirmed -> SettledTx -> Lookup TxData
fullTx confirmed found = do
  (prevs, spenders) <- together (prevsOf confirmed.index found) (spendersOf confirmed found)
  pure (settledTxData found prevs spenders)

-- | 'fullTx' for several transactions, in their order, read several at
-- once. The undo data of a block is read and decoded once for all the
-- transactions of that block ('prevsMany'): with 'fullTx' for each, a
-- request for the 6,000 transactions of a block read and decoded the
-- undo data of the whole block 6,000 times, a cost that grew with the
-- square of the count. The answers are those of 'fullTx', which stays
-- for one transaction: it decodes the same undo data once too, and has
-- nothing to group.
fullTxs :: Confirmed -> [SettledTx] -> Lookup [TxData]
fullTxs confirmed found = do
  (prevs, spenders) <-
    together (prevsMany confirmed.index found) (inParallel confirmed.index (spendersOf confirmed) found)
  pure (zipWith3 settledTxData found prevs spenders)

-- | What haskoin-store keeps of a transaction of a block: at its place in
-- the main chain, never deleted nor replaceable, with the time of its
-- block.
settledTxData :: SettledTx -> IntMap Prev -> IntMap Spender -> TxData
settledTxData found prevs spenders =
  TxData
    { block = BlockRef {height = found.height, position = found.position},
      tx = found.tx,
      prevs,
      deleted = False,
      rbf = False,
      timestamp = fromIntegral found.block.header.timestamp,
      spenders
    }

-- | The outputs that the transactions of a block spend, as the undo data
-- of the block stores them: one list for each transaction but the
-- coinbase. One read of the whole undo data, whose checksum must be the
-- one of the block. None for the first block of the chain.
--
-- The undo data is decoded by 'decodeUndo' of haskoin-core, where
-- haskoin-indexer has a decoder of its own: the store reads its undo
-- files with haskoin-core everywhere else, and one decoder means one
-- reading of the format. It decodes every entry of the block, where the
-- decoder of haskoin-indexer decodes only the entry asked.
blockUndo :: Index -> BlockEntry -> Lookup [[Utxo]]
blockUndo index entry = case entry.undo of
  Nothing -> pure []
  Just place -> do
    stored <- undoOf index place entry
    unless (length stored + 1 == fromIntegral entry.txCount) $
      nodeDefect place
            (printf "the undo data has %d transactions, and the block has %d with its coinbase" (length stored)
                  entry.txCount)
    pure stored

-- | The undo data of a block, checked against the hash of its parent and
-- decoded.
undoOf :: Index -> Place -> BlockEntry -> Lookup [[Utxo]]
undoOf index place entry = do
  record <- nodeUndo index place
  orNodeDefect place (first show . decodeUndo index.network =<< checkUndo entry.header.prev record)

-- | The output that each input of a transaction spends, by the index of
-- the input, from the undo data of its block: one read of the undo data,
-- whose checksum must be the one of the block. None for a coinbase.
prevsOf :: Index -> SettledTx -> Lookup (IntMap Prev)
prevsOf index found
  | found.position == 0 = pure IntMap.empty
  | otherwise = case found.block.undo of
      Nothing -> noUndo found
      Just place -> do
        stored <- undoOf index place found.block
        restorePrevs found (listToMaybe (drop (fromIntegral found.position - 1) stored))

-- | 'prevsOf' for several transactions, in their order: the undo data of
-- each block is read and decoded once, for all the transactions of the
-- block in the list, and the blocks are read several at once.
--
-- The transactions are grouped by the height of their block, and each
-- group is finished before its undo data is let go: what a group keeps is
-- the outputs of its own transactions, evaluated. So no more undo data is
-- held at once than 'prevsOf' held, one block for each read at once,
-- however many blocks the list names. The entries of a block are put in
-- an array, as each transaction takes its own: with the list, the walk to
-- each entry costs the square of the count again, if a smaller one.
prevsMany :: Index -> [SettledTx] -> Lookup [IntMap Prev]
prevsMany index found = do
  let numbered = zip [0 :: Int ..] found
      -- each group in any order, as each item has its place: prepended,
      -- as appended would copy the group for each item
      byBlock = IntMap.elems (IntMap.fromListWith (<>)
            [(fromIntegral tx.height, [(at, tx)]) | (at, tx) <- numbered, tx.position /= 0])
  restored <- IntMap.unions <$> inParallel index ofBlock byBlock
  pure [IntMap.findWithDefault IntMap.empty at restored | (at, _) <- numbered]
  where
    ofBlock group = case group of
      [] -> pure IntMap.empty
      (_, sample) : _ -> case sample.block.undo of
        Nothing -> noUndo sample
        Just place -> do
          stored <- V.fromList <$> undoOf index place sample.block
          prevs <- forM group $ \(at, tx) -> (,) at <$> restorePrevs tx (stored V.!? (fromIntegral tx.position - 1))
          Attempt.io (evaluate (force (IntMap.fromList prevs)))

-- | The failure of a transaction that spends, in a block that the table
-- of blocks gives no undo data.
noUndo :: SettledTx -> Lookup a
noUndo found = defect TableOfBlocks
      (printf "it gives no undo data to the block at height %d, which has transactions that spend" found.height)

-- | The output that each input of a transaction that is not a coinbase
-- spends, from its entry of the undo data of its block: one output for
-- each input.
restorePrevs :: SettledTx -> Maybe [Utxo] -> Lookup (IntMap Prev)
restorePrevs found = \case
  Just stored
    | length stored == length found.tx.inputs ->
        pure (IntMap.fromList
              (zip [0 ..] [Prev {script = coin.output.script, value = coin.output.value} | coin <- stored]))
  _ -> nodeDefect undoPlace
        (printf "the undo data of transaction %d of the block does not have one output for each of its %d inputs"
              found.position (length found.tx.inputs))
  where
    undoPlace = fromMaybe found.block.block found.block.undo

-- | The input that spends each output of a transaction, by the index of
-- the output: one read of the file of spenders, then the transaction of
-- each spender. An output that no settled transaction spends has none.
spendersOf :: Confirmed -> SettledTx -> Lookup (IntMap Spender)
spendersOf confirmed found = do
  let outputs = length found.tx.outputs
  numbers <- confirmed.spenders (found.block.firstOutput + fromIntegral found.firstOutput) outputs
  let spent = [(at, spender) | (at, Just spender) <- zip [0 ..] numbers]
  IntMap.fromList . zip (map fst spent) <$> spendersFrom confirmed (const Nothing)
        [(OutPoint found.txid (fromIntegral at), spender) | (at, spender) <- spent]

-- | The input that spends each output, in the order of the outputs,
-- from the number of the transaction that spends it, which the file of
-- spenders gives. Each transaction is read once, several at once, but
-- those that the caller has already: the transactions of the block that
-- it reads whole.
--
-- Of each spender, only its id and the index of each input that spends
-- an output asked are kept, as soon as it is read: a payout of 4,000
-- outputs has 2,500 spenders, some of 100 kB, which held 1 GB when they
-- were kept whole to the end. The inputs of a spender are walked once,
-- for all the outputs that it spends: a walk for each output would cost
-- the product of the two counts.
spendersFrom :: Confirmed -> (Word32 -> Maybe SettledTx) -> [(OutPoint, Word32)] -> Lookup [Spender]
spendersFrom confirmed known spent = do
  let wanted = IntMap.fromListWith Set.union
        [(fromIntegral number, Set.singleton outpoint) | (outpoint, number) <- spent]
  found <- IntMap.fromList . zip (IntMap.keys wanted) <$> inParallel confirmed.index spenderOf (IntMap.toList wanted)
  forM spent $ \(outpoint, number) -> case IntMap.lookup (fromIntegral number) found of
    Nothing -> defect SpendersFile (printf "transaction %d was not read" number)
    Just (txid, inputs) -> case Map.lookup outpoint inputs of
      Just input -> pure Spender {txid, index = input}
      Nothing -> defect SpendersFile
            (printf "it names transaction %d as the spender of output %d of %s, which none of its inputs spends"
                  number outpoint.index (show (txHashToHex outpoint.hash)))
  where
    spenderOf (number, outpoints) = do
      spender <- maybe (readTx confirmed SpendersFile (fromIntegral number)) pure (known (fromIntegral number))
      Attempt.io (evaluate
            (force (spender.txid, Map.fromList
                  [(input.outpoint, at) | (at, input) <- zip [0 ..] spender.tx.inputs, input.outpoint `Set.member`
                        outpoints])))
