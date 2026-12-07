{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Database.Slices
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Stored blocks read in part: what an answer needs, and nothing more.
--
-- A value of the database is decoded whole, as a rule, into the type that
-- it stores. A block, a t'BlockData', is often read for a small part of
-- what it holds: it has the hash of every one of its transactions, and
-- most reads of a block want its height, its header or its time: the
-- health check, the best block of a request, a block without its
-- transactions. Decoding the hashes took 180 µs for a block of 3,000
-- transactions and 2.4 ms for one of 20,000, where the rest took less than
-- a microsecond.
--
-- 'blockData' gives the block whole, with its list of transactions decoded
-- the first time that it is used: the type stays the same, and every caller
-- gains. It is held to the full decoder by the tests.
--
-- 'blockTxIds' gives the ids at some positions of the list, each one slice
-- of 32 bytes, with nothing else decoded: a page of the history of an
-- address names its transactions by their places in the chain, and takes
-- each id from the row of its block.
--
-- The bytes of each transaction are in the node's files alone, not in the
-- database ("Haskoin.Store.Database.Bodies").
module Haskoin.Store.Database.Slices
  ( blockData,
    blockTxIds,
  )
where

import Control.Monad (replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytes.Get (runGetS)
import Data.Bytes.Serial (deserialize)
import Data.Serialize.Get
  ( Get,
    getBytes,
    getWord32be,
    getWord64be,
    remaining,
    runGet,
    skip,
  )
import Haskoin (BlockHeader, TxHash, getInteger)
import Haskoin.Store.Data (BlockData (..))

-- | A block as stored, decoded with its list of transactions left as bytes
-- until it is used. The list is then decoded at once, as the full decoder
-- would have: what the block holds is the same either way. Its bytes were
-- checked to be there, so decoding them later cannot fail.
blockData :: ByteString -> Either String BlockData
blockData = runGet $ do
  height <- getWord32be
  main <- deserialize
  work <- getInteger
  header <- deserialize :: Get BlockHeader
  size <- getWord32be
  weight <- getWord32be
  n <- count
  left <- remaining
  when (n > left `div` 32) $ fail "blockData: fewer bytes than transactions"
  hashes <- getBytes (32 * n)
  outputs <- getWord64be
  fee <- getWord64be
  subsidy <- getWord64be
  return BlockData {txs = later n hashes, ..}
  where
    -- the first cell of the list is made at once, as the field is strict;
    -- its head, the coinbase, which a block without its transactions still
    -- shows, is decoded by itself, and the tail all at once when it is used
    later :: Int -> ByteString -> [TxHash]
    later 0 _ = []
    later n hashes =
      decoded deserialize (B.take 32 hashes)
        : decoded (replicateM (n - 1) deserialize) (B.drop 32 hashes)
    decoded :: Get a -> ByteString -> a
    decoded parser bytes = either error id (runGetS parser bytes)

-- | Whether a block as stored is of the main chain, and the ids of its
-- transactions at some positions, in the same order: 'Nothing' for a
-- position that the block does not have.
blockTxIds :: ByteString -> [Int] -> Either String (Bool, [Maybe TxHash])
blockTxIds bytes positions = flip runGet bytes $ do
  _height <- getWord32be
  main <- deserialize
  _work <- getInteger
  _header <- deserialize :: Get BlockHeader
  skip 8
  n <- count
  left <- remaining
  when (n > left `div` 32) $ fail "blockTxIds: fewer bytes than transactions"
  hashes <- getBytes (32 * n)
  let at i
        | i < 0 || i >= n = Nothing
        | otherwise = Just (either error id (runGetS deserialize (B.take 32 (B.drop (32 * i) hashes))))
  return (main, map at positions)

-- | A 64-bit count of the store's format, that must fit an 'Int'.
count :: Get Int
count = do
  n <- getWord64be
  unless (n <= fromIntegral (maxBound :: Int)) $ fail "count too large"
  return (fromIntegral n)
