-- |
-- Module      : Haskoin.Store.Bootstrap.Rows
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The table files of the families @tx@, @addr-tx@ and @balance@ from the
-- bucket files of a bootstrap, and the spread of the fundings into the
-- buckets of the addresses (@docs\/bootstrap.md@).
--
-- = The buckets
--
-- A bucket file holds records of a fixed size, in no order. The buckets
-- of a kind follow each other in the order of the keys of their family:
-- a transaction goes to the bucket of the first bytes of its id, an
-- address record to the bucket of its route, which keeps the order of
-- the addresses ("Haskoin.Store.Settled.Kernel.ScanRecords"). So a
-- bucket sorted where it is, in memory ("Haskoin.Store.Settled.Kernel.Sort"),
-- makes a table file that overlaps no other of its family, and the
-- database takes them all to its last level with no compaction.
--
-- = Memory
--
-- A task holds one bucket, and the sort a spare of half of it: the
-- caller chooses the count of buckets so that a bucket is a small share
-- of the memory of the bootstrap, and runs as many tasks at once as that
-- memory holds.
module Haskoin.Store.Bootstrap.Rows
  ( txTables,
    addressTablesOf,
    spreadFile,

    -- * Into a sediment folder
    KeyBuckets,
    newKeyBuckets,
    putKeyed,
    drainKeyBuckets,
    addressRecordsOf,
    addressRowsOf,
    expandAddress,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (throwIO)
import Control.Monad (foldM, forM_, unless, void, when)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Function (on)
import Data.IntMap.Strict qualified as IntMap
import Data.List (groupBy, sortOn)
import Data.Map.Strict qualified as M
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin.Store.Bootstrap.Survey (pooled)
import Haskoin.Store.Bootstrap.Table
  ( Spread (..),
    TableError (..),
    TableOptions,
    addressRecordSize,
    addressTables,
    spreadFundings,
    txRecordSize,
    txTable,
  )
import Haskoin.Store.Database.Records
  ( BalVal (..),
    Entry (..),
    addressKeyFrom,
    addressKeySize,
    balanceKey,
    encodeBalance,
    encodeEntries,
    entryOf,
    plusEntry,
    rowKey,
    spanOf,
  )
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Kernel.Sort (Layout (..), sortBuffer)
import Haskoin.Store.Settled.Scan.BuildRecord (compactAddressSize)
import System.Directory (doesFileExist, getFileSize, removeFile)
import System.FilePath ((</>))
import System.IO (Handle, hPutBuf)
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

-- | A bucket file read whole into memory of the C heap, sorted by a key,
-- then given to a writer, and deleted. A bucket that is not there, which
-- no record reached, gives the writer no record.
withSortedBucket :: Layout -> FilePath -> (Ptr a -> Int -> IO b) -> IO b
withSortedBucket layout path write = do
  there <- doesFileExist path
  size <- if there then fromIntegral <$> getFileSize path else pure 0
  when (size `mod` layout.recordSize /= 0) $
    throwIO (TableError path "a bucket file does not hold whole records")
  withMemory size $ \memory -> do
    when (size > 0) $ withFd path ReadOnly $ \fd -> readAt path fd 0 memory size
    sortBuffer layout memory size >>= either (\e -> throwIO (TableError path (show e))) pure
    result <- write (castPtr memory) (size `div` layout.recordSize)
    when there (removeFile path)
    pure result

-- | The table files of @tx@ from the buckets of the transactions, in
-- their order, so many at once: a record is the id, then the inverted
-- height and position, and is sorted whole, so that of two transactions
-- with one id the later comes first ('txTable'). Gives the files that
-- have rows.
txTables :: Int -> TableOptions -> FilePath -> [FilePath] -> IO [FilePath]
txTables atOnce options dir buckets =
  fmap concat . pooled atOnce (zip [0 :: Int ..] buckets) $ \(n, bucket) -> do
    let path = dir </> printf "tx-%05d.sst" n
    rows <- withSortedBucket (Layout txRecordSize 0 txRecordSize) bucket (txTable options path)
    pure [path | rows > 0]

-- | The table files of @addr-tx@ and @balance@ from the buckets of the
-- address records of the spread, in their order, so many at once: sorted
-- by the address, then the place of the funding. The rows of the
-- histories number the transactions by the first number of each height,
-- then the count of the chain, and have spans of the bits given
-- ('addressTables'). Gives the files of each family that have rows.
addressTablesOf ::
  Int ->
  (TableOptions, TableOptions) ->
  -- | the file of the fees of the transactions, by number
  FilePath ->
  -- | the number of the first transaction of each height, then the count
  -- of the chain
  VS.Vector Word64 ->
  -- | the bits of a span
  Int ->
  FilePath ->
  [FilePath] ->
  IO ([FilePath], [FilePath])
addressTablesOf atOnce (txOptions, balanceOptions) feesPath chainFirsts bits dir buckets = do
  written <- pooled atOnce (zip [0 :: Int ..] buckets) $ \(n, bucket) -> do
    let txPath = dir </> printf "addr-tx-%05d.sst" n
        balancePath = dir </> printf "balance-%05d.sst" n
    (rows, balances) <-
      withSortedBucket (Layout addressRecordSize 0 52) bucket $ \records count ->
        addressTables (txPath, txOptions) (balancePath, balanceOptions) feesPath chainFirsts bits records count
    pure ([txPath | rows > 0], [balancePath | balances > 0])
  pure (concatMap fst written, concatMap snd written)

-- | Spreads the fundings of a file of the scan into the buckets of the
-- addresses, with the place of their spenders, and deletes the file: the
-- spread is told the part of the join that the outputs of the file are
-- in. Each bucket is a handle with a lock, which the tasks of other files
-- share.
spreadFile :: Spread -> [MVar Handle] -> FilePath -> IO ()
spreadFile spread buckets path = do
  bytes <- B.readFile path
  let count = B.length bytes `div` addressRecordSize
  unless (B.length bytes `mod` addressRecordSize == 0) $
    throwIO (TableError path "a file of fundings does not hold whole records")
  unsafeUseAsCStringLen bytes $ \(fundings, _) ->
    withMemory (count * addressRecordSize) $ \out -> do
      counts <- spreadFundings spread {buckets = fromIntegral (length buckets)} (castPtr fundings) count out
      let starts = VS.prescanl' (+) 0 counts
      forM_ (zip3 buckets (VS.toList starts) (VS.toList counts)) $ \(bucket, start, n) ->
        unless (n == 0) . withMVar bucket $ \h ->
          hPutBuf h (out `plusPtr` (fromIntegral start * addressRecordSize)) (fromIntegral n * addressRecordSize)
  removeFile path

-------------------------------------------------------------------------------
-- Into a sediment folder
-------------------------------------------------------------------------------

-- | Files of records of a run of a sediment folder, a key and its value
-- each, in 256 buckets by the first byte of the key: sorted one at a
-- time, in their order, they give every record in the order of its key,
-- as @Sediment.Build.addRun@ takes them. A record is the size of its key
-- (4 bytes), the key, the size of its value (4 bytes) and the value.
data KeyBuckets = KeyBuckets
  { paths :: !(V.Vector FilePath),
    locks :: !(V.Vector (MVar ()))
  }

-- | Buckets of records in a folder, with a name of their own, empty.
newKeyBuckets :: FilePath -> String -> IO KeyBuckets
newKeyBuckets dir name = do
  let paths = V.fromList [dir </> printf "%s-%03d.dat" name n | n <- [0 .. 255 :: Int]]
  V.forM_ paths $ \path -> B.writeFile path B.empty
  locks <- V.replicateM 256 (newMVar ())
  pure KeyBuckets {paths, locks}

-- | Appends records to their buckets; tasks may share the buckets.
putKeyed :: KeyBuckets -> [(ByteString, ByteString)] -> IO ()
putKeyed kb records =
  forM_ (IntMap.toList grouped) $ \(n, b) ->
    withMVar (kb.locks V.! n) $ \() -> B.appendFile (kb.paths V.! n) (BL.toStrict (BB.toLazyByteString b))
  where
    grouped = IntMap.fromListWith (flip (<>)) [(bucketOf k, encoded k v) | (k, v) <- records]
    bucketOf k = maybe 0 (fromIntegral . fst) (B.uncons k)
    size = BB.word32BE . fromIntegral . B.length
    encoded k v = size k <> BB.byteString k <> size v <> BB.byteString v

-- | Gives every record of the buckets to an action, in the order of
-- their keys, one bucket in memory at a time, and deletes the buckets.
-- Gives the count of records. Throws t'TableError' for a key that two
-- records have, or a bucket that ends inside a record.
drainKeyBuckets :: KeyBuckets -> (ByteString -> ByteString -> IO ()) -> IO Int
drainKeyBuckets kb put = foldM one 0 (V.toList kb.paths)
  where
    one done path = do
      bytes <- B.readFile path
      records <- either (throwIO . TableError path) pure (keyedRecords bytes)
      let sorted = sortOn fst records
      unless (and (zipWith ((/=) `on` fst) sorted (drop 1 sorted))) $
        throwIO (TableError path "two records of a run have one key")
      mapM_ (uncurry put) sorted
      removeFile path
      pure (done + length sorted)

-- | The records of the bytes of a bucket of t'KeyBuckets'.
keyedRecords :: ByteString -> Either String [(ByteString, ByteString)]
keyedRecords bytes
  | B.null bytes = Right []
  | otherwise = do
      (key, rest) <- sized bytes
      (value, more) <- sized rest
      ((key, value) :) <$> keyedRecords more
  where
    sized b
      | B.length b < 4 = Left "a bucket of records ends inside a size"
      | otherwise =
          let n = fromIntegral (be32 b 0)
              body = B.take n (B.drop 4 b)
           in if B.length body < n then Left "a bucket of records ends inside a record" else Right (body, B.drop (4 + n) b)

-- | The records of the run @addresses@ from the buckets of the address
-- records of the spread, so many buckets at once, into key buckets: the
-- balance of each address and a row for each span of its history
-- ('addressRowsOf'). Deletes the buckets of the spread.
addressRecordsOf ::
  Int ->
  -- | the keyed hash of the folder's seed
  (ByteString -> ByteString) ->
  -- | the fees of the transactions, 8 bytes each by number, least
  -- significant byte first
  ByteString ->
  -- | the number of the first transaction of each height, then the count
  -- of the chain
  VS.Vector Word64 ->
  -- | the bits of a span
  Int ->
  KeyBuckets ->
  [FilePath] ->
  IO ()
addressRecordsOf atOnce keyed fees firsts bits out buckets =
  void . pooled atOnce buckets $ \bucket ->
    withSortedBucket (Layout addressRecordSize 0 52) bucket $ \records count -> do
      bytes <- B.packCStringLen (castPtr records, count * addressRecordSize)
      either (throwIO . TableError bucket) (putKeyed out) (addressRowsOf keyed fees firsts bits bytes)

-- | The records of @addresses@ of the address records of the spread,
-- sorted by address: for each address, its balance
-- ('Haskoin.Store.Database.Records.balanceKey') and a row of each span of
-- its history, the newest entry first
-- ('Haskoin.Store.Database.Records.rowKey'), as the steps of every block
-- leave them combined. An entry is a transaction of the address: what it
-- paid to it, and what it spent of it, with its fee.
addressRowsOf ::
  (ByteString -> ByteString) -> ByteString -> VS.Vector Word64 -> Int -> ByteString -> Either String [(ByteString, ByteString)]
addressRowsOf keyed fees firsts bits bytes =
  concat <$> mapM one (groupBy ((==) `on` B.take compactAddressSize) records)
  where
    records =
      [B.take addressRecordSize (B.drop (i * addressRecordSize) bytes) | i <- [0 .. B.length bytes `div` addressRecordSize - 1]]
    one [] = Right []
    one rs@(r : _) = do
      address <- maybe (Left "an address record has a tag that no script has") Right (expandAddress (B.take compactAddressSize r))
      key <- addressKeyFrom (B.take addressKeySize (keyed address))
      fundings <- mapM funding rs
      let entries = M.fromListWith plusEntry [(e.number, e) | (paid, spent) <- fundings, e <- paid : maybe [] pure spent]
          unspent = [paid | (paid, Nothing) <- fundings]
          balance =
            BalVal
              { confirmed = sum (map (.paid) unspent),
                unconfirmed = 0,
                utxo = fromIntegral (length unspent),
                txs = fromIntegral (M.size entries),
                received = sum [paid.paid | (paid, _) <- fundings]
              }
          spans = groupBy ((==) `on` (spanOf bits . (.number))) (reverse (M.elems entries))
          rows = [(rowKey key (spanOf bits e.number), encodeEntries bits es) | es@(e : _) <- spans]
      pure ((balanceKey key, encodeBalance balance) : rows)
    -- an output paid to the address, and the spend of it, if any
    funding r = do
      paid <- numberAt (B.drop compactAddressSize r)
      let amount = be64 r (compactAddressSize + 8)
          spender = B.drop (compactAddressSize + 16) r
      if B.all (== 0xff) spender
        then Right (entryOf paid amount 0 0, Nothing)
        else do
          spent <- numberAt spender
          fee <- feeOf spent
          Right (entryOf paid amount 0 0, Just (entryOf spent 0 amount fee))
    -- the number of a transaction from its inverted height and position
    numberAt place = do
      let height = fromIntegral (complement (be32 place 0) :: Word32)
          position = fromIntegral (complement (be32 place 4) :: Word32)
      if height + 1 >= VS.length firsts
        then Left "a place outside the chain"
        else
          let number = firsts VS.! height + position
           in if number >= firsts VS.! (height + 1) then Left "a place outside its block" else Right number
    feeOf number
      | B.length fees < 8 * (fromIntegral number + 1) = Left "a transaction has no fee in the file of the fees"
      | otherwise = Right (le64 fees (8 * fromIntegral number))

-- | The bytes of an address ('Haskoin.Store.Database.Records.addressBytes')
-- from its compact form ("Haskoin.Store.Settled.Scan.BuildRecord"):
-- 'Nothing' for a tag that no script has.
expandAddress :: ByteString -> Maybe ByteString
expandAddress compact = case B.uncons compact of
  Just (t, rest)
    | t <= 2 -> Just (B.cons t (B.take 20 rest))
    | t == 3 || t == 5 -> Just (B.cons t (B.take 32 rest))
    | t == 4 -> case B.unpack (B.take 2 rest) of
        [version, len]
          | len >= 2 && len <= 40 ->
              Just (B.concat [B.pack [t, version], B.replicate 7 0, B.singleton len, B.take (fromIntegral len) (B.drop 2 rest)])
        _ -> Nothing
  _ -> Nothing

-- | Numbers of bytes at a place.
be32 :: ByteString -> Int -> Word32
be32 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 4 (B.drop at b))

be64 :: ByteString -> Int -> Word64
be64 b at = B.foldl' (\n x -> n * 256 + fromIntegral x) 0 (B.take 8 (B.drop at b))

le64 :: ByteString -> Int -> Word64
le64 b at = B.foldr' (\x n -> n * 256 + fromIntegral x) 0 (B.take 8 (B.drop at b))
