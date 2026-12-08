{-# LANGUAGE OverloadedRecordDot #-}

-- | The spend kernel in C against the rules in Haskell
-- ("Haskoin.Store.Settled.Build.SpendJoinRules"), on ranges and records that are
-- drawn at random, and what the binding adds: the count of the slots
-- and the spender of one output.
--
-- "Haskoin.Store.Settled.Build.SpendJoinSpec" asks the kernel the cases that
-- are written out.
module Haskoin.Store.Settled.Kernel.SpendSpec (spec) where

import Data.ByteString.Short qualified as SBS
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Foreign.Marshal.Array (peekArray, withArray)
import Haskoin.Store.Settled.Build.SpendJoin
import Haskoin.Store.Settled.Build.SpendJoinRules
import Haskoin.Store.Settled.Files.Spenders (Spender (..))
import Haskoin.Store.Settled.Kernel.Spend
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix (..), SpendRecord (..), TxPlace (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, choose, chooseInt, elements, forAll, frequency, vectorOf, (===))

spec :: Spec
spec = do
  -- the edges are the cases of "Haskoin.Store.Settled.Build.SpendJoinSpec",
  -- which asks the kernel and the rules each of them
  describe "kernelSpenders" $ do
    prop
      "answers as the rules do for any range and any records: the same spenders, or the same stop at the same rank"
      $
      forAll cases $ \(Case blocks ids places spends) ->
        kernelSpenders blocks 1000 (VS.fromList ids) (VS.fromList places) (VS.fromList spends)
          === rangeSpenders blocks 1000 (VS.fromList ids) (VS.fromList places) (VS.fromList spends)
  describe "slotCount" $ do
    it "gives 16 slots for 10 transactions: half as many again, and one" $
      -- 10 + 5 + 1
      slotCount 10 `shouldBe` 16
    it "gives one slot, which stays free, for no transaction" $
      slotCount 0 `shouldBe` 1
    it "gives 2,250,001 slots for 1,500,000 transactions" $
      -- 1,500,000 + 750,000 + 1
      slotCount 1500000 `shouldBe` 2250001
  describe "placeSpender" $ do
    it "writes the spender of an output that has none, with its input, and leaves the other outputs" $
      placed 1 `shouldReturn` (Nothing, [unspent, Spender 300 2, Spender 7 0])
    it "gives the transaction of the spender that an output has, and leaves it" $
      placed 2 `shouldReturn` (Just 7, [unspent, unspent, Spender 7 0])
  where
    -- Input 2 of transaction 300 placed at an output of a part of three
    -- outputs, of which the last has a spender: the answer, and the part
    placed output =
      withArray [unspent, unspent, Spender 7 0] $ \part ->
        (,) <$> placeSpender part output (Spender 300 2) <*> peekArray 3 part

-- | A range with its transactions, and spend records.
data Case = Case RangeBlocks [IdPrefix] [TxPlace] [SpendRecord]
  deriving (Show)

-- | Ranges of up to 6 blocks, of up to 5 transactions of up to 4
-- outputs. Most transactions take the start of their id from 4, so some
-- share it, in one block and in two. Most records name a transaction
-- of the range by its start of id, most often with the height of its
-- block, and the others are wrong in a way or another.
cases :: Gen Case
cases = do
  firstHeight <- choose (0, 1000) :: Gen Word32
  shapes <- listOf' 6 (listOf' 5 (chooseInt (0, 4)))
  let txCounts = map length shapes
      txStarts = scanl (+) 0 txCounts
      outputStarts = scanl (+) 0 (map sum shapes)
      blocks =
        RangeBlocks
          firstHeight
          (VS.fromList (map fromIntegral txStarts))
          (VS.fromList (map fromIntegral outputStarts))
      positions = concatMap (init . scanl (+) 0) shapes
  ids <- vectorOf (sum txCounts) prefix
  offsets <- vectorOf (sum txCounts) (choose (81, 4000000))
  let places = zipWith TxPlace offsets (map fromIntegral positions)
      -- The height of the block of each transaction, with its id
      made = zip (concat (zipWith replicate txCounts [firstHeight ..])) ids
      record = do
        (height, txid) <-
          if null made
            then (,) firstHeight <$> prefix
            else frequency [(9, elements made), (1, (,) <$> choose (firstHeight, firstHeight + 6) <*> prefix)]
        wrongHeight <- frequency [(12, pure height), (1, choose (max 1 firstHeight - 1, firstHeight + 7))]
        output <- frequency [(6, choose (0, 2)), (1, choose (3, 9))]
        spender <- frequency [(30, choose (0, 999)), (1, choose (1000, 1002))]
        input <- choose (0, 5)
        pure (SpendRecord txid wrongHeight output spender input)
  spends <- listOf' 60 record
  pure (Case blocks ids places spends)
  where
    listOf' most item = chooseInt (0, most) >>= \count -> vectorOf count item
    prefix = frequency [(3, elements shared), (1, IdPrefix . SBS.pack <$> vectorOf 8 (choose (0, 255)))]
    shared = [IdPrefix (SBS.pack (replicate 7 0 <> [byte])) | byte <- [1 .. 4]]
