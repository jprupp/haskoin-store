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
-- The queries used to be the methods of two classes, run in
-- @ReaderT DatabaseReader@, and reached the web server through more layers of
-- @ReaderT@ for the cache. Every caller then
-- had to live in a stack of monad transformers to ask the database anything,
-- and every layer had to lift or re-implement every method. A function that
-- takes the reader and runs in 'IO' can be called from anywhere, needs no
-- instance, and says in its type exactly what it reads from.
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
    TxIdsMissing (..),

    -- * Transactions
    getTxRef,
    getTxRefs,
    getTxIdsAt,
    PlaceUnknown (..),
    getChainSpender,
    chainSpendersOf,
    withChainSpenders,

    -- * Addresses
    getBalance,
    getBalVal,
    getHeld,
    withLazyIters,
    getHeadBelow,
    getTokBal,
    getAddressTokens,
    withCategoryHolders,
    getBalances,
    getUnspent,

    -- * Extended public keys
    getAddressesTxCount,

    -- * Building blocks

    -- | What the queries above are made of, for the queries of
    -- "Haskoin.Store.Database.Query.Pooled", which read the same column
    -- families for the part of their answers that is in the chain.
    count,
    withManyIters,
    withIterCFStat,
    retrieveManyCF,
    retrieveManyBytesCF,
    scan,
    scanFrom,
    joinConduits,
    usedAddresses,
  )
where

import Conduit
  ( ConduitT,
    concatMapC,
    liftIO,
    runConduit,
    sinkList,
    takeC,
    yield,
    (.|),
  )
import Control.Exception (Exception (..), mask_, throwIO)
import Control.Monad (forM, forM_, when, (>=>))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Default (def)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe)
import Data.Serialize (Serialize, decode, encode)
import Data.Set qualified as Set
import Data.Word (Word32)
import Database.RocksDB
  ( ChunkConfig (..),
    ColumnFamily,
    IterConfig (..),
    Iterator,
    createIteratorConfig,
    getCF,
    iterChunk,
    iterSeek,
    multiGetCF,
    prefixUpperBound,
    withIterConfig,
  )
import Database.RocksDB.Query
  ( matchingAsListCF,
    retrieve,
    retrieveCF,
  )
import Haskoin
  ( Address,
    BlockHash,
    BlockHeight,
    OutPoint (..),
    Tx (..),
    TxHash,
    blockHashToHex,
  )
import Haskoin.Store.BlockHead (BlockHead (..), txIdChunk, withTxIds)
import Haskoin.Store.Common
  ( Limits (..),
    applyLimitsC,
    joinDescStreams,
  )
import Haskoin.Store.Data
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Types
import Haskoin.Store.Exception (bracket, bracket_)
import Haskoin.Store.Web.Pieces (pageSpans)
import System.Metrics.StatsD (decrementGauge, incrementCounter, incrementGauge)

-- | Count something in the metrics, if they are enabled.
count :: DatabaseReader -> (DataMetrics -> IO ()) -> IO ()
count r f = mapM_ f r.metrics

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | Hash of the best block, if the database has any.
getBestBlock :: DatabaseReader -> IO (Maybe BlockHash)
getBestBlock r = do
  count r $ \s -> incrementCounter s.dataBestCount 1
  retrieve r.db BestKey

-- | Hashes of the blocks at a height, of the main chain and of side chains.
getBlocksAtHeight :: DatabaseReader -> BlockHeight -> IO [BlockHash]
getBlocksAtHeight r h =
  retrieveCF r.db (heightCF r.db) (HeightKey h) >>= \case
    Nothing -> return []
    Just ls -> do
      count r $ \s -> incrementCounter s.dataBlockCount (length ls)
      return ls

-- | The head of a block: all that the database keeps of it under its key,
-- without the ids of its transactions. What most reads of a block want: its
-- height, its header, its time, how many transactions it has.
getBlockHead :: DatabaseReader -> BlockHash -> IO (Maybe BlockHead)
getBlockHead r h = do
  found <- retrieveCF r.db (blockCF r.db) (BlockKey h)
  forM_ found $ \_ -> count r $ \s -> incrementCounter s.dataBlockCount 1
  return found

-- | Data of a block, with the ids of all its transactions: its head, and
-- all the chunks of its ids in one multi-get ('blockTxIds'). For the
-- answers that give a block whole; those that list its transactions read
-- them a page at a time ('txIdPages').
getBlock :: DatabaseReader -> BlockHash -> IO (Maybe BlockData)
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
-- in its order: all its chunks, in one multi-get. Throws t'TxIdsMissing'
-- if a chunk is not there.
blockTxIds :: DatabaseReader -> BlockHash -> Int -> IO [TxHash]
blockTxIds r h n = txIdsFrom r h 0 n

-- | The ids of the transactions of a block, in pages of the size given:
-- one action a page, in the order of the block, each of which reads only
-- the chunks that hold its ids. The actions are independent of each
-- other: they may run in any order, at once, or not at all. The block has
-- the hash and the count of transactions given, from its head.
txIdPages :: DatabaseReader -> BlockHash -> Int -> Int -> [IO [TxHash]]
txIdPages r h n size = [txIdsFrom r h start k | (start, k) <- pageSpans size n]

-- | The ids of so many transactions of a block from a position, read from
-- the chunks that hold them. Throws t'TxIdsMissing' if a chunk is not
-- there.
txIdsFrom :: DatabaseReader -> BlockHash -> Int -> Int -> IO [TxHash]
txIdsFrom r h start n
  | n <= 0 = return []
  | otherwise = do
      let first = start `div` txIdChunk
          lastChunk = (start + n - 1) `div` txIdChunk
          numbers = [fromIntegral first .. fromIntegral lastChunk]
      found <- retrieveManyCF r (blockCF r.db) [BlockTxsKey h k | k <- numbers]
      -- of each chunk, only the ids of the positions asked
      ids <- forM (zip numbers found) $ \case
        (k, Just c) ->
          let base = fromIntegral k * txIdChunk
              from = max start base
              to = min (start + n) (base + txIdChunk)
           in either (throwIO . userError) return (chunkTxIdsIn (from - base) (to - from) c)
        (k, Nothing) -> throwIO (TxIdsMissing h k)
      return (concat ids)

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | Where a confirmed transaction is in the chain, if it is: its record,
-- under t'TxKey'. Its body is in the node's files
-- ("Haskoin.Store.Database.Bodies").
getTxRef :: DatabaseReader -> TxHash -> IO (Maybe BlockRef)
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
-- same order: the rows of the history of an address and of the spenders
-- name a transaction by its place alone (under t'AddrTxKey'). Each block is read
-- once, and only the chunks of its ids that hold the places asked for.
-- Throws t'PlaceUnknown' for a place where the main chain has no
-- transaction.
--
-- The blocks at the heights are one multi-get, the head of the first
-- block of each height another, and the chunks a third: a page of a
-- hundred rows in a hundred blocks is three reads, not three hundred.
getTxIdsAt :: DatabaseReader -> [BlockRef] -> IO [TxHash]
getTxIdsAt _ [] = return []
getTxIdsAt r refs = do
  let asked = Map.toList (Map.fromListWith (<>) [(height, [position]) | BlockRef {height, position} <- refs])
  -- the blocks at each height, and the head of the first of each, in one
  -- multi-get each: the first is nearly always the block of the main chain
  lists <- retrieveManyCF r (heightCF r.db) [HeightKey height | (height, _) <- asked]
  let wanted = [(height, Set.toList (Set.fromList ps), hs) | ((height, ps), Just hs@(_ : _)) <- zip asked lists]
  heads :: [Maybe BlockHead] <- retrieveManyCF r (blockCF r.db) [BlockKey h | (_, _, h : _) <- wanted]
  count r $ \s -> incrementCounter s.dataBlockCount (length heads)
  mains <- fmap catMaybes . forM (zip wanted heads) $ \case
    ((height, ps, h : _), Just b) | b.main -> return (Just (height, ps, h, b.count))
    ((height, ps, hs), _) -> fmap (\(h, b) -> (height, ps, h, b.count)) <$> mainOf (drop 1 hs)
  -- the chunks of all the places, in one multi-get
  let chunked =
        [ (height, p, h, fromIntegral p `div` txIdChunk)
        | (height, ps, h, n) <- mains,
          p <- ps,
          fromIntegral p < n
        ]
      keys = Set.toList (Set.fromList [BlockTxsKey h (fromIntegral k) | (_, _, h, k) <- chunked])
  chunks <- retrieveManyCF r (blockCF r.db) keys
  byKey <- fmap Map.fromList $ forM (zip keys chunks) $ \case
    (key, Just c) -> return (key, c)
    (BlockTxsKey h k, Nothing) -> throwIO (TxIdsMissing h k)
  -- of each chunk, only the 32 bytes of each place asked
  byPlace <-
    fmap Map.fromList . sequence $
      [ either (throwIO . userError) (return . ((height, p),) . head') $
          chunkTxIdsIn (fromIntegral p - k * txIdChunk) 1 c
      | (height, p, h, k) <- chunked,
        Just c <- [Map.lookup (BlockTxsKey h (fromIntegral k)) byKey]
      ]
  forM refs $ \case
    ref@BlockRef {height, position}
      | Just h <- Map.lookup (height, position) byPlace -> return h
      | otherwise -> throwIO (PlaceUnknown ref)
    ref -> throwIO (PlaceUnknown ref)
  where
    head' = \case
      [x] -> x
      _ -> error "One id read for one place"
    -- the block of the main chain among the others of a height
    mainOf = \case
      [] -> return Nothing
      h : hs ->
        getBlockHead r h >>= \case
          Just b | b.main -> return (Just (h, b))
          _ -> mainOf hs

-- | Where each of some transactions is in the chain, in their order, read
-- with one multi-get.
getTxRefs :: DatabaseReader -> [TxHash] -> IO [Maybe BlockRef]
getTxRefs r ths = do
  found <- retrieveManyCF r (txCF r.db) (map TxKey ths)
  count r $ \s -> incrementCounter s.dataTxCount (length (catMaybes found))
  return found

-- | The input of a block that spends an output, if one does: the place of
-- its transaction (under t'TxKey'), the key of the output (under t'SpenderKey'), and
-- the id of the spender in the row of its block.
getChainSpender :: DatabaseReader -> OutPoint -> IO (Maybe Spender)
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
spendersAt :: DatabaseReader -> BlockRef -> IO (IntMap.IntMap Spender)
spendersAt r ref = do
  rows <- matchingAsListCF r.db (spenderCF r.db) (SpenderKeyS ref)
  let outs = [(fromIntegral i, v) | (SpenderKey _ i, v) <- rows]
  IntMap.fromList . zip (map fst outs) <$> spendersOf r (map snd outs)

-- | The spenders of some inputs of blocks, in the same order, with the ids
-- of their transactions read in the rows of their blocks ('getTxIdsAt').
spendersOf :: DatabaseReader -> [SpenderVal] -> IO [Spender]
spendersOf r vs = zipWith (\v h -> Spender h v.index) vs <$> getTxIdsAt r [v.block | v <- vs]

-- | Records of transactions, with the inputs of blocks that spend their
-- outputs added to whatever spenders the records have already
-- ('chainSpendersOf').
--
-- Each record comes with the hash of its transaction, which whoever read
-- it by its key has: working it out again from the record is two rounds
-- of SHA-256 over the whole transaction.
withChainSpenders :: DatabaseReader -> [(TxHash, TxData)] -> IO [TxData]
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
-- would need an iterator for each transaction, at ten microseconds
-- apiece. Only a transaction with more outputs than @wideTx@ is scanned,
-- so that a payout to thousands is not thousands of keys to ask for. A
-- transaction of the pool has no spender in the chain.
chainSpendersOf :: DatabaseReader -> [TxData] -> IO [IntMap.IntMap Spender]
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
getTokBal :: DatabaseReader -> Address -> TxHash -> IO (Maybe TokBalVal)
getTokBal r a c = retrieveCF r.db (tokBalCF r.db) (TokBalKey a c)

-- | Balance of an address, if it was ever used.
getBalance :: DatabaseReader -> Address -> IO (Maybe Balance)
getBalance r a = fmap (valToBalance a) <$> getBalVal r a

-- | Balance of an address as stored, with its head, if it was ever used.
getBalVal :: DatabaseReader -> Address -> IO (Maybe BalVal)
getBalVal r a = do
  count r $ \s -> incrementCounter s.dataBalanceCount 1
  retrieveCF r.db (balanceCF r.db) (BalKey a)

-- | Balances of addresses, in the same order, read with one multi-get.
-- Addresses never used get a zero balance.
getBalances :: DatabaseReader -> [Address] -> IO [Balance]
getBalances _ [] = return []
getBalances r as = do
  count r $ \s -> incrementCounter s.dataBalanceCount (length as)
  vals <- retrieveManyCF r (balanceCF r.db) (map BalKey as)
  return (zipWith f as vals)
  where
    f a Nothing = zeroBalance a
    f a (Just v) = valToBalance a v

-- | The balances of addresses as stored, heads included, in the same
-- order, read with one multi-get. Addresses never used get the default
-- value.
getHeld :: DatabaseReader -> [Address] -> IO [Held]
getHeld _ [] = return []
getHeld r as = do
  count r $ \s -> incrementCounter s.dataBalanceCount (length as)
  vals <- retrieveManyCF r (balanceCF r.db) (map BalKey as)
  return (zipWith (\a v -> Held {address = a, val = fromMaybe def v}) as vals)

-- | The places in the chain of the two newest transactions of an address
-- below a height, newest first, read from its index (under t'AddrTxKey'):
-- the head that its balance has once the transactions of that height and
-- above are taken out ('headSize' places at most).
getHeadBelow :: DatabaseReader -> Address -> BlockHeight -> IO [BlockRef]
getHeadBelow _ _ 0 = return []
getHeadBelow r a h =
  withIterCFStat r (addrTxCF r.db) (AddrTxKeyA a) $ \it ->
    runConduit $
      scanFrom it (AddrTxKeyA a) (AddrTxKey a BlockRef {height = h - 1, position = maxBound})
        .| concatMapC (\case (AddrTxKey _ b, ()) -> [b]; _ -> [])
        .| takeC headSize
        .| sinkList

-- | Unspent output, if it exists and is unspent.
getUnspent :: DatabaseReader -> OutPoint -> IO (Maybe Unspent)
getUnspent r p =
  retrieveCF r.db (unspentCF r.db) (UnspentKey p) >>= \case
    Nothing -> return Nothing
    Just val -> do
      count r $ \s -> incrementCounter s.dataUnspentCount 1
      return (Just (valToUnspent r.net p val))

-------------------------------------------------------------------------------
-- Tokens of Bitcoin Cash
-------------------------------------------------------------------------------

-- | The token balances of an address in the chain, one per category, in
-- the order of the categories' bytes.
getAddressTokens :: DatabaseReader -> Address -> IO [(TxHash, TokBalVal)]
getAddressTokens r a =
  withIterCFStat r (tokBalCF r.db) (TokBalKeyA a) $ \it ->
    runConduit $ scan it (TokBalKeyA a) .| concatMapC (\case (TokBalKey _ c, v) -> [(c, v)]; _ -> []) .| sinkList

-- | The records of the holders of a category in the chain, one token
-- balance per address, in the order of the addresses' bytes, as a stream
-- that the consumer reads as far as it needs. A record stays when its
-- tokens are gone, so the stream has every address that ever held the
-- category: the consumer tells the present holders from the past ones
-- (@getTokenHolders@ of "Haskoin.Store.Database.Query.Pooled").
withCategoryHolders :: DatabaseReader -> TxHash -> (ConduitT () (Address, TokBalVal) IO () -> IO a) -> IO a
withCategoryHolders r c f =
  withIterCFStat r (holderCF r.db) (HolderKeyC c) $ \it ->
    f (scan it (HolderKeyC c) .| concatMapC (\case (HolderKey _ a, v) -> [(a, v)]; _ -> []))

-------------------------------------------------------------------------------
-- Extended public keys
-------------------------------------------------------------------------------

-- | Number of distinct transactions of a set of addresses: each transaction
-- is counted once even when it touches several of them. It reads only the
-- keys of the index, once each, so it costs about as much as reading the
-- references of the transactions once, and much less than paging through
-- them.
getAddressesTxCount :: DatabaseReader -> [Address] -> IO Word32
getAddressesTxCount _ [] = return 0
getAddressesTxCount r as =
  withManyIters r (addrTxCF r.db) (map AddrTxKeyA as) $ \its ->
    fromIntegral <$> countDistinctSuffixes (zip (map (encode . AddrTxKeyA) as) its)

-- | Addresses of the balances that were ever used.
usedAddresses :: [XPubBal] -> [Address]
usedAddresses = map (.address) . filter (not . nullBalance) . map (.balance)

-- | The keys of one prefix that an iterator walks, with those already read
-- from it: 'countDistinctSuffixes' takes them one at a time, and the
-- iterator gives them a few hundred at a time.
data Suffixes = Suffixes
  { prefix :: !BS.ByteString,
    iterator :: !Iterator,
    -- | keys read and not yet taken, without their prefix
    ahead :: ![BS.ByteString],
    -- | whether the iterator has more of them
    more :: !Bool
  }

-- | Number of distinct keys, after their prefix, in a set of iterators that
-- each walk the keys with one prefix, in order.
--
-- The keys are read in chunks, one foreign call for a few hundred of them.
-- Read one at a time, each key cost the thread its core for the call and a
-- wait to get one back, which on a busy server was most of the time of
-- counting the transactions of a large wallet.
countDistinctSuffixes :: [(BS.ByteString, Iterator)] -> IO Int
countDistinctSuffixes streams = do
  heads <- mapM start streams
  go 0 (Map.fromListWith (<>) [(k, [x]) | (k, x) <- catMaybes heads])
  where
    start (pfx, it) = iterSeek it pfx >> next (Suffixes pfx it [] True)
    -- the next key of a stream, and the stream after it
    next s = case s.ahead of
      k : ks -> return (Just (k, s {ahead = ks} :: Suffixes))
      []
        | s.more -> do
            (rows, more) <- iterChunk s.iterator def {chunkPrefix = s.prefix}
            case map (BS.drop (BS.length s.prefix) . fst) rows of
              [] -> return Nothing
              k : ks -> return (Just (k, s {ahead = ks, more = more} :: Suffixes))
        | otherwise -> return Nothing
    go !n m = case Map.minViewWithKey m of
      Nothing -> return n
      Just ((_, xs), m') -> do
        nexts <- catMaybes <$> mapM next xs
        go (n + 1) (foldr (\(k, x) -> Map.insertWith (<>) k [x]) m' nexts)

-------------------------------------------------------------------------------
-- Iterators and multi-gets
-------------------------------------------------------------------------------

-- | Run an action with an iterator on a column family, counting it in the
-- metrics.
--
-- The iterator is for the keys that start with a prefix, and RocksDB
-- stops it where they end (@scanOf@).
withIterCFStat :: (Serialize k) => DatabaseReader -> ColumnFamily -> k -> (Iterator -> IO a) -> IO a
withIterCFStat r cf prefix f =
  bracket_ (gauge r 1) (gauge r (-1)) $ withIterConfig r.db (Just cf) (scanOf prefix) f

-- | An iterator for the keys that start with a prefix, such as those of one
-- address: one that RocksDB itself stops at the end of them.
--
-- A scan that stops by looking at the key that it has reached makes
-- RocksDB find that key first, and if the keys after the prefix were
-- deleted, it steps over the marker of every one of them to get there.
-- With an upper bound it stops at the bound. The layout of the chain keeps
-- such runs of deleted keys short as things are, so this is for the day that they do not: after a
-- reorganisation that reverts many blocks, or a change of layout.
scanOf :: (Serialize k) => k -> IterConfig
scanOf prefix = def {upperBound = prefixUpperBound (encode prefix)}

-- | Run an action with this many iterators on a column family. They are
-- opened and closed in a single bracket rather than one bracket each: each
-- bracket leaves a frame on the stack, and every call into RocksDB through
-- an iterator walks the stack, so with one bracket per address an xpub of a
-- hundred addresses made each step of each iterator a hundred times slower.
--
-- There is one iterator for each of the prefixes given, in their order,
-- and each is bounded to the keys of its prefix (@scanOf@).
withManyIters :: (Serialize k) => DatabaseReader -> ColumnFamily -> [k] -> ([Iterator] -> IO a) -> IO a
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
withLazyIters :: (Serialize k) => DatabaseReader -> ColumnFamily -> ((k -> IO Iterator) -> IO a) -> IO a
withLazyIters r cf f =
  bracket (newIORef []) close $ \ref ->
    f $ \prefix -> mask_ $ do
      (it, destroy) <- createIteratorConfig r.db (Just cf) (scanOf prefix)
      modifyIORef' ref (destroy :)
      gauge r 1
      return it
  where
    close ref = do
      destroyers <- readIORef ref
      sequence_ destroyers
      gauge r (negate (length destroyers))

-- | Change the gauge of open iterators.
gauge :: DatabaseReader -> Int -> IO ()
gauge r n = count r $ \s ->
  if n >= 0 then incrementGauge s.dataIters n else decrementGauge s.dataIters (negate n)

-- | Values of many keys of a column family, read with one multi-get, in
-- the order of the keys.
--
-- One key is read by itself. A multi-get costs about as much as a read to
-- set up and a third of one for each key, as measured, so it is the slower
-- way to read one key, and most requests about one transaction or one
-- address ask for one.
retrieveManyCF :: (Serialize key, Serialize value) => DatabaseReader -> ColumnFamily -> [key] -> IO [Maybe value]
retrieveManyCF r cf keys = map (fmap (either error id . decode)) <$> retrieveManyBytesCF r cf keys

-- | The bytes of the values of many keys, as 'retrieveManyCF' reads them,
-- for values that are read in part.
retrieveManyBytesCF :: (Serialize key) => DatabaseReader -> ColumnFamily -> [key] -> IO [Maybe ByteString]
retrieveManyBytesCF _ _ [] = return []
retrieveManyBytesCF r cf [key] = pure <$> getCF r.db cf (encode key)
retrieveManyBytesCF r cf keys = multiGetCF r.db cf (map encode keys)

-- | The entries of the keys that start with a prefix, read in chunks as
-- the consumer asks for them: what 'Database.RocksDB.Query.matching' does,
-- with each chunk read in a safe call into RocksDB.
-- The chunks start at 16 entries, so that a consumer that takes a few
-- makes the database read few, and grow four times at each call up to
-- 256, and to a mebibyte at most.
scan :: (Serialize key, Serialize value) => Iterator -> key -> ConduitT i (key, value) IO ()
scan it base = scanFrom it base base

-- | Like 'scan', but from the second key, or after it if it has no entry:
-- for the pages after the first, which seek straight to where they start.
scanFrom ::
  (Serialize key, Serialize value) =>
  Iterator ->
  key ->
  key ->
  ConduitT i (key, value) IO ()
scanFrom it base start = do
  liftIO (iterSeek it (encode start))
  go 16
  where
    prefix = encode base
    go n = do
      let chunk = def {chunkPrefix = prefix, chunkEntries = n, chunkBytes = 1_048_576}
      (entries, more) <- liftIO (iterChunk it chunk)
      forM_ entries $ \(k, v) -> yield (either error id (decode k), either error id (decode v))
      when more (go (min 256 (n * 4)))

-- | Merge streams sorted newest first, drop duplicates, and apply the offset
-- and limit.
joinConduits :: (Ord k) => (o -> k) -> [ConduitT () o IO ()] -> Limits -> IO [o]
joinConduits key cs l =
  runConduit $ joinDescStreams key cs .| applyLimitsC l .| sinkList
