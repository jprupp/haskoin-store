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
-- The types and the JSON are those of haskoin-client, of its type t'DbStats'.
--
-- The figures are of one view of the folder, so they agree with each
-- other. They cost the reading of the sizes of some thirty files, and no
-- read of a table.
module Haskoin.Store.Database.Stats
  ( folderStats,
  )
where

import Control.Exception (IOException, throwIO, try)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Word (Word64)
import Haskoin.Store.Codec (decodeSmall)
import Haskoin.Store.Data (DbBlock (..), DbFile (..), DbFileKind (..), DbStats (..))
import Haskoin.Store.Database.Folder (Folder (..), FolderFailure (..))
import Haskoin.Store.Exception (bracket)
import Sediment (StepId (..))
import Sediment qualified as S
import Sediment.Handle (Opened (..), Sediment (..), View (..))
import Sediment.Manifest (FileName, fileNameText)
import Sediment.Manifest.Typed
  ( ArrayEntry (..),
    IndexEntry (..),
    Manifest (..),
    RunEntry (..),
    SlotsEntry (..),
    Tier (..),
  )
import Sediment.Recent qualified as Recent
import System.Directory (getFileSize)
import System.FilePath ((</>))

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | The state of the folder now.
--
-- The sizes are read by the names of the files. A fold may replace a file,
-- and delete it, after the view was taken: the state is then read again,
-- from the view that the fold made. A file that is missing with no newer
-- view is thrown.
folderStats :: Folder -> IO DbStats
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
    attempt :: IO (Word64, Either IOException DbStats)
    attempt = withView $ \view -> do
      let manifest = view.opened.manifest
      settled <- traverse (\(height, hash) -> blockOf StepId {height, hash}) manifest.step
      best <- traverse blockOf (S.viewStep view)
      files <- try (filesOf manifest)
      return
        ( manifest.generation,
          ( \fs ->
              DbStats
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
    blockOf :: StepId -> IO DbBlock
    blockOf step = case decodeSmall step.hash of
      Right hash -> return DbBlock {height = step.height, hash}
      Left e -> throwIO (BrokenBlocks ("the hash of a step: " <> e))
    filesOf :: Manifest -> IO [DbFile]
    filesOf m =
      concat
        <$> sequence
          [ mapM (\e -> tableFile e.name ArrayFile Base e.file (Just e.count) Nothing) m.arrays,
            mapM (\e -> tableFile e.name SlotsFile Base e.file (Just e.count) Nothing) m.slots,
            mapM (\e -> tableFile e.name IndexFile e.tier e.file (Just e.count) (Just e.directory)) m.indexes,
            -- what the manifest counts of a run is its bytes
            mapM (\e -> tableFile e.name RunFile e.tier e.file Nothing (Just e.keys)) m.runs
          ]
    tableFile name kind tier file records beside = do
      bytes <- sizeOf file
      directory <- traverse sizeOf beside
      return
        DbFile
          { table = T.decodeLatin1 name,
            kind,
            recent = tier == Recent,
            file = T.pack (fileNameText file),
            bytes,
            records,
            directory
          }
    sizeOf :: FileName -> IO Word64
    sizeOf name = fromIntegral <$> getFileSize (folder.sediment.folder </> fileNameText name)
