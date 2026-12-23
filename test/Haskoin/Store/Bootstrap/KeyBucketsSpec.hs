-- | The records of a run sorted on the drive in buckets of a planned size,
-- and the tx numbers that they hold.
module Haskoin.Store.Bootstrap.KeyBucketsSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as M
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Store.Bootstrap.KeyBuckets
import Haskoin.Store.Bootstrap.Numbers (placeNumber)
import Haskoin.Store.Bootstrap.Table (TableError)
import Haskoin.Store.Database.Records (txNumber32)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.Directory (getFileSize)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

-- | Buckets for keys of 6 bytes, so many, in a folder of their own.
withBuckets :: Int -> (KeyBuckets -> IO a) -> IO a
withBuckets count use =
  withSystemTempDirectory "haskoin-store-key-buckets" $ \dir -> newKeyBuckets dir "records" 6 count >>= use

drained :: KeyBuckets -> IO (Int, [(ByteString, ByteString)])
drained kb = do
  given <- newIORef []
  count <- drainKeyBuckets kb (\key value -> modifyIORef' given ((key, value) :))
  (,) count . reverse <$> readIORef given

-- | A key of 6 bytes, spread evenly over its first 4 by a number below 2^32.
keyOf :: Word32 -> ByteString
keyOf n = runPut (putBE n) <> "\1\2"

spec :: Spec
spec = do
  describe "the buckets of the records of a run" $ do
    modifyMaxSuccess (const 10) . prop "give every record in the order of the keys, whatever the count of buckets" $
      forAll (M.fromList <$> listOf ((,) . B.pack <$> vectorOf 6 arbitrary <*> (B.pack <$> arbitrary))) $ \records ->
        forAll (elements [1, 2, 7, 300]) $ \count -> ioProperty . withBuckets count $ \kb -> do
          -- two writers, as two tasks have
          let (some, others) = splitAt (M.size records `div` 2) (reverse (M.toList records))
          forM_ [some, others] $ \part -> withKeyWriter kb $ \put -> mapM_ (uncurry put) part
          (===) (M.size records, M.toList records) <$> drained kb
    it "keep a value that is larger than the buffer of a writer" $
      withBuckets 3 $ \kb -> do
        let large = B.replicate (writerBuffer + 1) 7
        withKeyWriter kb $ \put -> put (keyOf 9) "a" >> put (keyOf 5) large >> put (keyOf maxBound) "z"
        (count, given) <- drained kb
        (count, map fst given) `shouldBe` (3, [keyOf 5, keyOf 9, keyOf maxBound])
        (snd (given !! 1), snd (given !! 0) == large) `shouldBe` ("a", True)
    it "hold no more bytes than the limit that their count was made for" $ do
      -- 4,096 records of 6 bytes of key, 18 of value and 8 of sizes
      let bytes = 4096 * 32
      forM_ [1024, 4096, 40000, 2 * bytes] $ \limit -> do
        let count = keyBucketsFor limit bytes
        withBuckets count $ \kb -> do
          withKeyWriter kb $ \put -> forM_ [0 .. 4095] $ \n -> put (keyOf (n * 0x100000)) (B.replicate 18 3)
          sizes <- mapM getFileSize (V.toList kb.paths)
          sum sizes `shouldBe` fromIntegral bytes
          -- one record more, where the count does not divide the keys
          maximum sizes `shouldSatisfy` (<= fromIntegral limit + 32)
          minimum sizes `shouldSatisfy` (> 0)
    it "are one at least and 65,536 at most" $
      [keyBucketsFor 100 0, keyBucketsFor 100 100, keyBucketsFor 100 101, keyBucketsFor 1 maxBound, keyBucketsFor 0 5]
        `shouldBe` [1, 1, 2, 65536, 5]
    it "refuse two records of one key, a key of another size, and a bucket that is cut" $ do
      throwsTable . withBuckets 2 $ \kb -> do
        withKeyWriter kb $ \put -> put (keyOf 1) "a" >> put (keyOf 1) "b"
        drained kb
      throwsTable . withBuckets 2 $ \kb -> withKeyWriter kb $ \put -> put "short" "a"
      forM_ [1, 13, 15] $ \size -> throwsTable . withBuckets 1 $ \kb -> do
        withKeyWriter kb $ \put -> put (keyOf 1) "ab"
        B.readFile (V.head kb.paths) >>= B.writeFile (V.head kb.paths) . B.take size
        drained kb
  describe "a tx number" $ do
    it "is refused above 2^32 - 2: 2^32 - 1 marks an unspent output" $ do
      map txNumber32 [0, 0xfffffffe] `shouldBe` [Right 0, Right 0xfffffffe]
      map (isLeft . txNumber32) [0xffffffff, 0x100000000, maxBound] `shouldBe` [True, True, True]
    it "is that of a height and a position, and refused outside the chain, the block and the 32 bits" $ do
      let firsts = VS.fromList [0, 1, 3, 0xfffffffe, 0x100000001]
      [placeNumber firsts 0 0, placeNumber firsts 1 1, placeNumber firsts 3 0]
        `shouldBe` [Right 0, Right 2, Right 0xfffffffe]
      map (uncurry (placeNumber firsts)) [(1, 2), (4, 0), (maxBound, 0), (0, maxBound)]
        `shouldBe` [ Left "a place outside its block",
                     Left "a place outside the chain",
                     Left "a place outside the chain",
                     Left "a place outside its block"
                   ]
      placeNumber firsts 3 1 `shouldSatisfy` isLeft
  where
    throwsTable :: IO a -> Expectation
    throwsTable action = (action >> pure ()) `shouldThrow` (const True :: TableError -> Bool)
