-- |
-- Module      : Haskoin.Store.Bootstrap.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a bootstrap writes of the blocks and their transactions: the
-- arrays @blocks@ and @txs@ of the folder, and the records of the
-- index of the ids ("Haskoin.Store.Database.Schema"), with the encoders
-- that the import of a block uses.
--
-- What the scan learns of a block, its t'BlockFacts', waits in a file of
-- each chunk of the scan, since the ids of every transaction of the chain
-- do not fit in memory. A record of an array has the place of its number,
-- so the chunks are written by several threads, in no order. The records
-- of the index are written in the order of the chunks, so that the same
-- chain always gives the same file.
module Haskoin.Store.Bootstrap.Blocks
  ( BlockFacts (..),
    putFacts,

    -- * The arrays
    BlockArrays (..),
    blockArrays,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM, forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCString, unsafeUseAsCStringLen)
import Data.Bytewise (Get, Put, encode, getBE, getByteString, putBE, putByteString, runGet)
import Data.Bytewise qualified as S
import Data.Functor.Identity (runIdentity)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (castPtr, plusPtr)
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, KnownNetwork, Network, blockSubsidy, fasterBlocksHeight)
import Haskoin.Store.BlockNode (headerWork)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Database.Records
  ( BlockRecord (..),
    blockRecordSize,
    encodeBlockRecord,
    pokeTxidKey,
    txNumber32,
    txPlaceSize,
    txRecordSize,
  )
import Haskoin.Store.Database.Schema (txidKeySize)
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..))
import Haskoin.Store.Settled.Build.Drive (withFd, withMemory, writeAt)
import Haskoin.Store.Settled.Build.Numbers (pokeBE32)
import Haskoin.Store.Settled.Build.Tasks (giveRoom, inOrder, newRoom, takeRoom)
import System.Directory (getFileSize)
import System.IO (IOMode (WriteMode), withBinaryFile)
import System.Posix.IO (OpenMode (WriteOnly))

-- | What the scan learns of a block, for its rows.
data BlockFacts = BlockFacts
  { hash :: !BlockHash,
    height :: !BlockHeight,
    -- | bytes of the block, with its witnesses, and its weight (BIP 141;
    -- 0 on a network without witnesses, as the import writes it)
    size :: !Word32,
    weight :: !Word32,
    -- | the sum of the outputs of its transactions but the coinbase, and
    -- of their fees
    outputs :: !Word64,
    fee :: !Word64,
    -- | the ids of its transactions, in its order, 32 bytes each
    txids :: !ByteString,
    -- | the places of its transactions, 12 bytes each: the ends of their
    -- records in the array @txs@, after the ids
    -- ('Haskoin.Store.Database.Records.TxRecord')
    places :: !ByteString
  }
  deriving (Eq, Show)

-- | The facts of a block in the file of a chunk of the scan: their size,
-- then their fields, all numbers most significant first.
putFacts :: BlockFacts -> Put ()
putFacts f = do
  putBE @Word32 (fromIntegral (32 + 4 + 4 + 4 + 8 + 8 + 4 + B.length f.txids + B.length f.places))
  putByteString (encode f.hash)
  putBE f.height
  putBE f.size
  putBE f.weight
  putBE f.outputs
  putBE f.fee
  putBE @Word32 (fromIntegral (B.length f.txids `div` 32))
  putByteString f.txids
  putByteString f.places

getFacts :: Get BlockFacts
getFacts = do
  hash <- S.get
  height <- getBE @Word32
  size <- getBE @Word32
  weight <- getBE @Word32
  outputs <- getBE @Word64
  fee <- getBE @Word64
  count <- fromIntegral <$> getBE @Word32
  txids <- getByteString (32 * count)
  places <- getByteString (txPlaceSize * count)
  pure BlockFacts {hash, height, size, weight, outputs, fee, txids, places}

-- | The files of a sediment folder that the blocks fill: the arrays
-- @blocks@ and @txs@ ("Haskoin.Store.Database.Schema"), and a file
-- of the records of the index @txids@ (key, then payload) that
-- @Sediment.Build.addIndex@ takes.
data BlockArrays = BlockArrays
  { blocks :: !FilePath,
    txs :: !FilePath,
    txids :: !FilePath
  }

-- | Writes the arrays of the blocks and the records of @txids@ from the
-- facts of the chain, in any order: each record at the place of its
-- number, as 'Haskoin.Store.Database.Step.blockStep' appends it. The
-- genesis block has its places in the node's files, as a step of it
-- has. Takes the number of the first output of each height, then the
-- count of outputs. Throws t'FileError' for facts of a block that is not
-- the chain's, or a block that has none.
--
-- This count of threads takes a file of facts each, as far as this memory
-- in bytes holds them. The records of @txids@ are in the order of the
-- files, whatever the threads do.
blockArrays ::
  (KnownNetwork n) =>
  Int ->
  Int ->
  Network n ->
  BlockArrays ->
  V.Vector ChainBlock ->
  VS.Vector Word64 ->
  [FilePath] ->
  IO ()
blockArrays threads memory net files chain firstOutputs factFiles = do
  seen <- newIORef (0 :: Int)
  room <- newRoom memory
  sized <- forM factFiles $ \path -> do
    bytes <- fromIntegral <$> getFileSize path
    -- the file, then its records of txids, a quarter of it, and the
    -- records of txs of one of its blocks
    pure (path, min memory (2 * bytes))
  forM_ [files.blocks, files.txs] (`B.writeFile` B.empty)
  withBinaryFile files.txids WriteMode $ \txids ->
    inOrder
      threads
      sized
      (takeRoom room . snd)
      (\(path, share) -> (share,) <$> arraysOf path)
      ( \(share, records) -> do
          mapM_ (B.hPut txids) records
          modifyIORef' seen (+ length records)
          giveRoom room share
      )
  done <- readIORef seen
  unless (done == V.length chain) $
    throwIO (FileError files.blocks ("facts of " <> show done <> " blocks, for a chain of " <> show (V.length chain)))
  where
    works = V.postscanl' (\w b -> w + headerWork b.block.header) 0 chain
    firsts = V.prescanl' (\n b -> n + fromIntegral b.block.txCount) (0 :: Word64) chain
    subsidyAt = chainSubsidy net chain
    -- Writes the records of the blocks of a file, and gives those of
    -- @txids@, for each block
    arraysOf path = withFd files.blocks WriteOnly $ \blocks -> withFd files.txs WriteOnly $ \txs -> do
      bytes <- B.readFile path
      forM (factsIn path bytes) $ \f -> do
        b <-
          maybe
            (throwIO (FileError path "a block of the facts is not in the chain"))
            pure
            (chain V.!? fromIntegral f.height)
        unless (b.block.hash == f.hash) $ throwIO (FileError path "a block of the facts is not that of its height")
        let h = fromIntegral f.height
            first = firsts V.! h
            count = B.length f.txids `div` 32
        unless (B.length f.places == txPlaceSize * count && count == b.block.txCount) $
          throwIO (FileError path "the facts of a block do not have its transactions")
        unsafeUseAsCStringLen (encodeBlockRecord (record b f)) $ \(from, size) ->
          writeAt files.blocks blocks (h * blockRecordSize) (castPtr from) size
        withMemory (count * txRecordSize) $ \to -> do
          txRecords f count to
          writeAt files.txs txs (fromIntegral first * txRecordSize) to (count * txRecordSize)
        -- the numbers of the block all fit when its last one does
        _ <- either (throwIO . FileError path) pure (txNumber32 (first + fromIntegral (max 1 count) - 1))
        idRecords f (fromIntegral first) count
    -- the records of txs of a block: each id, then its place
    txRecords f count to =
      unsafeUseAsCString f.txids $ \ids -> unsafeUseAsCString f.places $ \places ->
        forM_ [0 .. count - 1] $ \i -> do
          let at = to `plusPtr` (i * txRecordSize)
          copyBytes at (castPtr ids `plusPtr` (32 * i)) 32
          copyBytes (at `plusPtr` 32) (castPtr places `plusPtr` (txPlaceSize * i)) txPlaceSize
    -- the records of txids of a block: the key of each id, then its number
    idRecords f first count =
      unsafeUseAsCString f.txids $ \ids ->
        BI.create (count * idRecordSize) $ \to ->
          forM_ [0 .. count - 1] $ \i -> do
            let at = to `plusPtr` (i * idRecordSize)
            pokeTxidKey at (castPtr ids `plusPtr` (32 * i))
            pokeBE32 at txidKeySize (first + fromIntegral i)
    idRecordSize = txidKeySize + 4
    record b f =
      let h = fromIntegral f.height
       in BlockRecord
            { header = b.block.header,
              hash = b.block.hash,
              work = works V.! h,
              size = f.size,
              weight = f.weight,
              count = fromIntegral (B.length f.txids `div` 32),
              first = firsts V.! h,
              firstOutput = firstOutputs VS.! h,
              outputCount = fromIntegral (firstOutputs VS.! (h + 1) - firstOutputs VS.! h),
              outputs = f.outputs,
              fee = f.fee,
              subsidy = subsidyAt f.height,
              block = b.block.place,
              undo = b.undo
            }

-- | The facts of the bytes of a file of facts, in their order.
factsIn :: FilePath -> ByteString -> [BlockFacts]
factsIn path bytes
  | B.null bytes = []
  | B.length bytes < 4 = cut
  | otherwise =
      let size = B.foldl' (\a w -> a * 256 + fromIntegral w) (0 :: Int) (B.take 4 bytes)
          (body, rest) = B.splitAt size (B.drop 4 bytes)
       in if B.length body < size
            then cut
            else either (\e -> error (path <> ": " <> e)) id (runGet getFacts body) : factsIn path rest
  where
    cut = error (path <> ": the facts end inside a record")

-- | The subsidy of the block of each height of a chain, with the height at
-- which Bitcoin Cash switched to one-minute blocks from the times of its
-- headers.
chainSubsidy :: (KnownNetwork n) => Network n -> V.Vector ChainBlock -> BlockHeight -> Word64
chainSubsidy net chain = blockSubsidy net switched
  where
    switched
      | V.null chain = Nothing
      | otherwise =
          runIdentity $
            fasterBlocksHeight
              net
              (\h -> pure (chain V.! fromIntegral h).block.header.timestamp)
              (fromIntegral (V.length chain - 1))
