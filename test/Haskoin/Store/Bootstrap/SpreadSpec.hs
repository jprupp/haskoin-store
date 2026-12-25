-- | The spread of the fundings of the bootstrap
-- ("Haskoin.Store.Bootstrap.Spread") gives the address records that its
-- description says, worked out plainly: the numbers of the transactions of
-- each output and of the one that spends it, in the order of the buckets.
module Haskoin.Store.Bootstrap.SpreadSpec (spec) where

import Control.Monad (forM, forM_, replicateM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Bytewise (putBE, putByteString, runPut)
import Data.Maybe (fromMaybe)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Spread
import Haskoin.Store.Database.Records (addressKeySize)
import Haskoin.Store.Settled.Scan.BuildRecord (compactAddressSize)
import Sediment.Seeded (Seed, keyed128, seedFromBytes)
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "the spread of the fundings" $ do
  it "gives each funding its transaction and its spender, in the order of the buckets" $
    property . forAll chainOf $ \chain -> forAll (spendsOf chain) $ \part -> forAll (fundingsOf chain) $ \fundings ->
      forAll (choose (1, 9)) $ \buckets -> ioProperty $ do
        given <- spread chain (0, part) buckets fundings
        return (given === expected chain part buckets fundings)
  it "finds the spenders in a part of the join that starts past the first output" $ do
    let chain = [[1], [2], [1]]
        part = [Nothing, Just (2, 0), Nothing, Nothing]
        fundings = [Funding {output = 1, address = B.replicate 44 3, amount = 9}]
    spread chain (1, drop 1 part) 1 fundings `shouldReturn` expected chain part 1 fundings
  it "makes a record from the key of the address, with the numbers most significant byte first" $ do
    let chain = [[1], [2], [1]]
        address = B.cons 3 (B.replicate 32 7) <> B.replicate 11 0
    (_, records) <- spread chain (0, [Nothing, Just (2, 0x01020304), Nothing, Nothing]) 1 [Funding 1 address 0x0506]
    records
      `shouldBe` [ B.take addressKeySize (hash (B.cons 3 (B.replicate 32 7)))
                     <> B.pack [0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 5, 6, 0, 0, 0, 2]
                 ]
  it "refuses an output outside the part of the join, a spender past the chain and an address of no script" $ do
    let chain = [[1], [2], [1]]
        fundings = [Funding {output = 0, address = B.replicate 44 3, amount = 9}]
        refused why (FileError _ given) = given == why
    spread chain (1, [Nothing]) 1 fundings
      `shouldThrow` refused "an output is outside the part of the join that was given"
    spread chain (0, [Just (4, 0)]) 1 fundings `shouldThrow` refused "a spender is past the transactions of the chain"
    spread chain (0, [Nothing]) 1 [Funding {output = 0, address = B.replicate 44 9, amount = 9}]
      `shouldThrow` refused "a funding has a tag that no script has"
    spread chain (0, [Nothing]) 0 fundings `shouldThrow` refused "no bucket to spread the fundings to"
  it "refuses a funding of a place that the chain does not have" $ do
    let chain = [[1], [2], [1]]
        record place = fundingOf (B.replicate 44 3) place 9 0
        refused why (FileError _ given) = given == why
        at place = spreadRecords chain (0, [Nothing]) 1 [record place]
    at (3, 0) `shouldThrow` refused "an output has a height past the chain"
    at (0, 1) `shouldThrow` refused "a place outside its block"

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

-- | The number of a transaction, from its place.
numberOf :: Chain -> (Word32, Word32) -> Word32
numberOf chain (h, p) = fromIntegral (txStarts chain !! fromIntegral h) + p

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
    else frequency [(1, pure Nothing), (2, (\s i -> Just (s, i)) <$> choose (1, txs - 1) <*> arbitrary)]
  where
    txs = fromIntegral (length (placesOf chain)) :: Word32

-- | An output of the chain that pays to an address, as the scan gives it.
data Funding = Funding
  { -- | the number of the output in the chain
    output :: !Int,
    -- | the compact form of the address
    address :: !ByteString,
    amount :: !Word64
  }
  deriving (Show)

fundingsOf :: Chain -> Gen [Funding]
fundingsOf chain = do
  outputs <- sublistOf [0 .. length (makersOf chain) - 1] >>= shuffle
  forM outputs $ \output -> do
    address <- oneof [elements [(0, 20), (1, 20), (2, 20), (3, 32), (5, 32)] >>= paying, program]
    Funding output address <$> arbitrary
  where
    -- the tag, then so many bytes, padded with zeros
    paying (tag, size) = padded . B.cons tag . B.pack <$> vectorOf size arbitrary
    program = do
      size <- choose (2, 40)
      version <- choose (1, 16)
      padded . (B.pack [4, version, fromIntegral size] <>) . B.pack <$> vectorOf size arbitrary
    padded bytes = B.take compactAddressSize (bytes <> B.replicate compactAddressSize 0)

-- | A height and a position as the scan writes them: inverted, so that the
-- newest is first.
inverted :: (Word32, Word32) -> ByteString
inverted (h, p) = runPut (putBE (maxBound - h) >> putBE (maxBound - p))

-- | A keyed hash of addresses.
hash :: ByteString -> ByteString
hash = keyed128 spreadSeed

spreadSeed :: Seed
spreadSeed = fromMaybe (error "a seed of 16 bytes") (seedFromBytes "0123456789abcdef")

-- | The bytes of an address without the zeros after it: a tag, then 20 or
-- 32 bytes, or the version of a witness program, its length in 8 bytes,
-- and the program.
expanded :: ByteString -> ByteString
expanded address = case B.unpack (B.take 3 address) of
  tag : version : size : _
    | tag <= 2 -> B.take 21 address
    | tag == 4 ->
        B.pack [4, version]
          <> runPut (putBE @Word64 (fromIntegral size))
          <> B.take (fromIntegral size) (B.drop 3 address)
  _ -> B.take 33 address

-- | The count of each bucket, and the records of all of them.
expected :: Chain -> [Maybe (Word32, Word32)] -> Int -> [Funding] -> ([Int], [ByteString])
expected chain part buckets fundings = (map length byBucket, concat byBucket)
  where
    byBucket = [[record | (record, bucket) <- records, bucket == b] | b <- [0 .. toInteger buckets - 1]]
    records = [(recordOf f, bucketOf (key f)) | f <- fundings]
    key f = B.take addressKeySize (hash (expanded f.address))
    bucketOf k = B.foldl' (\n x -> n * 256 + toInteger x) 0 (B.take 4 k) * toInteger buckets `div` 2 ^ (32 :: Int)
    recordOf f =
      key f
        <> runPut (putBE (numberOf chain (makersOf chain !! f.output)) >> putBE f.amount)
        <> spender (part !! f.output)
    spender = \case
      Nothing -> B.replicate 4 0xff
      Just (n, _) -> runPut (putBE n)

-- | A record of the scan, of an output of the transaction at this place,
-- with its position in the block. Its first bytes, the route, are not used.
fundingOf :: ByteString -> (Word32, Word32) -> Word64 -> Word32 -> ByteString
fundingOf address place amount inBlock =
  runPut (putBE @Word32 7 >> putByteString (address <> inverted place) >> putBE amount >> putBE inBlock)

-- | Run the spread, with the number of the first output of the part of the
-- join and the part.
spread :: Chain -> (Word64, [Maybe (Word32, Word32)]) -> Int -> [Funding] -> IO ([Int], [ByteString])
spread chain part buckets fundings =
  spreadRecords chain part buckets $
    [ fundingOf f.address maker f.amount (fromIntegral inBlock)
    | f <- fundings,
      let maker@(height, _) = makersOf chain !! f.output
          inBlock = fromIntegral f.output - outputStarts chain !! fromIntegral height
    ]

-- | 'spread', of records of the scan.
spreadRecords :: Chain -> (Word64, [Maybe (Word32, Word32)]) -> Int -> [ByteString] -> IO ([Int], [ByteString])
spreadRecords chain (partFirst, part) buckets records =
  unsafeUseAsCString (B.concat records) $ \fp -> unsafeUseAsCString partBytes $ \pp ->
    allocaBytes room $ \made -> allocaBytes room $ \out -> do
      addressRecords
        Spread
          { partFirst,
            part = castPtr pp,
            partOutputs = fromIntegral (length part),
            firstOutputs = VS.fromList (init (outputStarts chain)),
            firstTxs = VS.fromList (txStarts chain),
            seed = spreadSeed
          }
        (castPtr fp)
        count
        made
      counts <- bucketRecords buckets made count out
      bytes <- B.packCStringLen (castPtr out, VS.sum counts * addressRecordSize)
      return (VS.toList counts, chunks bytes)
  where
    count = length records
    room = max 1 (count * addressRecordSize)
    partBytes = runPut . forM_ part $ \case
      Nothing -> putBE @Word32 maxBound >> putBE @Word32 maxBound
      Just (s, input) -> putBE s >> putBE input
    chunks b
      | B.null b = []
      | otherwise = B.take addressRecordSize b : chunks (B.drop addressRecordSize b)
