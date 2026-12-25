-- |
-- Module      : Haskoin.Store.Settled.Build.SpendersFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that step 3 of the first build writes: where each one is,
-- and the bits of the unspent outputs.
--
-- == The files
--
-- Step 3 writes two files of the index, at their final place, and two
-- temporary files, in a folder of its own of the build folder:
--
-- > INDEX/blocks.dat         the table of blocks
-- > INDEX/spenders.dat       the spender of each output, with its input
-- > BUILD/spenders/unspent   one bit for each output: whether it is unspent
-- > BUILD/spenders/fees      the spender of each output, with its fee
--
-- The first two are the settled files of "Haskoin.Store.Settled.Files.Blocks"
-- and "Haskoin.Store.Settled.Files.Spenders".
--
-- == The spenders with their fees
--
-- The history of an address has the fee of each transaction that spends
-- from it. The file @fees@ has a record of 8 bytes for each output, by
-- output number ('spenderFeeSize'): the number of the transaction that
-- spends it, least significant byte first, then its fee, as
-- 'Haskoin.Store.Settled.Build.ScanFiles.shortFees' writes it. Every byte
-- of an output that nothing spends is @ff@. The step of the addresses
-- reads it from start to end, next to the outputs that pay an address.
--
-- == The bits of the unspent outputs
--
-- Step 4 writes, for each address, the outputs that are unspent, and an
-- address record does not say whether its output is spent. The answer
-- is in @spenders.dat@, which is 32 GB and does not fit in the memory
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
-- == What the step leaves
--
-- A t'SpendersMarker' names the tip of the chain that the files
-- describe, which is the tip of step 2, and has the counts of the step.
--
-- This module is pure. "Haskoin.Store.Settled.Build.Spenders" writes the
-- files.
module Haskoin.Store.Settled.Build.SpendersFiles
  ( -- * Where the files are
    blocksFile,
    spendersFile,
    spendersFolder,
    unspentFile,
    spenderFeesFile,
    spenderFeeSize,

    -- * The bits of the unspent outputs
    unspentBytes,
    isUnspent,

    -- * What the step leaves
    SpendersMarker (..),
  )
where

import Data.Bits (testBit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Word (Word64)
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

-- | The spender of each output, with its fee, for the step of the
-- addresses.
spenderFeesFile :: ScanFolders -> FilePath
spenderFeesFile folders = spendersFolder folders </> "fees"

-- | Bytes of a record of 'spenderFeesFile'.
spenderFeeSize :: Int
spenderFeeSize = 8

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
