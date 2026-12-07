{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Integration.NodeFilesWriter
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of a node's block and undo files, and the compact forms of
-- a coin in them, written as the node writes them: the inverse of the
-- readers of "Haskoin.Store.NodeFiles" and
-- "Haskoin.Store.NodeFiles.Compress", for the tests and for the writer of
-- made-up chains ("Haskoin.Store.Integration.BlockWriter").
--
-- The store writes none of these: it reads its node's files where they are.
-- The tests write them to give the readers bytes whose meaning they know,
-- and check the readers against them; each writer is a port of the node's
-- function that it names, so that what it writes is what the node would.
module Haskoin.Store.Integration.NodeFilesWriter
  ( -- * Files in memory
    bytesFile,

    -- * Records
    blockRecordBytes,
    frame,
    undoBytes,
    undoRecordBytes,

    -- * Undo data from what a block did
    CoinChanges (..),
    undoFromChanges,
    isCoinBase,

    -- * The compact forms of a coin
    putDiskVarInt,
    diskVarIntBytes,
    compressAmount,
    compressScript,
    putCompressedScript,
    putCoin,
  )
where

import Control.Monad (forM)
import Crypto.Secp256k1 (importPubKey)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, byteString, toLazyByteString, word32BE, word32LE, word8)
import Data.ByteString.Lazy qualified as BL
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Data.HashMap.Strict qualified as HashMap
import Data.Maybe (isJust)
import Data.Word (Word32, Word64, Word8)
import Haskoin.Block.Common (Block (..), BlockHash, BlockHeight)
import Haskoin.Network.Common (VarInt (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..), nullOutPoint, txHash)
import Haskoin.Store.NodeFiles (File (..), Utxo (..), undoChecksum)
import Haskoin.Store.NodeFiles.Compress (specialScripts)

-- | A file whose bytes are in memory.
bytesFile :: (Applicative m) => ByteString -> File m
bytesFile bytes =
  File
    { size = pure (B.length bytes),
      range = \offset count -> pure (B.take count (B.drop offset bytes))
    }

-- | A record of a block file as the node writes it (@WriteBlock@,
-- @WriteBlockToDisk@): the disk magic
-- ('Haskoin.Store.NodeFiles.diskMagic'), the length of the block in four
-- bytes, the block (with its witnesses on Bitcoin). Unmasked: a writer of a
-- file of Bitcoin Core masks it with 'Haskoin.Store.NodeFiles.unmask' at
-- the offset where the record starts, since the mask is its own inverse.
blockRecordBytes :: Word32 -> Block -> ByteString
blockRecordBytes magic block = frame magic body <> body
  where
    body = runPutS (serialize block)

-- | The magic and the length of a record.
frame :: Word32 -> ByteString -> ByteString
frame magic body = BL.toStrict (toLazyByteString (word32BE magic <> word32LE (fromIntegral (B.length body))))

-- | The undo data of a block (@CBlockUndo@): for each transaction but the
-- coinbase, the coins its inputs spend, each as @TxInUndoFormatter::Ser@
-- writes it (the code of height and coinbase flag, a byte 0 for a height
-- above zero, the amount and the script compressed). The inverse of
-- 'Haskoin.Store.NodeFiles.decodeUndo'.
undoBytes :: [[Utxo]] -> ByteString
undoBytes undo = BL.toStrict (toLazyByteString (list (list coin) undo))
  where
    list :: (a -> Builder) -> [a] -> Builder
    list item xs = byteString (runPutS (serialize (VarInt (fromIntegral (length xs))))) <> foldMap item xs
    coin :: Utxo -> Builder
    coin u =
      putDiskVarInt (fromIntegral ((u.height `shiftL` 1) .|. (if u.coinbase then 1 else 0)))
        <> (if u.height > 0 then word8 0 else mempty)
        <> putDiskVarInt (compressAmount u.output.value)
        <> putCompressedScript u.output.script

-- | A record of an undo file as the node writes it (@WriteBlockUndo@,
-- @UndoWriteToDisk@): the disk magic, the length of the undo data, the undo
-- data, and the checksum over the hash of the parent of the block and the
-- undo data ('undoChecksum'). Unmasked, as 'blockRecordBytes'.
undoRecordBytes :: Word32 -> BlockHash -> [[Utxo]] -> ByteString
undoRecordBytes magic parent undo = frame magic body <> body <> runPutS (serialize (undoChecksum parent body))
  where
    body = undoBytes undo

-- | The undo data of a block from what connecting it gave: its height, the
-- block, and its t'CoinChanges'.
-- The coins of earlier blocks come from @spent@; a coin that the block
-- makes and spends itself, which t'CoinChanges' leaves out, is built from
-- the block, at its height (the node writes it so). Everything the node
-- writes comes from these: nothing else is needed. 'Left' with the
-- transaction index and the input of an input whose coin is in neither.
undoFromChanges :: BlockHeight -> Block -> CoinChanges -> Either (Int, Int) [[Utxo]]
undoFromChanges height block changes =
  forM (zip [1 ..] (filter (not . isCoinBase) block.txs)) $ \(k, t) ->
    forM (zip [0 ..] t.inputs) $ \(j, i) ->
      maybe (Left (k, j)) Right (HashMap.lookup i.outpoint table)
  where
    own =
      [ (OutPoint (txHash t) n, Utxo {output = o, height, coinbase = isCoinBase t})
      | t <- block.txs,
        (n, o) <- zip [0 ..] t.outputs
      ]
    table = HashMap.fromList (own <> changes.spent)

-- | @CTransaction::IsCoinBase@ of both nodes: one input, which spends the
-- null outpoint. The coinbase has no entry in the undo data.
isCoinBase :: Tx -> Bool
isCoinBase tx = case tx.inputs of
  [i] -> i.outpoint == nullOutPoint
  _ -> False

-- | What a block does to the set of unspent outputs: enough to write its
-- undo record ('Haskoin.Store.NodeFiles.undoFromChanges') and to undo it.
--
-- Two coinbases of the main networks of both chains (blocks 91842 and
-- 91880) repeat earlier ones, and their coins replaced the earlier coins,
-- which the nodes lost for good.
data CoinChanges = CoinChanges
  { -- | the coins of earlier blocks that the block spends, in the order of
    -- the inputs that spend them. A coin that the block makes and spends
    -- itself is in neither list.
    spent :: ![(OutPoint, Utxo)],
    -- | the coins that the block makes and leaves unspent. An output that
    -- no input can ever spend is no coin, as in the nodes.
    created :: ![(OutPoint, Utxo)]
  }
  deriving (Eq, Show)

-- | Write a number as the @VARINT@ of the disk formats (@WriteVarInt@ of
-- @serialize.h@): the digits of base 128, most significant first, the high
-- bit set on all but the last, and one less than its value on all but the
-- last.
putDiskVarInt :: Word64 -> Builder
putDiskVarInt n = mconcat (map word8 (diskVarIntDigits n))

-- | The bytes of 'putDiskVarInt'.
diskVarIntBytes :: Word64 -> ByteString
diskVarIntBytes = B.pack . diskVarIntDigits

-- | The bytes of a number, most significant first. At most 10 for a number
-- of 64 bits: the recursion divides by 128 each time.
diskVarIntDigits :: Word64 -> [Word8]
diskVarIntDigits n0 = go (n0 `shiftR` 7) [fromIntegral (n0 .&. 0x7f)]
  where
    go :: Word64 -> [Word8] -> [Word8]
    go 0 acc = acc
    go n acc = let m = n - 1 in go (m `shiftR` 7) ((fromIntegral (m .&. 0x7f) .|. 0x80) : acc)

-- | @CompressAmount@ of @compressor.cpp@: 0 stays 0; otherwise the trailing
-- zeros of the decimal number (at most 9) are taken out as an exponent
-- @e@, and, below 9, the last digit @d@ that is left; the result is
-- @1 + 10 * (9 * n + d - 1) + e@, or @1 + 10 * (n - 1) + 9@. The node
-- defines it for amounts up to 21 million coins only, where nothing
-- overflows; above, the arithmetic wraps around in 64 bits as the C++
-- does.
compressAmount :: Word64 -> Word64
compressAmount 0 = 0
compressAmount n0 = finish (strip n0 0)
  where
    -- at most 9 steps: the exponent grows by one each time
    strip :: Word64 -> Int -> (Word64, Int)
    strip n e
      | n `mod` 10 == 0 && e < 9 = strip (n `div` 10) (e + 1)
      | otherwise = (n, e)
    finish (n, e)
      | e < 9 =
          let d = n `mod` 10
           in 1 + ((n `div` 10) * 9 + d - 1) * 10 + fromIntegral e
      | otherwise = 1 + (n - 1) * 10 + 9

-- | @CompressScript@ of @compressor.cpp@: the special form of a script, its
-- number and its bytes in one string, or 'Nothing' if it has none. Pay to
-- public key hash is 0 and the hash; pay to script hash (of 20 bytes) is 1
-- and the hash; pay to a compressed public key is its first byte (2 or 3)
-- and its 32 bytes of x; pay to an uncompressed public key is 4 or 5 (4
-- plus the parity of y) and x, but only for a key on the curve
-- (@IsFullyValid@, which the binding of libsecp256k1 answers), since only
-- such a key can be decompressed again.
--
-- Bitcoin Cash Node compresses the same forms (its pay to script hash is
-- the form of 20 bytes only), and never a script with a token prefix,
-- which starts with @0xef@ and so matches none.
compressScript :: ByteString -> Maybe ByteString
compressScript s
  | len == 25 && is 0 0x76 && is 1 0xa9 && is 2 20 && is 23 0x88 && is 24 0xac =
      Just (B.cons 0 (slice 3 20))
  | len == 23 && is 0 0xa9 && is 1 20 && is 22 0x87 =
      Just (B.cons 1 (slice 2 20))
  | len == 35 && is 0 33 && is 34 0xac, Just p <- at 1, p == 2 || p == 3 =
      Just (B.cons p (slice 2 32))
  | len == 67 && is 0 65 && is 66 0xac && is 1 4 && fullyValid, Just y <- at 65 =
      Just (B.cons (4 .|. (y .&. 1)) (slice 2 32))
  | otherwise = Nothing
  where
    len = B.length s
    -- a byte past the end is 'Nothing', which no test takes for a byte
    at = B.indexMaybe s
    is i b = at i == Just b
    slice i n = B.take n (B.drop i s)
    fullyValid = isJust (importPubKey (slice 1 65))

-- | @ScriptCompression::Ser@: the special form of the script if it has one,
-- else its size plus 'specialScripts' as a @VARINT@ and its bytes.
putCompressedScript :: ByteString -> Builder
putCompressedScript s = case compressScript s of
  Just c -> byteString c
  Nothing -> putDiskVarInt (fromIntegral (B.length s) + specialScripts) <> byteString s

-- | @Coin::Serialize@: the code of the height and coinbase flag, the
-- amount compressed and the script compressed.
putCoin :: Utxo -> Builder
putCoin u =
  putDiskVarInt (fromIntegral (u.height `shiftL` 1 .|. (if u.coinbase then 1 else 0)))
    <> putDiskVarInt (compressAmount u.output.value)
    <> putCompressedScript u.output.script
