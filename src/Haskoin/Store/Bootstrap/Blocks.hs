-- |
-- Module      : Haskoin.Store.Bootstrap.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The rows of the blocks that a bootstrap writes: in the family of the
-- blocks, each block's head (a t'Haskoin.Store.BlockHead.BlockHead'), the
-- chunks of the ids of its transactions, its places in the node's files,
-- the places of its transactions; in the family of the heights, the
-- block of each height; in the family of the numbers, the block of the
-- number of each block's first transaction. They are the rows that the import of each block
-- writes ("Haskoin.Store.Logic"), made with the same encoders.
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
-- then the hash of the block (and the number of a chunk of ids): the rows
-- of each kind go in the order of their keys, one kind after the other,
-- in one table file each. The facts are
-- found by an index of their places in the files, sorted by hash.
module Haskoin.Store.Bootstrap.Blocks
  ( BlockFacts (..),
    putFacts,
    blockTables,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM, forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Functor.Identity (runIdentity)
import Data.List (sortOn)
import Data.Serialize
  ( Get,
    Put,
    encode,
    getByteString,
    getWord32be,
    getWord64be,
    putByteString,
    putWord32be,
    putWord64be,
    runGet,
  )
import Data.Serialize qualified as S
import Data.Vector qualified as V
import Data.Word (Word32, Word64)
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, Network, blockSubsidy, fasterBlocksHeight)
import Haskoin.Store.BlockHead (BlockHead (..), txIdChunk)
import Haskoin.Store.BlockNode (headerWork)
import Haskoin.Store.Bootstrap.Table (TableError (..), TableOptions, TableWriter, tablePut, withTable)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockKey (..),
    BlockTxsKey (..),
    HeightKey (..),
    NumberKey (..),
    NumberVal (..),
    TxIdChunk (..),
    TxPlacesKey (..),
  )
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..))
import System.FilePath ((</>))
import System.IO (IOMode (..), SeekMode (..), hFileSize, hSeek, withBinaryFile)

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
    -- | the places of its transactions, 8 bytes each, as the value of
    -- t'Haskoin.Store.Database.Types.TxPlacesKey' holds them
    places :: !ByteString
  }
  deriving (Eq, Show)

-- | The facts of a block in the file of a chunk of the scan: their size,
-- then their fields, all numbers most significant first.
putFacts :: BlockFacts -> Put
putFacts f = do
  putWord32be (fromIntegral (32 + 4 + 4 + 4 + 8 + 8 + 4 + B.length f.txids + B.length f.places))
  putByteString (encode f.hash)
  putWord32be f.height
  putWord32be f.size
  putWord32be f.weight
  putWord64be f.outputs
  putWord64be f.fee
  putWord32be (fromIntegral (B.length f.txids `div` 32))
  putByteString f.txids
  putByteString f.places

getFacts :: Get BlockFacts
getFacts = do
  hash <- S.get
  height <- getWord32be
  size <- getWord32be
  weight <- getWord32be
  outputs <- getWord64be
  fee <- getWord64be
  count <- fromIntegral <$> getWord32be
  txids <- getByteString (32 * count)
  places <- getByteString (8 * count)
  pure BlockFacts {hash, height, size, weight, outputs, fee, txids, places}

-- | Where the facts of a block are: the file and the offset of their
-- size.
data Found = Found !BlockHash !Int !Integer

-- | Writes the table files of the blocks of a chain, from its blocks of
-- the map of the node's files and the files of the facts of its chunks.
-- The chain has each height from 0 once. Gives each table file with the name
-- of its family. Throws a t'TableError' when the facts are not those of
-- the chain.
blockTables ::
  Network ->
  (String -> TableOptions) ->
  -- | the folder of the table files
  FilePath ->
  V.Vector ChainBlock ->
  [FilePath] ->
  IO [(String, FilePath)]
blockTables net options dir chain factFiles = do
  index <- sortOn (\(Found h _ _) -> encode h) . concat <$> forM (zip [0 ..] factFiles) indexFile
  unless (length index == V.length chain) $
    throwIO (TableError dir "the facts of the scan are not those of every block of the chain")
  let path kind = dir </> ("blocks-" <> kind <> ".sst")
      -- one file for each kind of key: they share no key, and each goes
      -- in the order of the hashes
      kinds = ["data", "txids", "files", "places"]
      table :: String -> (TableWriter -> IO b) -> IO (b, Int)
      table k = withTable (options "block") (path k)
  ((((((), placess), files), txidss), datas)) <-
    table "data" $ \datas -> table "txids" $ \txidss -> table "files" $ \files -> table "places" $ \placess ->
      forM_ index $ \found@(Found h _ _) -> do
        f <- readFacts found
        b <-
          maybe (throwIO (TableError dir "a block of the facts is not in the chain")) pure $
            chain V.!? fromIntegral f.height
        unless (b.block.hash == h) $ throwIO (TableError dir "a block of the facts is not that of its height")
        tablePut datas (encode (BlockKey h)) (encode (blockHead b f))
        forM_ (zip [0 ..] (idChunks f.txids)) $ \(k, ids) ->
          tablePut txidss (encode (BlockTxsKey h k)) (encode (TxIdChunk ids))
        -- the import of the genesis block records no place
        unless (b.block.height == 0) $ do
          tablePut files (encode (BlockFileKey h)) (encode BlockFileVal {block = b.block.place, undo = b.undo})
          tablePut placess (encode (TxPlacesKey h)) f.places
  let counts = [datas, txidss, files, placess]
  (_, heightRows) <- withTable (options "height") (path "heights") $ \t ->
    V.forM_ chain $ \b -> tablePut t (encode (HeightKey b.block.height)) (encode [b.block.hash])
  -- the newest block first, the order of the keys, which turn the number
  (_, numberRows) <- withTable (options "number") (path "numbers") $ \t ->
    forM_ (reverse (V.toList chain)) $ \b ->
      tablePut
        t
        (encode (NumberKey (firsts V.! fromIntegral b.block.height)))
        (encode NumberVal {height = b.block.height, hash = b.block.hash})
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
          outputs = f.outputs,
          fee = f.fee,
          subsidy = blockSubsidy net switched f.height
        }
    readFacts (Found _ file offset) =
      withBinaryFile (factFiles !! file) ReadMode $ \h -> do
        hSeek h AbsoluteSeek offset
        size <- either fail pure . runGet getWord32be =<< B.hGet h 4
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
              (size, hash) <- either fail pure (runGet ((,) <$> getWord32be <*> S.get) header)
              go (offset + 4 + fromIntegral size) (Found hash number offset : acc)
    go 0 []

-- | The ids of a block, 32 bytes each, cut into the chunks of its rows
-- (keys @0x1e@ in "Haskoin.Store.Database.Types"), without being decoded.
idChunks :: ByteString -> [ByteString]
idChunks bytes
  | B.null bytes = []
  | otherwise = B.take (32 * txIdChunk) bytes : idChunks (B.drop (32 * txIdChunk) bytes)
