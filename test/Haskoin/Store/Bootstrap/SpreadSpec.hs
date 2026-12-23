-- | The spread of the fundings of the bootstrap
-- ("Haskoin.Store.Bootstrap.Spread") gives the address records that its
-- description says, worked out plainly: the place of the spender of each
-- output, in the order of the buckets.
module Haskoin.Store.Bootstrap.SpreadSpec (spec) where

import Control.Monad (forM, forM_, replicateM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Bytewise (putBE, putByteString, putLE, runPut)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Spread
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "the spread of the fundings" $ do
  it "gives each funding the place of its spender, in the order of the buckets" $
    property . forAll chainOf $ \chain -> forAll (spendsOf chain) $ \part -> forAll (fundingsOf chain) $ \fundings ->
      forAll (choose (1, 9)) $ \buckets -> ioProperty $ do
        given <- spread chain (0, part) buckets fundings
        return (given === expected chain part buckets fundings)
  it "finds the spenders in a part of the join that starts past the first output" $ do
    let chain = [[1], [2], [1]]
        part = [Nothing, Just (2, 0), Nothing, Nothing]
        fundings = [Funding {output = 1, route = 7, address = B.replicate 44 3, amount = 9}]
    spread chain (1, drop 1 part) 1 fundings `shouldReturn` expected chain part 1 fundings
  it "refuses an output outside the part of the join, and a spender past the chain" $ do
    let chain = [[1], [2], [1]]
        fundings = [Funding {output = 0, route = 7, address = B.replicate 44 3, amount = 9}]
        refused why (FileError _ given) = given == why
    spread chain (1, [Nothing]) 1 fundings
      `shouldThrow` refused "a funding is outside the part of the join that was given"
    spread chain (0, [Just (3, 0)]) 1 fundings `shouldThrow` refused "a spender is past the transactions of the chain"

-- | A chain: for each height, the count of outputs of each of its
-- transactions.
type Chain = [[Int]]

chainOf :: Gen Chain
chainOf = do
  heights <- choose (1, 6)
  replicateM heights (take 5 <$> listOf1 (choose (1, 4)))

-- | The number of the first transaction of each height, then their count.
txStarts :: Chain -> [Word64]
txStarts = scanl (+) 0 . map (fromIntegral . length)

-- | The number of the first output of each height, then their count.
outputStarts :: Chain -> [Word64]
outputStarts = scanl (+) 0 . map (fromIntegral . sum)

-- | The height and the position of each transaction, in the order of the
-- chain.
placesOf :: Chain -> [(Word32, Word32)]
placesOf chain = [(h, p) | (h, txs) <- zip [0 ..] chain, (p, _) <- zip [0 ..] txs]

-- | The place of the transaction of each output, in the order of the chain.
makersOf :: Chain -> [(Word32, Word32)]
makersOf chain = concat (zipWith replicate (concat chain) (placesOf chain))

-- | The spender of each output of the chain, in its order: the number of a
-- transaction and the index of its input, or nothing. Never the coinbase
-- of the first block, which spends nothing: its place is what the spread
-- writes for no spender.
spendsOf :: Chain -> Gen [Maybe (Word32, Word32)]
spendsOf chain = forM (makersOf chain) $ \_ ->
  if txs < 2
    then pure Nothing
    else frequency [(1, pure Nothing), (2, (\s i -> Just (s, i)) <$> choose (1, txs - 1) <*> choose (0, 3000))]
  where
    txs = fromIntegral (length (placesOf chain)) :: Word32

-- | An output of the chain that pays to an address, as the scan gives it.
data Funding = Funding
  { -- | the number of the output in the chain
    output :: !Int,
    -- | the first bits of the address, which choose its bucket
    route :: !Word32,
    -- | the compact form of the address
    address :: !ByteString,
    amount :: !Word64
  }
  deriving (Show)

fundingsOf :: Chain -> Gen [Funding]
fundingsOf chain = do
  outputs <- sublistOf [0 .. length (makersOf chain) - 1] >>= shuffle
  forM outputs $ \output -> do
    route <- oneof [arbitrary, elements [0, maxBound]]
    address <- B.pack <$> vectorOf 44 arbitrary
    amount <- arbitrary
    return Funding {output, route, address, amount}

-- | A height and a position as the scan writes them: inverted, so that the
-- newest is first.
inverted :: (Word32, Word32) -> ByteString
inverted (h, p) = runPut (putBE (maxBound - h) >> putBE (maxBound - p))

-- | The count of each bucket, and the records of all of them.
expected :: Chain -> [Maybe (Word32, Word32)] -> Word32 -> [Funding] -> ([Word64], [ByteString])
expected chain part buckets fundings = (map (fromIntegral . length) byBucket, concat byBucket)
  where
    byBucket = [[record f | f <- fundings, bucket f == b] | b <- [0 .. toInteger buckets - 1]]
    bucket f = toInteger f.route * toInteger buckets `div` 2 ^ (32 :: Int)
    maker f = makersOf chain !! f.output
    record f = f.address <> inverted (maker f) <> runPut (putBE f.amount) <> spender (part !! f.output)
    spender = \case
      Nothing -> B.replicate 8 0xff
      Just (n, _) -> inverted (placesOf chain !! fromIntegral n)

-- | Run the spread, with the number of the first output of the part of the
-- join and the part.
spread :: Chain -> (Word64, [Maybe (Word32, Word32)]) -> Word32 -> [Funding] -> IO ([Word64], [ByteString])
spread chain (partFirst, part) buckets fundings =
  unsafeUseAsCString records $ \fp -> unsafeUseAsCString partBytes $ \pp ->
    allocaBytes (max 1 (count * addressRecordSize)) $ \out -> do
      counts <-
        spreadFundings
          Spread
            { partFirst,
              part = castPtr pp,
              partOutputs = fromIntegral (length part),
              firstOutputs = VS.fromList (init (outputStarts chain)),
              firstTxs = VS.fromList (txStarts chain),
              buckets
            }
          (castPtr fp)
          count
          out
      bytes <- B.packCStringLen (castPtr out, fromIntegral (VS.sum counts) * addressRecordSize)
      return (VS.toList counts, chunks bytes)
  where
    count = length fundings
    records = runPut . forM_ fundings $ \f -> do
      let maker@(height, _) = makersOf chain !! f.output
          inBlock = fromIntegral f.output - outputStarts chain !! fromIntegral height
      putBE f.route
      putByteString (f.address <> inverted maker)
      putBE f.amount
      putBE @Word32 (fromIntegral inBlock)
    partBytes = runPut . forM_ part $ \case
      Nothing -> putLE @Word32 maxBound >> putLE @Word32 maxBound
      Just (s, i) -> putLE s >> putLE i
    chunks b
      | B.null b = []
      | otherwise = B.take addressRecordSize b : chunks (B.drop addressRecordSize b)
