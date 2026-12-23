-- |
-- Module      : Haskoin.Store.Database.Stats
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The state of the store's folder, as @\/dbstats@ answers it: the
-- generation and the block of its files, the blocks that the layer in
-- memory holds above them, and the size of each file.
--
-- The figures are of one view of the folder, so they agree with each
-- other. They cost the reading of the sizes of some thirty files, and no
-- read of a table.
module Haskoin.Store.Database.Stats
  ( FolderStats (..),
    StatsBlock (..),
    TableFile (..),
    TableKind (..),
    folderStats,
    fileBytes,
    directoryBytes,
    folderStatsText,
    folderStatsJson,
  )
where

import Control.Exception (IOException, throwIO, try)
import Data.Aeson (FromJSON (..), ToJSON (..), Value (String), object, withObject, withText, (.:), (.=))
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Word (Word32, Word64)
import Haskoin (BlockHash)
import Haskoin.Store.Codec (decodeSmall)
import Haskoin.Store.Database.Folder (Folder (..), FolderFailure (..))
import Haskoin.Store.Exception (bracket)
import Sediment (StepId (..))
import Sediment qualified as S
import Sediment.Handle (Opened (..), Sediment (..), View (..))
import Sediment.Manifest (FileName, fileNameText)
import Sediment.Manifest.Typed (ArrayEntry (..), IndexEntry (..), Manifest (..), RunEntry (..), SlotsEntry (..), Tier (..))
import Sediment.Recent qualified as Recent
import System.Directory (getFileSize)
import System.FilePath ((</>))
import Warpy.Json (Json, aeson)
import Warpy.Schema (Schema)
import Warpy.Schema qualified as Schema

-- | The state of the folder.
data FolderStats = FolderStats
  { -- | the newest block of the store, 'Nothing' before the first
    best :: !(Maybe StatsBlock),
    -- | the block that the files end at, 'Nothing' before the first fold
    settled :: !(Maybe StatsBlock),
    -- | how many times the files were replaced: each fold and each join of
    -- files counts one
    generation :: !Word64,
    -- | the blocks in memory, above the files
    layerSteps :: !Word64,
    -- | the bytes that those blocks take in memory
    layerBytes :: !Word64,
    -- | the blocks that stay in memory at each fold: the deepest
    -- reorganisation that the store takes without a rebuild
    keptSteps :: !Word64,
    -- | the files, a table after another
    files :: ![TableFile]
  }
  deriving (Eq, Show)

-- | A block of the statistics.
data StatsBlock = StatsBlock
  { height :: !Word32,
    hash :: !BlockHash
  }
  deriving (Eq, Show)

-- | One file of a table.
data TableFile = TableFile
  { table :: !Text,
    kind :: !TableKind,
    -- | whether it is the small file of the newest changes, which a join
    -- puts into the large one: only for an index or a run
    recent :: !Bool,
    -- | the name of the file in the folder
    file :: !Text,
    bytes :: !Word64,
    -- | the records in the file. A run does not count them.
    records :: !(Maybe Word64),
    -- | the bytes of the directory beside an index or a run, which the
    -- store holds in memory
    directory :: !(Maybe Word64)
  }
  deriving (Eq, Show)

-- | How a table is kept.
data TableKind
  = -- | records of one size, by their number
    ArrayTable
  | -- | records of one size that are filled in later
    SlotsTable
  | -- | a hash index
    IndexTable
  | -- | records in the order of their keys
    RunTable
  deriving (Eq, Show, Enum, Bounded)

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | The state of the folder now.
--
-- The sizes are read by the names of the files. A fold may replace a file,
-- and delete it, after the view was taken: the state is then read again,
-- from the view that the fold made. A file that is missing with no newer
-- view is thrown.
folderStats :: Folder -> IO FolderStats
folderStats folder = do
  (seen, given) <- attempt
  case given of
    Right stats -> return stats
    Left e -> do
      now <- withView (\view -> return view.opened.manifest.generation)
      if now == seen then throwIO e else folderStats folder
  where
    withView :: (View -> IO a) -> IO a
    withView = bracket (S.current folder.sediment) S.release
    attempt :: IO (Word64, Either IOException FolderStats)
    attempt = withView $ \view -> do
      let manifest = view.opened.manifest
      settled <- traverse (\(height, hash) -> blockOf StepId {height, hash}) manifest.step
      best <- traverse blockOf (S.viewStep view)
      files <- try (filesOf manifest)
      return
        ( manifest.generation,
          ( \fs ->
              FolderStats
                { best,
                  settled,
                  generation = manifest.generation,
                  layerSteps = fromIntegral (Recent.held view.layer),
                  layerBytes = fromIntegral (Recent.layerBytes view.layer),
                  keptSteps = fromIntegral folder.keep,
                  files = fs
                }
          )
            <$> files
        )
    blockOf :: StepId -> IO StatsBlock
    blockOf step = case decodeSmall step.hash of
      Right hash -> return StatsBlock {height = step.height, hash}
      Left e -> throwIO (BrokenBlocks ("the hash of a step: " <> e))
    filesOf :: Manifest -> IO [TableFile]
    filesOf m =
      concat
        <$> sequence
          [ mapM (\e -> tableFile e.name ArrayTable Base e.file (Just e.count) Nothing) m.arrays,
            mapM (\e -> tableFile e.name SlotsTable Base e.file (Just e.count) Nothing) m.slots,
            mapM (\e -> tableFile e.name IndexTable e.tier e.file (Just e.count) (Just e.directory)) m.indexes,
            -- what the manifest counts of a run is its bytes
            mapM (\e -> tableFile e.name RunTable e.tier e.file Nothing (Just e.keys)) m.runs
          ]
    tableFile name kind tier file records beside = do
      bytes <- sizeOf file
      directory <- traverse sizeOf beside
      return TableFile {table = T.decodeLatin1 name, kind, recent = tier == Recent, file = T.pack (fileNameText file), bytes, records, directory}
    sizeOf :: FileName -> IO Word64
    sizeOf name = fromIntegral <$> getFileSize (folder.sediment.folder </> fileNameText name)

-------------------------------------------------------------------------------
-- What the figures say
-------------------------------------------------------------------------------

-- | The bytes of every file on the disk, the directories included.
fileBytes :: FolderStats -> Word64
fileBytes s = sum (map (.bytes) s.files) + directoryBytes s

-- | The bytes of the directories, which are also in memory.
directoryBytes :: FolderStats -> Word64
directoryBytes s = sum (mapMaybe (.directory) s.files)

-- | The state of the folder in words, for people.
folderStatsText :: FolderStats -> Text
folderStatsText s =
  T.unwords
    [ case s.settled of
        Nothing -> "The files hold no block yet."
        Just b -> "The files hold the blocks up to height " <> shown b.height <> ", in " <> size (fileBytes s) <> ".",
      case s.best of
        Nothing -> "The store has no block."
        Just b ->
          "The memory holds the "
            <> (if s.layerSteps == 1 then "newest block" else "newest " <> shown s.layerSteps <> " blocks")
            <> ", up to height "
            <> shown b.height
            <> ", in "
            <> size s.layerBytes
            <> "."
    ]
  where
    shown :: (Show a) => a -> Text
    shown = T.pack . show

-- | Bytes in the largest unit that keeps the number at one or more, with
-- one decimal: @1610612736@ is @1.5 GiB@.
size :: Word64 -> Text
size n = case dropWhile ((> n) . fst) units of
  (unit, name) : _ ->
    let tenths = toInteger n * 10 `div` toInteger unit
     in T.pack (show (tenths `div` 10) <> "." <> show (tenths `mod` 10)) <> " " <> name
  [] -> T.pack (show n) <> (if n == 1 then " byte" else " bytes")
  where
    units = [(1024 ^ (i :: Int), u) | (i, u) <- [(4, "TiB"), (3, "GiB"), (2, "MiB"), (1, "KiB")]]

-------------------------------------------------------------------------------
-- JSON
-------------------------------------------------------------------------------

-- | The state of the folder in JSON, with its schema. Its @text@, and the
-- two sums, are made from the rest: a reader makes them again.
folderStatsJson :: Json FolderStats
folderStatsJson =
  aeson "FolderStats" $
    Schema.object
      [ Schema.field "text" Schema.string,
        Schema.field "best" (Schema.nullable block),
        Schema.field "settled" (Schema.nullable block),
        Schema.field "generation" whole,
        Schema.field "layer-steps" whole,
        Schema.field "layer-bytes" whole,
        Schema.field "kept-steps" whole,
        Schema.field "file-bytes" whole,
        Schema.field "directory-bytes" whole,
        Schema.field "files" . Schema.array $
          Schema.object
            [ Schema.field "table" Schema.string,
              Schema.field "kind" (Schema.enum (map kindName [minBound .. maxBound])),
              Schema.field "recent" Schema.boolean,
              Schema.field "file" Schema.string,
              Schema.field "bytes" whole,
              Schema.field "records" (Schema.nullable whole),
              Schema.field "directory-bytes" (Schema.nullable whole)
            ]
      ]
  where
    whole, block :: Schema
    whole = Schema.integerBetween (Just 0) (Just (toInteger (maxBound :: Word64)))
    block =
      Schema.object
        [ Schema.field "height" (Schema.integerBetween (Just 0) (Just (toInteger (maxBound :: Word32)))),
          Schema.field "hash" (Schema.hexString (Just 64))
        ]

kindName :: TableKind -> Text
kindName = \case
  ArrayTable -> "array"
  SlotsTable -> "slots"
  IndexTable -> "index"
  RunTable -> "run"

instance ToJSON FolderStats where
  toJSON s =
    object
      [ "text" .= folderStatsText s,
        "best" .= s.best,
        "settled" .= s.settled,
        "generation" .= s.generation,
        "layer-steps" .= s.layerSteps,
        "layer-bytes" .= s.layerBytes,
        "kept-steps" .= s.keptSteps,
        "file-bytes" .= fileBytes s,
        "directory-bytes" .= directoryBytes s,
        "files" .= s.files
      ]

instance FromJSON FolderStats where
  parseJSON = withObject "FolderStats" $ \o ->
    FolderStats
      <$> o .: "best"
      <*> o .: "settled"
      <*> o .: "generation"
      <*> o .: "layer-steps"
      <*> o .: "layer-bytes"
      <*> o .: "kept-steps"
      <*> o .: "files"

instance ToJSON StatsBlock where
  toJSON b = object ["height" .= b.height, "hash" .= b.hash]

instance FromJSON StatsBlock where
  parseJSON = withObject "StatsBlock" $ \o -> StatsBlock <$> o .: "height" <*> o .: "hash"

instance ToJSON TableFile where
  toJSON f =
    object
      [ "table" .= f.table,
        "kind" .= f.kind,
        "recent" .= f.recent,
        "file" .= f.file,
        "bytes" .= f.bytes,
        "records" .= f.records,
        "directory-bytes" .= f.directory
      ]

instance FromJSON TableFile where
  parseJSON = withObject "TableFile" $ \o ->
    TableFile
      <$> o .: "table"
      <*> o .: "kind"
      <*> o .: "recent"
      <*> o .: "file"
      <*> o .: "bytes"
      <*> o .: "records"
      <*> o .: "directory-bytes"

instance ToJSON TableKind where
  toJSON = String . kindName

instance FromJSON TableKind where
  parseJSON = withText "TableKind" $ \t ->
    case [k | k <- [minBound .. maxBound], kindName k == t] of
      k : _ -> return k
      [] -> fail ("not a kind of table: " <> T.unpack t)
