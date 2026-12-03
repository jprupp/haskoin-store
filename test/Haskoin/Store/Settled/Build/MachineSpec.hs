-- | What the first build reads of the machine: the sizes of the files
-- of @\/proc@, the control group of the process, and the budget of the
-- steps; and the memory that malloc gives back at the end of a build.
module Haskoin.Store.Settled.Build.MachineSpec (spec) where

import Control.Concurrent (forkOS)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (SomeException, finally, throwIO, try)
import Control.Monad (forM, replicateM, unless)
import Data.Maybe (isJust)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Marshal.Utils (fillBytes)
import Haskoin.Store.Settled.Build.Machine
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Test.Hspec

spec :: Spec
spec = do
  describe "budgetOf" $ do
    it "gives half of the memory that the system has available, without a setting" $
      budgetOf Nothing 1000 8000 `shouldBe` 4000
    it "gives the memory of the setting less what the build holds after its map" $
      -- 5,000 − 1,200
      budgetOf (Just 5000) 1200 8000 `shouldBe` 3800
    it "gives the whole setting when the process gave memory back during the map" $
      budgetOf (Just 5000) (-300) 8000 `shouldBe` 5000
    it "gives no memory when the map holds more than the setting" $
      budgetOf (Just 1000) 1200 8000 `shouldBe` 0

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
      controlGroup "0::/user.slice/user-1000.slice/run-1.scope\n" `shouldBe` Just "/user.slice/user-1000.slice/run-1.scope"
    it "gives nothing for the lines of version 1 alone" $
      controlGroup "12:memory:/user.slice\n11:cpu:/user.slice\n" `shouldBe` Nothing

  describe "groupsAbove" $ do
    it "gives a group and each group above it, without the root" $
      groupsAbove "/user.slice/user-1000.slice/run-1.scope" `shouldBe` ["/user.slice/user-1000.slice/run-1.scope", "/user.slice/user-1000.slice", "/user.slice"]
    it "gives no group for the root" $
      groupsAbove "/" `shouldBe` []

  describe "giveBackFreeMemory" $ do
    child <- runIO (isJust <$> lookupEnv childVariable)
    if child
      then it childItem givesBack
      else it "gives back what a thread freed, in a process of one arena whose heap is in use" $ do
        (code, out, err) <- inChild
        unless (code == ExitSuccess) $
          expectationFailure (unlines ["the child process ended " <> show code, out, err])
  where
    mib = 1024 * 1024 :: Int
    -- The test runs in a process of its own: this program again, which
    -- runs only the item 'childItem' when the variable is set. In the
    -- suite, a new thread takes whichever arena of malloc glibc gives it,
    -- often one that other threads used, and malloc_trim does not shrink
    -- the free end of an arena other than the main one: the test failed
    -- so on the owner's server. The child has one arena, the main one, as
    -- the program of the bootstrap has (glibc's tunable here,
    -- cbits/haskoin_store_one_arena.c there), and the bootstrap is the
    -- only program that calls giveBackFreeMemory.
    childVariable = "HASKOIN_STORE_GIVE_BACK_CHILD"
    childItem = "in a process of its own"
    inChild = do
      self <- getExecutablePath
      outer <- filter ((`notElem` [childVariable, "GLIBC_TUNABLES"]) . fst) <$> getEnvironment
      tunables <- maybe "" (<> ":") <$> lookupEnv "GLIBC_TUNABLES"
      let vars = [(childVariable, "1"), ("GLIBC_TUNABLES", tunables <> "glibc.malloc.arena_max=1")]
          path = "/Haskoin.Store.Settled.Build.Machine/giveBackFreeMemory/" <> childItem <> "/"
      -- --fail-on=empty: a path that names no item fails, rather than pass
      readCreateProcessWithExitCode (proc self ["--fail-on=empty", "--match", path]) {env = Just (vars <> outer)} ""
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
      -- At least 12 MiB, since the process moves meanwhile. With the
      -- arenas of glibc for many threads, the same steps in the same heap
      -- gave back between nothing and 1 MiB: malloc_trim does not shrink
      -- the free end of an arena other than the main one. The suite saw
      -- 8 KiB on the owner's server.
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
