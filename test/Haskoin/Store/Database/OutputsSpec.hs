-- | Outputs taken from the bytes of a transaction
-- ("Haskoin.Store.Database.Outputs"), against the whole transaction.
module Haskoin.Store.Database.OutputsSpec (spec) where

import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Haskoin
  ( Hash256,
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    finalSequence,
    sha256,
  )
import Haskoin.Store.Database.Outputs (outputsAt)
import Test.Hspec
import Test.Hspec.QuickCheck
import Test.QuickCheck

spec :: Spec
spec = describe "outputsAt" $ do
  prop "gives the outputs of the transaction, with and without witnesses" $
    forAll transaction $ \(segWit, tx) ->
      forAll (sublistOf [0 .. length tx.outputs - 1]) $ \wanted ->
        outputsAt segWit (encode tx) (map fromIntegral wanted) === Just [tx.outputs !! i | i <- wanted]
  prop "gives none if the transaction has not all of them, or its bytes are cut" $
    forAll transaction $ \(segWit, tx) ->
      let count = fromIntegral (length tx.outputs)
          lastOne = [count - 1]
          bytes = encode (tx {witness = [], locktime = LockTime 0} :: Tx 'BtcRegTest)
       in forAll (choose (0, B.length bytes - 5)) $ \size ->
            (outputsAt segWit (encode tx) [0, count], outputsAt segWit (B.take size bytes) lastOne)
              === (Nothing, Nothing)

-- | A transaction, and whether its network has SegWit: counts and scripts
-- of each size of a count.
transaction :: Gen (Bool, Tx 'BtcRegTest)
transaction = do
  segWit <- arbitrary
  inputs <- counted >>= (`vectorOf` input)
  outputs <- counted >>= (`vectorOf` output)
  stacks <- if segWit then oneof [pure [], mapM (const (listOf bytes)) inputs] else pure []
  pure (segWit, Tx 2 inputs outputs (if all null stacks then [] else stacks) (LockTime 7))
  where
    counted = frequency [(9, choose (1, 6)), (1, choose (253, 260))]
    bytes = B.pack <$> listOf arbitrary
    scripts = frequency [(9, bytes), (1, flip B.replicate 0x51 <$> elements [252, 253, 65535, 65536])]
    output = TxOut . Satoshi <$> arbitrary <*> scripts
    input = do
      seed <- bytes
      index <- arbitrary
      TxIn (OutPoint (TxHash (sha256 seed :: Hash256)) index) <$> scripts <*> pure finalSequence
