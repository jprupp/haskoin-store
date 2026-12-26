-- | The records of @addresses@ of a sediment folder from the address
-- records of the scan, against a plain version that works with lists and
-- a map: the bytes must be the same.
module Haskoin.Store.Bootstrap.RowsSpec (spec) where

import Control.Monad (forM_)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.Function (on)
import Data.List (groupBy, partition, sort)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.PartRecords (partRecords)
import Haskoin.Store.Bootstrap.Rows
import Haskoin.Store.Database.Records
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Settled.Build.Packed (addressForm)
import Haskoin.Store.Settled.Build.Runs (packed)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

-- | The key of an address. The keys rise with the numbers.
keyOf :: Int -> ByteString
keyOf n = B.cons (fromIntegral (40 * n)) (B.replicate (addressKeySize - 1) (fromIntegral (7 * n)))

-- | The address record of an output or of an input: the number of the
-- transaction, the amount, and the position of the output in its block, or
-- 'Nothing' for an input that spends the amount.
record :: ByteString -> Word32 -> Word64 -> Maybe Word32 -> ByteString
record key tx amount output =
  key <> runPut (putBE (complement tx) >> putBE amount >> putBE (fromMaybe maxBound output))

-- | The address records of an output: of the transaction that pays it, and
-- of the one that spends it, if any.
history :: ByteString -> Word32 -> Word64 -> Maybe Word32 -> [ByteString]
history key payer amount spender =
  record key payer amount (Just 3) : [record key by amount Nothing | Just by <- [spender]]

-- | Records of a few addresses, in no order.
genRecords :: Gen [ByteString]
genRecords = (shuffle . concat =<<) . listOf $ do
  key <- keyOf <$> choose (0, 5)
  payer <- choose (0, 39)
  amount <- oneof [pure 0, choose (1, 1000), choose (1, 2_100_000_000_000_000)]
  history key payer amount <$> oneof [pure Nothing, Just <$> choose (0, 39)]

-- | What the code gives for the records of some buckets.
rowsOf :: [[ByteString]] -> IO [(ByteString, ByteString)]
rowsOf = rowsOfSpans 3

-- | The same for spans of so many bits.
rowsOfSpans :: Int -> [[ByteString]] -> IO [(ByteString, ByteString)]
rowsOfSpans bits buckets =
  withSystemTempDirectory "haskoin-store-rows" $ \dir -> do
    let paths = [dir </> "bucket-" <> show n | n <- [1 .. length buckets]]
    sequence_ (zipWith writeBucket paths buckets)
    rowsOfFiles bits (zip paths (map length buckets))

-- | The records of the run from bucket files that must hold so many records.
rowsOfFiles :: Int -> [(FilePath, Int)] -> IO [(ByteString, ByteString)]
rowsOfFiles bits = partRecords (addressKeySize + 4) . addressParts bits 0 (\_ _ -> pure ())

writeBucket :: FilePath -> [ByteString] -> IO ()
writeBucket path records = B.writeFile path . B.concat =<< packed addressForm (B.concat records)

spec :: Spec
spec = describe "the records of the addresses" $ do
  modifyMaxSuccess (const 10)
    . prop "are those of the plain version, in their order"
    $ forAll genRecords
    $ \records -> ioProperty $ do
      -- an address is in one bucket, and the buckets are in the order of the keys
      let (some, others) = partition ((< keyOf 3) . B.take addressKeySize) records
      (=== sort (plainRows 3 records)) <$> rowsOf [some, [], others]
  it "have rows no larger than the room for the largest, also of transactions that pay and spend large amounts" $
    -- each transaction pays the address and spends what the one before paid,
    -- so 65 outputs fill the row of 64 numbers with both amounts
    forM_ [1 .. 70] $ \count -> do
      let large = 2_100_000_000_000_000
      rows <- rowsOfSpans 6 [concat [history (keyOf 1) n large (Just (n + 1)) | n <- take count [0 ..]]]
      maximum (map (B.length . snd) rows) `shouldSatisfy` (<= largestRow 6 (2 * count))
  it "join the outputs and the spends of one transaction" $ do
    let key = keyOf 2
        records = history key 4 10 (Just 7) <> history key 7 5 Nothing <> history key 7 1 (Just 21)
    rows <- rowsOf [records]
    rows `shouldBe` sort (plainRows 3 records)
    -- the numbers 4, 7 and 21, of the spans of 8 numbers 0 and 2; one balance
    length rows `shouldBe` 3
  it "refuse a bucket that is cut, or that has not the records that the scan counted" $
    withSystemTempDirectory "haskoin-store-rows" $ \dir -> do
      let path = dir </> "bucket"
          refusal (FileError _ given) = given == "a bucket file does not hold the records that the scan counted"
      writeBucket path (history (keyOf 2) 4 10 (Just 5))
      rowsOfFiles 3 [(path, 3)] `shouldThrow` refusal
      B.readFile path >>= B.writeFile path . B.dropEnd 1
      rowsOfFiles 3 [(path, 2)] `shouldThrow` refusal

-- | The records of the run of some address records, with a list of them all
-- and a map for each address.
plainRows :: Int -> [ByteString] -> [(ByteString, ByteString)]
plainRows bits = concatMap one . groupBy ((==) `on` B.take addressKeySize) . sort
  where
    one [] = []
    one rs@(r : _) =
      let key = either error id (addressKeyFrom (B.take addressKeySize r))
          events = map event rs
          entries = M.fromListWith plusEntry [(e.number, e) | (e, _) <- events]
          outputs = [e.paid | (e, True) <- events]
          inputs = [e.spent | (e, False) <- events]
          balance =
            BalVal
              { confirmed = sum outputs - sum inputs,
                unconfirmed = 0,
                utxo = fromIntegral (length outputs - length inputs),
                txs = fromIntegral (M.size entries),
                received = sum outputs
              }
          spans = groupBy ((==) `on` (spanOf bits . (.number))) (reverse (M.elems entries))
       in (balanceKey key, encodeBalance balance)
            : [(rowKey key (spanOf bits e.number), encodeEntries bits es) | es@(e : _) <- spans]
    -- what a transaction paid to the address, or spent, and whether it paid
    event r
      | be32 r 24 == maxBound = (Entry number 0 amount, False)
      | otherwise = (Entry number amount 0, True)
      where
        number = fromIntegral (complement (be32 r 12))
        amount = be64 r 16

-- | Numbers of bytes at a place.
be32 :: ByteString -> Int -> Word32
be32 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 4 (B.drop at b))

be64 :: ByteString -> Int -> Word64
be64 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 8 (B.drop at b))
