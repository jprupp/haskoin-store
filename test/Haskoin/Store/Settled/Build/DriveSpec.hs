{-# LANGUAGE OverloadedStrings #-}

-- | The reads and the writes of the steps of the first build: files
-- that are whole or not there, and flat files that are read and written
-- at a place.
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
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString)
import System.Posix.IO (OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, openFd)
import Test.Hspec

spec :: Spec
spec = do
  describe "writeDurablyWith" $ do
    it "leaves the file with the bytes that the action wrote, and no other file" $
      withFolderOf [] $ \out -> do
        writeDurablyWith (out </> "table") (\file -> BS.hPut file "one" >> BS.hPut file "two")
        BS.readFile (out </> "table") `shouldReturn` "onetwo"
        listDirectory out `shouldReturn` ["table"]
    it "leaves the file that was there, and no other file, when the action fails" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "table") "before"
        failed <- try (writeDurablyWith (out </> "table") (\file -> BS.hPut file "half" >> ioError (userError "stop"))) :: IO (Either IOError ())
        failed `shouldBe` Left (userError "stop")
        BS.readFile (out </> "table") `shouldReturn` "before"
        listDirectory out `shouldReturn` ["table"]

    it "gives what the action gives" $
      withFolderOf [] $ \out ->
        writeDurablyWith (out </> "table") (\file -> BS.hPut file "one" >> pure (3 :: Int)) `shouldReturn` 3

  describe "readDecoded" $ do
    it "gives what the decoder gives for the bytes of the file" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "marker") "abc"
        readDecoded (Right . BS.length) (out </> "marker") `shouldReturn` Just 3
    it "gives nothing for a file that the decoder refuses" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "marker") "abc"
        readDecoded (const (Left "not a marker") :: BS.ByteString -> Either String Int) (out </> "marker") `shouldReturn` Nothing
    it "gives nothing for a file that is not there" $
      withFolderOf [] $ \out ->
        readDecoded (Right . BS.length) (out </> "marker") `shouldReturn` Nothing

  describe "removeIfThere" $ do
    it "removes a file" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "marker") "x"
        removeIfThere (out </> "marker")
        doesFileExist (out </> "marker") `shouldReturn` False
    it "does nothing for a file that is not there" $
      withFolderOf [] $ \out ->
        removeIfThere (out </> "marker") `shouldReturn` ()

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
        read' `shouldBe` Left (out </> "flat" <> ": the file ends at byte 10, before the 4 bytes that were to be read at byte 8")
  where
    -- The bytes of a file at a place, or the message of the failure
    readBytes :: FilePath -> Int -> Int -> IO (Either String [Word8])
    readBytes path at size =
      fmap (either (Left . ioeGetErrorString) Right) . try . bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \descriptor ->
        allocaArray size (\memory -> readAt path descriptor at memory size >> peekArray size memory)
