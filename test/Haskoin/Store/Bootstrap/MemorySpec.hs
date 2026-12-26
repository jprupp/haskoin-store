-- | What the build of a sediment folder plans to hold for a chain the size
-- of Bitcoin's.
module Haskoin.Store.Bootstrap.MemorySpec (spec) where

import Control.Monad (forM_)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Bootstrap (folderMemory)
import Haskoin.Store.Settled.Build.ScanPlan
import Test.Hspec

-- | Sizes of the order of Bitcoin's.
mainnet :: ChainSize
mainnet =
  ChainSize
    { blocks = 930000,
      transactions = 1400000000,
      blockBytes = 780000000000,
      largestScan = 250000000
    }

planOf :: Machine -> Plan
planOf machine = planScan machine mainnet (VU.generate 930001 (* 1505))

spec :: Spec
spec = describe "the memory of a build of a sediment folder" $ do
  let machine processors memory = Machine {processors, memory, openFiles = 16384}
      gigabyte = 1000000000
  it "is what it is allowed, up to 1 GiB and 320 MiB for each processor" $
    [folderMemory (machine 24 (n * gigabyte)) | n <- [4, 8, 16]] `shouldBe` [4000000000, 8000000000, 9126805504]
  it "is up to 4 GiB with few processors" $
    [folderMemory (machine processors (n * gigabyte)) | (processors, n) <- [(4, 3), (4, 16), (1, 16), (10, 16)]]
      `shouldBe` [3000000000, 4294967296, 4294967296, 4429185024]
  it "still gives each processor a file to scan at the most that it plans" $
    forM_ [1, 4, 8, 24, 64] $ \processors -> do
      let capped = machine processors (folderMemory (machine processors maxBound))
          plan = planOf capped
      plan.scanners `shouldSatisfy` (>= processors)
      planMemory plan mainnet `shouldSatisfy` (<= capped.memory)
