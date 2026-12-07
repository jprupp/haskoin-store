-- | The file of spenders: the layout of a record in memory.
module Haskoin.Store.Settled.Files.SpendersSpec (spec) where

import Foreign.Marshal.Utils (with)
import Foreign.Storable (peek)
import Haskoin.Store.Settled.Files.Spenders
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (ioProperty, (===))

spec :: Spec
spec =
  describe "Storable Spender" $
    prop "reads back what it wrote" $ \(tx, input) ->
      ioProperty $ do
        back <- with (Spender tx input) peek
        pure (back === Spender tx input)
