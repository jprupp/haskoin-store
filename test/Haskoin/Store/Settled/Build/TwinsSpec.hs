{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The transactions that a spend record can mean, by the whole ids of
-- the inputs of its spender, on block 127 of the regtest chain
-- (@chain.json@). Its four transactions:
--
-- > index  id ends with      outputs  spends
-- > 0      8825e2bebc7f1c43  2        nothing: the coinbase
-- > 1      b2d5057cc9ac97f6  2        an output of block 20
-- > 2      6bae411c15048fee  2        output 0 of transaction 1
-- > 3                        1        output 1 of transaction 1, output 0 of transaction 2
--
-- The start of an id is the end of its hex, reversed: f697acc97c05d5b2
-- for transaction 1.
module Haskoin.Store.Settled.Build.TwinsSpec (spec) where

import Data.Bytewise (decode)
import Haskoin.Block.Common (Block (..))
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Settled.Build.SpendJoin (SpendRefusal (..))
import Haskoin.Store.Settled.Build.Twins
import Haskoin.Store.Settled.RegtestData (loadBlockAt)
import Haskoin.Store.Settled.Scan.BuildRecord (SpendRecord (..))
import Haskoin.Transaction.Common (Tx)
import Test.Hspec

spec :: Spec
spec = do
  namedSpec
  spentSpec

namedSpec :: Spec
namedSpec = beforeAll loadBlock . describe "twinsNamed" $ do
  it
    "names the transaction whose whole id an input of the spender has: transaction 1, whose 2 outputs come after the \
    \2 of the coinbase"
    $ \block ->
      twinsNamed (SpendRecord "f697acc97c05d5b2" 127 0 143 0) block (tx block 2) `shouldBe` [Twin 2 2]
  it "names it for the input of transaction 3 that spends its output 1" $ \block ->
    twinsNamed (SpendRecord "f697acc97c05d5b2" 127 1 144 1) block (tx block 3) `shouldBe` [Twin 2 2]
  it
    "names no transaction for an output index that no input of the spender has with that start of id: transaction 2 \
    \spends output 0 only"
    $ \block ->
      twinsNamed (SpendRecord "f697acc97c05d5b2" 127 1 143 0) block (tx block 2) `shouldBe` []
  it "names no transaction for a start of id that no input of the spender has: the one of the coinbase" $ \block ->
    twinsNamed (SpendRecord "8825e2bebc7f1c43" 127 0 143 0) block (tx block 2) `shouldBe` []
  it
    "names every transaction of the block that has the whole id, in the order of the block: transaction 1 twice in a \
    \block that holds it twice"
    $ \block ->
      -- The outputs of the block: 2 of the coinbase, 2 and 2 of the two
      -- copies, at positions 2 and 4
      twinsNamed
        (SpendRecord "f697acc97c05d5b2" 127 0 143 0)
        (Block block.header [tx block 0, tx block 1, tx block 1, tx block 2])
        (tx block 2)
        `shouldBe` [Twin 2 2, Twin 4 2]
  where
    loadBlock :: IO (Block 'BtcRegTest)
    loadBlock = either fail pure . decode . snd =<< loadBlockAt 127
    tx :: Block 'BtcRegTest -> Int -> Tx 'BtcRegTest
    tx block index = block.txs !! index

-- | The twin that a record takes, on a made-up pair: the first twin at
-- position 2 and the second at position 4 of the outputs of their
-- block, each with the spender that its output has already.
spentSpec :: Spec
spentSpec = describe "spentTwin" $ do
  it "gives the first twin when neither has a spender" $
    spentTwin 0 [(Twin 2 2, Nothing), (Twin 4 2, Nothing)] `shouldBe` Right (Twin 2 2)
  it "gives the second twin when the first has a spender already: the second of two records of the same bytes" $
    spentTwin 0 [(Twin 2 2, Just 143), (Twin 4 2, Nothing)] `shouldBe` Right (Twin 4 2)
  it "refuses with the spender of the first twin when both have a spender" $
    spentTwin 0 [(Twin 2 2, Just 143), (Twin 4 2, Just 150)] `shouldBe` Left (SpentTwice 143)
  it "refuses with no transaction when the record can mean no twin" $
    spentTwin 0 [] `shouldBe` Left NoTransaction
  it
    "refuses a first twin without output 2 at once, though the second has it: no node accepts a spender that names a \
    \missing output"
    $ spentTwin 2 [(Twin 2 1, Nothing), (Twin 3 3, Nothing)] `shouldBe` Left NoOutput
