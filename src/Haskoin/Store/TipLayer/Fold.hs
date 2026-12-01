{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.TipLayer.Fold
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The part of a fold that the database sees: one batch that takes the
-- oldest blocks of the tip layer out of the database and names the next
-- generation of the settled files (@docs\/tip-layer.md@, "The fold").
--
-- = The problem
--
-- A fold moves blocks from the database to the settled files. Both have
-- to change at one moment for every reader, and for a store that stops
-- in the middle: a block in both is counted twice in a balance, and a
-- block in neither is lost.
--
-- = The design
--
-- The files of the next generation are written first, beside those of
-- the current one ("Haskoin.Store.Settled.Fold"). Then 'foldDatabase'
-- changes the database in the one batch of its t'Writer':
--
-- * the records of the folded blocks, of their transactions, of their
--   entries in the histories and among the unspent outputs of the
--   addresses, the spenders of the outputs that they spend and where
--   those were made, are deleted;
-- * each balance is read, gets the negation of what the folded blocks
--   added to it, and is written whole, or deleted when it comes to
--   nothing. The store has one writer, so the balance read is the one
--   that the batch replaces;
-- * t'SettledKey' names the next generation and its fold height.
--
-- The batch is all or nothing, and the generation that the database
-- names is the one whose files go with its other keys: before the batch
-- the old generation with every tip key, after it the new one without
-- them. It is 'Haskoin.Store.TipLayer.Rules.foldTo' on the database, and
-- leaves the database of a store that took over at the new fold height:
-- tested in "Haskoin.Store.TipLayer.LogicSpec".
--
-- The unspent outputs and the tokens are not touched.
module Haskoin.Store.TipLayer.Fold
  ( FoldFailed (..),
    foldDepth,
    foldEvery,
    foldDue,
    foldedBlocks,
    foldDatabase,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (forM, forM_, unless, when)
import Data.Default (def)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Database.RocksDB.Query (deleteOpCF, insertOp)
import Haskoin
  ( Address,
    BlockHeight,
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    eitherToMaybe,
    headerHash,
    nullOutPoint,
    scriptToAddressBS,
  )
import Haskoin.Store.Data (BlockData (..), Prev (..), TxData (..), TxRef (..), Unspent (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), heightCF)
import Haskoin.Store.Database.Types
  ( BalVal (..),
    HeightKey (..),
    SettledKey (..),
    SettledVal (..),
    addBalVal,
    balanceToVal,
    valToBalance,
  )
import Haskoin.Store.Database.Writer
import Haskoin.Store.TipLayer.Rules (Delta, isNoDelta, negateDelta)

-- | Why a fold cannot be made. Nothing was written.
data FoldFailed
  = -- | the database names no settled files: it holds the whole chain
    NoSettledFiles
  | -- | the new fold height is not above the current one, or is above
    -- the best block
    FoldHeightWrong !BlockHeight !BlockHeight
  | -- | the database lacks a record of a block or of a transaction of the
    -- tip layer at this height
    TipRecordMissing !BlockHeight
  deriving (Eq, Show)

instance Exception FoldFailed

-- | How many blocks the tip layer always keeps: a reorganisation up to
-- this deep is a revert of blocks of the database.
foldDepth :: BlockHeight
foldDepth = 1000

-- | How many blocks a fold moves: about a day of Bitcoin.
foldEvery :: BlockHeight
foldEvery = 144

-- | The new fold height, when a fold is due: when the lower of the best
-- block of the store and the tip of its fleet is a fold depth and a fold
-- above the fold height. So no block that a fold moves is one that a
-- view can be of, and the tip layer holds between a fold depth and a
-- fold depth and a fold of blocks.
foldDue :: BlockHeight -> BlockHeight -> BlockHeight -> BlockHeight -> BlockHeight -> Maybe BlockHeight
foldDue depth every foldHeight own fleet
  | every > 0 && min own fleet >= foldHeight + depth + every = Just (foldHeight + every)
  | otherwise = Nothing

-- | The blocks that a fold to a height moves, lowest first: those of the
-- chain of the store above the fold height, up to the new one.
foldedBlocks :: Writer -> BlockHeight -> IO [BlockData]
foldedBlocks wr newFold = do
  old <- Q.getSettled (writerReader wr) >>= maybe (throwIO NoSettledFiles) return
  best <- getBestBlock wr >>= maybe (return Nothing) (getBlock wr)
  unless (newFold > old.height && maybe False (\b -> newFold <= b.height) best) $
    throwIO (FoldHeightWrong old.height newFold)
  forM [old.height + 1 .. newFold] $ \h -> do
    candidates <- getBlocksAtHeight wr h >>= mapM (getBlock wr)
    case [bd | Just bd <- candidates, bd.main] of
      [bd] -> return bd
      _ -> throwIO (TipRecordMissing h)

-- | The batch of a fold to the block of a height, which becomes the last
-- block of the settled files of the generation after the current one:
-- see the head of the module. The files of that generation must be on
-- the drive, whole, before the batch is written. Gives what the database
-- names from then on.
foldDatabase :: Writer -> BlockHeight -> IO SettledVal
foldDatabase wr newFold = do
  let r = writerReader wr
      net = writerNet wr
      -- a fold reads each record once: nothing of it is worth keeping
      once = withoutReadCache wr
      addressOf script = eitherToMaybe (scriptToAddressBS net script)
  old <- Q.getSettled r >>= maybe (throwIO NoSettledFiles) return
  blocks <- foldedBlocks wr newFold
  top <- maybe (throwIO (TipRecordMissing newFold)) return (lastOf blocks)
  added <- newIORef (Map.empty :: Map.Map Address Delta)
  let add a d = modifyIORef' added (Map.insertWith addBalVal a d)
  forM_ blocks $ \bd -> forM_ bd.txs $ \h -> do
    td <- getTxData once h >>= maybe (throwIO (TipRecordMissing bd.height)) return
    when td.deleted (throwIO (TipRecordMissing bd.height))
    let prevs = IntMap.elems td.prevs
        touched =
          Set.toList . Set.fromList $
            [a | pv <- prevs, Just a <- [addressOf pv.script]]
              <> [a | o <- td.tx.outputs, Just a <- [addressOf o.script]]
    deleteTxData wr h
    forM_ touched $ \a -> do
      deleteAddrTx wr a TxRef {block = td.block, txid = h}
      add a BalVal {confirmed = 0, unconfirmed = 0, utxo = 0, txs = 1, received = 0}
    forM_ (zip [0 ..] td.tx.outputs) $ \(i, o) -> forM_ (addressOf o.script) $ \a -> do
      let u = Unspent {block = td.block, outpoint = OutPoint h i, value = o.value, script = o.script, address = Just a}
      -- still there unless a tip block spent the output
      deleteAddrUnspent wr a u
      add a BalVal {confirmed = o.value, unconfirmed = 0, utxo = 1, txs = 0, received = o.value}
    forM_ (zip [0 ..] (filter (/= nullOutPoint) (map (.outpoint) td.tx.inputs))) $ \(i, p) -> do
      -- the settled files have the spender from now on
      deleteSpender wr p
      deleteSpent wr p
      forM_ (IntMap.lookup i td.prevs) $ \pv -> forM_ (addressOf pv.script) $ \a ->
        add a BalVal {confirmed = negate pv.value, unconfirmed = 0, utxo = negate 1, txs = 0, received = 0}
  -- each balance less what the folded blocks added: a difference since
  -- the new fold height
  deltas <- readIORef added
  forM_ (Map.toList deltas) $ \(a, d) -> do
    current <- maybe def balanceToVal <$> getBalance once a
    let after = addBalVal current (negateDelta d)
    if isNoDelta after then deleteBalance wr a else setBalance wr (valToBalance a after)
  -- the records of the blocks below the new fold height, with those that
  -- a reorganisation left at their heights
  forM_ [old.height .. newFold - 1] $ \h -> do
    getBlocksAtHeight wr h >>= mapM_ (deleteBlock wr)
    writeRaw wr (deleteOpCF (heightCF r.db) (HeightKey h))
  let new = SettledVal {generation = old.generation + 1, height = newFold, hash = headerHash top.header}
  writeRaw wr (insertOp SettledKey new)
  return new
  where
    lastOf xs = case reverse xs of
      x : _ -> Just x
      [] -> Nothing
