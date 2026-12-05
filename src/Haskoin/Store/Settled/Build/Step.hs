{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Step
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the steps of the first build after the map of the chain share:
-- what each is given, and how a step starts from nothing. A step that
-- stops is run again from nothing: nothing of a run that stopped is used
-- again.
module Haskoin.Store.Settled.Build.Step
  ( -- * What a step is given
    Settings (..),

    -- * The steps
    Step (..),
    stepFolder,
    indexFiles,

    -- * A step that starts over
    startOver,
  )
where

import Haskoin.Store.Settled.Build.Drive (removeIfThere)
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..), scanFolder, txsFile)
import Haskoin.Store.Settled.Build.ScanPlan (Machine)
import Haskoin.Store.Settled.Build.SpendersFiles (blocksFile, spendersFile, spendersFolder)
import System.Directory (createDirectoryIfMissing, removePathForcibly)

-- | What each step of the first build is given besides the node's
-- files.
data Settings = Settings
  { -- | the folder of the index and the folder of the temporary files
    folders :: !ScanFolders,
    -- | the processors, the memory and the open files that the step may
    -- use
    machine :: !Machine
  }
  deriving (Eq, Show)

-- | A step of the first build that writes files.
data Step
  = -- | step 2: the scan of the blocks ("Haskoin.Store.Settled.Build.Scan")
    ScanStep
  | -- | step 3: the table of blocks, the spenders and the bits of the
    -- unspent outputs ("Haskoin.Store.Settled.Build.Spenders")
    SpendersStep
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The folder of a step in the build folder, where its temporary files
-- are. Nothing else writes there.
stepFolder :: ScanFolders -> Step -> FilePath
stepFolder folders = \case
  ScanStep -> scanFolder folders
  SpendersStep -> spendersFolder folders

-- | The files that a step writes to the index folder.
indexFiles :: ScanFolders -> Step -> [FilePath]
indexFiles folders = \case
  ScanStep -> [txsFile folders]
  SpendersStep -> [spendersFile folders, blocksFile folders]

-- | Deletes all that a step writes, and makes its folders again, empty.
startOver :: ScanFolders -> Step -> IO ()
startOver folders step = do
  createDirectoryIfMissing True folders.index
  removePathForcibly (stepFolder folders step)
  mapM_ removeIfThere (indexFiles folders step)
  createDirectoryIfMissing True (stepFolder folders step)
