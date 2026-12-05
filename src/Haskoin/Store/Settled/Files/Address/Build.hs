{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Address.Build
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the base address file, from the records that the scan
-- of the chain wrote: what step 4 of the first build computes.
--
-- == The problem
--
-- The scan of step 2 leaves two kinds of records in bucket files, in the
-- order in which it met them: one for each output that pays to an
-- address, and one for each input that spends such an output. Step 4
-- loads a bucket, sorts each kind with the sort kernel, and must write
-- one record for each address. The chain has 4 billion records of the
-- first kind and 3.6 billion of the second, so they are never turned
-- into a value each: the functions here read them where they are, in the
-- sorted arrays.
--
-- == The records of a bucket
--
-- Both start with the address key, and every number has its most
-- significant byte first, so that the sort kernel, which compares bytes,
-- orders them as numbers.
--
-- A funding record, 48 bytes, for an output that pays to the address:
--
-- +------+------+----------------------------------------------------+
-- | Byte | Size | Field                                              |
-- +======+======+====================================================+
-- | 0    | 12   | the address key                                    |
-- +------+------+----------------------------------------------------+
-- | 12   | 4    | the number of the transaction of the output        |
-- +------+------+----------------------------------------------------+
-- | 16   | 4    | the position of the output among the outputs of    |
-- |      |      | its block                                          |
-- +------+------+----------------------------------------------------+
-- | 20   | 8    | the amount, in satoshis                            |
-- +------+------+----------------------------------------------------+
-- | 28   | 20   | the rest of the SHA-256 of the script of the       |
-- |      |      | address, after the key                             |
-- +------+------+----------------------------------------------------+
--
-- The rest of the hash is not part of the record of the address. Two
-- funding records of one key with two rests are two scripts that share
-- the key, which step 4 lists for the exact path of the readers
-- ("Haskoin.Store.Settled.Files.Manifest", "The keys of the exact
-- path").
--
-- A history record, 16 bytes, for an input that spends an output of the
-- address: the first two fields of a funding record, with the number of
-- the transaction of the input. A transaction with 100 such inputs
-- leaves 100 equal records.
--
-- The funding records are sorted by their first 20 bytes: key,
-- transaction, position. The history records are sorted by their 16
-- bytes.
--
-- == From the records to the record of an address
--
-- * The history is every transaction number of both kinds, once each:
--   a transaction that pays the address and spends from it is one entry.
-- * The total received is the sum of the funding records.
-- * The unspent outputs are the funding records that pass a test, which
--   the caller gives: step 3 of the first build leaves one bit for each
--   output number, and 'Haskoin.Store.Settled.Files.Blocks.outputNumber' turns
--   a transaction number and a position into an output number.
--
-- An address has a funding record before it can have a history record,
-- since an input spends an output. So the keys of a bucket are the keys
-- of its funding records, and a history record whose key has no funding
-- record is refused: the two arrays are then not of the same chain.
module Haskoin.Store.Settled.Files.Address.Build
  ( fundingSize,
    historySize,
    unspentMark,
    addressData,
    addressRecord,
    bucketRecords,
    addressStream,
  )
where

import Control.Monad (unless, when)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Files.Address.Record (AddressData (..), Kind (..), Output (..), encodeRecord)
import Haskoin.Store.Settled.Files.Sorted (Stream, sortedStream)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKeySize)

-- | Bytes of a funding record of a bucket.
fundingSize :: Int
fundingSize = 48

-- | Bytes of a history record of a bucket.
historySize :: Int
historySize = 16

-- | The mark of an unspent output in the amount of a funding record: its
-- most significant bit.
--
-- Step 4 of the first build asks for each funding record of a bucket
-- whether its output is unspent before it sorts the bucket, when the
-- records are still in the order of the chain and the answer is cheap
-- ("Haskoin.Store.Settled.Kernel.Mark"). The answer must then move with its
-- record through the sort, so it is in the record. No amount of a chain
-- has this bit: all the coins of Bitcoin are below 2^51 satoshis.
--
-- 'addressData' takes records without a mark, and a test in its place.
-- "Haskoin.Store.Settled.Files.Address.Pack" takes records with their marks.
unspentMark :: Word64
unspentMark = 0x8000000000000000

-- | The number in this many bytes at an offset of a string, most
-- significant byte first.
numberAt :: (Num a) => Int -> ByteString -> Int -> a
numberAt size bytes at = fromIntegral (BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) (0 :: Word64) (BS.take size (BS.drop at bytes)))

-- | The address key of the record that starts at an offset of a string.
keyAt :: ByteString -> Int -> ByteString
keyAt bytes at = BS.take addressKeySize (BS.drop at bytes)

-- | What the record of an address holds, from the funding records and
-- the history records of the address, each sorted as the head of the
-- module says, and from the test that says whether an output is unspent:
-- it takes the number of the transaction of the output and the position
-- of the output in its block.
--
-- Refused: no funding record, bytes that are not whole records, and a
-- record of another key.
addressData :: (Word32 -> Word32 -> Bool) -> ByteString -> ByteString -> Either String AddressData
addressData isUnspent fundings histories = do
  unless (BS.length fundings `mod` fundingSize == 0 && BS.length histories `mod` historySize == 0) $
    Left "the records of an address are not whole"
  when (BS.null fundings) (Left "an address has no funding record")
  unless (all ((== key) . keyAt fundings) (starts fundingSize fundings) && all ((== key) . keyAt histories) (starts historySize histories)) $
    Left "the records of an address have several keys"
  pure
    AddressData
      { key = AddressKey (toShort key),
        received = VU.foldl' (\total output -> total + output.amount) 0 funded,
        history = VU.fromList (falling (reverse' (VU.map (\output -> output.tx) funded)) (reverse' spending)),
        unspent = newestFirst (VU.filter (\output -> isUnspent output.tx output.position) funded),
        spent = VU.empty
      }
  where
    key = keyAt fundings 0
    starts size bytes = [0, size .. BS.length bytes - size]
    funded = VU.generate (BS.length fundings `div` fundingSize) $ \n ->
      let at = n * fundingSize
       in Output {tx = numberAt 4 fundings (at + 12), position = numberAt 4 fundings (at + 16), amount = numberAt 8 fundings (at + 20)}
    spending :: VU.Vector Word32
    spending = VU.generate (BS.length histories `div` historySize) (\n -> numberAt 4 histories (n * historySize + 12))
    reverse' :: VU.Vector Word32 -> [Word32]
    reverse' = VU.toList . VU.reverse

-- | Every number of two lists that fall, once each, falling.
falling :: [Word32] -> [Word32] -> [Word32]
falling = go Nothing
  where
    go lastOne (a : as) (b : bs)
      | a >= b = next lastOne a as (b : bs)
      | otherwise = next lastOne b (a : as) bs
    go lastOne (a : as) [] = next lastOne a as []
    go lastOne [] (b : bs) = next lastOne b [] bs
    go _ [] [] = []
    next lastOne n as bs
      | lastOne == Just n = go lastOne as bs
      | otherwise = n : go (Just n) as bs

-- | Outputs in the order of an address record, from the same outputs by
-- rising transaction and position: by falling transaction, and those of
-- one transaction still by rising position.
newestFirst :: VU.Vector Output -> VU.Vector Output
newestFirst rising = VU.fromListN (VU.length rising) (from (VU.length rising))
  where
    -- The outputs before this rank: those of the last transaction, then
    -- the others
    from 0 = []
    from end =
      let tx = (rising VU.! (end - 1)).tx
          start = until (\rank -> rank == 0 || (rising VU.! (rank - 1)).tx /= tx) (subtract 1) (end - 1)
       in [rising VU.! rank | rank <- [start .. end - 1]] <> from start

-- | The bytes of the record of an address in the base file, from its
-- records as 'addressData' takes them.
--
-- Refused, beside what 'addressData' refuses: records that are not
-- sorted, which give a history or outputs out of their order.
addressRecord :: (Word32 -> Word32 -> Bool) -> ByteString -> ByteString -> Either String ByteString
addressRecord isUnspent fundings histories = encodeRecord Base =<< addressData isUnspent fundings histories

-- | The record of each address of a bucket, in the order of the keys,
-- from the sorted funding records and the sorted history records of the
-- bucket. The list is made as it is read: nothing of a bucket is held
-- but its two arrays.
--
-- An address whose records are refused gives its error in the place of
-- its record. A history record whose key has no funding record ends the
-- list with an error.
bucketRecords :: (Word32 -> Word32 -> Bool) -> ByteString -> ByteString -> [Either String ByteString]
bucketRecords isUnspent = go
  where
    go fundings histories
      | BS.null fundings = [Left "a history record of a bucket has a key without a funding record" | not (BS.null histories)]
      | not (BS.null histories) && keyAt histories 0 < key = [Left "a history record of a bucket has a key without a funding record"]
      | otherwise = addressRecord isUnspent funded spending : go otherFundings otherHistories
      where
        key = keyAt fundings 0
        (funded, otherFundings) = BS.splitAt (run fundingSize fundings) fundings
        (spending, otherHistories) = BS.splitAt (run historySize histories) histories
        -- The bytes of the records at the start of an array that have
        -- the key. The last bytes of an array that are not a whole record
        -- stay with the last key, whose record is then refused.
        run size bytes = case dropWhile ((== key) . keyAt bytes) [0, size .. BS.length bytes - 1] of
          next : _ -> next
          [] -> BS.length bytes

-- | The base address file, or a part of it, from the records of its
-- addresses in the order of their keys: the bytes to write, record by
-- record, then the table of first keys
-- ("Haskoin.Store.Settled.Files.Sorted").
addressStream :: [ByteString] -> Stream
addressStream = sortedStream addressKeySize
