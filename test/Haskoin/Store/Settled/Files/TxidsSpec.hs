{-# LANGUAGE OverloadedStrings #-}

-- | The file of transaction ids: records written out in hex, the
-- candidates of an id with the reads that they cost, and the ids that the
-- file does not have.
module Haskoin.Store.Settled.Files.TxidsSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Builder (toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (fromShort, toShort)
import Data.Either (isLeft)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.CountedFile (countedFile)
import Haskoin.Store.Settled.Files.Sorted (FirstKeys)
import Haskoin.Store.Settled.Files.Txids
import Haskoin.Store.Settled.Hex (hex, txHash)
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, choose, forAll, ioProperty, listOf, (===))

spec :: Spec
spec = do
  describe "idPrefix" $
    it "is the first 8 bytes of the hash, which the id as the node prints it ends with, reversed" $
      -- The coinbase of the first block of Bitcoin
      idPrefix (txHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b") `shouldBe` "3ba3edfd7a7b12b2"

  describe "encodeTxid" $
    it "writes the 8 bytes of the id, then the number, most significant byte first" $
      -- 258 = 0x102
      encodeTxid "3ba3edfd7a7b12b2" 258 `shouldBe` hex "3ba3edfd7a7b12b200000102"

  describe "decodeTxid" $ do
    it "reads the 8 bytes of the id and the number" $
      decodeTxid (hex "3ba3edfd7a7b12b200000102") `shouldBe` Right ("3ba3edfd7a7b12b2", 258)
    it "refuses 11 bytes" $
      decodeTxid (hex "3ba3edfd7a7b12b2000001") `shouldSatisfy` isLeft
    prop "reads back what encodeTxid wrote" $
      forAll ((,) <$> arbitrary <*> arbitrary) $ \(start, number) ->
        decodeTxid (encodeTxid (prefix start) number) === Right (prefix start, number)

  describe "sameStarts" $ do
    it "gives the numbers of two transactions whose ids start with the same 8 bytes, as one group" $
      sameStarts (record 1 3 <> record 2 7 <> record 2 9 <> record 3 4) `shouldBe` [[7, 9]]
    it "gives one group for three transactions of one start, and another for two of another start" $
      sameStarts (record 1 3 <> record 1 5 <> record 1 6 <> record 2 4 <> record 3 1 <> record 3 2) `shouldBe` [[3, 5, 6], [1, 2]]
    it "gives the group of the last two records" $
      sameStarts (record 1 3 <> record 2 7 <> record 2 9) `shouldBe` [[7, 9]]
    it "gives no group when every start is another" $
      sameStarts (record 1 3 <> record 2 7 <> record 3 9) `shouldBe` []
    it "gives no group for starts that differ in their first byte only" $
      -- 0x0100000000000005 and 0x0200000000000005
      sameStarts (record 72057594037927941 1 <> record 144115188075855877 2) `shouldBe` []
    it "gives no group for one record, and none for no record" $
      map sameStarts [record 1 3, ""] `shouldBe` [[], []]
    prop "gives the numbers of each start that several records have, by rising start" $
      forAll (listOf ((,) <$> choose (0, 5) <*> arbitrary)) $ \pairs ->
        let records = Set.toAscList (Set.fromList pairs)
            byStart = Map.fromListWith (flip (<>)) [(start, [number]) | (start, number) <- records]
         in sameStarts (foldMap (uncurry record) records) === [numbers | numbers <- Map.elems byStart, length numbers > 1]

  describe "candidates" $ do
    it "gives the number of the one transaction whose id starts so, with one read of its block" $ do
      -- 341 records of 12 bytes are a block of 4,092 bytes: record 500 is
      -- in the second block, which starts at byte 4,092
      (keys, file, asked) <- sevenHundred
      candidates keys file (prefix 500) `shouldReturn` Right [1500]
      asked `shouldReturn` [(4092, 4092)]
    it "reads the last block up to the end of the file" $ do
      -- The third block starts at record 682, byte 8,184, and has the 18
      -- last records: 216 bytes
      (keys, file, asked) <- sevenHundred
      candidates keys file (prefix 699) `shouldReturn` Right [1699]
      asked `shouldReturn` [(8184, 216)]
    it "gives no candidate, with one read, for an id that is between two ids of the file" $ do
      (keys, file, asked) <- fileOf (foldMap (\k -> record (2 * k) (fromIntegral k)) [0 .. 699])
      candidates keys file (prefix 801) `shouldReturn` Right []
      length <$> asked `shouldReturn` 1
    it "gives no candidate, and reads nothing, for an id below the first id of the file" $ do
      (keys, file, asked) <- fileOf (foldMap (\k -> record (k + 10) (fromIntegral k)) [0 .. 699])
      candidates keys file (prefix 9) `shouldReturn` Right []
      asked `shouldReturn` []
    it "gives no candidate, with one read of the last block, for an id above the last id of the file" $ do
      (keys, file, asked) <- sevenHundred
      candidates keys file (prefix 700) `shouldReturn` Right []
      asked `shouldReturn` [(8184, 216)]
    it "gives no candidate in a file without a record" $ do
      (keys, file, asked) <- fileOf ""
      candidates keys file (prefix 1) `shouldReturn` Right []
      asked `shouldReturn` []
    it "gives every transaction whose id starts with the same 8 bytes, newest first" $ do
      (keys, file, _) <- fileOf (record 1 3 <> record 2 7 <> record 2 9 <> record 3 4)
      candidates keys file (prefix 2) `shouldReturn` Right [9, 7]
    it "gives with one read the transactions with the same 8 bytes that a block limit would part" $ do
      -- Records 340 and 341 have the same 8 bytes: the second block
      -- starts at record 340, at byte 340 × 12 = 4,080, and has 341
      -- records, 4,092 bytes
      (keys, file, asked) <- fileOf (foldMap (\k -> record (if k == 341 then 340 else k) (fromIntegral k)) [0 .. 699])
      candidates keys file (prefix 340) `shouldReturn` Right [341, 340]
      asked `shouldReturn` [(4080, 4092)]
    it "refuses a file that ends inside the block of the id" $ do
      (keys, _, _) <- sevenHundred
      (cut, _) <- countedFile (foldMap (\k -> record k (fromIntegral k)) [0 .. 400])
      candidates keys cut (prefix 500) >>= (`shouldSatisfy` isLeft)

  describe "candidatesIn" $ do
    prop "gives the records of a range, in the reverse order of the file, with one read at most" $
      forAll ((,,) <$> listOf ((,) <$> choose (0, 3000) <*> arbitrary) <*> choose (0, 3100) <*> choose (0, 400)) $
        \(pairs, low, width) -> ioProperty $ do
          let records = Set.toAscList (Set.fromList pairs)
              high = low + width
              naive = reverse [(prefix start, number) | (start, number) <- records, low <= start, start <= high]
          (keys, file, asked) <- fileOf (foldMap (uncurry record) records)
          found <- candidatesIn keys file (keyOf low) (keyOf high)
          reads' <- asked
          pure ((found, length reads' <= 1) === (Right naive, True))
    it "gives every record of a range that crosses blocks, reading them at once" $ do
      -- the range of records 300 to 400 is in the first block and the
      -- second, which starts at byte 4,092
      (keys, file, asked) <- sevenHundred
      found <- candidatesIn keys file (keyOf 300) (keyOf 400)
      reads' <- asked
      (fmap (map snd) found, reads') `shouldBe` (Right [1400, 1399 .. 1300], [(0, 8184)])
    it "gives nothing, and reads nothing, for a range below the first id of the file, or upside down" $ do
      (keys, file, asked) <- fileOf (foldMap (\k -> record (k + 10) (fromIntegral k)) [0 .. 699])
      below <- candidatesIn keys file (keyOf 0) (keyOf 9)
      upside <- candidatesIn keys file (keyOf 20) (keyOf 19)
      reads' <- asked
      (below, upside, reads') `shouldBe` (Right [], Right [], [])
  where
    keyOf = (\(IdPrefix p) -> fromShort p) . prefix
    -- 700 records: the id of record k starts with k, and its transaction
    -- has number 1,000 + k
    sevenHundred = fileOf (foldMap (\k -> record k (1000 + fromIntegral k)) [0 .. 699])
    fileOf bytes = do
      (file, asked) <- countedFile bytes
      keys <- either fail pure (txidKeys bytes) :: IO FirstKeys
      pure (keys, file, asked)

-- | The 8 bytes of a number, most significant first, as the start of an
-- id.
prefix :: Word64 -> IdPrefix
prefix = IdPrefix . toShort . BL.toStrict . toLazyByteString . word64BE

-- | A record of the file: the start of an id from a number, and a
-- transaction number.
record :: Word64 -> Word32 -> ByteString
record start number = BL.toStrict (toLazyByteString (word64BE start <> word32BE number))
