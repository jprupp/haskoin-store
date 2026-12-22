-- |
-- Module      : Haskoin.Store.Database.Rocks.BlockTable.Sync
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block table ("Haskoin.Store.Database.Rocks.BlockTable") of what a reader
-- sees, made from an older table: the rows that the older one shares with
-- the main chain of the reader are kept, the others read from it. For a
-- new block, that is one row read; after a reorganisation, the rows of the
-- blocks taken back are dropped and those of the new branch read; at the
-- start, every row is read, in batches of one multi-get a column family.
--
-- The reader is a snapshot ("Haskoin.Store.Database.Views"), so the table
-- is the chain of that snapshot and of nothing else: each row is of the
-- block that the snapshot has as main at its height, each row's block is
-- the parent of the next one's, and the last is the snapshot's best block.
-- A database that does not say so contradicts itself: an exception.
module Haskoin.Store.Database.Rocks.BlockTable.Sync
  ( syncTable,
    TableBroken (..),
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (forM, when)
import Haskoin
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Database.Rocks.BlockTable
import Haskoin.Store.Database.Rocks.Query (getBestBlock, getBlockHead, getBlocksAtHeight, retrieveManyCF)
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), blockCF, heightCF)
import Haskoin.Store.Database.Types (BlockFileKey (..), BlockFileVal, BlockKey (..), HeightKey (..), HeightVal (..))

-- | The database of a reader contradicts itself about its main chain.
newtype TableBroken = TableBroken String
  deriving (Eq, Show)

instance Exception TableBroken where
  displayException (TableBroken e) = "The main chain of the database is broken: " <> e

-- | The table of the main chain of a reader up to its best block, from an
-- older table. Empty if the database has no best block.
syncTable :: DatabaseReader n -> BlockTable -> IO BlockTable
syncTable r old =
  getBestBlock r >>= \case
    Nothing -> return emptyTable
    Just best -> do
      tip <- getBlockHead r best >>= maybe (broken ("no head of the best block " <> hex best)) return
      let h = fromIntegral tip.height :: Int
      k <- kept h tip
      rows <- readRows (if k < 0 then Nothing else hashAt old (fromIntegral k)) (k + 1) h
      let table = appendRows rows (truncateTable (k + 1) old)
      when (hashAt table tip.height /= Just best) $
        broken ("the table does not end with the best block " <> hex best)
      return table
  where
    -- the newest height up to which the old table is the main chain: the
    -- best block's own, or its parent's (a new block), or else found
    -- height by height down from there
    kept h tip
      | hashAt old (fromIntegral h) == Just (headerHash tip.header) = return h
      | h > 0, hashAt old (fromIntegral (h - 1)) == Just tip.header.prev = return (h - 1)
      | otherwise = down (min (tableSize old - 1) (h - 1))
    down k
      | k < 0 = return (-1)
      | otherwise = do
          main <- mainAt (fromIntegral k)
          if main == hashAt old (fromIntegral k) then return k else down (k - 1)
    mainAt height = do
      hashes <- getBlocksAtHeight r height
      heads <- forM hashes (\x -> (,) x <$> getBlockHead r x)
      return (case [x | (x, Just b) <- heads, b.main] of x : _ -> Just x; [] -> Nothing)
    -- the rows of the heights from one to another, in batches; the hash
    -- of the block before the first, to check that each is the child of
    -- the one before it
    readRows parent from to
      | from > to = return []
      | otherwise = do
          let upto = min to (from + batch - 1)
          (rows, parent') <- readBatch parent [fromIntegral from .. fromIntegral upto]
          (rows <>) <$> readRows parent' (upto + 1) to
    readBatch parent heights = do
      lists <- retrieveManyCF r (heightCF r.db) (map HeightKey heights)
      let hashes = [(height, maybe [] (\(HeightVal hs) -> hs) l) | (height, l) <- zip heights lists]
          flat = [x | (_, hs) <- hashes, x <- hs]
      heads :: [Maybe BlockHead] <- retrieveManyCF r (blockCF r.db) (map BlockKey flat)
      mains <- forM (regroup hashes (zip flat heads)) $ \(height, found) ->
        case [(x, b) | (x, Just b) <- found, b.main] of
          [(x, b)] -> return (x, b)
          [] -> broken ("no block of the main chain at height " <> show height)
          _ -> broken ("two blocks of the main chain at height " <> show height)
      files :: [Maybe BlockFileVal] <- retrieveManyCF r (blockCF r.db) [BlockFileKey x | (x, _) <- mains]
      rows <- linked parent (zip mains files)
      return (rows, maybe parent (\(x, _) -> Just x) (lastOf mains))
    linked _ [] = return []
    linked parent (((x, b), files) : more) = do
      when (maybe False (/= b.header.prev) parent) $
        broken ("block " <> hex x <> " at height " <> show b.height <> " is not the child of the block before it")
      (Row {hash = x, first = b.first, count = fromIntegral b.count, time = b.header.timestamp, files, slot = b.slot} :)
        <$> linked (Just x) more
    -- the heads read, back in the groups of their heights
    regroup [] _ = []
    regroup ((height, hs) : more) found =
      let (these, rest) = splitAt (length hs) found
       in (height, these) : regroup more rest
    lastOf [] = Nothing
    lastOf xs = Just (last xs)
    batch = 2000
    hex = show . blockHashToHex
    broken = throwIO . TableBroken
