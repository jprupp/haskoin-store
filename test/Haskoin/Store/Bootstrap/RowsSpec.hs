-- | The records of @addresses@ of a sediment folder from the address
-- records of the spread, against a plain version that works with lists and
-- a map: the bytes must be the same.
module Haskoin.Store.Bootstrap.RowsSpec (spec) where

import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, putLE, runPut)
import Data.Function (on)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (groupBy, sort)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.KeyBuckets (drainKeyBuckets, newKeyBuckets)
import Haskoin.Store.Bootstrap.Rows
import Haskoin.Store.Bootstrap.Spread (addressRecordSize)
import Haskoin.Store.Database.Records
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Settled.Build.ScanFiles (LargeFees)
import Haskoin.Store.Settled.Scan.BuildRecord (compactAddressSize)
import Sediment.Seeded (Seed, keyed128, seedFromBytes)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

-- | The number of the first transaction of each height, then the count: 40
-- transactions in five blocks.
firsts :: VS.Vector Word64
firsts = VS.fromList [0, 1, 4, 20, 21, 40]

-- | A fee for each transaction, different for each. Those of 7 and of
-- each third one after it need more than 4 bytes; that of 4 is the
-- greatest that does not, and that of 7 the least that does.
fees :: VS.Vector Word64
fees = VS.generate 40 $ \case
  4 -> 2 ^ (32 :: Int) - 2
  7 -> 2 ^ (32 :: Int) - 1
  n
    | n > 7 && n `mod` 3 == 1 -> 2 ^ (32 :: Int) + fromIntegral n
    | otherwise -> fromIntegral (n * n * 1000 + 1)

-- | The bytes of the file of these fees, and the large ones.
feeFiles :: (ByteString, LargeFees)
feeFiles = (runPut (VS.mapM_ (putLE . short) fees), large)
  where
    short fee = fromIntegral (min (2 ^ (32 :: Int) - 1) fee) :: Word32
    large = IntMap.fromList [(n, fee) | (n, fee) <- zip [0 ..] (VS.toList fees), fee >= 2 ^ (32 :: Int) - 1]

seed :: Seed
seed = fromMaybe (error "a seed of 16 bytes") (seedFromBytes "0123456789abcdef")

-- | An address in its compact form, padded to its size.
compact :: Int -> ByteString
compact n =
  B.take
    compactAddressSize
    (B.cons (if even n then 0 else 5) (B.replicate (if even n then 20 else 32) (fromIntegral n)) <> B.replicate 44 0)

-- | An address record: an output of a transaction to an address, and the
-- transaction that spends it.
record :: ByteString -> (Word32, Word32) -> Word64 -> Maybe (Word32, Word32) -> ByteString
record address place amount spender =
  address <> inverted place <> runPut (putBE amount) <> maybe (B.replicate 8 0xff) inverted spender
  where
    inverted (height, position) = runPut (putBE (complement height) >> putBE (complement position))

-- | Records of a few addresses, in no order.
genRecords :: Gen [ByteString]
genRecords = listOf $ do
  address <- compact <$> choose (0, 5)
  place <- genPlace
  amount <- oneof [pure 0, choose (1, 1000), choose (1, 2_100_000_000_000_000)]
  record address place amount <$> oneof [pure Nothing, Just <$> genPlace]
  where
    genPlace = do
      height <- choose (0, 4)
      let count = firsts VS.! (fromIntegral height + 1) - firsts VS.! fromIntegral height
      (,) height . fromIntegral <$> choose (0, count - 1)

-- | What the code gives for the records of some buckets, with this memory.
-- The file of the fees is said to fit in the page cache when it is above 1.
rowsOf :: Int -> (ByteString, LargeFees) -> [[ByteString]] -> IO [(ByteString, ByteString)]
rowsOf memory (feeBytes, large) buckets =
  withSystemTempDirectory "haskoin-store-rows" $ \dir -> do
    let paths = [dir </> "spread-" <> show n | n <- [1 .. length buckets]]
    sequence_ (zipWith (\path -> B.writeFile path . B.concat) paths buckets)
    B.writeFile (dir </> "fees") feeBytes
    out <- newKeyBuckets dir "addresses" 16 3
    addressRecordsOf 2 memory (keyed128 seed) (dir </> "fees") (memory > 1) large firsts 3 out paths
    given <- newIORef []
    _ <- drainKeyBuckets out (\key value -> modifyIORef' given ((key, value) :))
    reverse <$> readIORef given

spec :: Spec
spec = describe "the records of the addresses" $ do
  modifyMaxSuccess (const 10)
    . prop "are those of the plain version, with memory for one bucket at a time and for all"
    $ forAll genRecords
    $ \records -> forAll (elements [1, 2 ^ (30 :: Int)]) $ \memory -> ioProperty $ do
      -- an address is in one bucket
      let (some, others) = (filter ((< 3) . (`B.index` 1)) records, filter ((>= 3) . (`B.index` 1)) records)
      (=== fmap sort (plainRows (keyed128 seed) fees firsts 3 (B.concat (sort records))))
        . Right
        <$> rowsOf memory feeFiles [some, others]
  it "join the outputs and the spends of one transaction, and leave out the fee of one that only pays" $ do
    let a = compact 2
        records = [record a (2, 0) 10 (Just (2, 3)), record a (2, 3) 5 Nothing, record a (2, 3) 1 (Just (4, 0))]
    rows <- rowsOf 1 feeFiles [records]
    Right rows `shouldBe` fmap sort (plainRows (keyed128 seed) fees firsts 3 (B.concat (sort records)))
    -- the numbers 4, 7 and 21, of the spans of 8 numbers 0 and 2; one balance
    length rows `shouldBe` 3
  it "refuse a place outside its block, an address of no script, a short file of the fees and a cut bucket" $ do
    let good = record (compact 2) (2, 0) 10 Nothing
        refusal why (FileError _ given) = given == why
    rowsOf 1 feeFiles [[record (compact 2) (1, 3) 10 Nothing]] `shouldThrow` refusal "a place outside its block"
    rowsOf 1 feeFiles [[record (compact 2) (2, 0) 10 (Just (5, 0))]] `shouldThrow` refusal "a place outside the chain"
    rowsOf 1 feeFiles [["\9" <> B.drop 1 good]] `shouldThrow` refusal "an address record has a tag that no script has"
    rowsOf 1 (B.drop 1 (fst feeFiles), snd feeFiles) [[good]]
      `shouldThrow` refusal "a transaction has no fee in the file of the fees"
    rowsOf 1 (fst feeFiles, mempty) [[record (compact 2) (2, 0) 10 (Just (2, 3))]]
      `shouldThrow` refusal "the fee of transaction 7 is not in the file of the large fees"
    rowsOf 1 feeFiles [[B.drop 1 good]] `shouldThrow` (const True :: FileError -> Bool)
  it "are planned in buckets of a size, within the files that may be open, and in the memory of a bucket" $ do
    let size = addressBucketBytes
    [ addressBucketsFor 100 0,
      addressBucketsFor 100 size,
      addressBucketsFor 100 (size + 1),
      addressBucketsFor 100 (1000 * size),
      addressBucketsFor 0 size
      ]
      `shouldBe` [1, 1, 2, 100, 1]
    -- the bucket, and two entries of 24 bytes for each record
    addressTaskBytes (addressRecordSize * 1000) `shouldSatisfy` (>= (addressRecordSize + 48) * 1000)

-- | The records of the address records, sorted by address, with a list of
-- them all and a map for each address.
plainRows ::
  (ByteString -> ByteString) ->
  VS.Vector Word64 ->
  VS.Vector Word64 ->
  Int ->
  ByteString ->
  Either String [(ByteString, ByteString)]
plainRows keyed feesByNumber starts bits bytes =
  concat <$> mapM one (groupBy ((==) `on` B.take compactAddressSize) records)
  where
    records =
      [ B.take addressRecordSize (B.drop (i * addressRecordSize) bytes)
      | i <-
          [0 .. B.length bytes `div` addressRecordSize - 1]
      ]
    one [] = Right []
    one rs@(r : _) = do
      address <-
        maybe
          (Left "an address record has a tag that no script has")
          Right
          (expandAddress (B.take compactAddressSize r))
      key <- addressKeyFrom (B.take addressKeySize (keyed address))
      fundings <- mapM funding rs
      let ofFunding (paid, spent) = paid : maybe [] pure spent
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
          rows = [(rowKey key (spanOf bits e.number), encodeEntries bits es) | es@(e : _) <- spans]
      pure ((balanceKey key, encodeBalance balance) : rows)
    -- an output paid to the address, and the spend of it, if any
    funding r = do
      paid <- plainNumber (B.drop compactAddressSize r)
      let amount = be64 r (compactAddressSize + 8)
          spender = B.drop (compactAddressSize + 16) r
      if B.all (== 0xff) spender
        then Right (entryOf paid amount 0 0, Nothing)
        else do
          spent <- plainNumber spender
          fee <- feeOf spent
          Right (entryOf paid amount 0 0, Just (entryOf spent 0 amount fee))
    -- the number of a transaction from its inverted height and position
    plainNumber place = do
      let height = fromIntegral (complement (be32 place 0) :: Word32)
          position = fromIntegral (complement (be32 place 4) :: Word32)
      if height + 1 >= VS.length starts
        then Left "a place outside the chain"
        else
          let number = starts VS.! height + position
           in if number >= starts VS.! (height + 1) then Left "a place outside its block" else Right number
    feeOf number = maybe (Left "a transaction has no fee") Right (feesByNumber VS.!? fromIntegral number)

-- | Numbers of bytes at a place.
be32 :: ByteString -> Int -> Word32
be32 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 4 (B.drop at b))

be64 :: ByteString -> Int -> Word64
be64 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 8 (B.drop at b))
