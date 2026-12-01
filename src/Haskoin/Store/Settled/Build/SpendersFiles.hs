{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Store.Settled.Build.SpendersFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that step 3 of the first build writes: where each one is,
-- the bits of the unspent outputs, and the marker that says that the
-- step is complete.
--
-- == The files
--
-- Step 3 writes two files of the index, at their final place, and two
-- temporary files, in a folder of its own of the build folder:
--
-- > INDEX/blocks.dat         the table of blocks
-- > INDEX/spenders.dat       the spender of each output
-- > BUILD/spenders/unspent   one bit for each output: whether it is unspent
-- > BUILD/spenders/complete  the marker
--
-- The first two are the settled files of "Haskoin.Store.Settled.Files.Blocks"
-- and "Haskoin.Store.Settled.Files.Spenders".
--
-- == The bits of the unspent outputs
--
-- Step 4 writes, for each address, the outputs that are unspent, and a
-- funding record does not say whether its output is spent. The answer
-- is in @spenders.dat@, which is 16 GB and does not fit in the memory
-- of a small machine. One bit for each output does: 0.5 GB for the 4
-- billion outputs of mainnet.
--
-- The file @unspent@ is these bits and nothing else: the bit of output
-- number N is bit N modulo 8 of byte N divided by 8, where bit 0 is the
-- least significant. A bit that is set says that nothing spends the
-- output. The file has one byte for each 8 outputs, the last byte for
-- those that are left, and the bits after the last output are not set.
-- 'unspentBytes' is its size and 'isUnspent' reads a bit.
--
-- == The marker
--
-- The t'SpendersMarker' is written last, when the other three files are
-- complete and on the drive. It names the tip of the chain that the
-- files describe, which is the tip of the marker of step 2 that the
-- step read, and has the counts of the step.
--
-- This module is pure, but for the read of the marker.
-- "Haskoin.Store.Settled.Build.Spenders" writes the files.
module Haskoin.Store.Settled.Build.SpendersFiles
  ( -- * Where the files are
    blocksFile,
    spendersFile,
    spendersFolder,
    unspentFile,
    spendersMarkerFile,

    -- * The bits of the unspent outputs
    unspentBytes,
    isUnspent,

    -- * The marker
    SpendersMarker (..),
    encodeSpendersMarker,
    decodeSpendersMarker,
    readSpendersMarker,
  )
where

import Control.Monad (replicateM)
import Data.Bits (testBit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (get, getWord32le, getWord64le, put, putWord32le, putWord64le)
import Data.Word (Word64)
import Haskoin.Store.Settled.Build.Drive (readDecoded)
import Haskoin.Store.Settled.Build.Marker (markerBytes, markerFields)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..))
import System.FilePath ((</>))

-- | The table of blocks of the index.
blocksFile :: ScanFolders -> FilePath
blocksFile folders = folders.index </> "blocks.dat"

-- | The file of spenders of the index.
spendersFile :: ScanFolders -> FilePath
spendersFile folders = folders.index </> "spenders.dat"

-- | The folder of the temporary files of step 3: @spenders@ in the
-- build folder. Nothing else writes there.
spendersFolder :: ScanFolders -> FilePath
spendersFolder folders = folders.build </> "spenders"

-- | The bits of the unspent outputs, for step 4.
unspentFile :: ScanFolders -> FilePath
unspentFile folders = spendersFolder folders </> "unspent"

-- | The marker of a complete step 3.
spendersMarkerFile :: ScanFolders -> FilePath
spendersMarkerFile folders = spendersFolder folders </> "complete"

-- | Bytes of the bits of this count of outputs: one for each 8 outputs,
-- and one for those that are left.
unspentBytes :: Int -> Int
unspentBytes outputs = (outputs + 7) `div` 8

-- | Whether the bits say that an output number is unspent. An output
-- number past the bytes is not.
isUnspent :: ByteString -> Word64 -> Bool
isUnspent bits output = case bits BS.!? fromIntegral (output `div` 8) of
  Just byte -> testBit byte (fromIntegral (output `mod` 8))
  Nothing -> False

-- | What a complete step 3 leaves for the steps after it.
data SpendersMarker = SpendersMarker
  { -- | the height of the last block of the chain of the files
    tipHeight :: !BlockHeight,
    -- | The hash of that block: the tip of the marker of step 2 that
    -- the step worked from.
    tipHash :: !BlockHash,
    -- | the outputs of the chain: the records of @spenders.dat@, and
    -- the bits of @unspent@
    outputs :: !Int,
    -- | The outputs that have a spender: one for each spend record of
    -- step 2.
    spent :: !Int,
    -- | the outputs that nothing spends: the bits that are set
    unspent :: !Int
  }
  deriving (Eq, Show)

-- | The first bytes of a marker: what the file is, and the version of
-- its layout.
magic :: ByteString
magic = "haskoin-store spenders 1\n"

-- | The bytes of a marker: the name and the version of the file, as a
-- line of text, then the height in 4 bytes, the 32 bytes of the hash,
-- and the three counts in 8 bytes each, every number with its least
-- significant byte first.
encodeSpendersMarker :: SpendersMarker -> ByteString
encodeSpendersMarker marker = markerBytes magic $ do
  putWord32le marker.tipHeight
  put marker.tipHash
  mapM_ (putWord64le . fromIntegral) [marker.outputs, marker.spent, marker.unspent]

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, or bytes after the end.
decodeSpendersMarker :: ByteString -> Either String SpendersMarker
decodeSpendersMarker = markerFields magic "step 3" $ do
  tipHeight <- getWord32le
  tipHash <- get
  [outputs, spent, unspent] <- replicateM 3 (fromIntegral <$> getWord64le)
  pure SpendersMarker {tipHeight, tipHash, outputs, spent, unspent}

-- | The marker of the build folder, if step 3 is complete there:
-- 'Nothing' when there is no marker, or when its file does not decode,
-- which a marker of another version of the indexer does not.
readSpendersMarker :: ScanFolders -> IO (Maybe SpendersMarker)
readSpendersMarker folders = readDecoded decodeSpendersMarker (spendersMarkerFile folders)
