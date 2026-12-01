-- | What the first build reads of the machine: the sizes of the files
-- of @\/proc@, the control group of the process, and the budget of the
-- steps; and the memory that malloc gives back at the end of a build.
module Haskoin.Store.Settled.Build.MachineSpec (spec) where

import Control.Concurrent (forkOS)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (SomeException, throwIO, try)
import Control.Monad (replicateM)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Marshal.Utils (fillBytes)
import Haskoin.Store.Settled.Build.Machine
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
    it "gives back the blocks that a thread freed between blocks still in use" $ do
      raiseLimits
      (holding, kept) <- onNewThread $ do
        -- 16 blocks of 1 MiB, each written whole so that its pages are
        -- resident, and a small block after each, which stays: free()
        -- alone gives none of them back
        blocks <- replicateM 16 ((,) <$> mallocBytes mib <*> mallocBytes 64)
        mapM_ (\(block, _) -> fillBytes block 1 mib) blocks
        holding <- residentBytes
        mapM_ (free . fst) blocks
        pure (holding, map snd blocks)
      giveBackFreeMemory
      held <- residentBytes
      mapM_ free kept
      -- 16 blocks of 1 MiB are 16 MiB, of which each gives back its whole
      -- pages, 255 of 4 KiB at least: 15.9 MiB. At least 15 MiB,
      -- 15,728,640 bytes, since the process moves meanwhile
      holding - held `shouldSatisfy` (>= 15728640)
    it "gives back the blocks that a thread freed at the end of its memory" $ do
      raiseLimits
      holding <- onNewThread $ do
        -- 16 blocks of 1 MiB, written whole, all freed: in an arena of
        -- the thread's own, they would stay at its end
        blocks <- replicateM 16 (mallocBytes mib)
        mapM_ (\block -> fillBytes block 1 mib) blocks
        holding <- residentBytes
        mapM_ free blocks
        pure holding
      giveBackFreeMemory
      held <- residentBytes
      -- 16 MiB; at least 15 MiB, 15,728,640 bytes
      holding - held `shouldSatisfy` (>= 15728640)
  where
    mib = 1024 * 1024 :: Int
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
