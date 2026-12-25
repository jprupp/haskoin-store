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
-- 32 bytes, 'addressRecordSize':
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
-- | 28   | 4    | its fee, as the join gives it, or all @ff@                |
-- +------+------+-----------------------------------------------------------+
--
-- Numbers have their most significant byte first, but the fee, which is
-- copied as 'Haskoin.Store.Settled.Build.ScanFiles.shortFees' wrote it.
--
-- The key of the database stands for the address from here on. So a record
-- is small, whatever the script, and the buckets are in the order of the
-- keys: the records of the run that a bucket gives come after those of
-- the buckets before it, and need no sort of their own.
module Haskoin.Store.Bootstrap.Spread
  ( Spread (..),
    spreadFundings,
    fundingSize,
    addressRecordSize,
    expandAddress,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM_, unless, when)
import Data.Bits (complement, shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafePackCStringLen, unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff, sizeOf)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Numbers (placeNumber)
import Haskoin.Store.Database.Records (addressKeySize)
import Haskoin.Store.Settled.Build.Drive (withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, peekLE32, pokeBE32)
import Haskoin.Store.Settled.Build.SpendersFiles (spenderFeeSize)
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Scan.BuildRecord (AddressRecord, compactAddressSize)

-- | Bytes of a funding of the scan (an 'AddressRecord').
fundingSize :: Int
fundingSize = sizeOf (undefined :: AddressRecord)

-- | Bytes of an address record: see the head of the module.
addressRecordSize :: Int
addressRecordSize = 32

-- | Where the spread finds what it needs of the chain and of the join.
data Spread = Spread
  { -- | the part of the join that the fundings need: its first output,
    -- and its bytes, 8 for each output, the spender and its fee
    -- ('Haskoin.Store.Settled.Build.SpendersFiles.spenderFeesFile')
    partFirst :: !Word64,
    part :: !(Ptr Word8),
    partOutputs :: !Word64,
    -- | the number of the first output of each height of the chain
    firstOutputs :: !(VS.Vector Word64),
    -- | the number of the first transaction of each height, then the count
    -- of the chain
    firstTxs :: !(VS.Vector Word64),
    -- | the keyed hash of the folder's seed, of 'addressKeySize' bytes or
    -- more
    keyed :: !(ByteString -> ByteString),
    buckets :: !Int
  }

-- | Makes the address records of this many fundings of the scan, and writes
-- them at the second pointer (room for as many records) in the order of
-- their buckets; gives the count of each bucket. The bucket of a record
-- is the share of the space of the keys that its key is in, so the
-- buckets rise with the keys. Throws a t'FileError'.
spreadFundings :: Spread -> Ptr Word8 -> Int -> Ptr Word8 -> IO (VS.Vector Int)
spreadFundings sp fundings count out = do
  when (sp.buckets <= 0) $ refuse "no bucket to spread the fundings to"
  counts <- VSM.replicate sp.buckets 0
  withMemory (count * addressRecordSize) $ \records -> do
    forM_ [0 .. count - 1] $ \i -> do
      let record = records `plusPtr` (i * addressRecordSize)
      addressRecord sp (fundings `plusPtr` (i * fundingSize)) record
      bucket <- bucketOf record
      VSM.unsafeModify counts (+ 1) bucket
    given <- VS.freeze counts
    next <- VS.thaw (VS.prescanl' (+) 0 given)
    forM_ [0 .. count - 1] $ \i -> do
      let record = records `plusPtr` (i * addressRecordSize)
      bucket <- bucketOf record
      at <- VSM.unsafeRead next bucket
      copyBytes (out `plusPtr` (at * addressRecordSize)) record addressRecordSize
      VSM.unsafeWrite next bucket (at + 1)
    pure given
  where
    -- below the count of the buckets: the first bits of a key are below 2^32
    bucketOf :: Ptr Word8 -> IO Int
    bucketOf record = do
      bits <- peekBE32 record 0
      pure ((fromIntegral bits * sp.buckets) `shiftR` 32)

-- | Writes the address record of a funding at a place.
addressRecord :: Spread -> Ptr Word8 -> Ptr Word8 -> IO ()
addressRecord sp funding to = do
  height <- complement <$> peekBE32 funding placeAt
  position <- complement <$> peekBE32 funding (placeAt + 4)
  let at = fromIntegral height
  when (at >= VS.length sp.firstOutputs) $ refuse "a funding has a height past the chain"
  payer <- either refuse pure (placeNumber sp.firstTxs height position)
  inBlock <- peekBE32 funding (placeAt + 16)
  let output = VS.unsafeIndex sp.firstOutputs at + fromIntegral inBlock
  when (output < sp.partFirst || output - sp.partFirst >= sp.partOutputs) $
    refuse "a funding is outside the part of the join that was given"
  let join = sp.part `plusPtr` (spenderFeeSize * fromIntegral (output - sp.partFirst)) :: Ptr Word8
  spender <- peekLE32 join 0
  when (spender /= noSpender && fromIntegral spender >= VS.last sp.firstTxs) $
    refuse "a spender is past the transactions of the chain"
  -- No copy: the hash reads the bytes where they are, before they go
  compact <- unsafePackCStringLen (castPtr (funding `plusPtr` 4), compactAddressSize)
  address <- maybe (refuse "a funding has a tag that no script has") pure (expandAddress compact)
  unsafeUseAsCStringLen (sp.keyed address) $ \(key, size) -> do
    unless (size >= addressKeySize) $ refuse "the keyed hash of an address is too short"
    copyBytes to (castPtr key) addressKeySize
  pokeBE32 to 12 payer
  -- the amount and the fee, as they are
  pokeByteOff to 16 =<< (peekByteOff funding (placeAt + 8) :: IO Word64)
  pokeBE32 to 24 spender
  pokeByteOff to 28 =<< (peekByteOff join 4 :: IO Word32)
  where
    -- where a funding has the place of its transaction, then its amount
    -- and the position of the output in the block
    placeAt = 4 + compactAddressSize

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
