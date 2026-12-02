{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Read.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Ported from haskoin-indexer (MIT, the same authors), module
-- @Haskoin.Indexer.Settled.Blocks@, to the types and the files of the
-- store: see @docs\/settled-api.md@.
--
-- The blocks of the confirmed chain as haskoin-store describes them,
-- each a t'BlockData', and the transactions of a block: the settled
-- blocks, and the blocks of the tip layer when the t'Confirmed' joins it.
-- A block of the tip layer is read as a settled one is, with its entry
-- and its places from memory.
--
-- == The problem
--
-- The table of blocks, in memory, holds almost all that a t'BlockData'
-- has: the header, the size, the weight, the work, the fees, the sum of
-- the outputs. Two fields are missing. haskoin-store lists the id of the
-- coinbase even in a block without its transactions, and its sum of the
-- outputs leaves out the outputs of the coinbase, which the table counts.
-- Both are in the coinbase, which is in the block file of the node.
--
-- == The design
--
-- A block without its transactions ('CoinbaseOnly') costs two reads: the
-- records of the coinbase and of the transaction after it in the file of
-- transactions, then the block file from the first byte of the block to
-- the end of the coinbase. The header is in that read, and is compared
-- with the header of the table: the node's file still holds the block at
-- its place (@architecture.md@, edge case 13).
--
-- A block with its transactions ('EveryTx') and the transactions of a
-- block read the whole block, which the kernel of the scan cuts into
-- transactions with their ids. The merkle root of the ids is compared
-- with the header: every id, and every byte that an id covers, is then
-- the one of the main chain.
--
-- The transactions of a block add the undo data of the block, with one
-- read, and the spenders of all its outputs, with one read, then two
-- reads for each transaction that spends an output and is not in the
-- block. These three reads run at once.
module Haskoin.Store.Settled.Read.Blocks
  ( TxList (..),
    blockData,
    settledBlockData,
    blockTxs,
    blockRawTxs,
    wholeBlock,
  )
where

import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IntMap.Strict qualified as IntMap
import Data.List (mapAccumL)
import Data.Serialize (encode)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeader (..), BlockHeight)
import Haskoin.Block.Headers (computeSubsidy)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..))
import Haskoin.Store.Settled.Kernel.Scan (ScanError (..), scanBlock)
import Haskoin.Validation.NodeFiles (Place (..))
import Haskoin.Validation.NodeFiles.BlockTable (headerSize)
import Haskoin.Store.Settled.Scan.Record (BlockScan (..), TxRecord (..))
import Haskoin.Store.Settled.Read.Confirmed (Confirmed (..))
import Haskoin.Store.Settled.Read.Index
import Haskoin.Store.Settled.Read.Txs
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Data (BlockData (..), TxData)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxOut (..))
import Text.Printf (printf)

-- | Which ids of transactions a block lists.
data TxList
  = -- | The id of its coinbase only, as haskoin-store answers a question
    -- with @notx@.
    CoinbaseOnly
  | -- | the ids of all its transactions
    EveryTx
  deriving (Eq, Show)

-- | The settled block at a height, or 'Nothing' when the index settles
-- no block there. See the head of the module for its reads.
blockData :: Confirmed -> TxList -> BlockHeight -> Lookup (Maybe BlockData)
blockData confirmed list height = case confirmed.entryAt height of
  Nothing -> pure Nothing
  Just entry -> do
    (coinbase, ids) <- case list of
      CoinbaseOnly -> (\found -> (found.tx, [found.txid])) <$> readCoinbase confirmed entry
      EveryTx -> do
        (bytes, records) <- scannedBlock confirmed.index entry
        coinbase <- case records of
          record : _ -> orNodeDefect entry.block (decodeCounted record.outputCount (slice record bytes))
          -- Never: the scan gives the count of the table, 1 at least
          [] -> nodeDefect entry.block "the block has no transaction"
        pure (coinbase, map (\record -> record.txid) records)
    Just <$> orDefect TableOfBlocks (settledBlockData confirmed.index.network height entry coinbase ids)

-- | A block as haskoin-store describes it, from its entry of the table
-- of blocks, its coinbase and the ids that it lists. Refused: a coinbase
-- whose outputs are more than all the outputs of the block.
--
-- As in haskoin-store: the block is in the main chain, its weight is 0
-- on a network without SegWit, and the sum of its outputs leaves out
-- those of the coinbase.
settledBlockData :: Network -> BlockHeight -> BlockEntry -> Tx -> [TxHash] -> Either String BlockData
settledBlockData network height entry coinbase txs = do
  let minted = sum [output.value | output <- coinbase.outputs]
  when (minted > entry.outputValue) $
    Left (printf "the outputs of the block at height %d sum to %d, less than the %d of its coinbase" height
          entry.outputValue minted)
  pure
    BlockData
      { height,
        main = True,
        work = entry.work,
        header = entry.header,
        size = fromIntegral entry.block.size,
        weight = if network.segWit then entry.weight else 0,
        txs,
        outputs = entry.outputValue - minted,
        fee = entry.fees,
        subsidy = computeSubsidy network height
      }

-- | The coinbase of a block, with the header of the block checked: the
-- block file is read from the first byte of the block to the end of the
-- coinbase.
readCoinbase :: Confirmed -> BlockEntry -> Lookup SettledTx
readCoinbase confirmed entry = do
  located <- locateTx confirmed TableOfBlocks entry.firstTx
  let before = located.place.offset - entry.block.offset
      fromStart = Place {file = entry.block.file, offset = entry.block.offset, size = before + located.place.size}
  bytes <- nodeBlock confirmed.index fromStart
  checkHeader fromStart entry bytes
  settledTx located (BS.drop before bytes)

-- | Checks that bytes read from the first byte of a block start with the
-- header that the table of blocks has for it.
checkHeader :: Place -> BlockEntry -> ByteString -> Lookup ()
checkHeader place entry bytes =
  unless (BS.take headerSize bytes == encode entry.header) $
    nodeDefect place "the block at this place is not the block that the table of blocks names"

-- | A whole block, read and cut into transactions by the kernel of the
-- scan, with its merkle root checked against its header: the bytes, and
-- the record of each transaction.
scannedBlock :: Index -> BlockEntry -> Lookup (ByteString, [TxRecord])
scannedBlock index entry = do
  bytes <- nodeBlock index entry.block
  checkHeader entry.block entry bytes
  scan <- either (nodeDefect entry.block . refused) pure (scanBlock (fromIntegral entry.txCount) bytes)
  unless (scan.merkleRoot == entry.header.merkle) $
    nodeDefect entry.block "the merkle root of the transactions of the block is not the one of its header"
  unless (scan.outputCount == fromIntegral entry.outputCount) $
    defect TableOfBlocks (printf "it gives %d outputs to the block, which has %d" entry.outputCount scan.outputCount)
  pure (bytes, VS.toList scan.txs)
  where
    refused failure = printf "the scan refuses the block: %s at byte %d" (show failure.refusal) failure.offset

-- | The bytes of a transaction of a block.
slice :: TxRecord -> ByteString -> ByteString
slice record = BS.take record.size . BS.drop record.offset

-- | The transactions of a settled block, read whole: see @scannedBlock@.
-- Their ids are those of the scan, which the merkle root proves.
wholeBlock :: Index -> BlockHeight -> BlockEntry -> Lookup [SettledTx]
wholeBlock index height entry = do
  (bytes, records) <- scannedBlock index entry
  let firstOutputs = snd (mapAccumL (\first record -> (first + fromIntegral record.outputCount, first)) 0 records)
  sequence
    [ do
        tx <- orNodeDefect entry.block (decodeCounted record.outputCount raw)
        pure SettledTx
              {number = entry.firstTx + position, height, block = entry, position, firstOutput, raw, tx, txid =
                    record.txid}
    | (position, firstOutput, record) <- zip3 [0 ..] firstOutputs records,
      let raw = slice record bytes
    ]

-- | The transactions of a settled block as the bytes of the network, in
-- their order in it: one read of the whole block, cut where the kernel of
-- the scan says that each transaction starts and ends (@scannedBlock@).
-- Nothing of them is decoded. Each is a slice of the bytes of the block,
-- which they keep in memory until the last of them is let go.
blockRawTxs :: Index -> BlockEntry -> Lookup [ByteString]
blockRawTxs index entry = do
  (bytes, records) <- scannedBlock index entry
  pure [slice record bytes | record <- records]

-- | The transactions of a settled block, in their order in it, each with
-- its id, the output that each input spends and the input that spends
-- each output.
-- 'Nothing' when the index settles no block at the height.
blockTxs :: Confirmed -> BlockHeight -> Lookup (Maybe [(TxHash, TxData)])
blockTxs confirmed height = case confirmed.entryAt height of
  Nothing -> pure Nothing
  Just entry -> do
    (txs, (undo, numbers)) <-
      together (wholeBlock confirmed.index height entry) . together (blockUndo confirmed.index entry) $
        confirmed.spenders entry.firstOutput (fromIntegral entry.outputCount)
    prevs <- sequence (zipWith restore txs (Nothing : map Just undo))
    let byNumber = IntMap.fromList [(fromIntegral found.number, found) | found <- txs]
        -- An array, as each transaction takes its outputs at its own place:
        -- with the list, the walk to each place made a block of 12,000
        -- outputs cost 40 ms
        spenderOf = V.fromList numbers
        spent =
          [ ((found.position, at), (OutPoint found.txid at, spender))
          | found <- txs,
            (at, Just spender) <- zip [0 ..]
                  (V.toList (V.take (length found.tx.outputs) (V.drop (fromIntegral found.firstOutput) spenderOf)))
          ]
    spenders <- spendersFrom confirmed (\number -> IntMap.lookup (fromIntegral number) byNumber) (map snd spent)
    let spendersOfTx = IntMap.fromListWith IntMap.union
          [(fromIntegral position, IntMap.singleton (fromIntegral at) spender) | ((position, at), spender) <- zip
                (map fst spent) spenders]
    pure (Just [(found.txid, settledTxData found prevsOfTx
          (IntMap.findWithDefault IntMap.empty (fromIntegral found.position) spendersOfTx)) | (found, prevsOfTx) <-
                zip txs prevs])
  where
    restore found stored
      | found.position == (0 :: Word32) = pure IntMap.empty
      | otherwise = restorePrevs found stored
