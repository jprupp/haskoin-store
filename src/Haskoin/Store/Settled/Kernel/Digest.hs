-- |
-- Module      : Haskoin.Store.Settled.Kernel.Digest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The digests of the outputs: the check of what the undo records of a
-- node say of each output that a block spends, its amount, its script and
-- whether a coinbase made it. @cbits\/haskoin_store_scan.h@, "The digests
-- of the outputs", says what a digest is and why the sums prove what they
-- prove; this is its binding, and the file that carries the sums from the
-- scan to the step that reads the outputs that nothing spends.
--
-- = How it is used
--
-- 1. The scan is given t'Digests' ('withDigests'), and its kernel adds to
--    them the outputs that each block makes and the outputs that each undo
--    record describes, by range of height.
-- 2. The sums are written to a file ('readSums', 'encodeSums').
-- 3. The step that reads the unspent outputs adds the digest of each
--    ('outputDigest') to a third sum for the same ranges.
-- 4. 'differing' gives the ranges where the outputs made are not those
--    described plus those unspent. With none, every undo record said the
--    truth about every output, unless two digests of 128 bits collide
--    under a key that nobody knew.
--
-- A range that differs is then searched for the spend, which is slow and
-- is done once ("Haskoin.Store.Bootstrap.Spent").
module Haskoin.Store.Settled.Kernel.Digest
  ( -- * In the scan
    Digests,
    withDigests,
    digestsPtr,
    readSums,

    -- * The sums
    Sums (..),
    encodeSums,
    decodeSums,
    rangeOf,
    rangeHeights,
    maxRanges,
    shiftFor,

    -- * One output
    outputDigest,

    -- * The comparison
    differing,
  )
where

import Control.Exception (bracket)
import Control.Monad (replicateM, unless)
import Data.Bits (shiftL, shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Maybe (fromMaybe)
import Data.Serialize
  ( getByteString,
    getWord32le,
    getWord64le,
    isEmpty,
    putByteString,
    putWord32le,
    putWord64le,
    runGet,
    runPut,
  )
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (allocaBytes, callocBytes, free)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekElemOff, pokeByteOff)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- | The sums that a scan adds to, in memory of the C heap, which several
-- threads of the kernel write at once.
data Digests = Digests
  { -- | @struct haskoin_store_scan_digests@, then its two arrays
    ptr :: !(Ptr ()),
    key :: !ByteString,
    shift :: !Int,
    ranges :: !Int
  }

-- | The most ranges of heights: @HASKOIN_STORE_SCAN_DIGEST_RANGES@.
maxRanges :: Int
maxRanges = 1024

-- | How far a height is shifted to give its range, for a chain of this
-- many blocks: the least shift that leaves 'maxRanges' ranges at most.
shiftFor :: Int -> Int
shiftFor blocks = length (takeWhile (> maxRanges) (iterate (`shiftR` 1) (max 1 blocks)))

-- | The struct is 40 bytes: the key, the shift, the count, two pointers.
structSize :: Int
structSize = 40

-- | Runs an action with empty sums for a chain of this many blocks, under
-- a key of 16 bytes, which a caller makes at random. A key of another
-- size is padded or cut.
withDigests :: ByteString -> Int -> (Digests -> IO a) -> IO a
withDigests given blocks action =
  bracket (callocBytes (structSize + 2 * arrayBytes)) free $ \ptr -> do
    unsafeUseAsCStringLen key (\(bytes, size) -> copyBytes (castPtr ptr) bytes size)
    pokeByteOff ptr 16 (fromIntegral shift :: Word32)
    pokeByteOff ptr 20 (fromIntegral ranges :: Word32)
    pokeByteOff ptr 24 (ptr `plusPtr` structSize :: Ptr Word64)
    pokeByteOff ptr 32 (ptr `plusPtr` (structSize + arrayBytes) :: Ptr Word64)
    action Digests {ptr, key, shift, ranges}
  where
    key = B.take 16 (given <> B.replicate 16 0)
    shift = shiftFor blocks
    ranges = max 1 (((max 1 blocks - 1) `shiftR` shift) + 1)
    arrayBytes = 16 * ranges

-- | What the kernel is given.
digestsPtr :: Digests -> Ptr ()
digestsPtr = (.ptr)

-- | The sums of a scan, read when its threads are done.
readSums :: Digests -> IO Sums
readSums d = do
  let made = d.ptr `plusPtr` structSize :: Ptr Word64
      taken = d.ptr `plusPtr` (structSize + 16 * d.ranges) :: Ptr Word64
      array from = VU.fromList <$> mapM (peekElemOff from) [0 .. 2 * d.ranges - 1]
  Sums d.key d.shift <$> array made <*> array taken

-- | The sums of the digests of a chain, two words for each range of
-- heights.
data Sums = Sums
  { key :: !ByteString,
    shift :: !Int,
    -- | the outputs that the blocks of each range make
    made :: !(VU.Vector Word64),
    -- | the outputs made in each range that undo records describe
    taken :: !(VU.Vector Word64)
  }
  deriving (Eq, Show)

magic :: ByteString
magic = "haskoin-store digests 1\n"

-- | The file of the sums: a first line, the key, the shift, the count of
-- the ranges, and the words of both sums, least significant byte first.
encodeSums :: Sums -> ByteString
encodeSums s = runPut $ do
  putByteString magic
  putByteString s.key
  putWord32le (fromIntegral s.shift)
  putWord32le (fromIntegral (VU.length s.made `div` 2))
  VU.mapM_ putWord64le s.made
  VU.mapM_ putWord64le s.taken

-- | The sums of a file, or why the bytes are none.
decodeSums :: ByteString -> Either String Sums
decodeSums = runGet $ do
  line <- getByteString (B.length magic)
  unless (line == magic) (fail "not a file of digests of this version")
  key <- getByteString 16
  shift <- fromIntegral <$> getWord32le
  ranges <- fromIntegral <$> getWord32le
  unless (ranges >= 1 && ranges <= maxRanges && shift < 32) $
    fail "the ranges of the digests are out of bounds"
  made <- VU.fromList <$> replicateM (2 * ranges) getWord64le
  taken <- VU.fromList <$> replicateM (2 * ranges) getWord64le
  end <- isEmpty
  unless end (fail "bytes follow the digests")
  pure Sums {key, shift, made, taken}

-- | The range of a height.
rangeOf :: Sums -> Word32 -> Int
rangeOf s height = fromIntegral height `shiftR` s.shift

-- | The first height of a range, and the first of the next.
rangeHeights :: Sums -> Int -> (Word32, Word32)
rangeHeights s range = (fromIntegral (range `shiftL` s.shift), fromIntegral ((range + 1) `shiftL` s.shift))

-- | The digest of an output, as two words: of the 36 bytes of its
-- outpoint, its amount, whether a coinbase made it, and its script as it
-- is in its transaction. An outpoint that is not 36 bytes gives zeros.
outputDigest :: ByteString -> ByteString -> Word64 -> Bool -> ByteString -> (Word64, Word64)
outputDigest key outpoint amount coinbase script
  | B.length key /= 16 || B.length outpoint /= 36 = (0, 0)
  | otherwise = unsafeDupablePerformIO $
      unsafeUseAsCStringLen key $ \(keyPtr, _) ->
        unsafeUseAsCStringLen outpoint $ \(outpointPtr, _) ->
          unsafeUseAsCStringLen script $ \(scriptPtr, size) ->
            allocaBytes 16 $ \out -> do
              c_output_digest
                (castPtr keyPtr)
                (castPtr outpointPtr)
                amount
                flag
                (castPtr scriptPtr)
                (fromIntegral size)
                out
              (,) <$> peekElemOff out 0 <*> peekElemOff out 1
  where
    flag = if coinbase then 1 else 0

-- | The ranges where the outputs made are not the outputs that the undo
-- records describe plus these, the unspent ones (two words for each
-- range, as the sums). Each word is added without a carry, as the kernel
-- adds it.
differing :: Sums -> VU.Vector Word64 -> [Int]
differing s unspent =
  [ range
  | range <- [0 .. VU.length s.made `div` 2 - 1],
    any (\i -> word s.made i /= word s.taken i + word unspent i) [2 * range, 2 * range + 1]
  ]
  where
    word v i = fromMaybe 0 (v VU.!? i)

-- | @haskoin_store_scan_output_digest@ of @cbits\/haskoin_store_scan.h@;
-- unsafe, as it hashes a few hundred bytes and calls nothing back.
foreign import ccall unsafe "haskoin_store_scan_output_digest"
  c_output_digest :: Ptr Word8 -> Ptr Word8 -> Word64 -> CInt -> Ptr Word8 -> CSize -> Ptr Word64 -> IO ()
