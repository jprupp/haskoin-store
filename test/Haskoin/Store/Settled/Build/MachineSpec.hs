-- | What the first build reads of the machine: the sizes of the files
-- of @\/proc@, the control group of the process, and the budget of the
-- steps; and the memory that malloc gives back at the end of a build.
module Haskoin.Store.Settled.Build.MachineSpec (spec) where

import Control.Concurrent (forkOS)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (SomeException, finally, throwIO, try)
import Control.Monad (forM, replicateM)
import Data.ByteString.Char8 qualified as BC
import Data.List (isInfixOf)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Marshal.Utils (fillBytes)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Services (inProcessOfItsOwn)
import Haskoin.Store.Settled.Build.Machine
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.Posix.Resource (Resource (..), ResourceLimit (..), ResourceLimits (..), getResourceLimit)
import Test.Hspec

spec :: Spec
spec = do
  describe "budgetOf" $ do
    it "gives half of the memory that the system has available, without a setting" $
      budgetOf Nothing 8000 `shouldBe` 4000
    it "gives the memory of the setting" $
      budgetOf (Just 5000) 8000 `shouldBe` 5000
    it "gives no memory for a negative setting" $
      budgetOf (Just (-1)) 8000 `shouldBe` 0

  describe "roomUnder" $ do
    it "counts the pages of files that a control group holds as room, and no other count" $
      roomUnder "anon 300\nfile 650\ninactive_file 400\nactive_file 200\n" 2000 1000 `shouldBe` 1600
    it "is the limit less the memory used when the counts cannot be read" $
      roomUnder "" 2000 1000 `shouldBe` 1000
    it "clamps between 0 and the limit" $ do
      roomUnder "active_file 900\n" 2000 500 `shouldBe` 2000
      roomUnder "" 1000 1500 `shouldBe` 0

  describe "the limit of open files" $ do
    it "is raised to the hard limit, and read as it is after" $ do
      raised <- raiseOpenFiles
      openFilesLimit `shouldReturn` raised
      hard <- getResourceLimit ResourceOpenFiles
      case hard.hardLimit of
        ResourceLimit n -> raised `shouldBe` fromIntegral (min n 1000000000)
        _ -> pure ()
    it "holds the files open, the node's and 4 for each processor and 64 more" $
      -- 8 processors: 96 for the other work
      filesShort 8 1100 900 104 `shouldBe` Nothing
    it "is short by one file, and says the limit, the need and LimitNOFILE" $
      case filesShort 8 1100 901 104 of
        Nothing -> expectationFailure "1,101 files fit under a limit of 1,100"
        Just why -> do
          why `shouldSatisfy` isInfixOf "is 1100, and it needs 1101"
          why `shouldSatisfy` isInfixOf "104 block and undo files"
          why `shouldSatisfy` isInfixOf "LimitNOFILE"

  describe "kibField" $ do
    it "gives a size of /proc in bytes: 1,234 kB are 1,263,616 bytes" $
      -- 1,234 × 1,024
      kibField "VmRSS" "Name:\tx\nVmRSS:\t    1234 kB\nVmHWM:\t 99 kB\n" `shouldBe` Just 1263616
    it "gives nothing for a field that the file does not have" $
      kibField "MemAvailable" "MemTotal: 10 kB\nMemFree: 5 kB\n" `shouldBe` Nothing
    it "does not take a field whose name starts with the name" $
      kibField "Mem" "MemTotal: 10 kB\n" `shouldBe` Nothing

  describe "controlGroup" $ do
    it "gives the path of the line of version 2" $
      controlGroup "0::/user.slice/user-1000.slice/run-1.scope\n"
        `shouldBe` Just "/user.slice/user-1000.slice/run-1.scope"
    it "gives the root path in a container with a private cgroup namespace" $
      controlGroup "0::/\n" `shouldBe` Just "/"
    it "gives nothing for the lines of version 1 alone" $
      controlGroup "12:memory:/user.slice\n11:cpu:/user.slice\n" `shouldBe` Nothing

  describe "groupsAbove" $ do
    it "gives a group and each group above it, including the root" $
      groupsAbove "/user.slice/user-1000.slice/run-1.scope"
        `shouldBe` ["/user.slice/user-1000.slice/run-1.scope", "/user.slice/user-1000.slice", "/user.slice", ""]
    it "gives the root for a private container namespace (/)" $
      groupsAbove "/" `shouldBe` [""]

  describe "groupRoomsIn" $ do
    it "reads the container root memory.max and memory.stat when /proc/self/cgroup is 0::/" $
      withSystemTempDirectory "haskoin-store-cgroup-" $ \dir -> do
        let procCgroup = dir </> "cgroup"
            cgroupRoot = dir </> "sys"
        createDirectoryIfMissing True cgroupRoot
        writeFile procCgroup "0::/\n"
        writeFile (cgroupRoot </> "memory.max") "1000000\n"
        writeFile (cgroupRoot </> "memory.current") "700000\n"
        writeFile (cgroupRoot </> "memory.stat") "anon 400000\nactive_file 100000\ninactive_file 200000\n"
        groupRoomsIn procCgroup cgroupRoot `shouldReturn` [600000]
    it "ignores a root without memory.max or with max" $
      withSystemTempDirectory "haskoin-store-cgroup-" $ \dir -> do
        let procCgroup = dir </> "cgroup"
            cgroupRoot = dir </> "sys"
        createDirectoryIfMissing True cgroupRoot
        writeFile procCgroup "0::/\n"
        groupRoomsIn procCgroup cgroupRoot `shouldReturn` []
        writeFile (cgroupRoot </> "memory.max") "max\n"
        writeFile (cgroupRoot </> "memory.current") "1000\n"
        groupRoomsIn procCgroup cgroupRoot `shouldReturn` []

  describe "giveBackFreeMemory" $
    -- A process of its own: in the suite, a new thread takes whichever
    -- arena of malloc glibc gives it, often one that other threads used,
    -- and malloc_trim does not shrink the free end of an arena other than
    -- the main one. The child has one arena, the main one, as the program
    -- of the bootstrap had (glibc's tunable here), and only a bootstrap
    -- calls giveBackFreeMemory.
    inProcessOfItsOwn
      [("GLIBC_TUNABLES", "glibc.malloc.arena_max=1")]
      "gives back what a thread freed, in a process of one arena whose heap is in use"
      givesBack
  where
    mib = 1024 * 1024 :: Int
    givesBack = withUsedHeap $ do
      raiseLimits
      (holding, kept) <- onNewThread $ do
        -- 16 blocks of 1 MiB, each written whole so that its pages are
        -- resident, and a small block after each, which stays. In a used
        -- heap, the small blocks, and those of residentBytes, come from
        -- free chunks of the arena: the big ones are side by side at its
        -- end, and freed they join the free end, which free() keeps up to
        -- 32 MiB of
        blocks <- replicateM 16 ((,) <$> mallocBytes mib <*> mallocBytes 64)
        mapM_ (\(block, _) -> fillBytes block 1 mib) blocks
        holding <- residentBytes
        mapM_ (free . fst) blocks
        pure (holding, map snd blocks)
      giveBackFreeMemory
      held <- residentBytes
      mapM_ free kept
      -- 16 blocks of 1 MiB are 16 MiB, of which 15.9 MiB of whole pages.
      -- At least 12 MiB, since the process moves meanwhile.
      -- both readings, so that a failure says which one moved
      (holding, held, holding - held >= 12 * 1024 * 1024) `shouldSatisfy` (\(_, _, enough) -> enough)
    -- A heap as a bootstrap has it in its course: 128 MiB live, and 64
    -- threads of the system alive, each of which took 4,096 blocks of
    -- malloc, from 16 bytes to 2 KiB, and freed half of them. What malloc
    -- holds free then is given back first, so that the test counts only
    -- what its own steps free.
    withUsedHeap action = do
      live <- mallocBytes (128 * mib)
      fillBytes live 1 (128 * mib)
      stop <- newEmptyMVar
      ready <- replicateM 64 newEmptyMVar
      mapM_ (forkOS . leaveFree stop) ready
      mapM_ takeMVar ready
      giveBackFreeMemory
      action `finally` (putMVar stop () >> free live)
    leaveFree stop ready = do
      pairs <- forM [0 .. 2047] $ \i -> (,) <$> mallocBytes (16 * (1 + i `mod` 128)) <*> mallocBytes 64
      mapM_ (free . fst) pairs
      putMVar ready ()
      () <- readMVar stop
      mapM_ (free . snd) pairs
    -- A block of 16 MiB, which malloc maps alone, freed: as in a build,
    -- malloc then takes the blocks below that size from its arenas, and
    -- keeps up to 32 MiB free at the end of an arena
    raiseLimits = mallocBytes (16 * mib) >>= free
    -- On a new thread of the system, which has never called malloc
    onNewThread :: IO a -> IO a
    onNewThread action = do
      done <- newEmptyMVar
      _ <- forkOS (try action >>= putMVar done)
      takeMVar done >>= either (throwIO :: SomeException -> IO a) pure

-- | The memory that the process holds now, in bytes: @VmRSS@ of
-- @\/proc\/self\/status@.
residentBytes :: IO Int
residentBytes = do
  status <- BC.readFile "/proc/self/status"
  case kibField "VmRSS" (BC.unpack status) of
    Just bytes -> pure bytes
    Nothing -> error "residentBytes: /proc/self/status has no VmRSS field in kB"
