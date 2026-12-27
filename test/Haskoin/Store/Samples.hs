{-# LANGUAGE CPP #-}

-- | How many samples a property is tried with, by the name that the
-- QuickCheck at hand has for it.
module Haskoin.Store.Samples (withSamples) where

import Test.QuickCheck (Property, Testable)
import Test.QuickCheck qualified as QuickCheck

-- | Try a property with this many samples.
withSamples :: (Testable p) => Int -> p -> Property
#if MIN_VERSION_QuickCheck(2,18,0)
withSamples = QuickCheck.withNumTests
#else
withSamples = QuickCheck.withMaxSuccess
#endif
