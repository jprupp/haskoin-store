{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Txids
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The file of transaction ids, @txids@: the number of a transaction from
-- its id.
--
-- == The problem
--
-- The wallet asks for a transaction by its id, and inside the index a
-- transaction is a number. The chain has 1.5 billion transactions: their
-- ids in full would take 48 GB, and nothing needs them, because whoever
-- reads a transaction from the block files hashes it and sees whether it
-- is the one that was asked.
--
-- == The format
--
-- One record of 12 bytes for each transaction, sorted by its 12 bytes as
-- unsigned bytes:
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 8    | the first 8 bytes of the id, in the order of the   |
-- |      |      | hash, which is the order of an outpoint: the id as |
-- |      |      | the node prints it ends with them, reversed        |
-- +------+------+----------------------------------------------------+
-- | 8    | 4    | the transaction number, most significant byte      |
-- |      |      | first                                              |
-- +------+------+----------------------------------------------------+
--
-- This is the record that step 5 of the first build sorts, with the sort
-- kernel and a key of 12 bytes: the file is the sorted array as it is.
-- The number has its most significant byte first because the kernel
-- compares bytes.
--
-- The file is a sorted file of "Haskoin.Store.Settled.Files.Sorted", with the 8
-- bytes of the id as the key: its table of first keys finds the block of
-- an id, and records with the same 8 bytes are in one block.
--
-- == More than one candidate
--
-- Two transactions can share the first 8 bytes of their id, and two
-- coinbase transactions of 2010 have the whole id of two earlier ones. So
-- a lookup gives candidates ('candidates'), and the caller reads each
-- one and compares the id. The candidates come newest first: the first
-- one with the right id is the answer, which is the later of two
-- transactions with the same id, as the node answers.
--
-- For mainnet at height 978,160: 1.49 billion records, 17.9 GB, read one
-- block at a time. Its table of first keys takes 0.06 GB of memory.
module Haskoin.Store.Settled.Files.Txids
  ( txidSize,
    txidKeySize,
    idPrefix,
    encodeTxid,
    decodeTxid,
    txidKeys,
    sameStarts,
    candidates,
    candidatesIn,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort, toShort)
import Data.ByteString.Unsafe (unsafeIndex)
import Data.Serialize (encode)
import Data.Serialize.Get (getWord32be, runGet)
import Data.Serialize.Put (putWord32be, runPut)
import Data.Word (Word32)
import Haskoin.Store.Settled.Files.Sorted (FirstKeys, Span (..), blockOf, blocksOfRange, fixedKeys)
import Haskoin.Store.NodeFiles (File (..))
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix (..), idPrefixSize)
import Haskoin.Transaction.Common (TxHash)

-- | Bytes of a record.
txidSize :: Int
txidSize = 12

-- | Bytes of the key of a record: the start of the id.
txidKeySize :: Int
txidKeySize = idPrefixSize

-- | The first 8 bytes of an id, which the file keeps of it.
idPrefix :: TxHash -> IdPrefix
idPrefix = IdPrefix . toShort . BS.take idPrefixSize . encode

-- | The 12 bytes of a record: the start of an id, and the number of its
-- transaction.
encodeTxid :: IdPrefix -> Word32 -> ByteString
encodeTxid (IdPrefix prefix) number = fromShort prefix <> runPut (putWord32be number)

-- | A record from its 12 bytes. Bytes that are fewer are refused.
decodeTxid :: ByteString -> Either String (IdPrefix, Word32)
decodeTxid bytes
  | BS.length bytes < txidSize = Left "a record of the file of transaction ids is cut short"
  | otherwise = (,) (IdPrefix (toShort (BS.take idPrefixSize bytes))) <$> runGet getWord32be (BS.drop idPrefixSize bytes)

-- | The table of first keys of sorted records that are in one string:
-- the whole file, or a part of it, whose tables
-- 'Haskoin.Store.Settled.Files.Sorted.concatKeys' joins. The order of the
-- records is not checked.
txidKeys :: ByteString -> Either String FirstKeys
txidKeys = fixedKeys txidKeySize txidSize

-- | The transactions of sorted records whose id starts with the 8 bytes
-- of another record: the numbers of each group of such records, rising,
-- in the order of the records. Bytes after the last whole record are
-- not a record.
--
-- The first build asks this of every record of the file, to find the
-- transactions that have the whole id of another one
-- ("Haskoin.Store.Settled.Build.Replaced"). So a record that differs from the
-- one before it, which is nearly every record, costs a look at one byte
-- of each, the last of the 8: sorted records that follow each other
-- differ there first.
sameStarts :: ByteString -> [[Word32]]
sameStarts records = go 1
  where
    count = BS.length records `div` txidSize
    go :: Int -> [[Word32]]
    go !record
      | record >= count = []
      | sameAsBefore record (idPrefixSize - 1) =
          let end = until (\next -> next >= count || not (sameAsBefore next (idPrefixSize - 1))) (+ 1) (record + 1)
           in map numberOf [record - 1 .. end - 1] : go (end + 1)
      | otherwise = go (record + 1)
    -- Whether a record has the bytes of the record before it, from the
    -- byte at this rank down to the first
    sameAsBefore :: Int -> Int -> Bool
    sameAsBefore record byte =
      unsafeIndex records (record * txidSize + byte) == unsafeIndex records ((record - 1) * txidSize + byte)
        && (byte == 0 || sameAsBefore record (byte - 1))
    numberOf :: Int -> Word32
    numberOf record = BS.foldl' (\n byte -> n * 256 + fromIntegral byte) 0 (BS.take 4 (BS.drop (record * txidSize + idPrefixSize) records))

-- | The records whose 8 bytes of an id are from one string to another,
-- both included, with the 8 bytes and the number of each, in the reverse
-- order of the file: by those bytes falling, and the newest first among
-- records of the same bytes, as 'candidates' gives them. One read of the
-- file at most ('blocksOfRange'). This is for the short ids of
-- Blockchain.info, which name 51 bits of an id: the range of 8 bytes
-- that start with them. The caller reads each transaction and compares
-- its id.
candidatesIn :: (Monad m) => FirstKeys -> File m -> ByteString -> ByteString -> m (Either String [(IdPrefix, Word32)])
candidatesIn keys file low high = case blocksOfRange keys low high of
  Nothing -> pure (Right [])
  Just range -> do
    bytes <- file.range range.offset range.size
    pure $
      if BS.length bytes < range.size
        then Left "the file of transaction ids ends inside a block"
        else reverse <$> mapM decodeTxid (filter inRange (records bytes))
  where
    inRange record = let key = BS.take txidKeySize record in low <= key && key <= high
    records bytes = [BS.take txidSize (BS.drop at bytes) | at <- [0, txidSize .. BS.length bytes - txidSize]]

-- | The numbers of the transactions whose id starts with these 8 bytes,
-- newest first, with one read of the file at most. None, when no id of
-- the file starts so. The caller reads each transaction and compares its
-- id: see the head of the module.
candidates :: (Monad m) => FirstKeys -> File m -> IdPrefix -> m (Either String [Word32])
candidates keys file (IdPrefix prefix) = case blockOf keys key of
  Nothing -> pure (Right [])
  Just block -> do
    bytes <- file.range block.offset block.size
    pure $
      if BS.length bytes < block.size
        then Left "the file of transaction ids ends inside a block"
        else reverse . map snd <$> mapM decodeTxid (filter ((== key) . BS.take (BS.length key)) (records bytes))
  where
    key = fromShort prefix
    -- Only the records of the prefix are decoded: a block holds hundreds
    records bytes = [BS.take txidSize (BS.drop at bytes) | at <- [0, txidSize .. BS.length bytes - txidSize]]
