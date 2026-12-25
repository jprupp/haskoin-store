-- | The records of @addresses@ of a sediment folder from the address
-- records of the spread, against a plain version that works with lists and
-- a map: the bytes must be the same.
module Haskoin.Store.Bootstrap.RowsSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, putLE, runPut)
import Data.Function (on)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (groupBy, partition, sort)
import Data.Map.Strict qualified as M
import Data.Word (Word32, Word64)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Rows
import Haskoin.Store.Bootstrap.Spread (addressRecordSize)
import Haskoin.Store.Database.Records
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Settled.Build.ScanFiles (LargeFees)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

-- | The fee of each transaction, from its number, different for each. Those
-- of 7 and of each third one after it need more than 4 bytes; that of 4 is
-- the greatest that does not, and that of 7 the least that does.
feeOf :: Word32 -> Word64
feeOf = \case
  4 -> 2 ^ (32 :: Int) - 2
  7 -> 2 ^ (32 :: Int) - 1
  n
    | n > 7 && n `mod` 3 == 1 -> 2 ^ (32 :: Int) + fromIntegral n
    | otherwise -> fromIntegral n * fromIntegral n * 1000 + 1

-- | The large ones, of 40 transactions.
largeFees :: LargeFees
largeFees = IntMap.fromList [(fromIntegral n, feeOf n) | n <- [0 .. 39], feeOf n >= 2 ^ (32 :: Int) - 1]

-- | The key of an address. The keys rise with the numbers.
keyOf :: Int -> ByteString
keyOf n = B.cons (fromIntegral (40 * n)) (B.replicate (addressKeySize - 1) (fromIntegral (7 * n)))

-- | An address record: the number of a transaction with an output to an
-- address, the amount, and the number of the transaction that spends it.
record :: ByteString -> Word32 -> Word64 -> Maybe Word32 -> ByteString
record key payer amount spender =
  key <> runPut (putBE payer >> putBE amount) <> maybe (B.replicate 8 0xff) spent spender
  where
    spent n = runPut (putBE n >> putLE @Word32 (fromIntegral (min (2 ^ (32 :: Int) - 1) (feeOf n))))

-- | Records of a few addresses, in no order.
genRecords :: Gen [ByteString]
genRecords = listOf $ do
  key <- keyOf <$> choose (0, 5)
  payer <- choose (0, 39)
  amount <- oneof [pure 0, choose (1, 1000), choose (1, 2_100_000_000_000_000)]
  record key payer amount <$> oneof [pure Nothing, Just <$> choose (0, 39)]

-- | What the code gives for the records of some buckets, with this memory.
rowsOf :: Int -> LargeFees -> [[ByteString]] -> IO [(ByteString, ByteString)]
rowsOf memory large buckets =
  withSystemTempDirectory "haskoin-store-rows" $ \dir -> do
    let paths = [dir </> "spread-" <> show n | n <- [1 .. length buckets]]
    sequence_ (zipWith (\path -> B.writeFile path . B.concat) paths buckets)
    given <- newIORef []
    -- the last bucket has no file
    addressRecordsOf 2 memory large 3 (paths <> [dir </> "none"]) $ \key value -> modifyIORef' given ((key, value) :)
    reverse <$> readIORef given

spec :: Spec
spec = describe "the records of the addresses" $ do
  modifyMaxSuccess (const 10)
    . prop "are those of the plain version, in their order, with memory for one bucket at a time and for all"
    $ forAll genRecords
    $ \records -> forAll (elements [1, 2 ^ (30 :: Int)]) $ \memory -> ioProperty $ do
      -- an address is in one bucket, and the buckets are in the order of the keys
      let (some, others) = partition ((< keyOf 3) . B.take addressKeySize) records
      (=== sort (plainRows 3 records)) <$> rowsOf memory largeFees [some, others]
  it "join the outputs and the spends of one transaction, and leave out the fee of one that only pays" $ do
    let key = keyOf 2
        records = [record key 4 10 (Just 7), record key 7 5 Nothing, record key 7 1 (Just 21)]
    rows <- rowsOf 1 largeFees [records]
    rows `shouldBe` sort (plainRows 3 records)
    -- the numbers 4, 7 and 21, of the spans of 8 numbers 0 and 2; one balance
    length rows `shouldBe` 3
  it "refuse a cut bucket and a large fee that is not listed" $ do
    let refusal why (FileError _ given) = given == why
    rowsOf 1 mempty [[record (keyOf 2) 4 10 (Just 7)]]
      `shouldThrow` refusal "the fee of transaction 7 is not in the file of the large fees"
    rowsOf 1 largeFees [[B.drop 1 (record (keyOf 2) 4 10 Nothing)]]
      `shouldThrow` refusal "a bucket file does not hold whole records"
  it "are planned in buckets of a size, within the files that may be open, and in the memory of a bucket" $ do
    let size = addressBucketBytes
    [ addressBucketsFor 100 0,
      addressBucketsFor 100 size,
      addressBucketsFor 100 (size + 1),
      addressBucketsFor 100 (1000 * size),
      addressBucketsFor 0 size
      ]
      `shouldBe` [1, 1, 2, 100, 1]
    -- the bucket and its sorted copy, and room for what a record gives
    addressTaskBytes (addressRecordSize * 1000) `shouldSatisfy` (>= (2 * addressRecordSize + 122) * 1000)

-- | The records of the run of some address records, with a list of them all
-- and a map for each address.
plainRows :: Int -> [ByteString] -> [(ByteString, ByteString)]
plainRows bits = concatMap one . groupBy ((==) `on` B.take addressKeySize) . sort
  where
    one [] = []
    one rs@(r : _) =
      let key = either error id (addressKeyFrom (B.take addressKeySize r))
          fundings = map funding rs
          ofFunding (paid, spent) = paid : maybe [] pure spent
          entries = M.fromListWith plusEntry [(e.number, e) | e <- concatMap ofFunding fundings]
          unspent = [paid | (paid, Nothing) <- fundings]
          balance =
            BalVal
              { confirmed = sum (map (.paid) unspent),
                unconfirmed = 0,
                utxo = fromIntegral (length unspent),
                txs = fromIntegral (M.size entries),
                received = sum [paid.paid | (paid, _) <- fundings]
              }
          spans = groupBy ((==) `on` (spanOf bits . (.number))) (reverse (M.elems entries))
       in (balanceKey key, encodeBalance balance)
            : [(rowKey key (spanOf bits e.number), encodeEntries bits es) | es@(e : _) <- spans]
    -- an output paid to the address, and the spend of it, if any
    funding r =
      ( entryOf (fromIntegral (be32 r 12)) amount 0 0,
        if B.all (== 0xff) (B.drop 24 r)
          then Nothing
          else Just (entryOf (fromIntegral (be32 r 24)) 0 amount (feeOf (be32 r 24)))
      )
      where
        amount = be64 r 16

-- | Numbers of bytes at a place.
be32 :: ByteString -> Int -> Word32
be32 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 4 (B.drop at b))

be64 :: ByteString -> Int -> Word64
be64 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 8 (B.drop at b))
