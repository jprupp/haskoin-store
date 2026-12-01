-- | The address key of a script as haskoin-core decides it, on scripts
-- written out and on the outputs of the regtest node.
module Haskoin.Store.Settled.Scan.AddressKeySpec (spec) where

import Haskoin.Store.Settled.Scan.AddressKey
import Haskoin.Store.Settled.Scan.KeyCases
import Test.Hspec

spec :: Spec
spec = describe "addressKey" $ keysOfExamples addressKey
