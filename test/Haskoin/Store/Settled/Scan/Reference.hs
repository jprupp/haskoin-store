{-# LANGUAGE PatternSynonyms #-}

-- |
-- Module      : Haskoin.Store.Settled.Scan.Reference
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The scan of a block with its undo record, written the slow and plain
-- way: the definition of the right answer for the scanner kernel in C.
--
-- == The problem
--
-- The scanner kernel ("Haskoin.Store.Settled.Kernel.ScanRecords") walks the bytes of a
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
-- data with "Haskoin.Store.NodeFiles", asks haskoin-core for the address
-- of each output and writes its serialization in the compact form
-- ('compactOf'), and sums the amounts in whole numbers of any size. Besides what makes bytes a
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
-- A public key of the undo data is not checked to be a point of the
-- curve, as the kernel does not check it: the address records are those
-- of the outputs of the block, and a spent script is not needed.
--
-- == When to use it
--
-- In tests, and nowhere else: it is tens of times slower than the kernel
-- and builds every value of the block.
module Haskoin.Store.Settled.Scan.Reference
  ( scanRecords,
    compactOf,
    compactOfAddress,
    routeOf,
  )
where

import Control.Monad (unless, when)
import Data.Bifunctor qualified as Bifunctor
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.ByteString.Short qualified as SBS
import Data.Bytewise (Get, encode, get, getBytes, remaining, runGet)
import Data.Maybe (isJust)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, scriptToAddressBS, pattern CashAddress, pattern WitnessAddress)
import Haskoin.Block.Common (BlockHash, BlockHeader, BlockHeight)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Crypto.Hash (Hash256)
import Haskoin.Network.Common (VarInt (..), maxListSize)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (ChainFamily (..), KnownChain, Net (..), Network)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.NodeFiles (checkUndo, decodeUndo, undoListOffsets)
import Haskoin.Store.NodeFiles.Coin (Utxo (..), isCoin)
import Haskoin.Store.Settled.Scan.BuildRecord
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx (..), TxHash, TxIn (..), TxOut (..), txHash)
import Haskoin.Util (eitherToMaybe)

-- | One transaction of a block: its id, its offset and its size in the
-- block, its size without the marker, the flags and the witness of BIP
-- 144, and its counts of inputs and outputs.
data TxRecord = TxRecord
  { txid :: !TxHash,
    offset :: !Int,
    size :: !Int,
    baseSize :: !Int,
    inputCount :: !Int,
    outputCount :: !Int
  }

-- | A block that haskoin-core decoded, and that is a block as the head
-- of the module says.
data DecodedBlock (n :: Net) = DecodedBlock
  { -- | the transactions, in the order of the block
    txs :: [Tx n],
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
decodeBlock :: (KnownChain n) => Int -> ByteString -> Either String (DecodedBlock n)
decodeBlock expected bytes = do
  (_, afterHeader) <- taking (get :: Get BlockHeader) bytes
  (VarInt count, afterCount) <- taking get afterHeader
  when (count > maxListSize) $ Left "the count of transactions is above the largest of Bitcoin Core"
  unless (count > 0 && toInteger count == toInteger expected) $
    Left ("the block has " <> show count <> " transactions, not " <> show expected)
  (placed, rest) <- transactions expected (BS.length bytes - BS.length afterCount) afterCount
  unless (BS.null rest) $ Left "bytes follow the last transaction"
  let txs = map snd placed
      total = sum [toInteger output.value.get | tx <- txs, output <- tx.outputs]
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
transactions :: (KnownChain n) => Int -> Int -> ByteString -> Either String ([((Int, Int), Tx n)], ByteString)
transactions 0 _ bytes = Right ([], bytes)
transactions count offset bytes = do
  (tx, rest) <- taking get bytes
  let size = BS.length bytes - BS.length rest
  (later, end) <- transactions (count - 1) (offset + size) rest
  pure (((offset, size), tx) : later, end)

-- | A value read from the start of the bytes, and the bytes after it.
taking :: Get a -> ByteString -> Either String (a, ByteString)
taking reader = runGet ((,) <$> reader <*> (remaining >>= getBytes))

-- | The record of a transaction from its place and its value. Its size
-- without the witness is the size of the transaction written without it.
record :: forall n. (KnownChain n) => (Int, Int) -> Tx n -> TxRecord
record (offset, size) tx =
  TxRecord
    { txid = txHash tx,
      offset,
      size,
      baseSize = BS.length (encode (tx {witness = []} :: Tx n)),
      inputCount = length tx.inputs,
      outputCount = length tx.outputs
    }

-- | The records of step 2 of the first build for one block, or why the
-- block and its undo record give none: see the head of the module.
scanRecords ::
  forall n.
  (KnownNetwork n) =>
  -- | the network, which decides the scripts that have an address
  Network n ->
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
  block <- decodeBlock @n expected bytes
  unless (block.merkleRoot == root) $ Left "the merkle root of the ids is not the one that was given"
  -- The largest number of 32 bits is kept free
  unless (firstTx >= 0 && firstTx + expected <= fromIntegral (maxBound :: Word32)) $
    Left "the numbers of the transactions do not fit in 32 bits"
  undoData <- maybe (Right Nothing) (fmap Just . checkUndo previous) undoRecord
  spent <- maybe (Right []) (Bifunctor.first show . decodeUndo network) undoData
  unless (length spent == expected - 1) $
    Left ("the undo data has " <> show (length spent) <> " entries for " <> show expected <> " transactions")
  lists <- maybe (Right []) (Bifunctor.first show . undoListOffsets network) undoData
  let numbers = [fromIntegral firstTx ..] :: [Word32]
      positions = [0 ..] :: [Word32]
      firstOutputs = scanl (+) 0 [length tx.outputs | tx <- block.txs]
      -- The first transaction is the coinbase, which spends nothing
      spenders = drop 1 (zip3 numbers block.txs block.records)
      -- The coinbase has no list of coins: its list ends where it
      -- starts, at the first list, or at the end of the undo data
      undoOffsets = case undoData of
        Nothing -> [0]
        Just undo -> take 1 (lists <> [BS.length undo]) <> lists
  entries <- sequence [entry height number tx at.offset outputs | ((number, tx, at), outputs) <- zip spenders spent]
  fees <- in64Bits "the fees" (sum (map (.fee) entries))
  let spends = concatMap (.spends) entries
      outputs = [(position, output) | (position, tx) <- zip positions block.txs, output <- tx.outputs]
      -- The position of an output is its rank among the outputs of the
      -- block
      addresses =
        [ AddressRecord (routeOf network address) address height position output.value.get rank
        | (rank, (position, output)) <- zip [0 ..] outputs,
          Just address <- [compactOf network output.script]
        ]
      -- What the unspent outputs need of the others: an output with no
      -- address that can be spent, and the script of one that has an
      -- address and a token prefix, which is the script that is not the
      -- one that is left after it
      kept =
        [ KeptOutput height position output.value.get rank offset size
        | (rank, (position, output), start) <- zip3 [0 ..] outputs scriptStarts,
          let hasToken = either (const False) (const True) (splitTokenData output.script)
              prefixed = BitcoinCash == network.chain && hasToken,
          (offset, size) <- case compactOf network output.script of
            Nothing -> [(0, 0) | isCoin network output.script]
            Just _ -> [(fromIntegral start, fromIntegral (BS.length output.script)) | prefixed]
        ]
      scriptStarts = concat (zipWith (\tx at -> scriptOffsets tx at.offset) block.txs block.records)
  pure
    BlockRecords
      { totals =
          BlockResult
            { amount = block.amount,
              coinbaseAmount = sum [output.value.get | tx <- take 1 block.txs, output <- tx.outputs],
              fees,
              baseSize = block.baseSize,
              txCount = expected,
              witnessTxCount = length [() | at <- block.records, at.size /= at.baseSize],
              inputCount = sum (map (.inputCount) block.records),
              outputCount = sum (map (.outputCount) block.records),
              spendCount = length spends,
              addressCount = length addresses,
              keptCount = length kept
            },
        txPlaces =
          VS.fromList
            [ TxPlace (fromIntegral at.offset) (fromIntegral first)
            | (at, first) <- zip block.records firstOutputs
            ],
        txIds = VS.fromList [prefixOf (encode at.txid) | at <- block.records],
        txs = VS.fromList [TxRow at.txid height position | (position, at) <- zip positions block.records],
        undoOffsets = VS.fromList (map (UndoOffset . fromIntegral) undoOffsets),
        spends = VS.fromList spends,
        addresses = VS.fromList addresses,
        kept = VS.fromList kept
      }

-- | Where the script of each output of a transaction starts, for a
-- transaction that starts at an offset and has no witness data: Bitcoin
-- Cash, whose token prefixes this serves, has none.
scriptOffsets :: Tx n -> Int -> [Int]
scriptOffsets tx start = zipWith3 (\at size script -> at + 8 + size - BS.length script) starts sizes scripts
  where
    scripts = [output.script | output <- tx.outputs]
    -- the bytes of each script and of its length before it
    sizes = [BS.length (encode (VarInt (fromIntegral (BS.length script)))) + BS.length script | script <- scripts]
    starts = scanl (\at size -> at + 8 + size) firstOutput sizes
    counted n = BS.length (encode (VarInt (fromIntegral n)))
    firstOutput =
      start
        + 4
        + counted (length tx.inputs)
        + sum [36 + counted (BS.length input.script) + BS.length input.script + 4 | input <- tx.inputs]
        + counted (length tx.outputs)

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
entry :: BlockHeight -> Word32 -> Tx n -> Int -> [Utxo] -> Either String Entry
entry height number tx offset outputs = do
  unless (length outputs == length tx.inputs) $
    Left
      ( at
          <> " has "
          <> show (length tx.inputs)
          <> " inputs, and the undo data "
          <> show (length outputs)
          <> " outputs for it"
      )
  when (any ((== 0) . (.height)) outputs) $
    Left (at <> " spends an output with no height: undo data of before Bitcoin Core 0.15")
  when (any ((> height) . (.height)) outputs) $ Left (at <> " spends an output of a block above its own")
  _ <- in64Bits ("the amounts that " <> at <> " spends") spent
  when (paid > spent) $ Left (at <> " pays more than it spends")
  pure
    Entry
      { spends =
          [ SpendRecord (prefixOf (encode input.outpoint.hash)) output.height input.outpoint.index number index
          | (index, input, output) <- zip3 [0 ..] tx.inputs outputs
          ],
        fee = spent - paid
      }
  where
    at = "the transaction at offset " <> show offset
    spent = sum [toInteger output.output.value.get | output <- outputs]
    paid = sum [toInteger output.value.get | output <- tx.outputs]

-- | The compact address of an output script on a network, from the
-- address that haskoin-core gives it ('compactOfAddress'), or 'Nothing'
-- for a script that has no address.
compactOf :: forall n. (KnownNetwork n) => Network n -> ByteString -> Maybe CompactAddress
compactOf _ script = eitherToMaybe (scriptToAddressBS @n script) >>= compactOfAddress

-- | The compact address of an address: its serialization by haskoin-core,
-- where a witness program of tag 04 has the 8 bytes of its length, with
-- that length in one byte, padded with zeros to 44 bytes. 'Nothing' for
-- an address of tag 06, which no output script gives.
compactOfAddress :: (KnownNetwork n) => Address n -> Maybe CompactAddress
compactOfAddress address = do
  compact <- case address of
    WitnessAddress _ _ -> Just (BS.take 2 bytes <> BS.take 1 (BS.drop 9 bytes) <> BS.drop 10 bytes)
    CashAddress _ _ -> Nothing
    _ -> Just bytes
  pure (CompactAddress (toShort (compact <> BS.replicate (compactAddressSize - BS.length compact) 0)))
  where
    bytes = encode address

-- | The route of a compact address on a network: see
-- 'Haskoin.Store.Settled.Kernel.ScanRecords.addressRoute', which this
-- defines again from the table of the classes, in whole numbers.
routeOf :: Network n -> CompactAddress -> Word32
routeOf network (CompactAddress short) = fromInteger (start + spread)
  where
    bytes = SBS.unpack short
    -- The class: its rank in the table, and where its hash or program
    -- starts, for a class that is spread
    (rank, hashAt) = case bytes of
      0x00 : _ -> (0, Just 1)
      0x01 : _ -> (1, Just 1)
      0x02 : _ -> (2, Just 1)
      0x03 : _ -> (3, Just 1)
      0x04 : v : n : _
        | (v, n) < (1, 32) -> (4, Nothing)
        | (v, n) == (1, 32) -> (5, Just 3)
        | otherwise -> (6, Nothing)
      _ -> (7, Just 1)
    -- The shares of the classes, in thousandths of 2^32
    shares
      | isJust network.bech32Prefix = [300, 200, 220, 60, 10, 190, 10, 10]
      | otherwise = [800, 150, 4, 4, 4, 4, 4, 30]
    startOf k = (sum (take k shares) * 2 ^ (32 :: Int)) `div` 1000 :: Integer
    start = startOf rank
    width = startOf (rank + 1) - start
    spread = case hashAt of
      Nothing -> 0
      Just at ->
        let prefix = foldl (\acc b -> acc * 256 + toInteger b) 0 (take 3 (drop at bytes))
         in (width * prefix) `div` (2 ^ (24 :: Int))

-- | The start of an id, from the 32 bytes of the id in the order of the
-- hash.
prefixOf :: ByteString -> IdPrefix
prefixOf = IdPrefix . toShort . BS.take idPrefixSize
