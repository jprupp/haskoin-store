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
-- summaries, the entries of an address by the page, bodies, spenders,
-- its list, and what it does to tokens (CashTokens). A pool far away
-- answers each in one round trip, and 'emptyPool' answers for no pool at
-- all, which is how the chain alone is read ('chainRead').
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
    From (..),
    applySummary,
    Known (..),
    xPubKnownTxs,
    xPubKnownUnspents,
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
    withCoinJoin,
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
    concatMapC,
    dropC,
    filterC,
    lift,
    liftIO,
    mapC,
    runConduit,
    sinkList,
    yield,
    yieldMany,
    (.|),
  )
import Control.Applicative ((<|>))
import Control.Exception (throwIO)
import Control.Monad (unless, when)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Data.Default (def)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub, sortOn, zip4)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, maybeToList)
import Data.Ord (Down (..))
import Data.Serialize (Serialize, encode)
import Data.Word (Word16, Word32, Word64)
import Database.RocksDB (Iterator)
import Database.RocksDB.Query (matchingAsListCF)
import Haskoin
  ( Address,
    OutPoint (..),
    Tx (..),
    TxHash,
    TxOut (..),
    blockHashToHex,
    eitherToMaybe,
    headerHash,
    scriptToAddressBS,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Common
  ( Limits (..),
    Start (..),
    StoreRead (..),
    applyLimitsC,
    blockBytePieces,
    blockTxPieces,
    deOffset,
    joinDescBounded,
    mergeDescBounded,
    mergeDescGroups,
    scanXPubBals,
    txRefKey,
    unspentKey,
    xPubSummary,
    xPubTxCount,
  )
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
    nullBalance,
    toTransactionWithId,
    zeroBalance,
  )
import Haskoin.Store.Database.BlockPages (blockSlices, blockTxBytePages, blockTxDataPages)
import Haskoin.Store.Database.Bodies (chainTxBytes, chainTxData)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    Derived (..),
    addrOutCF,
    addrTxCF,
    catOutCF,
    catTxCF,
    derivedAddrs,
    txCF,
    withSnapshotReader,
  )
import Haskoin.Store.Database.Types
  ( AddrOutKey (..),
    AddrTxKey (..),
    CatOutKey (..),
    CatTxKey (..),
    CategorySummary (..),
    Entry (..),
    MemSummary (..),
    OutVal (..),
    PoolTokens (..),
    TokBalVal (..),
    TxKey (..),
    addReceived,
    decodeTxKey,
    toUnspent,
  )
import Haskoin.Store.Web.Pieces (pageSpans)

-- | What a mempool has, as much as the queries need of it. Each function
-- answers about the pool as it is when asked: one that goes with a block
-- must fail, by throwing, when the pool has moved to another.
data PoolReads = PoolReads
  { -- | the summary of each address, in their order, or 'Nothing' for an
    -- address that the pool does not touch
    summaries :: [Address] -> IO [Maybe MemSummary],
    -- | transactions of an address, newest first and in the order of their
    -- hashes within a second, from the one that entered at a time with a
    -- hash, or where it would be, or from the newest; at most so many
    addressTxs :: Address -> Maybe (UnixTime, TxHash) -> Int -> IO [(UnixTime, TxHash)],
    -- | outputs that the pool pays to an address, in the same order, from
    -- one of a time or from the newest, at most so many, each with whether
    -- the pool also spends it
    addressOuts :: Address -> Maybe (UnixTime, OutPoint) -> Int -> IO [(Unspent, Bool)],
    -- | whether the pool spends each of some outputs of an address
    spentOutputs :: Address -> [OutPoint] -> IO [Bool],
    -- | for each of some transactions, in their order: its body if it is
    -- in the pool, without spenders, and the inputs of the pool that spend
    -- its outputs, by output, whether it is in the pool or in the chain.
    -- The two come together because nearly every question about a
    -- transaction needs both, and a pool that is far away answers them in
    -- one go.
    bodies :: [TxHash] -> IO [(Maybe TxData, IntMap.IntMap Spender)],
    -- | the input of the pool that spends each output, if one does
    spenders :: [OutPoint] -> IO [Maybe Spender],
    -- | the list of the pool, newest first and by hash downwards within a
    -- second, from an offset, at most so many, or all of it for 0
    page :: Word32 -> Word32 -> IO [(UnixTime, TxHash)],
    -- | the transactions of the pool whose hash starts with six bytes, as
    -- 'decodeTxKey' gives them
    startingWith :: (Word32, Word16) -> IO [TxHash],
    -- | what the pool does to the tokens of each category at an address,
    -- in no order (CashTokens)
    addressTokens :: Address -> IO [(TxHash, PoolTokens)],
    -- | what the pool does to the tokens of a category at each address, in
    -- no order
    categoryHolders :: TxHash -> IO [(Address, PoolTokens)],
    -- | what the pool does to a category, or 'Nothing' if it does not move
    -- it
    categorySummary :: TxHash -> IO (Maybe CategorySummary),
    -- | transactions that move tokens of a category, as 'addressTxs'
    categoryTxs :: TxHash -> Maybe (UnixTime, TxHash) -> Int -> IO [(UnixTime, TxHash)],
    -- | outputs that the pool makes and that hold tokens of a category, as
    -- 'addressOuts', each with whether the pool also uses it up
    categoryOuts :: TxHash -> Maybe (UnixTime, OutPoint) -> Int -> IO [(Unspent, Bool)]
  }

-- | The queries of a store that answers from the chain as a reader has it,
-- which is to be the view of the database at a block, with a pool on top.
pooledRead :: DatabaseReader -> PoolReads -> StoreRead
pooledRead r pool =
  StoreRead
    { net = r.net,
      getBestBlock = Q.getBestBlock r,
      getBlocksAtHeight = Q.getBlocksAtHeight r,
      getBlock = Q.getBlock r,
      getBlockHead = Q.getBlockHead r,
      getBlockTxIds = \size b -> Q.txIdPages r (headerHash b.header) b.count size,
      getTxData = \h -> only <$> getManyTxData r pool [h],
      getManyTxData = getManyTxData r pool,
      getManyTxBytes = getManyTxBytes r pool,
      getBlockSlices = blockSlices r,
      getBlockTransactions = tipBlockTransactions r pool (pooledRead r pool),
      getBlockTxBytes = tipBlockTxBytes r (pooledRead r pool),
      getSpender = getSpender r pool,
      getBalance = getBalance r pool,
      getUnspent = getUnspent r pool,
      getMempool = pool.page 0 0,
      getMempoolPage = \l -> pool.page l.offset l.limit,
      getAddressesTxs = getAddressesTxs r pool,
      getAddressesUnspents = getAddressesUnspents r pool,
      initialGap = r.initGap,
      maxGap = r.maxGap,
      getNumTxData = getNumTxData r pool,
      getBalances = getBalances r pool,
      getAddressTxs = \a -> getAddressesTxs r pool [a],
      getAddressUnspents = \a -> getAddressesUnspents r pool [a],
      xPubBals = \xpub -> do
        Derived ext chg <- derivedAddrs r xpub
        scanXPubBals (getBalances r pool) r.initGap r.maxGap ext chg,
      xPubTotals = \xpub -> (\bs -> (xPubSummary bs, xPubTxCount bs)) <$> (pooledRead r pool).xPubBals xpub,
      xPubUnspents = \_ -> xPubUnspents r pool,
      xPubTxs = \_ xbals -> getAddressesTxs r pool (Q.usedAddresses xbals),
      getAddressTokens = getAddressTokens r pool,
      getTokenHolders = getTokenHolders r pool,
      getTokenTxs = getTokenTxs r pool,
      getTokenUnspents = getTokenUnspents r pool
    }
  where
    only = \case
      [found] -> found
      _ -> Nothing

-- | A pool that has nothing. The queries of this module with it answer
-- from the chain alone.
emptyPool :: PoolReads
emptyPool =
  PoolReads
    { summaries = return . map (const Nothing),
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

-- | The queries of the chain alone, each on a snapshot of the database of
-- its own, taken when it is asked: for code that asks one thing at a time,
-- outside of a request, such as the block store and the web server before
-- it has a view of the fleet tip. Queries asked one after the other may see
-- different blocks.
chainRead :: DatabaseReader -> StoreRead
chainRead r =
  StoreRead
    { net = r.net,
      getBestBlock = one (.getBestBlock),
      getBlocksAtHeight = \h -> one (\q -> q.getBlocksAtHeight h),
      getBlock = \h -> one (\q -> q.getBlock h),
      getBlockHead = \h -> one (\q -> q.getBlockHead h),
      -- each page on a snapshot of its own, as the other queries
      getBlockTxIds = \size b ->
        [ withSnapshotReader r (\s -> Q.txIdsFrom s (headerHash b.header) start n)
        | (start, n) <- pageSpans size b.count
        ],
      getTxData = \h -> one (\q -> q.getTxData h),
      getManyTxData = \hs -> one (\q -> q.getManyTxData hs),
      getManyTxBytes = \hs -> one (\q -> q.getManyTxBytes hs),
      -- the slices are read in the node's files, not in the database
      getBlockSlices = \h -> one (\q -> q.getBlockSlices h),
      -- each piece on a snapshot of its own, as the other queries, by key
      getBlockTransactions = \size b -> return (blockTxPieces (chainRead r) size b),
      getBlockTxBytes = \size b -> return (blockBytePieces (chainRead r) size b),
      getSpender = \p -> one (\q -> q.getSpender p),
      getBalance = \a -> one (\q -> q.getBalance a),
      getUnspent = \p -> one (\q -> q.getUnspent p),
      getMempool = return [],
      getMempoolPage = \_ -> return [],
      getAddressesTxs = \as l -> one (\q -> q.getAddressesTxs as l),
      getAddressesUnspents = \as l -> one (\q -> q.getAddressesUnspents as l),
      initialGap = r.initGap,
      maxGap = r.maxGap,
      getNumTxData = \n -> one (\q -> q.getNumTxData n),
      getBalances = \as -> one (\q -> q.getBalances as),
      getAddressTxs = \a l -> one (\q -> q.getAddressTxs a l),
      getAddressUnspents = \a l -> one (\q -> q.getAddressUnspents a l),
      xPubBals = \x -> one (\q -> q.xPubBals x),
      xPubTotals = \x -> one (\q -> q.xPubTotals x),
      xPubUnspents = \x bs l -> one (\q -> q.xPubUnspents x bs l),
      xPubTxs = \x bs l -> one (\q -> q.xPubTxs x bs l),
      getAddressTokens = \a -> one (\q -> q.getAddressTokens a),
      getTokenHolders = \c n l -> one (\q -> q.getTokenHolders c n l),
      getTokenTxs = \c l -> one (\q -> q.getTokenTxs c l),
      getTokenUnspents = \c l -> one (\q -> q.getTokenUnspents c l)
    }
  where
    one :: (StoreRead -> IO a) -> IO a
    one f = withSnapshotReader r (\s -> f (pooledRead s emptyPool))

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | Add the spenders that the pool has for the outputs of a transaction
-- to those in its body.
withSpenders :: HashMap TxHash (IntMap.IntMap Spender) -> TxHash -> TxData -> TxData
withSpenders spent h td = case HashMap.lookup h spent of
  Nothing -> td
  Just unconfirmed ->
    TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp (IntMap.union td.spenders unconfirmed)

-- | Data of many transactions, in the order of the hashes: those of the
-- pool from it, the others from the chain, each with the spenders that
-- blocks and the pool give to its outputs. Deleted ones are not known.
getManyTxData :: DatabaseReader -> PoolReads -> [TxHash] -> IO [Maybe TxData]
getManyTxData _ _ [] = return []
getManyTxData r pool hs = do
  found <- known r pool hs
  return [Map.lookup h found | h <- hs]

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
-- "Haskoin.Store.Logic"). Before the status, the ids of the block are
-- read from their chunks ('Haskoin.Store.Database.Query.blockTxIds'), with
-- no hash computed, and the spenders that the pool has for their outputs
-- are asked in a few questions, for the whole block: the answer is of one
-- moment of the pool, whatever the pool does while it is sent, and a tip
-- that moves does not end it. Then each piece reads on in the records of
-- the block, where the piece before it stopped
-- ('Haskoin.Store.Database.BlockPages.blockTxDataPages'), and the
-- spenders of its outputs in the chain with one multi-get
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
tipBlockTransactions :: DatabaseReader -> PoolReads -> StoreRead -> Int -> BlockHead -> IO [(Int, IO [Transaction])]
tipBlockTransactions r pool byKey size b =
  blockTxDataPages r b size >>= \case
    Nothing -> return (blockTxPieces byKey size b)
    Just parts -> do
      -- the ids, and the spenders in the pool, of the whole block at once,
      -- before the status: as one answer, whatever the pool does while it
      -- is sent, and a few questions to the pool, not one a page
      ids <- Q.blockTxIds r h b.count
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
        [ toTransactionWithId r.net txid $
            withSpenders (HashMap.singleton txid inPool) txid $
              TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp (IntMap.union td.spenders atTip)
        | (txid, td, atTip, inPool) <- zip4 ids tds chain inPools
        ]

-- | The spenders that the pool has for the outputs of each transaction,
-- asked in questions of @poolBatch@ hashes, or 'Nothing' if the pool has
-- the body of any of them.
poolSpenders :: PoolReads -> [TxHash] -> IO (Maybe [IntMap.IntMap Spender])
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
tipBlockTxBytes :: DatabaseReader -> StoreRead -> Int -> BlockHead -> IO [(Int, IO [ByteString])]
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

-- | Transactions in the format of the network: those that the pool has,
-- serialized from what it gives, and those that the chain has, as the
-- node's files hold them, for the others, without spenders.
getManyTxBytes :: DatabaseReader -> PoolReads -> [TxHash] -> IO [Maybe BS.ByteString]
getManyTxBytes _ _ [] = return []
getManyTxBytes r pool hs = do
  inPool <- zip hs <$> pool.bodies hs
  let unconfirmed = Map.fromList [(h, runPutS (serialize td.tx)) | (h, (Just td, _)) <- inPool]
      rest = filter (`Map.notMember` unconfirmed) hs
  refs <- Q.getTxRefs r rest
  let confirmed = [(h, ref) | (h, Just ref) <- zip rest refs]
  chain <- Map.fromList . zip (map fst confirmed) <$> chainTxBytes r confirmed
  return [Map.lookup h unconfirmed <|> Map.lookup h chain | h <- hs]

-- | The data of transactions by hash: those that the pool has, and those
-- that the chain has for the others, each with the spenders that blocks
-- and the pool give to its outputs. One read of the pool, and one of the
-- chain for what the pool does not have.
known :: DatabaseReader -> PoolReads -> [TxHash] -> IO (Map TxHash TxData)
known _ _ [] = return Map.empty
known r pool hs = do
  inPool <- zip hs <$> pool.bodies hs
  let unconfirmed = Map.fromList [(h, td) | (h, (Just td, _)) <- inPool]
      spent = HashMap.fromList [(h, spenders) | (h, (_, spenders)) <- inPool, not (IntMap.null spenders)]
      rest = filter (`Map.notMember` unconfirmed) hs
  chain <- case rest of
    [] -> return Map.empty
    _ -> do
      refs <- Q.getTxRefs r rest
      let confirmed = [(h, ref) | (h, Just ref) <- zip rest refs]
      tds <- chainTxData r confirmed
      -- with the spenders that blocks give to their outputs
      Map.fromList . zip (map fst confirmed) <$> Q.withChainSpenders r (zip (map fst confirmed) tds)
  return (Map.mapWithKey (withSpenders spent) (unconfirmed <> chain))

-- | Transactions whose hash, read as a number, matches a short identifier
-- of the Blockchain.info API, in the order of their hashes.
getNumTxData :: DatabaseReader -> PoolReads -> Word64 -> IO [TxData]
getNumTxData r pool i = do
  inPool <- pool.startingWith prefix
  chain <- matchingAsListCF r.db (txCF r.db) (TxKeyS prefix)
  let confirmed = [h | (TxKey h, _ :: BlockRef) <- chain]
  found <- known r pool (filter seventh (inPool <> confirmed))
  return (Map.elems found)
  where
    (prefix, bits) = decodeTxKey i
    seventh h = BS.index (encode h) 6 .&. 0xf8 == bits

-- | Input that spends an output, in the pool or in a block.
getSpender :: DatabaseReader -> PoolReads -> OutPoint -> IO (Maybe Spender)
getSpender r pool p =
  pool.spenders [p] >>= \case
    [Just s] -> return (Just s)
    _ -> Q.getChainSpender r p

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | Balance of an address, with the pool applied.
getBalance :: DatabaseReader -> PoolReads -> Address -> IO (Maybe Balance)
getBalance r pool a = summaryBalance a <$> Q.getBalance r a <*> (only <$> pool.summaries [a])
  where
    only = \case
      [s] -> s
      _ -> Nothing

-- | Balances of addresses, in the same order, with the pool applied.
getBalances :: DatabaseReader -> PoolReads -> [Address] -> IO [Balance]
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
applySummary :: Balance -> MemSummary -> Balance
applySummary c s =
  Balance
    { address = c.address,
      confirmed = minus "confirmed" c.confirmed (minus "spent" s.spent s.both),
      unconfirmed = c.unconfirmed + minus "paid" s.paid s.both,
      utxo =
        minus "utxo" c.utxo (minus "spentCount" s.spentCount s.bothCount)
          + minus "paidCount" s.paidCount s.bothCount,
      txs = c.txs + s.txs,
      received = c.received + s.paid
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
summaryBalance :: Address -> Maybe Balance -> Maybe MemSummary -> Maybe Balance
summaryBalance _ chain Nothing = chain
summaryBalance a chain (Just s) = Just (applySummary (fromMaybe (zeroBalance a) chain) s)

-- | Unspent output, if it exists and neither a block nor the pool spends
-- it.
getUnspent :: DatabaseReader -> PoolReads -> OutPoint -> IO (Maybe Unspent)
getUnspent r pool p =
  pool.spenders [p] >>= \case
    [Just _] -> return Nothing
    _ ->
      Q.getUnspent r p >>= \case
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
              address = eitherToMaybe (scriptToAddressBS r.net o.script)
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

-- | A transaction in a list of those of some addresses, before the ids of
-- the page are read: one of the pool, with its id, or one of the chain by
-- its place alone, as the index of an address has it (under t'AddrTxKey').
data Row
  = Pooled !TxRef
  | Chained !BlockRef

-- | The order of rows, which is that of 'txRefKey': a place of the chain
-- names one transaction, so it needs no id to break a tie.
rowKey :: Row -> (BlockRef, Down (Maybe TxHash))
rowKey = \case
  Pooled t -> (t.block, Down (Just t.txid))
  Chained b -> (b, Down Nothing)

-- | The transactions of rows, with the ids of those of the chain read from
-- the rows of their blocks, all at once ('Q.getTxIdsAt').
rowTxs :: DatabaseReader -> [Row] -> IO [TxRef]
rowTxs r rows = do
  ids <- Q.getTxIdsAt r [b | Chained b <- rows]
  return (go rows ids)
  where
    go [] _ = []
    go (Pooled t : more) ids = t : go more ids
    go (Chained b : more) (h : ids) = TxRef {block = b, txid = h} : go more ids
    go (Chained b : _) [] = error ("No id read for " <> show b)

-- | Transactions of an address in the chain, newest first, from where a
-- page starts, streamed from the history of the address, each number
-- turned into its place ('Q.chainRefsC').
chainTxsC :: DatabaseReader -> Q.Places -> From -> Address -> Iterator -> ConduitT i Row IO ()
chainTxsC r places from a it = do
  start <- case from of
    InChain position -> liftIO (Q.startNumber r position)
    _ -> return Nothing
  Q.chainRefsC r places it a start .| mapC Chained

-- | Unspent outputs of an address in the chain, newest first, from where a
-- page starts, streamed from the index of the address. Those that the
-- pool spends are among them.
chainUnspentsC :: DatabaseReader -> From -> Address -> Iterator -> ConduitT i Unspent IO ()
chainUnspentsC r from a it = chain .| concatMapC output
  where
    chain = case from of
      InChain position -> Q.scanFrom it (AddrOutKeyA a) (AddrOutKeyB a position)
      _ -> Q.scan it (AddrOutKeyA a)
    output :: (AddrOutKey, OutVal) -> Maybe Unspent
    output = uncurry (toUnspent r.net)

-- | Where the page of a query starts, or 'Nothing' if it starts at a
-- transaction that neither the pool nor the chain has.
pageStart :: DatabaseReader -> PoolReads -> Maybe Start -> IO (Maybe From)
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
paged :: DatabaseReader -> PoolReads -> Limits -> (From -> IO [a]) -> IO [a]
paged r pool limits answer = pageStart r pool limits.start >>= maybe (return []) answer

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
poolTxsC :: PoolReads -> From -> Int -> Address -> Bool -> ConduitT i TxRef IO ()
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
touchedBy :: PoolReads -> From -> [Address] -> IO [Bool]
touchedBy pool from as = case (from, as) of
  (InChain _, _) -> return (map (const False) as)
  (_, [_]) -> return [True]
  _ -> map isJust <$> pool.summaries as

-- | Transactions of any of the addresses, newest first, each once.
getAddressesTxs :: DatabaseReader -> PoolReads -> [Address] -> Limits -> IO [TxRef]
getAddressesTxs _ _ [] _ = return []
getAddressesTxs r pool as limits = paged r pool limits $ \from -> do
  touched <- touchedBy pool from as
  rows <-
    Q.withPlaces r $ \places ->
      Q.withManyIters r (addrTxCF r.db) (map AddrTxKeyA as) $ \its ->
        Q.joinConduits rowKey (zipWith3 (stream places from) as touched its) limits
  rowTxs r rows
  where
    stream places from a t it =
      (poolTxsC pool from (firstPage limits) a t .| mapC Pooled) >> chainTxsC r places from a it

-- | The stream of unspent outputs of each address, from where a page
-- starts, given the iterators on the chain's index: the outputs that the
-- pool pays and does not spend, then those of the chain that the pool does
-- not spend ('unspentStream'). One read of the pool gives the summaries of
-- all the addresses, which say which of them have anything in the pool.
unspentStreams ::
  DatabaseReader ->
  PoolReads ->
  From ->
  Limits ->
  [Address] ->
  IO ([Iterator] -> [ConduitT () Unspent IO ()])
unspentStreams r pool from limits as = do
  sums <- pool.summaries as
  return $ \its -> zipWith3 stream as sums its
  where
    stream a summary it =
      unspentStream
        from
        limits
        (maybe False (\s -> s.paidCount > s.bothCount) summary)
        (pool.addressOuts a)
        (pool.spentOutputs a)
        (maybe 0 (\s -> less (spending a) s.spentCount s.bothCount) summary)
        (chainUnspentsC r from a it)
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
  (Maybe (UnixTime, OutPoint) -> Int -> IO [(Unspent, Bool)]) ->
  -- | whether the pool spends each of some outputs of the list
  ([OutPoint] -> IO [Bool]) ->
  -- | how many outputs of the chain in the list the pool spends
  Word64 ->
  -- | the list in the chain
  ConduitT () Unspent IO () ->
  ConduitT () Unspent IO ()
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
    hide :: Word64 -> Int -> ConduitT Unspent Unspent IO ()
    hide 0 _ = awaitForever yield
    hide n size = do
      batch <- gather size
      case batch of
        [] -> return ()
        _ -> do
          flags <- lift (spentBy (map (.outpoint) batch))
          yieldMany [u | (u, False) <- zip batch flags]
          hide (n - min n (fromIntegral (length (filter id flags)))) (min 256 (size * 4))
    gather :: Int -> ConduitT Unspent o IO [Unspent]
    gather 0 = return []
    gather k =
      await >>= \case
        Nothing -> return []
        Just u -> (u :) <$> gather (k - 1)

-- | Unspent outputs of any of the addresses, newest first.
getAddressesUnspents :: DatabaseReader -> PoolReads -> [Address] -> Limits -> IO [Unspent]
getAddressesUnspents _ _ [] _ = return []
getAddressesUnspents r pool as limits = paged r pool limits $ \from -> do
  streams <- unspentStreams r pool from limits as
  Q.withManyIters r (addrOutCF r.db) (map AddrOutKeyA as) $ \its ->
    Q.joinConduits unspentKey (streams its) limits

-- | Unspent outputs of an extended public key, newest first, given its
-- balances.
xPubUnspents :: DatabaseReader -> PoolReads -> [XPubBal] -> Limits -> IO [XPubUnspent]
xPubUnspents r pool xbals limits = paged r pool limits $ \from -> do
  let quota = case (deOffset limits).limit of
        0 -> Nothing
        l -> Just l
      tag b = mapC (\u -> XPubUnspent {path = b.path, unspent = u})
  streams <- unspentStreams r pool from limits (map (.balance.address) funded)
  Q.withManyIters r (addrOutCF r.db) (map (AddrOutKeyA . (.balance.address)) funded) $ \its ->
    runConduit $
      mergeDescGroups
        (.unspent.block)
        (unspentKey . (.unspent))
        quota
        (zipWith (\b s -> s .| tag b) funded (streams its))
        .| applyLimitsC limits
        .| sinkList
  where
    funded = filter ((> 0) . (.balance.utxo)) xbals

-- | What a page of an extended public key knows of the chain part of one of
-- its addresses without reading the index: its numbers of transactions and
-- unspent outputs in the chain, the places of its newest transactions in
-- the chain (its head: up to two, newest first, as many as it has
-- transactions), and what the pool does at it. They come from the chain
-- layer and the heads that the cache keeps for the key at the block of the
-- request, and from the pool of the request.
data Known = Known
  { -- | its transactions in the chain
    txs :: !Word64,
    -- | its unspent outputs in the chain
    utxo :: !Word64,
    -- | the places of its newest transactions in the chain, newest first
    places :: ![BlockRef],
    -- | what the pool does at it, if anything
    summary :: !(Maybe MemSummary)
  }

-- | Where the list of an address in the chain is bounded: the place of its
-- newest transaction, or where the page starts if that is lower. Nothing
-- of the address in the chain is above it. 'Nothing' if the address has no
-- transaction in the chain.
knownBound :: From -> Known -> Maybe BlockRef
knownBound from k = case (k.places, from) of
  (newest : _, InChain p) -> Just (min p newest)
  (newest : _, _) -> Just newest
  ([], _) -> Nothing

-- | Transactions of an address in the chain, newest first, from where a
-- page starts, given its head: the places of the head cost nothing, and the
-- rest are read from the index of the address, below the head, with an
-- iterator that is opened only when the consumer asks past the head. An
-- address with no more transactions than its head holds is never read.
headTxsC ::
  DatabaseReader -> Q.Places -> From -> (AddrTxKey -> IO Iterator) -> Address -> Known -> ConduitT i Row IO ()
headTxsC r places from open a k = do
  yieldMany [Chained b | b <- k.places, inPage b]
  case reverse k.places of
    oldest : _
      | k.txs > fromIntegral (length k.places) -> do
          it <- liftIO (open (AddrTxKeyA a))
          from' <- liftIO (Q.startNumber r (start oldest))
          Q.chainRefsC r places it a from' .| filterC (< oldest) .| mapC Chained
    [] | k.txs > 0 -> error ("No head for the transactions of " <> show a)
    _ -> return ()
  where
    inPage b = case from of
      InChain p -> b <= p
      _ -> True
    -- the index is read from the start of the page if that is below the
    -- head, and from the last place of the head otherwise, which is then
    -- skipped
    start oldest = case from of
      InChain p -> min p oldest
      _ -> oldest

-- | Transactions of an extended public key, newest first, given the
-- balance of each of its addresses with the pool applied, and, for the
-- addresses that the cache knows, what it knows of them (see t'Known').
--
-- The lists of the addresses are merged from the newest down
-- ('joinDescBounded'). An address that is known is bounded by its head, so
-- the merge takes it up only when the page has come down to its newest
-- transaction, and reads its index only for what is below its head
-- (@headTxsC@). The list of an address that the pool has transactions of
-- starts with those, which are above any in the chain, so it has no bound
-- unless the page starts in the chain. An address that is not known has no
-- bound and is read from the index at once, as it is without heads.
xPubKnownTxs :: DatabaseReader -> PoolReads -> [(XPubBal, Maybe Known)] -> Limits -> IO [TxRef]
xPubKnownTxs r pool parts limits = paged r pool limits $ \from -> do
  rows <-
    Q.withPlaces r $ \places ->
      Q.withLazyIters r (addrTxCF r.db) $ \open ->
        runConduit $
          joinDescBounded rowKey [stream places from open b k | (b, k) <- used]
            .| applyLimitsC limits
            .| sinkList
  rowTxs r rows
  where
    used = [(b, k) | (b, k) <- parts, not (nullBalance b.balance)]
    stream places from open b = \case
      Just k ->
        let pooled = isJust k.summary
         in ( case (from, pooled) of
                (InChain _, _) -> rowKey . Chained <$> knownBound from k
                (_, True) -> Nothing
                _ -> rowKey . Chained <$> knownBound from k,
              (poolTxsC pool from (firstPage limits) b.balance.address pooled .| mapC Pooled)
                >> headTxsC r places from open b.balance.address k
            )
      Nothing ->
        ( Nothing,
          (poolTxsC pool from (firstPage limits) b.balance.address True .| mapC Pooled)
            >> (liftIO (open (AddrTxKeyA b.balance.address)) >>= chainTxsC r places from b.balance.address)
        )

-- | Unspent outputs of an extended public key, newest first, given the
-- balance of each of its addresses with the pool applied, and, for the
-- addresses that the cache knows, what it knows of them (see t'Known').
--
-- The lists of the addresses are merged from the newest down, as
-- 'xPubKnownTxs' does, each address bounded by the place of its newest
-- transaction in the chain, which made its newest unspent output or a newer
-- output that is spent. An address that has no unspent output in the
-- chain has no index to open. As for transactions, an address of which
-- the pool makes outputs that belong in the page has no bound, and an
-- address that is not known is read at once.
xPubKnownUnspents :: DatabaseReader -> PoolReads -> [(XPubBal, Maybe Known)] -> Limits -> IO [XPubUnspent]
xPubKnownUnspents r pool parts limits = paged r pool limits $ \from -> do
  let quota = case (deOffset limits).limit of
        0 -> Nothing
        l -> Just l
      tag b = mapC (\u -> XPubUnspent {path = b.path, unspent = u})
      unknown = [b.balance.address | (b, Nothing) <- parts, b.balance.utxo > 0]
  sums <- if null unknown then return [] else pool.summaries unknown
  let others = HashMap.fromList (zip unknown sums)
      funded =
        [ (b, k, chain, summary)
        | (b, entry) <- parts,
          (k, chain, summary) <- case entry of
            Just k
              | makes k.summary || k.utxo > 0 -> [(Just k, k.utxo > 0, k.summary)]
            Just _ -> []
            Nothing
              | b.balance.utxo > 0 -> [(Nothing, True, HashMap.lookup b.balance.address others >>= id)]
            Nothing -> []
        ]
  Q.withLazyIters r (addrOutCF r.db) $ \open ->
    runConduit $
      mergeDescBounded
        (.unspent.block)
        (unspentKey . (.unspent))
        quota
        [ ( bound from k summary,
            unspentStream
              from
              limits
              (makes summary)
              (pool.addressOuts a)
              (pool.spentOutputs a)
              (maybe 0 (\s -> less (spending a) s.spentCount s.bothCount) summary)
              (when chain (liftIO (open (AddrOutKeyA a)) >>= chainUnspentsC r from a))
              .| tag b
          )
        | (b, k, chain, summary) <- funded,
          let a = b.balance.address
        ]
        .| applyLimitsC limits
        .| sinkList
  where
    makes = maybe False (\s -> s.paidCount > s.bothCount)
    spending a = "The outputs of " <> show a <> " that the pool spends"
    -- no bound where the pool makes outputs that belong in the page, or for
    -- an address that is not known
    bound from entry summary = case (from, entry) of
      (_, Nothing) -> Nothing
      (InChain _, Just cached) -> knownBound from cached
      (_, Just _) | makes summary -> Nothing
      (_, Just cached) -> knownBound from cached

-------------------------------------------------------------------------------
-- The join of a wallet
-------------------------------------------------------------------------------

-- | Where an address of a wallet comes from: a loose address of the
-- request, or an address of a key of the request, by the place of the key
-- among the keys of the request, its chain (0 external, 1 change) and its
-- index. The address book of a transaction shown.
data Origin
  = Loose
  | OfKey !Int !Word32 !Word32
  deriving (Eq, Ord, Show)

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
  | -- | nothing: the join reads the balance of each such member, all in one
    -- multi-get, and the history of one that has transactions, with one
    -- seek at its newest row (a loose address)
    NoHead
  deriving (Eq, Show)

-- | A member of a join: an address, where it comes from, what the pool
-- does at it, newest first, and its history in the chain. One address can
-- be two members, one for the pool and one for the chain, so long as each
-- transaction comes from one of them.
data Part = Part
  { address :: !Address,
    origin :: !Origin,
    posted :: ![Posted],
    history :: !History
  }
  deriving (Eq, Show)

-- | The members of a key that its pages left out: nothing of them is above
-- the bound, the newest number that the pages leave out. When the join
-- comes down to it, it asks for the next pages: the members that they
-- bring and what they leave out in turn.
data More = More {bound :: !Word64, next :: IO ([Part], Maybe More)}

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

-- | Where a transaction of a join is: in the pool, entered at a time, with
-- its id, or in the chain at a number, whose place and id are read only
-- for what is shown ('groupRefs').
data GroupAt = PoolAt !UnixTime !TxHash | ChainAt !Word64
  deriving (Eq, Show)

-- | A member that a transaction touches, with the amounts that it pays to
-- the address and spends from it.
data Touch = Touch {address :: !Address, origin :: !Origin, paid :: !Word64, spent :: !Word64}
  deriving (Eq, Show)

-- | One transaction of a join and the members that it touches.
data Group = Group {at :: !GroupAt, touches :: ![Touch]}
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
-- transaction; a member's postings in the pool are in memory. The members
-- of a key past its pages come when the merge reaches the bound of the
-- key. Nothing reads a body, nor turns a number into a place: an offset
-- passes over groups at the cost of the entries alone. When every member
-- is of one address and nothing is left out, each group is one entry, and
-- the offset passes over whole rows of its history by their counts
-- ('Haskoin.Store.Database.Query.historySkipC').
--
-- From a number, the head of a member counts only below it, and the
-- history is read from the row of its span; from a place in the pool, the
-- postings below it.
withJoin ::
  DatabaseReader -> JoinStart -> Int -> [Part] -> [More] -> (ConduitT () Group IO () -> IO a) -> IO a
withJoin r start skip parts mores action = do
  balances <- Q.getBalances r [p.address | p@Part {history = NoHead} <- parts]
  let counts = HashMap.fromList [(b.address, b.txs) | b <- balances]
  Q.withLazyIters r (addrTxCF r.db) $ \open ->
    action $ case (nub (map (.address) parts), mores) of
      ([_], []) | skip > 0 -> alone open counts .| grouped
      _ -> merged open counts parts mores .| grouped .| (dropC skip >> awaitForever yield)
  where
    merged open counts ps ms =
      mergeDescBounded
        fst
        (\(_, t) -> Down (t.origin, t.address))
        Nothing
        (concatMap (partStreams open counts) ps <> map (moreStream open counts) ms)
    -- one address: its postings in memory, then its history, each a group
    alone open counts = do
      let ps = sortOn (Down . fst) (concatMap postings parts)
      yieldMany (drop skip ps)
      let left = skip - min skip (length ps)
      sequence_ [s | p <- parts, (_, s) <- chainStream open counts left p]
    cap = case start of
      FromNumber s -> min s
      _ -> id
    moreStream open counts m =
      ( Just (Left (cap m.bound)),
        do
          (ps, m') <- liftIO m.next
          merged open counts ps (maybeToList m')
      )
    partStreams open counts p = poolStream p <> chainStream open counts 0 p
    postings p = [(Right (q.time, Down q.txid), touch p q.paid q.spent) | q <- p.posted, inStart q]
    poolStream p = case postings p of
      [] -> []
      ps -> [(Nothing, yieldMany ps)]
    inStart q = case start of
      FromTop -> True
      FromPool t h -> (q.time, Down q.txid) <= (t, Down h)
      FromNumber _ -> False
    touch p paid spent = Touch {address = p.address, origin = p.origin, paid, spent}
    entries p = mapC (\e -> (Left e.number, touch p e.paid e.spent))
    from = case start of
      FromNumber s -> Just s
      _ -> Nothing
    -- the history of a member in the chain, after so many entries
    chainStream open counts k p = case p.history of
      NoHead -> case HashMap.lookup p.address counts of
        Just n | n > 0 -> [(Nothing, history open p from k)]
        _ -> []
      Head n es -> case es of
        [] | n > 0 -> error ("No head for the transactions of " <> show p.address)
        [] -> []
        newest : _ ->
          let shown = [e | e <- es, maybe True (e.number <=) from]
           in [ ( Just (Left (cap newest.number)),
                  do
                    yieldMany (drop k shown) .| entries p
                    case reverse es of
                      oldest : _
                        | n > fromIntegral (length es) && oldest.number > 0 ->
                            history open p (Just (cap (oldest.number - 1))) (k - min k (length shown))
                      _ -> return ()
                )
              ]
    history open p at k = do
      it <- liftIO (open (AddrTxKeyA p.address))
      Q.historySkipC r it p.address at k .| entries p
    grouped = await >>= maybe (return ()) (uncurry gather . fmap pure)
    gather :: JoinKey -> [Touch] -> ConduitT (JoinKey, Touch) Group IO ()
    gather k ts =
      await >>= \case
        Just (k', t) | k' == k -> gather k (t : ts)
        other -> do
          yield Group {at = either ChainAt (\(t, Down h) -> PoolAt t h) k, touches = reverse ts}
          maybe (return ()) (\(k', t) -> gather k' [t]) other

-- | Where the page of a query of a join starts (@pageStart@): as a t'From'
-- for the join of unspent outputs, and as a t'JoinStart' for that of
-- entries, where a place in the chain is the number of the last
-- transaction at or before it ('Haskoin.Store.Database.Query.startNumber'), and a place above the
-- best block is above every number. 'Nothing' if it starts at a
-- transaction that neither the pool nor the chain has.
joinFrom :: DatabaseReader -> PoolReads -> Maybe Start -> IO (Maybe (From, JoinStart))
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
groupRefs :: DatabaseReader -> [Group] -> IO [TxRef]
groupRefs r gs = do
  rows <- Q.withPlaces r $ \places -> mapM (row places) gs
  rowTxs r rows
  where
    row places g = case g.at of
      PoolAt t h -> return (Pooled TxRef {block = MemRef t, txid = h})
      ChainAt n -> Chained <$> Q.placeOf places n

-- | A member of the join of unspent outputs: an address, where it comes
-- from, the outputs that the pool pays to it and does not spend, newest
-- first ('unspentKey'), the outputs of the chain at it that the pool
-- spends, and whether it has unspent outputs in the chain.
data CoinPart = CoinPart
  { address :: !Address,
    origin :: !Origin,
    made :: ![Unspent],
    spentByPool :: ![OutPoint],
    chain :: !Bool
  }
  deriving (Eq, Show)

-- | The unspent outputs of a set of members, newest first ('unspentKey'),
-- each with where its address comes from, from where a page starts, given
-- to an action. Every member with unspent outputs in the chain is opened,
-- as coins have no head; what the pool does comes with the members, so
-- nothing more is asked of it.
withCoinJoin :: DatabaseReader -> From -> [CoinPart] -> (ConduitT () (Origin, Unspent) IO () -> IO a) -> IO a
withCoinJoin r from parts action =
  Q.withLazyIters r (addrOutCF r.db) $ \open ->
    action (mergeDescGroups key key Nothing (map (stream open) parts))
  where
    key = unspentKey . snd
    stream open p = do
      yieldMany [(p.origin, u) | u <- p.made, fresh u]
      when p.chain $ do
        it <- liftIO (open (AddrOutKeyA p.address))
        let spent = HashSet.fromList p.spentByPool
        chainUnspentsC r from p.address it
          .| filterC (\u -> not (HashSet.member u.outpoint spent))
          .| mapC (p.origin,)
    fresh u = case from of
      Top -> True
      InMempool t h -> unspentKey u <= (MemRef t, Down (encode (OutPoint h 0)))
      InChain _ -> False

-------------------------------------------------------------------------------
-- Tokens
-------------------------------------------------------------------------------

-- | The token balances of an address, one per category, in the order of
-- the categories' bytes as the chain keeps them, with the pool applied:
-- the categories of the chain, and those that only the pool moves at the
-- address.
getAddressTokens :: DatabaseReader -> PoolReads -> Address -> IO [TokenBalance]
getAddressTokens r pool a = do
  chain <- Q.getAddressTokens r a
  pooled <- pool.addressTokens a
  return [tokenBalance a c v t | (c, v, t) <- overlay chain pooled]

-- | The holders of a category now, one token balance per address, in the
-- order of the addresses' bytes as the chain keeps them, with the pool
-- applied, a page at a time ('holdersPage'). 'Nothing' if the page needs
-- more than so many records of the chain.
getTokenHolders :: DatabaseReader -> PoolReads -> TxHash -> Word32 -> Limits -> IO (Maybe [TokenBalance])
getTokenHolders r pool c most limits = do
  pooled <- pool.categoryHolders c
  Q.withCategoryHolders r c $ \chain -> runConduit (chain .| holdersPage c most pooled limits)

-- | Where the walk of 'holdersPage' is in the records of the chain.
data ChainAt
  = -- | the next record is not read yet
    Unread
  | -- | there is no record left
    Ended
  | -- | the next record, read and not yet listed
    Next !(Address, TokBalVal)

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
  (Monad m) =>
  TxHash ->
  Word32 ->
  [(Address, PoolTokens)] ->
  Limits ->
  ConduitT (Address, TokBalVal) o m (Maybe [TokenBalance])
holdersPage c most pooled limits = walk Unread 0 (sortOn (encode . fst) pooled) limits.offset 0 []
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
          (Ended, (b, t) : rest) -> listed (b, def, Just t) Ended rest
          (Next (a, v), []) -> listed (a, v, Nothing) Unread []
          (Next (a, v), (b, t) : rest) -> case compare (encode a) (encode b) of
            LT -> listed (a, v, Nothing) Unread ps
            EQ -> listed (a, v, Just t) Unread rest
            GT -> listed (b, def, Just t) at rest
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
holdsTokens :: TokenBalance -> Bool
holdsTokens b = b.confirmedTokens > 0 || b.unconfirmedTokens > 0 || b.nfts > 0

-- | Token balances of the chain and what the pool does to tokens, by the
-- same key, a category or an address: one for each key that either has,
-- in the order of the keys' bytes, which is that of the chain's index.
overlay :: (Serialize k) => [(k, TokBalVal)] -> [(k, PoolTokens)] -> [(k, TokBalVal, Maybe PoolTokens)]
overlay chain pooled = Map.elems (Map.unionWith joined inChain inPool)
  where
    inChain = Map.fromList [(encode k, (k, v, Nothing)) | (k, v) <- chain]
    inPool = Map.fromList [(encode k, (k, def, Just t)) | (k, t) <- pooled]
    joined (k, v, _) (_, _, t) = (k, v, t)

-- | A token balance as the API answers it, from what the chain has, with
-- what the pool does applied, as 'applySummary' does for a balance.
-- The pool never uses up more tokens than the chain has at the address,
-- at one state: a difference below zero fails the request, naming the
-- address and the category (@less@). The amounts received of the chain
-- and of the pool are added with 'addReceived': at 2^64 - 1 the sum stops,
-- a lower bound of the true one, as the chain's own does.
tokenBalance :: Address -> TxHash -> TokBalVal -> Maybe PoolTokens -> TokenBalance
tokenBalance address category v = \case
  Nothing ->
    TokenBalance
      { address,
        category,
        confirmedTokens = v.amount,
        unconfirmedTokens = 0,
        nfts = v.nfts,
        tokenUtxo = v.outputs,
        tokenTxs = v.count,
        receivedTokens = v.received
      }
  Just p ->
    TokenBalance
      { address,
        category,
        confirmedTokens = minus "amount" v.amount p.spent,
        unconfirmedTokens = p.free,
        nfts = minus "nfts" v.nfts p.spentNfts + p.freeNfts,
        tokenUtxo = minus "outputs" v.outputs p.spentOutputs + p.freeOutputs,
        tokenTxs = v.count + p.txs,
        receivedTokens = addReceived v.received p.received
      }
  where
    minus field =
      less (unwords ["The tokens of category", show category, "at", show address, "with the pool:", field])

-- | Transactions that moved tokens of a category, newest first: those of
-- the pool, then those of the chain, paged as those of an address.
getTokenTxs :: DatabaseReader -> PoolReads -> TxHash -> Limits -> IO [TxRef]
getTokenTxs r pool c limits = paged r pool limits $ \from ->
  Q.withManyIters r (catTxCF r.db) [CatTxKeyC c] $ \its ->
    Q.joinConduits txRefKey [inPool from >> chainCatTxsC from c it | it <- its] limits
  where
    inPool from = case from of
      InChain _ -> return ()
      Top -> stream Nothing
      InMempool time h -> stream (Just (time, h))
    stream start =
      pages id (pool.categoryTxs c) (firstPage limits) start .| mapC (\(t, h) -> TxRef {block = MemRef t, txid = h})

-- | Transactions of a category in the chain, newest first, from where a
-- page starts.
chainCatTxsC :: From -> TxHash -> Iterator -> ConduitT i TxRef IO ()
chainCatTxsC from c it = chain .| concatMapC ref
  where
    chain = case from of
      InChain position -> Q.scanFrom it (CatTxKeyC c) (CatTxKeyB c position)
      _ -> Q.scan it (CatTxKeyC c)
    ref :: (CatTxKey, ()) -> Maybe TxRef
    ref (CatTxKey _ t, ()) = Just t
    ref _ = Nothing

-- | Unspent outputs that hold tokens of a category, newest first: those
-- that the pool makes and does not use up, then those of the chain that
-- the pool does not use up, as for an address ('unspentStream').
getTokenUnspents :: DatabaseReader -> PoolReads -> TxHash -> Limits -> IO [Unspent]
getTokenUnspents r pool c limits = paged r pool limits $ \from -> do
  summary <- pool.categorySummary c
  let stream it =
        unspentStream
          from
          limits
          (maybe False ((> 0) . (.free)) summary)
          (pool.categoryOuts c)
          (fmap (map isJust) . pool.spenders)
          (maybe 0 (.spent) summary)
          (chainCatUnspentsC r from c it)
  Q.withManyIters r (catOutCF r.db) [CatOutKeyC c] $ \its -> Q.joinConduits unspentKey (map stream its) limits

-- | Unspent outputs of a category in the chain, newest first, from where a
-- page starts. Those that the pool uses up are among them.
chainCatUnspentsC :: DatabaseReader -> From -> TxHash -> Iterator -> ConduitT i Unspent IO ()
chainCatUnspentsC r from c it = chain .| concatMapC output
  where
    chain = case from of
      InChain position -> Q.scanFrom it (CatOutKeyC c) (CatOutKeyB c position)
      _ -> Q.scan it (CatOutKeyC c)
    output :: (CatOutKey, OutVal) -> Maybe Unspent
    output (CatOutKey _ block outpoint, OutVal value script) =
      Just Unspent {block, outpoint, value, script, address = eitherToMaybe (scriptToAddressBS r.net script)}
    output _ = Nothing
