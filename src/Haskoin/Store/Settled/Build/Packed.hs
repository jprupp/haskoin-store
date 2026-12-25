-- |
-- Module      : Haskoin.Store.Settled.Build.Packed
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The form in which the scan of a first build writes its two large kinds
-- of record, the spends and the fundings
-- ("Haskoin.Store.Settled.Build.ScanFiles"). They are written once and
-- read once, and most of their bytes repeat what the record before them
-- says. Without those bytes a spend takes about 14 bytes on the drive in
-- place of 24, and a funding about 32 in place of 68.
--
-- == The form of a file
--
-- A file is a sequence of blocks. A block is the count of its records and
-- the count of the bytes that follow, 4 bytes each with the least
-- significant byte first, then the records, in their order. A block needs
-- no other block to be read, so blocks of several threads can follow each
-- other in one file, as long as each is written whole.
--
-- A number of a record is written with 7 bits in a byte, the least
-- significant ones first; the high bit of a byte says that another one
-- follows. A /step/ is the difference from the same number of the record
-- before it in the block, or from 0 for the first record: twice the
-- difference, or for a negative one, twice its size less 1. A step to a
-- number that is near takes one byte.
--
-- * A spend ('spendForm') is the step of the height, the 8 bytes of the
--   id, the index of the output, the step of the spender, and the input.
-- * A funding ('fundingForm') is the compact address without the zeros
--   that fill it up, the steps of the height, the position and the output,
--   as they are in the record, and the amount. The number of the bucket of
--   an address (its route) is not kept, as nothing reads it: it is 0 in a
--   record that was unpacked.
module Haskoin.Store.Settled.Build.Packed
  ( -- * The kinds of record
    Form (..),
    spendForm,
    fundingForm,

    -- * Writing
    packBlocks,
    packBufferBytes,

    -- * Reading
    PackedBlock (..),
    blockAt,
    unpackBlock,
    countRecords,
    unpackAll,
  )
where

import Control.Monad (when)
import Data.Bits (complement, shiftL, shiftR, (.&.), (.|.))
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, minusPtr, plusPtr)
import Foreign.Storable (peek, poke, pokeByteOff)
import Haskoin.Store.Settled.Build.Numbers

-- | A kind of record: its bytes in memory, the most bytes that it takes
-- when it is packed, and the two functions between the forms.
data Form = Form
  { recordBytes :: !Int,
    mostPacked :: !Int,
    -- | Packs this count of records from the first pointer to the second
    -- one, and gives the end of what it wrote.
    pack :: !(Ptr Word8 -> Int -> Ptr Word8 -> IO (Ptr Word8)),
    -- | unpacks this count of records from the first pointer to the second
    -- one
    unpack :: !(Ptr Word8 -> Int -> Ptr Word8 -> IO ())
  }

-- | The records of 'Haskoin.Store.Settled.Scan.BuildRecord.SpendRecord'.
spendForm :: Form
spendForm = Form {recordBytes = 24, mostPacked = 28, pack = packSpends, unpack = unpackSpends}

-- | The records of 'Haskoin.Store.Settled.Scan.BuildRecord.AddressRecord'.
fundingForm :: Form
fundingForm = Form {recordBytes = 68, mostPacked = 69, pack = packFundings, unpack = unpackFundings}

-- | The bytes of the memory that 'packBlocks' packs in: no block is
-- larger.
packBufferBytes :: Int
packBufferBytes = 1024 * 1024

-- | The bytes before the records of a block.
headerBytes :: Int
headerBytes = 8

-- | Packs records, and hands over each block, which is in the buffer until
-- the action returns. The buffer has 'packBufferBytes' bytes.
packBlocks :: Form -> Ptr Word8 -> Ptr Word8 -> Int -> (Ptr Word8 -> Int -> IO ()) -> IO ()
packBlocks form buffer = go
  where
    most = (packBufferBytes - headerBytes) `div` form.mostPacked
    go from count write = when (count > 0) $ do
      let now = min most count
      end <- form.pack from now (buffer `plusPtr` headerBytes)
      pokeLE32 buffer 0 (fromIntegral now)
      pokeLE32 buffer 4 (fromIntegral (end `minusPtr` buffer - headerBytes))
      write buffer (end `minusPtr` buffer)
      go (from `plusPtr` (now * form.recordBytes)) (count - now) write

-- | A block in memory: its records, their bytes, and the bytes of the
-- block with its head.
data PackedBlock = PackedBlock
  { records :: !Int,
    body :: !(Ptr Word8),
    bytes :: !Int
  }

-- | The block at the start of this many bytes, if they hold all of it.
blockAt :: Ptr Word8 -> Int -> IO (Maybe PackedBlock)
blockAt from held
  | held < headerBytes = pure Nothing
  | otherwise = do
      records <- fromIntegral <$> peekLE32 from 0
      size <- fromIntegral <$> peekLE32 from 4
      let bytes = headerBytes + size
      pure (if bytes > held then Nothing else Just PackedBlock {records, body = from `plusPtr` headerBytes, bytes})

-- | Writes the records of a block to memory.
unpackBlock :: Form -> PackedBlock -> Ptr Word8 -> IO ()
unpackBlock form block = form.unpack block.body block.records

-- | The records in these bytes of a file, or 'Nothing' if they do not end
-- with a whole block.
countRecords :: Ptr Word8 -> Int -> IO (Maybe Int)
countRecords = go 0
  where
    go !total _ 0 = pure (Just total)
    go total from held =
      blockAt from held >>= \case
        Nothing -> pure Nothing
        Just block -> go (total + block.records) (from `plusPtr` block.bytes) (held - block.bytes)

-- | Writes the records of all the whole blocks in these bytes to memory,
-- which has room for 'countRecords' of them.
unpackAll :: Form -> Ptr Word8 -> Int -> Ptr Word8 -> IO ()
unpackAll form from held to =
  blockAt from held >>= \case
    Nothing -> pure ()
    Just block -> do
      unpackBlock form block to
      let after = to `plusPtr` (block.records * form.recordBytes)
      unpackAll form (from `plusPtr` block.bytes) (held - block.bytes) after

packSpends :: Ptr Word8 -> Int -> Ptr Word8 -> IO (Ptr Word8)
packSpends = go 0 0
  where
    go :: Word32 -> Word32 -> Ptr Word8 -> Int -> Ptr Word8 -> IO (Ptr Word8)
    go !_ !_ !_ 0 to = pure to
    go lastHeight lastSpender from left to = do
      height <- peekBE32 from 0
      output <- peekBE32 from 12
      spender <- peekBE32 from 16
      input <- peekBE32 from 20
      afterHeight <- pokeStep to lastHeight height
      copyBytes afterHeight (from `plusPtr` 4) 8
      next <-
        pokeNumber (afterHeight `plusPtr` 8) (fromIntegral output)
          >>= \p ->
            pokeStep p lastSpender spender
              >>= \q -> pokeNumber q (fromIntegral input)
      go height spender (from `plusPtr` 24) (left - 1) next

unpackSpends :: Ptr Word8 -> Int -> Ptr Word8 -> IO ()
unpackSpends = go 0 0
  where
    go :: Word32 -> Word32 -> Ptr Word8 -> Int -> Ptr Word8 -> IO ()
    go !_ !_ !_ 0 !_ = pure ()
    go lastHeight lastSpender from left to =
      peekStep from lastHeight $ \height afterHeight -> do
        pokeBE32 to 0 height
        copyBytes (to `plusPtr` 4) afterHeight 8
        peekNumber (afterHeight `plusPtr` 8) $ \output afterOutput -> do
          pokeBE32 to 12 (fromIntegral output)
          peekStep afterOutput lastSpender $ \spender afterSpender -> do
            pokeBE32 to 16 spender
            peekNumber afterSpender $ \input next -> do
              pokeBE32 to 20 (fromIntegral input)
              go height spender next (left - 1) (to `plusPtr` 24)

packFundings :: Ptr Word8 -> Int -> Ptr Word8 -> IO (Ptr Word8)
packFundings = go 0 0 0
  where
    go :: Word32 -> Word32 -> Word32 -> Ptr Word8 -> Int -> Ptr Word8 -> IO (Ptr Word8)
    go !_ !_ !_ !_ 0 to = pure to
    go lastHeight lastPosition lastOutput from left to = do
      size <- addressSize (from `plusPtr` 4)
      copyBytes to (from `plusPtr` 4) size
      height <- peekBE32 from 48
      position <- peekBE32 from 52
      amount <- peekBE64 from 56
      output <- peekBE32 from 64
      next <-
        pokeStep (to `plusPtr` size) lastHeight height
          >>= \p ->
            pokeStep p lastPosition position
              >>= \q ->
                pokeStep q lastOutput output
                  >>= \r -> pokeNumber r amount
      go height position output (from `plusPtr` 68) (left - 1) next

unpackFundings :: Ptr Word8 -> Int -> Ptr Word8 -> IO ()
unpackFundings = go 0 0 0
  where
    go :: Word32 -> Word32 -> Word32 -> Ptr Word8 -> Int -> Ptr Word8 -> IO ()
    go !_ !_ !_ !_ 0 !_ = pure ()
    go lastHeight lastPosition lastOutput from left to = do
      size <- addressSize from
      -- the route and the address, all zeros before the bytes of the address
      -- come: six stores, since a call of memset takes longer
      zero 0 >> zero 8 >> zero 16 >> zero 24 >> zero 32 >> zero 40
      copyBytes (to `plusPtr` 4) from size
      peekStep (from `plusPtr` size) lastHeight $ \height afterHeight ->
        peekStep afterHeight lastPosition $ \position afterPosition ->
          peekStep afterPosition lastOutput $ \output afterOutput ->
            peekNumber afterOutput $ \amount next -> do
              pokeBE32 to 48 height
              pokeBE32 to 52 position
              pokeBE64 to 56 amount
              pokeBE32 to 64 output
              go height position output next (left - 1) (to `plusPtr` 68)
      where
        zero at = pokeByteOff to at (0 :: Word64)

-- | The bytes of a compact address before the zeros that fill it up, from
-- its tag and, for a witness program of a later version, its length
-- ('Haskoin.Store.Settled.Scan.BuildRecord.CompactAddress').
addressSize :: Ptr Word8 -> IO Int
addressSize address = do
  tag <- peek address
  case tag of
    0 -> pure 21
    1 -> pure 21
    2 -> pure 21
    3 -> pure 33
    4 -> (\size -> 3 + fromIntegral size) <$> peek (address `plusPtr` 2 :: Ptr Word8)
    5 -> pure 33
    _ -> pure 44
{-# INLINE addressSize #-}

pokeNumber :: Ptr Word8 -> Word64 -> IO (Ptr Word8)
pokeNumber = go
  where
    go !to !n
      | n < 0x80 = poke to (fromIntegral n) >> pure (to `plusPtr` 1)
      | otherwise = poke to (fromIntegral n .|. 0x80) >> go (to `plusPtr` 1) (n `shiftR` 7)

-- | Hands over the number at a pointer, and the pointer after it.
peekNumber :: Ptr Word8 -> (Word64 -> Ptr Word8 -> IO a) -> IO a
peekNumber start next = go start 0 0
  where
    go !from !place !n = do
      byte <- peek from
      let n' = n .|. (fromIntegral (byte .&. 0x7f) `shiftL` place)
      if byte < 0x80 then next n' (from `plusPtr` 1) else go (from `plusPtr` 1) (place + 7) n'
{-# INLINE peekNumber #-}

pokeStep :: Ptr Word8 -> Word32 -> Word32 -> IO (Ptr Word8)
pokeStep to before now = pokeNumber to (if d >= 0 then 2 * fromIntegral d else 2 * fromIntegral (negate d) - 1)
  where
    d = fromIntegral now - fromIntegral before :: Int
{-# INLINE pokeStep #-}

peekStep :: Ptr Word8 -> Word32 -> (Word32 -> Ptr Word8 -> IO a) -> IO a
peekStep from before next =
  peekNumber from $ \step ->
    let half = fromIntegral (step `shiftR` 1)
     in next (if step .&. 1 == 0 then before + half else before + complement half)
{-# INLINE peekStep #-}
