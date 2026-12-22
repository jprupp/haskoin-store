-- | Tests of the table of the main chain that each view keeps in memory
-- ("Haskoin.Store.Database.Rocks.BlockTable"): rows read back as written,
-- across the edges of chunks, after blocks are added and taken off, and
-- the height of the block that holds a transaction of a given number.
module Haskoin.Store.Database.BlockTableSpec (spec) where

import Data.ByteString qualified as B
import Data.Word (Word32, Word64)
import Haskoin (BlockHash)
import Haskoin.Store.Codec (decodeSmall)
import Haskoin.Store.Database.Rocks.BlockTable
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = describe "the table of the main chain" $ do
  prop "reads back every row, built in one go or in batches" $
    forAll chain $ \rows ->
      forAll (batches rows) $ \parts ->
        let whole = appendRows rows emptyTable
            pieces = foldl' (flip appendRows) emptyTable parts
         in conjoin [readsBack whole rows, readsBack pieces rows]
  prop "after a block is taken off and others added, reads the new chain" $
    forAll chain $ \rows ->
      forAll (choose (0, length rows)) $ \kept ->
        forAll (chainFrom (take kept rows)) $ \rows' ->
          readsBack (appendRows (drop kept rows') (truncateTable kept (appendRows rows emptyTable))) rows'
  prop "finds the block of each number, and none past the newest" $
    forAll chain $ \rows ->
      let t = appendRows rows emptyTable
          inBlocks = [(n, h) | (h, r) <- zip [0 ..] rows, n <- [r.first .. r.first + fromIntegral r.count - 1]]
          past = case reverse rows of
            [] -> 0
            r : _ -> r.first + fromIntegral r.count
       in conjoin [heightOfNumber t n === Just h | (n, h) <- inBlocks]
            .&&. heightOfNumber t past === Nothing
  it "has no rows when empty" $ do
    tableSize emptyTable `shouldBe` 0
    rowAt emptyTable 0 `shouldBe` Nothing
    heightOfNumber emptyTable 0 `shouldBe` Nothing
  where
    readsBack t rows =
      conjoin
        [ tableSize t === length rows,
          conjoin [rowAt t h === Just r | (h, r) <- zip [0 ..] rows],
          conjoin [hashAt t h === Just r.hash | (h, r) <- zip [0 ..] rows],
          rowAt t (fromIntegral (length rows)) === Nothing
        ]

-- | A chain long enough to cross a few chunks of 256 rows.
chain :: Gen [Row]
chain = chainFrom []

-- | More blocks after some, numbered on from the last.
chainFrom :: [Row] -> Gen [Row]
chainFrom earlier = do
  more <- choose (0, 700)
  let next = case reverse earlier of
        [] -> 0
        r : _ -> r.first + fromIntegral r.count
  (earlier <>) <$> go more next
  where
    go :: Int -> Word64 -> Gen [Row]
    go 0 _ = return []
    go k n = do
      r <- rowFrom n
      (r :) <$> go (k - 1) (n + fromIntegral r.count)

rowFrom :: Word64 -> Gen Row
rowFrom n = do
  bytes <- B.pack <$> vectorOf 32 arbitrary
  hash <- either (const (error "a hash of 32 bytes")) return (decodeSmall @BlockHash bytes)
  count <- choose (1, 3000 :: Word32)
  time <- arbitrary
  files <-
    oneof
      [ pure Nothing,
        do
          file <- choose (0, 5000)
          block <- Place file <$> choose (0, 0x7fffffff) <*> choose (0, 0x7fffffff)
          undo <- oneof [pure Nothing, Just <$> (Place file <$> choose (0, 0x7fffffff) <*> choose (0, 0x7fffffff))]
          return (Just BlockFileVal {block, undo})
      ]
  slot <- arbitrary
  return Row {hash, first = n, count, time, files, slot}

-- | The rows cut in consecutive batches.
batches :: [a] -> Gen [[a]]
batches [] = return []
batches xs = do
  k <- choose (1, 300)
  (take k xs :) <$> batches (drop k xs)
