{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Store.NodeFiles.Compress
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The compact form in which both reference nodes write a coin to their
-- undo files (@rev*.dat@): its height and coinbase flag in one
-- variable-length number, then its amount compressed, then its script
-- compressed (@compressor.h@, @compressor.cpp@ and @TxInUndoFormatter@ of
-- @undo.h@, the same in Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0 but
-- for what a reader does with a script over 10,000 bytes).
--
-- = Why a module of its own
--
-- The reader of the undo files ("Haskoin.Store.NodeFiles") reads coins in
-- this form, and the writer of the tests
-- (@Haskoin.Store.Integration.NodeFilesWriter@) writes them. Each function
-- here is a port of one function of the node, with its integer semantics:
-- 'decompressAmount' wraps around in 64 bits as the C++ does, and only the
-- caller decides whether the amount is in range.
--
-- = The variable-length number
--
-- Two encodings of numbers meet here. The compact size of the network
-- protocol (@VarInt@ of "Haskoin.Network.Common") counts items. The @VARINT@ of
-- the disk formats ('readDiskVarInt') is another one: base 128, most
-- significant digit first, with one subtracted from every digit but the
-- last so that each number has one encoding. It is used for the height
-- code, the compressed amount and the size of a script.
module Haskoin.Store.NodeFiles.Compress
  ( -- * The variable-length number of the disk formats
    readDiskVarInt,
    DiskVarIntResult (..),

    -- * Amounts
    decompressAmount,

    -- * Scripts
    specialScripts,
    specialScriptSize,
    decompressScript,

    -- * Reading bytes that may be incomplete
    Step (..),
    Parse,
    runParse,
    failParse,
    parseByte,
    parseBytes,
    parseSkip,
    parsePosition,
    parseWord32le,
    parseWord32be,
    parseCompactSize,
    maxSize,
    parseDiskVarInt,

    -- * Coins
    RawCoin (..),
    parseUndoCoin,
    rawCoinUtxo,
    maxScriptSize,
  )
where

import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Crypto.Secp256k1 (exportPubKey, importPubKey)
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64, Word8)
import Haskoin.Transaction.Common (TxOut (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))

-- | What 'readDiskVarInt' found.
data DiskVarIntResult
  = -- | the number, and the bytes it took
    DiskVarInt !Word64 !Int
  | -- | the bytes ended before the last digit
    DiskVarIntShort
  | -- | the number does not fit in its type (@ReadVarInt(): size too large@)
    DiskVarIntTooLarge
  deriving (Eq, Show)

-- | Read a @VARINT@ (@ReadVarInt@ of @serialize.h@) at an offset of the
-- bytes, for a type whose largest value is given (@0xffffffff@ for the
-- @uint32_t@ of a height code or a script size, @maxBound@ for the
-- @uint64_t@ of an amount). The checks of the node, in its order: before
-- each digit, the number so far must not exceed the largest value shifted
-- right by 7; after a digit that is not the last, it must not be the
-- largest value, before one is added. The recursion stops at the first
-- byte without the high bit, or when the bytes end.
readDiskVarInt :: Word64 -> ByteString -> Int -> DiskVarIntResult
readDiskVarInt limit bytes start = go 0 start
  where
    go :: Word64 -> Int -> DiskVarIntResult
    go n i = case B.indexMaybe bytes i of
      Nothing -> DiskVarIntShort
      Just b
        | n > limit `shiftR` 7 -> DiskVarIntTooLarge
        | otherwise ->
            let n' = (n `shiftL` 7) .|. fromIntegral (b .&. 0x7f)
             in if b .&. 0x80 /= 0
                  then if n' == limit then DiskVarIntTooLarge else go (n' + 1) (i + 1)
                  else DiskVarInt n' (i + 1 - start)

-- | @DecompressAmount@ of @compressor.cpp@, the inverse of
-- @CompressAmount@ on its range. Any number decodes: a large one wraps
-- around in 64 bits, as in the node, whose reader then refuses the amount
-- if it is not in the money range.
decompressAmount :: Word64 -> Word64
decompressAmount 0 = 0
decompressAmount x0 = times (fromIntegral e) n
  where
    x = x0 - 1
    e = x `mod` 10
    q = x `div` 10
    n
      | e < 9 = (q `div` 9) * 10 + (q `mod` 9) + 1
      | otherwise = q + 1
    -- at most 9 steps
    times :: Int -> Word64 -> Word64
    times 0 v = v
    times k v = times (k - 1) (v * 10)

-- | @ScriptCompression::nSpecialScripts@: the sizes 0 to 5 name a special
-- form, so the size of any other script is written plus 6.
specialScripts :: Word64
specialScripts = 6

-- | @GetSpecialScriptSize@: the bytes that follow the number of a special
-- form, 20 for the hashes (0, 1) and 32 for the keys (2 to 5); 0 for a
-- number that is not one.
specialScriptSize :: Word64 -> Int
specialScriptSize n
  | n <= 1 = 20
  | n <= 5 = 32
  | otherwise = 0

-- | @DecompressScript@ of @compressor.cpp@: the script of a special form,
-- from its number and its bytes (20 or 32 of them). 'Nothing' where the
-- node returns @false@: a number that is no form, or a form 4 or 5 whose x
-- is not on the curve. The readers of the node ignore that @false@ and
-- keep the script they had, which is empty; the callers here do the same.
decompressScript :: Word64 -> ByteString -> Maybe ByteString
decompressScript n bytes = case n of
  0 -> Just (B.pack [0x76, 0xa9, 20] <> bytes <> B.pack [0x88, 0xac])
  1 -> Just (B.pack [0xa9, 20] <> bytes <> B.singleton 0x87)
  2 -> Just (B.pack [33, 2] <> bytes <> B.singleton 0xac)
  3 -> Just (B.pack [33, 3] <> bytes <> B.singleton 0xac)
  _
    | n == 4 || n == 5 -> do
        key <- importPubKey (B.cons (fromIntegral n - 2) bytes)
        return (B.singleton 65 <> exportPubKey False key <> B.singleton 0xac)
    | otherwise -> Nothing

-- | The result of reading at an offset of a buffer.
data Step a
  = -- | the value, and the offset after it
    Done !a !Int
  | -- | the buffer ends too early: the offset that it must reach at least
    -- before the read can succeed
    Short !Int
  | -- | the bytes are wrong, whatever follows
    Bad !String
  deriving (Eq, Show)

-- | A reader of bytes at an offset of a buffer that may hold only the start
-- of what is read. A caller that streams a file keeps the bytes of the
-- current item, reads it again when more bytes have come ('Short' says how
-- many it needs at least, so that it is read again only when it can go
-- further), and drops what the item took when it is 'Done'. The items of
-- the disk formats are small but for the rare large script, so reading one
-- again costs little.
newtype Parse a = Parse (ByteString -> Int -> Step a)

instance Functor Parse where
  fmap f (Parse p) = Parse $ \b i -> case p b i of
    Done a j -> Done (f a) j
    Short n -> Short n
    Bad e -> Bad e

instance Applicative Parse where
  pure a = Parse (\_ i -> Done a i)
  Parse pf <*> Parse pa = Parse $ \b i -> case pf b i of
    Done f j -> case pa b j of
      Done a k -> Done (f a) k
      Short n -> Short n
      Bad e -> Bad e
    Short n -> Short n
    Bad e -> Bad e

instance Monad Parse where
  Parse pa >>= f = Parse $ \b i -> case pa b i of
    Done a j -> let Parse pb = f a in pb b j
    Short n -> Short n
    Bad e -> Bad e

-- | Read at an offset of a buffer.
runParse :: Parse a -> ByteString -> Int -> Step a
runParse (Parse p) = p

-- | Bytes that are wrong.
failParse :: String -> Parse a
failParse e = Parse (\_ _ -> Bad e)

-- | One byte.
parseByte :: Parse Word8
parseByte = Parse $ \b i -> maybe (Short (i + 1)) (\w -> Done w (i + 1)) (B.indexMaybe b i)

-- | So many bytes.
parseBytes :: Int -> Parse ByteString
parseBytes n = Parse $ \b i ->
  if B.length b - i >= n then Done (B.take n (B.drop i b)) (i + n) else Short (i + n)

-- | Pass over so many bytes, which must be there.
parseSkip :: Int -> Parse ()
parseSkip n = Parse $ \b i -> if B.length b - i >= n then Done () (i + n) else Short (i + n)

-- | How far into the buffer the parse is: the offset of the next byte.
parsePosition :: Parse Int
parsePosition = Parse (\_ i -> Done i i)

-- | A number of so many bytes, least significant first.
littleEndian :: Int -> Parse Word64
littleEndian n = foldr (\w acc -> acc * 256 + fromIntegral w) 0 . B.unpack <$> parseBytes n

-- | Four bytes, least significant first, as the node writes the size of a
-- record in its block and undo files.
parseWord32le :: Parse Word32
parseWord32le = fromIntegral <$> littleEndian 4

-- | Four bytes, most significant first, as haskoin-core holds the magic of a
-- network ('Haskoin.Network.Data.magic').
parseWord32be :: Parse Word32
parseWord32be = foldl (\acc w -> acc * 256 + fromIntegral w) 0 . B.unpack <$> parseBytes 4

-- | @MAX_SIZE@ of @serialize.h@: the largest compact size the node reads,
-- 0x02000000.
maxSize :: Word64
maxSize = 0x02000000

-- | @ReadCompactSize@ of @serialize.h@ with its range check: a compact size
-- written in its shortest form, and at most 'maxSize'.
parseCompactSize :: Parse Word64
parseCompactSize = do
  first <- parseByte
  n <- case first of
    253 -> do
      v <- littleEndian 2
      if v < 253 then failParse "non-canonical ReadCompactSize()" else return v
    254 -> do
      v <- littleEndian 4
      if v < 0x10000 then failParse "non-canonical ReadCompactSize()" else return v
    255 -> do
      v <- littleEndian 8
      if v < 0x100000000 then failParse "non-canonical ReadCompactSize()" else return v
    _ -> return (fromIntegral first)
  if n > maxSize then failParse "ReadCompactSize(): size too large" else return n

-- | A @VARINT@ of a type whose largest value is given ('readDiskVarInt').
parseDiskVarInt :: Word64 -> Parse Word64
parseDiskVarInt limit = Parse $ \b i -> case readDiskVarInt limit b i of
  DiskVarInt n used -> Done n (i + used)
  DiskVarIntShort -> Short (i + 1 + max 0 (B.length b - i))
  DiskVarIntTooLarge -> Bad "ReadVarInt(): size too large"

-- | @MAX_SCRIPT_SIZE@: 10,000 bytes, on both chains.
maxScriptSize :: Int
maxScriptSize = 10000

-- | A coin as the disk formats hold it, before the checks of its reader.
data RawCoin = RawCoin
  { -- | the height shifted left by one, with the coinbase flag
    code :: !Word32,
    -- | the amount, decompressed, as the 64 bits of the node: above 2^63 it
    -- is a negative @CAmount@ there
    amount :: !Word64,
    script :: !ByteString
  }
  deriving (Eq, Show)

-- | The compressed script of a coin.
--
-- A script over 10,000 bytes is read as each node reads it. Bitcoin Core
-- (@ScriptCompression::Unser@) passes over its bytes and keeps
-- @OP_RETURN@. Bitcoin Cash Node (@TxOutCompression@) reads all of them
-- and replaces the script after the token prefix if that is over 10,000
-- bytes, which the caller does with the result, since it holds the script
-- with its prefix. A script size over 'maxSize' is refused on Bitcoin
-- Cash, where the node would allocate it.
parseScript :: Bool -> Parse ByteString
parseScript cash = do
  size <- parseDiskVarInt 0xffffffff
  if size < specialScripts
    then do
      bytes <- parseBytes (specialScriptSize size)
      -- the node ignores a failed decompression and keeps an empty script
      return (fromMaybe B.empty (decompressScript size bytes))
    else do
      let n = size - specialScripts
      if
        | cash && n > maxSize -> failParse "script size too large"
        | cash || n <= fromIntegral maxScriptSize -> parseBytes (fromIntegral n)
        | otherwise -> B.singleton 0x6a <$ parseSkip (fromIntegral n)

-- | @TxInUndoFormatter::Unser@ of @undo.h@ (the same in both nodes): the
-- code, then, for a height above zero, a dummy number where old versions
-- kept the version of the transaction, then the output compressed.
parseUndoCoin :: Bool -> Parse RawCoin
parseUndoCoin cash = do
  code <- fromIntegral <$> parseDiskVarInt 0xffffffff
  _ <- if code `shiftR` 1 > 0 then parseDiskVarInt 0xffffffff else return 0
  amount <- decompressAmount <$> parseDiskVarInt maxBound
  RawCoin code amount <$> parseScript cash

-- | The coin of a raw coin whose script was read whole.
rawCoinUtxo :: Word32 -> Word64 -> ByteString -> Utxo
rawCoinUtxo code amount s =
  Utxo {output = TxOut amount s, height = code `shiftR` 1, coinbase = code .&. 1 == 1}
