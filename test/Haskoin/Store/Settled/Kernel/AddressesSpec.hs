-- | The kernel of the address step: the order that it gives the records of a
-- bucket, against a sort of a list, and the coins that it finds, against a
-- plain search.
module Haskoin.Store.Settled.Kernel.AddressesSpec (spec) where

import Data.Bits (complement, setBit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Bytewise (putBE, runPut)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort, sortOn)
import Data.Ord (Down (..))
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Build.Packed (addressForm)
import Haskoin.Store.Settled.Build.Runs (packed)
import Haskoin.Store.Settled.Kernel.Addresses
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

-- | An address record: the key, the number of the transaction, the amount and
-- the position, or 'maxBound' for an input.
record :: ByteString -> Word32 -> Word64 -> Word32 -> ByteString
record key tx amount position = key <> runPut (putBE (complement tx) >> putBE amount >> putBE position)

-- | What the kernel gives for a bucket file with these blocks: the records in
-- their order, and those of each call of the action. 'Nothing' when it
-- refuses the bucket, that must have so many records.
sorted :: (Int, Int) -> Int -> [[ByteString]] -> IO (Maybe ([ByteString], [[ByteString]]))
sorted part count blocks = do
  file <- B.concat . concat <$> mapM (packed addressForm . B.concat) blocks
  seen <- newIORef []
  allocaBytes (B.length file + padding) $ \memory -> do
    unsafeUseAsCStringLen file $ \(from, size) -> copyBytes memory (castPtr from) size
    (records, whole) <- BI.createUptoN' (28 * count) $ \to -> do
      whole <- sortedBucket part (memory, B.length file) (count, to) $ \plain n -> do
        own <- B.packCStringLen (castPtr plain, 28 * n)
        modifyIORef' seen (pieces own :)
      pure (28 * count, whole)
    given <- reverse <$> readIORef seen
    pure (if whole then Just (pieces records, given) else Nothing)

pieces :: ByteString -> [ByteString]
pieces bytes
  | B.null bytes = []
  | otherwise = let (one, rest) = B.splitAt 28 bytes in one : pieces rest

-- | The key and the number of the transaction of a record.
place :: ByteString -> ByteString
place = B.take 16

-- | Numbers that look random, the same each time.
numbers :: Word64 -> [Word64]
numbers = iterate (\n -> let x = n * 6364136223846793005 + 1442695040888963407 in x)

-- | A key of the bucket of this index of 7 even parts, made from a number.
keyOf :: Word32 -> Word64 -> ByteString
keyOf bucket n = runPut (putBE (first + offset) >> putBE (n * 0x9e3779b97f4a7c15))
  where
    offset = fromIntegral (n `div` 2 ^ (32 :: Int)) `mod` 600_000_000
    first = fromIntegral ((fromIntegral bucket * 2 ^ (32 :: Int) + 6) `div` 7 :: Word64) :: Word32

-- | Amounts of every size in bits.
amounts :: Gen Word64
amounts = choose (0, 64 :: Int) >>= \bits -> choose (0, fromIntegral (2 ^ bits - 1 :: Integer))

spec :: Spec
spec = do
  describe "sortedBucket" $ do
    modifyMaxSuccess (const 50)
      . prop "gives the records by their keys, the newest first, whatever the order of the blocks and in them"
      $ forAll ((,) <$> choose (1, 40) <*> listOf (listOf ((,,) <$> choose (0, 39) <*> choose (0, 300) <*> amounts)))
      $ \(addresses, given) -> ioProperty $ do
        let blocks = map (map made) given
            made (n, tx, amount) = record (keyOf 3 (some !! (n `mod` addresses))) tx amount (fromIntegral n)
            some = numbers 1
        result <- sorted (7, 3) (length (concat blocks)) blocks
        pure $ case result of
          Nothing -> counterexample "refused" False
          Just (records, _) ->
            conjoin [map place records === sort (map place (concat blocks)), sort records === sort (concat blocks)]
    it "sorts many records, of one address with most of them and of many with a few, from blocks that overlap" $ do
      let count = 60_000 :: Int
          records =
            [ record (keyOf 6 (if n `mod` 3 == 0 then n `div` 24 else 5)) (tx n) n maxBound
            | n <- map fromIntegral [0 .. count - 1]
            ]
          -- two files of the node, each with every other thousand of the numbers
          tx n = fromIntegral (if n < 30_000 then spread n 0 else spread (n - 30_000) 1)
          spread n file = n + 1000 * (n `div` 1000 + file)
          chunks rs = case splitAt 1758 rs of
            (some, []) -> [some]
            (some, rest) -> some : chunks rest
      sorted (7, 6) count (reverse (chunks records)) >>= \case
        Nothing -> expectationFailure "refused"
        Just (found, given) -> do
          -- no two are of one address and one transaction
          (found == sort records) `shouldBe` True
          -- the block of the oldest transactions first
          let firsts = [B.take 4 (B.drop 12 r) | r : _ <- given]
          firsts `shouldBe` sortOn Down firsts
          sum (map length given) `shouldBe` count
    it "refuses a key of another bucket, and a count that is not that of the records" $ do
      let block = [record (keyOf 3 9) 1 2 3, record (keyOf 3 8) 1 2 3]
      sorted (7, 3) 2 [block] >>= (`shouldSatisfy` maybe False ((== 2) . length . fst))
      sorted (7, 3) 3 [block] `shouldReturn` Nothing
      sorted (7, 2) 2 [block] `shouldReturn` Nothing
      sorted (7, 4) 2 [block] `shouldReturn` Nothing
    it "takes a bucket of no record" $
      sorted (7, 0) 0 [] `shouldReturn` Just ([], [])
  describe "findCoins" $
    prop "gives the outputs that nothing spends, by the block of their transaction" $
      forAll (listOf1 (choose (1, 3))) $ \sizes ->
        forAll (listOf ((,) <$> choose (0, sum sizes - 1) <*> arbitrary @Bool)) $ \picked ->
          forAll (vectorOf (2 * sum sizes) arbitrary) $ \free -> ioProperty $ do
            -- each transaction has two outputs, the second one of its block is
            -- at the position after the first
            let starts = scanl (+) 0 sizes
                heightOf tx = length (takeWhile (<= tx) starts) - 1
                position tx second = 2 * (tx - starts !! heightOf tx) + fromEnum second
                key = B.pack [1 .. 12]
                given =
                  [ (tx, position tx second, free !! (2 * tx + fromEnum second))
                  | (tx, second) <- picked
                  ]
                records =
                  B.concat
                    [ record key (fromIntegral tx) 7 (fromIntegral p) <> record key 0 7 maxBound
                    | (tx, p, _) <- given
                    ]
                coin tx p =
                  runPut (putBE @Word32 (fromIntegral tx) >> putBE @Word32 (fromIntegral p) >> putBE @Word64 7) <> key
                outputs =
                  ChainOutputs
                    { unspent = B.pack (bytesOf free),
                      firstOutputs = VS.fromList (map (fromIntegral . (* 2)) starts),
                      firstTxs = VS.fromList (map fromIntegral starts)
                    }
                room = max 1 (B.length records)
            found <- allocaBytes room $ \to ->
              unsafeUseAsCStringLen records $ \(from, size) ->
                findCoins outputs (castPtr from) (size `div` 28) to
                  >>= traverse (\n -> B.packCStringLen (castPtr to, 28 * n))
            pure $
              found
                === Right (B.concat [coin tx p | (tx, p, True) <- given])

bytesOf :: [Bool] -> [Word8]
bytesOf bits = case splitAt 8 bits of
  ([], _) -> []
  (byte, rest) -> foldl' setBit 0 [n | (n, True) <- zip [0 ..] byte] : bytesOf rest
