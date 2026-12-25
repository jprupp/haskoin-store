-- |
-- Module      : Haskoin.Store.Bootstrap.Spread
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The fundings of the scan of a bootstrap, each made a record that has all
-- that the history of its address needs, and put in the bucket of its
-- address (@docs\/bootstrap.md@).
--
-- = A record
--
-- 28 bytes, 'addressRecordSize':
--
-- +------+------+-----------------------------------------------------------+
-- | Byte | Size | Field                                                     |
-- +======+======+===========================================================+
-- | 0    | 12   | the address key ("Haskoin.Store.Database.Records")        |
-- +------+------+-----------------------------------------------------------+
-- | 12   | 4    | the tx number of the transaction that pays                |
-- +------+------+-----------------------------------------------------------+
-- | 16   | 8    | the amount                                                |
-- +------+------+-----------------------------------------------------------+
-- | 24   | 4    | the tx number of the transaction that spends, or all @ff@ |
-- +------+------+-----------------------------------------------------------+
--
-- Numbers have their most significant byte first.
--
-- The key of the database stands for the address from here on. So a record
-- is small, whatever the script, and the buckets are in the order of the
-- keys: the records of the run that a bucket gives come after those of
-- the buckets before it, and need no sort of their own.
--
-- The records are made in the order of the fundings ('addressRecords'), in
-- which "Haskoin.Store.Bootstrap.Coins" takes the coins from them, and then
-- put in the order of the buckets ('bucketRecords').
module Haskoin.Store.Bootstrap.Spread
  ( Spread (..),
    addressRecords,
    bucketRecords,
    fundingPlace,
    outputSpender,
    fundingSize,
    addressRecordSize,
    expandAddress,
  )
where

import Control.Exception (throwIO)
import Control.Monad (when)
import Data.Bits (complement, shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff, sizeOf)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Numbers (placeNumber)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, pokeBE32)
import Haskoin.Store.Settled.Files.Spenders (noSpender, spenderSize)
import Haskoin.Store.Settled.Scan.BuildRecord (AddressRecord, compactAddressSize)
import Sediment.Seeded (Seed, pokeKeyed128)

-- | Bytes of a funding of the scan in memory (an 'AddressRecord').
fundingSize :: Int
fundingSize = sizeOf (undefined :: AddressRecord)

-- | Bytes of an address record: see the head of the module.
addressRecordSize :: Int
addressRecordSize = 28

-- | Where the spread finds what it needs of the chain and of the join.
data Spread = Spread
  { -- | the part of the join that the fundings need: its first output,
    -- and its bytes, 'spenderSize' for each output
    -- ("Haskoin.Store.Settled.Files.Spenders")
    partFirst :: !Word64,
    part :: !(Ptr Word8),
    partOutputs :: !Word64,
    -- | the number of the first output of each height of the chain
    firstOutputs :: !(VS.Vector Word64),
    -- | the number of the first transaction of each height, then the count
    -- of the chain
    firstTxs :: !(VS.Vector Word64),
    -- | the seed of the folder: an address key is the first bytes of the
    -- hash of the address under it ('Sediment.Seeded.keyed128')
    seed :: !Seed
  }

-- | Makes the address records of this many fundings of the scan, in their
-- order, and writes them at the second pointer (room for as many records).
-- Throws a t'FileError'.
addressRecords :: Spread -> Ptr Word8 -> Int -> Ptr Word8 -> IO ()
addressRecords sp fundings count = go fundings
  where
    end = fundings `plusPtr` (count * fundingSize)
    go !funding !to = when (funding < end) $ do
      addressRecord sp funding to
      go (funding `plusPtr` fundingSize) (to `plusPtr` addressRecordSize)

-- | Copies this many address records to the second pointer in the order of
-- their buckets, of which there are so many, and gives the count of each
-- bucket. The bucket of a record is the share of the space of the keys that
-- its key is in, so the buckets rise with the keys. Throws a t'FileError'.
bucketRecords :: Int -> Ptr Word8 -> Int -> Ptr Word8 -> IO (VS.Vector Int)
bucketRecords buckets records count out = do
  when (buckets <= 0) $ refuse "no bucket to spread the fundings to"
  counts <- VSM.replicate buckets 0
  let counting !record = when (record < end) $ do
        bucket <- bucketOf record
        VSM.unsafeRead counts bucket >>= VSM.unsafeWrite counts bucket . (+ 1)
        counting (record `plusPtr` addressRecordSize)
  counting records
  given <- VS.freeze counts
  next <- VS.thaw (VS.prescanl' (+) 0 given)
  let moving !record = when (record < end) $ do
        bucket <- bucketOf record
        at <- VSM.unsafeRead next bucket
        copyRecord (out `plusPtr` (at * addressRecordSize)) record
        VSM.unsafeWrite next bucket (at + 1)
        moving (record `plusPtr` addressRecordSize)
  moving records
  pure given
  where
    end = records `plusPtr` (count * addressRecordSize)
    -- below the count of the buckets: the first bits of a key are below 2^32
    bucketOf :: Ptr Word8 -> IO Int
    bucketOf record = do
      bits <- peekBE32 record 0
      pure ((fromIntegral bits * buckets) `shiftR` 32)
    -- in four loads and stores: a call of memcpy takes longer
    copyRecord :: Ptr Word8 -> Ptr Word8 -> IO ()
    copyRecord to from = do
      word 0
      word 8
      word 16
      (peekByteOff from 24 :: IO Word32) >>= pokeByteOff to 24
      where
        word at = (peekByteOff from at :: IO Word64) >>= pokeByteOff to at

-- | The height of the block of a funding, the position of its transaction in
-- the block, and the position of its output among those of the block.
fundingPlace :: Ptr Word8 -> IO (Word32, Word32, Word32)
fundingPlace funding =
  (,,)
    <$> (complement <$> peekBE32 funding placeAt)
    <*> (complement <$> peekBE32 funding (placeAt + 4))
    <*> peekBE32 funding (placeAt + 16)
{-# INLINE fundingPlace #-}

-- | Where a funding has the place of its transaction, then its amount and
-- the position of the output in the block.
placeAt :: Int
placeAt = 4 + compactAddressSize

-- | The tx number of the transaction that spends an output, or 'noSpender',
-- from the height of its block and its position among the outputs of the
-- block. Throws a t'FileError'.
outputSpender :: Spread -> Word32 -> Word32 -> IO Word32
outputSpender sp height inBlock = do
  let at = fromIntegral height
  when (at >= VS.length sp.firstOutputs) $ refuse "an output has a height past the chain"
  let output = VS.unsafeIndex sp.firstOutputs at + fromIntegral inBlock
  when (output < sp.partFirst || output - sp.partFirst >= sp.partOutputs) $
    refuse "an output is outside the part of the join that was given"
  spender <- peekBE32 (sp.part `plusPtr` (spenderSize * fromIntegral (output - sp.partFirst))) 0
  when (spender /= noSpender && fromIntegral spender >= VS.last sp.firstTxs) $
    refuse "a spender is past the transactions of the chain"
  pure spender
{-# INLINE outputSpender #-}

-- | Writes the address record of a funding at a place.
addressRecord :: Spread -> Ptr Word8 -> Ptr Word8 -> IO ()
addressRecord sp funding to = do
  (height, position, inBlock) <- fundingPlace funding
  spender <- outputSpender sp height inBlock
  payer <- either refuse pure (placeNumber sp.firstTxs height position)
  -- No copy: the hash reads the bytes where they are, before they go
  compact <- unsafePackCStringLen (castPtr (funding `plusPtr` 4), compactAddressSize)
  address <- maybe (refuse "a funding has a tag that no script has") pure (expandAddress compact)
  -- 16 bytes, of which the key is the first 12: the rest of
  -- the record goes over the others
  pokeKeyed128 sp.seed address to
  pokeBE32 to 12 payer
  -- the amount, as it is
  pokeByteOff to 16 =<< (peekByteOff funding (placeAt + 8) :: IO Word64)
  pokeBE32 to 24 spender
{-# INLINE addressRecord #-}

refuse :: String -> IO a
refuse = throwIO . FileError "the spread of the fundings"

-- | The bytes of an address ('Haskoin.Store.Database.Records.addressBytes')
-- from its compact form ("Haskoin.Store.Settled.Scan.BuildRecord"):
-- 'Nothing' for a tag that no script has. No bytes are copied, but for a
-- witness program of a version from 1 on that has no tag of its own.
expandAddress :: ByteString -> Maybe ByteString
expandAddress compact = case B.uncons compact of
  Just (t, rest)
    | t <= 2 -> Just (B.take 21 compact)
    | t == 3 || t == 5 -> Just (B.take 33 compact)
    | t == 4 -> case B.unpack (B.take 2 rest) of
        [version, len]
          | len >= 2 && len <= 40 ->
              Just
                ( B.concat
                    [B.pack [t, version], B.replicate 7 0, B.singleton len, B.take (fromIntegral len) (B.drop 2 rest)]
                )
        _ -> Nothing
  _ -> Nothing
{-# INLINE expandAddress #-}
