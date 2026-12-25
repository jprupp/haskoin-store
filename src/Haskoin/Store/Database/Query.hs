-- |
-- Module      : Haskoin.Store.Database.Query
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The queries of the store's folder, over a reader
-- ("Haskoin.Store.Database.Reader"): each is the read of
-- "Haskoin.Store.Database.Chain" of the same name, on the view of the
-- reader, or on the newest view of the folder for one call of a 'Haskoin.Store.Database.Reader.Live'
-- reader. Some need a reader of one view ('Haskoin.Store.Database.Reader.withFixed'), and refuse
-- a 'Haskoin.Store.Database.Reader.Live' one, which throws
-- t'Haskoin.Store.Database.Reader.LiveStream': the streams and the pages, which are read after the
-- call returns, and the queries that take or give tx numbers, which mean
-- nothing in another view.
module Haskoin.Store.Database.Query
  ( -- * Blocks
    getBestBlock,
    getBlocksAtHeight,
    getBlockTime,
    getBlockHeight,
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
    numbersTogether,
    chainRefsC,

    -- * Transactions
    getTxRef,
    getTxIdsNumbered,
    getTxIdsAt,
    getTxIdsIn,
    refPage,
    checkSlots,
    getChainSpender,
    outputPlaces,
    chainSpendersOf,

    -- * Addresses
    getBalance,
    getTokBal,
    addressTokensC,
    withCategoryHolders,
    getBalances,
    getUnspent,
    chainTxsC,
    chainUnspentsC,
    chainUnspentsPastC,
    unspentsPast,
    unspentPages,
    unspentsTogether,
    chainCatTxsC,
    chainCatUnspentsC,

    -- * Building blocks
    count,
    getTxHeads,
    getEntryHeads,
    getEntriesFrom,
    getSpanEntries,
    joinConduits,
    joinedC,
    usedAddresses,
  )
where

import Conduit (ConduitT, await, runConduit, sinkList, yield, (.|))
import Data.ByteString (ByteString)
import Data.IntMap.Strict qualified as IntMap
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin (Address, BlockHash, BlockHeight, KnownNetwork, OutPoint, Tx, TxHash)
import Haskoin.Store.BlockHead (BlockHead)
import Haskoin.Store.Common (Limits, Pages, PagesOf, applyLimitsC, mergeDescGroups)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData,
    BlockRef,
    Spender,
    TxData,
    TxRef,
    Unspent,
    XPubBal (..),
    nullBalance,
  )
import Haskoin.Store.Database.Chain (Places, placeAt, placeOf)
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Metrics (DataMetrics)
import Haskoin.Store.Database.Reader (DatabaseReader (..), fixedChain, withChain)
import Haskoin.Store.Database.Records (Entry, TokBalVal)
import Haskoin.Store.Database.RefPage (RefPage)

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | The best block, 'Nothing' for an empty folder.
getBestBlock :: DatabaseReader n -> IO (Maybe BlockHash)
getBestBlock r = withChain r C.getBestBlock

-- | The blocks at a height: that of the main chain, and those that this
-- process took back.
getBlocksAtHeight :: DatabaseReader n -> BlockHeight -> IO [BlockHash]
getBlocksAtHeight r h = withChain r (`C.getBlocksAtHeight` h)

-- | The time in the header of the block of the main chain at a height. A
-- height above the best block is an error.
getBlockTime :: DatabaseReader n -> BlockHeight -> IO Word32
getBlockTime r h = withChain r (`C.getBlockTime` h)

-- | The height of a block, of the main chain or taken back.
getBlockHeight :: DatabaseReader n -> BlockHash -> IO (Maybe BlockHeight)
getBlockHeight r h = withChain r (`C.getBlockHeight` h)

-- | The head of a block, of the main chain or taken back.
getBlockHead :: DatabaseReader n -> BlockHash -> IO (Maybe BlockHead)
getBlockHead r h = withChain r (`C.getBlockHead` h)

-- | The data of a block, with the ids of its transactions.
getBlock :: DatabaseReader n -> BlockHash -> IO (Maybe (BlockData n))
getBlock r h = withChain r (`C.getBlock` h)

-- | The ids of the transactions of a block, in order.
blockTxIds :: DatabaseReader n -> BlockHead -> IO [TxHash]
blockTxIds r b = withChain r (`C.blockTxIds` b)

-- | The ids of the transactions of a block in pages of a size, each read
-- when it is run, of the view of a reader of one.
txIdPages :: DatabaseReader n -> BlockHead -> Int -> [IO [TxHash]]
txIdPages r = C.txIdPages (fixedChain "txIdPages" r)

-- | At most so many ids of the transactions of a block, from a position.
txIdsFrom :: DatabaseReader n -> BlockHead -> Int -> Int -> IO [TxHash]
txIdsFrom r b start n = withChain r (\c -> C.txIdsFrom c b start n)

-------------------------------------------------------------------------------
-- Histories of addresses
-------------------------------------------------------------------------------

-- | The entries of a row of the history of an address.
getHistoryRow :: (KnownNetwork n) => DatabaseReader n -> Address n -> Word32 -> IO [Entry]
getHistoryRow r a sp = withChain r (\c -> C.getHistoryRow c a sp)

-- | The entries of the bytes of a row of the history of an address.
rowEntries :: DatabaseReader n -> Address n -> Word32 -> ByteString -> IO [Entry]
rowEntries r a sp bytes = withChain r (\c -> C.rowEntries c a sp bytes)

-- | Run an action with the finder of the blocks of numbers, of the view of
-- the reader.
withPlaces :: DatabaseReader n -> (Places -> IO a) -> IO a
withPlaces r = C.withPlaces (fixedChain "withPlaces" r)

-- | The places of the history of an address, newest first, with their
-- numbers.
chainPlacesC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Places ->
  Address n ->
  Maybe Word64 ->
  ConduitT i (BlockRef, Word64) IO ()
chainPlacesC r = C.chainPlacesC (fixedChain "chainPlacesC" r)

-- | The first number of a place in the chain.
startNumber :: DatabaseReader n -> BlockRef -> IO (Maybe Word64)
startNumber r = C.startNumber (fixedChain "startNumber" r)

-- | The history of an address, newest first, from a number down.
historyC :: (KnownNetwork n) => DatabaseReader n -> Address n -> Maybe Word64 -> ConduitT i Entry IO ()
historyC r = C.historyC (fixedChain "historyC" r)

-- | 'historyC' past so many entries.
historySkipC :: (KnownNetwork n) => DatabaseReader n -> Address n -> Maybe Word64 -> Int -> ConduitT i Entry IO ()
historySkipC r = C.historySkipC (fixedChain "historySkipC" r)

-- | The history of an address in pages.
historyPages ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Address n ->
  Maybe Word64 ->
  Int ->
  Int ->
  Int ->
  (VU.Vector Word64 -> IO p) ->
  IO (PagesOf p)
historyPages r = C.historyPages (fixedChain "historyPages" r)

-- | The numbers of the transactions of several addresses, newest first and
-- each once.
numbersTogether ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  [VU.Vector Word64] ->
  [(Address n, Maybe Word64, Int)] ->
  IO (VU.Vector Word64)
numbersTogether r = C.numbersTogether r.fan (fixedChain "numbersTogether" r)

-- | The places of the history of an address, newest first.
chainRefsC :: (KnownNetwork n) => DatabaseReader n -> Places -> Address n -> Maybe Word64 -> ConduitT i BlockRef IO ()
chainRefsC r = C.chainRefsC (fixedChain "chainRefsC" r)

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | Where a confirmed transaction is in the chain.
getTxRef :: DatabaseReader n -> TxHash -> IO (Maybe BlockRef)
getTxRef r h = withChain r (`C.getTxRef` h)

-- | The ids of the main chain with a numeric identifier of the
-- Blockchain.info API.
getTxIdsNumbered :: DatabaseReader n -> Word64 -> IO [TxHash]
getTxIdsNumbered r i = withChain r (`C.getTxIdsNumbered` i)

-- | The ids of the transactions at places of the chain.
getTxIdsAt :: DatabaseReader n -> [BlockRef] -> IO [TxHash]
getTxIdsAt r refs = withChain r (`C.getTxIdsAt` refs)

-- | The ids of the transactions of numbers.
getTxIdsIn :: DatabaseReader n -> [(Word64, BlockRef)] -> IO [TxHash]
getTxIdsIn r = C.getTxIdsIn (fixedChain "getTxIdsIn" r)

-- | The transactions of numbers, newest first, in arrays.
refPage :: DatabaseReader n -> VU.Vector Word64 -> IO RefPage
refPage r = C.refPage (fixedChain "refPage" r)

-- | Whether the records of the transactions are those of the blocks.
checkSlots :: DatabaseReader n -> IO (Either String ())
checkSlots r = withChain r C.checkSlots

-- | The input of a block that spends an output, if one does.
getChainSpender :: DatabaseReader n -> OutPoint -> IO (Maybe Spender)
getChainSpender r p = withChain r (`C.getChainSpender` p)

-- | The inputs of blocks that spend the outputs of transactions.
chainSpendersOf :: DatabaseReader n -> [TxData n] -> IO [IntMap.IntMap Spender]
chainSpendersOf r tds = withChain r $ \c -> C.chainSpendersOf c tds

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | The balance of an address, 'Nothing' for one never used.
getBalance :: (KnownNetwork n) => DatabaseReader n -> Address n -> IO (Maybe (Balance n))
getBalance r a = withChain r (`C.getBalance` a)

-- | The balances of addresses, in their order, zero for unused ones.
getBalances :: (KnownNetwork n) => DatabaseReader n -> [Address n] -> IO [Balance n]
getBalances r as = withChain r $ \c -> C.getBalances r.fan c as

-- | An unspent output, its transaction read by a function.
getUnspent ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  (TxHash -> BlockRef -> IO (Tx n)) ->
  OutPoint ->
  IO (Maybe (Unspent n))
getUnspent r body p = withChain r (\c -> C.getUnspent c body p)

-- | The confirmed transactions of an address, newest first.
chainTxsC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Places ->
  Maybe BlockRef ->
  Address n ->
  ConduitT i (BlockRef, Word64) IO ()
chainTxsC r = C.chainTxsC (fixedChain "chainTxsC" r)

-- | The confirmed unspent outputs of an address, newest first.
chainUnspentsC :: (KnownNetwork n) => DatabaseReader n -> Maybe BlockRef -> Address n -> ConduitT i (Unspent n) IO ()
chainUnspentsC r = C.chainUnspentsC (fixedChain "chainUnspentsC" r)

-- | 'chainUnspentsC' past so many.
chainUnspentsPastC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Maybe BlockRef ->
  Address n ->
  Int ->
  ConduitT i (Unspent n) IO ()
chainUnspentsPastC r = C.chainUnspentsPastC (fixedChain "chainUnspentsPastC" r)

-- | At most so many confirmed unspent outputs of an address, past so many.
unspentsPast :: (KnownNetwork n) => DatabaseReader n -> Maybe BlockRef -> Address n -> Int -> Int -> IO [Unspent n]
unspentsPast r from a skip most = withChain r (\c -> C.unspentsPast c from a skip most)

-- | The confirmed unspent outputs of an address in pages.
unspentPages ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Maybe BlockRef ->
  Address n ->
  Int ->
  Int ->
  Int ->
  (Unspent n -> a) ->
  IO (Pages a)
unspentPages r = C.unspentPages (fixedChain "unspentPages" r)

-- | Confirmed unspent outputs of several addresses, newest first: so many
-- of each at most, and of those the ones that a function keeps.
unspentsTogether ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Maybe BlockRef ->
  [(Address n, Int, Unspent n -> Maybe a)] ->
  IO [a]
unspentsTogether r from asked = withChain r (\c -> C.unspentsTogether r.fan c from asked)

-- | The balance of an address in tokens of a category.
getTokBal :: (KnownNetwork n) => DatabaseReader n -> Address n -> TxHash -> IO (Maybe TokBalVal)
getTokBal r a cat = withChain r (\c -> C.getTokBal c a cat)

-- | The categories of tokens that an address holds, with its balances.
addressTokensC ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Address n ->
  ConduitT i (TxHash, TokBalVal) IO ()
addressTokensC r = C.addressTokensC (fixedChain "addressTokensC" r)

-- | Run an action with the stream of the holders of a category, on one
-- view for as long as the action runs.
withCategoryHolders ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  TxHash ->
  (ConduitT () (Address n, TokBalVal) IO () -> IO a) ->
  IO a
withCategoryHolders r cat f = withChain r (\c -> C.withCategoryHolders c cat f)

-- | The confirmed transactions of a category, newest first.
chainCatTxsC :: DatabaseReader n -> Maybe BlockRef -> TxHash -> ConduitT i TxRef IO ()
chainCatTxsC r = C.chainCatTxsC (fixedChain "chainCatTxsC" r)

-- | The confirmed unspent outputs of a category, newest first.
chainCatUnspentsC :: (KnownNetwork n) => DatabaseReader n -> Maybe BlockRef -> TxHash -> ConduitT i (Unspent n) IO ()
chainCatUnspentsC r = C.chainCatUnspentsC (fixedChain "chainCatUnspentsC" r)

-------------------------------------------------------------------------------
-- Building blocks
-------------------------------------------------------------------------------

-- | Count in the metrics of the reader, if it has them.
count :: DatabaseReader n -> (DataMetrics -> IO ()) -> IO ()
count r f = mapM_ f r.metrics

-- | The places of the newest so many entries of the histories of addresses.
getTxHeads :: (KnownNetwork n) => DatabaseReader n -> Int -> [Address n] -> IO [[BlockRef]]
getTxHeads r n as = withChain r (\c -> C.getTxHeads c n as)

-- | The newest so many entries of the histories of addresses.
getEntryHeads :: (KnownNetwork n) => DatabaseReader n -> Int -> [Address n] -> IO [[Entry]]
getEntryHeads r n as = withChain r (\c -> C.getEntryHeads c n as)

-- | The entries of the histories of addresses from a number up.
getEntriesFrom :: (KnownNetwork n) => DatabaseReader n -> Word64 -> [Address n] -> IO [[Entry]]
getEntriesFrom r = C.getEntriesFrom (fixedChain "getEntriesFrom" r)

-- | The entries of a span of the histories of address keys.
getSpanEntries :: (KnownNetwork n) => DatabaseReader n -> Word32 -> [ByteString] -> IO [[Entry]]
getSpanEntries r sp ks = withChain r (\c -> C.getSpanEntries c sp ks)

-- | Where an output of the main chain was made, and where it is spent
-- ('Haskoin.Store.Database.Chain.outputPlaces').
outputPlaces :: DatabaseReader n -> OutPoint -> IO (Maybe (BlockRef, Maybe BlockRef))
outputPlaces r p = withChain r (\c -> C.outputPlaces c p)

-- | Merge streams sorted newest first, drop duplicates, and apply the offset
-- and limit.
joinConduits :: (Ord k) => (o -> k) -> [ConduitT () o IO ()] -> Limits -> IO [o]
joinConduits key cs l = runConduit $ joinedC key cs l .| sinkList

-- | The stream of 'joinConduits'.
joinedC :: (Ord k) => (o -> k) -> [ConduitT () o IO ()] -> Limits -> ConduitT () o IO ()
joinedC key cs l =
  mergeDescGroups key key Nothing cs .| distinct Nothing .| applyLimitsC l
  where
    distinct seen =
      await >>= \case
        Nothing -> return ()
        Just x
          | seen == Just (key x) -> distinct seen
          | otherwise -> yield x >> distinct (Just (key x))

-- | Addresses of the balances that were ever used.
usedAddresses :: [XPubBal n] -> [Address n]
usedAddresses = map (.address) . filter (not . nullBalance) . map (.balance)
