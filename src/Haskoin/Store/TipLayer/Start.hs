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
--   (under t'SettledKey');
-- * the state that the rules carry after that block
--   ("Haskoin.Store.Validate.State"): nothing on Bitcoin, and on Bitcoin
--   Cash the state of the adaptive block size limit, worked out from the
--   size of every settled block since the last state that haskoin-core
--   knows;
-- * the running hash of the unspent outputs after that block, if the
--   bootstrap left it ('coinHashPath'), for a store that carries it.
--
-- The next block is then imported as any other
-- ('Haskoin.Store.Logic.acceptBlock'): every output that it spends is
-- among the unspent outputs, and nothing else of an earlier block is
-- read (@docs\/tip-layer.md@).
--
-- All of it is one batch, so a store that stops during the take-over has
-- a database with no best block, and takes over again.
module Haskoin.Store.TipLayer.Start
  ( TakeOverFailed (..),
    takeOver,
    coinHashPath,
    settledChainState,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (forM_, unless)
import Data.ByteString qualified as B
import Data.Serialize (decode)
import Database.RocksDB.Query (insertOp)
import Haskoin
  ( Block (..),
    BlockHeight,
    ChainFamily (..),
    Network (..),
    Tx (..),
    TxOut (..),
    blockHashToHex,
    computeSubsidy,
    headerHash,
    txHash,
  )
import Haskoin.Store.Bootstrap (HandOver (..), coinHashPath, readHandOver)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.BlockIndex (getRawBlock)
import Haskoin.Store.Database.Types (SettledKey (..), SettledVal (..))
import Haskoin.Store.Database.Writer
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blocksTable)
import Haskoin.Store.Validate.State (chainStateOp, coinHashOp)
import Haskoin.Validation
  ( ChainState,
    anchorHeight,
    anchorParentHeight,
    anchorState,
    chainStateAbla,
    chainStateFromAbla,
    genesisState,
  )
import Haskoin.Validation.BitcoinCashNode.Abla (blockAblaState)
import Haskoin.Validation.NodeFiles (Place (..))
import System.Directory (doesFileExist)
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
      state <- either failed return (settledChainState net blocks h.height)
      let val = SettledVal {generation = 0, height = h.height, hash = h.hash}
      setBest wr h.hash
      insertBlock wr (blockData net h.height entry block)
      setBlocksAtHeight wr [h.hash] h.height
      writeRaw wr (insertOp SettledKey val)
      writeRaw wr (chainStateOp h.hash state)
      there <- doesFileExist (coinHashPath settled)
      forM_ [() | there] $ \() -> B.readFile (coinHashPath settled) >>= writeRaw wr . coinHashOp h.hash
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

-- | The state that the rules carry after a settled block, from the table
-- of blocks. On Bitcoin there is none. On Bitcoin Cash it is the state of
-- the adaptive block size limit: the state after the genesis block, or
-- the one that haskoin-core knows at the parent of the anchor of the
-- network, carried up with the size of each block, as the node does when
-- it connects them
-- ('Haskoin.Store.Validate.State.recoverChainState' does the same from
-- the records of the database, which a bootstrap does not write).
settledChainState :: Network -> Blocks -> BlockHeight -> Either String ChainState
settledChainState net blocks height
  | net.chain /= BitcoinCash = Right (chainStateFromAbla Nothing)
  | anchorHeight net > 0 && height >= anchorParentHeight net = case anchorState net of
      Just st -> up st (anchorParentHeight net + 1)
      Nothing -> Left "the state of the size limit at the anchor of this network is not known"
  | anchorHeight net > 0 = Left "the end height is below the anchor of this network"
  | otherwise = up (genesisState net) 1
  where
    up st first = chainStateFromAbla <$> go (chainStateAbla st) first
    go abla h
      | h > height = Right abla
      | otherwise = case blockAt blocks h of
          Nothing -> Left ("the table of blocks does not hold height " <> show h)
          Just entry -> go (blockAblaState net h abla (fromIntegral entry.block.size)) (h + 1)
