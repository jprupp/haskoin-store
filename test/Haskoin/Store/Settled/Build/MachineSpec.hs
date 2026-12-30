-- | What the first build reads of the machine: the sizes of the files
-- of @\/proc@, the control group of the process, and the budget of the
-- steps.
module Haskoin.Store.Settled.Build.MachineSpec (spec) where

import Data.List (isInfixOf)
import Haskoin.Store.Settled.Build.Machine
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
    it "bounds inconsistent usage and cache samples by zero and the limit" $ do
      roomUnder "" 100 120 `shouldBe` 0
      roomUnder "active_file 80\n" 100 50 `shouldBe` 100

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
    it "gives nothing for the lines of version 1 alone" $
      controlGroup "12:memory:/user.slice\n11:cpu:/user.slice\n" `shouldBe` Nothing

  describe "groupsAbove" $ do
    it "gives a group and each group above it, including the mount root" $
      groupsAbove "/user.slice/user-1000.slice/run-1.scope"
        `shouldBe` ["/user.slice/user-1000.slice/run-1.scope", "/user.slice/user-1000.slice", "/user.slice", ""]
    it "checks the mount root in a private cgroup namespace" $
      fmap groupsAbove (controlGroup "0::/\n") `shouldBe` Just [""]
