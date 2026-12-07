{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Integration.BlockWriter
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Block files of a made-up chain, written as a node writes them, for the
-- tests and the benchmarks that need a node's folder without a node.
--
-- The store writes no block file: it reads its node's where they are
-- ("Haskoin.Store.BlockFiles"), and no module of the program can create,
-- extend, cut or remove one. A test of the readers of a node's files, or a
-- benchmark of a store over a chain of its own making, still needs such a
-- folder, so it writes one here, in the code of the tests, and the store
-- reads it as it would read a node's.
--
-- The files are those of the nodes, byte for byte: @blkNNNNN.dat@ with a
-- record for each block (the disk magic, the length, the block),
-- @revNNNNN.dat@ with the undo record of each block but the genesis (the
-- magic, the length, the undo data, the checksum), in the undo file of the
-- number of its block file, and on Bitcoin an @xor.dat@ with a key made at
-- random, as Bitcoin Core 28 and later make one, which masks both kinds of
-- file. A block file takes blocks until the next would bring it to the
-- size given ('maxBlockFileSize' as the nodes have it); a block larger
-- than that goes alone into a file.
--
-- It is simple where the store's own writer was careful, since nothing
-- here must survive a crash: it appends, never reserves space ahead, and
-- syncs nothing. A test of a node started again after an unclean stop
-- sends it back to an earlier place ('rewindWriter'), from which it
-- writes over what it wrote after, as the node does. A test of a node in
-- its first download writes blocks as they come, without their undo
-- records, and the undo records later, in the order of the chain
-- ('writeConnected'). The undo data comes from the coins of the chain
-- that it wrote, which it keeps in memory: a block may spend only what an
-- earlier block that it wrote or connected made.
module Haskoin.Store.Integration.BlockWriter
  ( ChainWriter,
    newChainWriter,
    maxBlockFileSize,
    writeChainBlock,
    writeConnected,
    writeRecords,
    WriterPlace,
    writerPlace,
    rewindWriter,
  )
where

import Control.Monad (replicateM, when)
import Data.ByteString qualified as B
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    headerHash,
    nullOutPoint,
    txHash,
  )
import Haskoin.Store.BlockFiles (Kind (..), fileName)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.NodeFilesWriter
  ( CoinChanges (..),
    blockRecordBytes,
    undoFromChanges,
    undoRecordBytes,
  )
import Haskoin.Store.NodeFiles
  ( Place (..),
    XorKey,
    diskMagic,
    unmask,
    xorKey,
  )
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import System.Directory (createDirectoryIfMissing, doesFileExist, getFileSize)
import System.FilePath ((</>))
import System.IO (IOMode (..), SeekMode (..), hSeek, withBinaryFile)
import System.Random (randomIO)

-- | The largest block file of the nodes, 128 MiB (@MAX_BLOCKFILE_SIZE@).
maxBlockFileSize :: Int
maxBlockFileSize = 128 * 1024 * 1024

-- | A folder of block files that a test fills, block by block.
data ChainWriter = ChainWriter
  { folder :: !FilePath,
    net :: !Network,
    magic :: !Word32,
    key :: !XorKey,
    maxSize :: !Int,
    state :: !(IORef Written)
  }

-- | Where the next records go, and the coins after each block written, so
-- that a block of a branch spends what its parent left.
data Written = Written
  { current :: !Int,
    blockSize :: !Int,
    undoSize :: !Int,
    views :: !(HashMap BlockHash (HashMap OutPoint Utxo))
  }

-- | A new folder of block files of a network, made if missing, whose block
-- files take no record that would bring them to the size given.
newChainWriter :: Network -> FilePath -> Int -> IO ChainWriter
newChainWriter net folder maxSize = do
  magic <- maybe (fail ("No disk magic for network " <> net.name)) return (diskMagic net)
  createDirectoryIfMissing True folder
  key <- either fail return . xorKey =<< case net.chain of
    -- no xor.dat: the key of zeros, which masks nothing
    BitcoinCash -> return (B.replicate 8 0)
    Bitcoin -> do
      bytes <- B.pack <$> replicateM 8 randomIO
      B.writeFile (folder </> "xor.dat") bytes
      return bytes
  state <- newIORef Written {current = 0, blockSize = 0, undoSize = 0, views = HashMap.empty}
  return ChainWriter {folder, net, magic, key, maxSize, state}

-- | Write a block of a height, and its undo record but for the genesis
-- block, and give their places, as a node's block index would. The block
-- spends coins that its parent, written before, left, or that it makes
-- itself; a block of another branch spends what its own parent left.
writeChainBlock :: ChainWriter -> BlockHeight -> Block -> IO BlockFileVal
writeChainBlock w height block = writeRecords w block =<< connect w height block

-- | Write the undo record of a block written before without one
-- ('writeRecords' with no undo data), at the end of the undo file of its
-- block file, and give its place: what a node does when it connects a
-- block that it stored earlier. In its first download a node stores the
-- blocks as they come, out of their order, and connects them in their
-- order, so the undo records of a file are not in the order of its blocks.
-- The block spends what its parent, connected before, left.
writeConnected :: ChainWriter -> Int -> BlockHeight -> Block -> IO Place
writeConnected w number height block =
  connect w height block >>= \case
    Nothing -> fail "The genesis block has no undo record"
    Just undo -> do
      s <- readIORef w.state
      let path = w.folder </> fileName UndoFile number
          bytes = undoRecordBytes w.magic block.header.prev undo
      at <-
        if number == s.current
          then return s.undoSize
          else doesFileExist path >>= \case
            True -> fromIntegral <$> getFileSize path
            False -> return 0
      writeBytes w UndoFile number at bytes
      when (number == s.current) $ writeIORef w.state s {undoSize = at + B.length bytes}
      return Place {file = number, offset = at + 8, size = B.length bytes - 8 - 32}

-- | The undo data of a block of a height, from the coins that its parent
-- left, none for the genesis block, with the coins after the block kept
-- for its children.
connect :: ChainWriter -> BlockHeight -> Block -> IO (Maybe [[Utxo]])
connect w height block = do
  s <- readIORef w.state
  let before = HashMap.findWithDefault HashMap.empty block.header.prev s.views
      spent =
        [ (i.outpoint, coin)
        | t <- block.txs,
          not (isCoinBase t),
          i <- t.inputs,
          Just coin <- [HashMap.lookup i.outpoint before]
        ]
  undo <-
    if height == 0
      then return Nothing
      else case undoFromChanges height block (CoinChanges spent []) of
        Left (k, j) -> fail ("No coin for input " <> show j <> " of transaction " <> show k <> " of the block")
        Right u -> return (Just u)
  let made =
        HashMap.fromList
          [ (OutPoint (txHash t) n, Utxo {output = o, height, coinbase = isCoinBase t})
          | height > 0,
            t <- block.txs,
            (n, o) <- zip [0 ..] t.outputs
          ]
      gone = [i.outpoint | t <- block.txs, not (isCoinBase t), i <- t.inputs]
      after = foldr HashMap.delete (HashMap.union made before) gone
  modifyIORef' w.state (\s' -> s' {views = HashMap.insert (headerHash block.header) after s'.views})
  return undo

-- | Write a block and the undo data given, if any, and give their places:
-- for a test of the records themselves, whose undo data need not be that
-- of a chain. The coins of 'writeChainBlock' do not change.
writeRecords :: ChainWriter -> Block -> Maybe [[Utxo]] -> IO BlockFileVal
writeRecords w block undo = do
  s0 <- readIORef w.state
  let record = blockRecordBytes w.magic block
      roll = s0.blockSize > 0 && s0.blockSize + B.length record >= w.maxSize
      s1 = if roll then s0 {current = s0.current + 1, blockSize = 0, undoSize = 0} else s0
  append BlockFile s1.current s1.blockSize record
  let blockPlace = Place {file = s1.current, offset = s1.blockSize + 8, size = B.length record - 8}
  undoPlace <- case undo of
    Nothing -> return Nothing
    Just u -> do
      let bytes = undoRecordBytes w.magic block.header.prev u
      append UndoFile s1.current s1.undoSize bytes
      return (Just Place {file = s1.current, offset = s1.undoSize + 8, size = B.length bytes - 8 - 32})
  writeIORef w.state $
    s1
      { blockSize = s1.blockSize + B.length record,
        undoSize = s1.undoSize + maybe 0 (\p -> p.size + 8 + 32) undoPlace
      }
  return BlockFileVal {block = blockPlace, undo = undoPlace}
  where
    append = writeBytes w

-- | Bytes written in a file of the folder at an offset, masked.
writeBytes :: ChainWriter -> Kind -> Int -> Int -> B.ByteString -> IO ()
writeBytes w kind n at bytes = do
  let path = w.folder </> fileName kind n
  withBinaryFile path (if at == 0 then WriteMode else ReadWriteMode) $ \h -> do
    when (at > 0) (hSeek h AbsoluteSeek (fromIntegral at))
    B.hPut h (unmask w.key at bytes)

-- | Where the next records go: the block file, and the offsets in it and
-- in its undo file.
data WriterPlace = WriterPlace !Int !Int !Int
  deriving (Eq, Show)

-- | Where the next records go now.
writerPlace :: ChainWriter -> IO WriterPlace
writerPlace w = (\s -> WriterPlace s.current s.blockSize s.undoSize) <$> readIORef w.state

-- | Write the next records at a place where the writer was before, over
-- what it wrote after, and leave the bytes after them as they are: what a
-- node started again after an unclean stop does, from where its last
-- flush left its files (@FindBlockPos@ of both nodes). The coins of the
-- blocks written stay known.
rewindWriter :: ChainWriter -> WriterPlace -> IO ()
rewindWriter w (WriterPlace current blockSize undoSize) =
  modifyIORef' w.state (\s -> s {current, blockSize, undoSize})

-- | @CTransaction::IsCoinBase@ of both nodes.
isCoinBase :: Tx -> Bool
isCoinBase t = case t.inputs of
  [i] -> i.outpoint == nullOutPoint
  _ -> False
