{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : NodeFilesTool
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The work of the tool @haskoin-node-files@: the readers of the block and
-- undo files of a node ("Haskoin.Store.NodeFiles" and its map of the
-- chain, "Haskoin.Store.NodeFiles.ChainMap") run over the folder of a real
-- node, so that the map can be compared with what the node itself says
-- (@getbestblockhash@).
--
-- = Why a tool
--
-- The specs run those readers on a regtest chain of a few hundred blocks
-- (@test\/data\/regtest@). A main network has a million blocks, years of
-- formats, and files of hundreds of megabytes: only a run over the files
-- of a real node shows that the readers hold there, and how fast they are
-- and how much memory they take.
--
-- The logic is in this module, and @Main.hs@ only reads the command line,
-- so that the test suite compiles this module too (its folder is one of
-- the suite's source folders) and runs it on the regtest data.
--
-- = The pass
--
-- 'buildMap' walks every undo file, then every block file (the order that
-- is safe while the node runs, see "Haskoin.Store.NodeFiles"), links the
-- blocks and pairs the undo records: the map of the chain. 'mapReport'
-- says what it found, one fact a line.
module NodeFilesTool
  ( -- * A folder of a node
    Folder (..),
    openFolder,
    networkOf,

    -- * The map
    Mapped (..),
    MapCounts (..),
    buildMap,
    mapReport,

    -- * Measures
    peakMemory,
  )
where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM)
import Data.ByteString qualified as B
import Data.List (sortOn)
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Word (Word32)
import GHC.Clock (getMonotonicTime)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin.Block.Common (BlockHash, blockHashToHex)
import Haskoin.Network.Constants (SomeNetwork, netByName)
import Haskoin.Network.Data (ChainFamily (..), Net, Network)
import Haskoin.Store.NodeFiles
import Haskoin.Store.NodeFiles.BlockTable (blockTable)
import Haskoin.Store.NodeFiles.ChainMap
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (Handle, IOMode (..), SeekMode (..), hFileSize, hSeek, withBinaryFile)
import Text.Printf (printf)

-------------------------------------------------------------------------------
-- A folder of a node
-------------------------------------------------------------------------------

-- | The @blocks@ folder of a node, as the tool reads it.
data Folder (n :: Net) = Folder
  { net :: !(Network n),
    dir :: !FilePath,
    key :: !XorKey,
    magic :: !Word32,
    -- | the numbers of the block files, in order
    blockFiles :: ![Int],
    -- | the numbers of the undo files, in order
    undoFiles :: ![Int]
  }

-- | The network of a name of the command line: a name of the library
-- (@btc@, @bch@, @btcreg@...). The program opens it once, with
-- @withNetwork@ of the library.
networkOf :: String -> Either String SomeNetwork
networkOf name = maybe (Left ("no network is named " <> name)) Right (netByName name)

-- | The folder: its files, and its key (@xor.dat@ on Bitcoin when it is
-- there, no mask otherwise).
openFolder :: Network n -> FilePath -> IO (Folder n)
openFolder net dir = do
  names <- listDirectory dir
  magic <- maybe (fail ("no disk magic for the network " <> net.name)) pure (diskMagic net)
  let xorPath = dir </> "xor.dat"
  hasXor <- doesFileExist xorPath
  key <-
    if net.chain == Bitcoin && hasXor
      then either fail pure . xorKey =<< B.readFile xorPath
      else pure noXorKey
  let numbers prefix = sortOn id (mapMaybe (numberOf prefix) names)
  pure Folder {net, dir, key, magic, blockFiles = numbers "blk", undoFiles = numbers "rev"}

-- | The number of a file from its name: 12 for @blk00012.dat@ with the
-- prefix @blk@.
numberOf :: String -> String -> Maybe Int
numberOf prefix name = case (take 3 name, reads (take 5 (drop 3 name)), drop 8 name) of
  (p, [(n, "")], ".dat") | p == prefix && length name == 12 -> Just n
  _ -> Nothing

-- | The path of a block file (@blk@) or an undo file (@rev@).
filePath :: Folder n -> String -> Int -> FilePath
filePath folder prefix n = folder.dir </> printf "%s%05d.dat" prefix n

-- | A file on disk as "Haskoin.Store.NodeFiles" reads it.
handleFile :: Handle -> File IO
handleFile h =
  File
    { size = fromIntegral <$> hFileSize h,
      range = \offset count -> do
        hSeek h AbsoluteSeek (fromIntegral offset)
        B.hGet h count
    }

-- | Run an action on a file of the folder.
withNodeFile :: Folder n -> String -> Int -> (File IO -> IO a) -> IO a
withNodeFile folder prefix n act = withBinaryFile (filePath folder prefix n) ReadMode (act . handleFile)

-------------------------------------------------------------------------------
-- The map
-------------------------------------------------------------------------------

-- | What the walks and the pairing found, in numbers.
data MapCounts = MapCounts
  { blockFiles :: !Int,
    undoFiles :: !Int,
    -- | every block record of the block files
    blockRecords :: !Int,
    undoRecords :: !Int,
    -- | the walks that ended in reserved zeros, and in bytes that are no
    -- record
    reservedEnds :: !Int,
    badEnds :: !Int,
    -- | the undo files paired by order, and their records; the same by
    -- checksum
    filesByOrder :: !Int,
    recordsByOrder :: !Int,
    filesByChecksum :: !Int,
    recordsByChecksum :: !Int,
    doubts :: !Int,
    unmatched :: !Int,
    -- | seconds of the walks of the undo files, of the block files, and of
    -- the linking and pairing
    undoSeconds :: !Double,
    blockSeconds :: !Double,
    pairSeconds :: !Double
  }
  deriving (Show)

-- | The map of the chain of a folder, with what it took.
data Mapped = Mapped
  { tree :: !BlockTree,
    pairing :: !Pairing,
    -- | the chain: 'chainTo' the tip given, or 'bestChain' without one
    chain :: !ChainMap,
    -- | 'bestChain', for a comparison with the tip given
    best :: !ChainMap,
    counts :: !MapCounts
  }

-- | Walk a file, again if it is cut (a record being written).
walkFile :: Folder n -> String -> Int -> (File IO -> IO (Either FileError (Walk a))) -> IO (Walk a)
walkFile folder prefix n walk = go (3 :: Int)
  where
    go tries = do
      found <- withNodeFile folder prefix n walk
      case found of
        Right w -> pure w
        Left e
          | tries > 1 -> go (tries - 1)
          | otherwise -> fail ("cannot walk " <> filePath folder prefix n <> ": " <> show e)

-- | The map of the chain of a folder: the undo files walked first, then
-- the block files, as is safe while the node runs; each undo file paired
-- by order when the order decides, by checksum otherwise. With a tip (the
-- node's @getbestblockhash@), the chain is the one to that block.
buildMap :: Folder n -> Maybe BlockHash -> IO Mapped
buildMap folder tip = do
  t0 <- getMonotonicTime
  undoWalks <- forM folder.undoFiles $ \n -> do
    w <- walkFile folder "rev" n (undoRecords folder.magic folder.key n 0)
    _ <- evaluate (length w.records)
    pure (n, w)
  t1 <- getMonotonicTime
  blockWalks <- forM folder.blockFiles $ \n -> do
    w <- walkFile folder "blk" n (blockRecords folder.magic folder.key n 0)
    table <- evaluate (blockTable w.records)
    pure (table, length w.records, w.end)
  t2 <- getMonotonicTime
  tree <- either (fail . describeMapError) pure (linkBlocks folder.net (mconcat [t | (t, _, _) <- blockWalks]))
  pairings <- forM undoWalks $ \(n, w) -> case pairByOrder tree (blocksOfFile tree n) w.records of
    Just p -> (,) True <$> evaluate (force p)
    Nothing -> do
      stored <- withNodeFile folder "rev" n $ \file ->
        forM w.records $ \r -> do
          bytes <- file.range r.place.offset (r.place.size + 32)
          pure (r, unmask folder.key r.place.offset bytes)
      (,) False <$> evaluate (force (pairByChecksum (blocksOfFile tree n) stored))
  let pairing = mconcat (map snd pairings)
      best = bestChain tree pairing
  chain <- case tip of
    Nothing -> pure best
    Just h -> either (fail . describeMapError) pure (chainTo h tree pairing)
  _ <- evaluate (chainLength chain)
  _ <- evaluate (chainLength best)
  t3 <- getMonotonicTime
  let ends = map (\(_, w) -> w.end) undoWalks <> [e | (_, _, e) <- blockWalks]
      byOrder = [n | ((n, _), (True, _)) <- zip undoWalks pairings]
      recordsOf ns = sum [length w.records | (n, w) <- undoWalks, n `elem` ns]
      checksumFiles = [n | ((n, _), (False, _)) <- zip undoWalks pairings]
      counts =
        MapCounts
          { blockFiles = length folder.blockFiles,
            undoFiles = length folder.undoFiles,
            blockRecords = sum [c | (_, c, _) <- blockWalks],
            undoRecords = sum [length w.records | (_, w) <- undoWalks],
            reservedEnds = length [() | Reserved _ <- ends],
            badEnds = length [() | NotARecord _ <- ends],
            filesByOrder = length byOrder,
            recordsByOrder = recordsOf byOrder,
            filesByChecksum = length checksumFiles,
            recordsByChecksum = recordsOf checksumFiles,
            doubts = length pairing.doubts,
            unmatched = length pairing.unmatched,
            undoSeconds = t1 - t0,
            blockSeconds = t2 - t1,
            pairSeconds = t3 - t2
          }
  pure Mapped {tree, pairing, chain, best, counts}

-- | The report of a map, one fact a line, with the tip the node gave.
mapReport :: Mapped -> Maybe BlockHash -> [String]
mapReport m tip =
  [ printf "block files: %d, undo files: %d" c.blockFiles c.undoFiles,
    printf "block records: %d, undo records: %d" c.blockRecords c.undoRecords,
    printf "walks ending in reserved zeros: %d, in bytes that are no record: %d" c.reservedEnds c.badEnds,
    printf "linked blocks: %d, unlinked: %d, duplicates: %d" (linkedCount m.tree) unlinkedCount dupCount,
    printf
      "main chain: %d blocks, stale blocks: %d, blocks ahead of the chain: %d"
      (chainLength m.chain)
      staleCount
      aheadCount,
    "tip: " <> tipOf m.chain,
    "best chain without the node (bestChain): " <> tipOf m.best,
    printf "undo files paired by order: %d (%d records)" c.filesByOrder c.recordsByOrder,
    printf "undo files paired by checksum: %d (%d records)" c.filesByChecksum c.recordsByChecksum,
    printf "records in doubt: %d families, records without a block: %d" c.doubts c.unmatched,
    printf "seconds: undo walks %.1f, block walks %.1f, link and pair %.1f" c.undoSeconds c.blockSeconds c.pairSeconds
  ]
    <> maybe [] (\h -> ["node's best block: " <> T.unpack (blockHashToHex h) <> sameTip h]) tip
  where
    c = m.counts
    unlinkedCount = length (unlinked m.tree)
    dupCount = length (duplicates m.tree)
    staleCount = length (staleBlocks m.chain)
    aheadCount = length (aheadBlocks m.chain)
    tipOf chain = case chainTip chain of
      Just b -> printf "height %d, hash %s" b.block.height (T.unpack (blockHashToHex b.block.hash))
      Nothing -> "none"
    sameTip h = case chainTip m.best of
      Just b | b.block.hash == h -> " (the same as bestChain)"
      _ -> " (bestChain differs)"

-------------------------------------------------------------------------------
-- Measures
-------------------------------------------------------------------------------

-- | The peak memory of the process: the most the runtime held (with
-- @+RTS -T@), and the peak resident set of Linux (@VmHWM@).
peakMemory :: IO String
peakMemory = do
  enabled <- getRTSStatsEnabled
  rts <-
    if enabled
      then (\s -> printf "runtime %.0f MB" (fromIntegral s.max_mem_in_use_bytes / 1e6 :: Double)) <$> getRTSStats
      else pure "runtime: no statistics (+RTS -T)"
  status <- doesFileExist "/proc/self/status"
  hwm <-
    if status
      then do
        text <- decodeUtf8 <$> B.readFile "/proc/self/status"
        pure
          ( concat
              [ "; resident peak " <> T.unpack (T.strip v)
              | l <- T.lines text,
                Just v <- [T.stripPrefix "VmHWM:" l]
              ]
          )
      else pure ""
  pure (rts <> hwm)
