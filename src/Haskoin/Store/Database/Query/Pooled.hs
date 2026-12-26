-- |
-- Module      : Haskoin.Store.Database.Query.Pooled
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The queries of the store: the chain, as the database has it, with the
-- mempool laid over it. The mempool is the pool that the stores of a fleet
-- share, which "Haskoin.Store.Fleet.Redis" keeps in Redis; the database
-- has no mempool of its own.
--
-- = Why the pool comes as functions
--
-- Stores that share a Redis are to give the same answer to the same
-- request. So each answers from the chain as it was at the block that the
-- fleet agreed on, which every store has the same, read through a view of
-- its database at that block ("Haskoin.Store.Database.Views"), and from the
-- one pool that they share. The mempool's part comes through a
-- t'PoolReads', a handful of functions that say what a pool has: its
-- summaries, the postings of addresses, the entries of an address by the
-- page, bodies, spenders, its list, and what it does to tokens
-- (CashTokens). A pool far away answers each in one round trip, and
-- 'emptyPool' answers for no pool at all, which is how the chain alone is
-- read ('chainRead').
--
-- = What a pool cannot say
--
-- A transaction that left a mempool unconfirmed is kept nowhere, so these
-- queries do not know deleted transactions at all: a page that starts at
-- one is empty.
module Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    pooledRead,
    emptyPool,
    chainRead,
    mempoolPages,
    mempoolPage,
    From (..),
    applySummary,
    holdersPage,

    -- * The join of a wallet
    Origin (..),
    Posted (..),
    History (..),
    Part (..),
    More (..),
    JoinStart (..),
    GroupAt (..),
    Touch (..),
    Group (..),
    withJoin,
    joinFrom,
    groupRefs,
    CoinPart (..),
    coinSource,
    coinsPast,
    coinPagesOf,
    rowsInHand,
    inHand,
    refsPast,
    refPagesOf,
    holdsTokens,
    tokenBalance,

    -- * The transactions of a block
    tipBlockTransactions,
    chunksOf,
  )
where

import Conduit
  ( ConduitT,
    await,
    awaitForever,
    dropC,
    filterC,
    lift,
    liftIO,
    mapC,
    runConduit,
    sinkList,
    takeC,
    yield,
    yieldMany,
    (.|),
  )
import Control.Exception (throwIO)
import Control.Monad (foldM, forM, forM_, unless, when)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (encode)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub, sortOn, zip4)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe, maybeToList)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word16, Word32, Word64)
import Haskoin
  ( Address,
    KnownNetwork,
    Net,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    Tx (..),
    TxHash,
    TxOut (..),
    blockHashToHex,
    eitherToMaybe,
    headerHash,
    scriptToAddressBS,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Codec (encodeSmall)
import Haskoin.Store.Common
  ( Group (..),
    GroupAt (..),
    Limits (..),
    Origin (..),
    Pages,
    PagesOf (..),
    RefPages (..),
    Start (..),
    StoreRead (..),
    Touch (..),
    allPages,
    applyLimitsC,
    blockBytePieces,
    blockTxPieces,
    conduitPages,
    deOffset,
    mergeDescBounded,
    mergeDescGroups,
    onePage,
    orderedPages,
    pageItems,
    pageSpans,
    pagesInHand,
    scanXPubBals,
    txRefKey,
    unspentKey,
    xPubSummary,
    xPubTooLarge,
    xPubTxCount,
  )
import Haskoin.Store.Cores (manyReads)
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef (..),
    Spender,
    TokenBalance (..),
    Transaction,
    TxData (..),
    TxRef (..),
    UnixTime,
    Unspent (..),
    XPubBal (..),
    XPubUnspent (..),
    toTransactionWithId,
    zeroBalance,
  )
import Haskoin.Store.Database.BlockPages (blockSlices, blockTxBytePages, blockTxDataPages)
import Haskoin.Store.Database.Bodies (chainTx, chainTxBytes, chainTxsWith)
import Haskoin.Store.Database.Chain (coinBatch)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    Derived (..),
    derivedAddrs,
    withSnapshotReader,
  )
import Haskoin.Store.Database.RefPage (refPageList)
import Haskoin.Store.Database.Types
  ( CategorySummary (..),
    Entry (..),
    MemSummary (..),
    PoolTokens (..),
    TokBalVal (..),
    addReceived,
    decodeTxKey,
    defaultTokBalVal,
  )
import Haskoin.Store.Fleet.Pool.Layout (Posting)

-- | What a mempool has, as much as the queries need of it. Each function
-- answers about the pool as it is when asked: one that goes with a block
-- must fail, by throwing, when the pool has moved to another.
data PoolReads (n :: Net) = PoolReads
  { -- | the summary of each address, in their order, or 'Nothing' for an
    -- address that the pool does not touch
    summaries :: [Address n] -> IO [Maybe MemSummary],
    -- | what the pool does at each address, in their order: the summary,
    -- as 'summaries' gives it, and its newest postings, newest first, at
    -- most so many of each address or all of them, in one read
    postings :: Maybe Int -> [Address n] -> IO [(Maybe MemSummary, [Posting])],
    -- | transactions of an address, newest first and in the order of their
    -- hashes within a second, from the one that entered at a time with a
    -- hash, or where it would be, or from the newest; at most so many
    addressTxs :: Address n -> Maybe (UnixTime, TxHash) -> Int -> IO [(UnixTime, TxHash)],
    -- | outputs that the pool pays to an address, in the same order, from
    -- one of a time or from the newest, at most so many, each with whether
    -- the pool also spends it
    addressOuts :: Address n -> Maybe (UnixTime, OutPoint) -> Int -> IO [(Unspent n, Bool)],
    -- | whether the pool spends each of some outputs of an address
    spentOutputs :: Address n -> [OutPoint] -> IO [Bool],
    -- | for each of some transactions, in their order: its body if it is
    -- in the pool, without spenders, and the inputs of the pool that spend
    -- its outputs, by output, whether it is in the pool or in the chain.
    -- The two come together because nearly every question about a
    -- transaction needs both, and a pool that is far away answers them in
    -- one go.
    bodies :: [TxHash] -> IO [(Maybe (TxData n), IntMap.IntMap Spender)],
    -- | the input of the pool that spends each output, if one does
    spenders :: [OutPoint] -> IO [Maybe Spender],
    -- | the list of the pool, newest first and by hash downwards within a
    -- second, from after a transaction that an earlier page ended with, or
    -- from the newest; at most so many, and fewer only at its end
    page :: Maybe TxHash -> Int -> IO [TxHash],
    -- | the transactions of the pool whose hash starts with six bytes, as
    -- 'decodeTxKey' gives them
    startingWith :: (Word32, Word16) -> IO [TxHash],
    -- | what the pool does to the tokens of each category at an address,
    -- in no order (CashTokens)
    addressTokens :: Address n -> IO [(TxHash, PoolTokens)],
    -- | what the pool does to the tokens of a category at each address, in
    -- no order
    categoryHolders :: TxHash -> IO [(Address n, PoolTokens)],
    -- | what the pool does to a category, or 'Nothing' if it does not move
    -- it
    categorySummary :: TxHash -> IO (Maybe CategorySummary),
    -- | transactions that move tokens of a category, as 'addressTxs'
    categoryTxs :: TxHash -> Maybe (UnixTime, TxHash) -> Int -> IO [(UnixTime, TxHash)],
    -- | outputs that the pool makes and that hold tokens of a category, as
    -- 'addressOuts', each with whether the pool also uses it up
    categoryOuts :: TxHash -> Maybe (UnixTime, OutPoint) -> Int -> IO [(Unspent n, Bool)]
  }

-- | The queries of a store that answers from the chain as a reader has it,
-- which is to be the view of the database at a block, with a pool on top.
--
-- Inlined, so that a caller that puts other functions in some fields of it
-- ('Haskoin.Store.Fleet.Member.fleetQuery') makes one record, and none of
-- what it replaces.
pooledRead :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> StoreRead n
pooledRead r pool =
  StoreRead
    { net = r.net,
      getBestBlock = Q.getBestBlock r,
      getBlocksAtHeight = Q.getBlocksAtHeight r,
      getBlockTime = Q.getBlockTime r,
      getBlockHeight = Q.getBlockHeight r,
      getBlock = Q.getBlock r,
      getBlocks = manyReads (Q.getBlock r),
      getBlockHead = Q.getBlockHead r,
      getBlockTxIds = \size b -> Q.txIdPages r b size,
      getTxData = \h -> only <$> getManyTxData r pool [h],
      getManyTxData = getManyTxData r pool,
      getManyTxBytes = getManyTxBytes r pool,
      getBlockSlices = blockSlices r,
      getBlockTransactions = tipBlockTransactions r pool (keyedRead r pool),
      getBlockTxBytes = tipBlockTxBytes r (keyedRead r pool),
      getSpender = getSpender r pool,
      getBalance = getBalance r pool,
      getUnspent = getUnspent r pool,
      getMempoolPages = mempoolPages pool,
      getAddressesTxs = getAddressesTxs r pool,
      getAddressesUnspents = getAddressesUnspents r pool,
      initialGap = r.initGap,
      maxGap = r.maxGap,
      getNumTxData = getNumTxData r pool,
      getBalances = getBalances r pool,
      getAddressTxs = \a -> getAddressesTxs r pool [a],
      getAddressUnspents = \a -> getAddressesUnspents r pool [a],
      addressesTxPages = \_ as l -> RefLists . onePage <$> getAddressesTxs r pool as l,
      addressesUnspentPages = \as l -> onePage <$> getAddressesUnspents r pool as l,
      xPubBals = \xpub -> do
        Derived ext chg <- derivedAddrs r xpub
        scanXPubBals (getBalances r pool) r.initGap r.maxGap r.maxAddrs ext chg
          >>= maybe (throwIO (xPubTooLarge r.maxAddrs)) return,
      xPubTotals = \xpub -> (\bs -> (xPubSummary bs, xPubTxCount bs)) <$> (keyedRead r pool).xPubBals xpub,
      xPubUnspents = \_ xbals l -> onePage <$> xPubUnspents r pool xbals l,
      xPubTxs = \_ xbals -> getAddressesTxs r pool (Q.usedAddresses xbals),
      xPubTxPages = \_ _ xbals l ->
        RefLists . onePage <$> getAddressesTxs r pool (Q.usedAddresses xbals) l,
      getAddressTokens = getAddressTokens r pool,
      getTokenHolders = getTokenHolders r pool,
      getTokenTxs = getTokenTxs r pool,
      getTokenUnspents = getTokenUnspents r pool,
      walletJoin = \_ _ _ _ _ _ -> throwIO (userError noTrees),
      walletCoins = \_ _ -> throwIO (userError noTrees)
    }
  where
    noTrees = "The join of a wallet reads the trees of keys in the cache of a fleet: a member answers it"
    only = \case
      [found] -> found
      _ -> Nothing
{-# INLINE pooledRead #-}

-- | 'pooledRead' as its own fields use it. Not inlined: a function that
-- refers to itself cannot be.
keyedRead :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> StoreRead n
keyedRead = pooledRead
{-# NOINLINE keyedRead #-}

-- | The list of the pool from an offset, at most so many or all of it for a
-- limit of 0, in pages of 'mempoolPage' ids. Each page is a call of its own,
-- from where the one before it ended, for a call holds Redis, and every
-- other request to it, for as long as it runs. What the offset passes over
-- is read the same way, in one call with the first ids of the answer where
-- a page has room for both.
mempoolPages :: PoolReads n -> Limits -> IO (Pages TxHash)
mempoolPages pool l = first (fromIntegral l.offset) Nothing
  where
    most = if l.limit == 0 then maxBound else fromIntegral l.limit
    first :: Int -> Maybe TxHash -> IO (Pages TxHash)
    first skipped from = do
      let n = if most < mempoolPage - skipped then skipped + most else mempoolPage
      hs <- pool.page from n
      let shown = drop skipped hs
          left = most - length shown
      case shown of
        _ | length hs < n || left == 0 -> return (onePage shown)
        [] -> first (skipped - n) (Just (last hs))
        _ -> Pages shown <$> orderedPages (last hs, left) step
    step :: (TxHash, Int) -> IO (Maybe (IO [TxHash], Maybe (TxHash, Int)))
    step (from, left) = do
      let n = min mempoolPage left
      hs <- pool.page (Just from) n
      return $ case hs of
        [] -> Nothing
        _ -> Just (return hs, if length hs < n || left == n then Nothing else Just (last hs, left - n))

-- | How many ids of the pool one call reads: some four milliseconds of
-- Redis, measured with 88,000 in the pool. Pieces four times as long or a
-- quarter as long read the whole list no faster.
mempoolPage :: Int
mempoolPage = 4096

-- | A pool that has nothing. The queries of this module with it answer
-- from the chain alone.
emptyPool :: PoolReads n
emptyPool =
  PoolReads
    { summaries = return . map (const Nothing),
      postings = \_ -> return . map (const (Nothing, [])),
      addressTxs = \_ _ _ -> return [],
      addressOuts = \_ _ _ -> return [],
      spentOutputs = \_ ps -> return (map (const False) ps),
      bodies = return . map (const (Nothing, IntMap.empty)),
      spenders = return . map (const Nothing),
      page = \_ _ -> return [],
      startingWith = \_ -> return [],
      addressTokens = \_ -> return [],
      categoryHolders = \_ -> return [],
      categorySummary = \_ -> return Nothing,
      categoryTxs = \_ _ _ -> return [],
      categoryOuts = \_ _ _ -> return []
    }

-- | The queries of the chain alone, each on a view of the database of
-- its own, taken when it is asked: for code that asks one thing at a time,
-- outside of a request, such as the block store and the web server before
-- it has a view of the fleet tip. Queries asked one after the other may see
-- different blocks.
chainRead :: forall n. (KnownNetwork n) => DatabaseReader n -> StoreRead n
chainRead r =
  StoreRead
    { net = r.net,
      getBestBlock = one (.getBestBlock),
      getBlocksAtHeight = \h -> one (\q -> q.getBlocksAtHeight h),
      getBlockTime = \h -> one (\q -> q.getBlockTime h),
      getBlockHeight = \h -> one (\q -> q.getBlockHeight h),
      getBlock = \h -> one (\q -> q.getBlock h),
      getBlocks = \hs -> one (\q -> q.getBlocks hs),
      getBlockHead = \h -> one (\q -> q.getBlockHead h),
      -- each page on a view of its own, as the other queries, but always
      -- of the block asked ('Haskoin.Store.Database.Chain.txIdsFrom')
      getBlockTxIds = \size b ->
        [ withSnapshotReader r (\s -> Q.txIdsFrom s b start n)
        | (start, n) <- pageSpans size b.count
        ],
      getTxData = \h -> one (\q -> q.getTxData h),
      getManyTxData = \hs -> one (\q -> q.getManyTxData hs),
      getManyTxBytes = \hs -> one (\q -> q.getManyTxBytes hs),
      -- the slices are read in the node's files, not in the database
      getBlockSlices = \h -> one (\q -> q.getBlockSlices h),
      -- each piece on a view of its own, as the other queries, by key
      getBlockTransactions = \size b -> return (blockTxPieces (chainRead r) size b),
      getBlockTxBytes = \size b -> return (blockBytePieces (chainRead r) size b),
      getSpender = \p -> one (\q -> q.getSpender p),
      getBalance = \a -> one (\q -> q.getBalance a),
      getUnspent = \p -> one (\q -> q.getUnspent p),
      getMempoolPages = \_ -> return (onePage []),
      getAddressesTxs = \as l -> one (\q -> q.getAddressesTxs as l),
      getAddressesUnspents = \as l -> one (\q -> q.getAddressesUnspents as l),
      initialGap = r.initGap,
      maxGap = r.maxGap,
      getNumTxData = \n -> one (\q -> q.getNumTxData n),
      getBalances = \as -> one (\q -> q.getBalances as),
      getAddressTxs = \a l -> one (\q -> q.getAddressTxs a l),
      getAddressUnspents = \a l -> one (\q -> q.getAddressUnspents a l),
      addressesTxPages = \_ as l -> RefLists . onePage <$> one (\q -> q.getAddressesTxs as l),
      addressesUnspentPages = \as l -> onePage <$> one (\q -> q.getAddressesUnspents as l),
      xPubBals = \x -> one (\q -> q.xPubBals x),
      xPubTotals = \x -> one (\q -> q.xPubTotals x),
      xPubUnspents = \x bs l -> one (\q -> q.xPubUnspents x bs l),
      xPubTxs = \x bs l -> one (\q -> q.xPubTxs x bs l),
      xPubTxPages = \_ x bs l -> RefLists . onePage <$> one (\q -> q.xPubTxs x bs l),
      -- read whole, for the view ends with the query
      getAddressTokens = \a -> whole (\q -> q.getAddressTokens a),
      getTokenHolders = \c n l -> one (\q -> q.getTokenHolders c n l),
      getTokenTxs = \c l -> whole (\q -> q.getTokenTxs c l),
      getTokenUnspents = \c l -> whole (\q -> q.getTokenUnspents c l),
      walletJoin = \xs as s b n f -> one (\q -> q.walletJoin xs as s b n f),
      walletCoins = \xs as -> yieldMany <$> one (\q -> q.walletCoins xs as >>= \c -> runConduit (c .| sinkList))
    }
  where
    one :: (StoreRead n -> IO a) -> IO a
    one f = withSnapshotReader r (\s -> f (pooledRead s emptyPool))
    whole :: (StoreRead n -> IO (Pages a)) -> IO (Pages a)
    whole f = onePage <$> one (\q -> f q >>= allPages)

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | Add the spenders that the pool has for the outputs of a transaction
-- to those in its body.
withSpenders :: IntMap.IntMap Spender -> TxData n -> TxData n
withSpenders unconfirmed td
  | IntMap.null unconfirmed = td
  | otherwise =
      TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp (IntMap.union td.spenders unconfirmed)

-- | Data of many transactions, in the order of the hashes: those of the
-- pool from it, the others from the chain, each with the spenders that
-- blocks and the pool give to its outputs. Deleted ones are not known.
getManyTxData :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> [TxHash] -> IO [Maybe (TxData n)]
getManyTxData r pool = known r pool (\_ td -> return td)

-- | The transactions of a block, in pieces of at most the size given, as
-- 'getBlockTransactions' gives them: from the block files when they hold
-- the block, and by key, through the queries given, when they do not.
--
-- = From the block files, a page at a time
--
-- The node's files hold every block that the store imports, with its undo
-- data: the outputs that its transactions spend, in the order of their
-- inputs ("Haskoin.Store.BlockFiles"). That is all of a transaction of a
-- block but the spenders of its outputs: its place is the height of the
-- block and its position, its time the time of the block, and it is
-- neither deleted nor replaceable (@prepareTxData@ of
-- "Haskoin.Store.Database.Logic"). Before the status, the ids of the block are
-- read from the folder ('Haskoin.Store.Database.Query.blockTxIds'), with
-- no hash computed, and the spenders that the pool has for their outputs
-- are asked in a few questions, for the whole block: the answer is of one
-- moment of the pool, whatever the pool does while it is sent, and a tip
-- that moves does not end it. Then each piece reads on in the records of
-- the block, where the piece before it stopped
-- ('Haskoin.Store.Database.BlockPages.blockTxDataPages'), and the
-- spenders of its outputs in the chain with one read
-- ('Haskoin.Store.Database.Query.chainSpendersOf'). What the answer holds
-- is the ids of the block and the spenders in the pool, 32 bytes and a
-- few words a transaction, and a piece its own transactions and a slice
-- of the records, whatever the size of the block.
--
-- By key for a block that is not of the main chain, whose transactions
-- are not under their keys; for one whose records or undo data the files
-- do not have, or cannot be read; and for the blocks whose coinbase has
-- the id of another ('Haskoin.Store.Common.sharesCoinbaseId'). A block of
-- which the pool has the body of a transaction is read by key too, so that
-- the pool comes first. The answer is the same bytes either way,
-- which @BlockReadSpec@ tests.
tipBlockTransactions ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  PoolReads n ->
  StoreRead n ->
  Int ->
  BlockHead ->
  IO [(Int, IO [Transaction n])]
tipBlockTransactions r pool byKey size b =
  blockTxDataPages r b size >>= \case
    Nothing -> return (blockTxPieces byKey size b)
    Just parts -> do
      -- the ids, and the spenders in the pool, of the whole block at once,
      -- before the status: as one answer, whatever the pool does while it
      -- is sent, and a few questions to the pool, not one a page
      ids <- Q.blockTxIds r b
      poolSpenders pool ids <&> \case
        Nothing -> blockTxPieces byKey size b
        Just pooled ->
          let counts = map snd (pageSpans size b.count)
           in [ (n, piece pageIds pagePool tds)
              | (n, pageIds, pagePool, tds) <- zip4 counts (cuts counts ids) (cuts counts pooled) parts
              ]
  where
    h = headerHash b.header
    -- a list cut into lists of the counts given
    cuts = \case
      [] -> const []
      n : ns -> \xs -> let (a, rest) = splitAt n xs in a : cuts ns rest
    piece ids inPools readData = do
      tds <- readData
      unless (length ids == length tds) $
        throwIO . userError $
          "The ids of a page of block " <> show (blockHashToHex h) <> " are not as many as its transactions"
      chain <- Q.chainSpendersOf r tds
      return
        [ toTransactionWithId txid $
            withSpenders inPool (TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp atTip)
        | (txid, td, atTip, inPool) <- zip4 ids tds chain inPools
        ]

-- | The spenders that the pool has for the outputs of each transaction,
-- asked in questions of @poolBatch@ hashes, or 'Nothing' if the pool has
-- the body of any of them.
poolSpenders :: PoolReads n -> [TxHash] -> IO (Maybe [IntMap.IntMap Spender])
poolSpenders pool hs = do
  answers <- concat <$> mapM pool.bodies (chunksOf poolBatch hs)
  return $
    if any (isJust . fst) answers
      then Nothing
      else Just (map snd answers)

-- | The transactions of a block as stored, in pieces of at most the size
-- given, as 'getBlockTxBytes' gives them: read on in the record of the
-- block in the node's files, a piece where the one before it stopped
-- ('Haskoin.Store.Database.BlockPages.blockTxBytePages'), when they hold a
-- block of the main chain, and by key, through the queries given, when
-- they do not. The bytes of a transaction under its key are those of its
-- block, and the pool holds no transaction of a block of the main chain.
tipBlockTxBytes ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  StoreRead n ->
  Int ->
  BlockHead ->
  IO [(Int, IO [ByteString])]
tipBlockTxBytes r byKey size b =
  blockTxBytePages r b size <&> \case
    Nothing -> blockBytePieces byKey size b
    Just parts -> zip (map snd (pageSpans size b.count)) parts

-- | The hashes asked of the pool at once for the spenders of the
-- transactions of a block: a block of thousands of transactions is a few
-- questions, each of a size that the pool answers in one go.
poolBatch :: Int
poolBatch = 1000

-- | A list cut into lists of a size, the last one shorter.
chunksOf :: Int -> [a] -> [[a]]
chunksOf size = \case
  [] -> []
  xs -> let (part, rest) = splitAt (max 1 size) xs in part : chunksOf size rest

-- | Transactions in the format of the network, without spenders, in the
-- order of the hashes: those that the pool has, serialized from what it
-- gives, and those that the chain has, as the node's files hold them, for
-- the others.
getManyTxBytes :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> [TxHash] -> IO [Maybe BS.ByteString]
getManyTxBytes _ _ [] = return []
getManyTxBytes r pool hs = do
  inPool <- pool.bodies hs
  poolThenChain (chainTxBytes r) (zip hs [encode . (.tx) <$> body | (body, _) <- inPool])

-- | What an action makes of the data of transactions, in the order of the
-- hashes: those that the pool has, and those that the chain has for the
-- others, each with the spenders that blocks and the pool give to its
-- outputs. One read of the pool, and one of the chain for what the pool
-- does not have, shared with the cores that are free, the action with it
-- ('chainTxsWith').
known ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  PoolReads n ->
  (TxHash -> TxData n -> IO b) ->
  [TxHash] ->
  IO [Maybe b]
known _ _ _ [] = return []
known r pool finish hs = do
  inPool <- zip hs <$> pool.bodies hs
  unconfirmed <- forM inPool $ \(h, (body, spenders)) -> (h,) <$> mapM (finish h . withSpenders spenders) body
  let spent = HashMap.fromList [(h, spenders) | (h, (Nothing, spenders)) <- inPool, not (IntMap.null spenders)]
      confirmed h = finish h . maybe id withSpenders (HashMap.lookup h spent)
  poolThenChain (chainTxsWith r confirmed) unconfirmed

-- | What the pool gave for each of some transactions, and for those that
-- it does not have, what a read of the chain gives. The read gives those
-- that the chain has, each with its id, in the order in which they are
-- asked.
poolThenChain :: ([TxHash] -> IO [(TxHash, b)]) -> [(TxHash, Maybe b)] -> IO [Maybe b]
poolThenChain readChain inPool = case [h | (h, Nothing) <- inPool] of
  [] -> return (map snd inPool)
  others -> merge inPool <$> readChain others
  where
    merge ((h, Nothing) : more) ((h', b) : chain) | h == h' = Just b : merge more chain
    merge ((_, found) : more) chain = found : merge more chain
    merge [] _ = []

-- | Transactions whose hash, read as a number, matches a short identifier
-- of the Blockchain.info API, in the order of their hashes.
getNumTxData :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> Word64 -> IO [TxData n]
getNumTxData r pool i = do
  inPool <- pool.startingWith prefix
  confirmed <- Q.getTxIdsNumbered r i
  catMaybes <$> getManyTxData r pool (Set.toAscList (Set.fromList (filter seventh inPool <> confirmed)))
  where
    (prefix, bits) = decodeTxKey i
    seventh h = BS.index (encodeSmall h) 6 .&. 0xf8 == bits

-- | Input that spends an output, in the pool or in a block.
getSpender :: DatabaseReader n -> PoolReads n -> OutPoint -> IO (Maybe Spender)
getSpender r pool p =
  pool.spenders [p] >>= \case
    [Just s] -> return (Just s)
    _ -> Q.getChainSpender r p

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | Balance of an address, with the pool applied.
getBalance :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> Address n -> IO (Maybe (Balance n))
getBalance r pool a = summaryBalance a <$> Q.getBalance r a <*> (only <$> pool.summaries [a])
  where
    only = \case
      [s] -> s
      _ -> Nothing

-- | Balances of addresses, in the same order, with the pool applied.
getBalances :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> [Address n] -> IO [Balance n]
getBalances _ _ [] = return []
getBalances r pool as = zipWith apply <$> Q.getBalances r as <*> pool.summaries as
  where
    apply c = maybe c (applySummary c)

-- | The balance that the chain has for an address with the summary of what
-- the pool does at it applied.
--
-- The chain and the pool are read at one state, so the pool never spends
-- more than the chain holds, nor counts among what it both pays and
-- spends more than it pays or spends. A difference that would go below
-- zero is a broken state, and fails the request with what it was
-- (@less@), never an answer of zero.
applySummary :: Balance n -> MemSummary -> Balance n
applySummary c s =
  Balance
    { address = c.address,
      confirmed = Satoshi (minus "confirmed" c.confirmed.get (minus "spent" s.spent s.both)),
      unconfirmed = Satoshi (c.unconfirmed.get + minus "paid" s.paid s.both),
      utxo =
        minus "utxo" c.utxo (minus "spentCount" s.spentCount s.bothCount)
          + minus "paidCount" s.paidCount s.bothCount,
      txs = c.txs + s.txs,
      received = Satoshi (c.received.get + s.paid)
    }
  where
    minus field = less (unwords ["The balance of", show c.address, "with the pool:", field])

-- | A difference of two amounts or counts of one state of a request, which
-- cannot be negative: if it would be, the state is broken, and this fails
-- with what it was, the field and the two numbers.
less :: String -> Word64 -> Word64 -> Word64
less what x y
  | y > x = error (unwords [what, "would take", show y, "from", show x])
  | otherwise = x - y

-- | Balance of an address as the API gives it, from its balance in the
-- chain and its summary in the pool, either of which it may not have.
summaryBalance :: Address n -> Maybe (Balance n) -> Maybe MemSummary -> Maybe (Balance n)
summaryBalance _ chain Nothing = chain
summaryBalance a chain (Just s) = Just (applySummary (fromMaybe (zeroBalance a) chain) s)

-- | Unspent output, if it exists and neither a block nor the pool spends
-- it.
getUnspent :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> OutPoint -> IO (Maybe (Unspent n))
getUnspent r pool p =
  pool.spenders [p] >>= \case
    [Just _] -> return Nothing
    _ ->
      Q.getUnspent r (chainTx r) p >>= \case
        Just u -> return (Just u)
        Nothing -> (>>= output) . only <$> pool.bodies [p.hash]
  where
    only = \case
      [(found, _)] -> found
      _ -> Nothing
    output td = case drop (fromIntegral p.index) td.tx.outputs of
      o : _ ->
        Just
          Unspent
            { block = td.block,
              outpoint = p,
              value = o.value,
              script = o.script,
              address = eitherToMaybe (scriptToAddressBS o.script)
            }
      [] -> Nothing

-- | Where a page starts in a list that has the pool's part first and the
-- chain's part after it.
data From
  = -- | at the newest item
    Top
  | -- | in the pool's part, at the transaction that entered the pool at
    -- this time and has this hash, or where it would be
    InMempool !UnixTime !TxHash
  | -- | in the chain's part, at this position: nothing of the pool is in
    -- the page
    InChain !BlockRef

-- | The position in the chain where a page starts, or 'Nothing' for the
-- newest of the chain.
inChain :: From -> Maybe BlockRef
inChain = \case
  InChain position -> Just position
  _ -> Nothing

-- | A transaction in a list of those of some addresses, before the ids of
-- the page are read: one of the pool, with its id, or one of the chain by
-- its place alone, as the index of an address has it,
-- with its slot, where its id is ('Q.placeAt').
data Row
  = Pooled !TxRef
  | Chained !BlockRef !Word64

-- | The order of rows, which is that of 'txRefKey': a place of the chain
-- names one transaction, so it needs no id to break a tie.
rowKey :: Row -> (BlockRef, Down (Maybe TxHash))
rowKey = \case
  Pooled t -> (t.block, Down (Just t.txid))
  Chained b _ -> (b, Down Nothing)

-- | The transactions of rows, with the ids of those of the chain read from
-- their slots, all at once ('Q.getTxIdsIn').
rowTxs :: DatabaseReader n -> [Row] -> IO [TxRef]
rowTxs r rows = do
  ids <- Q.getTxIdsIn r [(slot, b) | Chained b slot <- rows]
  return (go rows ids)
  where
    go [] _ = []
    go (Pooled t : more) ids = t : go more ids
    go (Chained b _ : more) (h : ids) = TxRef {block = b, txid = h} : go more ids
    go (Chained b _ : _) [] = error ("No id read for " <> show b)

-- | Transactions of an address in the chain, newest first, from where a
-- page starts, streamed from the history of the address, each number
-- turned into its place ('Q.chainRefsC').
chainTxsC :: (KnownNetwork n) => DatabaseReader n -> Q.Places -> From -> Address n -> ConduitT i Row IO ()
chainTxsC r places from a = Q.chainTxsC r places (inChain from) a .| mapC (uncurry Chained)

-- | Unspent outputs of an address in the chain, newest first, from where a
-- page starts, streamed from the index of the address. Those that the
-- pool spends are among them.
chainUnspentsC :: (KnownNetwork n) => DatabaseReader n -> From -> Address n -> ConduitT i (Unspent n) IO ()
chainUnspentsC r from = Q.chainUnspentsC r (inChain from)

-- | The unspent outputs of 'chainUnspentsC' after so many, which are passed
-- over without being read.
chainUnspentsPastC :: (KnownNetwork n) => DatabaseReader n -> From -> Address n -> Int -> ConduitT i (Unspent n) IO ()
chainUnspentsPastC r from = Q.chainUnspentsPastC r (inChain from)

-- | Where the page of a query starts, or 'Nothing' if it starts at a
-- transaction that neither the pool nor the chain has.
pageStart :: DatabaseReader n -> PoolReads n -> Maybe Start -> IO (Maybe From)
pageStart _ _ Nothing = return (Just Top)
pageStart _ _ (Just (AtBlock height)) = return (Just (InChain (BlockRef height maxBound)))
pageStart r pool (Just (AtTx h)) =
  pool.bodies [h] >>= \case
    [(Just td, _)] -> return (start td.block)
    _ -> (>>= start) <$> Q.getTxRef r h
  where
    start = \case
      MemRef time -> Just (InMempool time h)
      position@BlockRef {} -> Just (InChain position)

-- | Answer a query from where its page starts.
paged :: DatabaseReader n -> PoolReads n -> Limits -> (From -> IO [a]) -> IO [a]
paged r pool limits answer = pageStart r pool limits.start >>= maybe (return []) answer

-- | 'paged' for a stream of small items, read in pages as they are sent. The
-- view of the reader must be held while they are.
inPages ::
  DatabaseReader n ->
  PoolReads n ->
  Limits ->
  (From -> IO (ConduitT () a IO ())) ->
  IO (Pages a)
inPages r pool limits source =
  pageStart r pool limits.start >>= \case
    Nothing -> return (onePage [])
    Just from -> source from >>= \items -> conduitPages pageItems items return

-- | A stream of what a function gives by the page: it is asked for a first
-- page of a size from a start, and then for more from the last item that
-- it gave, which it gives again if it still has it, for as long as it gives
-- full pages. The pages grow, so that a long list costs few reads. The
-- first is given the size of what the query is asked for, so that one read
-- is enough for a page of the API: each read of a pool that is far away
-- costs more than the rows it brings.
pages :: (Eq k) => (x -> k) -> (Maybe k -> Int -> IO [x]) -> Int -> Maybe k -> ConduitT i x IO ()
pages key fetch first = go first Nothing
  where
    go size after start = do
      rows <- lift (fetch start size)
      let fresh = maybe rows (\k -> dropWhile ((== k) . key) rows) after
      yieldMany fresh
      case reverse rows of
        final : _ | length rows == size -> go (min 4096 (size * 4)) (Just (key final)) (Just (key final))
        _ -> return ()

-- | The transactions of an address in the pool that belong in a list that
-- starts somewhere, newest first, read so many at first: none when the
-- list starts in the chain, or when the pool is known to have nothing for
-- the address.
poolTxsC :: PoolReads n -> From -> Int -> Address n -> Bool -> ConduitT i TxRef IO ()
poolTxsC pool from first a touched = case (from, touched) of
  (InChain _, _) -> return ()
  (_, False) -> return ()
  (Top, True) -> stream Nothing
  (InMempool time h, True) -> stream (Just (time, h))
  where
    stream start = pages id (pool.addressTxs a) first start .| mapC (\(t, h) -> TxRef {block = MemRef t, txid = h})

-- | How many items to ask a pool for at first, for a query with limits: as
-- many as the page and what is skipped before it, and one more, so that a
-- page that is not full is known to be the end; within bounds, for a query
-- without a limit.
firstPage :: Limits -> Int
firstPage limits = case limits.limit of
  0 -> 256
  n -> max 16 (min 1024 (fromIntegral (n + limits.offset) + 1))

-- | Whether a pool may have transactions of each of some addresses, for a
-- list that starts somewhere. For one address it is not asked: its
-- transactions are, which says as much in the same read. For several, the
-- summaries are read, in one read for all of them, so that only those that
-- have something are asked for it.
touchedBy :: PoolReads n -> From -> [Address n] -> IO [Bool]
touchedBy pool from as = case (from, as) of
  (InChain _, _) -> return (map (const False) as)
  (_, [_]) -> return [True]
  _ -> map isJust <$> pool.summaries as

-- | Transactions of any of the addresses, newest first, each once.
getAddressesTxs :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> [Address n] -> Limits -> IO [TxRef]
getAddressesTxs _ _ [] _ = return []
getAddressesTxs r pool as limits = paged r pool limits $ \from -> do
  touched <- touchedBy pool from as
  rows <-
    Q.withPlaces r $ \places ->
      Q.joinConduits rowKey (zipWith (stream places from) as touched) limits
  rowTxs r rows
  where
    stream places from a t =
      (poolTxsC pool from (firstPage limits) a t .| mapC Pooled) >> chainTxsC r places from a

-- | The stream of unspent outputs of each address, from where a page
-- starts: the outputs that the
-- pool pays and does not spend, then those of the chain that the pool does
-- not spend ('unspentStream'). One read of the pool gives the summaries of
-- all the addresses, which say which of them have anything in the pool.
unspentStreams ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  PoolReads n ->
  From ->
  Limits ->
  [Address n] ->
  IO [ConduitT () (Unspent n) IO ()]
unspentStreams r pool from limits as = do
  sums <- pool.summaries as
  return (zipWith stream as sums)
  where
    stream a summary =
      unspentStream
        from
        limits
        (maybe False (\s -> s.paidCount > s.bothCount) summary)
        (pool.addressOuts a)
        (pool.spentOutputs a)
        (maybe 0 (\s -> less (spending a) s.spentCount s.bothCount) summary)
        (chainUnspentsC r from a)
    spending a = "The outputs of " <> show a <> " that the pool spends"

-- | A stream of unspent outputs, newest first, from where a page starts:
-- the outputs that the pool makes and does not spend, if it has any, then
-- those of the chain without the ones that the pool spends, of which it
-- has so many. The pool is asked which outputs of the chain it spends
-- several at a time, four at first and then four times as many each time,
-- so that the first output of each of many lists does not cost a batch of
-- rows read ahead, and no more once as many were found as it spends.
unspentStream ::
  From ->
  Limits ->
  -- | whether the pool makes outputs of the list that it does not spend
  Bool ->
  -- | the outputs of the list that the pool makes, by the page
  (Maybe (UnixTime, OutPoint) -> Int -> IO [(Unspent n, Bool)]) ->
  -- | whether the pool spends each of some outputs of the list
  ([OutPoint] -> IO [Bool]) ->
  -- | how many outputs of the chain in the list the pool spends
  Word64 ->
  -- | the list in the chain
  ConduitT () (Unspent n) IO () ->
  ConduitT () (Unspent n) IO ()
unspentStream from limits made outs spentBy hidden chain = fresh >> (chain .| hide hidden 4)
  where
    fresh
      | made = case from of
          Top -> stream Nothing
          InMempool time h -> stream (Just (time, OutPoint h 0))
          InChain _ -> return ()
      | otherwise = return ()
    -- some of what the pool makes it also spends, so more is asked for
    stream start =
      pages (\(u, _) -> position u) outs (2 * firstPage limits) start
        .| awaitForever (\(u, spent) -> if spent then return () else yield u)
    position u = case u.block of
      MemRef t -> (t, u.outpoint)
      BlockRef {} -> (0, u.outpoint)
    hide :: Word64 -> Int -> ConduitT (Unspent n) (Unspent n) IO ()
    hide 0 _ = awaitForever yield
    hide n size = do
      batch <- gather size
      case batch of
        [] -> return ()
        _ -> do
          flags <- lift (spentBy (map (.outpoint) batch))
          yieldMany [u | (u, False) <- zip batch flags]
          hide (n - min n (fromIntegral (length (filter id flags)))) (min 256 (size * 4))
    gather :: Int -> ConduitT (Unspent n) o IO [Unspent n]
    gather 0 = return []
    gather k =
      await >>= \case
        Nothing -> return []
        Just u -> (u :) <$> gather (k - 1)

-- | Unspent outputs of any of the addresses, newest first.
getAddressesUnspents :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> [Address n] -> Limits -> IO [Unspent n]
getAddressesUnspents _ _ [] _ = return []
getAddressesUnspents r pool as limits = paged r pool limits $ \from -> do
  streams <- unspentStreams r pool from limits as
  Q.joinConduits unspentKey streams limits

-- | Unspent outputs of an extended public key, newest first, given its
-- balances.
xPubUnspents :: (KnownNetwork n) => DatabaseReader n -> PoolReads n -> [XPubBal n] -> Limits -> IO [XPubUnspent n]
xPubUnspents r pool xbals limits = paged r pool limits $ \from -> do
  let quota = case (deOffset limits).limit of
        0 -> Nothing
        l -> Just l
      tag b = mapC (\u -> XPubUnspent {path = b.path, unspent = u})
  streams <- unspentStreams r pool from limits (map (.balance.address) funded)
  runConduit $
    mergeDescGroups
      (.unspent.block)
      (unspentKey . (.unspent))
      quota
      (zipWith (\b s -> s .| tag b) funded streams)
      .| applyLimitsC limits
      .| sinkList
  where
    funded = filter ((> 0) . (.balance.utxo)) xbals

-------------------------------------------------------------------------------
-- The join of a wallet
-------------------------------------------------------------------------------

-- | What the pool does at an address, one transaction: when it entered,
-- its id, and the amounts that it pays to the address and spends from it.
data Posted = Posted {time :: !UnixTime, txid :: !TxHash, paid :: !Word64, spent :: !Word64}
  deriving (Eq, Show)

-- | What a member of a join brings of its history in the chain.
data History
  = -- | its number of transactions in the chain and its head: its newest
    -- entries, newest first; the rest is read only if the join goes below
    -- them
    Head !Word64 ![Entry]
  | -- | nothing (a loose address): the join of several members reads the
    -- balance of each such member, and the history of one that has
    -- transactions, with one seek at its newest row; that of one address
    -- reads its history alone
    NoHead
  deriving (Eq, Show)

-- | A member of a join: an address, where it comes from, what the pool
-- does at it, newest first (the first of it in hand), and its history in the chain. One address can
-- be two members, one for the pool and one for the chain, so long as each
-- transaction comes from one of them.
data Part (n :: Net) = Part
  { address :: !(Address n),
    origin :: !Origin,
    posted :: ![Posted],
    -- | the postings after those of @posted@, if there are any: read only if
    -- the join comes to them
    older :: !(Maybe (IO [Posted])),
    history :: !History
  }

-- | The members of a key that its pages left out: nothing of them is above
-- the bound, the newest number that the pages leave out. When the join
-- comes down to it, it asks for the next pages: the members that they
-- bring and what they leave out in turn.
data More (n :: Net) = More {bound :: !Word64, next :: IO ([Part n], Maybe (More n))}

-- | Where a join starts.
data JoinStart
  = -- | at the newest
    FromTop
  | -- | in the pool, at the transaction that entered at this time with this
    -- id, or where it would be
    FromPool !UnixTime !TxHash
  | -- | in the chain, at this number: the pool is left out
    FromNumber !Word64
  deriving (Eq, Show)

-- | The order of a join, newest first when decreasing: the pool above the
-- chain, newest first by time and then by id, lowest first, as
-- 'txRefKey'; the chain by number.
type JoinKey = Either Word64 (UnixTime, Down TxHash)

-- | The entries of a set of members, newest first, as a stream of groups,
-- one for each transaction, given to an action, after so many groups
-- passed over: the members of the pages of the keys, the loose ones and
-- those that the pool touches, and for each key what its pages leave out.
--
-- The lists of the members are merged from the newest down
-- ('mergeDescBounded'). A member of a page is bounded by its newest entry,
-- so its history is read only if the merge comes below its head; a loose
-- member is read at once, from its newest row, if its balance has a
-- transaction; the newest postings of a member in the pool are in memory, and
-- the others are read if the merge comes below them. The members
-- of a key past its pages come when the merge reaches the bound of the
-- key; those of them with no head have their balances read then. Nothing
-- reads a body, nor turns a number into a place: an offset passes over
-- groups at the cost of the entries alone. When every member
-- is of one address and nothing is left out, each group is one entry, and
-- the offset passes over whole rows of its history by their counts
-- ('Haskoin.Store.Database.Query.historySkipC'); its balance is not read.
--
-- From a number, the head of a member counts only below it, and the
-- history is read from the row of its span; from a place in the pool, the
-- postings below it.
withJoin ::
  (KnownNetwork n) =>
  DatabaseReader n -> JoinStart -> Int -> [Part n] -> [More n] -> (ConduitT () (Group n) IO () -> IO a) -> IO a
withJoin r start skip parts mores action =
  joinSource r start skip parts mores >>= action

-- | The stream of 'withJoin', which reads the histories that it comes to:
-- the view of the reader must be held while the stream is read.
joinSource ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  JoinStart ->
  Int ->
  [Part n] ->
  [More n] ->
  IO (ConduitT () (Group n) IO ())
joinSource r start skip parts mores = do
  counts <- if ofOneAddress parts mores then return HashMap.empty else chainCounts r parts
  return (joinedWith r counts start skip parts mores)

-- | Whether every member of a join is of one address, at most one of them
-- has postings of the pool, and nothing is left out.
ofOneAddress :: [Part n] -> [More n] -> Bool
ofOneAddress parts mores =
  null mores
    && length (take 2 (nub (map (.address) parts))) == 1
    && length (take 2 [() | p <- parts, not (null p.posted) || isJust p.older]) < 2

-- | How many transactions the chain has of each member with no head, read
-- together.
chainCounts :: (KnownNetwork n) => DatabaseReader n -> [Part n] -> IO (HashMap (Address n) Word64)
chainCounts r parts = do
  balances <- Q.getBalances r [p.address | p@Part {history = NoHead} <- parts]
  return (HashMap.fromList [(b.address, b.txs) | b <- balances])

-- | 'joinSource' with the counts of the members with no head
-- ('chainCounts'), which a join of one address does not use.
joinedWith ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  HashMap (Address n) Word64 ->
  JoinStart ->
  Int ->
  [Part n] ->
  [More n] ->
  ConduitT () (Group n) IO ()
joinedWith r chained start skip parts mores
  | ofOneAddress parts mores = alone .| grouped
  | otherwise = merged chained parts mores .| grouped .| (dropC skip >> awaitForever yield)
  where
    merged counts ps ms =
      mergeDescBounded
        fst
        (\(_, t) -> Down (t.origin, t.address))
        Nothing
        (concatMap (partStreams counts) ps <> map (moreStream counts) ms)
    -- one address: its postings, then its history, each a group
    alone = do
      left <- foldM passing skip parts
      sequence_ [s | p <- parts, (_, s) <- chainStream (const True) left p]
    -- the postings of a member after so many, and how many of those to pass
    -- over are left
    passing left p = do
      let shown = touches p p.posted
          left' = left - min left (length shown)
      yieldMany (drop left shown)
      case olderFrom start p of
        Nothing -> return left'
        Just rest -> do
          others <- touches p <$> liftIO rest
          yieldMany (drop left' others)
          return (left' - min left' (length others))
    cap = maybe id min (numberFrom start)
    moreStream counts m =
      ( Just (Left (cap m.bound)),
        do
          (ps, m') <- liftIO m.next
          counts' <- HashMap.union counts <$> liftIO (chainCounts r ps)
          merged counts' ps (maybeToList m')
      )
    partStreams counts p = poolStream p <> chainStream (used counts) 0 p
    used counts p = maybe False (> 0) (HashMap.lookup p.address counts)
    touches p qs = [(Right (q.time, Down q.txid), touch p q.paid q.spent) | q <- qs, postedFrom start q]
    poolStream p = case (touches p p.posted, olderFrom start p) of
      ([], Nothing) -> []
      (ps, rest) -> [(Nothing, yieldMany ps >> forM_ rest (\others -> liftIO others >>= yieldMany . touches p))]
    touch p paid spent = Touch {address = p.address, origin = p.origin, paid, spent}
    entries p = mapC (\e -> (Left e.number, touch p e.paid e.spent))
    -- the history of a member in the chain, after so many entries, given
    -- which of the members with no head to read
    chainStream unread k p = case p.history of
      NoHead -> [(Nothing, rest) | unread p]
      Head 0 [] -> []
      Head _ es -> [(Left . cap . (.number) <$> listToMaybe es, (yieldMany (drop k shown) .| entries p) >> rest)]
      where
        (shown, older) = headFrom start p
        rest = forM_ older (\at -> Q.historySkipC r p.address at (k - min k (length shown)) .| entries p)
    grouped = await >>= maybe (return ()) (uncurry gather . fmap pure)
    gather :: JoinKey -> [Touch n] -> ConduitT (JoinKey, Touch n) (Group n) IO ()
    gather k ts =
      await >>= \case
        Just (k', t) | k' == k -> gather k (t : ts)
        other -> do
          yield Group {at = either ChainAt (\(t, Down h) -> PoolAt t h) k, touches = reverse ts}
          maybe (return ()) (\(k', t) -> gather k' [t]) other

-- | The number that a join starts at in the chain, if not at the newest.
numberFrom :: JoinStart -> Maybe Word64
numberFrom = \case
  FromNumber s -> Just s
  _ -> Nothing

-- | Whether a posting of the pool is at or after the start of a join.
postedFrom :: JoinStart -> Posted -> Bool
postedFrom start q = case start of
  FromTop -> True
  FromPool t h -> (q.time, Down q.txid) <= (t, Down h)
  FromNumber _ -> False

-- | The postings of a member that are not in hand, if it has any and the
-- join shows the pool.
olderFrom :: JoinStart -> Part n -> Maybe (IO [Posted])
olderFrom start p = case start of
  FromNumber _ -> Nothing
  _ -> p.older

-- | The entries of the head of a member from the start of a join, and the
-- number that its history is read from for those after them ('Nothing' for
-- its newest), if it has more.
headFrom :: JoinStart -> Part n -> ([Entry], Maybe (Maybe Word64))
headFrom start p = case p.history of
  NoHead -> ([], Just from)
  Head n es -> case reverse es of
    [] | n > 0 -> error ("No head for the transactions of " <> show p.address)
    oldest : _
      | n > fromIntegral (length es) && oldest.number > 0 ->
          (shown es, Just (Just (maybe id min from (oldest.number - 1))))
    _ -> (shown es, Nothing)
  where
    from = numberFrom start
    shown = filter (\e -> maybe True (e.number <=) from)

-- | Where the page of a query of a join starts (@pageStart@): as a t'From'
-- for the join of unspent outputs, and as a t'JoinStart' for that of
-- entries, where a place in the chain is the number of the last
-- transaction at or before it ('Haskoin.Store.Database.Query.startNumber'), and a place above the
-- best block is above every number. 'Nothing' if it starts at a
-- transaction that neither the pool nor the chain has.
joinFrom :: DatabaseReader n -> PoolReads n -> Maybe Start -> IO (Maybe (From, JoinStart))
joinFrom r pool s =
  pageStart r pool s >>= mapM (\f -> (f,) <$> joinStart f)
  where
    joinStart = \case
      Top -> return FromTop
      InMempool t h -> return (FromPool t h)
      InChain b -> maybe (FromNumber maxBound) FromNumber <$> Q.startNumber r b

-- | The transactions of groups of a join, in their order: the numbers of
-- the chain turned into places, and the ids read from the rows of their
-- blocks, all at once. For the groups shown, after an offset.
groupRefs :: DatabaseReader n -> [Group n] -> IO [TxRef]
groupRefs r gs = do
  rows <- Q.withPlaces r $ \places -> rowsOf places [] gs
  rowTxs r rows
  where
    -- a loop that keeps no frame for each group: a page may hold many
    rowsOf _ acc [] = return (reverse acc)
    rowsOf places acc (g : more) = do
      !x <- row places g
      rowsOf places (x : acc) more
    row places g = case g.at of
      PoolAt t h -> return (Pooled TxRef {block = MemRef t, txid = h})
      ChainAt n -> uncurry Chained <$> Q.placeAt places n

-- | The transactions of a join after so many, at most so many (none for no
-- limit): in hand if they are no more rows than the bound given
-- ('rowsInHand'), or else through @joinSource@.
refsPast ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Int ->
  JoinStart ->
  Int ->
  Int ->
  [Part n] ->
  [More n] ->
  IO [TxRef]
refsPast r bound start skip most parts mores =
  refsInHand r bound start skip most parts mores >>= \case
    Right (pooled, numbers) -> (pooled <>) . refPageList <$> Q.refPage r numbers
    Left source -> runConduit (source .| sinkList) >>= groupRefs r

-- | 'refsPast' in pages of so many, in arrays if the pool has none of them.
-- The view of the reader must be held while the pages are read.
refPagesOf ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Int ->
  JoinStart ->
  Int ->
  Int ->
  Int ->
  [Part n] ->
  [More n] ->
  IO RefPages
refPagesOf r bound start skip most size parts mores =
  refsInHand r bound start skip most parts mores >>= \case
    Right ([], numbers) -> RefArrays <$> pagesInHand size (VU.length numbers) (chained numbers)
    Right (pooled, numbers) ->
      RefLists
        <$> pagesInHand
          size
          (length pooled + VU.length numbers)
          ( \at n -> do
              let first = take n (drop at pooled)
              page <- Q.refPage r (VU.take (n - length first) (VU.drop (at - length pooled) numbers))
              return (first <> refPageList page)
          )
    Left source -> RefLists <$> conduitPages size source (groupRefs r)
  where
    chained numbers at n = Q.refPage r (VU.take n (VU.drop at numbers))

-- | The transactions of a join as 'refsPast': those of the pool and the
-- numbers of those of the chain, all in hand, or else the stream of the
-- join. They are in hand if nothing is left out of the pages of the keys,
-- all the postings of the pool are in hand
-- and the histories have few enough entries ('fewRows'): each is read at
-- once, and their numbers are put in order once
-- ('Haskoin.Store.Database.Query.numbersTogether').
refsInHand ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Int ->
  JoinStart ->
  Int ->
  Int ->
  [Part n] ->
  [More n] ->
  IO (Either (ConduitT () (Group n) IO ()) ([TxRef], VU.Vector Word64))
refsInHand r bound start skip most parts mores
  | ofOneAddress parts mores = return (Left (streamed HashMap.empty))
  | otherwise = do
      counts <- chainCounts r parts
      if null mores && all (isNothing . olderFrom start) parts && fewRows bound joined want (map (rowsOf counts) parts)
        then Right . shown <$> Q.numbersTogether r (map atHand parts) (mapMaybe (unread counts) parts)
        else return (Left (streamed counts))
  where
    want = wanted skip most
    -- the join reads 32 entries of each history that it opens
    joined open _ = 32 * open
    streamed counts = joinedWith r counts start skip parts mores .| (if most <= 0 then mapC id else takeC most)
    pooled =
      [ TxRef {block = MemRef t, txid = h}
      | (t, Down h) <-
          Set.toDescList (Set.fromList [(q.time, Down q.txid) | p <- parts, q <- p.posted, postedFrom start q])
      ]
    shown numbers =
      ( drop skip (maybe id take want pooled),
        VU.drop (skip - length pooled) (maybe id (\n -> VU.take (n - length pooled)) want numbers)
      )
    atHand p = VU.fromList (map (.number) (fst (headFrom start p)))
    -- what is left to read of the history of a member
    unread counts p = do
      from <- snd (headFrom start p)
      let left = maybe maxBound (subtract (length (fst (headFrom start p)))) want
      if left <= 0 || entriesOf counts p == 0 then Nothing else Just (p.address, from, left)
    rowsOf counts p = (maybe id min want (entriesOf counts p), isJust (snd (headFrom start p)) && isHead p)
    entriesOf :: HashMap (Address n) Word64 -> Part n -> Int
    entriesOf counts p = case p.history of
      Head n _ -> fromIntegral n
      NoHead -> maybe 0 fromIntegral (HashMap.lookup p.address counts)
    isHead p = case p.history of
      Head _ _ -> True
      NoHead -> False

-- | A member of the join of unspent outputs: an address, where it comes
-- from, the outputs that the pool pays to it and does not spend, newest
-- first ('unspentKey'), the outputs of the chain at it that the pool
-- spends, how many unspent outputs it has in the chain ('Nothing' where
-- its balance was not read, so it may have some), and the number of its
-- newest transaction in the chain if it is known (the head of its page): no
-- output of the chain at it is newer.
data CoinPart (n :: Net) = CoinPart
  { address :: !(Address n),
    origin :: !Origin,
    made :: ![Unspent n],
    spentByPool :: ![OutPoint],
    chain :: !(Maybe Word64),
    newest :: !(Maybe Word64)
  }
  deriving (Eq, Show)

-- | Whether the outputs of the chain at a member are to be read.
inChainToo :: CoinPart n -> Bool
inChainToo p = p.chain /= Just 0

-- | Whether the outputs of a member are those of the chain at it.
untouched :: CoinPart n -> Bool
untouched p = inChainToo p && null p.made && null p.spentByPool

-- | How many rows of the chain the answer to one request reads in hand
-- (@coinsInHand@). An output in hand takes about 40 words: 20 of its own, 6
-- with its origin and its place in the order, 9 of the lists that it goes
-- through while they are put in order, and some to spare; and its row takes
-- about 180 bytes until it is decoded. So a request holds at most 8 MB of
-- both, about what the join holds for 250 open members: a buffer of 16 KB
-- for each of the two layers of the chain's files.
rowsInHand :: Int
rowsInHand = 16384

-- | Whether a page that ends after so many items ('Nothing' for one that
-- does not end) is read in hand from its members, each given how many rows
-- it has to read, at most those that the page can need, and whether the
-- join could leave it closed: if that is no more rows than the bound, nor
-- more than the join reads, by the function given, of so many open members
-- for a page of so many items; one of those members alone can need the
-- whole page. The join opens about as many of the members that it can leave
-- closed as the page has items.
fewRows :: Int -> (Int -> Int -> Int) -> Maybe Int -> [(Int, Bool)] -> Bool
fewRows bound joined want members = sum (map fst open) <= most && maybe True (closed <=) want
  where
    open = filter ((> 0) . fst) members
    closed = length (filter snd open)
    most = maybe bound (\w -> min bound (max w (joined (length open) w))) want

-- | Whether the outputs of these members, so many from the start of the
-- page, are read in hand (@fewRows@): not if the count of one is not known.
-- The join reads the outputs of a member in batches that double
-- ('Haskoin.Store.Database.Query.chainUnspentsPastC'), so it reads at most
-- 'coinBatch' rows of each member and twice the outputs of the page.
inHand :: Int -> Maybe Int -> [CoinPart n] -> Bool
inHand bound want parts = maybe False (fewRows bound joined want) (mapM member parts)
  where
    joined open items = coinBatch * open + 2 * items
    member p = (\n -> (maybe id (min . rowsPast p) want (fromIntegral n), null p.made && isJust p.newest)) <$> p.chain

-- | How many rows of the chain at a member hold its first outputs, so many.
rowsPast :: CoinPart n -> Int -> Int
rowsPast p n = n + length p.spentByPool

-- | The outputs of 'coinSource', at most so many, as a list: the
-- outputs of the pool, then those of the chain at all the members, read at
-- once and put in order once ('Haskoin.Store.Database.Query.unspentsTogether').
coinsInHand ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  From ->
  Int ->
  Maybe Int ->
  [CoinPart n] ->
  IO [(Origin, Unspent n)]
coinsInHand r from skip want parts = do
  chained <-
    Q.unspentsTogether
      r
      (inChain from)
      [(p.address, maybe maxBound (rowsPast p) want, kept p) | p <- parts, inChainToo p]
  return (drop skip (maybe id take want (pooled <> chained)))
  where
    pooled = sortOn (Down . unspentKey . snd) [(p.origin, u) | p <- parts, u <- p.made, startsAt from u]
    kept p
      | null p.spentByPool = Just . (p.origin,)
      | otherwise =
          let spent = HashSet.fromList p.spentByPool
           in \u -> if HashSet.member u.outpoint spent then Nothing else Just (p.origin, u)

-- | How many outputs a page takes from where it starts, with those that it
-- skips: 'Nothing' for no limit.
wanted :: Int -> Int -> Maybe Int
wanted skip most = if most <= 0 then Nothing else Just (skip + most)

-- | Whether an output of the pool is at or after the start of a page.
startsAt :: From -> Unspent n -> Bool
startsAt from u = case from of
  Top -> True
  InMempool t h -> unspentKey u <= (MemRef t, Down (encodeSmall (OutPoint h 0)))
  InChain _ -> False

-- | The outputs of 'coinSource', at most so many (none for no
-- limit), as a list: for one member in the chain that the pool does not
-- touch, read in one strict loop of its index; for several, in hand if they
-- are no more rows than the bound given ('inHand'), or else through the
-- join.
coinsPast ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Int ->
  From ->
  Int ->
  Int ->
  [CoinPart n] ->
  IO [(Origin, Unspent n)]
coinsPast r bound from skip most parts = case parts of
  [p]
    | untouched p ->
        map (p.origin,) <$> Q.unspentsPast r (inChain from) p.address skip most
  _
    | inHand bound want parts -> coinsInHand r from skip want parts
    | otherwise ->
        coinSource r from skip parts >>= \c ->
          runConduit (c .| (if most <= 0 then mapC id else takeC most) .| sinkList)
  where
    want = wanted skip most

-- | The outputs of 'coinSource' in pages of so many, at most so many (none
-- for no limit), each made by a function of where its address comes from.
-- For one member in the chain that the pool does not touch, read page by
-- page from its index ('Haskoin.Store.Database.Query.unspentPages'); for
-- several, in hand if they are no more rows than the bound given
-- ('inHand'), or else through the join. The view of the reader must be held
-- while the pages are read.
coinPagesOf ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Int ->
  From ->
  Int ->
  Int ->
  Int ->
  [CoinPart n] ->
  (Origin -> Unspent n -> a) ->
  IO (Pages a)
coinPagesOf r bound from skip most size parts make = case parts of
  [p]
    | untouched p ->
        Q.unspentPages r (inChain from) p.address skip most size (make p.origin)
  _
    | inHand bound want parts ->
        coinsInHand r from skip want parts >>= \us ->
          pagesInHand size (length us) (\at n -> return (map (uncurry make) (take n (drop at us))))
    | otherwise -> do
        source <- coinSource r from skip parts
        conduitPages size (source .| (if most <= 0 then mapC id else takeC most) .| mapC (uncurry make)) return
  where
    want = wanted skip most

-- | The unspent outputs of a set of members, newest first ('unspentKey'),
-- each with where its address comes from, from where a page starts, after
-- so many. A member whose newest transaction in the chain is known, and to
-- which the pool pays nothing, is bounded by the place of that
-- transaction: it is opened only when the join comes down to it, so a
-- page of a key opens about as many members as it shows. Every other
-- member with unspent outputs in the chain is opened at once. What the
-- pool does comes with the members, so nothing more is asked of it. A
-- stream of one member in the chain that the pool does not touch passes
-- over the first outputs in its index, without reading them; any other
-- drops them from the join. The view of the reader must be held while the
-- stream is read.
coinSource ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  From ->
  Int ->
  [CoinPart n] ->
  IO (ConduitT () (Origin, Unspent n) IO ())
coinSource r from skip parts = case parts of
  [p]
    | untouched p ->
        return (chainUnspentsPastC r from p.address skip .| mapC (p.origin,))
  _ -> do
    bounds <- Q.withPlaces r $ \places -> mapM (boundOf places) parts
    return (mergeDescBounded key key Nothing (zip bounds (map stream parts)) .| (dropC skip >> mapC id))
  where
    key = unspentKey . snd
    -- no output of the member is above the place of its newest transaction
    boundOf places p = case p.newest of
      Just n | null p.made -> (\b -> Just (b, Down BS.empty)) <$> Q.placeOf places n
      _ -> return Nothing
    stream p = do
      yieldMany [(p.origin, u) | u <- p.made, startsAt from u]
      when (inChainToo p) $ do
        let spent = HashSet.fromList p.spentByPool
        chainUnspentsC r from p.address
          .| filterC (\u -> not (HashSet.member u.outpoint spent))
          .| mapC (p.origin,)

-------------------------------------------------------------------------------
-- Tokens
-------------------------------------------------------------------------------

-- | The token balances of an address, one per category, in the order of
-- the categories' bytes as the chain keeps them, with the pool applied:
-- the categories of the chain, and those that only the pool moves at the
-- address.
getAddressTokens ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  PoolReads n ->
  Address n ->
  IO (Pages (TokenBalance n))
getAddressTokens r pool a = do
  pooled <- pool.addressTokens a
  conduitPages
    pageItems
    (Q.addressTokensC r a .| overlayC pooled .| mapC (\(c, v, t) -> tokenBalance a c v t))
    return

-- | The holders of a category now, one token balance per address, in the
-- order of the addresses' bytes as the chain keeps them, with the pool
-- applied, a page at a time ('holdersPage'). 'Nothing' if the page needs
-- more than so many records of the chain.
getTokenHolders ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  PoolReads n ->
  TxHash ->
  Word32 ->
  Limits ->
  IO (Maybe [TokenBalance n])
getTokenHolders r pool c most limits = do
  pooled <- pool.categoryHolders c
  Q.withCategoryHolders r c $ \chain -> runConduit (chain .| holdersPage c most pooled limits)

-- | Where the walk of 'holdersPage' is in the records of the chain.
data ChainAt (n :: Net)
  = -- | the next record is not read yet
    Unread
  | -- | there is no record left
    Ended
  | -- | the next record, read and not yet listed
    Next !(Address n, TokBalVal)

-- | A page of the holders of a category now, from the records of the
-- chain, in the order of the addresses' bytes, and what the pool does at
-- each address, in no order.
--
-- The chain keeps a record for every address that ever held the category,
-- and the pool has every address that it touches. Both are walked
-- together, by address, and each balance with the pool applied
-- ('tokenBalance') is listed only if it holds something now
-- ('holdsTokens'). The offset and the limit count the balances listed, so
-- a page is full unless the list ends, whatever the records of past
-- holders between them.
--
-- A walk reads at most @most@ records of the chain: one that needs
-- another gives 'Nothing'. The pool is not bounded here; its fold of the
-- category is read whole, as for every request of the category. A record
-- is read only when the page needs it, so a page that is full or a list
-- that ends within the bound is answered.
holdersPage ::
  (KnownNetwork n, Monad m) =>
  TxHash ->
  Word32 ->
  [(Address n, PoolTokens)] ->
  Limits ->
  ConduitT (Address n, TokBalVal) o m (Maybe [TokenBalance n])
holdersPage c most pooled limits = walk Unread 0 (sortOn (encodeSmall . fst) pooled) limits.offset 0 []
  where
    walk at n ps skipped taken acc
      | limits.limit > 0 && taken >= limits.limit = return (Just (reverse acc))
      | otherwise = case (at, ps) of
          (Unread, _) ->
            await >>= \case
              Nothing -> walk Ended n ps skipped taken acc
              Just x
                | n >= most -> return Nothing
                | otherwise -> walk (Next x) (n + 1) ps skipped taken acc
          (Ended, []) -> return (Just (reverse acc))
          (Ended, (b, t) : rest) -> listed (b, defaultTokBalVal, Just t) Ended rest
          (Next (a, v), []) -> listed (a, v, Nothing) Unread []
          (Next (a, v), (b, t) : rest) -> case compare (encodeSmall a) (encodeSmall b) of
            LT -> listed (a, v, Nothing) Unread ps
            EQ -> listed (a, v, Just t) Unread rest
            GT -> listed (b, defaultTokBalVal, Just t) at rest
      where
        listed (a, v, t) at' ps'
          | not (holdsTokens balance) = walk at' n ps' skipped taken acc
          | skipped > 0 = walk at' n ps' (skipped - 1) taken acc
          | otherwise = walk at' n ps' skipped (taken + 1) (balance : acc)
          where
            balance = tokenBalance a c v t

-- | Whether a token balance holds something of its category now: fungible
-- tokens or a non-fungible token, in the chain or in the pool. Each part
-- is zero or more ('tokenBalance' fails below zero), so none cancels
-- another. The tokens of the chain that the pool uses up are not counted
-- ('tokenBalance' takes them off), so an address whose every token the
-- pool moves away, with nothing coming back, holds nothing.
holdsTokens :: TokenBalance n -> Bool
holdsTokens b = b.confirmedTokens.get > 0 || b.unconfirmedTokens.get > 0 || b.nfts > 0

-- | The token balances that an address has in the chain, in the order of
-- the categories' bytes, with what the pool does to its tokens, in no order:
-- one for each category that either has, in the same order.
overlayC ::
  (Monad m) =>
  [(TxHash, PoolTokens)] ->
  ConduitT (TxHash, TokBalVal) (TxHash, TokBalVal, Maybe PoolTokens) m ()
overlayC = go . sortOn (encodeSmall . fst)
  where
    go ps =
      await >>= \case
        Nothing -> yieldMany (map alone ps)
        Just (c, v) -> do
          let (before, rest) = span ((< encodeSmall c) . encodeSmall . fst) ps
          yieldMany (map alone before)
          case rest of
            (c', t) : after | c' == c -> yield (c, v, Just t) >> go after
            _ -> yield (c, v, Nothing) >> go rest
    alone (c, t) = (c, defaultTokBalVal, Just t)

-- | A token balance as the API answers it, from what the chain has, with
-- what the pool does applied, as 'applySummary' does for a balance.
-- The pool never uses up more tokens than the chain has at the address,
-- at one state: a difference below zero fails the request, naming the
-- address and the category (@less@). The amounts received of the chain
-- and of the pool are added with 'addReceived': at 2^64 - 1 the sum stops,
-- a lower bound of the true one, as the chain's own does.
tokenBalance :: Address n -> TxHash -> TokBalVal -> Maybe PoolTokens -> TokenBalance n
tokenBalance address category v = \case
  Nothing ->
    TokenBalance
      { address,
        category,
        confirmedTokens = TokenAmount v.amount,
        unconfirmedTokens = TokenAmount 0,
        nfts = v.nfts,
        tokenUtxo = v.outputs,
        tokenTxs = v.count,
        receivedTokens = TokenAmount v.received
      }
  Just p ->
    TokenBalance
      { address,
        category,
        confirmedTokens = TokenAmount (minus "amount" v.amount p.spent),
        unconfirmedTokens = TokenAmount p.free,
        nfts = minus "nfts" v.nfts p.spentNfts + p.freeNfts,
        tokenUtxo = minus "outputs" v.outputs p.spentOutputs + p.freeOutputs,
        tokenTxs = v.count + p.txs,
        receivedTokens = TokenAmount (addReceived v.received p.received)
      }
  where
    minus field =
      less (unwords ["The tokens of category", show category, "at", show address, "with the pool:", field])

-- | Transactions that moved tokens of a category, newest first: those of
-- the pool, then those of the chain, paged as those of an address.
getTokenTxs :: DatabaseReader n -> PoolReads n -> TxHash -> Limits -> IO (Pages TxRef)
getTokenTxs r pool c limits = inPages r pool limits $ \from ->
  return (Q.joinedC txRefKey [inPool from >> Q.chainCatTxsC r (inChain from) c] limits)
  where
    inPool from = case from of
      InChain _ -> return ()
      Top -> stream Nothing
      InMempool time h -> stream (Just (time, h))
    stream start =
      pages id (pool.categoryTxs c) (firstPage limits) start .| mapC (\(t, h) -> TxRef {block = MemRef t, txid = h})

-- | Unspent outputs that hold tokens of a category, newest first: those
-- that the pool makes and does not use up, then those of the chain that
-- the pool does not use up, as for an address ('unspentStream').
getTokenUnspents ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  PoolReads n ->
  TxHash ->
  Limits ->
  IO (Pages (Unspent n))
getTokenUnspents r pool c limits = inPages r pool limits $ \from -> do
  summary <- pool.categorySummary c
  let stream =
        unspentStream
          from
          limits
          (maybe False ((> 0) . (.free)) summary)
          (pool.categoryOuts c)
          (fmap (map isJust) . pool.spenders)
          (maybe 0 (.spent) summary)
          (Q.chainCatUnspentsC r (inChain from) c)
  return (Q.joinedC unspentKey [stream] limits)
