{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The regtest data of @test\/data\/regtest@, for the tests of the code
-- that reads the files of a node: the JSON files, which are the node's own
-- description of its chain, and the bytes of its block and undo files.
--
-- This module only loads, and names a few blocks. It uses nothing of the
-- code under test, and decodes nothing: a hash, a header or a script
-- stays the hex text that the node gave. The one thing it does to the
-- bytes of a file is to take the mask off, with a few lines of its own.
-- It also copies files of the folder to a new folder, for a test that
-- changes them. What the readers of the indexer give for the same files
-- is in "Haskoin.Store.Settled.RegtestReads".
-- @test\/data\/regtest\/README.md@ says what each field holds and where
-- each case is.
module Haskoin.Store.Settled.RegtestData
  ( -- * The files of the node
    blocksFolder,
    loadXorKey,
    loadBlockFile,
    loadUndoFile,
    loadUnmaskedBlockFile,
    loadUnmaskedUndoFile,
    loadBlocks,
    loadBlockAt,
    loadUndoRecords,
    withFolderOf,

    -- * Copies that a test changes
    regtestFiles,
    changeByte,
    cutFile,
    zeroBytes,
    putBytes,
    reindexed,
    grownTo,

    -- * The node's description of its chain
    NodeBlock (..),
    NodeTx (..),
    NodeInput (..),
    NodePrevout (..),
    NodeOutput (..),
    loadChain,
    loadStale,
    loadChainAndStale,
    hashAt,

    -- * The blocks of the reorganisations
    block40,
    stale40,
    stale41,
    stale50,
    stale51,
    block210,
    stale210,
    stale212,

    -- * Where each block and each undo record is
    NodeFiles (..),
    NodeBlockFile (..),
    PlacedBlock (..),
    NodeUndoFile (..),
    PlacedUndo (..),
    loadFiles,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM_)
import Data.Aeson (FromJSON (..), Options (..), camelTo2, defaultOptions, eitherDecodeFileStrict, genericParseJSON)
import Data.Bits (xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Generics (Generic)
import System.Directory (copyFile, getTemporaryDirectory, removeDirectoryRecursive, removePathForcibly, renameFile)
import System.FilePath ((</>))
import System.Posix.Temp (mkdtemp)
import Text.Printf (printf)

-- | The folder of the regtest data, from the root of the package, where
-- the tests run.
dataFolder :: FilePath
dataFolder = "test/data/regtest/"

-- | The @blocks@ folder of the regtest node: @xor.dat@, 5 block files and
-- 5 undo files. The last undo file is cut: see the README.
blocksFolder :: FilePath
blocksFolder = dataFolder <> "blocks"

-- | The 8 bytes of @xor.dat@, the key that masks the block and undo files.
loadXorKey :: IO ByteString
loadXorKey = BS.readFile (blocksFolder <> "/xor.dat")

-- | The bytes of the block file with this number, 0 to 4, as they are on
-- disk: masked.
loadBlockFile :: Int -> IO ByteString
loadBlockFile = BS.readFile . printf "%s/blk%05d.dat" blocksFolder

-- | The bytes of the undo file with this number, 0 to 4, as they are on
-- disk: masked.
loadUndoFile :: Int -> IO ByteString
loadUndoFile = BS.readFile . printf "%s/rev%05d.dat" blocksFolder

-- | The bytes of the block file with this number, 0 to 4, with the mask
-- taken off: byte N of the file is combined by exclusive or with byte N
-- modulo 8 of the key. The zero bytes that the node reserved at the end of
-- @blk00004.dat@ then read as the key, repeated.
loadUnmaskedBlockFile :: Int -> IO ByteString
loadUnmaskedBlockFile number = unmasked <$> loadXorKey <*> loadBlockFile number

-- | The bytes of the undo file with this number, 0 to 4, with the mask
-- taken off, as 'loadUnmaskedBlockFile' does.
loadUnmaskedUndoFile :: Int -> IO ByteString
loadUnmaskedUndoFile number = unmasked <$> loadXorKey <*> loadUndoFile number

-- | The bytes of a file from its first byte, with the mask of a key taken
-- off.
unmasked :: ByteString -> ByteString -> ByteString
unmasked key = BS.pack . zipWith xor (cycle (BS.unpack key)) . BS.unpack

-- | The bytes of each of the 250 blocks of the block files, unmasked, by
-- the hash of the block as @files.json@ has it.
loadBlocks :: IO (Map Text ByteString)
loadBlocks = do
  files <- loadFiles
  Map.unions <$> mapM blocksOf (zip [0 ..] files.blockFiles)
  where
    blocksOf :: (Int, NodeBlockFile) -> IO (Map Text ByteString)
    blocksOf (number, file) = do
      bytes <- loadUnmaskedBlockFile number
      pure (Map.fromList [(b.hash, BS.take b.size (BS.drop b.offset bytes)) | b <- file.blocks])

-- | The count of transactions and the bytes, unmasked, of the block of
-- the main chain at this height.
loadBlockAt :: Int -> IO (Int, ByteString)
loadBlockAt height = do
  node <- (!! height) <$> loadChain
  blocks <- loadBlocks
  pure (node.txCount, blocks Map.! node.hash)

-- | The undo record of each of the 246 blocks that have one, unmasked, by
-- the hash of the block as @files.json@ has it: the undo data, then its
-- checksum of 32 bytes.
loadUndoRecords :: IO (Map Text ByteString)
loadUndoRecords = do
  files <- loadFiles
  Map.unions <$> mapM recordsOf (zip [0 ..] files.undoFiles)
  where
    recordsOf :: (Int, NodeUndoFile) -> IO (Map Text ByteString)
    recordsOf (number, file) = do
      bytes <- loadUnmaskedUndoFile number
      pure (Map.fromList [(r.block, BS.take (r.size + 32) (BS.drop r.offset bytes)) | r <- file.records])

-- | Runs an action on a new folder that holds copies of these files of
-- the regtest folder, such as @blk00000.dat@, then removes it.
withFolderOf :: [FilePath] -> (FilePath -> IO a) -> IO a
withFolderOf names action =
  bracket (getTemporaryDirectory >>= \tmp -> mkdtemp (tmp </> "haskoin-store-blocks")) removeDirectoryRecursive $ \path -> do
    forM_ names (\name -> copyFile (blocksFolder </> name) (path </> name))
    action path

-- | The files of the regtest folder that a scan reads: the key, the five
-- block files and the five undo files.
regtestFiles :: [FilePath]
regtestFiles = "xor.dat" : [printf "%s%05d.dat" kind number | kind <- ["blk", "rev" :: String], number <- [0 .. 4 :: Int]]

-- | Changes one bit of the byte at this offset of a file.
changeByte :: FilePath -> Int -> IO ()
changeByte path at = do
  bytes <- BS.readFile path
  BS.writeFile path (BS.take at bytes <> BS.singleton (BS.index bytes at `xor` 1) <> BS.drop (at + 1) bytes)

-- | Cuts a file to this size.
cutFile :: FilePath -> Int -> IO ()
cutFile path size = BS.writeFile path . BS.take size =<< BS.readFile path

-- | Sets the bytes of a file from an offset to the one before another to
-- zero.
zeroBytes :: FilePath -> Int -> Int -> IO ()
zeroBytes path from to = do
  bytes <- BS.readFile path
  BS.writeFile path (BS.take from bytes <> BS.replicate (to - from) 0 <> BS.drop to bytes)

-- | Puts these true bytes at an offset of a block or undo file of a copy
-- of the folder, in the place of the bytes that are there: masked with
-- the key of the @xor.dat@ of the copy, as the node writes them.
putBytes :: FilePath -> FilePath -> Int -> ByteString -> IO ()
putBytes folder name at bytes = do
  key <- BS.readFile (folder </> "xor.dat")
  file <- BS.readFile (folder </> name)
  -- Byte N of the file has byte N modulo 8 of the key
  let masked = BS.pack (zipWith xor (drop (at `mod` 8) (cycle (BS.unpack key))) (BS.unpack bytes))
  BS.writeFile (folder </> name) (BS.take at file <> masked <> BS.drop (at + BS.length bytes) file)

-- | Gives the blocks and the undo records of block files 1 and 2 of a
-- copy of the folder each other's places: @blk00001.dat@ and
-- @rev00001.dat@ become @blk00002.dat@ and @rev00002.dat@, and the
-- reverse. The chain is the same, at other places, as a node that was
-- reindexed can have it.
reindexed :: FilePath -> IO ()
reindexed folder =
  forM_ ["blk", "rev"] $ \kind -> do
    let name number = folder </> printf "%s%05d.dat" (kind :: String) (number :: Int)
    renameFile (name 1) (folder </> "swapped")
    renameFile (name 2) (name 1)
    renameFile (folder </> "swapped") (name 2)

-- | Makes the block and undo files of a copy of the folder those that the
-- node had written when the block of the first hash was the last block
-- that it stored, and the undo record of the block of the second hash
-- the last undo record: the files before the one of each record whole,
-- the file of the record cut after it and followed by 4,096 zero bytes,
-- as the node reserves them, and no file after it. The node writes each
-- file at its end only, so such a copy is its folder at that moment, and
-- a copy grows as the node's folder does when it is made again for later
-- records.
grownTo :: FilePath -> Text -> Text -> IO ()
grownTo folder lastBlock lastUndo = do
  files <- loadFiles
  cutAfter [(file.file, [(placed.hash, placed.offset + placed.size) | placed <- file.blocks]) | file <- files.blockFiles] lastBlock
  -- The checksum of 32 bytes follows each undo record
  cutAfter [(file.file, [(placed.block, placed.offset + placed.size + 32) | placed <- file.records]) | file <- files.undoFiles] lastUndo
  where
    cutAfter files wanted = case [(number, end) | (number, (_, ends)) <- zip [0 :: Int ..] files, Just end <- [lookup wanted ends]] of
      [] -> fail ("the regtest files have no record of block " <> show wanted)
      (last', end) : _ -> forM_ (zip [0 ..] files) $ \(number, (name, _)) -> do
        let path = folder </> T.unpack name
        case compare number last' of
          LT -> copyFile (blocksFolder </> T.unpack name) path
          EQ -> BS.writeFile path . (<> BS.replicate 4096 0) . BS.take end =<< BS.readFile (blocksFolder </> T.unpack name)
          GT -> removePathForcibly path

-- | A block of @chain.json@ or of @stale.json@.
data NodeBlock = NodeBlock
  { height :: Int,
    hash :: Text,
    -- | 'Nothing' at height 0
    previous :: Maybe Text,
    -- | the 80 bytes of the header
    header :: Text,
    txCount :: Int,
    size :: Int,
    weight :: Int,
    transactions :: [NodeTx],
    -- | In @stale.json@ only: whether the node connected the block before
    -- it left it.
    connected :: Maybe Bool
  }
  deriving (Eq, Show, Generic)

-- | A transaction of a block.
data NodeTx = NodeTx
  { txid :: Text,
    wtxid :: Text,
    size :: Int,
    weight :: Int,
    -- | 'Nothing' for a coinbase, and in a block that was never connected
    fee :: Maybe Word64,
    inputs :: [NodeInput],
    outputs :: [NodeOutput]
  }
  deriving (Eq, Show, Generic)

-- | An input. The input of a coinbase has only the first field.
data NodeInput = NodeInput
  { coinbase :: Bool,
    txid :: Maybe Text,
    vout :: Maybe Int,
    -- | The output that the input spends, as the node has it in its undo
    -- data. 'Nothing' in a block that was never connected.
    prevout :: Maybe NodePrevout
  }
  deriving (Eq, Show, Generic)

-- | A spent output.
data NodePrevout = NodePrevout
  { height :: Int,
    fromCoinbase :: Bool,
    -- | in satoshis
    amount :: Word64,
    script :: Text
  }
  deriving (Eq, Show, Generic)

-- | An output.
data NodeOutput = NodeOutput
  { -- | in satoshis
    amount :: Word64,
    script :: Text,
    -- | the node's name for the kind of script: @type@ in the JSON
    kind :: Text,
    address :: Maybe Text
  }
  deriving (Eq, Show, Generic)

-- | @files.json@.
data NodeFiles = NodeFiles
  { -- | the 8 bytes of @xor.dat@
    xorKey :: Text,
    blockFiles :: [NodeBlockFile],
    undoFiles :: [NodeUndoFile]
  }
  deriving (Eq, Show, Generic)

-- | A block file.
data NodeBlockFile = NodeBlockFile
  { file :: Text,
    fileSize :: Int,
    -- | where the last record ends
    recordsEnd :: Int,
    -- | in the order of the file
    blocks :: [PlacedBlock]
  }
  deriving (Eq, Show, Generic)

-- | The place of a block in its file.
data PlacedBlock = PlacedBlock
  { offset :: Int,
    size :: Int,
    hash :: Text
  }
  deriving (Eq, Show, Generic)

-- | An undo file.
data NodeUndoFile = NodeUndoFile
  { file :: Text,
    fileSize :: Int,
    recordsEnd :: Int,
    -- | zero bytes that were removed from the end of the node's file
    zerosCut :: Int,
    -- | in the order of the file
    records :: [PlacedUndo]
  }
  deriving (Eq, Show, Generic)

-- | The place of the undo data of a block in its file.
data PlacedUndo = PlacedUndo
  { offset :: Int,
    -- | without the checksum
    size :: Int,
    checksum :: Text,
    -- | the hash of the block that the record belongs to
    block :: Text
  }
  deriving (Eq, Show, Generic)

-- | A field of the JSON files from the name of its field here: @tx_count@
-- for @txCount@, and @type@, which Haskell does not allow, for @kind@.
jsonField :: String -> String
jsonField "kind" = "type"
jsonField name = camelTo2 '_' name

-- | The JSON files name their fields as 'jsonField' says.
jsonOptions :: Options
jsonOptions = defaultOptions {fieldLabelModifier = jsonField}

instance FromJSON NodeBlock where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeTx where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeInput where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodePrevout where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeOutput where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeFiles where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeBlockFile where parseJSON = genericParseJSON jsonOptions

instance FromJSON PlacedBlock where parseJSON = genericParseJSON jsonOptions

instance FromJSON NodeUndoFile where parseJSON = genericParseJSON jsonOptions

instance FromJSON PlacedUndo where parseJSON = genericParseJSON jsonOptions

-- | The 241 blocks of the main chain, heights 0 to 240.
loadChain :: IO [NodeBlock]
loadChain = loadJson "chain.json"

-- | The 9 blocks that are in the block files and not in the main chain.
loadStale :: IO [NodeBlock]
loadStale = loadJson "stale.json"

-- | The 250 blocks of the block files: the main chain of @chain.json@,
-- then the stale blocks of @stale.json@.
loadChainAndStale :: IO [NodeBlock]
loadChainAndStale = (<>) <$> loadChain <*> loadStale

-- | The hash of the first block at a height of a list of the node's
-- blocks, as the node prints it.
hashAt :: [NodeBlock] -> Int -> Text
hashAt blocks height = case [block.hash | block <- blocks, block.height == height] of
  hash : _ -> hash
  [] -> error ("no block at height " <> show height)

-- | The hashes of the blocks of the table \"Reorganisations and stale
-- blocks\" of the README that the tests name: @blockN@ is the block of
-- the main chain at height N, and @staleN@ the block of @stale.json@ at
-- height N. Blocks 40 and stale 40 have the same parent and the same undo
-- data, and so do blocks 210 and stale 210. The node connected stale
-- blocks 40 and 41, and never stale blocks 50, 51 and 212.
block40, stale40, stale41, stale50, stale51, block210, stale210, stale212 :: Text
block40 = "3eb9d366b6260602a3b1ee388dcefa6462b154576f2534e47438e227af7223b2"
stale40 = "2f1043c4ef8bb764e93c9d9c3c64feb6dc4385d20e131d95a0d3d4369503b788"
stale41 = "1c8e5d6979a7ea0ace7a5654e0e53a4f256c65b2516c19e4d878b75b64d338b4"
stale50 = "652400bb5650d738a99283a0a34bff664ea5eecf649f06c37813062e9dd021f8"
stale51 = "31d65a0809d3d52919ed3bf7de7db36076b75b9570e33c3f6775e7890b585923"
block210 = "19d8e4857c950efbddb7e9cd95f09baf53fcbcda2983f73547798d315817b6a7"
stale210 = "3ae79920d50f053cf17d50f470c19766566c2c727a8e5387c90b5a575693add1"
stale212 = "764f4ff621139d46e848709e36aa5b57330904d2cdc659ebf3f29f36cc3b96ef"

-- | Where each block and each undo record is in the files.
loadFiles :: IO NodeFiles
loadFiles = loadJson "files.json"

-- | A JSON file of the regtest data. A file that does not decode stops
-- the test.
loadJson :: (FromJSON a) => FilePath -> IO a
loadJson name = either (fail . ((name <> ": ") <>)) pure =<< eitherDecodeFileStrict (dataFolder <> name)
