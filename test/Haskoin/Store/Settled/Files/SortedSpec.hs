{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The blocks of a sorted file and its table of first keys: tables
-- written out in hex, the block of a key, the tables that are refused,
-- and generated files.
module Haskoin.Store.Settled.Files.SortedSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word16BE, word32BE)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft, isRight)
import Data.List (nub, sort)
import Data.Text (Text)
import Haskoin.Store.Settled.Files.Sorted
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, conjoin, counterexample, forAll, frequency, listOf1, (===))

spec :: Spec
spec = do
  describe "a table from the records of a file" $ do
    it "starts a block at the record that would take its block past 4,096 bytes" $
      -- 3,000 + 1,000 = 4,000 fit. The record of 200 bytes at offset
      -- 4,000 = 0xfa0 does not. The one of 5,000 bytes at 4,200 = 0x1068
      -- is a block alone, and the last one starts at 9,200 = 0x23f0.
      fmap storedKeys (tableOf 2 fiveRecords)
        `shouldBe` Right (foldMap hex ["0001000000000000", "0003000000000fa0", "0004000000001068", "00050000000023f0"])
    it "keeps in a block the record that ends at its byte 4,096" $
      -- 4,000 + 96 = 4,096: the third record starts a block at 0x1000
      fmap storedKeys (tableOf 1 [("aa", 4000), ("bb", 96), ("cc", 1)])
        `shouldBe` Right (foldMap hex ["aa000000000000", "cc000000001000"])
    it "starts a block at the first record of a key, when a later record of the key would pass 4,096 bytes" $
      -- The second record of key 02 ends at 4,000 + 90 + 90 = 4,180. The
      -- two records of key 02 are a block at 4,000 = 0xfa0, and the
      -- record of key 03 fits in it.
      fmap storedKeys (tableOf 1 [("01", 4000), ("02", 90), ("02", 90), ("03", 5)])
        `shouldBe` Right (foldMap hex ["01000000000000", "02000000000fa0"])
    it "keeps the records of one key in one block, even when they have more than 4,096 bytes" $
      -- Key 01 has 3 × 3,000 bytes: key 02 starts a block at 9,000 =
      -- 0x2328
      fmap storedKeys (tableOf 1 [("01", 3000), ("01", 3000), ("01", 3000), ("02", 10)])
        `shouldBe` Right (foldMap hex ["01000000000000", "02000000002328"])
    it "has no block for a file without a record" $
      fmap (\keys -> (keysBlockCount keys, keysEnd keys)) (tableOf 2 []) `shouldBe` Right (0, 0)
    it "knows the size of the file: the sum of the sizes of the records" $
      -- 3,000 + 1,000 + 200 + 5,000 + 10
      fmap keysEnd (tableOf 2 fiveRecords) `shouldBe` Right 9210
    it "refuses a record whose key is below the key before it" $
      tableOf 2 [("0002", 10), ("0001", 10)] `shouldSatisfy` isLeft
    it "refuses a key that is not of the size of the keys of the file" $
      tableOf 2 [("0001", 10), ("000002", 10)] `shouldSatisfy` isLeft
    it "refuses a record without a byte" $
      tableOf 2 [("0001", 0)] `shouldSatisfy` isLeft

  describe "blockOf" $ do
    it "finds the block of a key that is the first of its block" $
      fmap (`blockOf` hex "0003") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 4000 200))
    it "finds the block of a key that is inside a block" $
      fmap (`blockOf` hex "0002") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 0 4000))
    it "gives a block of one large record its whole size" $
      fmap (`blockOf` hex "0004") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 4200 5000))
    it "ends the last block at the end of the file" $
      fmap (`blockOf` hex "0005") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 9200 10))
    it "finds no block for a key below the first key of the file" $
      fmap (`blockOf` hex "0000") (tableOf 2 fiveRecords) `shouldBe` Right Nothing
    it "gives the last block for a key above the last key of the file" $
      fmap (`blockOf` hex "ffff") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 9200 10))
    it "gives the block before for a key that is between two blocks and in neither" $
      -- 0003 is at 4,000 and 0005 at 9,200: a record of key 0004 would
      -- be in the block of 0003
      fmap (`blockOf` hex "0004") (tableOf 2 [("0001", 4000), ("0003", 5200), ("0005", 10)])
        `shouldBe` Right (Just (Span 4000 5200))
    it "finds no block in a file without a record" $
      fmap (`blockOf` hex "0001") (tableOf 2 []) `shouldBe` Right Nothing

  describe "fixedKeys" $ do
    it "starts a block every 341 records of 12 bytes, which are 4,092 bytes" $
      -- Records 0, 341 = 0x155 and 682 = 0x2aa, at offsets 0, 4,092 =
      -- 0xffc and 8,184 = 0x1ff8
      fmap storedKeys (fixedKeys 8 12 (foldMap numbered [0 .. 699]))
        `shouldBe` Right (foldMap hex ["0000000000000000000000000000", "0000000000000155000000000ffc", "00000000000002aa000000001ff8"])
    it "moves the start of a block back to the first record of a key that is on both sides of it" $
      -- Records 340, 341 and 342 have the key 340 = 0x154, so the second
      -- block starts at record 340, at offset 4,080 = 0xff0, and the
      -- third 341 records after it, at record 681 = 0x2a9 and 8,172 =
      -- 0x1fec
      fmap storedKeys (fixedKeys 8 12 (foldMap numbered ([0 .. 340] <> [340, 340] <> [343 .. 699])))
        `shouldBe` Right (foldMap hex ["0000000000000000000000000000", "0000000000000154000000000ff0", "00000000000002a9000000001fec"])
    it "keeps in one block the records of one key that have more than 4,096 bytes" $
      -- 400 records of key 7 are 4,800 bytes: the record of key 8 starts
      -- a block at 4,800 = 0x12c0
      fmap storedKeys (fixedKeys 8 12 (foldMap numbered (replicate 400 7 <> [8])))
        `shouldBe` Right (foldMap hex ["0000000000000007000000000000", "00000000000000080000000012c0"])
    it "leaves out the bytes after the last whole record" $
      fmap keysEnd (fixedKeys 8 12 (numbered 1 <> numbered 2 <> "seven b")) `shouldBe` Right 24
    it "refuses a key that is longer than the record" $
      fixedKeys 13 12 (numbered 1) `shouldSatisfy` isLeft
    prop "gives the table that the records give one by one" $
      forAll (listOf1 (frequency [(9, chooseInt (1, 3)), (1, pure 0)])) $ \steps ->
        -- Keys that rise, and stay the same once in ten
        let keys = scanl1 (+) steps
         in fixedKeys 8 12 (foldMap numbered keys) === tableOfKeys 8 [(BS.take 8 (numbered k), 12) | k <- keys]

  describe "concatKeys" $ do
    it "moves the blocks of the second part after the bytes of the first" $ do
      -- The first part has 9,210 bytes: the block of the second part is
      -- at 9,210 = 0x23fa, and the file has 9,210 + 100 bytes
      let parts = sequence [tableOf 2 fiveRecords, tableOf 2 [("0009", 100)]]
          whole = concatKeys 2 =<< parts
      fmap storedKeys whole
        `shouldBe` Right (foldMap hex ["0001000000000000", "0003000000000fa0", "0004000000001068", "00050000000023f0", "00090000000023fa"])
      fmap keysEnd whole `shouldBe` Right 9310
    it "counts the bytes of a part without a record" $
      fmap storedKeys (concatKeys 2 =<< sequence [tableOf 2 [("0001", 7)], tableOf 2 [], tableOf 2 [("0002", 5)]])
        `shouldBe` Right (foldMap hex ["0001000000000000", "0002000000000007"])
    it "refuses a part whose keys are not above those of the part before" $
      (concatKeys 2 =<< sequence [tableOf 2 [("0009", 100)], tableOf 2 fiveRecords]) `shouldSatisfy` isLeft
    it "refuses parts with keys of two sizes" $
      (concatKeys 2 =<< sequence [tableOf 2 [("0001", 7)], tableOf 1 [("02", 7)]]) `shouldSatisfy` isLeft

  describe "loadKeys" $ do
    it "gives the table back from its bytes and the size of the file" $
      (loadKeys 2 9210 . storedKeys =<< tableOf 2 fiveRecords) `shouldBe` tableOf 2 fiveRecords
    it "refuses bytes that do not end with an entry" $
      loadKeys 2 9210 (hex "000100000000000000") `shouldSatisfy` isLeft
    it "refuses a first block that is not at the start of the file" $
      loadKeys 2 9210 (hex "0001000000000001") `shouldSatisfy` isLeft
    it "refuses a block that starts at or after the end of the file" $
      loadKeys 2 4000 (foldMap hex ["0001000000000000", "0003000000000fa0"]) `shouldSatisfy` isLeft
    it "refuses keys that do not rise" $
      loadKeys 2 9210 (foldMap hex ["0003000000000000", "0003000000000fa0"]) `shouldSatisfy` isLeft
    it "refuses a table without a block for a file with bytes" $
      loadKeys 2 9210 "" `shouldSatisfy` isLeft

  describe "partKeys" $ do
    it "gives the table of a file that is one part, and the seam at its end" $
      -- The blocks of the five records start at 0, 4,000, 4,200 and
      -- 9,200, and the file has 9,210 bytes
      fmap (\(entries, seam) -> (entries, seamEnd seam)) (partKeys 2 sizeIn fileStart (foldMap sized fiveRecords))
        `shouldBe` Right (foldMap hex ["0001000000000000", "0003000000000fa0", "0004000000001068", "00050000000023f0"], 9210)
    it "gives the same entries when the file is cut into two parts after its second record" $
      (partKeys 2 sizeIn fileStart (foldMap sized (take 2 fiveRecords)) >>= \(first, seam) -> (first,) <$> partKeys 2 sizeIn seam (foldMap sized (drop 2 fiveRecords)))
        `shouldSatisfy` either (const False) (\(first, (rest, seam)) -> (first, rest, seamEnd seam) == (hex "0001000000000000", foldMap hex ["0003000000000fa0", "0004000000001068", "00050000000023f0"], 9210))
    it "starts no block at the first record of a part, when the record fits in the block that the part before left open" $
      -- 3,000 bytes of the first part, and 1,000 of the second
      (partKeys 2 sizeIn fileStart (sized ("0001", 3000)) >>= \(_, seam) -> fst <$> partKeys 2 sizeIn seam (sized ("0002", 1000)))
        `shouldBe` Right ""
    it "starts a block at the first record of a part, when the record does not fit in the block that is open" $
      -- 3,000 + 1,097 = 4,097. The second part starts at 3,000 = 0xbb8
      (partKeys 2 sizeIn fileStart (sized ("0001", 3000)) >>= \(_, seam) -> fst <$> partKeys 2 sizeIn seam (sized ("0002", 1097)))
        `shouldBe` Right (hex "0002000000000bb8")
    it "gives no entry for a part without a record, and the seam that it got" $
      (partKeys 2 sizeIn fileStart (sized ("0001", 3000)) >>= \(_, seam) -> (\(entries, end) -> (entries, seamEnd end)) <$> partKeys 2 sizeIn seam "")
        `shouldBe` Right ("", 3000)
    it "refuses a record that passes the end of the part" $
      partKeys 2 sizeIn fileStart (BS.take 2999 (sized ("0001", 3000))) `shouldSatisfy` isLeft
    it "refuses a record without a byte" $
      partKeys 2 (\_ _ -> 0) fileStart (sized ("0001", 3000)) `shouldSatisfy` isLeft
    prop "gives, for a file cut into parts at any records, the table that the records give one by one" $
      forAll (cutRecords =<< risingRecords) $ \parts ->
        let records = concat parts
            entries = foldl (\made part -> made >>= \(earlier, seam) -> (\(more, end) -> (earlier <> more, end)) <$> partKeys 4 sizeIn4 seam (foldMap sized4 part)) (Right ("", fileStart)) parts
         in fmap fst entries === fmap storedKeys (tableOfKeys 4 records)

  describe "sortedStream" $ do
    it "gives the records in their order, then the table of the file" $
      -- Two records of 2,000 bytes fit in a block, and the third starts
      -- one at 4,000 = 0xfa0
      fmap (\(bytes, keys) -> (bytes, storedKeys keys, keysEnd keys)) (collect (sortedStream 1 threeRecords))
        `shouldBe` Right (BS.concat threeRecords, foldMap hex ["01000000000000", "03000000000fa0"], 6000)
    it "ends with the reason when the records are not sorted" $
      collect (sortedStream 1 (reverse threeRecords)) `shouldSatisfy` isLeft
    it "refuses a record that is shorter than a key" $
      collect (sortedStream 4 ["abc"]) `shouldSatisfy` isLeft

  describe "checkedStream" $ do
    it "ends the file with the first failure among its records" $
      collect (checkedStream 1 [Right "\x01\&a", Left "a defect", Right "\x02\&b"]) `shouldBe` Left "a defect"

  describe "chunkRecords" $ do
    it "gives a record that two chunks hold, whole" $
      -- Records of 3 bytes in chunks of 2 and 4 bytes
      chunkRecords (const 3) ["ab", "cdef"] `shouldBe` [Right "abc", Right "def"]
    it "gives a record larger than a chunk from all its chunks" $
      -- The first byte is the size of the record
      chunkRecords firstByteSize ["\x06\&a", "b", "cd", "e\x02", "f"] `shouldBe` [Right "\x06\&abcde", Right "\x02\&f"]
    it "ends with a failure for bytes at the end that are not a whole record" $
      chunkRecords (const 3) ["abcd"] `shouldBe` [Right "abc", Left "a sorted file ends inside the record at offset 3"]
    it "ends with a failure for bytes that cannot start a record" $
      -- A size of 0 in the first byte is not a size
      chunkRecords firstByteSize ["\x02\&a\x00\&bc"] `shouldBe` [Right "\x02\&a", Left "the bytes at offset 2 of a sorted file are not a record"]
    it "gives no record for a file of no byte" $
      chunkRecords (const 3) [] `shouldBe` []

  describe "mergeRecords" $ do
    it "gives the records of the file and the new ones in the order of their bytes" $
      mergeRecords [Right "a1", Right "c3"] ["b2", "d4"] `shouldBe` [Right "a1", Right "b2", Right "c3", Right "d4"]
    it "gives nothing after a failure among the records of the file" $
      dropWhile isRight (mergeRecords [Right "a1", Left "a defect", Right "c3"] ["b2", "d4"]) `shouldBe` [Left "a defect"]

  describe "mergeFixed" $ do
    it "puts the records of both runs in the order of their bytes" $
      mergeFixed 2 "a1c3e5" "b2d4" `shouldBe` "a1b2c3d4e5"
    it "puts a record of the second run that is below every record of the first at the start" $
      mergeFixed 2 "b2c3" "a1" `shouldBe` "a1b2c3"
    it "puts a record of the second run that is above every record of the first at the end" $
      mergeFixed 2 "a1b2" "c3" `shouldBe` "a1b2c3"
    it "gives the first run as it is when the second has no record" $
      mergeFixed 2 "a1b2" "" `shouldBe` "a1b2"
    it "gives the second run as it is when the first has no record" $
      mergeFixed 2 "" "a1b2" `shouldBe` "a1b2"
    prop "gives every record of both runs, sorted" $
      forAll ((,) <$> sortedRun <*> sortedRun) $ \(first, second) ->
        let records run = [BS.take 3 (BS.drop at run) | at <- [0, 3 .. BS.length run - 3]]
         in records (mergeFixed 3 first second) === sort (records first <> records second)

  describe "bytesBelow" $ do
    it "gives the bytes of the records whose keys are below the key" $
      -- Records of 3 bytes with a key of 1 byte: a, b and d are records 0,
      -- 3 and 6, and c would be at 6
      bytesBelow 1 (\_ _ -> 3) "c" "a11b22d33" `shouldBe` Right 6
    it "gives the start of the record of the key, when there is one" $
      bytesBelow 1 (\_ _ -> 3) "b" "a11b22d33" `shouldBe` Right 3
    it "gives 0 for a key below every record" $
      bytesBelow 1 (\_ _ -> 3) "a" "b22d33" `shouldBe` Right 0
    it "gives all the bytes for a key above every record" $
      bytesBelow 1 (\_ _ -> 3) "z" "a11b22d33" `shouldBe` Right 9
    it "refuses a record that passes the end of the bytes" $
      bytesBelow 1 (\_ _ -> 3) "z" "a11b2" `shouldSatisfy` isLeft

  describe "cutsOf" $ do
    it "cuts a file at the first block that is so many bytes after the cut before" $
      -- The blocks start at 0, 4,000, 4,200 and 9,200: 4,000 is less than
      -- 4,100 after 0, 4,200 is not, and 9,200 is 5,000 after 4,200
      fmap (`cutsOf` 4100) (tableOf 2 fiveRecords) `shouldBe` Right [(4200, hex "0004"), (9200, hex "0005")]
    it "cuts a file at each block for a size of 1 byte" $
      fmap (`cutsOf` 1) (tableOf 2 fiveRecords) `shouldBe` Right [(4000, hex "0003"), (4200, hex "0004"), (9200, hex "0005")]
    it "does not cut a file that is smaller than the size" $
      fmap (`cutsOf` 10000) (tableOf 2 fiveRecords) `shouldBe` Right []

  describe "the blocks of a generated file" $ do
    prop "hold every record of a key in the block that blockOf gives for the key" $
      forAll recordSizes $ \records ->
        let placed = zip3 (map fst records) (scanl (+) 0 (map snd records)) (map snd records)
         in case tableOfKeys 4 records of
              Left problem -> counterexample problem False
              Right keys ->
                conjoin
                  [ counterexample (show (key, offset, size, block)) $
                      maybe False (\b -> b.offset <= offset && offset + size <= b.offset + b.size) block
                  | (key, offset, size) <- placed,
                    let block = blockOf keys key
                  ]
    prop "have 4,096 bytes at most, unless all their records have one key" $
      forAll recordSizes $ \records ->
        let placed = zip (map fst records) (scanl (+) 0 (map snd records))
         in case tableOfKeys 4 records of
              Left problem -> counterexample problem False
              Right keys ->
                conjoin
                  [ counterexample (show block) (block.size <= 4096 || length (nub held) == 1)
                  | Just block <- nub (map (blockOf keys . fst) records),
                    let held = [key | (key, offset) <- placed, offset >= block.offset, offset < block.offset + block.size]
                  ]

-- | Five records with keys of 2 bytes, as their key in hex and their size.
fiveRecords :: [(Text, Int)]
fiveRecords = [("0001", 3000), ("0002", 1000), ("0003", 200), ("0004", 5000), ("0005", 10)]

-- | The size of a record whose first byte is its size, that byte
-- included; a first byte of 0 is not a size.
firstByteSize :: ByteString -> Int
firstByteSize bytes = case BS.uncons bytes of
  Nothing -> 0
  Just (0, _) -> -1
  Just (size, _) -> fromIntegral size

-- | Three records of 2,000 bytes: the byte 01, 02 or 03, which is the key,
-- then zeros.
threeRecords :: [ByteString]
threeRecords = [BS.cons k (BS.replicate 1999 0) | k <- [1, 2, 3]]

-- | The table of records that are given by the hex of their key and their
-- size, added one by one.
tableOf :: Int -> [(Text, Int)] -> Either String FirstKeys
tableOf keySize records = tableOfKeys keySize [(hex key, size) | (key, size) <- records]

-- | The table of records that are given by their key and their size,
-- added one by one.
tableOfKeys :: Int -> [(ByteString, Int)] -> Either String FirstKeys
tableOfKeys keySize = firstKeys . foldl (\filling (key, size) -> addRecord key size filling) (noRecords keySize)

-- | A record of 12 bytes: a number in 8 bytes, most significant first,
-- which is its key, then 4 bytes ee.
numbered :: Int -> ByteString
numbered k = BL.toStrict (toLazyByteString (word32BE 0 <> word32BE (fromIntegral k))) <> BS.replicate 4 0xee

-- | Records of a file, as a key of 4 bytes and a size: keys that rise,
-- and stay the same once in ten, and sizes from a few bytes to more than
-- a block.
recordSizes :: Gen [(ByteString, Int)]
recordSizes = do
  steps <- listOf1 (frequency [(9, chooseInt (1, 1000)), (1, pure 0)])
  sizes <- mapM (const (frequency [(20, chooseInt (5, 400)), (1, chooseInt (4000, 9000))])) steps
  pure (zip (map (BS.drop 4 . BS.take 8 . numbered) (scanl1 (+) steps)) sizes)

-- | A record of a size with a key of 2 bytes, as its hex: the key, the
-- size of the record in 2 bytes, most significant first, then zeros.
sized :: (Text, Int) -> ByteString
sized (key, size) = hex key <> BL.toStrict (toLazyByteString (word16BE (fromIntegral size))) <> BS.replicate (size - 4) 0

-- | The size of the record of 'sized' at an offset of a part.
sizeIn :: ByteString -> Int -> Int
sizeIn part at = 256 * fromIntegral (BS.index part (at + 2)) + fromIntegral (BS.index part (at + 3))

-- | The same record with a key of 4 bytes.
sized4 :: (ByteString, Int) -> ByteString
sized4 (key, size) = key <> BL.toStrict (toLazyByteString (word16BE (fromIntegral size))) <> BS.replicate (size - 6) 0

-- | The size of the record of 'sized4' at an offset of a part.
sizeIn4 :: ByteString -> Int -> Int
sizeIn4 part at = 256 * fromIntegral (BS.index part (at + 4)) + fromIntegral (BS.index part (at + 5))

-- | Records of a file whose keys all differ, as 'partKeys' wants them,
-- of 6 bytes at least.
risingRecords :: Gen [(ByteString, Int)]
risingRecords = do
  records <- recordSizes
  pure [(key, max 6 size) | ((key, size), earlier) <- zip records (Nothing : map (Just . fst) records), Just key /= earlier]

-- | A run of records of 3 bytes, sorted by their bytes, some of them
-- equal.
sortedRun :: Gen ByteString
sortedRun = do
  count <- chooseInt (0, 40)
  BS.concat . sort <$> mapM (const (BS.pack <$> mapM (const (fromIntegral <$> chooseInt (0, 3))) [1 .. 3 :: Int])) [1 .. count]

-- | A list cut into parts, some of them empty.
cutRecords :: [a] -> Gen [[a]]
cutRecords [] = pure []
cutRecords records = do
  size <- chooseInt (0, min 30 (length records))
  (take size records :) <$> cutRecords (drop size records)
