{-# LANGUAGE CApiFFI #-}

-- |
-- Module      : Haskoin.Store.Bootstrap.Take
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The first step of a bootstrap from the folder of a node: the block and
-- undo files of the node become the block and undo files of the store
-- (@docs\/bootstrap.md@).
--
-- = Why a copy, and why it costs nothing
--
-- The store is a full node and keeps its own blocks
-- ("Haskoin.Store.BlockFiles"), in the format of the nodes. So the files of
-- a node are the files of a store as they are, and a bootstrap takes them
-- whole: on a file system that can share the blocks of two files (btrfs,
-- XFS), a copy of 900 GB takes seconds and no room
-- (@cbits\/haskoin_store_copy.h@). Elsewhere the bytes are copied.
--
-- The node keeps running. Every later step reads the store's copy, which no
-- longer changes: nothing in a bootstrap races the node after this step.
--
-- = What is taken, in which order
--
-- 1. The numbers of the block files of the node are listed once. A file
--    that the node starts later is not taken.
-- 2. The undo files of those numbers are copied, then the block files. The
--    node writes a block before it connects it, and writes the undo record
--    when it connects it: so every undo record of the copy has its block,
--    and the blocks of its chain below it, in the copy.
-- 3. @xor.dat@ is copied. The store adopts the key of the node for this
--    folder, which is what keeps the copies free: a key of its own would
--    mean writing every byte again. A node of Bitcoin without the file
--    (Bitcoin Core before 28) masks nothing, and the store gets a key of
--    zeros, written out, as "Haskoin.Store.BlockFiles" wants a key beside
--    files. Bitcoin Cash has no key.
-- 4. The marker is written last, when every file is on the drive.
--
-- The last files of the copy can end inside a record that the node was
-- writing. The readers stop at the last whole record of a file, and the
-- sizes that the store keeps of its files end there too
-- ("Haskoin.Store.Bootstrap.Index").
--
-- = Starting again
--
-- A take that stopped before its marker starts again from nothing: the
-- files that it left are removed first. With the marker, the step does
-- nothing: the chain of the bootstrap is the chain of the files as they
-- were first taken, whatever the node did since.
module Haskoin.Store.Bootstrap.Take
  ( Taken (..),
    takeMarker,
    readTaken,
    takeNodeFolder,
    copyFile,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM_, unless, when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (isPrefixOf, isSuffixOf)
import Foreign.C.Error (throwErrnoPathIfMinus1)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Haskoin (ChainFamily (..), Network (..))
import Haskoin.Store.Settled.Build.Drive (removeIfThere, syncFolder, writeDurably)
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    fileName,
    fileNumbers,
    pooled,
  )
import System.Directory (createDirectoryIfMissing, doesFileExist, getFileSize, listDirectory)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | What a take left in the folder of the store.
data Taken = Taken
  { -- | the block files, and as many undo files but perhaps the last
    files :: !Int,
    -- | the files, of both kinds, that share their blocks with the node's
    shared :: !Int,
    -- | the bytes of all the files taken
    bytes :: !Integer
  }
  deriving (Eq, Show)

-- | The marker of a complete take, in the folder of the temporary files.
takeMarker :: FilePath -> FilePath
takeMarker build = build </> "taken"

-- | What the marker says, if the take is complete.
readTaken :: FilePath -> IO (Maybe Taken)
readTaken build = do
  there <- doesFileExist (takeMarker build)
  if there then parse . C.lines <$> B.readFile (takeMarker build) else pure Nothing
  where
    parse [line, a, b, c] | line == magic = Taken <$> number a <*> number b <*> (toInteger <$> number c)
    parse _ = Nothing
    number = readMaybe . C.unpack

magic :: B.ByteString
magic = "haskoin-store taken 1"

-- | Takes the files of the folder of a node into a folder of the store,
-- several files at once: see the head of the module. The action is told
-- how many of the files are done, of how many.
takeNodeFolder ::
  -- | files copied at once
  Int ->
  -- | the folder of the node
  BlocksFolder ->
  -- | the folder of the block files of the store
  FilePath ->
  -- | the folder of the temporary files, for the marker
  FilePath ->
  (Int -> Int -> IO ()) ->
  IO Taken
takeNodeFolder atOnce node target build report =
  readTaken build >>= \case
    Just taken -> pure taken
    Nothing -> do
      createDirectoryIfMissing True target
      createDirectoryIfMissing True build
      clear
      numbers <- fileNumbers node BlockFile
      let total = 2 * length numbers
      done <- newIORef (0 :: Int)
      let copyOne kind number = do
            let name = fileName kind number
            there <- doesFileExist (node.path </> name)
            result <-
              if there
                then do
                  isShared <- copyFile True (node.path </> name) (target </> name)
                  size <- getFileSize (target </> name)
                  pure (1 :: Int, if isShared then 1 else 0 :: Int, size)
                else pure (0, 0, 0)
            count <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
            report count total
            pure result
      undo <- pooled atOnce numbers (copyOne UndoFile)
      blocks <- pooled atOnce numbers (copyOne BlockFile)
      key <- doesFileExist (node.path </> "xor.dat")
      when (node.network.chain == Bitcoin) $
        if key
          then () <$ copyFile True (node.path </> "xor.dat") (target </> "xor.dat")
          else writeDurably (target </> "xor.dat") (B.replicate 8 0)
      syncFolder target
      let taken =
            Taken
              { files = sum [n | (n, _, _) <- blocks],
                shared = sum [s | (_, s, _) <- undo <> blocks],
                bytes = sum [b | (_, _, b) <- undo <> blocks]
              }
      writeDurably (takeMarker build) . C.unlines $
        [magic, C.pack (show taken.files), C.pack (show taken.shared), C.pack (show taken.bytes)]
      pure taken
  where
    -- What a take that stopped left: only files that a take writes
    clear = do
      names <- listDirectory target
      let ours name = (any (`isPrefixOf` name) ["blk", "rev"] && ".dat" `isSuffixOf` name) || name == "xor.dat"
      forM_ (filter ours names) (removeIfThere . (target </>))

-- | A copy of a file that shares its blocks with the source where the file
-- system can, synced to the drive when asked. The target must not exist.
-- 'True' for a copy that shares its blocks. Throws an 'IOError' on a
-- failure.
copyFile :: Bool -> FilePath -> FilePath -> IO Bool
copyFile sync source target =
  withCString source $ \from ->
    withCString target $ \to -> do
      result <- throwErrnoPathIfMinus1 "copy" target (c_copy_file from to (if sync then 1 else 0))
      unless (result == 0 || result == 1) (throwIO (userError "copy: an answer that is none of its own"))
      pure (result == 1)

-- | @haskoin_store_copy_file@ of @cbits\/haskoin_store_copy.h@; safe, as
-- it reads and writes a whole file.
foreign import capi safe "haskoin_store_copy.h haskoin_store_copy_file"
  c_copy_file :: CString -> CString -> CInt -> IO CInt
