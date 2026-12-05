-- |
-- Module      : Haskoin.Store.Database.Query.Settled
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The queries of a store whose history is in settled files: the settled
-- files up to the fold height, the tip layer of the database above it,
-- and the pool over both, behind the same t'StoreRead' as the queries of
-- "Haskoin.Store.Database.Query.Pooled" (@docs\/settled-api.md@).
--
-- == The problem
--
-- After a bootstrap the database holds the blocks above the fold height
-- only, the tip layer (@docs\/tip-layer.md@). The queries of
-- "Haskoin.Store.Database.Query.Pooled" read the database and the pool:
-- below the fold height they find nothing. The web server is not to know
-- where an answer comes from, and the JSON of the API does not change.
--
-- == The design
--
-- 'layeredRead' reads, from the view of the request, which generation of
-- the settled files goes with it ('Haskoin.Store.Database.Types.SettledKey',
-- rule 1 of @docs\/tip-layer.md@). Without one, the database holds the
-- whole chain, and the queries are those of 'pooledRead'. With one,
-- 'settledRead' takes each query of 'pooledRead', which answers for the
-- pool and the tip layer, and adds what the settled files say, by the
-- rules of "Haskoin.Store.TipLayer.Rules":
--
-- * a block, a transaction, a raw transaction, a spender: from the pool
--   and the tip layer first, then from the settled files; the spenders of
--   a settled transaction are those of the tip layer, then those of
--   @spenders.dat@, then those of the pool ('mergedSpender', rule 2);
-- * a balance: the settled balance plus the delta of the tip layer
--   ('mergedBalance', rule 3), then the pool;
-- * a list of an address: the pool and the tip layer first, then the
--   settled files, without the settled outputs that the tip layer or the
--   pool spends ('mergedUnspent', 'mergedHistory', rules 4 and 5).
--
-- A page of unspent outputs is cut once, after the join: the pool and
-- the tip layer are asked for as many entries as the offset and the limit
-- together, the settled files as many again, and the offset and the
-- limit are applied to the joined list. Every entry of the tip layer is
-- above every settled one, so the joined list is in the order of the
-- store, and a page that starts in the tip layer and ends in the settled
-- files is exact.
--
-- A page of a history is cut the same way in the pool and the tip layer,
-- and the settled files are asked only for the rest of it: they skip
-- what of the offset the newer layers did not hold, and give what of the
-- limit they did not fill. They skip it by rank, without reading the
-- transactions that they skip ("Haskoin.Store.Settled.Read.History").
--
-- == What it does not answer from the settled files
--
-- The tokens of Bitcoin Cash and the blocks of other branches below the
-- fold height: see
-- @docs\/settled-api.md@, "What the settled files cannot answer".
module Haskoin.Store.Database.Query.Settled
  ( layeredRead,
    layeredHeader,
    settledRead,
    SettledRest (..),
    settledRest,
    SettledFailure (..),
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (forM, join)
import Data.Containers.ListUtils (nubOrd)
import Data.HashMap.Strict qualified as HashMap
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortBy, zipWith4)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing, listToMaybe)
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin (Address, BlockHeight, headerHash, txHash)
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Common
  ( Limits (..),
    Start (..),
    StoreRead (..),
    applyLimits,
    blockTxPieces,
    sharesCoinbaseId,
    deOffset,
    scanXPubBals,
  )
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    Spender,
    TxData (..),
    Unspent (..),
    XPubBal (..),
    XPubUnspent (..),
    toTransactionWithId,
    zeroBalance,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    applySummary,
    chunksOf,
    emptyPool,
    knownAndSpent,
    poolSpenders,
    pooledRead,
    tipBlockTransactions,
    tipBlockTxBytes,
    withSpenders,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs)
import Haskoin.Store.Database.Types (BalVal (..), SettledVal (..), decodeTxKey)
import Haskoin.Store.Settled.Generations (generationAt)
import Haskoin.Store.Settled.Read
  ( Failure,
    Generation,
    TxList (..),
    TxPage (..),
    Want (..),
    describeFailure,
    unspentOrder,
  )
import Haskoin.Store.Settled.Read qualified as S
import Haskoin.Store.TipLayer.Rules (mergedBalance, mergedHistory, mergedSpender, mergedUnspent)

-- | Why a query of the settled files gives no answer: a file holds what
-- cannot be right, or the database names settled files that the store
-- does not have. The request fails; it does not answer from part of the
-- chain.
data SettledFailure
  = -- | a lookup in the settled files failed, with its reason
    SettledDefect !String
  | -- | the database names settled files, and the store opened none
    NoSettledFiles
  deriving (Eq, Show)

instance Exception SettledFailure

-- | The answer of a lookup in the settled files, or its failure thrown.
settled :: IO (Either Failure a) -> IO a
settled lookup' = lookup' >>= either (throwIO . SettledDefect . describeFailure) pure

-- | The queries of a request, from its view of the database and the pool:
-- see the head of the module. The view names the generation of the
-- settled files that it goes with, if any.
layeredRead :: DatabaseReader -> PoolReads -> IO StoreRead
layeredRead r pool =
  Q.getSettled r >>= \case
    Nothing -> pure (pooledRead r pool)
    Just named -> case r.settled of
      Nothing -> throwIO NoSettledFiles
      Just gens -> do
        generation <- generationAt gens named.generation
        pure (settledRead generation named.height r pool)

-- | The header of the main chain at a height, with its height, as a view
-- of the database has it: from the table of blocks of its generation of
-- settled files below its fold height, which is in memory, and from the
-- database from the fold height up, as 'layeredRead' reads a block there.
-- 'Nothing' above the best block.
--
-- This is what the searches of a block by time halve on
-- ('Haskoin.Store.Follower.storeChainView'). A block read whole below the
-- fold height ('getBlock') is a read of the node's block files and a
-- check of its merkle root, for its ids: a search by median time past
-- read some 660 blocks so for the eleven times of each of its tests,
-- where the headers were in memory all along.
layeredHeader :: DatabaseReader -> BlockHeight -> IO (Maybe ChainHeader)
layeredHeader r height =
  Q.getSettled r >>= \case
    Just named | height < named.height -> case r.settled of
      Nothing -> throwIO NoSettledFiles
      Just gens -> do
        generation <- generationAt gens named.generation
        pure ((\header -> ChainHeader {header, height}) <$> S.settledHeader generation height)
    -- the tip layer, as 'settledRead' reads a block there
    _ -> do
      q <- layeredRead r emptyPool
      hs <- q.getBlocksAtHeight height
      bds <- mapM q.getBlock hs
      pure (listToMaybe [ChainHeader {header = bd.header, height = bd.height} | Just bd <- bds, bd.main])

-- | The queries of a view whose history up to a fold height is in a
-- generation of settled files, with a pool on top.
settledRead :: Generation -> BlockHeight -> DatabaseReader -> PoolReads -> StoreRead
settledRead g fold r pool =
  base
    { getBlocksAtHeight = blocksAtHeight,
      getBlock = block,
      getTxData = \h -> only <$> manyTxData [h],
      getManyTxData = manyTxData,
      getManyTxBytes = manyTxBytes,
      getBlockBytes = \h -> base.getBlockBytes h >>= maybe (settled (S.rawBlock g h)) (pure . Just),
      getBlockTransactions = blockTransactions,
      getBlockTxBytes = blockTxBytes,
      getSpender = spender,
      getNumTxData = numTxData,
      getBalance = balance,
      getBalances = balances,
      getAddressesTxs = addressesTxs,
      getAddressesUnspents = addressesUnspents,
      getAddressTxs = \a -> addressesTxs [a],
      getAddressUnspents = \a -> addressesUnspents [a],
      xPubBals = \xpub -> do
        Derived ext chg <- derivedAddrs r xpub
        scanXPubBals balances r.initGap r.maxGap ext chg,
      xPubUnspents = \_ -> xPubUnspents,
      xPubTxs = \_ xbals -> addressesTxs (Q.usedAddresses xbals),
      xPubTxCount = \_ xbals -> addressesTxCount (Q.usedAddresses xbals),
      getAddressesTxCount = addressesTxCount
    }
  where
    base = pooledRead r pool
    -- these queries, for those of a block that read by key through them
    self = settledRead g fold r pool
    only = \case
      [found] -> found
      _ -> Nothing

    -- Blocks: the tip layer has the blocks from the fold height up, and the
    -- settled files those up to it, of the main chain only
    blocksAtHeight height
      | height < fold = pure (maybe [] pure (S.settledHash g height))
      | otherwise = base.getBlocksAtHeight height
    block hash =
      base.getBlock hash >>= \case
        Just found -> pure (Just found)
        Nothing -> settled (S.blockByHash g EveryTx hash)

    -- Transactions: the pool and the tip layer first, then the settled
    -- files, with the spenders of the tip layer first (rule 2), then those
    -- of the settled files, then those of the pool
    --
    -- One question to the pool for all of them, whose answer has the
    -- spenders in the pool of those that it does not have, and one
    -- multi-get of the spenders of the tip layer for all those that the
    -- settled files have ('Q.chainSpendersOf'). Each settled transaction
    -- was a question to the pool and a scan of the database of its own.
    manyTxData [] = pure []
    manyTxData hs = do
      (found, spent) <- knownAndSpent r pool hs
      let missing = nubOrd [h | h <- hs, Map.notMember h found]
      fromFiles <- case missing of
        [] -> pure Map.empty
        _ -> do
          datas <- settled (S.txDataMany g missing)
          Map.fromList <$> overlaidAll spent [(h, td) | (h, Just td) <- zip missing datas]
      pure [maybe (Map.lookup h fromFiles) Just (Map.lookup h found) | h <- hs]
    -- settled transactions with the spenders of the tip layer laid over
    -- theirs, read for all of them at once, then those of the pool, from
    -- what the pool said of each
    overlaidAll spent txs = do
      atTip <- Q.chainSpendersOf r [(h, td.tx) | (h, td) <- txs]
      pure
        [ (h, overlay tip (maybe [] pure (HashMap.lookup h spent)) h td)
        | ((h, td), tip) <- zip txs atTip
        ]
    -- a settled transaction with the spenders of the tip layer first (rule
    -- 2), then those of the settled files, then those of the pool
    overlay atTip pooled h td =
      let fromPool = HashMap.fromList [(h, s) | s <- pooled, not (IntMap.null s)]
       in withSpenders fromPool h (withChainSpenders td (mergeSpenders atTip td.spenders))
    mergeSpenders atTip inFiles =
      IntMap.fromList
        [ (i, s)
        | i <- IntMap.keys (IntMap.union atTip inFiles),
          Just s <- [mergedSpender (IntMap.lookup i atTip) (IntMap.lookup i inFiles)]
        ]

    -- The transactions of a block: of a settled block, from one read of
    -- the whole block, with the spenders of the tip layer and of the pool
    -- read for all of them at once, and laid over them as 'manyTxData'
    -- lays them, which a test holds to it (@BlockReadSpec@); of any other,
    -- as the tip layer reads one ('tipBlockTransactions')
    blockTransactions size b =
      settledTxs b >>= \case
        Nothing -> tipBlockTransactions r pool self size b
        Just txs -> do
          atTip <- Q.chainSpendersOf r [(h, td.tx) | (h, td) <- txs]
          -- a body in the pool: never, as the pool holds unconfirmed
          -- transactions; what 'manyTxData' gives, which takes it first
          poolSpenders pool (map fst txs) >>= \case
            Nothing -> pure (blockTxPieces self size b)
            Just pooled ->
              pure
                [ (length part, pure part)
                | part <-
                    chunksOf size $
                      zipWith3
                        (\(h, td) tip inPool -> toTransactionWithId r.net h (overlay tip [inPool] h td))
                        txs
                        atTip
                        pooled
                ]
    settledTxs b
      | sharesCoinbaseId r.net b.height = pure Nothing
      | otherwise = settled (S.blockTransactions g (headerHash b.header))
    -- The transactions of a block as stored: of a settled block, cut out
    -- of one read of it; of any other, as the tip layer reads one. A pool
    -- holds no settled transaction, and the tip layer none either (a
    -- transaction is in the layer of its block, @docs\/tip-layer.md@), so
    -- 'manyTxBytes' would take each from the settled files too
    blockTxBytes size b =
      settled (S.blockTxBytes g (headerHash b.header)) >>= \case
        Nothing -> tipBlockTxBytes r self size b
        Just txs -> pure [(length part, pure part) | part <- chunksOf size txs]
    -- the settled ones looked up several at once ('S.rawTxs')
    manyTxBytes hs = do
      found <- base.getManyTxBytes hs
      let missing = nubOrd [h | (h, Nothing) <- zip hs found]
      fromFiles <- Map.fromList . zip missing <$> settled (S.rawTxs g missing)
      pure (zipWith (\h f -> maybe (join (Map.lookup h fromFiles)) Just f) hs found)
    -- The short ids of Blockchain.info: those of the pool and of the tip
    -- layer, then the settled transactions of the short id that neither
    -- has, with the spenders of the tip layer and of the pool laid over
    -- them as 'manyTxData' lays them; in the order of their ids, as the
    -- pool and the tip layer give them
    numTxData i = do
      upper <- base.getNumTxData i
      let (start, seventh) = decodeTxKey i
          above = Set.fromList (map (\td -> txHash td.tx) upper)
      lower <- filter ((`Set.notMember` above) . fst) <$> settled (S.shortIdTxs g start seventh)
      spent <- case lower of
        [] -> pure HashMap.empty
        _ -> do
          answers <- pool.bodies (map fst lower)
          pure (HashMap.fromList [(h, s) | (h, (_, s)) <- zip (map fst lower) answers, not (IntMap.null s)])
      fromFiles <- overlaidAll spent lower
      pure (Map.elems (Map.fromList ([(txHash td.tx, td) | td <- upper] <> fromFiles)))
    spender p =
      base.getSpender p >>= \case
        Just s -> pure (Just s)
        Nothing -> settled (S.spenderOf g p)

    -- Balances: the settled balance plus the delta of the tip layer (rule
    -- 3), then the pool
    chainBalance a = do
      inFiles <- settled (S.balance g a)
      delta <- Q.getBalance r a
      pure $ case (inFiles, delta) of
        (Nothing, Nothing) -> Nothing
        _ -> Just (joined a (fromMaybe (zeroBalance a) inFiles) (fromMaybe (zeroBalance a) delta))
    balance a = do
      chain <- chainBalance a
      summary <- only' <$> pool.summaries [a]
      pure $ case (chain, summary) of
        (_, Nothing) -> chain
        (_, Just s) -> Just (applySummary (fromMaybe (zeroBalance a) chain) s)
    -- the settled balances looked up several at once, the deltas of the
    -- tip layer in one multi-get, and the pool in one question: each
    -- address was a lookup and a read of the database in turn
    balances [] = pure []
    balances as = do
      inFiles <- settled (S.balances g as)
      deltas <- Q.getBalances r as
      summaries <- pool.summaries as
      let chain a f d = joined a (fromMaybe (zeroBalance a) f) d
      pure (zipWith4 (\a f d s -> maybe id (flip applySummary) s (chain a f d)) as inFiles deltas summaries)
    only' = \case
      [s] -> s
      _ -> Nothing

    -- Where a page starts in the settled files, or 'Nothing' for a page
    -- that starts at a transaction that no layer has
    settledStart :: Maybe Start -> IO (Maybe (Maybe BlockRef, Bool))
    settledStart = \case
      Nothing -> pure (Just (Nothing, True))
      Just (AtBlock height) -> pure (Just (Just (BlockRef height maxBound), True))
      Just (AtTx h) ->
        base.getTxData h >>= \case
          Just td -> pure (Just (chainRef td.block, True))
          Nothing -> fmap (\ref -> (Just ref, False)) <$> settled (S.txRef g h)
    chainRef = \case
      ref@BlockRef {} -> Just ref
      _ -> Nothing
    wanted limits = case limits.limit of
      0 -> maxBound
      n -> fromIntegral (n + limits.offset)

    -- History (rule 5): the pool and the tip layer, then the settled files
    addressesTxs [] _ = pure []
    addressesTxs as limits =
      settledStart limits.start >>= \case
        Nothing -> pure []
        Just (from, upper) -> do
          -- a page that starts at a settled transaction has nothing of the
          -- pool or of the tip layer
          upperPart <- if upper then base.getAddressesTxs as (deOffset limits) else pure []
          -- what of the page the newer layers fill, and what is left of
          -- its offset and of its limit for the settled files, whose
          -- entries are all older
          let rest = settledRest limits upperPart
          lower <-
            if rest.left <= 0
              then pure []
              else settled (S.addressTxs g as TxPage {from, skip = rest.skip, limit = rest.left})
          pure (mergedHistory rest.kept lower)

    -- Unspent outputs (rule 4): the pool and the tip layer, then the
    -- settled outputs that the tip layer and the pool do not spend
    addressesUnspents [] _ = pure []
    addressesUnspents as limits =
      settledStart limits.start >>= \case
        Nothing -> pure []
        Just (from, upper) -> do
          upperPart <- if upper then base.getAddressesUnspents as (deOffset limits) else pure []
          lower <- settledUnspents as from (wanted limits)
          pure (applyLimits limits (upperPart <> lower))
    -- so many settled outputs at least that neither the tip layer nor the
    -- pool spends, asking for twice as many each time that too few are left
    settledUnspents as from want = go want
      where
        go count = do
          outputs <- settled (S.addressUnspents g as Want {from, count})
          kept <- unspentStill outputs
          if length kept >= want || length outputs < count || count == maxBound
            then pure (sortBy unspentOrder kept)
            else go (if count > maxBound `div` 2 then maxBound else 2 * count)
    unspentStill outputs = do
      -- spent at the tip: no longer under UnspentKey, which holds every
      -- unspent output of the chain; one multi-get for all of them
      atTip <- map isNothing <$> Q.getUnspents r (map (.outpoint) outputs)
      let left = [u | (u, False) <- zip outputs atTip]
          byAddress = Map.fromListWith (<>) [(a, [u.outpoint]) | u <- left, Just a <- [u.address]]
      spentInPool <- fmap (Set.fromList . concat) . forM (Map.toList byAddress) $ \(a, ps) ->
        map fst . filter snd . zip ps <$> pool.spentOutputs a ps
      pure (mergedUnspent (\u -> u.outpoint `Set.member` spentInPool) [] left)

    xPubUnspents xbals limits = do
      let funded = filter ((> 0) . (.balance.utxo)) xbals
          paths = Map.fromList [(b.balance.address, b.path) | b <- funded]
      found <- addressesUnspents (map (.balance.address) funded) limits
      pure [XPubUnspent {unspent = u, path} | u <- found, Just a <- [u.address], Just path <- [Map.lookup a paths]]

    -- The distinct transactions of addresses: those of the pool and of the
    -- tip layer, counted by the database, and those of the settled files,
    -- which share none with them, counted without reading one
    addressesTxCount [] = pure 0
    addressesTxCount as = do
      upper <- base.getAddressesTxCount as
      lower <- settled (S.addressTxCount g as)
      pure (upper + fromIntegral lower :: Word32)

-- | What of a page of a history the newer layers fill, and what is left
-- of it for the settled files, whose entries are all older.
data SettledRest a = SettledRest
  { -- | the entries of the newer layers that are on the page
    kept :: ![a],
    -- | how many settled entries the page skips
    skip :: !Int,
    -- | how many settled entries the page takes at most
    left :: !Int
  }
  deriving (Eq, Show)

-- | The cut of a page of a history between the newer layers and the
-- settled files, from the entries that the newer layers gave for the
-- page with its offset folded into its limit ('deOffset'). The page is
-- then the kept entries, and the settled entries after the first @skip@,
-- @left@ of them at most: the same as the page of the newer entries and of the
-- settled ones all together ('applyLimits'), with no settled entry read
-- for the offset.
settledRest :: Limits -> [a] -> SettledRest a
settledRest limits newer =
  SettledRest
    { kept,
      skip = max 0 (fromIntegral limits.offset - length newer),
      left = case limits.limit of
        0 -> maxBound
        n -> fromIntegral n - length kept
    }
  where
    kept = applyLimits limits newer

-- | A transaction with other spenders of its outputs in the chain.
withChainSpenders :: TxData -> IntMap.IntMap Spender -> TxData
withChainSpenders td spenders =
  TxData
    { block = td.block,
      tx = td.tx,
      prevs = td.prevs,
      deleted = td.deleted,
      rbf = td.rbf,
      timestamp = td.timestamp,
      spenders
    }

-- | A settled balance with the delta of the tip layer added, each number
-- modulo 2^64 ('mergedBalance', rule 3 of @docs\/tip-layer.md@).
joined :: Address -> Balance -> Balance -> Balance
joined a inFiles delta =
  Balance
    { address = a,
      confirmed = sum'.confirmed,
      unconfirmed = sum'.unconfirmed,
      utxo = sum'.utxo,
      txs = sum'.txs,
      received = sum'.received
    }
  where
    sum' = mergedBalance (balVal inFiles) (balVal delta)
    balVal b = BalVal
          {confirmed = b.confirmed, unconfirmed = b.unconfirmed, utxo = b.utxo, txs = b.txs, received = b.received}

