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
-- what each is given, which step reads the files of which, and how a
-- step starts over.
--
-- == The problem
--
-- Each step writes its files, then a marker that says that they are
-- complete ("Haskoin.Store.Settled.Build.Drive"). A run of a step that finds
-- its marker for the chain of the build does nothing, and any other run
-- deletes what the step wrote and starts it again. The files of a step
-- are made from the files of the steps before it. So a step that starts
-- again makes the files of the steps after it out of date, even when
-- they are complete: a marker of step 3 that a step 2 of before left
-- would name the same tip as the new marker of step 2.
--
-- == One rule for the markers
--
-- * The first line of a marker names its step and the version of its
--   layout, and a reader refuses any other: a new version of a step
--   makes it run again.
-- * A step that starts over deletes the manifest of the index and the
--   markers of the steps that read its files, before its own marker and
--   before any file ('startOver'). So a step that runs again makes each
--   step after it run again, and the index is complete again only when
--   the last one is.
-- * A step looks at each file that it reads before it deletes anything
--   of its own ('Haskoin.Store.Settled.Build.Drive.sizesDiffer'): a step that
--   cannot run leaves the folders as they are.
--
-- The order of the steps is 2, then 3 and 5 in any order, then 4. Step
-- 1, the map of the chain, writes no file.
module Haskoin.Store.Settled.Build.Step
  ( -- * What a step is given
    Settings (..),

    -- * The steps
    Step (..),
    stepNumber,
    stepFolder,
    stepMarker,
    indexFiles,
    laterSteps,

    -- * The parts of step 2 that the build deletes
    readersOf,
    deletedInput,
    describeDeleted,

    -- * A step that starts over
    startOver,
  )
where

import Control.Monad (forM_)
import Data.List (find)
import Haskoin.Store.Settled.Build.AddressesFiles (addressKeysFile, addressesFile, addressesFolder, addressesMarkerFile)
import Haskoin.Store.Settled.Build.Drive (removeDurably, removeIfThere)
import Haskoin.Store.Settled.Build.ScanFiles (Marker (..), ScanFolders (..), ScanPart (..), markerFile, partName, scanFolder, txsFile)
import Haskoin.Store.Settled.Build.ScanPlan (Machine)
import Haskoin.Store.Settled.Build.SpendersFiles (blocksFile, spendersFile, spendersFolder, spendersMarkerFile)
import Haskoin.Store.Settled.Build.TxidsFiles (txidKeysFile, txidsFile, txidsFolder, txidsMarkerFile)
import Haskoin.Store.Settled.Files.Manifest (manifestPath)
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
  | -- | step 5: the file of transaction ids
    -- ("Haskoin.Store.Settled.Build.Txids")
    TxidsStep
  | -- | step 4: the address file ("Haskoin.Store.Settled.Build.Addresses")
    AddressesStep
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The number of a step in the design: 2, 3, 5 or 4.
stepNumber :: Step -> Int
stepNumber = \case
  ScanStep -> 2
  SpendersStep -> 3
  TxidsStep -> 5
  AddressesStep -> 4

-- | The folder of a step in the build folder, where its temporary files
-- and its marker are. Nothing else writes there.
stepFolder :: ScanFolders -> Step -> FilePath
stepFolder folders = \case
  ScanStep -> scanFolder folders
  SpendersStep -> spendersFolder folders
  TxidsStep -> txidsFolder folders
  AddressesStep -> addressesFolder folders

-- | The marker of a step.
stepMarker :: ScanFolders -> Step -> FilePath
stepMarker folders = \case
  ScanStep -> markerFile folders
  SpendersStep -> spendersMarkerFile folders
  TxidsStep -> txidsMarkerFile folders
  AddressesStep -> addressesMarkerFile folders

-- | The files that a step writes to the index folder.
indexFiles :: ScanFolders -> Step -> [FilePath]
indexFiles folders = \case
  ScanStep -> [txsFile folders]
  SpendersStep -> [spendersFile folders, blocksFile folders]
  TxidsStep -> [txidsFile folders, txidKeysFile folders]
  AddressesStep -> [addressesFile folders, addressKeysFile folders]

-- | The steps that read the files of a step, or the files of a step
-- that reads them, in the order of the build.
laterSteps :: Step -> [Step]
laterSteps = \case
  ScanStep -> [SpendersStep, TxidsStep, AddressesStep]
  SpendersStep -> [AddressesStep]
  TxidsStep -> [AddressesStep]
  AddressesStep -> []

-- | The steps that read a part of the temporary files of step 2: the
-- build deletes it when they are all complete.
readersOf :: ScanPart -> [Step]
readersOf = \case
  SpendRecords -> [SpendersStep]
  IdStarts -> [SpendersStep, TxidsStep]

-- | The first part that a step reads and that the marker of step 2 says
-- is deleted: the step cannot run, and step 2 must run again.
deletedInput :: Step -> Marker -> Maybe ScanPart
deletedInput step scanned = find ((step `elem`) . readersOf) scanned.released

-- | The message of a step that needs a part that the build deleted.
describeDeleted :: ScanPart -> String
describeDeleted part = "The build deleted " <> partName part <> " when the steps that read them were complete. The build must start again from the scan of the blocks."

-- | Deletes all that a step writes, and makes its folders again, empty.
-- The manifest and the markers of the later steps go first, then the
-- marker of the step, each removal on the drive before the next: a
-- marker never stands beside files that are not whole, nor beside files
-- that were made from files that are gone.
startOver :: ScanFolders -> Step -> IO ()
startOver folders step = do
  createDirectoryIfMissing True (stepFolder folders step)
  createDirectoryIfMissing True folders.index
  removeDurably (manifestPath folders.index)
  forM_ (reverse (laterSteps step) <> [step]) (removeDurably . stepMarker folders)
  removePathForcibly (stepFolder folders step)
  mapM_ removeIfThere (indexFiles folders step)
  createDirectoryIfMissing True (stepFolder folders step)
