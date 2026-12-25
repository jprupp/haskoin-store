-- |
-- Module      : Haskoin.Store.Database.Outputs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Some outputs of a transaction, taken from its bytes. The rest of the
-- transaction is stepped over: a block spends mostly one output of each
-- transaction, and a transaction can have thousands.
module Haskoin.Store.Database.Outputs
  ( outputsAt,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Word (Word32, Word64)
import Haskoin (Satoshi (..), TxOut (..))

-- | The outputs at some indices, which ascend, of the transaction that
-- these bytes are, in the format of the network. The flag says whether the
-- network has SegWit. 'Nothing' if the transaction has not all of them.
outputsAt :: Bool -> ByteString -> [Word32] -> Maybe [TxOut]
outputsAt segWit bytes wanted = do
  (inputs, at) <- countAt bytes start
  (outputs, first) <- skipInputs inputs at >>= countAt bytes
  go outputs 0 first wanted
  where
    -- after the version, and the marker and flag of a transaction with
    -- witnesses: no transaction of a block has zero inputs
    start
      | segWit && B.indexMaybe bytes 4 == Just 0 = 6
      | otherwise = 4
    skipInputs :: Word64 -> Int -> Maybe Int
    skipInputs 0 at = Just at
    skipInputs n at = do
      (size, script) <- countAt bytes (at + 36)
      skipInputs (n - 1) (script + fromIntegral size + 4)
    go :: Word64 -> Word64 -> Int -> [Word32] -> Maybe [TxOut]
    go _ _ _ [] = Just []
    go outputs index at (want : more)
      | index >= outputs = Nothing
      | otherwise = do
          (size, script) <- countAt bytes (at + 8)
          let next = script + fromIntegral size
          if index < fromIntegral want
            then go outputs (index + 1) next (want : more)
            else do
              value <- littleEndian bytes at 8
              found <- B.take (fromIntegral size) (B.drop script bytes) `ifWhole` fromIntegral size
              (TxOut (Satoshi value) found :) <$> go outputs (index + 1) next more
    ifWhole part size = if B.length part == size then Just part else Nothing

-- | A count (@VarInt@ of the protocol) at an offset, and where it ends.
countAt :: ByteString -> Int -> Maybe (Word64, Int)
countAt bytes at =
  B.indexMaybe bytes at >>= \case
    0xfd -> sized 2
    0xfe -> sized 4
    0xff -> sized 8
    n -> Just (fromIntegral n, at + 1)
  where
    sized n = (,at + 1 + n) <$> littleEndian bytes (at + 1) n

-- | A number of so many bytes at an offset, the lowest byte first.
littleEndian :: ByteString -> Int -> Int -> Maybe Word64
littleEndian bytes at size
  | at < 0 || at + size > B.length bytes = Nothing
  | otherwise = Just (B.foldr' (\b n -> n `shiftL` 8 .|. fromIntegral b) 0 (B.take size (B.drop at bytes)))
