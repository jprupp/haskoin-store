-- |
-- Module      : Haskoin.Store.Bootstrap.Coins
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The coins of a bootstrap: the outputs that no block up to the end height
-- spends, read from the block files, hashed into the commitment of the
-- nodes, and loaded into the database (@docs\/bootstrap.md@).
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
-- with no decoding and no hash. One with an unspent output is read, its id
-- is hashed with those of its neighbours, and each of those outputs
-- becomes a coin: its outpoint, amount, script, the height of its block
-- and the position of its transaction there (0 is a coinbase).
--
-- = How the files are read
--
-- A block file is read whole, by a thread that does nothing else, into
-- memory outside the heap of the runtime, ahead of the task that works on
-- it, and unmasked where it is, a piece at a time as it is read
-- (@loadedAhead@, 'Haskoin.Store.Settled.Build.Drive.readStartWith'). The
-- first version read each file inside its task with
-- 'Data.ByteString.readFile'. Such a read
-- is one call of the system that the runtime cannot interrupt: the next
-- collection waits for it, and every core with the collection. In the
-- memory of the system a file is read in 30 ms and nobody saw it; from a
-- drive that gave 250 MB a second, each file stopped the whole step for
-- half a second, the files were read one after the other, and the step
-- took 48 minutes of a bootstrap of Bitcoin. The same holds for a long
-- call of a kernel: the hash of the coins of a block goes to its kernel
-- in pieces of 256 coins (@addCoinBytes@).
--
-- The alternative was to write every output of the chain to a file during
-- the scan, 4 billion of them for the 160 million that are left: about
-- 160 GB written at the rate of the slowest part of the machine, against
-- one more read of files that the drive reads six times faster than it
-- writes.
--
-- = Which outputs are coins
--
-- Those of the set of a node, so that the hash is the node's:
--
-- * not an output that can never be spent: a script that starts with
--   @OP_RETURN@ or is over 10,000 bytes (@CScript::IsUnspendable@; on
--   Bitcoin Cash, the script after the token prefix);
-- * nothing of the first block, whose coinbase no node holds;
-- * not the coinbases of blocks 91722 and 91812 of Bitcoin, which two later
--   coinbases with the same ids replaced
--   ('Haskoin.Validation.UtxoHash.isBip30Unspendable').
--
-- = The hash
--
-- Each task hashes its own coins into a multiset hash of its own
-- ('Haskoin.Validation.UtxoHash.addRawCoin': MuHash3072 on Bitcoin, the EC
-- multiset hash on Bitcoin Cash), and the hashes of the tasks combine in
-- any order ('Haskoin.Validation.UtxoHash.unionUtxoHash'). The result is
-- what @gettxoutsetinfo muhash@ or @ecmh@ of a node prints at that height.
--
-- = The files, and the load
--
-- A coin is written to one of a few hundred bucket files, by the first
-- bytes of its transaction id, so that the buckets are even and in the
-- order of the keys of the database. A record is the 36 bytes of its key
-- (the id, then the index with its most significant byte first), the height
-- and the position (4 bytes each), the amount (8), the length of the script
-- (4), all with the most significant byte first, and the script.
--
-- 'loadCoins' reads a bucket whole, sorts it by key and writes it as one
-- table file of RocksDB, several buckets at once, each from start to end.
-- The database then takes the files in as they are: the buckets are in the
-- order of the keys and share none, so each file goes to the last level,
-- with no log, no memtable and no compaction. Written through batches
-- instead, the same coins went through all three, on one thread of the
-- database. Loading is separate from extracting so that nothing is
-- written to the database before the hash is known to be right.
module Haskoin.Store.Bootstrap.Coins
  ( -- * Extracting
    Extracted (..),
    CoinHash,
    encodeCoinHash,
    coinCommitment,
    coinHashBytes,
    coinRecordBytes,
    unspentValBytes,
    Words (..),
    sumsVector,
    coinsFolder,
    bucketsFor,
    extractAtOnce,
    loadAtOnce,
    extractCoins,
    CoinsError (..),

    -- * Loading
    loadCoins,

    -- * Records
    CoinRecord (..),
    encodeCoin,
    decodeCoins,
    coinPlaces,
    bucketOf,
    isCoin,
    rawTx,
  )
where

import Control.Concurrent.Async (concurrently, replicateConcurrently)
import Control.Concurrent.Chan (newChan, readChan, writeChan)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.Exception (Exception, evaluate, finally, throwIO)
import Control.Monad (foldM, forM_, replicateM_, unless, void, when, (>=>))
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, byteString, shortByteString, toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (ShortByteString, toShort)
import Data.Serialize qualified as S
import Data.Text (Text)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeIndex, unsafePackCStringLen, unsafeUseAsCStringLen)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Database.RocksDB (DB, ingestFilesCF, sstPut, withSstFile)
import Haskoin
  ( BlockHash,
    BlockHeight,
    ChainFamily (..),
    Network (..),
    TxHash (..),
    TxOut (..),
    doubleSHA256,
    headerHash,
  )
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.Database.Reader (unspentCF)
import Haskoin.Store.Settled.Build.Drive (Arena, readAt, readStartWith, release, withArena, withFd, withMemory)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount)
import Haskoin.Store.Settled.Kernel.Digest (Sums (..), outputDigest, rangeOf)
import Haskoin.Store.Settled.Kernel.Coins
  ( CoinsRefusal (..),
    UnspentOutput (..),
    outputAt,
    recordCount,
    unspentOutputs,
  )
import Haskoin.Store.Settled.Kernel.Scan (unmask, unmaskInPlace)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortRecords)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder (..), Kind (..), fileName, pooled)
import Haskoin.Validation.NodeFiles (Place (..))
import Haskoin.Crypto.EcMultiset qualified as Ecmh
import Haskoin.Crypto.MuHash qualified as MuHash
import Haskoin.Validation.UtxoHash (UtxoCommitment (..), commitmentToHex, isBip30Unspendable)
import System.Directory (createDirectoryIfMissing, doesFileExist, removePathForcibly)
import System.FilePath ((</>))
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (pokeByteOff)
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

-- | The bytes of a coin in a bucket file.
encodeCoin :: CoinRecord -> Builder
encodeCoin c =
  byteString c.key
    <> word32BE c.height
    <> word32BE c.position
    <> word64BE c.value
    <> word32BE (fromIntegral (B.length c.script))
    <> byteString c.script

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

-- | Where each record of the bytes of a bucket file starts, or 'Nothing'
-- when the bytes end inside a record.
coinPlaces :: ByteString -> Maybe [Int]
coinPlaces bytes = go [] 0
  where
    go found at
      | at == B.length bytes = Just (reverse found)
      | at + 56 > B.length bytes = Nothing
      | at + 56 + size > B.length bytes = Nothing
      | otherwise = go (at : found) (at + 56 + size)
      where
        size = fromIntegral (be32At bytes (at + 52))

-- | The bytes of the record that starts at a place of a bucket file.
recordAt :: ByteString -> Int -> ByteString
recordAt bytes place
  | place + 56 > B.length bytes = B.empty
  | otherwise = B.take (56 + fromIntegral (be32At bytes (place + 52))) (B.drop place bytes)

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

-- | How many tasks of 'extractCoins' fit in this many bytes at once, on
-- this many cores: a task holds its block file, 128 MiB outside the heap,
-- and the file that is loaded ahead for it, and its coins, and what the
-- collector has not freed yet of them. 512 MiB each.
extractAtOnce :: Int -> Int -> Int
extractAtOnce cores memory = max 1 (min cores (memory `div` (512 * 1024 * 1024)))

-- | How many buckets 'loadCoins' sorts and writes at once in this many
-- bytes, on this many cores: a bucket of 40 MB of records is ten times
-- that as values. 512 MiB each.
loadAtOnce :: Int -> Int -> Int
loadAtOnce cores memory = max 1 (min cores (memory `div` (512 * 1024 * 1024)))

-- | Whether an output of this script is a coin of the set of a node: one
-- that can be spent. On Bitcoin Cash the script is looked at after its
-- token prefix, when it has a valid one.
isCoin :: Network -> ByteString -> Bool
isCoin net script = not (B.take 1 locking == B.singleton 0x6a || B.length locking > 10000)
  where
    locking = case net.chain of
      Bitcoin -> script
      BitcoinCash -> either (const script) snd (splitTokenData script)

-- | The folder of the bucket files, under the folder of the temporary
-- files.
coinsFolder :: FilePath -> FilePath
coinsFolder build = build </> "coins"

bucketPath :: FilePath -> Int -> FilePath
bucketPath build = (coinsFolder build </>) . printf "%04d"

-- | The hash of a set of coins: MuHash3072 on Bitcoin, the EC multiset
-- hash on Bitcoin Cash, as "Haskoin.Validation.UtxoHash" of haskoin-core
-- keeps it, and the same value for the same coins.
--
-- It is kept here, and fed with bytes that 'coinHashBytes' builds, because
-- haskoin-core used to write the bytes of each coin through a builder,
-- whose first buffer of 4 kB the runtime allocates as a large object,
-- under one lock for all cores: the step did not get faster past four
-- cores. haskoin-core now writes them at their exact size too
-- ('Haskoin.Validation.UtxoHash.rawCoinHashBytes'), and the bytes are
-- equal (@CoinsSpec@); this one stays because it starts from the 32 bytes
-- of the transaction id that the step has, with no @OutPoint@ to make,
-- and adds a batch at once ('Haskoin.Crypto.MuHash.insertMany',
-- 'Haskoin.Crypto.EcMultiset.changeItems').
-- Which of the two is faster has not been measured.
data CoinHash
  = MuCoins !MuHash.MuHash
  | EcCoins !Ecmh.EcMultiset

-- | The hash of no coin, for the chain of a network.
emptyCoinHash :: Network -> CoinHash
emptyCoinHash net = case net.chain of
  Bitcoin -> MuCoins MuHash.emptyMuHash
  BitcoinCash -> EcCoins Ecmh.emptyEcMultiset

-- | The hash of two sets together. Two hashes of two kinds, which one
-- network never has, give the first.
joinCoinHash :: CoinHash -> CoinHash -> CoinHash
joinCoinHash (MuCoins a) (MuCoins b) = MuCoins (a <> b)
joinCoinHash (EcCoins a) (EcCoins b) = EcCoins (a <> b)
joinCoinHash a _ = a

-- | A hash with these coins more, each as 'coinHashBytes' gives it. On
-- Bitcoin Cash the points of the coins are added in one call of
-- libsecp256k1.
--
-- The coins go to the kernel of each hash in pieces: a call of it cannot
-- be interrupted, a block of a main network has thousands of coins, and
-- the 20 ms of their hash in one call were 20 ms in which no other core
-- could start a collection, so that the cores waited for each other.
addCoinBytes :: [ByteString] -> CoinHash -> CoinHash
addCoinBytes [] h = h
addCoinBytes items (MuCoins m) = MuCoins (foldl' (flip MuHash.insertMany) m (pieces 256 items))
addCoinBytes items (EcCoins m) = EcCoins (foldl' (\h some -> h <> Ecmh.changeItems some []) m (pieces 64 items))

-- | A list in pieces of so many.
pieces :: Int -> [a] -> [[a]]
pieces n xs = case splitAt n xs of
  ([], _) -> []
  (some, rest) -> some : pieces n rest

-- | The bytes of a hash as haskoin-core's 'Haskoin.Validation.UtxoHash.UtxoHash'
-- serializes the same state (a tag, 0 for MuHash3072 and 1 for the EC
-- multiset, then the state), which the store that takes over reads back
-- ("Haskoin.Store.TipLayer.Start"). That type hides its constructors, so
-- the tag is written here.
encodeCoinHash :: CoinHash -> ByteString
encodeCoinHash = \case
  MuCoins m -> S.runPut (S.putWord8 0 >> S.put m)
  EcCoins m -> S.runPut (S.putWord8 1 >> S.put m)

-- | The commitment of a hash, as the node prints it.
coinCommitment :: CoinHash -> Text
coinCommitment h = commitmentToHex . UtxoCommitment $ case h of
  MuCoins m -> MuHash.finalize m
  EcCoins m -> Ecmh.finalize m

-- | The bytes of a coin that its hash is made of, as
-- 'Haskoin.Validation.UtxoHash.rawCoinHashBytes' of haskoin-core writes
-- them, from the 32 bytes of the id of its transaction: for MuHash3072
-- the id, the index in 4 bytes, the height times two plus the coinbase
-- bit in 4 bytes, the amount in 8 bytes, and the script with its length;
-- for the EC multiset hash the id, the index as a compact size, the same
-- 4 bytes, the amount as a compact size, and the script with its length.
-- Every number has its least significant byte first.
coinHashBytes :: ChainFamily -> ByteString -> Word32 -> Word64 -> ByteString -> BlockHeight -> Bool -> ByteString
coinHashBytes chain txid index value script height coinbase = case chain of
  Bitcoin ->
    filled (B.length txid + 16 + compactWidth size + B.length script) $
      pokeBytes txid >=> pokeLittle 4 wideIndex >=> pokeLittle 4 code >=> pokeLittle 8 value >=> rest
  BitcoinCash ->
    filled (B.length txid + compactWidth wideIndex + 4 + compactWidth value + compactWidth size + B.length script) $
      pokeBytes txid >=> pokeCompact wideIndex >=> pokeLittle 4 code >=> pokeCompact value >=> rest
  where
    size = fromIntegral (B.length script) :: Word64
    wideIndex = fromIntegral index :: Word64
    rest = pokeCompact size >=> pokeBytes script
    code = fromIntegral ((height `shiftL` 1) .|. (if coinbase then 1 else 0)) :: Word64

-- | A byte string of this size, filled by a writer that is given where it
-- starts and gives where it ends.
--
-- The bytes of a coin were first made with a builder, whose buffer of 4 kB
-- is a large object for the runtime; then as 'B.concat' of the bytes of
-- each number, each of them packed from a list. A list of bytes is a
-- hundred bytes of heap for each byte: 9 kB for each coin of the coins
-- step and 4.5 kB for each coin of the load, 240 GB for the 17 million
-- coins of the chain of the measures, and the collections that it takes
-- to free them. The writers below put each byte where it goes.
filled :: Int -> (Ptr Word8 -> IO (Ptr Word8)) -> ByteString
filled size write = BI.unsafeCreate size (void . write)

-- | Writes bytes, and gives where the next ones go.
pokeBytes :: ByteString -> Ptr Word8 -> IO (Ptr Word8)
pokeBytes bytes to =
  unsafeUseAsCStringLen bytes $ \(from, size) -> do
    copyBytes to (castPtr from) size
    pure (to `plusPtr` size)

-- | Writes so many bytes of a number, least significant first.
pokeLittle :: Int -> Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeLittle width n to = go 0
  where
    go i
      | i >= width = pure (to `plusPtr` width)
      | otherwise = pokeByteOff to i (fromIntegral (n `shiftR` (8 * i)) :: Word8) >> go (i + 1)

-- | Writes so many bytes of a number, most significant first.
pokeBig :: Int -> Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeBig width n to = go 0
  where
    go i
      | i >= width = pure (to `plusPtr` width)
      | otherwise = pokeByteOff to i (fromIntegral (n `shiftR` (8 * (width - 1 - i))) :: Word8) >> go (i + 1)

-- | The bytes of a number as a compact size of Bitcoin.
compactWidth :: Word64 -> Int
compactWidth n
  | n < 0xfd = 1
  | n <= 0xffff = 3
  | n <= 0xffffffff = 5
  | otherwise = 9

-- | Writes a number as a compact size of Bitcoin.
pokeCompact :: Word64 -> Ptr Word8 -> IO (Ptr Word8)
pokeCompact n to
  | n < 0xfd = pokeLittle 1 n to
  | n <= 0xffff = pokeLittle 1 0xfd to >>= pokeLittle 2 n
  | n <= 0xffffffff = pokeLittle 1 0xfe to >>= pokeLittle 4 n
  | otherwise = pokeLittle 1 0xff to >>= pokeLittle 8 n

-- | The id of a transaction and the index of an output after it, in 4
-- bytes: the most significant first in the key of a coin, the least in
-- an outpoint.
coinKey, outpointBytes :: ByteString -> Word32 -> ByteString
coinKey txid index = filled (B.length txid + 4) (pokeBytes txid >=> pokeBig 4 (fromIntegral index))
outpointBytes txid index = filled (B.length txid + 4) (pokeBytes txid >=> pokeLittle 4 (fromIntegral index))

-- | The bytes of a coin in a bucket file, as 'encodeCoin' writes them,
-- with no builder.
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
-- for the reason of 'CoinHash'.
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

-- | What an extraction found.
data Extracted = Extracted
  { -- | the hash of all the coins
    hash :: !CoinHash,
    coins :: !Int,
    -- | the sum of their amounts, in satoshis
    amount :: !Integer,
    -- | the bytes of the bucket files
    written :: !Integer,
    -- | the bytes of the block files read
    readBytes :: !Integer,
    -- | The sum of the digests of the unspent outputs made in each range
    -- of heights, two words for each, when the scan left its sums
    -- ("Haskoin.Store.Settled.Kernel.Digest"): every unspent output, also
    -- those that are no coins.
    unspentSums :: !(IntMap Words)
  }

-- | Two words of a sum of digests, each added without a carry.
data Words = Words !Word64 !Word64
  deriving (Eq, Show)

-- | The sum of two sums, word by word.
addWords :: Words -> Words -> Words
addWords (Words a b) (Words c d) = Words (a + c) (b + d)

-- | The sums of each range as the two words of each, for so many ranges.
sumsVector :: Int -> IntMap Words -> VU.Vector Word64
sumsVector ranges sums =
  VU.fromList (concatMap both [0 .. ranges - 1])
  where
    both range = let Words a b = IntMap.findWithDefault (Words 0 0) range sums in [a, b]

-- | Reads the coins of the chain of a table of blocks from the block files
-- into bucket files, and hashes them: see the head of the module. It
-- starts from nothing: what an extraction that stopped left is removed.
-- The action is told how many block files are done, of how many. Throws a
-- 'CoinsError', or the 'IOError' of a file.
extractCoins ::
  -- | tasks at once
  Int ->
  -- | the block files, which are those of the places of the table
  BlocksFolder ->
  Blocks ->
  -- | @txs.dat@
  FilePath ->
  -- | the bits of the unspent outputs, whole
  ByteString ->
  -- | the folder of the temporary files
  FilePath ->
  -- | the count of bucket files
  Int ->
  -- | the sums of the digests that the scan left, if it left some
  Maybe Sums ->
  (Int -> Int -> IO ()) ->
  IO Extracted
extractCoins atOnce node blocks txsPath bits build buckets sums report = do
  removePathForcibly (coinsFolder build)
  createDirectoryIfMissing True (coinsFolder build)
  locks <- IntMap.fromList <$> mapM (\b -> (,) b <$> newMVar ()) [0 .. buckets - 1]
  entries <- mapM entryAt [0 .. blockCount blocks - 1]
  -- Each list is built last first and turned once: appending each block
  -- to the end of its file's list was quadratic, and the first file of
  -- Bitcoin holds 120,000 blocks (some 640 GB allocated, 100 seconds)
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
    !part <- fileCoins node txsPath bits build buckets sums locks inFile bytes
    count <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
    report count (length byFile)
    pure part
  let merge a b = do
        hash <- evaluate (joinCoinHash a.hash b.hash)
        pure
          Extracted
            { hash,
              coins = a.coins + b.coins,
              amount = a.amount + b.amount,
              written = a.written + b.written,
              readBytes = a.readBytes + b.readBytes,
              unspentSums = IntMap.unionWith addWords a.unspentSums b.unspentSums
            }
  foldM merge (Extracted (emptyCoinHash node.network) 0 0 0 0 IntMap.empty) parts
  where
    entryAt :: Int -> IO (BlockHeight, BlockEntry)
    entryAt h =
      let height = fromIntegral h
       in maybe (throwIO (NoBlockEntry height)) (pure . (,) height) (blockAt blocks height)

-- | What a task keeps while it reads a file.
data Part = Part
  { hash :: !CoinHash,
    -- | the bytes of the coins of the block being read, not hashed yet
    fresh :: ![ByteString],
    coins :: !Int,
    amount :: !Integer,
    -- | the records of each bucket, the last first
    pending :: !(IntMap [ShortByteString]),
    -- | the digests of the unspent outputs, by range of height
    unspent :: !(IntMap Words)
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
  BlocksFolder ->
  FilePath ->
  ByteString ->
  FilePath ->
  Int ->
  Maybe Sums ->
  IntMap (MVar ()) ->
  [(BlockHeight, BlockEntry)] ->
  ByteString ->
  IO Extracted
fileCoins node txsPath bits build buckets sums locks entries bytes = do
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
          either throwIO evaluate (blockCoins node.network bits buckets sums height entry places raw acc)
     in foldM block (Part (emptyCoinHash node.network) [] 0 0 IntMap.empty IntMap.empty) entries
  written <- foldM (flush part.pending) 0 (IntMap.toList part.pending)
  -- Evaluated now: a result left for later would read the bytes of the
  -- block file, through their count, after they are freed
  evaluate
    Extracted
      { hash = part.hash,
        coins = part.coins,
        amount = part.amount,
        written,
        readBytes = fromIntegral (B.length bytes),
        unspentSums = part.unspent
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
  -- | the sums of the scan, for the digests of the unspent outputs
  Maybe Sums ->
  BlockHeight ->
  BlockEntry ->
  -- | the records of the transactions of the block in @txs.dat@
  ByteString ->
  -- | the bytes of the block
  ByteString ->
  Part ->
  Either CoinsError Part
blockCoins net bits buckets sums height entry places raw start
  | B.length places < 8 * count = Left (TxUndecoded height 0 "the file of transactions is cut")
  | otherwise = case unspentOutputs raw (B.take (8 * count) places) entry.outputCount bits entry.firstOutput of
      Left (i, why) -> Left (TxUndecoded height i (refusal why))
      Right records ->
        Right $! hashed (foldl' (\part n -> coin part (outputAt records n)) start [0 .. recordCount records - 1])
  where
    -- the coins of the block into the hash, together
    hashed part = part {hash = addCoinBytes part.fresh part.hash, fresh = []}
    count = fromIntegral entry.txCount :: Int
    replaced = isBip30Unspendable height (blockHashOf entry)
    refusal = \case
      NoTransaction -> "the bytes are no transaction"
      BadPlace -> "its place is not in the block"
      OutputsDiffer -> "it has not the outputs that the file of transactions says"
      BadCall -> "the block or its places cannot be given to the kernel"
    -- An unspent output counts in the digests whatever it is. It is a
    -- coin when it can be spent, is not of the first block, whose
    -- coinbase no node holds, and is not of a coinbase that a later one
    -- replaced.
    coin :: Part -> UnspentOutput -> Part
    coin !part out
      | height == 0 || (out.tx == 0 && replaced) || not (isCoin net script) = digested
      | otherwise = emit digested
      where
        script = B.take out.scriptSize (B.drop out.scriptAt raw)
        digested = case sums of
          Nothing -> part
          Just s ->
            let (a, b) = outputDigest s.key (outpointBytes out.txid out.index) out.value (out.tx == 0) script
             in part {unspent = IntMap.insertWith addWords (rangeOf s height) (Words a b) part.unspent}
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
              !item = coinHashBytes net.chain out.txid out.index out.value script height (out.tx == 0)
           in Part
                { hash = before.hash,
                  fresh = item : before.fresh,
                  coins = before.coins + 1,
                  amount = before.amount + toInteger out.value,
                  pending = IntMap.insertWith (<>) (bucketOf buckets key) [bytes] before.pending,
                  unspent = before.unspent
                }

-- | The id and the outputs of a transaction from its bytes in a block,
-- or 'Nothing' for bytes that are no transaction.
--
-- The coins step reads a hundred million transactions for their outputs
-- alone. The decoder of haskoin-core builds every input, script and
-- witness of each, and its id means writing the transaction out again
-- without its witness: that was most of what the step allocated, and the
-- collector stops every core. This walks the bytes as the scanner kernel
-- does (a version, a marker and flags in the extended format of BIP 144,
-- the inputs, the outputs, the witnesses, a lock time), keeps the outputs
-- as slices, and hashes the bytes where they are: all of them for a
-- transaction without a witness, and the version, the inputs and outputs
-- and the lock time for one with.
rawTx :: ByteString -> Maybe (TxHash, [TxOut])
rawTx raw = do
  (inputs, afterCount) <- compact 4
  -- a count of no input is the marker of the extended format, and the
  -- byte after it the flags, which are not 0
  (extended, body, count, start) <-
    if inputs == 0
      then do
        flags <- raw B.!? afterCount
        if flags == 0
          then Nothing
          else (\(n, at) -> (True, afterCount + 1, n, at)) <$> compact (afterCount + 1)
      else Just (False, 4, inputs, afterCount)
  afterInputs <- times count input start
  (outputCount, firstOutput) <- compact afterInputs
  (outputs, bodyEnd) <- collect outputCount firstOutput []
  let size = B.length raw
      slice from to = B.take (to - from) (B.drop from raw)
      hashed
        | extended = B.take 4 raw <> slice body bodyEnd <> B.drop (size - 4) raw
        | otherwise = raw
  -- the witness of each input, in the extended format, and then the lock
  -- time, which ends the transaction
  end <- if extended then times count witness bodyEnd else Just bodyEnd
  if size /= end + 4
    then Nothing
    else Just (TxHash (doubleSHA256 hashed), outputs)
  where
    byte at = fromIntegral <$> raw B.!? at :: Maybe Int
    readLE at width = foldr (more at) (Just 0) [0 .. width - 1]
    more at i rest = (\b n -> n `shiftL` 8 .|. b) <$> byte (at + i) <*> rest
    compact at =
      byte at >>= \case
        0xfd -> (,at + 3) <$> readLE (at + 1) 2
        0xfe -> (,at + 5) <$> readLE (at + 1) 4
        0xff -> (,at + 9) <$> readLE (at + 1) 8
        n -> Just (n, at + 1)
    times :: Int -> (Int -> Maybe Int) -> Int -> Maybe Int
    times n step at
      | n < 0 = Nothing
      | n == 0 = Just at
      | at > B.length raw = Nothing
      | otherwise = step at >>= times (n - 1) step
    -- a count of items, each with its size
    witness at = compact at >>= \(items, first) -> times items item first
    item at = compact at >>= \(size, bytes) -> if size < 0 then Nothing else Just (bytes + size)
    -- an outpoint of 36 bytes, a script, a sequence number
    input at = compact (at + 36) >>= \(size, script) -> if size < 0 then Nothing else Just (script + size + 4)
    collect :: Int -> Int -> [TxOut] -> Maybe ([TxOut], Int)
    collect n at found
      | n < 0 = Nothing
      | n == 0 = Just (reverse found, at)
      | otherwise = do
          value <- readLE at 8
          (size, script) <- compact (at + 8)
          if size < 0 || script + size > B.length raw
            then Nothing
            else collect (n - 1) (script + size) (TxOut (fromIntegral value) (B.take size (B.drop script raw)) : found)

-- | The hash of the block of a record of the table.
blockHashOf :: BlockEntry -> BlockHash
blockHashOf entry = headerHash entry.header

-- | Loads the bucket files into the column family of the unspent outputs
-- of a database: several buckets at once, each sorted by key into a table
-- file, and the files taken in together, all or none. The key and the
-- value of a coin are the bytes that the store writes for an
-- @UnspentKey@ and an @UnspentVal@. It can run again over what an
-- earlier run wrote: the keys and the values are the same. The action is told how many buckets are
-- done, of how many. Gives the count of coins written. Throws a
-- 'CoinsError', or the 'IOError' of a file.
loadCoins ::
  -- | buckets at once
  Int ->
  DB ->
  -- | the folder of the temporary files
  FilePath ->
  -- | the count of bucket files
  Int ->
  (Int -> Int -> IO ()) ->
  IO Int
loadCoins atOnce db build buckets report = do
  createDirectoryIfMissing True tables
  done <- newIORef (0 :: Int)
  written <- pooled atOnce [0 .. buckets - 1] $ \bucket -> do
    there <- doesFileExist (bucketPath build bucket)
    bytes <- if there then B.readFile (bucketPath build bucket) else pure B.empty
    -- The key of each coin with the place of its record, sorted by the
    -- sort kernel: a list of the coins sorted in Haskell was most of the
    -- time of the load
    places <- maybe (throwIO (BadBucket bucket)) pure (coinPlaces bytes)
    let entries = BL.toStrict (toLazyByteString (foldMap (entry bytes) places))
        path = tables </> printf "%04d.sst" bucket
    sorted <- either (const (throwIO (BadBucket bucket))) pure (sortRecords (Layout 40 0 36) entries)
    removePathForcibly path
    -- A table file holds one pair at least: a bucket with no coin has none
    unless (null places) . withSstFile path $ \table ->
      forM_ [0, 40 .. B.length sorted - 40] $ \at -> do
        let place = fromIntegral (be32At sorted (at + 36))
        records <- maybe (throwIO (BadBucket bucket)) pure (decodeCoins (recordAt bytes place))
        forM_ records (\c -> sstPut table (B.cons 0x09 c.key) (unspentValBytes c))
    count <- atomicModifyIORef' done (\n -> (n + 1, n + 1))
    report count buckets
    -- Counted now: a count left for later keeps the whole bucket
    !coins <- evaluate (length places)
    pure (coins, [path | coins > 0])
  -- The buckets are in the order of the keys and share none: every file
  -- goes to the last level of the column family, as it is
  ingestFilesCF db (unspentCF db) True (concatMap snd written)
  pure (sum (map fst written))
  where
    entry bytes place = byteString (B.take 36 (B.drop place bytes)) <> word32BE (fromIntegral place)
    tables = coinsFolder build </> "tables"
