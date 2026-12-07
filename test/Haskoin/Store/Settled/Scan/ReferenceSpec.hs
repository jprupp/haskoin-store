-- | The reference scan of a block against what the regtest node says of
-- its blocks.
module Haskoin.Store.Settled.Scan.ReferenceSpec (spec) where

import Haskoin.Store.Settled.Scan.RecordCases
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec =
  describe "scanRecords" $ recordsAgainstTheNode (either (const Nothing) Just . referenceRecords btcRegTest)
