{-# LANGUAGE OverloadedRecordDot #-}

-- | The records of the table of blocks from the map of the regtest
-- chain and totals of step 2. "Haskoin.Store.Settled.Build.SpendersSpec"
-- compares the file that step 3 writes with @chain.json@ and
-- @files.json@.
module Haskoin.Store.Settled.Build.BlocksFileSpec (spec) where

import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainMap)
import Haskoin.Store.Settled.Build.BlocksFile
import Haskoin.Store.Settled.Build.Runs
import Haskoin.Store.Settled.Build.ScanFiles (SettledUndo (..), totalsFile)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..))
import Haskoin.Store.Settled.RegtestData (blocksFolder)
import Haskoin.Store.Settled.RegtestReads (chainOf)
import Haskoin.Store.Settled.Scan.BuildRecord (BlockResult (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "runningCounts" $ do
    it
      "gives each block the sum of the counts of the blocks before it, and the sum of all after the last: 0, \
      \1, 3 and 6 for blocks of 1, 2 and 3 transactions"
      $ runningCounts (.txCount) (VS.fromList [counted 1 2, counted 2 3, counted 3 4])
        `shouldBe` VU.fromList [0, 1, 3, 6]
    it "sums the count that it is asked: 0, 2, 5 and 9 for the outputs of the same blocks" $
      runningCounts (.outputCount) (VS.fromList [counted 1 2, counted 2 3, counted 3 4])
        `shouldBe` VU.fromList [0, 2, 5, 9]
    it "gives 0 alone for no block" $
      runningCounts (.txCount) VS.empty `shouldBe` VU.fromList [0]

  beforeAll loadChainAndTotals . describe "blockEntries" $ do
    it "gives a record for each of the 241 blocks of the chain" $ \(chain, totals) ->
      fmap length (blockEntries chain [] totals) `shouldBe` Right 241
    it
      "takes the undo record of a block from the map: the one at offset 10,116 of rev00003.dat for block \
      \210"
      $ \(chain, totals) ->
        fmap (\entries -> (entries !! 210).undo) (blockEntries chain [] totals)
          `shouldBe` Right (Just (Place 3 10116 27))
    it
      "takes the undo record that the scan chose for a block of a doubt, in the undo file with the number of \
      \its block file, and leaves the other blocks"
      $ \(chain, totals) ->
        -- files.json gives blocks 209 and 211 the records at offsets 3,120
        -- and 10,183 of rev00003.dat
        fmap
          (\entries -> map (\height -> (entries !! height).undo) [209, 210, 211])
          (blockEntries chain [SettledUndo 210 10049 27] totals)
          `shouldBe` Right [Just (Place 3 3120 6889), Just (Place 3 10049 27), Just (Place 3 10183 1)]
    it "refuses the totals of 240 blocks for a chain of 241" $ \(chain, totals) ->
      blockEntries chain [] (VS.take 240 totals)
        `shouldBe` Left "the scan has the totals of 240 blocks, and the chain has 241"
    it "refuses totals that count 3 transactions in block 5, which has 1 in its block file" $ \(chain, totals) ->
      blockEntries chain [] (totals VS.// [(5, counted 3 2)])
        `shouldBe` Left "the scan did not count the transactions that the block file gives block 5"
    it "refuses totals of 4,294,967,296 transactions, whose count does not fit in 4 bytes" $ \(chain, totals) ->
      -- block 5 has 1 transaction of the 530: 529 + 4,294,966,767 =
      -- 4,294,967,296 = 2^32
      blockEntries chain [] (totals VS.// [(5, counted 4294966767 2)])
        `shouldBe` Left "the chain has 4294967296 transactions, more than a transaction number of 4 bytes counts"
    it "refuses an undo record that the scan chose for block 241, which the chain does not have" $ \(chain, totals) ->
      blockEntries chain [SettledUndo 241 10049 27] totals
        `shouldBe` Left "the scan chose an undo record for block 241, and the chain has no such block"
  where
    -- The totals of a block with these counts of transactions and of
    -- outputs
    counted txCount outputCount =
      BlockResult
        { amount = 0,
          coinbaseAmount = 0,
          fees = 0,
          baseSize = 0,
          txCount,
          witnessTxCount = 0,
          inputCount = 0,
          outputCount,
          spendCount = 0,
          addressCount = 0
        }
    -- The map of the regtest chain, and the totals that step 2 wrote
    -- for it
    loadChainAndTotals :: IO (ChainMap, VS.Vector BlockResult)
    loadChainAndTotals = do
      chain <- chainOf blocksFolder
      totals <- scanned plain blocksFolder (\folders _ -> recordsOf (totalsFile folders))
      pure (chain, VS.fromList totals)
