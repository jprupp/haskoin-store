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
-- once, so that the whole build keeps to one budget.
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
-- The pages of files that a group holds are part of its room
-- ('roomUnder'). In a container with a private control-group namespace
-- (@0::\/@), the limit sits at the root @\/sys\/fs\/cgroup\/memory.max@,
-- which is checked too.
-- Only version 2 of the control groups is read, the one of the systemd
-- of today.
--
-- A setting can give the memory of the build instead, and the budget is
-- then the setting.
--
-- == The processors and the open files
--
-- The processors are those that the settings give: the store gives
-- those of the machine. The open files are the limit of the process,
-- which the program raised to the most that the system allows at its
-- start ('raiseOpenFiles'), less those that it has open.
--
-- == The memory that the steps free
--
-- The steps take their buffers with @malloc@ on many threads, and free
-- them at the end of each task. By default, the C library of GNU gives
-- each thread an arena of its own, and keeps what a thread frees at the
-- end of its arena; @malloc_trim@ shrinks the end of the main arena
-- only. The store serves after the build, and would hold that memory as
-- long as it ran. So the build gives back what @malloc@ holds free at its
-- end ('giveBackFreeMemory', called at the end of @bootstrap@ of
-- "Haskoin.Store.Bootstrap"). In a process with the arenas of glibc, such
-- as the server or the tests, it gives back less: what a thread freed at
-- the end of an arena other than the main one stays. The C header says
-- why.
module Haskoin.Store.Settled.Build.Machine
  ( readMachine,
    budgetOf,
    roomUnder,
    raiseOpenFiles,
    openFilesLimit,
    roomForFolder,
    filesShort,
    giveBackFreeMemory,

    -- * The files of the system, read
    kibField,
    controlGroup,
    groupsAbove,
    groupRoomsIn,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (IOException, try)
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (catMaybes, fromMaybe, mapMaybe)
import Haskoin.Store.BlockFiles (BlockReader, Kind (..), fileNumbers)
import Haskoin.Store.Settled.Build.ScanPlan (Machine (..), reservedFiles)
import System.Directory (listDirectory)
import System.FilePath (takeDirectory)
import System.Posix.Resource
  ( Resource (ResourceOpenFiles),
    ResourceLimit (..),
    ResourceLimits (..),
    getResourceLimit,
    setResourceLimit,
  )
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | What the machine gives a build that has its map, with the processors
-- that the settings give, and the memory of the build that they give, if
-- they do.
readMachine :: Int -> Maybe Int -> IO Machine
readMachine processors memory = do
  available <- availableMemory
  limit <- openFilesLimit
  open <- filesOpen
  pure
    Machine
      { processors = max 1 processors,
        memory = budgetOf memory available,
        openFiles = max 0 (limit - open)
      }

-- | The memory budget of the steps, from the memory that a setting gives
-- the build and the memory that the system has available, in bytes: see
-- the head of the module.
budgetOf :: Maybe Int -> Int -> Int
budgetOf setting available = max 0 (fromMaybe (available `div` 2) setting)

-- | The memory that the system can give the process now, in bytes.
availableMemory :: IO Int
availableMemory = do
  system <- procKib "/proc/meminfo" "MemAvailable" >>= maybe (procKib "/proc/meminfo" "MemFree") (pure . Just)
  groups <- groupRooms
  maybe
    (ioError (userError "/proc/meminfo gives neither MemAvailable nor MemFree"))
    (pure . minimum . (: groups))
    system

-- | The room under the memory limit of the control group of the process,
-- and of each group above it that has a limit, in bytes.
groupRooms :: IO [Int]
groupRooms = groupRoomsIn "/proc/self/cgroup" "/sys/fs/cgroup"

-- | Like 'groupRooms', reading the process's control group from the first
-- path and the cgroup v2 hierarchy from the second.
groupRoomsIn :: FilePath -> FilePath -> IO [Int]
groupRoomsIn procCgroup cgroupRoot =
  readText procCgroup >>= \case
    Just content | Just group <- controlGroup content -> catMaybes <$> mapM room (groupsAbove group)
    _ -> pure []
  where
    room group = do
      limit <- number (group <> "/memory.max")
      used <- number (group <> "/memory.current")
      counts <- fromMaybe "" <$> readText (cgroupRoot <> group <> "/memory.stat")
      pure (roomUnder counts <$> limit <*> used)
    -- A limit of "max" is no number, and no limit
    number file = (>>= readMaybe) <$> readText (cgroupRoot <> file)

-- | The memory that a control group can still give, in bytes, from its
-- @memory.stat@, its limit and the memory it uses. The pages of files
-- that it holds in the page cache count as used there, but the system
-- reclaims them when they are needed, so they are room here, as they are
-- in @MemAvailable@.
roomUnder :: String -> Int -> Int -> Int
roomUnder counts limit used = max 0 (min limit (limit - used + sum (mapMaybe cached (lines counts))))
  where
    cached line = case words line of
      [name, bytes] | name `elem` ["active_file", "inactive_file"] -> readMaybe bytes
      _ -> Nothing

-- | The count of the files that the process has open now.
filesOpen :: IO Int
filesOpen = length <$> listDirectory "/proc/self/fd"

-- | Why the limit of open files leaves too little room for a reader that
-- keeps every block and undo file of this folder open, or 'Nothing': see
-- 'filesShort'. For a store that follows its node, once its database is
-- open.
roomForFolder :: BlockReader -> IO (Maybe String)
roomForFolder r = do
  files <- (+) <$> (length <$> fileNumbers r BlockFile) <*> (length <$> fileNumbers r UndoFile)
  filesShort <$> getNumCapabilities <*> openFilesLimit <*> filesOpen <*> pure files

-- | Whether the files open now, those of the node's folder, and what the
-- program keeps for its other work ('reservedFiles', as the plan of the
-- bootstrap keeps it) fit under the limit; 'Nothing' if they do, and
-- otherwise a sentence that says what to raise.
filesShort ::
  -- | the processors of the program
  Int ->
  -- | the limit of open files
  Int ->
  -- | the files open now: the database's among them
  Int ->
  -- | the block and undo files of the node's folder
  Int ->
  Maybe String
filesShort processors limit open nodeFiles
  | open + need <= limit = Nothing
  | otherwise =
      Just $
        printf
          "The limit of open files of the store is %d, and it needs %d: %d open now, %d block and \
          \undo files of the node, which it keeps open, and %d for its other work. Raise the \
          \limit (LimitNOFILE in systemd, or ulimit -n) to %d or more."
          limit
          (open + need)
          open
          nodeFiles
          (reservedFiles processors)
          (open + need)
  where
    need = nodeFiles + reservedFiles processors

-- | Gives the system back the pages that @malloc@ holds free: see the
-- head of the module. The free end of each arena but the main one stays.
-- With a C library other than the one of GNU it does nothing, and says
-- nothing: musl, which the static build links (docs\/nix.md), has no
-- @malloc_trim@. That build's @malloc@ is mimalloc, which gives back the
-- pages it holds free on its own, shortly after they are freed.
-- @haskoin_store_give_back_free_memory@ of
-- @cbits\/haskoin_store_memory.h@; safe, as it walks every free block.
foreign import ccall safe "haskoin_store_give_back_free_memory"
  giveBackFreeMemory :: IO ()

-- | A size in kB of a file of @\/proc@, in bytes, if the file has it.
procKib :: FilePath -> String -> IO (Maybe Int)
procKib file name = (>>= kibField name) <$> readText file

-- | The text of a file, or 'Nothing' when it cannot be read.
readText :: FilePath -> IO (Maybe String)
readText file =
  either (const Nothing) (Just . BC.unpack)
    <$> (try (BC.readFile file) :: IO (Either IOException BC.ByteString))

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

-- | A control group and each group above it, up to the root (@""@):
-- @\/a\/b@ gives @\/a\/b@, @\/a@ and @""@; @\/@ gives @[""]@. In a
-- container with a private control-group namespace, @\/@ has a
-- @memory.max@ at the root of @\/sys\/fs\/cgroup@; on a host root, where
-- that file does not exist, it is ignored.
groupsAbove :: FilePath -> [FilePath]
groupsAbove group = takeWhile (`notElem` ["/", ".", ""]) (iterate takeDirectory group) <> [""]

-- | Raises the limit of the open files of the process to the most that
-- the system allows it, and gives that limit. The program calls it once,
-- at its start, before it opens anything: the reader of the node's files
-- keeps each file that it reads open ("Haskoin.Store.BlockFiles"), about
-- 11,000 on mainnet, and the database keeps each of its table files open,
-- so the usual limit of 1,024, which a process may raise by itself, is
-- far too small.
raiseOpenFiles :: IO Int
raiseOpenFiles = do
  limits <- getResourceLimit ResourceOpenFiles
  -- A system that refuses leaves the limit as it was
  _ <- try (setResourceLimit ResourceOpenFiles limits {softLimit = limits.hardLimit}) :: IO (Either IOException ())
  openFilesLimit

-- | The limit of the open files of the process, as it is now: for
-- 'Haskoin.Store.Settled.Build.ScanPlan.openFiles'. A limit that the
-- system does not tell is given as 1,024.
openFilesLimit :: IO Int
openFilesLimit = count . (.softLimit) <$> getResourceLimit ResourceOpenFiles
  where
    count = \case
      ResourceLimit files -> fromIntegral (min files 1000000000)
      ResourceLimitInfinity -> 1000000000
      ResourceLimitUnknown -> 1024
