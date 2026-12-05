{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.Machine
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the machine gives the first build: processors, memory and open
-- files, read from the system once, after the map of the chain.
--
-- == The problem
--
-- The plans of the steps are pure: each takes a
-- t'Haskoin.Store.Settled.Build.ScanPlan.Machine'. The first build reads it
-- once, so that the whole build keeps to one budget. Each step gets it
-- with the memory less what the process holds beyond what it held then
-- ('residentBytes'): a step can leave memory in the process that neither
-- the collector nor the C library gives back to the system, and the
-- budget is for the whole build.
--
-- == The memory
--
-- The budget of the steps is half of the memory that the system has
-- available after the map (@MemAvailable@ of @\/proc\/meminfo@, or
-- @MemFree@ on a kernel older than 3.14), and the other half is left to
-- the pages of the files, which the steps read and write by the hundred
-- gigabytes. The map is not in the budget: it stays in memory for the
-- whole build.
--
-- A process in a control group with a limit of memory, as in a
-- container or under @systemd-run -p MemoryMax=@, sees the memory of the
-- whole machine in @\/proc\/meminfo@, and a budget from it would have
-- the process killed. So the room under the limit of its group, and of
-- each group above it that has one, counts instead when it is smaller.
-- Only version 2 of the control groups is read, the one of the systemd
-- of today.
--
-- A setting can give the memory of the whole build instead, the map
-- included. The budget is then that less what the process grew by
-- during the map: its resident memory (@VmRSS@ of
-- @\/proc\/self\/status@, 'residentBytes') after the map, less the one
-- before. What the process held before the build is not the build's.
-- The program builds at its start and holds little then, but a process
-- that runs other things holds memory that the build cannot use, as a
-- test process holds what the specs before it left. Rejected: the
-- setting as the memory of the whole process, which it was. In a
-- process that held more than the setting, the budget was nothing, and
-- step 4 refused a bucket of a few kilobytes.
--
-- == The processors and the open files
--
-- The processors are those of the runtime
-- ('Control.Concurrent.getNumCapabilities', which @+RTS -N@ sets),
-- unless a setting gives fewer or more. The open files are the hard
-- limit of the process ('raiseOpenFiles'), less those that it has open.
--
-- == The memory that the steps free
--
-- The steps take their buffers with @malloc@ on many threads, and free
-- them at the end of each task. By default, the C library of GNU gives
-- each thread an arena of its own, and keeps what a thread frees at the
-- end of its arena; @malloc_trim@ shrinks the end of the main arena
-- only. The program serves after the build, and held that memory as long
-- as it ran: 1,414 MiB after a whole build of testnet4 on 24 cores, where
-- a start on the built index holds 329 MiB. So the program of the
-- bootstrap, the only one that built, had one arena, which a constructor
-- in C set when the program loaded, before the runtime started its
-- threads (that program and its constructor are deleted), and the build
-- gives back what @malloc@ holds free at its end ('giveBackFreeMemory'):
-- the program then held 375 MiB. In a process with the arenas of glibc, such as the
-- server or the tests, it gives back less: what a thread freed at the
-- end of an arena other than the main one stays, below 32 MiB an arena.
-- Between the steps, a step can still take again what the steps before it
-- freed, which its budget takes out ('residentBytes'). The C header says
-- what was measured and rejected.
module Haskoin.Store.Settled.Build.Machine
  ( readMachine,
    budgetOf,
    raiseOpenFiles,
    residentBytes,
    giveBackFreeMemory,

    -- * The files of the system, read
    kibField,
    controlGroup,
    groupsAbove,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (IOException, try)
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (catMaybes, fromMaybe)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..))
import System.Directory (listDirectory)
import System.FilePath (takeDirectory)
import System.Posix.Resource (Resource (ResourceOpenFiles), ResourceLimit (..), ResourceLimits (..), getResourceLimit, setResourceLimit)
import Text.Read (readMaybe)

-- | What the machine gives a build that has its map, with the processors
-- and the memory of the whole build that the settings give, if they do,
-- and the bytes that the build holds already: what the process grew by
-- during the map. Raises the limit of the open files.
readMachine :: Maybe Int -> Maybe Int -> Int -> IO Machine
readMachine processors memory held = do
  capabilities <- getNumCapabilities
  available <- availableMemory
  limit <- raiseOpenFiles
  open <- length <$> listDirectory "/proc/self/fd"
  pure
    Machine
      { processors = max 1 (fromMaybe capabilities processors),
        memory = budgetOf memory held available,
        openFiles = max 0 (limit - open)
      }

-- | The memory budget of the steps, from the memory that a setting gives
-- the whole build, what the build holds already, and the memory that
-- the system has available, in bytes: see the head of the module.
budgetOf :: Maybe Int -> Int -> Int -> Int
budgetOf setting held available = max 0 (maybe (available `div` 2) (subtract (max 0 held)) setting)

-- | The memory that the system can give the process now, in bytes.
availableMemory :: IO Int
availableMemory = do
  system <- procKib "/proc/meminfo" "MemAvailable" >>= maybe (procKib "/proc/meminfo" "MemFree") (pure . Just)
  groups <- groupRooms
  maybe (ioError (userError "/proc/meminfo gives neither MemAvailable nor MemFree")) (pure . minimum . (: groups)) system

-- | The room under the memory limit of the control group of the process,
-- and of each group above it that has a limit, in bytes.
groupRooms :: IO [Int]
groupRooms =
  readText "/proc/self/cgroup" >>= \case
    Just content | Just group <- controlGroup content -> catMaybes <$> mapM room (groupsAbove group)
    _ -> pure []
  where
    room group = do
      limit <- number (group <> "/memory.max")
      used <- number (group <> "/memory.current")
      pure ((-) <$> limit <*> used)
    -- A limit of "max" is no number, and no limit
    number file = (>>= readMaybe) <$> readText ("/sys/fs/cgroup" <> file)

-- | The memory that the process holds now, in bytes: @VmRSS@ of
-- @\/proc\/self\/status@. The budgets of the build take it out of what
-- they may use, so it raises when the system does not say, rather than
-- count the process as holding nothing: an error reading the file is
-- raised as it is, and a file without the field names it.
residentBytes :: IO Int
residentBytes = do
  status <- BC.readFile "/proc/self/status"
  case kibField "VmRSS" (BC.unpack status) of
    Just bytes -> pure bytes
    Nothing -> error "residentBytes: /proc/self/status has no VmRSS field in kB"

-- | Gives the system back every whole page that @malloc@ holds free, in
-- a process of one arena: see the head of the module. With more arenas,
-- the free end of each arena but the main one stays. With a C library other than the one of
-- GNU, it does nothing. @haskoin_store_give_back_free_memory@ of
-- @cbits\/haskoin_store_memory.h@; safe, as it walks every free block.
foreign import ccall safe "haskoin_store_give_back_free_memory"
  giveBackFreeMemory :: IO ()

-- | A size in kB of a file of @\/proc@, in bytes, if the file has it.
procKib :: FilePath -> String -> IO (Maybe Int)
procKib file name = (>>= kibField name) <$> readText file

-- | The text of a file, or 'Nothing' when it cannot be read.
readText :: FilePath -> IO (Maybe String)
readText file = either (const Nothing) (Just . BC.unpack) <$> (try (BC.readFile file) :: IO (Either IOException BC.ByteString))

-- | A field of a file of @\/proc@ that gives a size in kB, which are
-- KiB, in bytes: @VmRSS:   1234 kB@ gives 1,263,616.
kibField :: String -> String -> Maybe Int
kibField name content = case [value | field : value : _ <- map words (lines content), field == name <> ":"] of
  value : _ -> (* 1024) <$> readMaybe value
  [] -> Nothing

-- | The control group of version 2 of a process, from the text of its
-- @\/proc\/PID\/cgroup@: the path of the line @0::PATH@.
controlGroup :: String -> Maybe FilePath
controlGroup content = case [path | '0' : ':' : ':' : path <- lines content] of
  path : _ -> Just path
  [] -> Nothing

-- | A control group and each group above it, without the root, which
-- has no limit: @\/a\/b@ gives @\/a\/b@ and @\/a@.
groupsAbove :: FilePath -> [FilePath]
groupsAbove = takeWhile (`notElem` ["/", ".", ""]) . iterate takeDirectory

-- | Raises the limit of the open files of the process to the most that
-- the system allows it, and gives that limit: for
-- 'Haskoin.Store.Settled.Build.ScanPlan.openFiles'. The usual limit of 1,024
-- is one that a process may raise by itself. A limit that the system
-- does not tell is given as 1,024.
raiseOpenFiles :: IO Int
raiseOpenFiles = do
  limits <- getResourceLimit ResourceOpenFiles
  -- A system that refuses leaves the limit as it was
  _ <- try (setResourceLimit ResourceOpenFiles limits {softLimit = limits.hardLimit}) :: IO (Either IOException ())
  count . (.softLimit) <$> getResourceLimit ResourceOpenFiles
  where
    count = \case
      ResourceLimit files -> fromIntegral (min files 1000000000)
      ResourceLimitInfinity -> 1000000000
      ResourceLimitUnknown -> 1024
