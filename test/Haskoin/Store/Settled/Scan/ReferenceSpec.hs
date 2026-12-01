-- | The reference scans of a block against what the regtest node says of
-- its blocks.
module Haskoin.Store.Settled.Scan.ReferenceSpec (spec) where

import Haskoin.Store.Settled.Scan.NodeCases
import Haskoin.Store.Settled.Scan.RecordCases
import Haskoin.Store.Settled.Scan.Reference
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "scanBlock" $ againstTheNode (\txCount -> either (const Nothing) Just . scanBlock txCount)
  describe "scanRecords" $ recordsAgainstTheNode (either (const Nothing) Just . referenceRecords btcRegTest)
