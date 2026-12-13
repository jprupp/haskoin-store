{-# LANGUAGE OverloadedStrings #-}

-- | The reads and the writes of the steps of the bootstrap: flat files
-- that are read and written at a place.
module Haskoin.Store.Settled.Build.DriveSpec (spec) where

import Control.Exception (bracket, try)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Either (isLeft)
import Data.Word (Word8)
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Build.Drive
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString)
import System.Posix.IO (OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, openFd)
import Test.Hspec

spec :: Spec
spec = do
  describe "createFlat" $ do
    it "creates a file of the size that is asked, which reads as zeros" $
      withFolderOf [] $ \out -> do
        createFlat (out </> "flat") 5
        BS.readFile (out </> "flat") `shouldReturn` BS.replicate 5 0
    it "does not write over a file that is there" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "there"
        failed <- try (createFlat (out </> "flat") 5) :: IO (Either IOError ())
        failed `shouldSatisfy` isLeft
        BS.readFile (out </> "flat") `shouldReturn` "there"

  describe "writeAt" $
    it "writes bytes at their place of a flat file, and leaves the other bytes" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "0123456789"
        bracket (openFd (out </> "flat") WriteOnly defaultFileFlags) closeFd $ \descriptor ->
          unsafeUseAsCStringLen "abc" (\(bytes, size) -> writeAt (out </> "flat") descriptor 4 (castPtr bytes) size)
        BS.readFile (out </> "flat") `shouldReturn` "0123abc789"

  describe "readAt" $ do
    it "reads the bytes at a place of a file" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "0123456789"
        readBytes (out </> "flat") 4 3 `shouldReturn` Right [0x34, 0x35, 0x36]
    it "says where a file of 10 bytes ends when 4 bytes are asked at byte 8" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "0123456789"
        read' <- readBytes (out </> "flat") 8 4
        read'
          `shouldBe` Left
            (out </> "flat" <> ": the file ends at byte 10, before the 4 bytes that were to be read at byte 8")
  where
    -- The bytes of a file at a place, or the message of the failure
    readBytes :: FilePath -> Int -> Int -> IO (Either String [Word8])
    readBytes path at size =
      fmap (either (Left . ioeGetErrorString) Right)
        . try
        . bracket (openFd path ReadOnly defaultFileFlags) closeFd
        $ \descriptor ->
          allocaArray size (\memory -> readAt path descriptor at memory size >> peekArray size memory)
