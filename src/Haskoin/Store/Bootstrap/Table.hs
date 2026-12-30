-- |
-- Module      : Haskoin.Store.Bootstrap.Table
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The table files of a bootstrap: the rows of the largest families
-- of the database, made in C from sorted arrays of records and written
-- with librocksdb's own writer (@cbits\/haskoin_store_table.h@).
--
-- = Why in C
--
-- A bootstrap of Bitcoin writes billions of rows. Written one by one
-- through the binding's @sstPut@, each costs a foreign call and two pinned
-- strings, which at that count takes hours. The C writer makes each row
-- where its record is, and Haskell works once for each file.
--
-- = The contract
--
-- Each function writes one table file from one sorted bucket or one range
-- of heights, with the options of the file's column family
-- ('familyTable'), and gives the count of its rows. A bucket with no row
-- makes no file: RocksDB refuses an empty table file. The files of a
-- family follow each other in the order of the keys, so the database
-- takes them all to its last level, with no compaction
-- ('Database.RocksDB.ingestFilesCF').
module Haskoin.Store.Bootstrap.Table
  ( -- * The options of a family
    TableOptions (..),
    familyTable,

    -- * The rows
    TableError (..),
    txTable,
    addressTables,
    Spread (..),
    spreadFundings,
    spenderTable,
    addrOutTable,

    -- * Rows one by one
    TableWriter,
    withTable,
    tablePut,

    -- * Sizes of the records
    txRecordSize,
    addressRecordSize,
  )
where

import Control.Exception (Exception, onException, throwIO, try)
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64, Word8)
import Database.RocksDB (Config (..))
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Utils (with)
import Foreign.Ptr (Ptr, castPtr, nullPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Store.Database.Reader (layeredFamilyConfig)

-- | The options of a table file: those of the column family it goes to,
-- as the store opens it, so that the file has the filter of its family.
data TableOptions = TableOptions
  { -- | bytes of the fixed prefix of the keys, if the family has one
    prefixLength :: !(Maybe Int),
    -- | a full Bloom filter of 10 bits a key
    bloom :: !Bool,
    -- | the index and the filter in partitions
    partitioned :: !Bool
  }
  deriving (Eq, Show)

-- | @struct haskoin_store_table_options@: 12 bytes.
instance Storable TableOptions where
  sizeOf _ = 12
  alignment _ = 4
  peek p = do
    len <- peekByteOff p 0 :: IO Word32
    b <- peekByteOff p 4 :: IO Word32
    part <- peekByteOff p 8 :: IO Word32
    pure
      TableOptions
        { prefixLength = if len == 0 then Nothing else Just (fromIntegral len),
          bloom = b /= 0,
          partitioned = part /= 0
        }
  poke p o = do
    pokeByteOff p 0 (maybe 0 fromIntegral o.prefixLength :: Word32)
    pokeByteOff p 4 (if o.bloom then 1 else 0 :: Word32)
    pokeByteOff p 8 (if o.partitioned then 1 else 0 :: Word32)

-- | The options of a column family of the store, by its name, with the
-- setting that the store opens its database with: index and filter blocks
-- in the cache (which partitions them). Its Bloom filters are those of the
-- family ('layeredFamilyConfig'). 'Nothing' for a name that is no family
-- of the store.
familyTable :: Bool -> String -> Maybe TableOptions
familyTable cached name = do
  config <- lookup name (layeredFamilyConfig cached)
  pure
    TableOptions
      { prefixLength = config.prefixLength,
        bloom = config.bloomFilter,
        partitioned = config.partitionIndexAndFilters
      }

-- | A table file that could not be written: its path, and what
-- librocksdb or the writer said.
data TableError = TableError !FilePath !String
  deriving (Eq, Show)

instance Exception TableError

-- | Bytes of a record of a transaction: its id, then the inverted height
-- and position (@HASKOIN_STORE_TABLE_TX_RECORD@).
txRecordSize :: Int
txRecordSize = 40

-- | Bytes of a funding of the scan, and of an address record of the
-- spread (@HASKOIN_STORE_TABLE_ADDRESS_RECORD@).
addressRecordSize :: Int
addressRecordSize = 68

-- | Writes the rows of @tx@ from this many records of 40 bytes, sorted by
-- their bytes (@haskoin_store_table_txs@). Gives the count of rows.
-- Throws a t'TableError'.
txTable :: TableOptions -> FilePath -> Ptr Word8 -> Int -> IO Int
txTable options path records count =
  withCString path $ \cpath -> with options $ \opts -> alloca $ \rows ->
    checked path (c_txs cpath opts records (fromIntegral count) rows) >> fromIntegral <$> peek rows

-- | Writes the rows of @addr-tx@ and @balance@ from this many address
-- records of the spread ('spreadFundings'), sorted by their first 52
-- bytes (@haskoin_store_table_addresses@): a row of the history of an
-- address for each span of the bits given
-- ('Haskoin.Store.Database.Types.AddrTxKey'), with its entries, whose
-- numbers come from the number of the first transaction of each height,
-- then the count of the chain, and whose spends keep the fee of their
-- transaction, which the file of the fees of the scan gives (8 bytes for
-- each transaction of the chain, by number). Gives the count of the rows
-- of each. Throws a t'TableError'.
addressTables ::
  (FilePath, TableOptions) ->
  (FilePath, TableOptions) ->
  FilePath ->
  VS.Vector Word64 ->
  Int ->
  Ptr Word8 ->
  Int ->
  IO (Int, Int)
addressTables (txPath, txOptions) (balancePath, balanceOptions) feesPath chainFirsts bits records count = do
  when (VS.null chainFirsts) $ throwIO (TableError txPath "no count of the transactions of the chain")
  withCString txPath $ \ctx -> withCString balancePath $ \cbal -> withCString feesPath $ \cfees ->
    with txOptions $ \otx -> with balanceOptions $ \obal -> VS.unsafeWith chainFirsts $ \firsts ->
      alloca $ \rows -> alloca $ \balances -> do
        checked txPath $
          c_addresses
            ctx
            otx
            cbal
            obal
            records
            (fromIntegral count)
            cfees
            firsts
            (fromIntegral (VS.length chainFirsts - 1))
            (fromIntegral bits)
            rows
            balances
        (,) <$> (fromIntegral <$> peek rows) <*> (fromIntegral <$> peek balances)

-- | Where the spread finds what it needs of the chain and of the join.
data Spread = Spread
  { -- | the part of the join that the fundings need: its first output,
    -- and its bytes, 8 for each output
    partFirst :: !Word64,
    part :: !(Ptr Word8),
    partOutputs :: !Word64,
    -- | the number of the first output of each height of the chain
    firstOutputs :: !(VS.Vector Word64),
    -- | the number of the first transaction of each height, then the count
    -- of the chain
    firstTxs :: !(VS.Vector Word64),
    -- | the places of the transactions to leave out, 8 bytes each, sorted
    dropped :: !ByteString,
    buckets :: !Word32
  }

-- | Makes address records of this many fundings of the scan, with the
-- place of their spenders, in the order of their buckets, at the second
-- pointer (room for as many records); gives the count of each bucket
-- (@haskoin_store_table_spread@). Throws a t'TableError'.
spreadFundings :: Spread -> Ptr Word8 -> Int -> Ptr Word8 -> IO (VS.Vector Word64)
spreadFundings sp fundings count out = do
  counts <- VSM.new (fromIntegral sp.buckets)
  VS.unsafeWith sp.firstOutputs $ \firsts -> VS.unsafeWith sp.firstTxs $ \txs ->
    unsafeUseAsCStringLen sp.dropped $ \(dropped, size) -> VSM.unsafeWith counts $ \cs ->
      checked "the spread of the fundings" $
        c_spread
          fundings
          (fromIntegral count)
          sp.part
          sp.partFirst
          sp.partOutputs
          firsts
          (fromIntegral (VS.length sp.firstOutputs))
          txs
          (fromIntegral (VS.length sp.firstTxs - 1))
          (castPtr dropped)
          (fromIntegral (size `div` 8))
          sp.buckets
          out
          cs
  VS.unsafeFreeze counts

-- | Writes the rows of @spender@ of one range of heights from the part of
-- its join (@haskoin_store_table_spenders@). Gives the count of rows.
-- Throws a t'TableError'.
spenderTable ::
  TableOptions ->
  FilePath ->
  -- | the part: 8 bytes for each output of the range
  Ptr Word8 ->
  -- | the first height of the range
  Word32 ->
  -- | the rank of the first transaction of each block in the range, then
  -- the count
  VS.Vector Word64 ->
  -- | the same for the outputs
  VS.Vector Word64 ->
  -- | the places of the transactions of the range, 8 bytes each
  Ptr Word8 ->
  -- | the number of the first transaction of each height of the chain,
  -- then the count of the chain
  VS.Vector Word64 ->
  IO Int
spenderTable options path part firstHeight txStarts outputStarts places chainFirsts = do
  when (VS.length txStarts /= VS.length outputStarts || VS.null txStarts || VS.null chainFirsts) $
    throwIO (TableError path "the counts of a range do not agree")
  withCString path $ \cpath -> with options $ \opts ->
    VS.unsafeWith txStarts $ \txs -> VS.unsafeWith outputStarts $ \outs -> VS.unsafeWith chainFirsts $ \firsts ->
      alloca $ \rows -> do
        checked path $
          c_spenders cpath opts part firstHeight blocks txs outs places firsts (heights chainFirsts) rows
        fromIntegral <$> peek rows
  where
    blocks = fromIntegral (VS.length txStarts - 1)
    heights v = fromIntegral (VS.length v - 1)

-- | Writes the rows of @addr-out@ from a bucket file held in memory: a
-- sequence of @(key size, key, value size, value)@ records, both sizes
-- 4 bytes most significant first (@haskoin_store_table_addr_outs@).
-- Validates every record, sorts them by key in lexicographical byte
-- order, and writes one table file. Gives 'Nothing' when the bytes end
-- inside a record, or 'Just' the count of rows written. Throws a
-- t'TableError' on an allocation or RocksDB failure.
addrOutTable :: TableOptions -> FilePath -> Ptr Word8 -> Int -> IO (Maybe Int)
addrOutTable options path bytes size =
  withCString path $ \cpath -> with options $ \opts -> alloca $ \rows -> alloca $ \err -> do
    poke err nullPtr
    status <- c_addr_outs cpath opts bytes (fromIntegral size) rows err
    message <- peek err
    if status == 2 && message == nullPtr
      then pure Nothing
      else do
        when (status /= 0 || message /= nullPtr) $ do
          text <- if message == nullPtr then pure "the writer failed" else peekCString message
          when (message /= nullPtr) (c_free message)
          throwIO (TableError path text)
        Just . fromIntegral <$> peek rows

-- | A table file written row by row, for the families of a few million
-- rows at most: the blocks, the heights, the coins and their addresses.
data TableWriter = TableWriter !FilePath !(IORef (Maybe (Ptr ())))

-- | Write a table file at a path with the options of its family: the
-- function adds the rows with 'tablePut', in rising order of the keys as
-- bytes. Nothing is created when it adds none. Gives its result and the
-- count of rows. Throws a t'TableError'.
withTable :: TableOptions -> FilePath -> (TableWriter -> IO a) -> IO (a, Int)
withTable options path action = do
  handle <- withCString path $ \cpath -> with options (c_open cpath)
  when (handle == nullPtr) $ throwIO (TableError path "no memory for the writer")
  ref <- newIORef (Just handle)
  let writer = TableWriter path ref
  -- a failure of the action leaves no writer open; what it threw is what
  -- the caller sees
  result <- action writer `onException` (try (close writer) :: IO (Either TableError Int))
  rows <- close writer
  pure (result, rows)

-- | Finish the file of a writer, if it is open: its count of rows, or 0
-- when it was closed already. Throws a t'TableError'.
close :: TableWriter -> IO Int
close (TableWriter path ref) =
  readIORef ref >>= \case
    Nothing -> pure 0
    Just handle -> do
      writeIORef ref Nothing
      alloca $ \rows -> do
        checked path (c_close handle rows)
        fromIntegral <$> peek rows

-- | Add a row, whose key must be greater than the one before as bytes.
-- Throws a t'TableError' with what librocksdb said.
tablePut :: TableWriter -> ByteString -> ByteString -> IO ()
tablePut writer@(TableWriter path ref) key value =
  readIORef ref >>= \case
    Nothing -> throwIO (TableError path "a row after the file was closed")
    Just handle -> do
      status <- unsafeUseAsCStringLen key $ \(k, kn) -> unsafeUseAsCStringLen value $ \(v, vn) ->
        c_put handle (castPtr k) (fromIntegral kn) (castPtr v) (fromIntegral vn)
      when (status /= 0) $ do
        _ <- close writer
        throwIO (TableError path "a row was refused")

-- | Runs a call that gives its error in its last argument, and throws it.
checked :: FilePath -> (Ptr CString -> IO CInt) -> IO ()
checked path call = alloca $ \err -> do
  poke err nullPtr
  status <- call err
  message <- peek err
  when (status /= 0 || message /= nullPtr) $ do
    text <- if message == nullPtr then pure "the writer failed" else peekCString message
    when (message /= nullPtr) (c_free message)
    throwIO (TableError path text)

foreign import ccall safe "haskoin_store_table.h haskoin_store_table_txs"
  c_txs :: CString -> Ptr TableOptions -> Ptr Word8 -> CSize -> Ptr CSize -> Ptr CString -> IO CInt

foreign import ccall safe "haskoin_store_table.h haskoin_store_table_addresses"
  c_addresses ::
    CString ->
    Ptr TableOptions ->
    CString ->
    Ptr TableOptions ->
    Ptr Word8 ->
    CSize ->
    CString ->
    Ptr Word64 ->
    CSize ->
    Word32 ->
    Ptr CSize ->
    Ptr CSize ->
    Ptr CString ->
    IO CInt

foreign import ccall safe "haskoin_store_table.h haskoin_store_table_spread"
  c_spread ::
    Ptr Word8 ->
    CSize ->
    Ptr Word8 ->
    Word64 ->
    Word64 ->
    Ptr Word64 ->
    CSize ->
    Ptr Word64 ->
    CSize ->
    Ptr Word8 ->
    CSize ->
    Word32 ->
    Ptr Word8 ->
    Ptr Word64 ->
    Ptr CString ->
    IO CInt

foreign import ccall safe "haskoin_store_table.h haskoin_store_table_spenders"
  c_spenders ::
    CString ->
    Ptr TableOptions ->
    Ptr Word8 ->
    Word32 ->
    CSize ->
    Ptr Word64 ->
    Ptr Word64 ->
    Ptr Word8 ->
    Ptr Word64 ->
    CSize ->
    Ptr CSize ->
    Ptr CString ->
    IO CInt

foreign import ccall safe "haskoin_store_table.h haskoin_store_table_addr_outs"
  c_addr_outs ::
    CString ->
    Ptr TableOptions ->
    Ptr Word8 ->
    CSize ->
    Ptr CSize ->
    Ptr CString ->
    IO CInt

foreign import ccall unsafe "haskoin_store_table.h haskoin_store_table_open"
  c_open :: CString -> Ptr TableOptions -> IO (Ptr ())

foreign import ccall unsafe "haskoin_store_table.h haskoin_store_table_put"
  c_put :: Ptr () -> Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> IO CInt

foreign import ccall safe "haskoin_store_table.h haskoin_store_table_close"
  c_close :: Ptr () -> Ptr CSize -> Ptr CString -> IO CInt

foreign import ccall unsafe "haskoin_store_table.h haskoin_store_table_free"
  c_free :: CString -> IO ()
