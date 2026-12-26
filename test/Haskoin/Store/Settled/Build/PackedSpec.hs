-- | The packed records of the temporary files of the first build: what is
-- packed comes back, whatever the records, and is smaller than before for
-- the records of a chain.
module Haskoin.Store.Settled.Build.PackedSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BSI
import Data.Vector.Storable qualified as VS
import Foreign.Storable (Storable)
import Haskoin.Store.Settled.Build.Packed
import Haskoin.Store.Settled.Build.Runs (packed, unpacked)
import Haskoin.Store.Settled.Build.ScanFiles (storedRecords)
import Haskoin.Store.Settled.Scan.BuildRecord
import Test.Hspec

spec :: Spec
spec = describe "the packed records" $ do
  it "give back spends with the smallest and the largest numbers, in any order" $
    roundTrip spendForm edgeSpends `shouldReturn` Just edgeSpends
  it "give back address records with the smallest and the largest numbers, made and spent, and with any key" $
    roundTrip addressForm edgeAddresses `shouldReturn` Just edgeAddresses
  it "are no bytes for no record" $
    BS.concat <$> packed spendForm (bytesOf ([] :: [SpendRecord])) `shouldReturn` ""
  it "take no more than the most that their kind says, and 8 bytes for the head of the block" $ do
    let most form records = 8 + form.mostPacked * length records
    spends <- BS.concat <$> packed spendForm (bytesOf edgeSpends)
    BS.length spends `shouldSatisfy` (<= most spendForm edgeSpends)
    addresses <- BS.concat <$> packed addressForm (bytesOf edgeAddresses)
    BS.length addresses `shouldSatisfy` (<= most addressForm edgeAddresses)
  it "of more spends than one block holds are in several blocks, each no larger than the buffer, and come back" $ do
    blocks <- packed spendForm (bytesOf manySpends)
    length blocks `shouldSatisfy` (> 1)
    maximum (map BS.length blocks) `shouldSatisfy` (<= packBufferBytes)
    unpacked spendForm (BS.concat blocks) `shouldReturn` Just (bytesOf manySpends)
  it "of the spends of a chain take less than 15 bytes each" $ do
    size <- BS.length . BS.concat <$> packed spendForm (bytesOf manySpends)
    size `shouldSatisfy` (< 15 * length manySpends)
  it "are refused when their last block is cut, in its head or in its records" $ do
    file <- BS.concat <$> packed spendForm (bytesOf edgeSpends)
    mapM (\size -> unpacked spendForm (BS.take size file)) [1, 7, 8, BS.length file - 1]
      `shouldReturn` [Nothing, Nothing, Nothing, Nothing]

-- | The numbers at which a packed number changes its size, or its sign
-- changes, and those of the ends.
edges :: (Integral a, Bounded a) => [a]
edges = [0, maxBound, 1, 127, 128, 63, 64, 16383, 16384, 0, maxBound - 1, maxBound, maxBound, 0]

edgeSpends :: [SpendRecord]
edgeSpends =
  [SpendRecord "a91df09c9aacb4d6" height 0 7 0 | height <- edges]
    <> [SpendRecord "ffffffffffffffff" 5 output 7 0 | output <- edges]
    <> [SpendRecord "0000000000000000" 5 1 spender 0 | spender <- edges]
    <> [SpendRecord "22488efb894b3fa9" 5 1 7 input | input <- edges]

edgeAddresses :: [AddressRecord]
edgeAddresses =
  [ AddressRecord key 5 9 (Just 2)
  | key <-
      ["\xa9\x1d\xf0\x9c\x9a\xac\xb4\xd6\x00\x11\x22\x33", "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff", anyKey]
  ]
    <> [AddressRecord anyKey tx 9 (Just 2) | tx <- edges]
    <> [AddressRecord anyKey 5 amount (Just 2) | amount <- edges]
    -- The largest position is the mark of a spend
    <> [AddressRecord anyKey 5 9 output | output <- Nothing : map Just (filter (< maxBound) edges)]
  where
    anyKey = "\0\0\0\0\0\0\0\0\0\0\0\0"

-- | Spends in the order of a scan, of outputs of 5,000 blocks.
manySpends :: [SpendRecord]
manySpends =
  [ SpendRecord "f697acc97c05d5b2" (800000 + n * 7919 `mod` 5000) (n `mod` 3) (1000000000 + n `div` 3) (n `mod` 2)
  | n <- [0 .. 79999]
  ]

bytesOf :: (Storable a) => [a] -> ByteString
bytesOf records = uncurry BSI.fromForeignPtr0 (VS.unsafeToForeignPtr0 (VS.unsafeCast (VS.fromList records)))

roundTrip :: (Storable a) => Form -> [a] -> IO (Maybe [a])
roundTrip form records = do
  file <- BS.concat <$> packed form (bytesOf records)
  fmap (>>= fmap VS.toList . storedRecords) (unpacked form file)
