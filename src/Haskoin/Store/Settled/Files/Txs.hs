{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Txs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of transactions, @txs.dat@: where each transaction of the
-- settled blocks is in its block.
--
-- == The problem
--
-- Inside the index a transaction is a number: its position in the main
-- chain. An answer needs the transaction itself, which is in a block file
-- of the node. The table of blocks gives the block of a transaction
-- number ('Haskoin.Store.Settled.Files.Blocks.heightOfTx') and where that block
-- is. This file gives the rest: where the transaction starts in its
-- block.
--
-- == The format
--
-- A flat array: the record of transaction N is the 8 bytes at offset 8 ×
-- N. A lookup is one read, with no search.
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 4    | offset of the transaction in its block             |
-- +------+------+----------------------------------------------------+
-- | 4    | 4    | position of its first output among the outputs of  |
-- |      |      | its block                                          |
-- +------+------+----------------------------------------------------+
--
-- Both numbers have their least significant byte first, on every
-- machine. This is the layout of t'TxPlace' as the scanner kernel fills
-- it on the processors that the indexer runs on, so step 2 of the first
-- build writes its arrays to the file as they are.
--
-- The record does not hold the size of the transaction. Its end is the
-- start of the next transaction of the block, or the end of the block
-- for the last one, and a decoder of the transaction finds its end
-- anyway.
--
-- The second field turns a position in a block into an output of a
-- transaction, and back ('outputIndex'). The address file and the file of
-- spenders name an output by the first, and an answer by the second.
--
-- For mainnet at height 978,160: 1.49 billion transactions, 11.9 GB. The
-- file is read at a place and never held in memory.
module Haskoin.Store.Settled.Files.Txs
  ( txPlaceSize,
    txPlaceOffset,
    encodeTxPlace,
    decodeTxPlace,
    readTxPlace,
    readTxPlaces,
    outputIndex,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Maybe (listToMaybe)
import Data.Serialize.Get (getWord32le, runGet)
import Data.Serialize.Put (putWord32le, runPut)
import Data.Word (Word32)
import Haskoin.Validation.NodeFiles (File (..))
import Haskoin.Store.Settled.Scan.BuildRecord (TxPlace (..))

-- | Bytes of a record.
txPlaceSize :: Int
txPlaceSize = 8

-- | Where the record of a transaction number starts in the file.
txPlaceOffset :: Word32 -> Int
txPlaceOffset number = txPlaceSize * fromIntegral number

-- | The 8 bytes of a record.
encodeTxPlace :: TxPlace -> ByteString
encodeTxPlace place = runPut (putWord32le place.offset >> putWord32le place.firstOutput)

-- | A record from its 8 bytes. Bytes that are fewer are refused.
decodeTxPlace :: ByteString -> Either String TxPlace
decodeTxPlace bytes
  | BS.length bytes < txPlaceSize = Left "a record of the file of transactions is cut short"
  | otherwise = runGet (TxPlace <$> getWord32le <*> getWord32le) bytes

-- | The record of a transaction, with one read of 8 bytes.
--
-- The count of settled transactions comes from the manifest. A number at
-- or above it has no record: a fold that did not complete can have left
-- bytes there, which are not part of the index.
readTxPlace ::
  (Monad m) =>
  File m ->
  -- | the count of the settled transactions
  Word32 ->
  -- | the transaction number
  Word32 ->
  m (Either String (Maybe TxPlace))
readTxPlace file count number = fmap listToMaybe <$> readTxPlaces file count number 1

-- | The records of transactions that follow each other, with one read:
-- those of so many numbers from a first one, and none at or above the
-- count of settled transactions, as for 'readTxPlace'.
--
-- The record after the one of a transaction gives where the transaction
-- ends, when they are in the same block: a reader of the transaction
-- asks for two records, in one read of 16 bytes, and not for one.
readTxPlaces ::
  (Monad m) =>
  File m ->
  -- | the count of the settled transactions
  Word32 ->
  -- | the number of the first transaction
  Word32 ->
  -- | how many records at most
  Int ->
  m (Either String [TxPlace])
readTxPlaces file count first wanted
  | records <= 0 = pure (Right [])
  | otherwise = decodeAll <$> file.range (txPlaceOffset first) (txPlaceSize * records)
  where
    records = min (max 0 wanted) (fromIntegral (count - min count first))
    decodeAll bytes
      | BS.length bytes < txPlaceSize * records = Left "the file of transactions ends before the record of a settled transaction"
      | otherwise = traverse (\at -> decodeTxPlace (BS.drop (txPlaceSize * at) bytes)) [0 .. records - 1]

-- | The index of an output in its transaction, from the position of the
-- output among the outputs of its block and the record of the
-- transaction. 'Nothing' for a position before the first output of the
-- transaction, which is then not an output of it.
outputIndex :: TxPlace -> Word32 -> Maybe Word32
outputIndex place position
  | position < place.firstOutput = Nothing
  | otherwise = Just (position - place.firstOutput)
