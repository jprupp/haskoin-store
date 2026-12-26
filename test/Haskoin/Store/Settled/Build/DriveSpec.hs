-- | The reads and the writes of the steps of the bootstrap: flat files
-- that are read and written at a place.
module Haskoin.Store.Settled.Build.DriveSpec (spec) where

import Control.Exception (bracket, try)
import Control.Monad (forM, forM_)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Either (isLeft)
import Data.Word (Word8)
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Build.Drive
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), hFlush, withBinaryFile)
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

  describe "writeNext" $ do
    it "writes parts one after the other, also more than the drive is told of at once, and says where each starts" $
      withFolderOf [] $ \out -> do
        let parts = [BS.replicate size byte | (size, byte) <- [(700000, 1), (700001, 2), (3, 3), (3000000, 4), (1, 5)]]
        places <- withAppender (out </> "new") $ \file ->
          forM parts $ \part -> unsafeUseAsCStringLen part (uncurry (writeNext file . castPtr))
        places `shouldBe` [0, 700000, 1400001, 1400004, 4400004]
        written <- BS.readFile (out </> "new")
        (written == BS.concat parts) `shouldBe` True
    it "does not write over a file that is there" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "new") "there"
        failed <- try (withAppender (out </> "new") (const (pure ()))) :: IO (Either IOError ())
        failed `shouldSatisfy` isLeft
        BS.readFile (out </> "new") `shouldReturn` "there"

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

  describe "readStart" $ do
    it "reads the first bytes of a file, as many as are asked, and no more than the file has" $
      withFolderOf [] $ \out -> do
        -- More than two pages of 4,096 bytes, and no whole number of them
        let file = BS.pack (take 10000 (cycle [0 .. 250]))
        BS.writeFile (out </> "file") file
        forM_ [1, 4095, 4096, 4097, 9999, 10000, 10001, 20000] $ \wanted ->
          startOf (out </> "file") wanted `shouldReturn` BS.take wanted file
    it "reads the bytes asked of a file that another program is adding to" $
      withFolderOf [] $ \out ->
        withBinaryFile (out </> "file") WriteMode $ \handle -> do
          BS.hPut handle (BS.replicate 5000 7) >> hFlush handle
          startOf (out </> "file") 5000 `shouldReturn` BS.replicate 5000 7
          BS.hPut handle (BS.replicate 5000 8) >> hFlush handle
          startOf (out </> "file") 6000 `shouldReturn` (BS.replicate 5000 7 <> BS.replicate 1000 8)
    it "does not open a file that nothing is wanted from" $
      withFolderOf [] $ \out ->
        startOf (out </> "none") 0 `shouldReturn` ""

  describe "readWhole" $
    it "reads a file of the size given, and refuses one that is shorter" $
      withFolderOf [] $ \out -> do
        let file = BS.pack (take 5000 (cycle [0 .. 250]))
            whole size = withReadMemory size $ \memory ->
              readWhole (out </> "file") memory size >> BS.packCStringLen (castPtr memory, size)
        BS.writeFile (out </> "file") file
        whole 5000 `shouldReturn` file
        whole 5001 `shouldThrow` anyIOException
  where
    startOf path wanted = withReadMemory wanted $ \memory -> do
      got <- readStart memory path wanted
      BS.packCStringLen (castPtr memory, got)
    -- The bytes of a file at a place, or the message of the failure
    readBytes :: FilePath -> Int -> Int -> IO (Either String [Word8])
    readBytes path at size =
      fmap (either (Left . ioeGetErrorString) Right)
        . try
        . bracket (openFd path ReadOnly defaultFileFlags) closeFd
        $ \descriptor ->
          allocaArray size (\memory -> readAt path descriptor at memory size >> peekArray size memory)
