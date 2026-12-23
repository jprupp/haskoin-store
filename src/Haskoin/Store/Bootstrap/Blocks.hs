-- |
-- Module      : Haskoin.Store.Bootstrap.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The rows of the blocks that a bootstrap writes: in the family of the
-- blocks, each block's head (a t'Haskoin.Store.BlockHead.BlockHead') and
-- its places in the node's files; in the family of the heights, the block
-- of each height; in the family of the numbers, the block of the number
-- of each block's first transaction. They are the rows that the import of
-- each block writes ("Haskoin.Store.Database.Rocks.Logic"), made with the same encoders.
-- The ids and places of the transactions go in the records of the file of
-- the slots ("Haskoin.Store.Database.Rocks.TxSlots"), synced before the tables
-- are taken in.
--
-- = Why apart from the large families
--
-- A main network has a million blocks, against billions of rows in the
-- large families ("Haskoin.Store.Bootstrap.Table"): the rows of the blocks
-- are made in Haskell, one by one, and written row by row
-- ('Haskoin.Store.Bootstrap.Table.withTable'). What the scan learns of a
-- block, its t'BlockFacts', waits in a file of each chunk of the scan,
-- since the ids of every transaction of the chain, which the chunks
-- hold, do not fit in memory.
--
-- = The order
--
-- The keys of the family of the blocks start with a byte for each kind,
-- then the hash of the block: the rows
-- of each kind go in the order of their keys, one kind after the other,
-- in one table file each. The facts are
-- found by an index of their places in the files, sorted by hash.
module Haskoin.Store.Bootstrap.Blocks
  ( BlockFacts (..),
    putFacts,
    blockTables,

    -- * Into a sediment folder
    BlockArrays (..),
    blockArrays,
  )
where

import Control.Exception (bracket, throwIO)
import Control.Monad (forM, forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Get, Put, encode, getBE, getByteString, putBE, putByteString, runGet, runPut)
import Data.Bytewise qualified as S
import Data.Functor.Identity (runIdentity)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sortOn)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, KnownNetwork, Network, blockSubsidy, fasterBlocksHeight)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (headerWork)
import Haskoin.Store.Bootstrap.Table (TableError (..), TableOptions, TableWriter, tablePut, withTable)
import Haskoin.Store.Database.Records
  ( BlockRecord (..),
    blockRecordSize,
    encodeBlockRecord,
    encodeTxNumber,
    txNumber32,
    txPlaceSize,
    txRecordSize,
    txidKey,
  )
import Haskoin.Store.Database.Rocks.TxSlots (closeTxSlots, noPlace, openTxSlots, syncSlots, writeRecords)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockKey (..),
    HeightKey (..),
    HeightVal (..),
    NumberKey (..),
    NumberVal (..),
  )
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..))
import System.FilePath ((</>))
import System.IO (Handle, IOMode (..), SeekMode (..), hFileSize, hSeek, withBinaryFile)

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
    -- ('Haskoin.Store.Database.Records.TxRecord'); the first 8 bytes of
    -- each are its record in the file of the slots
    -- ("Haskoin.Store.Database.Rocks.TxSlots")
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

-- | Where the facts of a block are: the file and the offset of their
-- size.
data Found = Found !BlockHash !Int !Integer

-- | Writes the table files of the blocks of a chain, from its blocks of
-- the map of the node's files and the files of the facts of its chunks,
-- and the records of their transactions in the file of the slots given
-- ("Haskoin.Store.Database.Rocks.TxSlots"): the slots of a block are the numbers
-- of its transactions, as if each block had been imported in turn. The
-- chain has each height from 0 once. Gives each table file with the name
-- of its family. Throws a t'TableError' when the facts are not those of
-- the chain.
blockTables ::
  (KnownNetwork n) =>
  Network n ->
  (String -> TableOptions) ->
  -- | the folder of the table files
  FilePath ->
  -- | the file of the slots, of the new database
  FilePath ->
  V.Vector ChainBlock ->
  [FilePath] ->
  IO [(String, FilePath)]
blockTables net options dir slotsPath chain factFiles = bracket (openTxSlots slotsPath) closeTxSlots $ \slots -> do
  index <- sortOn (\(Found h _ _) -> encode h) . concat <$> forM (zip [0 ..] factFiles) indexFile
  unless (length index == V.length chain) $
    throwIO (TableError dir "the facts of the scan are not those of every block of the chain")
  let path kind = dir </> ("blocks-" <> kind <> ".sst")
      -- one file for each kind of key: they share no key, and each goes
      -- in the order of the hashes
      kinds = ["data", "files"]
      table :: String -> (TableWriter -> IO b) -> IO (b, Int)
      table k = withTable (options "block") (path k)
  (((), files), datas) <-
    table "data" $ \datas -> table "files" $ \files ->
      forM_ index $ \found@(Found h _ _) -> do
        f <- readFacts found
        b <-
          maybe (throwIO (TableError dir "a block of the facts is not in the chain")) pure $
            chain V.!? fromIntegral f.height
        unless (b.block.hash == h) $ throwIO (TableError dir "a block of the facts is not that of its height")
        tablePut datas (encode (BlockKey h)) (encode (blockHead b f))
        -- the import of the genesis block records no place
        let genesis = b.block.height == 0
        writeRecords slots (firsts V.! fromIntegral f.height) (records genesis f)
        unless genesis $
          tablePut files (encode (BlockFileKey h)) (encode BlockFileVal {block = b.block.place, undo = b.undo})
  let counts = [datas, files]
  (_, heightRows) <- withTable (options "height") (path "heights") $ \t ->
    V.forM_ chain $ \b -> tablePut t (encode (HeightKey b.block.height)) (encode (HeightVal [b.block.hash]))
  -- the newest block first, the order of the keys, which turn the number
  (_, numberRows) <- withTable (options "number") (path "numbers") $ \t ->
    forM_ (reverse (V.toList chain)) $ \b ->
      tablePut
        t
        (encode (NumberKey (firsts V.! fromIntegral b.block.height)))
        (encode NumberVal {height = b.block.height, hash = b.block.hash, slot = firsts V.! fromIntegral b.block.height})
  -- the records on the drive before the tables that name them are taken
  -- in and the mark of the bootstrap goes: after that, nothing builds the
  -- file again, and a short file or one with holes would stop the store
  -- or give wrong ids
  syncSlots slots
  pure $
    [("block", path k) | (k, n) <- zip kinds counts, n > 0]
      <> [("height", path "heights") | heightRows > 0]
      <> [("number", path "numbers") | numberRows > 0]
  where
    -- the work of each block of the chain, up to it
    works = V.postscanl' (\w b -> w + headerWork b.block.header) 0 chain
    -- the number of the first transaction of each block of the chain: how
    -- many transactions the blocks before it have
    firsts = V.prescanl' (\n b -> n + fromIntegral b.block.txCount) (0 :: Word64) chain
    -- the height at which the chain switched to blocks of one minute, on
    -- Bitcoin Cash, from the times of its headers: that of the import of
    -- each block, which reads the chain up to the block before it, since
    -- no block before that height has switched
    switched
      | V.null chain = Nothing
      | otherwise =
          runIdentity $
            fasterBlocksHeight net (\h -> pure (timeAt h)) (fromIntegral (V.length chain - 1))
    timeAt :: BlockHeight -> Word32
    timeAt h = (chain V.! fromIntegral h).block.header.timestamp
    blockHead b f =
      BlockHead
        { height = f.height,
          main = True,
          work = works V.! fromIntegral f.height,
          header = b.block.header,
          size = f.size,
          weight = f.weight,
          count = B.length f.txids `div` 32,
          first = firsts V.! fromIntegral f.height,
          slot = firsts V.! fromIntegral f.height,
          outputs = f.outputs,
          fee = f.fee,
          subsidy = blockSubsidy net switched f.height
        }
    -- the records of the transactions of a block: the place of each and
    -- its id, as they come in the facts
    records genesis f =
      B.concat
        [ (if genesis then noPlaceBytes else B.take 8 (B.drop (txPlaceSize * i) f.places)) <> B.take 32 (B.drop (32 * i) f.txids)
        | i <- [0 .. B.length f.txids `div` 32 - 1]
        ]
    noPlaceBytes = runPut (putBE (fst noPlace) >> putBE (snd noPlace))
    readFacts (Found _ file offset) =
      withBinaryFile (factFiles !! file) ReadMode $ \h -> do
        hSeek h AbsoluteSeek offset
        size <- either fail pure . runGet (getBE @Word32) =<< B.hGet h 4
        bytes <- B.hGet h (fromIntegral size)
        either fail pure (runGet getFacts bytes)

-- | The places of the facts of a file, read by their sizes.
indexFile :: (Int, FilePath) -> IO [Found]
indexFile (number, path) =
  withBinaryFile path ReadMode $ \h -> do
    total <- hFileSize h
    let go offset acc
          | offset >= total = pure (reverse acc)
          | otherwise = do
              hSeek h AbsoluteSeek offset
              header <- B.hGet h 36
              (size, hash) <- either fail pure (runGet ((,) <$> getBE @Word32 <*> S.get) header)
              go (offset + 4 + fromIntegral size) (Found hash number offset : acc)
    go 0 []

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
-- count of outputs. Throws t'TableError' for facts of a block that is not
-- the chain's, or a block that has none.
blockArrays :: (KnownNetwork n) => Network n -> BlockArrays -> V.Vector ChainBlock -> VS.Vector Word64 -> [FilePath] -> IO ()
blockArrays net files chain firstOutputs factFiles = do
  seen <- newIORef (0 :: Int)
  withBinaryFile files.blocks ReadWriteMode $ \blocks ->
    withBinaryFile files.txs ReadWriteMode $ \txs ->
      withBinaryFile files.txids WriteMode $ \txids ->
        forM_ factFiles $ \path -> do
          bytes <- B.readFile path
          forM_ (factsIn path bytes) $ \f -> do
            b <- maybe (throwIO (TableError path "a block of the facts is not in the chain")) pure (chain V.!? fromIntegral f.height)
            unless (b.block.hash == f.hash) $ throwIO (TableError path "a block of the facts is not that of its height")
            let h = fromIntegral f.height
                first = firsts V.! h
                count = B.length f.txids `div` 32
            unless (B.length f.places == txPlaceSize * count && count == b.block.txCount) $
              throwIO (TableError path "the facts of a block do not have its transactions")
            putAt blocks (h * blockRecordSize) (encodeBlockRecord (record b f))
            putAt txs (fromIntegral first * txRecordSize) . B.concat $
              concat [[B.take 32 (B.drop (32 * i) f.txids), B.take txPlaceSize (B.drop (txPlaceSize * i) f.places)] | i <- [0 .. count - 1]]
            numbers <- either (throwIO . TableError path) pure (mapM (txNumber32 . (first +) . fromIntegral) [0 .. count - 1])
            B.hPut txids . B.concat $
              [ txidKey (either error id (S.decode (B.take 32 (B.drop (32 * i) f.txids)))) <> encodeTxNumber number
              | (i, number) <- zip [0 ..] numbers
              ]
            modifyIORef' seen (+ 1)
  done <- readIORef seen
  unless (done == V.length chain) $
    throwIO (TableError files.blocks ("facts of " <> show done <> " blocks, for a chain of " <> show (V.length chain)))
  where
    works = V.postscanl' (\w b -> w + headerWork b.block.header) 0 chain
    firsts = V.prescanl' (\n b -> n + fromIntegral b.block.txCount) (0 :: Word64) chain
    subsidyAt = chainSubsidy net chain
    putAt :: Handle -> Int -> ByteString -> IO ()
    putAt h at bytes = hSeek h AbsoluteSeek (fromIntegral at) >> B.hPut h bytes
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
            fasterBlocksHeight net (\h -> pure (chain V.! fromIntegral h).block.header.timestamp) (fromIntegral (V.length chain - 1))
