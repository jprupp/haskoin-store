{-# LANGUAGE CApiFFI #-}

-- |
-- Module      : Haskoin.Store.Database.Rocks.TxSlots
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The file @txs.dat@ in the folder of the database: one record of
-- 'recordBytes' bytes for each transaction of each block that the store
-- ever connected, a /slot/. A record holds where the transaction starts in
-- the record of its block in the node's files (4 bytes, most significant
-- first), where its coins start in the undo record of the block (4, the
-- same), and its id (32). The head of a block names the slot of its first
-- transaction ('Haskoin.Store.BlockHead.BlockHead', @slot@), and the slots
-- of a block follow each other, in its order.
--
-- A read of a transaction by its place in the chain is a read of two
-- records here (its own, and the next, where it ends), and the id of the
-- transaction at a place is a read of one: one read of a file that the
-- page cache holds, in place of a read of a key of RocksDB each.
--
-- = Why a file, and why it never changes
--
-- The records are numbered, of one size, and written once, at the end:
-- what a file does well, with no index, no compaction and no cache of its
-- own. A connected block is given fresh slots, after every other; a slot
-- is never written again, not even when its block leaves the main chain
-- or comes back to it (it is given fresh slots then). So a view of the
-- database ("Haskoin.Store.Database.Views") reads the same records as long
-- as it lives: its blocks name slots that nothing writes again, and the
-- slots that a newer batch writes are past those of every block that the
-- view knows.
--
-- = The order of a write
--
-- A batch of the writer ("Haskoin.Store.Database.Rocks.Writer") writes the
-- records of the blocks that it connects past the end of the file, has
-- the system put them on the drive, and only then writes its batch of
-- RocksDB, which names them. The end in memory moves past the records
-- before that batch, so no exception leaves a committed batch with the end
-- behind its slots. A crash in between leaves records past the end of
-- what the database names: the start counts them in the end, so they are
-- skipped, never written again, and nothing reads them. A failure inside
-- the process before the end moves (or a record cut short by a crash, past
-- the last whole one) leaves them to the next batch, which writes them
-- again; nothing names them. There is no key for the end: it is the size
-- of the file, read at the start ('openTxSlots').
module Haskoin.Store.Database.Rocks.TxSlots
  ( TxSlots,
    slotsFile,
    openTxSlots,
    closeTxSlots,
    slotsEnd,
    setSlotsEnd,
    recordBytes,
    encodeRecords,
    readRecords,
    writeRecords,
    syncSlots,
    recordPlace,
    recordId,
    noPlace,
  )
where

import Control.Monad (when)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe qualified as BU
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Word (Word32, Word64)
import Foreign.C.Error (throwErrnoIfMinus1Retry, throwErrnoIfMinus1Retry_)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin (TxHash)
import Haskoin.Store.BlockFiles (preadBytes)
import Haskoin.Store.Database.Small (decodeSmall, encodeSmall)
import System.FilePath ((</>))
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (COff (..), CSsize (..), Fd (..))

-- | The file of the slots of a database, open, and the number of records
-- that it holds: those that the database may name.
data TxSlots = TxSlots
  { fd :: !Fd,
    -- | the slots written, for the writer to give the next ones
    end :: !(IORef Word64)
  }

-- | The path of the file in the folder of a database.
slotsFile :: FilePath -> FilePath
slotsFile dir = dir </> "txs.dat"

-- | Bytes of a record: two offsets of 4 bytes, and an id of 32.
recordBytes :: Int
recordBytes = 40

-- | Open the file of the slots of a database, made empty if there is none.
-- Its end is its size in whole records: a record cut short by a crash
-- is past what the database names, and is written again.
openTxSlots :: FilePath -> IO TxSlots
openTxSlots path = do
  fd <- openFd path ReadWrite defaultFileFlags {creat = Just 0o644}
  size <- fromIntegral . fileSize <$> getFdStatus fd
  end <- newIORef (size `div` fromIntegral recordBytes)
  return TxSlots {fd, end}

-- | Close the file.
closeTxSlots :: TxSlots -> IO ()
closeTxSlots s = closeFd s.fd

-- | The first slot past those written.
slotsEnd :: TxSlots -> IO Word64
slotsEnd s = readIORef s.end

-- | Note that the slots up to one are written: after the writer has put
-- the records of a batch on the drive, before its batch of RocksDB.
setSlotsEnd :: TxSlots -> Word64 -> IO ()
setSlotsEnd s = writeIORef s.end

-- | The place given to a transaction whose block has no place in the
-- node's files: all ones in both offsets. No read of a body asks for it,
-- since the block has no place to read from.
noPlace :: (Word32, Word32)
noPlace = (maxBound, maxBound)

-- | The records of transactions in order: their places and their ids.
encodeRecords :: [((Word32, Word32), TxHash)] -> ByteString
encodeRecords rs =
  BL.toStrict . BB.toLazyByteString $
    mconcat [BB.word32BE b <> BB.word32BE u <> BB.byteString (encodeSmall h) | ((b, u), h) <- rs]

-- | So many records from a slot: fewer if the file ends before.
readRecords :: TxSlots -> Word64 -> Int -> IO ByteString
readRecords s slot n = preadBytes s.fd (fromIntegral slot * recordBytes) (n * recordBytes) (\_ _ -> pure ())

-- | The place of the record at an index of bytes read by 'readRecords':
-- the offset of the transaction in its block and of its coins in the undo
-- data. 'Nothing' past the bytes, and for 'noPlace'.
recordPlace :: ByteString -> Int -> Maybe (Word32, Word32)
recordPlace bytes i
  | i < 0 || o + recordBytes > B.length bytes = Nothing
  | place == noPlace = Nothing
  | otherwise = Just place
  where
    o = i * recordBytes
    place = (word32 bytes o, word32 bytes (o + 4))

-- | The id in the record at an index of bytes read by 'readRecords'.
-- 'Nothing' past the bytes.
recordId :: ByteString -> Int -> Maybe TxHash
recordId bytes i
  | i < 0 || o + recordBytes > B.length bytes = Nothing
  | otherwise = either (const Nothing) Just (decodeSmall (BU.unsafeTake 32 (BU.unsafeDrop (o + 8) bytes)))
  where
    o = i * recordBytes

-- | Write records from a slot, all of them.
writeRecords :: TxSlots -> Word64 -> ByteString -> IO ()
writeRecords s slot bytes = BU.unsafeUseAsCStringLen bytes $ \(p, n) -> go (castPtr p) n (fromIntegral slot * recordBytes)
  where
    Fd fd = s.fd
    go :: Ptr () -> Int -> Int -> IO ()
    go p n at = when (n > 0) $ do
      w <- fromIntegral <$> throwErrnoIfMinus1Retry "pwrite" (c_pwrite fd p (fromIntegral n) (fromIntegral at))
      go (p `plusPtr` w) (n - w) (at + w)

-- | Have the system put the records written on the drive.
syncSlots :: TxSlots -> IO ()
syncSlots s = throwErrnoIfMinus1Retry_ "fdatasync" (c_fdatasync fd)
  where
    Fd fd = s.fd

word32 :: ByteString -> Int -> Word32
word32 c o =
  (b 0 `shiftL` 24) .|. (b 1 `shiftL` 16) .|. (b 2 `shiftL` 8) .|. b 3
  where
    b i = fromIntegral (BU.unsafeIndex c (o + i))
{-# INLINE word32 #-}

foreign import capi safe "unistd.h pwrite"
  c_pwrite :: CInt -> Ptr () -> CSize -> COff -> IO CSsize

foreign import capi safe "unistd.h fdatasync"
  c_fdatasync :: CInt -> IO CInt
