{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.TipLayer.Start
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A store takes over from a bootstrap: the first batch of a database that
-- a bootstrap filled and that no store has started on yet.
--
-- = The problem
--
-- A bootstrap ("Haskoin.Store.Bootstrap") leaves the settled files up to
-- its end height, the unspent outputs after that block and the place of
-- every block of the files in the database, and a file that says so, the
-- hand-over. It writes no best block: the database is not one that the
-- import of a block can go on from. A store that starts on it without
-- more would import the genesis block and sync the chain again.
--
-- = The design
--
-- 'takeOver' runs in the batch that otherwise imports the genesis block.
-- When the database has no best block and the folder of the settled
-- files has a hand-over, it writes what the import of the next block
-- reads of its parent, and nothing of the history:
--
-- * the best block: the block of the end height;
-- * the record of that block, a t'BlockData', which the store reads to
--   know its own height, made from the table of blocks of the settled
--   files and from the block itself in the block files;
-- * the fold height and generation 0 of the settled files
--   (under t'SettledKey').
--
-- The next block is then imported as any other, from the node
-- ("Haskoin.Store.Follower"): every output that it spends is among the
-- unspent outputs, and nothing else of an earlier block is read
-- (@docs\/tip-layer.md@). The store keeps no state of the rules of the
-- chain: the node judges the blocks.
--
-- All of it is one batch, so a store that stops during the take-over has
-- a database with no best block, and takes over again.
module Haskoin.Store.TipLayer.Start
  ( TakeOverFailed (..),
    takeOver,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (unless)
import Data.ByteString qualified as B
import Data.Serialize (decode)
import Database.RocksDB.Query (insertOp)
import Haskoin
  ( Block (..),
    BlockHeight,
    Network (..),
    Tx (..),
    TxOut (..),
    blockHashToHex,
    computeSubsidy,
    headerHash,
    txHash,
  )
import Haskoin.Store.Bootstrap (HandOver (..), readHandOver)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.BlockIndex (getRawBlock)
import Haskoin.Store.Database.Types (SettledKey (..), SettledVal (..))
import Haskoin.Store.Database.Writer
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), blockAt, blocksTable)
import Haskoin.Store.NodeFiles (Place (..))
import System.FilePath ((</>))

-- | Why a store could not take over from the bootstrap of its folder. The
-- store does not start: it would otherwise sync the whole chain into a
-- database that holds the unspent outputs of the end height.
newtype TakeOverFailed = TakeOverFailed String
  deriving (Eq, Show)

instance Exception TakeOverFailed

-- | Take over from the bootstrap of a folder of settled files, if the
-- database has no best block and the folder has a hand-over: see the head
-- of the module. Gives the generation that the database names from then
-- on, or 'Nothing' when there was nothing to take over. Throws
-- t'TakeOverFailed' for a hand-over that cannot be followed.
takeOver :: Writer -> FilePath -> IO (Maybe SettledVal)
takeOver wr settled =
  getBestBlock wr >>= \case
    Just _ -> return Nothing
    Nothing ->
      readHandOver settled >>= \case
        Nothing -> return Nothing
        Just h -> Just <$> from h
  where
    net = writerNet wr
    r = writerReader wr
    failed = throwIO . TakeOverFailed
    from h = do
      unless (h.network == net.name) . failed $
        "the hand-over is of network " <> h.network <> ", and the store of " <> net.name
      table <- B.readFile (settled </> "blocks.dat")
      blocks <- either failed return (blocksTable (fromIntegral h.height + 1) table)
      entry <- maybe (failed "the table of blocks does not hold the end height") return (blockAt blocks h.height)
      unless (headerHash entry.header == h.hash) $
        failed "the block of the end height is not the one of the table of blocks"
      raw <-
        getRawBlock r h.hash
          >>= maybe (failed ("the block files do not hold block " <> show (blockHashToHex h.hash))) return
      block <- either (failed . ("the block of the end height: " <>)) return (decode raw)
      let val = SettledVal {generation = 0, height = h.height, hash = h.hash}
      setBest wr h.hash
      insertBlock wr (blockData net h.height entry block)
      setBlocksAtHeight wr [h.hash] h.height
      writeRaw wr (insertOp SettledKey val)
      return val

-- | The record of the block of the end height, as its import would have
-- written it.
blockData :: Network -> BlockHeight -> BlockEntry -> Block -> BlockData
blockData net height entry block =
  BlockData
    { height,
      main = True,
      work = entry.work,
      header = entry.header,
      size = fromIntegral entry.block.size,
      txs = map txHash block.txs,
      weight = if net.segWit then entry.weight else 0,
      subsidy = computeSubsidy net height,
      fee = entry.fees,
      outputs = sum [o.value | tx <- drop 1 block.txs, o <- tx.outputs]
    }
