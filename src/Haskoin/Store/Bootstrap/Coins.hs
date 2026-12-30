-- |
-- Module      : Haskoin.Store.Bootstrap.Coins
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The coins of a bootstrap: the outputs that no block up to the end height
-- spends, read from the block files, counted with their amounts, and
-- written as the table files of the families @unspent@ and @addr-out@
-- (@docs\/bootstrap.md@).
--
-- = Where the coins come from
--
-- The join of spends and outputs ("Haskoin.Store.Settled.Build.Spenders")
-- leaves one bit for each output of the chain: set when nothing spends it.
-- 'extractCoins' reads the block files once more, one task for each file,
-- on every core, in no order. For a block it reads the places of its
-- transactions from @txs.dat@ and gives them, with the bits, to the coins
-- kernel ("Haskoin.Store.Settled.Kernel.Coins"). A transaction with no
-- unspent output, nine in ten on a main network, is stepped over there
-- with no decoding. One with an unspent output is read, its id is hashed
-- with those of its neighbours, and each of those outputs
-- becomes a coin: its outpoint, amount, script, the height of its block
-- and the position of its transaction there (0 is a coinbase).
--
-- = How the files are read
--
-- A block file is read whole, by a thread that does nothing else, into
-- memory outside the heap of the runtime, ahead of the task that works on
-- it, and unmasked where it is, a piece at a time as it is read
-- (@loadedAhead@, 'Haskoin.Store.Settled.Build.Drive.readStartWith').
-- Reading each file inside its task with 'Data.ByteString.readFile' would
-- stall the step: such a read is one call of the system that the runtime
-- cannot interrupt, so the next collection waits for it, and every core
-- with the collection.
--
-- = Which outputs are coins
--
-- Those of the set of a node, so that their count and their amount are
-- what the node answers to @gettxoutsetinfo@:
--
-- * not an output that can never be spent: a script that starts with
--   @OP_RETURN@ or is over 10,000 bytes (@CScript::IsUnspendable@; on
--   Bitcoin Cash, the script after the token prefix);
-- * nothing of the first block, whose coinbase no node holds;
-- * not the coinbases of blocks 91722 and 91812 of Bitcoin, which two later
--   coinbases with the same ids replaced ('isBip30Unspendable').
--
-- = The files, and the tables
--
-- A coin is written to one of a few hundred bucket files, by the first
-- bytes of its transaction id, so that the buckets are even and in the
-- order of the keys of the database. A record is the 36 bytes of its key
-- (the id, then the index with its most significant byte first), the height
-- and the position (4 bytes each), the amount (8), the length of the script
-- (4), all with the most significant byte first, and the script.
--
-- 'coinTables' reads a bucket whole, sorts it by key and writes it as one
-- table file of @unspent@, several buckets at once, each from start to
-- end. Each coin with an address also goes, as a row of @addr-out@ (the
-- address, the place of the transaction and the outpoint, then the amount
-- and the script, as the import writes it), to one of the buckets of the
-- addresses, by the route of its address, which keeps their order; each
-- of those buckets is then sorted and written as a table file of
-- @addr-out@. The files of a family share no key, so the database takes
-- each to its last level, with no log, no memtable and no compaction
-- ("Haskoin.Store.Bootstrap"). The tables are written only after the
-- count and the amount of the coins are checked: a bootstrap whose coins
-- differ from the node's writes nothing.
module Haskoin.Store.Bootstrap.Coins
  ( -- * Extracting
    Extracted (..),
    isBip30Unspendable,
    coinRecordBytes,
    unspentValBytes,
    addrOutRowBytes,
    bucketsFor,
    loadAtOnce,
    extractCoins,

    -- * The table files
    CoinsError (..),
    addrOutMemory,
    coinTables,

    -- * Records
    CoinRecord (..),
    decodeCoins,
    bucketOf,
    isCoin,
  )
where

import Control.Concurrent.Async (concurrently, replicateConcurrently)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, withMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (Exception, bracket, evaluate, finally, throwIO)
import Control.Monad (foldM, forM, forM_, replicateM_, unless, void, when, (>=>))
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (shortByteString, toLazyByteString)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (ShortByteString, toShort)
import Data.ByteString.Short qualified as BS
import Data.ByteString.Unsafe (unsafeIndex, unsafePackCStringLen, unsafeUseAsCStringLen)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Ord (Down (..))
import Data.Serialize (encode)
import Data.Vector qualified as V
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekByteOff, pokeByteOff)
import Haskoin
  ( BlockHash,
    BlockHeight,
    Network (..),
    eitherToMaybe,
    headerHash,
    hexToBlockHash,
    scriptToAddressBS,
  )
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), fileName)
import Haskoin.Store.Bootstrap.Survey (pooled)
import Haskoin.Store.Bootstrap.Table (TableOptions, addrOutTable, tablePut, withTable)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Haskoin.Store.Settled.Build.Drive (Arena, readAt, readStartWith, release, withArena, withFd, withMemory)
import Haskoin.Store.Settled.Build.Tasks (newRoom, withRoom)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount)
import Haskoin.Store.Settled.Kernel.Coins
  ( CoinsRefusal (..),
    UnspentOutput (..),
    outputAt,
    recordCount,
    unspentOutputs,
  )
import Haskoin.Store.Settled.Kernel.Scan (unmask, unmaskInPlace)
import Haskoin.Store.Settled.Kernel.ScanRecords (addressKinds, addressRoute, compactAddress)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import System.Directory (createDirectoryIfMissing, doesFileExist, getFileSize, removeFile, removePathForcibly)
import System.FilePath ((</>))
import System.IO (IOMode (AppendMode), hClose, openBinaryFile)
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | Why the coins could not be read.
data CoinsError
  = -- | the table of blocks has no record for this height
    NoBlockEntry !BlockHeight
  | -- | the transaction at this position of the block of this height does
    -- not decode from where @txs.dat@ says it is: the files of the index
    -- are not those of these block files
    TxUndecoded !BlockHeight !Int !String
  | -- | a bucket file does not hold whole records
    BadBucket !Int
  deriving (Eq, Show)

instance Exception CoinsError

-- | A coin as a bucket file holds it.
data CoinRecord = CoinRecord
  { -- | the 36 bytes of its key in the database, less the first byte: the
    -- id of its transaction, then its index, most significant byte first
    key :: !ByteString,
    height :: !Word32,
    -- | the position of its transaction in its block: 0 for a coinbase
    position :: !Word32,
    value :: !Word64,
    script :: !ByteString
  }
  deriving (Eq, Show)

-- | The coins of the bytes of a bucket file, or 'Nothing' when the bytes
-- end inside a record.
decodeCoins :: ByteString -> Maybe [CoinRecord]
decodeCoins = go []
  where
    go found bytes
      | B.null bytes = Just (reverse found)
      | B.length bytes < 56 = Nothing
      | B.length bytes < 56 + size = Nothing
      | otherwise =
          go
            ( CoinRecord
                { key = B.take 36 bytes,
                  height = be32 36,
                  position = be32 40,
                  value = fromIntegral (be32 44) `shiftL` 32 .|. fromIntegral (be32 48),
                  script = B.take size (B.drop 56 bytes)
                }
                : found
            )
            (B.drop (56 + size) bytes)
      where
        size = fromIntegral (be32 52)
        be32 :: Int -> Word32
        be32 at = foldl (\n i -> n `shiftL` 8 .|. fromIntegral (unsafeIndex bytes (at + i))) 0 [0 .. 3]

-- | Counts the coin records of the bytes of a bucket file, or 'Nothing'
-- when the bytes end inside a record.
countCoins :: ByteString -> Maybe Int
countCoins bytes = go 0 0
  where
    len = B.length bytes
    go !n !at
      | at == len = Just n
      | len - at < 56 = Nothing
      | size > len - at - 56 = Nothing
      | otherwise = go (n + 1) (at + 56 + size)
      where
        size = fromIntegral (be32At bytes (at + 52))

-- | The single coin record that starts at a place of a bucket file, or
-- 'Nothing' when the bytes end inside it.
decodeCoinAt :: ByteString -> Int -> Maybe CoinRecord
decodeCoinAt bytes place
  | place < 0 || B.length bytes - place < 56 = Nothing
  | size > B.length bytes - place - 56 = Nothing
  | otherwise =
      Just
        CoinRecord
          { key = B.take 36 (B.drop place bytes),
            height = be32At bytes (place + 36),
            position = be32At bytes (place + 40),
            value = fromIntegral (be32At bytes (place + 44)) `shiftL` 32 .|. fromIntegral (be32At bytes (place + 48)),
            script = B.take size (B.drop (place + 56) bytes)
          }
  where
    size = fromIntegral (be32At bytes (place + 52))

-- | Writes the 40-byte sort entries (36-byte key and 4-byte offset, most
-- significant first) of a validated coin bucket into a C buffer.
fillCoinEntries :: ByteString -> Ptr Word8 -> IO ()
fillCoinEntries bytes out =
  unsafeUseAsCStringLen bytes $ \(src, len) ->
    let go !at !dst
          | at >= len = pure ()
          | otherwise = do
              copyBytes dst (castPtr src `plusPtr` at) 36
              _ <- pokeBig 4 (fromIntegral at) (dst `plusPtr` 36)
              let size = fromIntegral (be32At bytes (at + 52))
              go (at + 56 + size) (dst `plusPtr` 40)
     in go 0 out

-- | Four bytes from a pointer as a number, most significant first.
peekBe32 :: Ptr Word8 -> IO Word32
peekBe32 ptr = do
  b0 <- peekByteOff ptr 0 :: IO Word8
  b1 <- peekByteOff ptr 1 :: IO Word8
  b2 <- peekByteOff ptr 2 :: IO Word8
  b3 <- peekByteOff ptr 3 :: IO Word8
  pure $
    fromIntegral b0 `shiftL` 24
      .|. fromIntegral b1 `shiftL` 16
      .|. fromIntegral b2 `shiftL` 8
      .|. fromIntegral b3

-- | Four bytes as a number, most significant first; 0 past the end.
be32At :: ByteString -> Int -> Word32
be32At bytes at
  | at < 0 || at + 4 > B.length bytes = 0
  | otherwise = foldl (\n i -> n `shiftL` 8 .|. fromIntegral (unsafeIndex bytes (at + i))) 0 [0 .. 3]

-- | The bucket of a key among so many: by its first two bytes, so that the
-- buckets are in the order of the keys.
bucketOf :: Int -> ByteString -> Int
bucketOf buckets key
  | B.length key < 2 = 0
  | otherwise = (first * buckets) `shiftR` 16
  where
    first = fromIntegral (unsafeIndex key 0) `shiftL` 8 .|. fromIntegral (unsafeIndex key 1)

-- | How many buckets for this many unspent outputs: about 400,000 coins
-- each, 40 MB of records, and no more than 4,096 files.
bucketsFor :: Int -> Int
bucketsFor unspent = max 1 (min 4096 (unspent `div` 400000 + 1))

-- | How many buckets 'coinTables' sorts and writes at once in this many
-- bytes, on this many cores: a bucket of 40 MB of records is ten times
-- that as values. 512 MiB each.
loadAtOnce :: Int -> Int -> Int
loadAtOnce cores memory = max 1 (min cores (memory `div` (512 * 1024 * 1024)))

-- | The folder of the bucket files, under the folder of the temporary
-- files.
coinsFolder :: FilePath -> FilePath
coinsFolder build = build </> "coins"

bucketPath :: FilePath -> Int -> FilePath
bucketPath build = (coinsFolder build </>) . printf "%04d"

-- | The two blocks of the main chain whose coinbases later coinbases
-- repeated, and which are therefore not in the set of the node
-- (@IsBIP30Unspendable@ of @validation.cpp@ of both nodes): 91722 and
-- 91812. Bitcoin Cash shares them.
isBip30Unspendable :: BlockHeight -> BlockHash -> Bool
isBip30Unspendable height hash =
  (height == 91722 && is "00000000000271a2dc26e7667f8419f2e15416dc6955e5a6c6cdf3f2574dd08e")
    || (height == 91812 && is "00000000000af0aed4792b1acee3d966af36cf5def14935db8de83d6f9306f2f")
  where
    is t = Just hash == hexToBlockHash t

-- | A byte string of this size, filled by a writer that is given where it
-- starts and gives where it ends.
--
-- A builder starts a buffer of 4 kB, a large object for the runtime, and a
-- list of bytes takes a hundred bytes of heap for each byte. The writers
-- below put each byte where it goes instead.
filled :: Int -> (Ptr Word8 -> IO (Ptr Word8)) -> ByteString
filled size write = BI.unsafeCreate size (void . write)

-- | Writes bytes, and gives where the next ones go.
pokeBytes :: ByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeBytes bytes to =
  unsafeUseAsCStringLen bytes $ \(from, size) -> do
    copyBytes to (castPtr from) size
    pure (to `plusPtr` size)

-- | Writes so many bytes of a number, most significant first.
pokeBig :: Int -> Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeBig width n to = go 0
  where
    go i
      | i >= width = pure (to `plusPtr` width)
      | otherwise = pokeByteOff to i (fromIntegral (n `shiftR` (8 * (width - 1 - i))) :: Word8) >> go (i + 1)

-- | The key of a coin: the id of its transaction and the index of its
-- output, in 4 bytes, the most significant first.
coinKey :: ByteString -> Word32 -> ByteString
coinKey txid index = filled (B.length txid + 4) (pokeBytes txid >=> pokeBig 4 (fromIntegral index))

-- | The bytes of a coin in a bucket file.
coinRecordBytes :: CoinRecord -> ByteString
coinRecordBytes c =
  filled (B.length c.key + 20 + B.length c.script) $
    pokeBytes c.key
      >=> pokeBig 4 (fromIntegral c.height)
      >=> pokeBig 4 (fromIntegral c.position)
      >=> pokeBig 8 c.value
      >=> pokeBig 4 (fromIntegral (B.length c.script))
      >=> pokeBytes c.script

-- | The value of a coin in the database: the bytes of @S.encode@ of its
-- @UnspentVal@ ("Haskoin.Store.Database.Types"), written with no builder,
-- for the reason of @filled@.
-- The block reference is a tag of 1 and the height and the position each
-- subtracted from the largest 'Word32'; then the amount in 8 bytes and the
-- script with its length in 8 bytes, the most significant byte first.
unspentValBytes :: CoinRecord -> ByteString
unspentValBytes c =
  filled (25 + B.length c.script) $
    pokeBig 1 0x01
      >=> pokeBig 4 (fromIntegral (maxBound - c.height))
      >=> pokeBig 4 (fromIntegral (maxBound - c.position))
      >=> pokeBig 8 c.value
      >=> pokeBig 8 (fromIntegral (B.length c.script))
      >=> pokeBytes c.script

-- | The row of @addr-out@ of a coin, from the bytes of its address, as a
-- bucket of the addresses holds it: the size of the key in 4 bytes, the
-- key, the size of the value in 4 bytes, the value, both sizes most
-- significant first. The key and the value are those of
-- @AddrOutKey address (BlockRef height position) outpoint@ and
-- @OutVal amount script@ ("Haskoin.Store.Database.Types"), made at their
-- size: each @encode@ starts a buffer of 4 kB, which the runtime takes
-- under one lock for every core, and three of them for each of millions
-- of coins took most of the step (see 'unspentValBytes'). A property
-- checks the bytes against the encoders.
addrOutRowBytes :: ByteString -> CoinRecord -> ByteString
addrOutRowBytes address c =
  filled (4 + keySize + 4 + valueSize) $
    pokeBig 4 (fromIntegral keySize)
      >=> pokeBig 1 0x06
      >=> pokeBytes address
      >=> pokeBig 1 0x01
      >=> pokeBig 4 (fromIntegral (maxBound - c.height))
      >=> pokeBig 4 (fromIntegral (maxBound - c.position))
      -- the outpoint as haskoin-core writes it: the id as it is in the
      -- key of the coin, and the index least significant first
      >=> pokeBytes (B.take 32 c.key)
      >=> pokeBytes (B.reverse (B.take 4 (B.drop 32 c.key)))
      >=> pokeBig 4 (fromIntegral valueSize)
      >=> pokeBig 8 c.value
      >=> pokeBig 8 (fromIntegral (B.length c.script))
      >=> pokeBytes c.script
  where
    keySize = 1 + B.length address + 9 + 36
    valueSize = 16 + B.length c.script

-- | What an extraction found.
data Extracted = Extracted
  { coins :: !Int,
    -- | the sum of their amounts, in satoshis
    amount :: !Integer,
    -- | the bytes of the bucket files
    written :: !Integer,
    -- | the bytes of the block files read
    readBytes :: !Integer
  }

-- | Reads the coins of the chain of a table of blocks from the block files
-- into bucket files: see the head of the module. It
-- starts from nothing: what an extraction that stopped left is removed.
-- The action is told how many block files are done, of how many. Throws a
-- @CoinsError@, or the 'IOError' of a file.
extractCoins ::
  -- | tasks at once
  Int ->
  -- | the block files, which are those of the places of the table
  BlockReader ->
  Blocks ->
  -- | @txs.dat@
  FilePath ->
  -- | the bits of the unspent outputs, whole
  ByteString ->
  -- | the folder of the temporary files
  FilePath ->
  -- | the count of bucket files
  Int ->
  (Int -> Int -> IO ()) ->
  IO Extracted
extractCoins atOnce node blocks txsPath bits build buckets report = do
  removePathForcibly (coinsFolder build)
  createDirectoryIfMissing True (coinsFolder build)
  locks <- IntMap.fromList <$> mapM (\b -> (,) b <$> newMVar ()) [0 .. buckets - 1]
  entries <- mapM entryAt [0 .. blockCount blocks - 1]
  -- Each list is built last first and turned once: appending each block
  -- to the end of its file's list is quadratic
  let byFile =
        IntMap.toList . IntMap.map reverse $
          IntMap.fromListWith (<>) [(e.block.file, [(h, e)]) | (h, e) <- entries]
  done <- newIORef (0 :: Int)
  let masked = B.any (/= 0) (unmask node.key 0 (B.replicate 8 0))
      -- A block file whole, in memory of the arena, unmasked where it is:
      -- each piece as soon as it is read, in the caches of the processor
      -- ('readStartWith')
      load arena (file, _) =
        readStartWith unmaskPiece arena (node.path </> fileName BlockFile file) maxBound
      unmaskPiece piece offset size = when masked (unmaskInPlace node.key offset piece size)
  parts <- loadedAhead atOnce load byFile $ \(_, inFile) bytes -> do
    !part <- fileCoins node txsPath bits build buckets locks inFile bytes
    count <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
    report count (length byFile)
    pure part
  let merge a b =
        pure
          Extracted
            { coins = a.coins + b.coins,
              amount = a.amount + b.amount,
              written = a.written + b.written,
              readBytes = a.readBytes + b.readBytes
            }
  foldM merge (Extracted 0 0 0 0) parts
  where
    entryAt :: Int -> IO (BlockHeight, BlockEntry)
    entryAt h =
      let height = fromIntegral h
       in maybe (throwIO (NoBlockEntry height)) (pure . (,) height) (blockAt blocks height)

-- | What a task keeps while it reads a file.
data Part = Part
  { coins :: !Int,
    amount :: !Integer,
    -- | the records of each bucket, the last first
    pending :: !(IntMap [ShortByteString])
  }

-- | Runs a task on each item with the bytes that a loader read for it,
-- so many tasks at once, and gives their results, in no order.
--
-- The loads run on threads of their own, as many as the tasks, ahead of
-- the tasks: a task never waits for the drive while a core is free, and
-- a read never holds a task. At most twice as many loads as tasks are in
-- memory at once, those being worked on included. The bytes are memory of
-- an arena, freed when their task ends, however it ends: a task must
-- keep no slice of them, so it evaluates what it gives.
loadedAhead :: Int -> (Arena -> a -> IO (Ptr Word8, Int)) -> [a] -> (a -> ByteString -> IO b) -> IO [b]
loadedAhead atOnce load items task = withArena $ \arena -> do
  waiting <- newIORef items
  ready <- newChan
  room <- newQSem (2 * tasks)
  let next = atomicModifyIORef' waiting (\case [] -> ([], Nothing); item : rest -> (rest, Just item))
      loader =
        next >>= \case
          Nothing -> pure ()
          Just item -> do
            waitQSem room
            loaded <- load arena item
            writeChan ready (Just (item, loaded))
            loader
      loaders = do
        _ <- replicateConcurrently tasks loader
        replicateM_ tasks (writeChan ready Nothing)
      worker done =
        readChan ready >>= \case
          Nothing -> pure done
          Just (item, (memory, size)) -> do
            result <-
              (unsafePackCStringLen (castPtr memory, size) >>= task item >>= evaluate)
                `finally` (release arena memory >> signalQSem room)
            worker (result : done)
  concat . snd <$> concurrently loaders (replicateConcurrently tasks (worker []))
  where
    tasks = max 1 atOnce

-- | The coins of the blocks of one block file, from its bytes, unmasked.
fileCoins ::
  BlockReader ->
  FilePath ->
  ByteString ->
  FilePath ->
  Int ->
  IntMap (MVar ()) ->
  [(BlockHeight, BlockEntry)] ->
  ByteString ->
  IO Extracted
fileCoins node txsPath bits build buckets locks entries bytes = do
  -- The places of the transactions of each block, through a descriptor
  -- and into memory that is taken once: see 'loadedAhead' for why not
  -- through a handle
  let most = maximum (0 : [8 * fromIntegral entry.txCount | (_, entry) <- entries])
  part <- withFd txsPath ReadOnly $ \txs -> withMemory most $ \memory ->
    let block acc (height, entry) = do
          let size = 8 * fromIntegral entry.txCount
          readAt txsPath txs (8 * fromIntegral entry.firstTx) memory size
          places <- unsafePackCStringLen (castPtr memory, size)
          let raw = B.take entry.block.size (B.drop entry.block.offset bytes)
          either throwIO evaluate (blockCoins node.network bits buckets height entry places raw acc)
     in foldM block (Part 0 0 IntMap.empty) entries
  written <- foldM (flush part.pending) 0 (IntMap.toList part.pending)
  -- Evaluated now: a result left for later would read the bytes of the
  -- block file, through their count, after they are freed
  evaluate
    Extracted
      { coins = part.coins,
        amount = part.amount,
        written,
        readBytes = fromIntegral (B.length bytes)
      }
  where
    flush _ total (bucket, records) = do
      let chunk = BL.toStrict (toLazyByteString (foldMap shortByteString (reverse records)))
      forM_ (IntMap.lookup bucket locks) $ \lock ->
        withMVar lock (\() -> B.appendFile (bucketPath build bucket) chunk)
      pure (total + fromIntegral (B.length chunk))

-- | The coins of one block, added to what a task has: pure, so that a test
-- can give it a block by hand.
blockCoins ::
  Network ->
  -- | the bits of the unspent outputs
  ByteString ->
  Int ->
  BlockHeight ->
  BlockEntry ->
  -- | the records of the transactions of the block in @txs.dat@
  ByteString ->
  -- | the bytes of the block
  ByteString ->
  Part ->
  Either CoinsError Part
blockCoins net bits buckets height entry places raw start
  | B.length places < 8 * count = Left (TxUndecoded height 0 "the file of transactions is cut")
  | otherwise = case unspentOutputs raw (B.take (8 * count) places) entry.outputCount bits entry.firstOutput of
      Left (i, why) -> Left (TxUndecoded height i (refusal why))
      Right records ->
        Right $! foldl' (\part n -> coin part (outputAt records n)) start [0 .. recordCount records - 1]
  where
    count = fromIntegral entry.txCount :: Int
    replaced = isBip30Unspendable height (blockHashOf entry)
    refusal = \case
      NoTransaction -> "the bytes are no transaction"
      BadPlace -> "its place is not in the block"
      OutputsDiffer -> "it has not the outputs that the file of transactions says"
      BadCall -> "the block or its places cannot be given to the kernel"
    -- An unspent output is a coin when it can be spent, is not of the
    -- first block, whose coinbase no node holds, and is not of a coinbase
    -- that a later one replaced.
    coin :: Part -> UnspentOutput -> Part
    coin !part out
      | height == 0 || (out.tx == 0 && replaced) || not (isCoin net script) = part
      | otherwise = emit part
      where
        script = B.take out.scriptSize (B.drop out.scriptAt raw)
        emit :: Part -> Part
        emit before =
          let key = coinKey out.txid out.index
              record =
                CoinRecord
                  { key,
                    height,
                    position = out.tx,
                    value = out.value,
                    script
                  }
              -- The bytes now, so that the block is not kept alive; with
              -- no builder, whose first buffer is a large object for the
              -- runtime, allocated under a lock that every core shares;
              -- and as bytes that the collector can move, since a small
              -- 'ByteString' that is kept pins 4 kB of the heap.
              !bytes = toShort (coinRecordBytes record)
           in Part
                { coins = before.coins + 1,
                  amount = before.amount + toInteger out.value,
                  pending = IntMap.insertWith (<>) (bucketOf buckets key) [bytes] before.pending
                }

-- | The hash of the block of a record of the table.
blockHashOf :: BlockEntry -> BlockHash
blockHashOf entry = headerHash entry.header

-- | The bytes of buffered @addr-out@ rows that one worker of 'coinTables'
-- holds before flushing them to their bucket files: 16 MiB of movable
-- 'ShortByteString's, so a bucket of coins never retains pinned strings
-- or lazy thunks across the whole file.
addrOutFlushBytes :: Int
addrOutFlushBytes = 16 * 1024 * 1024

-- | The memory, in bytes, that sorting and writing an @addr-out@ bucket
-- file of this size holds in C: the file buffer, its 16-byte row
-- descriptors (at most half the file for real rows), and 16 MiB for the
-- RocksDB table writer.
addrOutMemory :: Int -> Int
addrOutMemory size
  | size <= 0 = 0
  | otherwise = size + size `div` 2 + 16 * 1024 * 1024

-- | The table files of the coins, in the family @unspent@, and of the
-- unspent outputs of each address, in the family @addr-out@, from the
-- bucket files of the coins: several buckets at once, each sorted by key
-- into a table file, as the import writes the rows
-- ("Haskoin.Store.Logic"). An address row goes to a bucket of the
-- addresses by the route of its compact address, which keeps their
-- order ("Haskoin.Store.Settled.Kernel.ScanRecords"); each of those
-- buckets is then read into memory outside GHC's heap, sorted in C and
-- written as a table file ('addrOutTable'), bounded by the memory budget
-- so skewed buckets run fewer at once or alone. The action is told how
-- many buckets of coins are done, of how many. Gives the count of coins,
-- and the table files of each family. Throws a t'CoinsError', a
-- 'Haskoin.Store.Bootstrap.Table.TableError', or the 'IOError' of a file.
coinTables ::
  -- | processors and memory budget in bytes
  (Int, Int) ->
  Network ->
  -- | the options of the files of @unspent@ and of @addr-out@
  (TableOptions, TableOptions) ->
  -- | the folder of the temporary files
  FilePath ->
  -- | the buckets of the coins, and of the addresses
  (Int, Int) ->
  (Int -> Int -> IO ()) ->
  IO (Int, [FilePath], [FilePath])
coinTables (cores, memory) net (unspentOptions, addressOptions) build (buckets, addressBuckets) report = do
  createDirectoryIfMissing True tables
  done <- newIORef (0 :: Int)
  let unspentAtOnce = loadAtOnce cores memory
  written <-
    bracket
      (V.replicateM addressBuckets (newMVar Nothing))
      closeHandles
      $ \handles ->
        pooled unspentAtOnce [0 .. buckets - 1] $ \bucket -> do
          let coinFile = bucketPath build bucket
          there <- doesFileExist coinFile
          size <- if there then fromIntegral <$> getFileSize coinFile else pure (0 :: Int)
          when (size > fromIntegral (maxBound :: Word32)) $ throwIO (BadBucket bucket)
          let path = tables </> printf "unspent-%04d.sst" bucket
          rows <- withMemory size $ \mem -> do
            when (size > 0) $ withFd coinFile ReadOnly $ \fd -> readAt coinFile fd 0 mem size
            bytes <- if size > 0 then unsafePackCStringLen (castPtr mem, size) else pure B.empty
            recordNum <- maybe (throwIO (BadBucket bucket)) pure (countCoins bytes)
            withMemory (40 * recordNum) $ \entriesPtr -> do
              when (recordNum > 0) $ do
                fillCoinEntries bytes entriesPtr
                sortBuffer (Layout 40 0 36) entriesPtr (40 * recordNum)
                  >>= either (const (throwIO (BadBucket bucket))) pure
              (_, count) <- withTable unspentOptions path $ \table ->
                let go !i !pending !pendingBytes
                      | i >= recordNum = flushPending handles pending
                      | otherwise = do
                          place <- fromIntegral <$> peekBe32 (entriesPtr `plusPtr` (40 * i + 36))
                          c <- maybe (throwIO (BadBucket bucket)) pure (decodeCoinAt bytes place)
                          tablePut table (B.cons 0x09 c.key) (unspentValBytes c)
                          case addressRow c of
                            Nothing -> go (i + 1) pending pendingBytes
                            Just (n, !row) -> do
                              let !pending' = IntMap.insertWith (<>) n [row] pending
                                  !bytes' = pendingBytes + BS.length row
                              if bytes' >= addrOutFlushBytes
                                then flushPending handles pending' >> go (i + 1) IntMap.empty 0
                                else go (i + 1) pending' bytes'
                 in go 0 IntMap.empty 0
              pure count
          when there (removeFile coinFile)
          finished <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
          report finished buckets
          pure (rows, [path | rows > 0])
  addrSizes <- forM [0 .. addressBuckets - 1] $ \n -> do
    let p = addressPath n
    there <- doesFileExist p
    size <- if there then fromIntegral <$> getFileSize p else pure (0 :: Int)
    pure (n, there, size)
  let budget = max 1 memory
      -- Largest buckets first so a skewed bucket runs early instead of
      -- tailing alone at the end.
      ordered = sortOn (\(_, _, s) -> Down s) addrSizes
  room <- newRoom budget
  addrResults <- pooled (max 1 cores) ordered $ \(n, there, size) -> do
    let path = tables </> printf "addr-out-%04d.sst" n
        claim = min budget (addrOutMemory size)
    files <-
      if size == 0
        then pure []
        else withRoom room claim $
          withMemory size $ \mem -> do
            withFd (addressPath n) ReadOnly $ \fd -> readAt (addressPath n) fd 0 mem size
            count <-
              addrOutTable addressOptions path mem size
                >>= maybe (throwIO (BadBucket n)) pure
            pure [path | count > 0]
    when there (removeFile (addressPath n))
    pure (n, files)
  let addressFiles = concat (Map.elems (Map.fromList addrResults))
  pure (sum (map fst written), concatMap snd written, addressFiles)
  where
    tables = coinsFolder build </> "tables"
    addressPath = (coinsFolder build </>) . printf "addresses-%04d"
    kinds = addressKinds net
    closeHandles = V.mapM_ (\var -> modifyMVar_ var (\mh -> mapM_ hClose mh >> pure Nothing))
    flushPending handles pending =
      forM_ (IntMap.toList pending) $ \(n, rows') -> do
        let chunk = BL.toStrict (toLazyByteString (foldMap shortByteString (reverse rows')))
        unless (B.null chunk) $
          modifyMVar_ (handles V.! n) $ \mh -> do
            h <- maybe (openBinaryFile (addressPath n) AppendMode) pure mh
            B.hPut h chunk
            pure (Just h)
    -- the row of @addr-out@ of a coin with an address, with its bucket,
    -- copied to a movable 'ShortByteString' so no small pinned buffer stays
    addressRow c = do
      address <- eitherToMaybe (scriptToAddressBS net c.script)
      compact <- compactAddress kinds c.script
      let route = addressRoute kinds compact
          bucket = fromIntegral ((toInteger route * toInteger addressBuckets) `shiftR` 32)
      pure (bucket, toShort (addrOutRowBytes (encode address) c))
