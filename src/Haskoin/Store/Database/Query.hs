-- |
-- Module      : Haskoin.Store.Database.Query
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Queries against the RocksDB database, as plain functions in 'IO' that take
-- the t'DatabaseReader' as their first argument.
--
-- They read the chain, which is all that the database has: the mempool is
-- the pool that the fleet shares in Redis. "Haskoin.Store.Database.Query.Pooled"
-- puts the two together, and is what the store answers with.
--
-- = Why plain functions
--
-- A function that takes the reader and runs in 'IO' can be called from
-- anywhere, needs no instance or monad stack, and says in its type exactly
-- what it reads from.
--
-- Streams are still conduits, run in 'IO': they are a good fit for merging the
-- sorted indices of many addresses and reading only as far as a page needs.
module Haskoin.Store.Database.Query
  ( -- * Blocks
    getBestBlock,
    getBlocksAtHeight,
    getBlockHead,
    getBlock,
    blockTxIds,
    txIdPages,
    txIdsFrom,

    -- * Histories of addresses
    getHistoryRow,
    rowEntries,
    Places,
    withPlaces,
    placeOf,
    placeAt,
    chainPlacesC,
    startNumber,
    historyC,
    historySkipC,
    historyPages,
    chainRefsC,

    -- * Transactions
    getTxRef,
    getTxRefs,
    getTxIdsAt,
    getTxIdsIn,
    getChainSpender,
    chainSpendersOf,
    withChainSpenders,

    -- * Addresses
    getBalance,
    getTokBal,
    getAddressTokens,
    withCategoryHolders,
    getBalances,
    getUnspent,

    -- * Extended public keys

    -- * Building blocks

    -- | What the queries above are made of, for the queries of
    -- "Haskoin.Store.Database.Query.Pooled", which read the same column
    -- families for the part of their answers that is in the chain.
    count,
    withManyIters,
    withLazyIters,
    lazyIters,
    getTxHeads,
    getEntryHeads,
    getEntriesFrom,
    getSpanEntries,
    retrieveManyCF,
    scan,
    scanFrom,
    scanPast,
    scanPastList,
    scanPastPages,
    joinConduits,
    usedAddresses,
  )
where

import Conduit
  ( ConduitT,
    await,
    concatMapC,
    liftIO,
    mapMC,
    runConduit,
    sinkList,
    takeWhileC,
    yield,
    (.|),
  )
import Control.Exception (Exception (..), mask_, throwIO)
import Control.Monad (forM, forM_, replicateM_, when, (>=>))
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (Serial)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Database.RocksDB
  ( ChunkConfig (..),
    ColumnFamily,
    IterConfig (..),
    Iterator,
    createIteratorConfig,
    defaultChunkConfig,
    defaultIterConfig,
    getCF,
    iterChunk,
    iterEntry,
    iterNext,
    iterSeek,
    multiGetCF,
    multiGetPartsCF,
    prefixUpperBound,
    withIterConfig,
  )
import Database.RocksDB.Query
  ( KeyValue,
    matchingAsListCF,
  )
import Haskoin
  ( Address,
    BlockHash,
    BlockHeight,
    KnownNetwork,
    OutPoint (..),
    Tx (..),
    TxHash,
    blockHashToHex,
  )
import Haskoin.Store.BlockHead (BlockHead (..), txIdChunk, withTxIds)
import Haskoin.Store.Common
  ( Limits (..),
    Pages (..),
    applyLimitsC,
    mergeDescGroups,
    orderedPages,
  )
import Haskoin.Store.Data
import Haskoin.Store.Database.BlockTable (BlockTable, Row (..), heightOfNumber, rowAt)
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Small (decodeSmall, encodeSmall, retrieve, retrieveCF)
import Haskoin.Store.Database.Types
import Haskoin.Store.Exception (bracket, bracket_)
import Haskoin.Store.Web.Pieces (pageSpans)
import System.Metrics.StatsD (decrementGauge, incrementCounter, incrementGauge)

-- | Count something in the metrics, if they are enabled.
count :: DatabaseReader n -> (DataMetrics -> IO ()) -> IO ()
count r f = mapM_ f r.metrics

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | Hash of the best block, if the database has any.
getBestBlock :: DatabaseReader n -> IO (Maybe BlockHash)
getBestBlock r = do
  count r $ \s -> incrementCounter s.dataBestCount 1
  retrieve r.db BestKey

-- | Hashes of the blocks at a height, of the main chain and of side chains.
getBlocksAtHeight :: DatabaseReader n -> BlockHeight -> IO [BlockHash]
getBlocksAtHeight r h =
  retrieveCF r.db (heightCF r.db) (HeightKey h) >>= \case
    Nothing -> return []
    Just (HeightVal ls) -> do
      count r $ \s -> incrementCounter s.dataBlockCount (length ls)
      return ls

-- | The head of a block: all that the database keeps of it under its key,
-- without the ids of its transactions. What most reads of a block want: its
-- height, its header, its time, how many transactions it has.
getBlockHead :: DatabaseReader n -> BlockHash -> IO (Maybe BlockHead)
getBlockHead r h = do
  found <- retrieveCF r.db (blockCF r.db) (BlockKey h)
  forM_ found $ \_ -> count r $ \s -> incrementCounter s.dataBlockCount 1
  return found

-- | The entries of the row of the history of an address in a span, newest
-- first, with the merge records that RocksDB has for it applied; none for
-- a row that is not there. A row that does not decode is an error: the
-- database contradicts itself.
getHistoryRow :: (KnownNetwork n) => DatabaseReader n -> Address n -> Word32 -> IO [Entry]
getHistoryRow r a sp =
  retrieveCF r.db (addrTxCF r.db) (AddrTxKey a sp) >>= \case
    Nothing -> return []
    Just row -> rowEntries r a sp row

-- | The entries of a row of the history of an address, as 'getHistoryRow'
-- reads them: an error when they do not decode.
rowEntries :: DatabaseReader n -> Address n -> Word32 -> HistoryRow -> IO [Entry]
rowEntries r a sp (HistoryRow bytes) =
  case decodeEntries r.spanBits sp bytes of
    Right es -> return es
    Left e -> throwIO (userError ("row of the history of " <> show a <> ", span " <> show sp <> ": " <> e))

-- | What finds the block of numbers (see t'NumberKey'): an iterator on the
-- column family @number@, and the blocks that it found, by the number of
-- their first transaction, each with the first number after it and its
-- height. For the numbers of the rows of a page, which are mostly of a few
-- blocks.
data Places
  = -- | the table of the view of the reader, which has every block
    InTable !BlockTable !(IORef Found)
  | -- | an iterator, for a reader of no view
    Seeking !Seek

-- | The block that the last number looked up in the table was in: the
-- numbers of a history come many to a block, newest first, and the next
-- one is most often in the same block, which this finds with no search
-- and no new hash.
data Found = Found !Word64 !Word64 !BlockHeight !BlockHash | NoneFound

-- | An iterator on the column family @number@, and the blocks that it found.
data Seek = Seek
  { iter :: !Iterator,
    -- the first number of each block found, with the highest number found
    -- in it
    known :: !(IORef (Map.Map Word64 (Word64, BlockHeight, BlockHash)))
  }

-- | Run an action with a t'Places' of the database of a reader: its
-- table, if it is a reader of a view, or else an iterator.
withPlaces :: DatabaseReader n -> (Places -> IO a) -> IO a
withPlaces r f = case r.table of
  Just table -> newIORef NoneFound >>= f . InTable table
  Nothing ->
    bracket_ (gauge r 1) (gauge r (-1)) $
      withIterConfig r.db (Just (numberCF r.db)) defaultIterConfig $ \it -> do
        known <- newIORef Map.empty
        f (Seeking Seek {iter = it, known})

-- | The place in the chain of the transaction of a number: the block of
-- the main chain that holds it, found in the table, or else with one seek
-- in the column family @number@ (the key of the number, every bit turned,
-- lands on the newest block whose first number is not above it), and its
-- position there. A number of no block is an error: the database
-- contradicts itself.
placeOf :: Places -> Word64 -> IO BlockRef
placeOf p n = fst <$> placeAt p n

-- | 'placeOf' with the hash of the block of the main chain that holds it.
placeAt :: Places -> Word64 -> IO (BlockRef, BlockHash)
placeAt (InTable table last') n =
  readIORef last' >>= \case
    Found first end height hash | n >= first && n < end -> return (at first height, hash)
    _ -> case heightOfNumber table n of
      Just height
        | Just row <- rowAt table height -> do
            writeIORef last' (Found row.first (row.first + fromIntegral row.count) height row.hash)
            return (at row.first height, row.hash)
      _ -> throwIO (NumberUnknown n)
  where
    at first height = BlockRef {height, position = fromIntegral (n - first)}
placeAt (Seeking p) n =
  readIORef p.known >>= \known -> case Map.lookupLE n known of
    -- a number of a block already found, at or below the highest number
    -- that was found in it: in it, as no block starts between the two
    Just (first, (seen, height, hash)) | n <= seen -> return (at first height, hash)
    _ -> do
      iterSeek p.iter (encodeSmall (NumberKey n))
      (first, NumberVal {height, hash}) <- entry >>= maybe (throwIO (NumberUnknown n)) return
      modifyIORef' p.known (Map.insertWith (\(a, _, _) (b, _, _) -> (max a b, height, hash)) first (n, height, hash))
      return (at first height, hash)
  where
    at first height = BlockRef {height, position = fromIntegral (n - first)}
    entry =
      iterEntry p.iter >>= \case
        Nothing -> return Nothing
        Just (k, v) -> case (decodeSmall k, decodeSmall v) of
          (Right (NumberKey first), Right val) -> return (Just (first, val))
          _ -> throwIO (NumberUnknown n)

-- | A number of a history that the column family @number@ has no block
-- for: the database contradicts itself.
newtype NumberUnknown = NumberUnknown Word64
  deriving (Eq, Show)

instance Exception NumberUnknown where
  displayException (NumberUnknown n) =
    "The database has a row of a history with the number " <> show n <> ", which no block of the main chain holds"

-- | The number of the last transaction of the main chain at or before a
-- place: where a list that starts at the place starts in the histories.
-- 'Nothing' when the main chain has no block at its height, which is then
-- above the best block: the whole history is below the place. A place of
-- the pool is above every number.
startNumber :: DatabaseReader n -> BlockRef -> IO (Maybe Word64)
startNumber r = \case
  BlockRef {height, position}
    | Just table <- r.table -> return $ case rowAt table height of
        Just b
          | b.count > 0 -> Just (b.first + fromIntegral (min position (b.count - 1)))
          | otherwise -> Just b.first
        Nothing -> Nothing
  BlockRef {height, position} -> do
    heads <- catMaybes <$> (getBlocksAtHeight r height >>= mapM (getBlockHead r))
    return $ case filter (.main) heads of
      b : _
        | b.count > 0 -> Just (b.first + fromIntegral (min (fromIntegral position) (b.count - 1)))
        | otherwise -> Just b.first
      [] -> Nothing
  MemRef {} -> return Nothing

-- | The entries of the history of an address, newest first, from a number
-- down, or from its newest if none: the rows of the address in the order
-- of their keys, newest span first, each from its front.
historyC :: (KnownNetwork n) => DatabaseReader n -> Iterator -> Address n -> Maybe Word64 -> ConduitT i Entry IO ()
historyC r it a start = historySkipC r it a start 0

-- | The entries of the history of an address as 'historyC' gives them,
-- after so many are passed over: a row whose entries are all passed over
-- is counted ('countEntries'), not decoded, and the row where the offset
-- ends is the first that is decoded.
historySkipC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Iterator ->
  Address n ->
  Maybe Word64 ->
  Int ->
  ConduitT i Entry IO ()
historySkipC r it a start skip = rows .| go skip
  where
    rows = case start of
      Nothing -> scan it (AddrTxKeyA a)
      -- a number past every span (a start above the best block) is above
      -- the whole history
      Just n
        | n `shiftR` r.spanBits > fromIntegral maxSpan -> scan it (AddrTxKeyA a)
        | otherwise -> scanFrom it (AddrTxKeyA a) (AddrTxKey a (spanOf r.spanBits n))
    go n =
      await >>= \case
        Nothing -> return ()
        Just row@(AddrTxKey _ sp, HistoryRow bytes)
          | n > 0,
            maybe True ((/= sp) . spanOf r.spanBits) start,
            Right c <- countEntries bytes,
            c <= n ->
              go (n - c)
          | otherwise -> entries row n >>= go
        Just _ -> go n
    -- the entries of a row after so many, decoded as they are taken: what
    -- is left to pass over after the row
    entries (AddrTxKey _ sp, HistoryRow bytes) n = each (newestEntries r.spanBits sp bytes) n
      where
        each [] k = return k
        each (Left e : _) _ =
          liftIO (throwIO (userError ("row of the history of " <> show a <> ", span " <> show sp <> ": " <> e)))
        each (Right e : es) k
          | not (keep e) = each es k
          | k > 0 = each es (k - 1)
          | otherwise = yield e >> each es 0
    entries _ n = return n
    keep :: Entry -> Bool
    keep e = maybe True (e.number <=) start

-- | The numbers of the history of an address as 'historySkipC' gives
-- them, at most so many (none for no limit), in pages of so many, each
-- made into items by an action: the first page now, each later one when
-- its action runs, in order ('orderedPages'), from where the one before it
-- stopped. One strict loop over the rows for each page, with the numbers
-- of a row in one array ('rowNumbers'): no conduit, and no value on the
-- heap for each entry, which the collections of the young heap copied
-- while a page of a long history was read. The iterator must stay open
-- until the last page is read.
historyPages ::
  forall n b.
  (KnownNetwork n) =>
  DatabaseReader n ->
  Iterator ->
  Address n ->
  Maybe Word64 ->
  Int ->
  Int ->
  Int ->
  (VU.Vector Word64 -> IO [b]) ->
  IO (Pages b)
historyPages r it a start skip most size make = do
  iterSeek it (encodeSmall seekKey)
  (first, next) <- page (Left skip) VU.empty (if most <= 0 then maxBound else most)
  firstItems <- make first
  case next of
    Nothing -> return (Pages firstItems [])
    Just s -> Pages firstItems <$> orderedPages s step
  where
    seekKey = case start of
      Just n | n `shiftR` r.spanBits <= fromIntegral maxSpan -> AddrTxKey a (spanOf r.spanBits n)
      _ -> AddrTxKeyA a
    prefix = encodeSmall (AddrTxKeyA a)
    step (held, left) =
      page (Right ()) held left >>= \case
        (numbers, next)
          | VU.null numbers -> return Nothing
          | otherwise -> return (Just (make numbers, next))
    -- a page of at most @size@ numbers within what is left of the limit:
    -- the numbers held from the rows read before, then rows until it is
    -- full; and what is held and left after it, if there may be more
    page skipping held left = go skipping [held] (VU.length held)
      where
        want = min size left
        go skipping' acc !got
          | got >= want = done acc True
          | otherwise = do
              (rows, more) <-
                iterChunk it defaultChunkConfig {chunkPrefix = prefix, chunkEntries = 64, chunkBytes = 1_048_576}
              (skipping'', acc', got') <- eat skipping' acc got rows
              if more then go skipping'' acc' got' else done acc' False
        done acc more =
          -- one array is sliced, not copied: a row of a busy address
          -- holds the numbers of many pages
          let numbers = case filter (not . VU.null) acc of
                [one] -> one
                some -> VU.concat (reverse some)
              (shown, kept) = VU.splitAt want numbers
              left' = left - VU.length shown
           in return (shown, if (more || not (VU.null kept)) && left' > 0 then Just (kept, left') else Nothing)
    -- the numbers of rows, newest first, after the offset if it is not
    -- used up: a row whose numbers are all passed over is counted, not
    -- decoded, unless it is the row of the start
    eat skipping acc !got [] = return (skipping, acc, got)
    eat skipping acc !got ((k, v) : rows) = case decodeSmall @(AddrTxKey n) k of
      Right (AddrTxKey _ sp) -> case skipping of
        Left n
          | n > 0,
            maybe True ((/= sp) . spanOf r.spanBits) start,
            Right c <- countEntries v,
            c <= n ->
              eat (Left (n - c)) acc got rows
        _ -> do
          numbers <- either (throwIO . userError . bad sp) return (rowNumbers r.spanBits sp v)
          let kept = maybe numbers (\s -> VU.dropWhile (> s) numbers) start
              n = either id (const 0) skipping
              shown = VU.drop n kept
              -- the offset may pass over this row and go on into the next
              skipping' = if n > VU.length kept then Left (n - VU.length kept) else Right ()
          eat skipping' (shown : acc) (got + VU.length shown) rows
      _ -> eat skipping acc got rows
    bad sp e = "row of the history of " <> show a <> ", span " <> show sp <> ": " <> e

-- | The places of the transactions of the history of an address, newest
-- first, from a number down ('historyC').
chainRefsC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Places ->
  Iterator ->
  Address n ->
  Maybe Word64 ->
  ConduitT i BlockRef IO ()
chainRefsC r p it a start = historyC r it a start .| mapMC (placeOf p . (.number))

-- | 'chainRefsC' with the hash of the block of each.
chainPlacesC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Places ->
  Iterator ->
  Address n ->
  Maybe Word64 ->
  ConduitT i (BlockRef, BlockHash) IO ()
chainPlacesC r p it a start = historyC r it a start .| mapMC (placeAt p . (.number))

-- | Data of a block, with the ids of all its transactions: its head, and
-- all the chunks of its ids in one multi-get ('blockTxIds'). For the
-- answers that give a block whole; those that list its transactions read
-- them a page at a time ('txIdPages').
getBlock :: DatabaseReader n -> BlockHash -> IO (Maybe (BlockData n))
getBlock r h =
  getBlockHead r h >>= \case
    Nothing -> return Nothing
    Just b -> Just . withTxIds b <$> blockTxIds r h b.count

-- | The chunks of the ids of a block are not all in the database: the
-- hash of the block, and the first chunk missing. The head of the block
-- says that it has them: the database contradicts itself.
data TxIdsMissing = TxIdsMissing !BlockHash !Word32
  deriving (Eq, Show)

instance Exception TxIdsMissing where
  displayException (TxIdsMissing h k) =
    "The database has the head of block " <> show (blockHashToHex h) <> " and not chunk " <> show k <> " of its ids"

-- | The ids of all the transactions of a block of so many transactions,
-- in its order: all its chunks, in one multi-get. Throws @TxIdsMissing@
-- if a chunk is not there.
blockTxIds :: DatabaseReader n -> BlockHash -> Int -> IO [TxHash]
blockTxIds r h n = txIdsFrom r h 0 n

-- | The ids of the transactions of a block, in pages of the size given:
-- one action a page, in the order of the block, each of which reads only
-- the chunks that hold its ids. The actions are independent of each
-- other: they may run in any order, at once, or not at all. The block has
-- the hash and the count of transactions given, from its head.
txIdPages :: DatabaseReader n -> BlockHash -> Int -> Int -> [IO [TxHash]]
txIdPages r h n size = [txIdsFrom r h start k | (start, k) <- pageSpans size n]

-- | The ids of so many transactions of a block from a position, read from
-- the chunks that hold them. Throws @TxIdsMissing@ if a chunk is not
-- there.
txIdsFrom :: DatabaseReader n -> BlockHash -> Int -> Int -> IO [TxHash]
txIdsFrom r h start n
  | n <= 0 = return []
  | otherwise = do
      let first = start `div` txIdChunk
          lastChunk = (start + n - 1) `div` txIdChunk
          numbers = [fromIntegral first .. fromIntegral lastChunk]
      found <- retrieveManyCF r (blockCF r.db) [BlockTxsKey h k | k <- numbers]
      either throwIO (return . concat) (idsOf [] (zip numbers found))
  where
    -- of each chunk, only the ids of the positions asked; a pure loop
    -- with no frame for each chunk
    idsOf acc [] = Right (reverse acc)
    idsOf acc ((k, Just c) : rest) =
      let base = fromIntegral k * txIdChunk
          from = max start base
          to = min (start + n) (base + txIdChunk)
       in case chunkTxIdsIn (from - base) (to - from) c of
            Right ids -> idsOf (ids : acc) rest
            Left e -> Left (toException (userError e))
    idsOf _ ((k, Nothing) : _) = Left (toException (TxIdsMissing h k))

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | Where a confirmed transaction is in the chain, if it is: its record,
-- under t'TxKey'. Its body is in the node's files
-- ("Haskoin.Store.Database.Bodies").
getTxRef :: DatabaseReader n -> TxHash -> IO (Maybe BlockRef)
getTxRef r th = do
  count r $ \s -> incrementCounter s.dataTxCount 1
  retrieveCF r.db (txCF r.db) (TxKey th)

-- | A place in the chain where the database has a row, of the history of
-- an address or of a spender, and where the main chain has no
-- transaction: the database contradicts itself.
newtype PlaceUnknown = PlaceUnknown BlockRef
  deriving (Eq, Show)

instance Exception PlaceUnknown where
  displayException (PlaceUnknown ref) =
    "The database has a row of the chain at " <> show ref <> ", where no block of the main chain has a transaction"

-- | The ids of the transactions of the main chain at some places, in the
-- same order: the spenders name a transaction by its place alone, and so
-- do the histories once their numbers are placed ('placeOf'). Each block is read
-- once, and only the chunks of its ids that hold the places asked for.
-- Throws @PlaceUnknown@ for a place where the main chain has no
-- transaction.
--
-- The blocks at the heights are one multi-get, the head of the first
-- block of each height another, and the chunks a third: a page of a
-- hundred rows in a hundred blocks is three reads, not three hundred.
-- | 'getTxIdsAt' for places whose block of the main chain is known
-- ('placeAt'): only the chunks of ids are read, in one multi-get of the
-- 32 bytes of each id.
getTxIdsIn :: DatabaseReader n -> [(BlockHash, BlockRef)] -> IO [TxHash]
getTxIdsIn _ [] = return []
getTxIdsIn r refs = do
  -- of each chunk only the 32 bytes of each place asked are copied out
  -- of the database, and a chunk asked twice in a row is looked up once
  parts <- multiGetPartsCF r.db (blockCF r.db) 32 (asked Nothing refs)
  ids [] refs parts
  where
    chunkOf (h, b) = (h, b.position `div` fromIntegral txIdChunk)
    keyOf ref | (h, k) <- chunkOf ref = BlockTxsKey h (fromIntegral k)
    offsetOf (_, b) = 32 * (fromIntegral b.position `mod` txIdChunk)
    -- the key of a chunk is written once for the places in a row that
    -- are in it: the transactions of a busy address come many to a block
    asked _ [] = []
    asked before (ref : more)
      | Just (chunk, key) <- before, chunk == chunkOf ref = (key, offsetOf ref) : asked before more
      | otherwise =
          let !key = encodeSmall (keyOf ref)
           in (key, offsetOf ref) : asked (Just (chunkOf ref, key)) more
    -- a loop that keeps no frame for each id: a page may hold many
    ids acc (ref : more) (part : parts) = do
      !t <- idOf ref part
      ids (t : acc) more parts
    ids acc _ _ = return (reverse acc)
    idOf ref Nothing | BlockTxsKey h k <- keyOf ref = throwIO (TxIdsMissing h k)
    idOf (_, b) (Just bytes)
      | BS.length bytes == 32, Right t <- decodeSmall bytes = return t
      | otherwise = throwIO (PlaceUnknown b)

getTxIdsAt :: DatabaseReader n -> [BlockRef] -> IO [TxHash]
getTxIdsAt _ [] = return []
getTxIdsAt r@DatabaseReader {table = Just table} refs =
  -- the blocks from the table of the view, and of each chunk only the 32
  -- bytes of each place asked
  getTxIdsIn r =<< mapM placed refs
  where
    placed ref = case ref of
      BlockRef {height, position}
        | Just row <- rowAt table height,
          position < row.count ->
            return (row.hash, ref)
      _ -> throwIO (PlaceUnknown ref)
getTxIdsAt r refs = do
  -- runs of the refs at one height, in their order: a page of a busy
  -- address has many refs in each block
  runs <- either throwIO return (runsOf refs)
  let heights = Set.toList (Set.fromList (map fst runs))
  mains <- case r.table of
    -- the blocks from the table of the view
    Just table ->
      return [(height, (row.hash, fromIntegral row.count)) | height <- heights, Just row <- [rowAt table height]]
    -- the blocks at each height, and the head of the first of each, in
    -- one multi-get each: the first is nearly always the block of the
    -- main chain
    Nothing -> do
      lists <- retrieveManyCF r (heightCF r.db) [HeightKey height | height <- heights]
      let wanted = [(height, hs) | (height, Just (HeightVal hs@(_ : _))) <- zip heights lists]
      heads :: [Maybe BlockHead] <- retrieveManyCF r (blockCF r.db) [BlockKey h | (_, h : _) <- wanted]
      count r $ \s -> incrementCounter s.dataBlockCount (length heads)
      fmap catMaybes . forM (zip wanted heads) $ \case
        ((height, h : _), Just b) | b.main -> return (Just (height, (h, b.count)))
        ((height, hs), _) -> fmap (\(h, b) -> (height, (h, b.count))) <$> mainOf (drop 1 hs)
  let mainAt = Map.fromList mains
      -- the chunks of all the places, in one multi-get
      keys =
        Set.toList . Set.fromList $
          [ BlockTxsKey h (fromIntegral c)
          | (height, ps) <- runs,
            Just (h, n) <- [Map.lookup height mainAt],
            c <- dedup [fromIntegral p `div` txIdChunk | p <- ps, fromIntegral p < n]
          ]
  chunks <- retrieveManyCF r (blockCF r.db) keys
  byKey <- fmap Map.fromList $ forM (zip keys chunks) $ \case
    (key, Just (TxIdChunk c)) -> return (key, c)
    (BlockTxsKey h k, Nothing) -> throwIO (TxIdsMissing h k)
  -- of each chunk, only the 32 bytes of each place asked
  let idAt height p = case Map.lookup height mainAt of
        Just (h, n)
          | fromIntegral p < n,
            Just c <- Map.lookup (BlockTxsKey h (fromIntegral (fromIntegral p `div` txIdChunk))) byKey,
            o <- 32 * (fromIntegral p `mod` txIdChunk),
            BS.length c >= o + 32,
            Right t <- decodeSmall (BS.take 32 (BS.drop o c)) ->
              Right t
        _ -> Left (PlaceUnknown BlockRef {height, position = p})
  either throwIO return (sequence [idAt height p | (height, ps) <- runs, p <- ps])
  where
    dedup = \case
      x : y : more | x == y -> dedup (y : more)
      x : more -> x : dedup more
      [] -> []
    runsOf = \case
      [] -> Right []
      BlockRef {height, position} : more -> go height [position] more
      ref : _ -> Left (PlaceUnknown ref)
    go height ps = \case
      BlockRef {height = h, position} : more
        | h == height -> go height (position : ps) more
        | otherwise -> ((height, reverse ps) :) <$> go h [position] more
      [] -> Right [(height, reverse ps)]
      ref : _ -> Left (PlaceUnknown ref)
    -- the block of the main chain among the others of a height
    mainOf = \case
      [] -> return Nothing
      h : hs ->
        getBlockHead r h >>= \case
          Just b | b.main -> return (Just (h, b))
          _ -> mainOf hs

-- | Where each of some transactions is in the chain, in their order, read
-- with one multi-get.
getTxRefs :: DatabaseReader n -> [TxHash] -> IO [Maybe BlockRef]
getTxRefs r ths = do
  found <- retrieveManyCF r (txCF r.db) (map TxKey ths)
  count r $ \s -> incrementCounter s.dataTxCount (length (catMaybes found))
  return found

-- | The input of a block that spends an output, if one does: the place of
-- its transaction (under t'TxKey'), the key of the output (under t'SpenderKey'), and
-- the id of the spender in the row of its block.
getChainSpender :: DatabaseReader n -> OutPoint -> IO (Maybe Spender)
getChainSpender r p =
  getTxRef r p.hash >>= \case
    Nothing -> return Nothing
    Just ref ->
      retrieveCF r.db (spenderCF r.db) (SpenderKey ref p.index) >>= \case
        Nothing -> return Nothing
        Just v -> Just . head' <$> spendersOf r [v]
  where
    head' = \case
      [s] -> s
      _ -> error "One spender read for one place"

-- | The inputs of blocks that spend the outputs of the transaction at a
-- place, by output, read with one scan.
spendersAt :: DatabaseReader n -> BlockRef -> IO (IntMap.IntMap Spender)
spendersAt r ref = do
  rows <- matchingAsListCF r.db (spenderCF r.db) (SpenderKeyS ref)
  let outs = [(fromIntegral i, v) | (SpenderKey _ i, v) <- rows]
  IntMap.fromList . zip (map fst outs) <$> spendersOf r (map snd outs)

-- | The spenders of some inputs of blocks, in the same order, with the ids
-- of their transactions read in the rows of their blocks ('getTxIdsAt').
spendersOf :: DatabaseReader n -> [SpenderVal] -> IO [Spender]
spendersOf r vs = zipWith (\v h -> Spender h v.index) vs <$> getTxIdsAt r [v.block | v <- vs]

-- | Records of transactions, with the inputs of blocks that spend their
-- outputs added to whatever spenders the records have already
-- ('chainSpendersOf').
--
-- Each record comes with the hash of its transaction, which whoever read
-- it by its key has: working it out again from the record is two rounds
-- of SHA-256 over the whole transaction.
withChainSpenders :: DatabaseReader n -> [(TxHash, TxData n)] -> IO [TxData n]
withChainSpenders r tds = do
  chains <- chainSpendersOf r [td | (_, td) <- tds]
  return
    [ TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp (IntMap.union td.spenders chain)
    | ((_, td), chain) <- zip tds chains
    ]

-- | The inputs of blocks that spend the outputs of each transaction, by
-- output, in the order of the transactions: what @spendersAt@ gives
-- for each. The place of a transaction and the number of its outputs give
-- the keys of its outputs, all of which are read in one multi-get, and
-- the ids of all the spenders in one more read of their blocks. A scan
-- would need an iterator for each transaction. Only a transaction with more outputs than @wideTx@ is scanned,
-- so that a payout to thousands is not thousands of keys to ask for. A
-- transaction of the pool has no spender in the chain.
chainSpendersOf :: DatabaseReader n -> [TxData n] -> IO [IntMap.IntMap Spender]
chainSpendersOf _ [] = return []
chainSpendersOf r tds = do
  let keys td = case td.block of
        ref@BlockRef {} -> [SpenderKey ref i | i <- take (length td.tx.outputs) [0 ..]]
        MemRef {} -> []
      narrow td = length td.tx.outputs <= wideTx
      asked = concatMap keys (filter narrow tds)
  found <- case asked of
    [] -> return []
    _ -> retrieveManyCF r (spenderCF r.db) asked
  let spent = [(k, v) | (k, Just v) <- zip asked found]
  spenders <- spendersOf r (map snd spent)
  let byKey = Map.fromList (zip (map fst spent) spenders)
      keyed td = IntMap.fromList [(fromIntegral i, s) | k@(SpenderKey _ i) <- keys td, Just s <- [Map.lookup k byKey]]
  forM tds $ \td -> case td.block of
    MemRef {} -> return IntMap.empty
    ref
      | narrow td -> return (keyed td)
      | otherwise -> spendersAt r ref

-- | The number of outputs above which the spenders of a transaction are
-- read with a scan instead of by key.
wideTx :: Int
wideTx = 256

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | The tokens of a category that an address holds in the chain, if it
-- ever held any (CashTokens).
getTokBal :: (KnownNetwork n) => DatabaseReader n -> Address n -> TxHash -> IO (Maybe TokBalVal)
getTokBal r a c = retrieveCF r.db (tokBalCF r.db) (TokBalKey a c)

-- | Balance of an address, if it was ever used.
getBalance :: (KnownNetwork n) => DatabaseReader n -> Address n -> IO (Maybe (Balance n))
getBalance r a = do
  count r $ \s -> incrementCounter s.dataBalanceCount 1
  fmap (valToBalance a) <$> retrieveCF r.db (balanceCF r.db) (BalKey a)

-- | Balances of addresses, in the same order, read with one multi-get.
-- Addresses never used get a zero balance.
getBalances :: (KnownNetwork n) => DatabaseReader n -> [Address n] -> IO [Balance n]
getBalances _ [] = return []
getBalances r as = do
  count r $ \s -> incrementCounter s.dataBalanceCount (length as)
  vals <- retrieveManyCF r (balanceCF r.db) (map BalKey as)
  return (zipWith f as vals)
  where
    f a Nothing = zeroBalance a
    f a (Just v) = valToBalance a v

-- | Unspent output, if it exists and is unspent.
getUnspent :: (KnownNetwork n) => DatabaseReader n -> OutPoint -> IO (Maybe (Unspent n))
getUnspent r p =
  retrieveCF r.db (unspentCF r.db) (UnspentKey p) >>= \case
    Nothing -> return Nothing
    Just val -> do
      count r $ \s -> incrementCounter s.dataUnspentCount 1
      return (Just (valToUnspent p val))

-------------------------------------------------------------------------------
-- Tokens of Bitcoin Cash
-------------------------------------------------------------------------------

-- | The token balances of an address in the chain, one per category, in
-- the order of the categories' bytes.
getAddressTokens :: (KnownNetwork n) => DatabaseReader n -> Address n -> IO [(TxHash, TokBalVal)]
getAddressTokens r a =
  withIterCFStat r (tokBalCF r.db) (TokBalKeyA a) $ \it ->
    runConduit $ scan it (TokBalKeyA a) .| concatMapC (\case (TokBalKey _ c, v) -> [(c, v)]; _ -> []) .| sinkList

-- | The records of the holders of a category in the chain, one token
-- balance per address, in the order of the addresses' bytes, as a stream
-- that the consumer reads as far as it needs. A record stays when its
-- tokens are gone, so the stream has every address that ever held the
-- category: the consumer tells the present holders from the past ones
-- (@getTokenHolders@ of "Haskoin.Store.Database.Query.Pooled").
withCategoryHolders ::
  forall n a.
  (KnownNetwork n) =>
  DatabaseReader n ->
  TxHash ->
  (ConduitT () (Address n, TokBalVal) IO () -> IO a) ->
  IO a
withCategoryHolders r c f =
  withIterCFStat r (holderCF r.db) (HolderKeyC c :: HolderKey n) $ \it ->
    f (scan it (HolderKeyC c) .| concatMapC (\case (HolderKey _ a, v) -> [(a, v)]; _ -> []))

-------------------------------------------------------------------------------
-- Extended public keys
-------------------------------------------------------------------------------

-- | Addresses of the balances that were ever used.
usedAddresses :: [XPubBal n] -> [Address n]
usedAddresses = map (.address) . filter (not . nullBalance) . map (.balance)

-------------------------------------------------------------------------------
-- Iterators and multi-gets
-------------------------------------------------------------------------------

-- | Run an action with an iterator on a column family, counting it in the
-- metrics.
--
-- The iterator is for the keys that start with a prefix, and RocksDB
-- stops it where they end (@scanOf@).
withIterCFStat :: (Serial k) => DatabaseReader n -> ColumnFamily -> k -> (Iterator -> IO a) -> IO a
withIterCFStat r cf prefix f =
  bracket_ (gauge r 1) (gauge r (-1)) $ withIterConfig r.db (Just cf) (scanOf prefix) f

-- | An iterator for the keys that start with a prefix, such as those of one
-- address: one that RocksDB itself stops at the end of them.
--
-- A scan that stops by looking at the key that it has reached makes
-- RocksDB find that key first, and if the keys after the prefix were
-- deleted, it steps over the marker of every one of them to get there.
-- With an upper bound it stops at the bound. The layout of the chain keeps
-- such runs of deleted keys short, so the bound matters after a
-- reorganisation that reverts many blocks.
scanOf :: (Serial k) => k -> IterConfig
scanOf prefix = defaultIterConfig {upperBound = prefixUpperBound (encodeSmall prefix)}

-- | Run an action with this many iterators on a column family. They are
-- opened and closed in a single bracket rather than one bracket each: each
-- bracket leaves a frame on the stack, and every call into RocksDB through
-- an iterator walks the stack, so with one bracket per address an xpub of a
-- hundred addresses made each step of each iterator a hundred times slower.
--
-- There is one iterator for each of the prefixes given, in their order,
-- and each is bounded to the keys of its prefix (@scanOf@).
withManyIters :: (Serial k) => DatabaseReader n -> ColumnFamily -> [k] -> ([Iterator] -> IO a) -> IO a
withManyIters r cf prefixes f =
  bracket_ (gauge r i) (gauge r (negate i)) $
    bracket (newIORef []) (readIORef >=> sequence_) $ \ref -> do
      its <- forM prefixes $ \prefix -> mask_ $ do
        (it, destroy) <- createIteratorConfig r.db (Just cf) (scanOf prefix)
        modifyIORef' ref (destroy :)
        return it
      f its
  where
    i = length prefixes

-- | Run an action that opens iterators on a column family as it comes to
-- need them, each bounded to the keys of the prefix that it is asked for
-- (@scanOf@): for a merge of the lists of many addresses that reads only
-- those that its page reaches. They are closed together when the action
-- ends, in one bracket, for the reason that 'withManyIters' gives.
withLazyIters :: (Serial k) => DatabaseReader n -> ColumnFamily -> ((k -> IO Iterator) -> IO a) -> IO a
withLazyIters r cf f = bracket (lazyIters r cf) snd (f . fst)

-- | What 'withLazyIters' gives, for iterators that outlive the action that
-- opens them (those of a list read in pages while it is sent): the action
-- that opens one, and the one that closes all those opened, which the
-- caller must run once, when nothing reads them any more.
lazyIters :: (Serial k) => DatabaseReader n -> ColumnFamily -> IO (k -> IO Iterator, IO ())
lazyIters r cf = do
  ref <- newIORef []
  let open prefix = mask_ $ do
        (it, destroy) <- createIteratorConfig r.db (Just cf) (scanOf prefix)
        atomicModifyIORef' ref (\ds -> (destroy : ds, ()))
        gauge r 1
        return it
      close = do
        destroyers <- atomicModifyIORef' ref ([],)
        sequence_ destroyers
        gauge r (negate (length destroyers))
  return (open, close)

-- | The places in the chain of the newest transactions of each of some
-- addresses, at most so many of each, newest first, in the order of the
-- addresses: the newest entries of their histories (under t'AddrTxKey'),
-- each number turned into its place ('placeOf').
--
-- One iterator serves all the addresses, which are visited in the order of
-- their keys so that it only moves forward: opening one iterator for each
-- address costs far more than a seek, for a key of tens of thousands of
-- addresses.
getTxHeads :: (KnownNetwork n) => DatabaseReader n -> Int -> [Address n] -> IO [[BlockRef]]
getTxHeads _ _ [] = return []
getTxHeads r n as =
  withPlaces r $ \places -> getEntryHeads r n as >>= mapM (mapM (placeOf places . (.number)))

-- | The newest entries of the history of each address, at most so many,
-- newest first, in the order of the addresses: the heads of the tree of
-- an xpub ("Haskoin.Store.XPub.Tree"). One iterator, as 'getTxHeads'.
getEntryHeads :: forall n. (KnownNetwork n) => DatabaseReader n -> Int -> [Address n] -> IO [[Entry]]
getEntryHeads _ _ [] = return []
getEntryHeads r n as =
  withIterCFStat r (addrTxCF r.db) (AddrTxKeyS :: AddrTxKey n) $ \it -> do
    found <- forM keyed $ \(i, key, a) -> do
      iterSeek it key
      -- every row has an entry at least: n rows have the n newest
      (rows, _) <- iterChunk it defaultChunkConfig {chunkPrefix = encodeSmall (AddrTxKeyA a), chunkEntries = n}
      entries <- fmap concat . forM rows $ \(k, v) ->
        case (decodeSmall k :: Either String (AddrTxKey n), decodeSmall v) of
          (Right (AddrTxKey _ sp), Right row) -> rowEntries r a sp row
          _ -> throwIO (userError ("A row of the history of " <> show a <> " that does not decodeSmall"))
      return (i, take n entries)
    return (map snd (sortOn fst found))
  where
    keyed = sortOn (\(_, key, _) -> key) [(i, encodeSmall (AddrTxKeyA a), a) | (i, a) <- zip [0 :: Int ..] as]

-- | The entries of the history of each address with a number at or
-- above one, newest first, in the order of the addresses: the whole
-- history from 0. The entries of the ranges of a key
-- ("Haskoin.Store.XPub.Tree"). One iterator, as 'getTxHeads'.
getEntriesFrom :: forall n. (KnownNetwork n) => DatabaseReader n -> Word64 -> [Address n] -> IO [[Entry]]
getEntriesFrom _ _ [] = return []
getEntriesFrom r lo as =
  withIterCFStat r (addrTxCF r.db) (AddrTxKeyS :: AddrTxKey n) $ \it -> do
    found <- forM keyed $ \(i, _, a) ->
      (i,) <$> runConduit (historyC r it a Nothing .| takeWhileC ((>= lo) . (.number)) .| sinkList)
    return (map snd (sortOn fst found))
  where
    keyed = sortOn (\(_, key, _) -> key) [(i, encodeSmall (AddrTxKeyA a), a) | (i, a) <- zip [0 :: Int ..] as]

-- | The entries of each address in one span of numbers, in the order of
-- the addresses, each given by its bytes ('Data.Bytewise.encode', as the address lists
-- of a key hold them): the row of each, read with one multi-get, none for
-- an address without one. What a range of a key holds
-- ("Haskoin.Store.XPub.Tree"): a multi-get costs a lookup for each address,
-- where a scan would cost an iterator. The keys are made from the bytes
-- ('addrTxKeyBytes'), not encoded.
getSpanEntries :: forall n. (KnownNetwork n) => DatabaseReader n -> Word32 -> [ByteString] -> IO [[Entry]]
getSpanEntries _ _ [] = return []
getSpanEntries r sp as = do
  rows <- multiGetCF r.db (addrTxCF r.db) (map (addrTxKeyBytes sp) as)
  either (throwIO . userError) return (entriesOf [] (zip as rows))
  where
    -- a pure loop with no frame for each address: a key may have many
    entriesOf acc [] = Right (reverse acc)
    entriesOf acc ((_, Nothing) : rest) = entriesOf ([] : acc) rest
    entriesOf acc ((a, Just bytes) : rest) = case decodeEntries r.spanBits sp bytes of
      Right es -> entriesOf (es : acc) rest
      Left e -> Left ("row of the history of " <> named a <> ", span " <> show sp <> ": " <> e)
    named a = either (const (show a)) show (decodeSmall a :: Either String (Address n))

-- | Change the gauge of open iterators.
gauge :: DatabaseReader n -> Int -> IO ()
gauge r n = count r $ \s ->
  if n >= 0 then incrementGauge s.dataIters n else decrementGauge s.dataIters (negate n)

-- | Values of many keys of a column family, read with one multi-get, in
-- the order of the keys.
--
-- One key is read by itself: a multi-get is the slower way to read one
-- key, and most requests about one transaction or one address ask for one.
retrieveManyCF ::
  forall key value n.
  (KeyValue key value, Serial key, Serial value) =>
  DatabaseReader n ->
  ColumnFamily ->
  [key] ->
  IO [Maybe value]
retrieveManyCF r cf keys = map (fmap (valueOf (Declared @key @value))) <$> retrieveManyBytesCF r cf keys

-- | Proof that the values of a key are of a type ('KeyValue'). The readers
-- of this module ask for it: a value decoded as another type than the one
-- it was written as may be read wrong, as a list of block hashes was, whose
-- count is written with the most significant byte first.
data Declared key value where
  Declared :: (KeyValue key value) => Declared key value

-- | A value read at a key, decoded as the type that the key is declared
-- to have.
valueOf :: (Serial value) => Declared key value -> ByteString -> value
valueOf Declared = either error id . decodeSmall

-- | The bytes of the values of many keys, as 'retrieveManyCF' reads them,
-- for values that are read in part.
retrieveManyBytesCF :: (Serial key) => DatabaseReader n -> ColumnFamily -> [key] -> IO [Maybe ByteString]
retrieveManyBytesCF _ _ [] = return []
retrieveManyBytesCF r cf [key] = pure <$> getCF r.db cf (encodeSmall key)
retrieveManyBytesCF r cf keys = multiGetCF r.db cf (map encodeSmall keys)

-- | The entries of the keys that start with a prefix, read in chunks as
-- the consumer asks for them: what 'Database.RocksDB.Query.matching' does,
-- with each chunk read in a safe call into RocksDB.
-- The chunks start at 16 entries, so that a consumer that takes a few
-- makes the database read few, and grow four times at each call up to
-- 256, and to a mebibyte at most.
scan :: (KeyValue key value, Serial key, Serial value) => Iterator -> key -> ConduitT i (key, value) IO ()
scan it base = scanFrom it base base

-- | Like 'scan', but from the second key, or after it if it has no entry:
-- for the pages after the first, which seek straight to where they start.
scanFrom ::
  (KeyValue key value, Serial key, Serial value) =>
  Iterator ->
  key ->
  key ->
  ConduitT i (key, value) IO ()
scanFrom it base start = scanPast it base start 0

-- | Like 'scanFrom', after so many entries passed over: the iterator steps
-- over them, and neither copies nor decodes them.
scanPast ::
  forall key value i.
  (KeyValue key value, Serial key, Serial value) =>
  Iterator ->
  key ->
  key ->
  Int ->
  ConduitT i (key, value) IO ()
scanPast it base start skip = do
  liftIO (iterSeek it (encodeSmall start) >> replicateM_ skip (iterNext it))
  go 16
  where
    prefix = encodeSmall base
    go n = do
      let chunk = defaultChunkConfig {chunkPrefix = prefix, chunkEntries = n, chunkBytes = 1_048_576}
      (entries, more) <- liftIO (iterChunk it chunk)
      forM_ entries $ \(k, v) -> yield (either error id (decodeSmall k), valueOf (Declared @key @value) v)
      when more (go (min 256 (n * 4)))

-- | 'scanPast' read whole into a list, at most so many items (none for no
-- limit), each made by a function that may drop it: one strict loop over
-- the chunks of the iterator, without a conduit between the reads and the
-- list, for a long page.
scanPastList ::
  forall key value a.
  (KeyValue key value, Serial key, Serial value) =>
  Iterator ->
  key ->
  key ->
  Int ->
  Int ->
  (key -> value -> Maybe a) ->
  IO [a]
scanPastList it base start skip most make = do
  iterSeek it (encodeSmall start) >> replicateM_ skip (iterNext it)
  go 16 (if most <= 0 then maxBound else most) []
  where
    prefix = encodeSmall base
    go n left acc
      | left <= 0 = return (reverse acc)
      | otherwise = do
          let chunk = defaultChunkConfig {chunkPrefix = prefix, chunkEntries = min n left, chunkBytes = 1_048_576}
          (entries, more) <- iterChunk it chunk
          (left', acc') <- eat left acc entries
          if more && left' > 0 then go (min 256 (n * 4)) left' acc' else return (reverse acc')
    eat !left acc [] = return (left, acc)
    eat left acc ((k, v) : rest)
      | left <= 0 = return (left, acc)
      | otherwise = case make (either error id (decodeSmall k)) (valueOf (Declared @key @value) v) of
          Just !x -> eat (left - 1) (x : acc) rest
          Nothing -> eat left acc rest

-- | 'scanPastList' in pages of so many items (type t'Haskoin.Store.Common.Pages'): the first page read
-- now, each later one when its action runs, in order ('orderedPages'),
-- from where the one before it stopped. The iterator must stay open until
-- the last page is read. Each item is made from the bytes of its key and
-- value, and may be dropped; one strict loop per page, without a conduit.
scanPastPages ::
  (Serial key) =>
  Iterator ->
  key ->
  key ->
  Int ->
  Int ->
  Int ->
  (ByteString -> ByteString -> Maybe a) ->
  IO (Pages a)
scanPastPages it base start skip most size make = do
  iterSeek it (encodeSmall start) >> replicateM_ skip (iterNext it)
  (first, next) <- page (if most <= 0 then maxBound else most)
  case next of
    Nothing -> return (Pages first [])
    Just left -> Pages first <$> orderedPages left step
  where
    prefix = encodeSmall base
    step left =
      page left >>= \case
        ([], _) -> return Nothing
        (xs, next) -> return (Just (return xs, next))
    -- a page of at most @size@ items within what is left of the limit, and
    -- what is left after it if the index may hold more
    page left = go 0 []
      where
        want = min size left
        go !got acc = do
          let chunk = defaultChunkConfig {chunkPrefix = prefix, chunkEntries = want - got, chunkBytes = 1_048_576}
          (entries, more) <- iterChunk it chunk
          (got', acc') <- eat got acc entries
          if not more
            then return (reverse acc', Nothing)
            else
              if got' < want
                then go got' acc'
                else return (reverse acc', if left > got' then Just (left - got') else Nothing)
        eat !got acc [] = return (got, acc)
        eat got acc ((k, v) : rest) = case make k v of
          Just !x -> eat (got + 1) (x : acc) rest
          Nothing -> eat got acc rest

-- | Merge streams sorted newest first, drop duplicates, and apply the offset
-- and limit.
joinConduits :: (Ord k) => (o -> k) -> [ConduitT () o IO ()] -> Limits -> IO [o]
joinConduits key cs l =
  runConduit $ mergeDescGroups key key Nothing cs .| distinct Nothing .| applyLimitsC l .| sinkList
  where
    distinct seen =
      await >>= \case
        Nothing -> return ()
        Just x
          | seen == Just (key x) -> distinct seen
          | otherwise -> yield x >> distinct (Just (key x))
