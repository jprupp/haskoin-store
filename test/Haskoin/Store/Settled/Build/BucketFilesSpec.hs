{-# LANGUAGE OverloadedStrings #-}

-- | The bucket files of step 2 of the first build: files that several
-- threads add whole buffers to.
module Haskoin.Store.Settled.Build.BucketFilesSpec (spec) where

import Control.Concurrent.Async (forConcurrently_)
import Control.Exception (bracket)
import Control.Monad (replicateM_)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (sort)
import Data.Vector.Unboxed qualified as VU
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Build.BucketFiles
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "the bucket files" $ do
  it "creates the folder and an empty file for each bucket" $
    withBuckets 3 $ \_ paths ->
      mapM BS.readFile paths `shouldReturn` ["", "", ""]
  it "adds each buffer at the end of the file of its bucket" $
    withBuckets 2 $ \files paths -> do
      add files 1 "abc"
      add files 0 "de"
      add files 1 "fgh"
      mapM BS.readFile paths `shouldReturn` ["de", "abcfgh"]
  it "gives the size of each file" $
    withBuckets 3 $ \files _ -> do
      add files 0 "abc"
      add files 2 "defgh"
      bucketSizes files `shouldReturn` VU.fromList [3, 0, 5]
  it "keeps each buffer in one piece when 8 threads add 500 buffers of 64 bytes each to one file at once" $
    withBuckets 1 $ \files paths -> do
      forConcurrently_ [1 .. 8] $ \thread ->
        replicateM_ 500 (add files 0 (BS.replicate 64 thread))
      bytes <- BS.concat <$> mapM BS.readFile paths
      -- Each piece of 64 bytes is the buffer of one thread: 8 × 500
      -- pieces, 500 of each thread
      sort (pieces 64 bytes) `shouldBe` concat [replicate 500 (BS.replicate 64 thread) | thread <- [1 .. 8]]
  it "refuses to start on a file that is there" $
    withFolderOf [] $ \out -> do
      BS.writeFile (out </> "0.dat") "left"
      createBuckets out [out </> "0.dat"] `shouldThrow` anyIOException
  where
    withBuckets count action =
      withFolderOf [] $ \out ->
        let paths = [out </> "buckets" </> (show bucket <> ".dat") | bucket <- [0 .. count - 1 :: Int]]
         in bracket (createBuckets (out </> "buckets") paths) closeBuckets (`action` paths)
    add files bucket bytes =
      unsafeUseAsCStringLen bytes (\(memory, size) -> appendTo files bucket (castPtr memory) size)
    pieces :: Int -> BS.ByteString -> [BS.ByteString]
    pieces size bytes
      | BS.null bytes = []
      | otherwise = BS.take size bytes : pieces size (BS.drop size bytes)

