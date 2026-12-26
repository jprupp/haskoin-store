-- | The router kernel: on records written out in hex, against a plain
-- partition in Haskell on generated records, with buffers of every size,
-- and on the arguments that it must refuse.
module Haskoin.Store.Settled.Kernel.RouteSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.Kernel.Route
import System.IO.Unsafe (unsafePerformIO)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, choose, chooseInt, elements, forAll, frequency, ioProperty, vectorOf, (===))

spec :: Spec
spec = do
  describe "routeRecords by a table" $ do
    it "puts each record in the bucket that the table gives its number" $
      -- Numbers 0, 1 and 2 go to buckets 2, 0 and 1
      routeRecords
        (VS.fromList [2, 0, 1])
        3
        64
        5
        (foldMap hex ["00000000aa", "00000001bb", "00000002cc", "00000001dd"])
        `shouldBe` Right [foldMap hex ["00000001bb", "00000001dd"], hex "00000002cc", hex "00000000aa"]
    it
      "reads the number from the first 4 bytes of a record, most significant byte first, and copies the whole \
      \record"
      $
      -- 128 is 80 in the fourth byte, and 258 is 01 in the third and 02 in
      -- the fourth
      routeRecords
        (VS.generate 259 (\n -> if n == 128 then 1 else if n == 258 then 2 else 0))
        3
        64
        6
        (foldMap hex ["00000102aaaa", "00000080bbbb", "00000000cccc"])
        `shouldBe` Right [hex "00000000cccc", hex "00000080bbbb", hex "00000102aaaa"]
    it "keeps the records of a bucket in the order of the array" $
      routeRecords (VS.replicate 10 0) 1 64 5 (foldMap hex ["0000000901", "0000000102", "0000000503"])
        `shouldBe` Right [foldMap hex ["0000000901", "0000000102", "0000000503"]]
    it "gives an empty bucket for a bucket that no record names" $
      routeRecords (VS.fromList [2]) 3 64 4 (hex "00000000") `shouldBe` Right ["", "", hex "00000000"]
    it "gives empty buckets for no record" $
      routeRecords (VS.fromList [0]) 2 64 4 "" `shouldBe` Right ["", ""]
    it "gives the same buckets with buffers of one record, which are written out at each record" $
      routeRecords
        (VS.fromList [0, 0, 1, 1, 1])
        2
        4
        4
        (foldMap hex ["00000002", "00000000", "00000003", "00000001", "00000004"])
        `shouldBe` Right [foldMap hex ["00000000", "00000001"], foldMap hex ["00000002", "00000003", "00000004"]]
    it "stops at the third record, whose number 3 is past the end of a table of 3 numbers" $
      routeRecords
        (VS.fromList [0, 0, 0])
        1
        64
        4
        (foldMap hex ["00000000", "00000002", "00000003", "00000001"])
        `shouldBe` Left (NoBucket 2)
    it "stops at the second record, whose number has bucket 2 in the table, when there are 2 buckets" $
      routeRecords (VS.fromList [1, 2]) 2 64 4 (foldMap hex ["00000000", "00000001"])
        `shouldBe` Left (NoBucket 1)
    it "stops at the first record when the table is empty" $
      routeRecords VS.empty 2 64 4 (hex "00000000") `shouldBe` Left (NoBucket 0)

  describe "routeEvenly" $
    it "cuts the numbers of 4 bytes in three even parts, whose last numbers are 55555555 and aaaaaaaa in hex" $
      partedIn 3 (map hex ["ffffffffaa", "55555556bb", "00000000cc", "55555555dd", "aaaaaaabee", "aaaaaaaaff"])
        `shouldReturn` ( Right (),
                         [ foldMap hex ["00000000cc", "55555555dd"],
                           foldMap hex ["55555556bb", "aaaaaaaaff"],
                           foldMap hex ["ffffffffaa", "aaaaaaabee"]
                         ]
                       )

  describe "routeRecords refuses" $ do
    it "records of 3 bytes, shorter than their number" $
      routeRecords (VS.fromList [0, 1]) 2 64 3 (hex "000000") `shouldBe` Left BadLayout
    it "buffers of 5 bytes for records of 6" $
      routeRecords (VS.fromList [0, 1]) 2 5 6 (hex "000000000000") `shouldBe` Left BadLayout
    it "9 bytes of records of 4 bytes" $
      routeRecords (VS.fromList [0, 1]) 2 64 4 (BS.replicate 9 0) `shouldBe` Left BadLayout
    it "a record size of 0" $
      routeRecords (VS.fromList [0, 1]) 2 64 0 "" `shouldBe` Left BadLayout

  describe "on records of every shape of 'routingGrid'" $ do
    it "routeRecords by a table gives each bucket the records whose number the table sends there" $
      [c | c <- routingGrid, uncurry (/=) (byTable c)] `shouldBe` []
    it
      "route gives each full buffer as a whole count of records that fit in the buffer, and leaves the rest \
      \to drain"
      $ mapM_ (\c -> fullBuffers c >>= \(got, wanted) -> (c, got) `shouldBe` (c, wanted)) routingGrid

  describe "on generated records" $ do
    prop "routeRecords by a table gives each bucket the records whose number the table sends there" $
      forAll routing (uncurry (===) . byTable)
    prop
      "route gives each full buffer as a whole count of records that fit in the buffer, and leaves the rest \
      \to drain"
      $ forAll routing (ioProperty . fmap (uncurry (===)) . fullBuffers)

-- | What 'routeEvenly' puts in each of so many buckets, from records of
-- one size.
partedIn :: Int -> [ByteString] -> IO (Either RouteError (), [ByteString])
partedIn count records = do
  parts <- newIORef IntMap.empty
  let keep bucket bytes size = do
        part <- BS.packCStringLen (castPtr bytes, size)
        modifyIORef' parts (IntMap.insertWith (flip (<>)) bucket part)
  routed <- withBuckets count 64 $ \buckets -> do
    routed <- BS.useAsCStringLen (BS.concat records) $ \(bytes, size) ->
      routeEvenly (fromIntegral count) buckets (size `div` length records) (castPtr bytes) (length records) keep
    routed <$ drain buckets keep
  byBucket <- readIORef parts
  pure (routed, [IntMap.findWithDefault "" bucket byBucket | bucket <- [0 .. count - 1]])

-- | What 'routeRecords' by a table gives, and the plain partition: number
-- N goes to bucket N modulo the count, in a table of 50.
byTable :: (Int, Int, Int, [ByteString]) -> (Either RouteError [ByteString], Either RouteError [ByteString])
byTable (count, capacity, size, records) =
  ( routeRecords (tableOf count) count capacity size (BS.concat numbered),
    Right
      [ BS.concat [record | record <- numbered, fromIntegral (BS.index record 3) `mod` count == bucket]
      | bucket <- [0 .. count - 1]
      ]
  )
  where
    numbered = map inTable records

-- | The table that sends number N to bucket N modulo this count, for the
-- numbers below 50.
tableOf :: Int -> VS.Vector Word32
tableOf count = VS.fromList [fromIntegral (n `mod` count) | n <- [0 .. 49 :: Int]]

-- | The record with its number modulo 50, which 'tableOf' has.
inTable :: ByteString -> ByteString
inTable record = BS.pack [0, 0, 0, fromIntegral (numberOf record `mod` 50)] <> BS.drop 4 record

-- | What 'route' and 'drain' give of the buffers: whether it routed, that
-- every buffer given is a whole count of records that fit in a buffer, and
-- the bytes of all; and what they must be.
fullBuffers ::
  (Int, Int, Int, [ByteString]) ->
  IO ((Either RouteError (), Bool, Int), (Either RouteError (), Bool, Int))
fullBuffers (count, capacity, size, records) = do
  given <- newIORef []
  let note _ _ bytes = modifyIORef' given (bytes :)
  routed <- withBuckets count capacity $ \buckets -> do
    routed <- BS.useAsCStringLen (BS.concat (map inTable records)) $ \(bytes, _) ->
      route (tableOf count) buckets size (castPtr bytes) (length records) note
    drain buckets note
    pure routed
  sizes <- readIORef given
  pure
    ( (routed, all (\bytes -> bytes > 0 && bytes <= capacity && bytes `mod` size == 0) sizes, sum sizes),
      (Right (), True, size * length records)
    )

-- | Every shape that 'routing' draws from, at its edges: one bucket, two,
-- three and twelve; records of 4, 5 and 40 bytes; buffers of one record,
-- of one record and all but one byte of another, of five records, and of
-- five and all but one byte; and no record, one, a buffer's worth, one
-- more, and 120. The numbers of the records go through 0, 2^32 - 1, the
-- two sides of each half and third, and others.
routingGrid :: [(Int, Int, Int, [ByteString])]
routingGrid =
  [ (count, capacity, size, take n (records size))
  | count <- [1, 2, 3, 12],
    size <- [4, 5, 40],
    capacity <- [size, 2 * size - 1, 5 * size, 6 * size - 1],
    n <- nub [0, 1, capacity `div` size, capacity `div` size + 1, 120]
  ]
  where
    records size =
      [ hex number <> BS.replicate (size - 4) (fromIntegral k)
      | (k, number) <- zip [0 :: Int ..] (cycle numbers)
      ]
    numbers =
      ["00000000", "ffffffff", "7fffffff", "80000000", "55555555", "55555556", "aaaaaaaa", "aaaaaaab", "12345678"]

-- | The number at the start of a record: its first 4 bytes, most
-- significant byte first.
numberOf :: ByteString -> Word32
numberOf = BS.foldl' (\number byte -> number * 256 + fromIntegral byte) 0 . BS.take 4

-- | A count of buckets, the size of a buffer, the size of a record, and
-- records of that size. The numbers are spread over all their values,
-- with the two ends among them. The buffers hold from one record to a
-- few, with bytes to spare or not, so that most are written out several
-- times.
routing :: Gen (Int, Int, Int, [ByteString])
routing = do
  count <- chooseInt (1, 12)
  size <- chooseInt (4, 40)
  capacity <- (+) <$> ((size *) <$> chooseInt (1, 5)) <*> elements [0, size - 1]
  records <- chooseInt (0, 120) >>= \n -> vectorOf n (record size)
  pure (count, capacity, size, records)
  where
    record size = (<>) <$> number <*> (BS.pack <$> vectorOf (size - 4) (choose (0, 255)))
    number =
      frequency
        [ (1, pure (hex "00000000")),
          (1, pure (hex "ffffffff")),
          (8, BS.pack <$> vectorOf 4 (choose (0, 255)))
        ]

-- | The records of an array, by bucket: for each of this count of
-- buckets, the records whose number names it, in the order in which the
-- array has them. The arguments are the count of buckets, the size of a
-- buffer and of a record in bytes, and the records, one after the other.
--
-- It holds every record twice, and runs 'route' and 'drain' as a task
-- of the bootstrap does. The size of the buffers changes nothing in the
-- result. Bytes that are not a
-- whole count of records are a 'BadLayout'.
routeRecords :: VS.Vector Word32 -> Int -> Int -> Int -> ByteString -> Either RouteError [ByteString]
routeRecords table asked capacity recordSize records
  | recordSize <= 0 || BS.length records `mod` recordSize /= 0 = Left BadLayout
  | otherwise = unsafePerformIO $ withBuckets asked capacity $ \buckets -> do
      -- The parts of each bucket, last first
      parts <- newIORef IntMap.empty
      let keep bucket bytes size = do
            part <- BS.packCStringLen (castPtr bytes, size)
            modifyIORef' parts (IntMap.insertWith (<>) bucket [part])
      routed <- unsafeUseAsCStringLen records $ \(bytes, size) ->
        route table buckets recordSize (castPtr bytes) (size `div` recordSize) keep
      drain buckets keep
      byBucket <- readIORef parts
      pure
        ( [ BS.concat (reverse (IntMap.findWithDefault [] bucket byBucket))
          | bucket <- [0 .. bucketCount buckets - 1]
          ]
            <$ routed
        )
