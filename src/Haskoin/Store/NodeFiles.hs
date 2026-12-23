{-# LANGUAGE NamedFieldPuns #-}

-- |
-- Module      : Haskoin.Store.NodeFiles
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Ported from haskoin-indexer (MIT licence), (c) Haskoin Developers.
--
-- The block files (@blk*.dat@) and undo files (@rev*.dat@) of a node of
-- either chain: walk their records, read a block, and check and decode an
-- undo record. The tests write records in the same form with
-- @Haskoin.Store.Integration.NodeFilesWriter@ of the test library.
--
-- = Why
--
-- A store that imports the history of a chain would otherwise replay it
-- block after block, because an input names the coin it spends and nothing
-- more, so the coin must be looked up in the set built so far. The node has
-- done that work already: when it connects a block it writes the coins the
-- block spends to an undo file. With its undo record, each block is
-- complete by itself, so blocks can be read in any order and on every core,
-- with no lookup. The node is the judge of the blocks: nothing here checks
-- a rule of the chain. What is checked is that the bytes are those the
-- node wrote (the checksum of an undo record, the hash of a header).
--
-- = The formats
--
-- A block file is a sequence of records: four bytes of the disk magic of
-- the network ('diskMagic'), the length of the block in four bytes
-- (little-endian), the block (@WriteBlock@ of @node\/blockstorage.cpp@ of
-- Bitcoin Core 32.1, @WriteBlockToDisk@ of Bitcoin Cash Node 29.2.0). An
-- undo file is the same with the undo data in place of the block, then a
-- checksum of 32 bytes that the length does not count: the double SHA-256
-- of the hash of the parent of the block followed by the undo data
-- (@WriteBlockUndo@, @UndoWriteToDisk@). The undo data is a list, one entry
-- for each transaction but the coinbase, each entry the list of the coins
-- its inputs spend (@CBlockUndo@, @CTxUndo@ of @undo.h@), each coin as
-- @TxInUndoFormatter@ writes it ('Haskoin.Store.NodeFiles.Compress.parseUndoCoin').
--
-- Where the two nodes differ:
--
-- * __The magic.__ Bitcoin Core frames its records with the magic of the
--   network. Bitcoin Cash Node frames them with a disk magic of its own
--   (@diskMagic@ of @chainparams.cpp@), which is not the network magic:
--   that of Bitcoin on the main network, testnet3 and regtest (because the
--   chain began as Bitcoin's), @cd22a792@ on testnet4.
-- * __The mask.__ Bitcoin Core masks every byte of both files with a key of
--   8 bytes (@blocks\/xor.dat@; byte N with byte N modulo 8 of the key); a
--   node without that file has a key of zeros. Bitcoin Cash Node has no
--   mask: give it 'noXorKey'.
-- * __The coins.__ The same @TxInUndoFormatter@ in both, with the legacy
--   field of a version after the code of a coin of height above zero. On
--   Bitcoin Cash the script of a coin is stored with its token prefix,
--   compressed by the same rules (a prefixed script matches no special
--   form, so it is stored whole), and a script over 10,000 bytes after
--   its prefix is read as @OP_RETURN@ with its prefix kept; on Bitcoin a
--   script over 10,000 bytes is read as @OP_RETURN@. Neither can be in an
--   undo record, since no input can spend such a coin.
-- * __The checksum__ and the framing are the same in both.
--
-- = What the files do not promise
--
-- * The blocks are in the order they came, not in the order of the chain,
--   and stale blocks are there too: the caller links them by the hash of
--   the parent, and the node's best block names the main chain
--   ("Haskoin.Store.NodeFiles.ChainMap").
-- * The genesis block has no undo record, and neither has a block that was
--   never connected.
-- * An undo record does not name its block: the checksum covers the parent
--   hash and the undo data only, so two blocks with the same parent whose
--   undo data is the same bytes share one record (two blocks with a
--   coinbase only have the record @00@). "Has an undo record" is not "was
--   connected". 'checkUndo' with the parent hash, then the shape of the
--   block (as many entries as transactions but the coinbase, as many coins
--   in each as inputs), is all a reader can check.
-- * A file ends in zeros that the node reserved and did not mask, or, for
--   a file the node is writing, possibly in a partial record; after a
--   crash, in bytes that are no record. The walk stops at all three and
--   says which ('End').
-- * Undo data written before Bitcoin Core 0.15 (a data directory synced
--   then and never reindexed) has the height and coinbase flag of the last
--   coin of each transaction only: the others read as height 0, as in the
--   node ('decodeUndo'). A reader that needs the height of a spent coin
--   refuses a coin of height 0, which no coin of the current form has.
--
-- = Reading while the node runs
--
-- The files are only ever read here. A reader can walk them while the node
-- runs: walk every undo file first, then the block files. The node writes
-- a block to disk before it connects it, and connects a block only after
-- its parent, so every undo record seen belongs to a block seen after,
-- with all its ancestors. A record the node is writing may be partial: the
-- walk sees its frame only, and the reader of the record checks its
-- checksum ('checkUndo') and the block its header hash. Stopping the node
-- first is the simple safe way; it is not required.
module Haskoin.Store.NodeFiles
  ( -- * The mask and the magic
    XorKey,
    xorKey,
    noXorKey,
    unmask,
    diskMagic,

    -- * Walking a file
    File (..),
    Place (..),
    End (..),
    FileError (..),
    Walk (..),
    BlockRecord (..),
    blockRecords,
    UndoRecord (..),
    undoRecords,
    undoRecordsSummed,
    checksumHead,
    checksumSize,
    bufferedFile,
    recordsUpTo,

    -- * The first record
    GenesisMismatch (..),
    checkFirstRecord,
    describeGenesisMismatch,

    -- * Reading one record
    readBlock,
    readUndo,

    -- * Undo data
    Utxo (..),
    undoChecksum,
    checkUndo,
    UndoError (..),
    decodeUndo,
    undoListOffsets,
    decodeUndoCoins,
    undoCoins,
  )
where

import Control.Monad (replicateM, unless, when)
import Data.Bits (shiftL, xor, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode, encode)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (Block (..), BlockHash (..), BlockHeader, blockHashToHex, headerHash)
import Haskoin.Crypto.Hash (Hash256, doubleSHA256)
import Haskoin.Network.Data (ChainFamily (..), KnownChain, Network)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.NodeFiles.Compress
  ( Parse,
    RawCoin (..),
    Step (..),
    maxScriptSize,
    parseBytes,
    parseCompactSize,
    parsePosition,
    parseUndoCoin,
    parseWord32be,
    parseWord32le,
    rawCoinUtxo,
    runParse,
  )
import Text.Printf (printf)

-------------------------------------------------------------------------------
-- The mask and the magic
-------------------------------------------------------------------------------

-- | The 8 bytes that mask the files of a Bitcoin Core node.
newtype XorKey = XorKey ByteString
  deriving (Eq, Show)

-- | The key from the content of @blocks\/xor.dat@, which must be 8 bytes.
xorKey :: ByteString -> Either String XorKey
xorKey bytes
  | B.length bytes == 8 = Right (XorKey bytes)
  | otherwise = Left ("the key of xor.dat has " <> show (B.length bytes) <> " bytes, not 8")

-- | The key of a node without @xor.dat@ (Bitcoin Core before 28, and every
-- Bitcoin Cash Node): zeros, which mask nothing.
noXorKey :: XorKey
noXorKey = XorKey (B.replicate 8 0)

-- | The true bytes from bytes of a file, given the offset in the file of
-- the first of them: byte N of the file is masked with byte N modulo 8 of
-- the key. Masking again gives the bytes of the file back.
unmask :: XorKey -> Int -> ByteString -> ByteString
unmask (XorKey key) offset bytes
  | B.all (== 0) key = bytes
  | otherwise = B.packZipWith xor bytes mask
  where
    turned = let (end, start) = B.splitAt (offset `mod` 8) key in start <> end
    mask = B.take (B.length bytes) (B.concat (replicate (B.length bytes `div` 8 + 1) turned))

-- | The magic that frames the records of the files of the node of the
-- network: the network magic on Bitcoin; on Bitcoin Cash the disk magic of
-- @chainparams.cpp@ of Bitcoin Cash Node, known for its five networks by
-- their @name@ (@f9beb4d9@ main, @0b110907@ testnet3, @cd22a792@ testnet4
-- and chipnet, which began as a fork of testnet4, @fabfb5da@ regtest).
-- 'Nothing' for a network of Bitcoin Cash made by hand.
diskMagic :: Network n -> Maybe Word32
diskMagic net = case net.chain of
  Bitcoin -> Just net.magic
  BitcoinCash -> case net.name of
    "bch" -> Just 0xf9beb4d9
    "bchtest3" -> Just 0x0b110907
    "bchtest4" -> Just 0xcd22a792
    "bchchip" -> Just 0xcd22a792
    "bchreg" -> Just 0xfabfb5da
    _ -> Nothing

-------------------------------------------------------------------------------
-- Walking a file
-------------------------------------------------------------------------------

-- | A block or undo file as a walk reads it, in any monad: its size, and at
-- most so many bytes from an offset (fewer at the end of the file). The
-- bytes are those of the disk, still masked. A caller gives these two
-- actions over a file on disk opened for reading; the tests give them for
-- bytes in memory (@bytesFile@ of @Haskoin.Store.Integration.NodeFilesWriter@).
data File m = File
  { size :: m Int,
    range :: Int -> Int -> m ByteString
  }

-- | A file as if it ended at an offset, if one is given, read through a
-- buffer: a range inside the bytes of the last read is taken from them,
-- and any other is read from its offset with more bytes than it asks for,
-- never past that end. A walk asks for a few dozen bytes at each record,
-- one after the other. The first read is of 4 KiB, and each that goes on
-- from the last one is of twice as many bytes as that one, up to a
-- megabyte: the walk of the undo file of a chain of small blocks, half a
-- million records of 41 bytes, takes a few dozen calls of the system. A
-- read further on, past a block that the walk skips, is of 4 KiB again: a
-- walk of large blocks reads their headers and not the blocks, and the
-- walk of the one record that ends at a known offset reads no more than
-- that record. Each range is still one read of the file, so a walk of a
-- file that the node is writing sees each record as it was at one moment.
-- The bytes given are copies: they do not keep the buffer alive.
bufferedFile :: Maybe Int -> File IO -> IO (File IO)
bufferedFile stop file = do
  held <- newIORef Buffer {start = 0, bytes = B.empty, ahead = 0}
  pure
    File
      { size = maybe id min stop <$> file.size,
        range = \offset asked -> do
          buffer <- readIORef held
          let count = clip offset asked
              from = offset - buffer.start
              goesOn = from >= 0 && from <= B.length buffer.bytes
          if goesOn && from + count <= B.length buffer.bytes
            then pure (B.copy (B.take count (B.drop from buffer.bytes)))
            else do
              let ahead = if goesOn then max 4096 (min 1048576 (2 * buffer.ahead)) else 4096
              bytes <- file.range offset (clip offset (max count ahead))
              writeIORef held Buffer {start = offset, bytes, ahead}
              pure (B.copy (B.take count bytes))
      }
  where
    clip offset = maybe id (\end -> max 0 . min (end - offset)) stop

-- | What 'bufferedFile' holds: the bytes of its last read, their offset,
-- and how many the read was to get ahead.
data Buffer = Buffer
  { start :: !Int,
    bytes :: !ByteString,
    ahead :: !Int
  }

-- | Where a block, or the undo data of a block, is: the number of its file
-- (12 for @blk00012.dat@ and @rev00012.dat@), the offset of its first byte
-- (the frame of 8 bytes is just before), and its length (without the
-- checksum, for undo data).
data Place = Place
  { file :: !Int,
    offset :: !Int,
    size :: !Int
  }
  deriving (Eq, Ord, Show)

-- | What follows the last record that a walk found.
data End
  = -- | nothing: the file ends with its last record
    FileEnd
  | -- | from this offset, zeros that the node reserved
    Reserved !Int
  | -- | at this offset, bytes that are no record (after a crash)
    NotARecord !Int
  deriving (Eq, Show)

-- | A file that cannot be walked: the record at this offset of this file
-- passes the end of the file. The node reserves space before it writes, so
-- a whole file never shows it; a file the node is writing may, for a
-- moment.
data FileError = TruncatedRecord
  { file :: !Int,
    offset :: !Int
  }
  deriving (Eq, Show)

-- | The records of a walk, in the order of the file, and how it ended.
data Walk a = Walk
  { records :: ![a],
    end :: !End
  }
  deriving (Eq, Show)

-- | A block of a block file as a walk reads it.
data BlockRecord = BlockRecord
  { place :: !Place,
    -- | the 80 bytes of its header, a copy
    header :: !BlockHeader,
    -- | its transactions, the coinbase included
    txCount :: !Int
  }
  deriving (Eq, Show)

-- | An undo record of an undo file as a walk reads it.
data UndoRecord = UndoRecord
  { place :: !Place,
    -- | its entries: the transactions of its block but the coinbase
    txCount :: !Int
  }
  deriving (Eq, Show)

-- | The walk of a file from record to record from an offset, reading the
-- frame and the first bytes of each record only.
walkRecords ::
  (Monad m) =>
  Int ->
  Int ->
  (Place -> ByteString -> Maybe a) ->
  Word32 ->
  XorKey ->
  Int ->
  Int ->
  File m ->
  m (Either FileError (Walk a))
walkRecords startSize tailSize decoder =
  walkTailed startSize tailSize False (\place content _ -> decoder place content)

-- | 'walkRecords', and if asked, the bytes after each record that its
-- length does not count (the checksum of an undo record), which the
-- decoder is given too: from the bytes read with the frame when the record
-- is short enough, or else in one more read. A record whose tail is not
-- whole in the file passes its end.
walkTailed ::
  (Monad m) =>
  Int ->
  Int ->
  Bool ->
  (Place -> ByteString -> ByteString -> Maybe a) ->
  Word32 ->
  XorKey ->
  Int ->
  Int ->
  File m ->
  m (Either FileError (Walk a))
walkTailed startSize tailSize withTail decoder magic key number from file = go [] from from
  where
    -- the offset grows with each record, by at least its frame
    go found before start = do
      masked <- file.range start (8 + startSize)
      let (header, content) = B.splitAt 8 (unmask key start masked)
      case runParse ((,) <$> parseWord32be <*> parseWord32le) header 0 of
        Done (m, len) _
          | m == magic ->
              let place = Place {file = number, offset = start + 8, size = fromIntegral len}
                  next = place.offset + place.size + tailSize
               in if B.length content < min startSize (place.size + tailSize)
                    then pure (Left (TruncatedRecord number start))
                    else do
                      tailBytes <- tailOf place content
                      if B.length tailBytes < wanted
                        then pure (Left (TruncatedRecord number start))
                        else case decoder place content tailBytes of
                          Just !r -> go (r : found) start next
                          Nothing -> done found (NotARecord start)
        _
          | B.null masked -> do
              total <- file.size
              if start > total then pure (Left (TruncatedRecord number before)) else done found FileEnd
          | B.all (== 0) (B.take 8 masked) -> done found (Reserved start)
          | otherwise -> done found (NotARecord start)
    done found e = pure (Right (Walk (reverse found) e))
    wanted = if withTail then tailSize else 0
    tailOf place content
      | not withTail = pure B.empty
      | B.length content >= place.size + tailSize = pure (B.take tailSize (B.drop place.size content))
      | otherwise = unmask key at <$> file.range at tailSize
      where
        at = place.offset + place.size

-- | The blocks of a block file from an offset (0 for the start), with the
-- disk magic of the network ('diskMagic') and the key. At most 97 bytes
-- are read for each block.
blockRecords :: (Monad m) => Word32 -> XorKey -> Int -> Int -> File m -> m (Either FileError (Walk BlockRecord))
blockRecords = walkRecords (80 + 9) 0 blockStart
  where
    blockStart place bytes = case runParse ((,) <$> parseBytes 80 <*> parseCompactSize) bytes 0 of
      Done (h, n) _
        | n > 0 ->
            let record header = Just (BlockRecord place header (fromIntegral n))
             in either (const Nothing) record (decode h)
      _ -> Nothing

-- | The undo records of an undo file from an offset, in the order the node
-- first connected their blocks. At most 17 bytes are read for each.
undoRecords :: (Monad m) => Word32 -> XorKey -> Int -> Int -> File m -> m (Either FileError (Walk UndoRecord))
undoRecords = walkRecords 9 checksumSize undoStart
  where
    undoStart place bytes = case runParse parseCompactSize bytes 0 of
      Done n _ -> Just (UndoRecord place (fromIntegral n))
      _ -> Nothing

-- | The undo records of an undo file from an offset, as 'undoRecords'
-- walks them, each with the first 8 bytes of its checksum, big-endian.
-- Two records of the same bytes have the same checksum, and two records
-- of other bytes or of blocks of other parents have the same first 8
-- bytes once in 2^64: a reader that knows the checksum of the record that
-- it looks for finds its copies by it, with no read of the others
-- ("Haskoin.Store.Node.Watch"). Reads 32 bytes more for a record of more
-- than 9 bytes.
undoRecordsSummed ::
  (Monad m) => Word32 -> XorKey -> Int -> Int -> File m -> m (Either FileError (Walk (UndoRecord, Word64)))
undoRecordsSummed = walkTailed 41 checksumSize True undoStart
  where
    undoStart place bytes checksum = case runParse parseCompactSize bytes 0 of
      Done n _ -> Just (UndoRecord place (fromIntegral n), checksumHead checksum)
      _ -> Nothing

-- | The first 8 bytes of a checksum as a number, big-endian: what
-- 'undoRecordsSummed' gives with each record.
checksumHead :: ByteString -> Word64
checksumHead = B.foldl' (\acc b -> acc `shiftL` 8 .|. fromIntegral b) 0 . B.take 8

-- | A file as if it ended at an offset.
upTo :: (Functor m) => Int -> File m -> File m
upTo stop file =
  File
    { size = min stop <$> file.size,
      range = \offset count -> file.range offset (max 0 (min count (stop - offset)))
    }

-- | The records of a walk, and if it meets a record that passes the end of
-- the file, those before it: the node may be writing that record, and the
-- file goes on. A reader that must know whether the file is whole uses
-- the walk itself.
recordsUpTo :: (Monad m) => (File m -> m (Either FileError (Walk a))) -> File m -> m [a]
recordsUpTo walk file =
  walk file >>= \case
    Right done -> pure done.records
    Left (TruncatedRecord _ at) -> either (const []) (.records) <$> walk (upTo at file)

-------------------------------------------------------------------------------
-- The first record
-------------------------------------------------------------------------------

-- | How the first record of a node's first block file differs from the
-- genesis block of the network, with what was read and what was expected:
-- an operator who gave the folder of a node of another network sees which
-- at once.
data GenesisMismatch
  = -- | the file holds fewer bytes than the frame of a record and a block
    -- header: so many
    FirstRecordShort !Int
  | -- | the magic of the first record: the one read, and the one that a
    -- node of the network writes
    MagicDiffers !Word32 !Word32
  | -- | the hash of the header of the first record: the one read, and the
    -- genesis block's
    GenesisHashDiffers !BlockHash !BlockHash
  deriving (Eq, Show)

-- | Whether a first block file starts with the genesis block: the frame of
-- its first record and the 80 bytes of the header after it, read through
-- the mask, and nothing else. Neither the size of the genesis block, which
-- differs from one network to another (285 bytes on mainnet and regtest,
-- 261 on testnet4), nor what follows it in the file can change the
-- answer: a check that walked a fixed number of bytes refused every
-- network whose genesis block left room in them for a part of the next
-- record. The one check of the genesis block, for the watch of the files
-- and for the choice of the folder.
checkFirstRecord :: (Monad m) => Word32 -> XorKey -> BlockHash -> File m -> m (Either GenesisMismatch ())
checkFirstRecord magic key genesis file = do
  bytes <- unmask key 0 <$> file.range 0 firstSize
  let (frame', rest) = B.splitAt 4 bytes
      header = B.take 80 (B.drop 4 rest)
      found = case runParse parseWord32be frame' 0 of
        Done m _ -> m
        _ -> 0
      hash = BlockHash (doubleSHA256 header)
      judged
        | B.length bytes < firstSize = Left (FirstRecordShort (B.length bytes))
        | found /= magic = Left (MagicDiffers found magic)
        | hash /= genesis = Left (GenesisHashDiffers hash genesis)
        | otherwise = Right ()
  pure judged
  where
    -- the magic, the length and the header
    firstSize = 8 + 80

-- | What a 'GenesisMismatch' says, as the end of a sentence about the file.
describeGenesisMismatch :: GenesisMismatch -> String
describeGenesisMismatch = \case
  FirstRecordShort n ->
    printf "it holds %d bytes, fewer than the %d of the frame of a record and a block header" n (8 + 80 :: Int)
  MagicDiffers found expected ->
    printf "its first record starts with the magic %08x, where a node of this network writes %08x" found expected
  GenesisHashDiffers found expected ->
    unwords
      [ "its first block is",
        T.unpack (blockHashToHex found) <> ",",
        "and the genesis block of this network is",
        T.unpack (blockHashToHex expected)
      ]

-------------------------------------------------------------------------------
-- Reading one record
-------------------------------------------------------------------------------

-- | The block at a place, decoded, if its bytes are all there, decode
-- whole, and its header has the hash expected (a block the node is still
-- writing fails this, and is read again later).
readBlock :: (Monad m, KnownChain n) => XorKey -> File m -> Place -> BlockHash -> m (Either String (Block n))
readBlock key file place expected = do
  bytes <- unmask key place.offset <$> file.range place.offset place.size
  return $ do
    when (B.length bytes /= place.size) (Left "the block is not whole in the file")
    b <- decode bytes
    unless (headerHash b.header == expected) (Left "the block in the file is not the one expected")
    return b

-- | The undo data of the record at a place, checked against the hash of
-- the parent of its block ('checkUndo').
readUndo :: (Monad m) => XorKey -> File m -> Place -> BlockHash -> m (Either String ByteString)
readUndo key file place parent = do
  bytes <- unmask key place.offset <$> file.range place.offset (place.size + checksumSize)
  return $
    if B.length bytes /= place.size + checksumSize
      then Left "the undo record is not whole in the file"
      else checkUndo parent bytes

-------------------------------------------------------------------------------
-- Undo data
-------------------------------------------------------------------------------

-- | Bytes of the checksum that follows the undo data of a record.
checksumSize :: Int
checksumSize = 32

-- | The checksum of undo data: double SHA-256 of the hash of the parent of
-- its block, in the order of a header, followed by the undo data.
undoChecksum :: BlockHash -> ByteString -> Hash256
undoChecksum parent undo = doubleSHA256 (encode parent <> undo)

-- | The undo data of a record (undo data then its 32 bytes of checksum), if
-- the checksum is right for this parent. Every reader of an undo record
-- goes through this: it is what finds a record paired with a block of
-- another parent, or damaged, or not yet written whole.
checkUndo :: BlockHash -> ByteString -> Either String ByteString
checkUndo parent record
  | B.length record <= checksumSize = Left "the undo record is shorter than its checksum"
  | encode (undoChecksum parent undo) == checksum = Right undo
  | otherwise = Left "the checksum of the undo record is wrong"
  where
    (undo, checksum) = B.splitAt (B.length record - checksumSize) record

-- | Why undo data cannot be read.
data UndoError
  = -- | the undo data does not decode: what was wrong
    BadUndoData !String
  deriving (Eq, Show)

-- | The coins that a block spends, from its undo data without the
-- checksum: one list for each transaction but the coinbase, one coin for
-- each input, as the node reads them (@CBlockUndo@). A coin read without a
-- height (pre-0.15) has height 0 and coinbase flag 0, as in the node.
decodeUndo :: Network n -> ByteString -> Either UndoError [[Utxo]]
decodeUndo net = whole (listOf (listOf (undoCoin net)))

-- | The coins that one transaction of a block spends, from the bytes of
-- its list in the undo data: what starts at one of 'undoListOffsets' and
-- ends at the next, or at the end of the undo data. They are read as
-- 'decodeUndo' reads them, and must be all of the bytes.
decodeUndoCoins :: Network n -> ByteString -> Either UndoError [Utxo]
decodeUndoCoins net = whole (listOf (undoCoin net))

-- | The list of coins of one transaction, as 'decodeUndoCoins' reads it,
-- for a reader that takes the undo data a piece at a time: it stops where
-- the list ends, and says how many bytes it needs when the piece ends
-- first ('Haskoin.Store.NodeFiles.Compress.Short').
undoCoins :: Network n -> Parse [Utxo]
undoCoins net = listOf (undoCoin net)

-- | Where the list of coins of each transaction but the coinbase starts in
-- the undo data of a block, in bytes from the start of the undo data: one
-- offset for each transaction from the second, in their order. The coins
-- are read as 'decodeUndo' reads them, so that bytes that it refuses are
-- refused here too.
--
-- The store keeps these offsets for each block that it imports, so that
-- the coins of one transaction are a read of their own bytes, and not of
-- the whole undo record ("Haskoin.Store.Database.Bodies").
undoListOffsets :: Network n -> ByteString -> Either UndoError [Int]
undoListOffsets net = whole $ do
  n <- parseCompactSize
  replicateM (fromIntegral n) (parsePosition <* listOf (undoCoin net))

-- | Run a parse of undo data that must take all of its bytes.
whole :: Parse a -> ByteString -> Either UndoError a
whole parse bytes = case runParse parse bytes 0 of
  Done a n
    | n == B.length bytes -> Right a
    | otherwise -> Left (BadUndoData (show (B.length bytes - n) <> " bytes follow the undo data"))
  Short _ -> Left (BadUndoData "the undo data ends early")
  Bad e -> Left (BadUndoData e)

-- | A coin of undo data, as the node reads it ('decodeUndo').
undoCoin :: Network n -> Parse Utxo
undoCoin net = do
  raw <- parseUndoCoin cash
  return (rawCoinUtxo raw.code raw.amount (longScript raw.script))
  where
    cash = net.chain == BitcoinCash
    -- Bitcoin Cash Node keeps the prefix and replaces a locking script
    -- over 10,000 bytes with OP_RETURN; Bitcoin Core did so in the parser
    longScript s
      | cash = case splitTokenData s of
          Right (_, real)
            | B.length real > maxScriptSize -> B.take (B.length s - B.length real) s <> B.singleton 0x6a
          Left _
            | B.length s > maxScriptSize -> B.singleton 0x6a
          _ -> s
      | otherwise = s

-- | A list that starts with its length as a compact size. The count is at
-- most 0x02000000 ('parseCompactSize'), and each item takes a byte at
-- least, so a count larger than the bytes fails early.
listOf :: Parse a -> Parse [a]
listOf item = parseCompactSize >>= \n -> replicateM (fromIntegral n) item
