{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Scan.Reference
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The two scans of a block, written the slow and plain way: the
-- definition of the right answer for the scanner kernel in C.
--
-- == The problem
--
-- The scanner kernel ("Haskoin.Store.Settled.Kernel.Scan") walks the bytes of a
-- block without building a value, and hashes ranges of the block to get
-- the ids. It is fast, and a mistake in it would be silent. This module
-- does the same work with the decoder of haskoin-core: it builds every
-- transaction, asks haskoin-core for its id, and writes it again to count
-- its bytes without the witness. A test gives both the same blocks and
-- demands the same answer.
--
-- == What is a block here
--
-- Bytes are a block when haskoin-core decodes them as a header, a count
-- and that many transactions, with nothing left, and when also:
--
-- * the count is the one that the caller expects, and is not 0;
-- * every transaction has an input and an output, which
--   @CheckTransaction@ of Bitcoin Core demands;
-- * the merkle tree has no two equal nodes side by side, which
--   @CheckBlock@ of Bitcoin Core demands (CVE-2012-2459);
-- * the amounts of the outputs sum in 64 bits.
--
-- The node writes no block to its files that fails one of these, so they
-- cost nothing, and they make the answer of a scan a fact about a block,
-- not about bytes that only look like one. No other rule of Bitcoin is
-- checked.
--
-- == The scan with records
--
-- 'scanRecords' is the reference of
-- "Haskoin.Store.Settled.Kernel.ScanRecords": the records of step 2 of the
-- first build, from a block and its undo record. It decodes the undo
-- data with "Haskoin.Store.NodeFiles", asks haskoin-core whether a
-- script has an address ("Haskoin.Store.Settled.Scan.AddressKey"), and sums the
-- amounts in whole numbers of any size. Besides what makes bytes a
-- block, it demands what the kernel demands of the undo record:
--
-- * its checksum is right for the block before;
-- * it has one entry for each transaction but the first, and each entry
--   one output for each input;
-- * each spent output has a height above 0, which undo data of before
--   Bitcoin Core 0.15 has not, and not above the height of the block;
-- * no transaction but the first pays more than it spends, and the
--   amounts that a transaction spends, and the fees of the block, each
--   sum in 64 bits;
-- * the ids have the merkle root that is given, and each transaction has
--   a number below the largest of 32 bits.
--
-- It reads the scripts of the undo data in their stored form, as the
-- kernel does: a public key of the undo data is not checked to be a
-- point of the curve, since a script that pays to a public key has no
-- address.
--
-- == When to use it
--
-- In tests, and nowhere else: it is tens of times slower than the kernel
-- and builds every value of the block. It is in the library, and not in
-- the tests, because it is the specification of the kernel.
module Haskoin.Store.Settled.Scan.Reference
  ( scanBlock,
    scanRecords,
  )
where

import Control.Monad (unless, when, (>=>))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bifunctor qualified as Bifunctor
import Data.ByteString.Short (toShort)
import Data.Serialize (Get, encode, get, runGetState)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeader, BlockHeight)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.NodeFiles (checkUndo, decodeUndo)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressDigest, addressKey, addressKeySize)
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Store.Settled.Scan.Record
import Haskoin.Network.Common (VarInt (..), maxListSize)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..), txHash)

-- | The scan of the bytes of one block that must have this count of
-- transactions, or why the bytes are not such a block.
scanBlock :: Int -> ByteString -> Either String BlockScan
scanBlock expected bytes = do
  decoded <- decodeBlock expected bytes
  pure
    BlockScan
      { txs = VS.fromList decoded.records,
        merkleRoot = decoded.merkleRoot,
        amount = decoded.amount,
        baseSize = decoded.baseSize,
        inputCount = sum (map (.inputCount) decoded.records),
        outputCount = sum (map (.outputCount) decoded.records)
      }

-- | A block that haskoin-core decoded, and that is a block as the head
-- of the module says.
data DecodedBlock = DecodedBlock
  { -- | the transactions, in the order of the block
    txs :: [Tx],
    -- | the record of each transaction
    records :: [TxRecord],
    merkleRoot :: Hash256,
    -- | the sum of the amounts of the outputs
    amount :: Word64,
    -- | the size of the block without the witness data
    baseSize :: Int
  }

-- | The transactions of the bytes of one block that must have this count
-- of them, or why the bytes are not such a block.
decodeBlock :: Int -> ByteString -> Either String DecodedBlock
decodeBlock expected bytes = do
  (_, afterHeader) <- runGetState (get :: Get BlockHeader) bytes 0
  (VarInt count, afterCount) <- runGetState get afterHeader 0
  when (count > maxListSize) $ Left "the count of transactions is above the largest of Bitcoin Core"
  unless (count > 0 && toInteger count == toInteger expected) $
    Left ("the block has " <> show count <> " transactions, not " <> show expected)
  (placed, rest) <- transactions expected (BS.length bytes - BS.length afterCount) afterCount
  unless (BS.null rest) $ Left "bytes follow the last transaction"
  let txs = map snd placed
      total = sum [toInteger output.value | tx <- txs, output <- tx.outputs]
  when (any (null . (.inputs)) txs) $ Left "a transaction has no input"
  when (any (null . (.outputs)) txs) $ Left "a transaction has no output"
  amount <- in64Bits "the amounts of the outputs" total
  merkleRoot <- buildMerkleRoot (map txHash txs)
  let records = map (uncurry record) placed
  pure
    DecodedBlock
      { txs,
        records,
        merkleRoot,
        amount,
        baseSize = BS.length bytes - BS.length afterCount + sum (map (.baseSize) records)
      }

-- | A sum of amounts as a number of 64 bits, or the refusal of a sum
-- that does not fit.
in64Bits :: String -> Integer -> Either String Word64
in64Bits what total
  | total > toInteger (maxBound :: Word64) = Left (what <> " do not sum in 64 bits")
  | otherwise = Right (fromInteger total)

-- | This count of transactions from the start of the bytes, each with
-- its offset and its size in the block, and the bytes after them. The
-- size of a transaction is what the decoder took, not what an encoder
-- would write.
transactions :: Int -> Int -> ByteString -> Either String ([((Int, Int), Tx)], ByteString)
transactions 0 _ bytes = Right ([], bytes)
transactions count offset bytes = do
  (tx, rest) <- runGetState get bytes 0
  let size = BS.length bytes - BS.length rest
  (later, end) <- transactions (count - 1) (offset + size) rest
  pure (((offset, size), tx) : later, end)

-- | The record of a transaction from its place and its value. Its size
-- without the witness is the size of the transaction written without it.
record :: (Int, Int) -> Tx -> TxRecord
record (offset, size) tx =
  TxRecord
    { txid = txHash tx,
      offset,
      size,
      baseSize = BS.length (encode (tx {witness = []} :: Tx)),
      inputCount = length tx.inputs,
      outputCount = length tx.outputs
    }

-- | The records of step 2 of the first build for one block, or why the
-- block and its undo record give none: see the head of the module.
scanRecords ::
  -- | the network, which decides the scripts that have an address
  Network ->
  -- | the count of transactions that the block must have
  Int ->
  -- | the height of the block
  BlockHeight ->
  -- | the number of the first transaction of the block
  Int ->
  -- | the hash of the block before
  BlockHash ->
  -- | the merkle root that the ids must have: the one of the header of
  -- the block in the map of the chain
  Hash256 ->
  -- | the bytes of the block
  ByteString ->
  -- | The undo record of the block: its undo data, then its checksum.
  -- 'Nothing' for a block that has none, which the first block of a
  -- chain is.
  Maybe ByteString ->
  Either String BlockRecords
scanRecords network expected height firstTx previous root bytes undoRecord = do
  block <- decodeBlock expected bytes
  unless (block.merkleRoot == root) $ Left "the merkle root of the ids is not the one that was given"
  -- The largest number of 32 bits is kept free
  unless (firstTx >= 0 && firstTx + expected <= fromIntegral (maxBound :: Word32)) $
    Left "the numbers of the transactions do not fit in 32 bits"
  spent <- maybe (Right []) (checkUndo previous >=> (Bifunctor.first show . decodeUndo network)) undoRecord
  unless (length spent == expected - 1) $
    Left ("the undo data has " <> show (length spent) <> " entries for " <> show expected <> " transactions")
  let numbers = [fromIntegral firstTx ..] :: [Word32]
      firstOutputs = scanl (+) 0 [length tx.outputs | tx <- block.txs]
      -- The first transaction is the coinbase, which spends nothing
      spenders = drop 1 (zip3 numbers block.txs block.records)
  entries <- sequence [entry height number tx at.offset outputs | ((number, tx, at), outputs) <- zip spenders spent]
  fees <- in64Bits "the fees" (sum (map (.fee) entries))
  let spends = concatMap (.spends) entries
      histories = concat [[HistoryRecord key number | Just key <- map (storedKey network) outputs] | ((number, _, _), outputs) <- zip spenders spent]
      -- The position of an output is its rank among the outputs of the
      -- block
      fundings =
        [ FundingRecord (AddressKey (toShort key)) number position output.value (toShort rest)
        | (position, (number, output)) <- zip [0 ..] [(number, output) | (number, tx) <- zip numbers block.txs, output <- tx.outputs],
          Just (key, rest) <- [BS.splitAt addressKeySize <$> addressDigest network output.script]
        ]
  pure
    BlockRecords
      { totals =
          BlockResult
            { amount = block.amount,
              fees,
              baseSize = block.baseSize,
              txCount = expected,
              witnessTxCount = length [() | at <- block.records, at.size /= at.baseSize],
              inputCount = sum (map (.inputCount) block.records),
              outputCount = sum (map (.outputCount) block.records),
              spendCount = length spends,
              fundingCount = length fundings,
              historyCount = length histories
            },
        txPlaces = VS.fromList [TxPlace (fromIntegral at.offset) (fromIntegral first) | (at, first) <- zip block.records firstOutputs],
        txIds = VS.fromList [prefixOf (encode at.txid) | at <- block.records],
        spends = VS.fromList spends,
        fundings = VS.fromList fundings,
        histories = VS.fromList histories
      }

-- | What a transaction that is not a coinbase spends.
data Entry = Entry
  { -- | the spend record of each input
    spends :: [SpendRecord],
    -- | what the transaction spends less what it pays
    fee :: Integer
  }

-- | The spend records and the fee of a transaction of a block of this
-- height, from its number, its offset in the block and the outputs that
-- the undo data says it spends, or why the undo data is not the one of
-- this transaction.
entry :: BlockHeight -> Word32 -> Tx -> Int -> [Utxo] -> Either String Entry
entry height number tx offset outputs = do
  unless (length outputs == length tx.inputs) $
    Left (at <> " has " <> show (length tx.inputs) <> " inputs, and the undo data " <> show (length outputs) <> " outputs for it")
  when (any ((== 0) . (.height)) outputs) $ Left (at <> " spends an output with no height: undo data of before Bitcoin Core 0.15")
  when (any ((> height) . (.height)) outputs) $ Left (at <> " spends an output of a block above its own")
  _ <- in64Bits ("the amounts that " <> at <> " spends") spent
  when (paid > spent) $ Left (at <> " pays more than it spends")
  pure
    Entry
      { spends = [SpendRecord (prefixOf (encode input.outpoint.hash)) output.height input.outpoint.index number | (input, output) <- zip tx.inputs outputs],
        fee = spent - paid
      }
  where
    at = "the transaction at offset " <> show offset
    spent = sum [toInteger output.output.value | output <- outputs]
    paid = sum [toInteger output.value | output <- tx.outputs]

-- | The address key of a spent output, from its script as the undo data
-- stores it. A key hash and a script hash are the two short forms of a
-- script that has an address. A public key is a script that pays to that
-- key, which has none.
storedKey :: Network -> Utxo -> Maybe AddressKey
storedKey network output = addressKey network output.output.script

-- | The start of an id, from the 32 bytes of the id in the order of the
-- hash.
prefixOf :: ByteString -> IdPrefix
prefixOf = IdPrefix . toShort . BS.take idPrefixSize
