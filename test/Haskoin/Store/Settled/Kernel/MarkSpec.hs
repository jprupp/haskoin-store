-- | The mark kernel in C: the cases of
-- "Haskoin.Store.Settled.Build.MarkCases", and the same marks as the rules in
-- Haskell on chains and records drawn at random.
module Haskoin.Store.Settled.Kernel.MarkSpec (spec) where

import Haskoin.Store.Settled.Build.MarkCases
import Haskoin.Store.Settled.Build.UnspentMark (markFundings)
import Haskoin.Store.Settled.Kernel.Mark
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (forAll, (===))

spec :: Spec
spec = do
  describe "kernelMarks" (marksOfCases kernelMarks)
  describe "kernelMarks, on chains and records drawn at random" . modifyMaxSuccess (const 500) $
    prop "gives the records, the count of the marks and the refusal that markFundings gives" $
      forAll chainsWithRecords $ \(blocks, bits, records) ->
        kernelMarks blocks bits records === markFundings blocks bits records
