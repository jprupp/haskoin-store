{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.Binfo
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints compatible with the Blockchain.info API
-- ("Haskoin.Store.Api.Binfo"), under @\/blockchain\/@, and the prices that
-- some of them convert amounts with.
module Haskoin.Store.Web.Binfo
  ( price,
    tickerRefresh,
    binfoUnspents,
    binfoHistory,
    binfoBlocksDay,
    binfoMultiAddr,
    binfoRawAddr,
    binfoReceived,
    binfoSent,
    binfoAddrBalance,
    binfoFirstSeen,
    binfoBalances,
    shortBalNetwork,
    binfoBlocksAt,
    binfoLatest,
    binfoBlockType,
    binfoBlockOf,
    binfoTx,
    binfoTotalOut,
    binfoTxFee,
    binfoTxResult,
    binfoTotalInput,
    binfoMempoolTxs,
    binfoPubKeyOf,
    binfoAddressHash,
    binfoHashAddress,
    binfoPubKeyAddress,
    binfoPubKeyHash,
    binfoBlockCount,
    binfoLatestHash,
    binfoSubsidy,
  )
where

import Conduit
  ( ConduitT,
    await,
    concatMapC,
    concatMapMC,
    dropC,
    dropWhileC,
    headC,
    lengthC,
    lift,
    mapC,
    runConduit,
    sinkList,
    takeC,
    takeWhileC,
    yield,
    (.|),
  )
import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', readTVarIO, writeTVar)
import Control.Exception (throwIO)
import Control.Lens ((&), (.~), (^.))
import Control.Monad (forM, forM_, unless, when, zipWithM)
import Data.Aeson (ToJSON (..))
import Data.Aeson.Encoding (encodingToLazyByteString, fromEncoding)
import Data.ByteString.Builder (lazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.Bytes.Get
import Data.Bytes.Put
import Data.Bytes.Serial
import Data.Default (Default (..))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.Int (Int64)
import Data.List (intersperse)
import Data.Maybe (catMaybes, fromJust, fromMaybe, isJust, listToMaybe, mapMaybe, maybeToList)
import Data.Serialize (decode)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Calendar (Day)
import Data.Time.Clock (UTCTime (..))
import Data.Time.Clock.POSIX (getPOSIXTime, utcTimeToPOSIXSeconds)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word32, Word64)
import Haskoin.Address
import Haskoin.Block qualified as H
import Haskoin.Crypto.Hash (Hash160)
import Haskoin.Crypto.Keys
import Haskoin.Network
import Haskoin.Script
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.BlockHead (BlockHead (..), withTxIds)
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Common hiding
  ( blockAtOrAfter,
    blockAtOrAfterMTP,
    blockAtOrBefore,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Common qualified as C
import Haskoin.Store.Data
import Haskoin.Store.Exception (handleAny)
import Haskoin.Store.Log (Logger (..), logError, logWarn)
import Haskoin.Store.Web.Paging (countLimit)
import Haskoin.Store.Web.Pieces (rendered)
import Haskoin.Store.Web.State
import Haskoin.Store.XPub.Service qualified as Door
import Haskoin.Transaction
import Haskoin.Util
import Network.HTTP.Types (ResponseHeaders, hContentType)
import Network.Wreq qualified as Wreq
import Network.Wreq.Session as Wreq (Session)
import Network.Wreq.Session qualified as Wreq.Session
import Numeric.Natural (Natural)

-- | Historical prices of the coin of the network in a currency at several times. Returns an empty list on failure.
--
-- The outcome is recorded in the history of @prices@ of t'WebState', for @\/health@.
getRates ::
  Logger ->
  Network ->
  Wreq.Session ->
  Maybe (TVar PriceHealth) ->
  String ->
  Text ->
  [Word64] ->
  IO [BinfoRate]
getRates logger net session seen url currency times = do
  handleAny err $ do
    r <-
      Wreq.asJSON
        =<< Wreq.Session.postWith opts session url body
    notePrice seen (\f p -> PriceHealth {ticker = p.ticker, history = f p.history}) True
    return $ r ^. Wreq.responseBody
  where
    err _ = do
      logWarn logger "Could not get historic prices"
      notePrice seen (\f p -> PriceHealth {ticker = p.ticker, history = f p.history}) False
      return []
    body = toJSON times
    base =
      Wreq.defaults
        & Wreq.param "base" .~ [T.toUpper $ T.pack net.name]
    opts = base & Wreq.param "quote" .~ [currency]

-- | Update the prices of the coin of the network every 'tickerRefresh', for
-- BTC and BCH only, and record the outcome of each request in the ticker
-- of @prices@ of t'WebState', for @\/health@.
price ::
  Logger ->
  Network ->
  Wreq.Session ->
  Maybe (TVar PriceHealth) ->
  String ->
  TVar (HashMap Text BinfoTicker) ->
  IO ()
price logger net session seen url v = forM_ purl $ \u -> loopForever $ do
  let err e = do
        logWarn logger $ "Could not get prices: " <> cs (show e)
        noted False
  handleAny err $ do
    r <- Wreq.asJSON =<< Wreq.Session.get session u
    atomically . writeTVar v $ r ^. Wreq.responseBody
    noted True
  threadDelay tickerRefresh
  where
    noted = notePrice seen (\f p -> PriceHealth {ticker = f p.ticker, history = p.history})
    purl = case code of
      Nothing -> Nothing
      Just x -> Just (url <> "?base=" <> x)
      where
        code
          | net == btc = Just "btc"
          | net == bch = Just "bch"
          | otherwise = Nothing

-- | The microseconds between two requests for the current prices
-- ('Haskoin.Store.Web.Binfo.price'),
-- 90 seconds.
tickerRefresh :: Int
tickerRefresh = 90 * 1000 * 1000

-- | Record the outcome of a request to a part of the price service, now
-- ('priceOutcome'), if the store keeps them.
notePrice ::
  Maybe (TVar PriceHealth) ->
  ((PriceService -> PriceService) -> PriceHealth -> PriceHealth) ->
  Bool ->
  IO ()
notePrice Nothing _ _ = return ()
notePrice (Just v) part ok = do
  now <- round <$> getPOSIXTime
  atomically (modifyTVar' v (part (priceOutcome now ok)))

-- | Currency symbol of the coin of a network, in the Blockchain.info format.
netBinfoSymbol :: Network -> BinfoSymbol
netBinfoSymbol net
  | net == btc =
      BinfoSymbol
        { code = "BTC",
          symbol = "BTC",
          name = "Bitcoin",
          conversion = 100 * 1000 * 1000,
          after = True,
          local = False
        }
  | net == bch =
      BinfoSymbol
        { code = "BCH",
          symbol = "BCH",
          name = "Bitcoin Cash",
          conversion = 100 * 1000 * 1000,
          after = True,
          local = False
        }
  | otherwise =
      BinfoSymbol
        { code = "XTS",
          symbol = "¤",
          name = "Test",
          conversion = 100 * 1000 * 1000,
          after = False,
          local = False
        }

-- | Currency symbol of a fiat currency from its price ticker.
binfoTickerToSymbol :: Text -> BinfoTicker -> BinfoSymbol
binfoTickerToSymbol code t =
  BinfoSymbol
    { code,
      symbol = t.symbol,
      name,
      conversion = 100 * 1000 * 1000 / t.fifteen, -- sat/usd
      after = False,
      local = True
    }
  where
    name = case code of
      "EUR" -> "Euro"
      "USD" -> "U.S. dollar"
      "GBP" -> "British pound"
      x -> x

-- | Refuse a wallet that names more addresses and extended keys than the
-- server takes ('checkNamed'): @active@, @activeP2SH@ and @activeBech32@
-- counted together, as one wallet.
checkWallet :: WebState -> Api.BinfoActive -> IO ()
checkWallet st w = checkNamed st "addresses" (length w.active + length w.activeP2SH + length w.activeBech32)

-- | The xpubs and addresses of a wallet of Blockchain.info. Xpubs in each
-- parameter derive legacy, nested SegWit and native SegWit addresses.
activeSets :: WebState -> Api.BinfoActive -> (HashSet XPubSpec, HashSet Address)
activeSets st w = (xspecs, addrs)
  where
    active = HashSet.fromList w.active
    p2sh = HashSet.fromList w.activeP2SH
    bech32 = HashSet.fromList w.activeBech32
    xspec d b = (`XPubSpec` networkDerive st.net d) <$> xpub b
    xspecs =
      HashSet.fromList $
        concat
          [ mapMaybe (xspec DeriveNormal) (HashSet.toList active),
            mapMaybe (xspec DeriveP2SH) (HashSet.toList p2sh),
            mapMaybe (xspec DeriveP2WPKH) (HashSet.toList bech32)
          ]
    addrs = HashSet.fromList $ mapMaybe addr $ HashSet.toList active
    addr (BinfoAddr a) = Just a
    addr (BinfoXpub _) = Nothing
    xpub (BinfoXpub x) = Just x
    xpub (BinfoAddr _) = Nothing

-- | The unspent outputs of a wallet, as Blockchain.info: at most 1000, and
-- only those with as many confirmations as asked.
binfoUnspents :: WebState -> Pinned -> Api.BinfoUnspentRequest -> IO BinfoUnspents
binfoUnspents st p r =
  withMetrics st (.binfoUnspent) $ do
    checkWallet st r.wallet
    let (xspecs, addrs) = activeSets st r.wallet
        numtxid = not r.txidIndex
        limit = saturate (min 1000 r.limit)
        min_conf = saturate r.confirmations
    -- the confirmations are counted at the block of the request
    height <- (.height) <$> requestBlock p
    let mn u = min_conf > u.confirmations
    xbals <- getXBals st p xspecs
    bus <-
      runConduit $
        getBinfoUnspents p.query numtxid height xbals xspecs addrs
          .| (dropWhileC mn >> takeC limit .| sinkList)
    return (BinfoUnspents bus)

-- | Stream the unspent outputs of xpubs and addresses, newest first, in the
-- Blockchain.info format.
getBinfoUnspents ::
  StoreRead ->
  Bool ->
  H.BlockHeight ->
  HashMap XPubSpec [XPubBal] ->
  HashSet XPubSpec ->
  HashSet Address ->
  ConduitT () BinfoUnspent IO ()
getBinfoUnspents q numtxid height xbals xspecs addrs = do
  cs' <- conduits
  joinDescStreams (unspentKey . fst) cs' .| mapC (uncurry binfo)
  where
    binfo u xp =
      let conf = case u.block of
            MemRef _ -> 0
            -- the cache of xpubs and the view are both of the block of
            -- the request: an output above it is a fault of the store
            BlockRef h _
              | h > height ->
                  error $
                    "An unspent output of block "
                      <> show h
                      <> " is above the block of the request, "
                      <> show height
              | otherwise -> height - h + 1
       in BinfoUnspent
            { txid = u.outpoint.hash,
              index = u.outpoint.index,
              script = u.script,
              value = u.value,
              confirmations = fromIntegral conf,
              txidx = encodeBinfoTxId numtxid u.outpoint.hash,
              xpub = xp
            }
    conduits = (<>) <$> xconduits <*> pure acounduits
    xconduits = lift $ do
      let f x (XPubUnspent u p) =
            let path = toSoft (listToPath p)
                xp = BinfoXPubPath x.key <$> path
             in (u, xp)
          g x = do
            let h = q.xPubUnspents x (xBals x xbals)
                l = let Limits {..} = def in Limits {limit = 16, ..}
            return $ streamThings h Nothing l .| mapC (f x)
      mapM g (HashSet.toList xspecs)
    acounduits =
      let f u = (u, Nothing)
          h = q.getAddressUnspents
          l = let Limits {..} = def in Limits {limit = 16, ..}
          g a = streamThings (h a) Nothing l .| mapC f
       in map g (HashSet.toList addrs)

-- | Balances of the used addresses of each xpub of a request: those that
-- the cache has, and those that it does not have once the indexer has read
-- them, all asked for at once ('askXPubs'). If any is refused, the request
-- is, with the latest @Retry-After@ of them.
getXBals ::
  WebState ->
  Pinned ->
  HashSet XPubSpec ->
  IO (HashMap XPubSpec [XPubBal])
getXBals st p xspecs = do
  mapM_ (derivableOr400 st) xspecs
  found <- askXPubs p.door p.aside p.reading.reads (HashSet.toList xspecs)
  bals <- forM found $ \(x, cached) -> (x,) <$> maybe (p.query.xPubBals x) return cached
  return (HashMap.fromList [(x, filter (not . nullBalance . (.balance)) b) | (x, b) <- bals])

-- | Balances of an xpub, or none if missing.
xBals :: XPubSpec -> HashMap XPubSpec [XPubBal] -> [XPubBal]
xBals = HashMap.findWithDefault []

-- | Stream the references to the transactions of xpubs and addresses, newest
-- first, without duplicates. Each xpub and address is read page by page, only
-- as far as the consumer needs, in pages of the given size: about as many as
-- the consumer is expected to take, as every page is a query of its own.
binfoTxRefs ::
  StoreRead ->
  Word32 ->
  HashMap XPubSpec [XPubBal] ->
  HashSet XPubSpec ->
  HashSet Address ->
  ConduitT () TxRef IO ()
binfoTxRefs q pageSize xbals sxspecs saddrs =
  joinDescStreams txRefKey $
    map xpub_c (HashSet.toList sxspecs) <> map addr_c (HashSet.toList saddrs)
  where
    l = Limits {limit = pageSize, offset = 0, start = Nothing}
    xpub_c x = streamThings (q.xPubTxs x (xBals x xbals)) (Just (.txid)) l
    addr_c a = streamThings (q.getAddressTxs a) (Just (.txid)) l

-- | Stream the transactions of xpubs and addresses, newest first, in the
-- Blockchain.info format, with the running balance of the given addresses after
-- each, keeping only those that pass the filter.
getBinfoTxs ::
  StoreRead ->
  Word32 -> -- page size of the references, as for 'binfoTxRefs'
  HashMap XPubSpec [XPubBal] -> -- xpub balances
  HashMap Address (Maybe BinfoXPubPath) -> -- address book
  HashSet XPubSpec -> -- show xpubs
  HashSet Address -> -- show addrs
  HashSet Address -> -- balance addresses
  BinfoFilter ->
  Bool -> -- numtxid
  Bool -> -- prune outputs
  Int64 -> -- starting balance
  ConduitT () BinfoTx IO ()
getBinfoTxs
  q
  pageSize
  xbals
  abook
  sxspecs
  saddrs
  baddrs
  bfilter
  numtxid
  prune
  bal =
    binfoTxRefs q pageSize xbals sxspecs saddrs .| bodies .| go bal
    where
      binfo_tx = toBinfoTx numtxid abook prune
      compute_bal_change t =
        let ins = map (.output) t.inputs
            out = t.outputs
            f b BinfoTxOutput {..} =
              let val = fromIntegral value
               in case address of
                    Nothing -> 0
                    Just a
                      | a `HashSet.member` baddrs ->
                          if b then val else negate val
                      | otherwise -> 0
         in sum $ map (f False) ins <> map (f True) out
      -- the bodies, read a page at a time, which is one round trip to Redis
      -- or one multi-get of the database instead of one per transaction
      bodies = do
        refs <- takeC (fromIntegral pageSize) .| sinkList
        unless (null refs) $ do
          lift (C.getTransactions q (map (.txid) refs)) >>= mapM_ yield
          bodies
      go b =
        await >>= \case
          Nothing -> return ()
          Just Nothing -> go b
          Just (Just x) -> do
            let a = binfo_tx b x
                b' = b - compute_bal_change a
                c = isJust a.blockHeight
                d = fst (fromJust a.balance)
                r = d + fromIntegral a.fee
            case bfilter of
              BinfoFilterAll ->
                yield a >> go b'
              BinfoFilterSent
                | 0 > r -> yield a >> go b'
                | otherwise -> go b'
              BinfoFilterReceived
                | r > 0 -> yield a >> go b'
                | otherwise -> go b'
              BinfoFilterMoved
                | r == 0 -> yield a >> go b'
                | otherwise -> go b'
              BinfoFilterConfirmed
                | c -> yield a >> go b'
                | otherwise -> go b'
              BinfoFilterMempool
                | c -> return ()
                | otherwise -> yield a >> go b'

-- | Page size to read the references of the transactions in, to show this
-- many after this offset: all of them in one page if they fit in 1000.
pageFor :: Int -> Int -> Word32
pageFor offset n = fromIntegral (max 16 (min 1000 (offset + n)))

-- | The history of a wallet, as Blockchain.info: what each of its
-- transactions between two days moved, with the price of the day. The
-- answer holds every transaction of the range, so a range of more
-- transactions than 'maxFullItemCount' is refused ('checkNamed'), once
-- one more than that is known, before the body of any transaction is read.
-- The range is of whole days, @start@ to the end of @end@; one outside the
-- chain has no transaction.
binfoHistory :: WebState -> Pinned -> Api.BinfoHistoryRequest -> IO [BinfoHistory]
binfoHistory st p r =
  withMetrics st (.binfoExportHistory) $ do
    checkWallet st r.wallet
    let (xspecs, addrs) = activeSets st r.wallet
    (startM, endM) <- get_dates
    (code, price') <- priceOf st r.currency
    xbals <- getXBals st p xspecs
    let xaddrs = HashSet.fromList $ concatMap (map get_addr) (HashMap.elems xbals)
        aaddrs = xaddrs <> addrs
        cur = price'.fifteen
    let capped = takeC (fromIntegral st.limits.maxFullItemCount + 1)
    refs <- case (startM, endM) of
      (Just first, Just final) ->
        runConduit $
          joinDescStreams txRefKey (conduits (HashMap.toList xbals) addrs (Just final))
            .| takeWhileC (is_newer first)
            .| capped
            .| sinkList
      -- a range that ends before the first block or begins after the
      -- last has no transaction; the walk once ran from the newest
      -- transaction or down to the oldest, and listed every one
      _ -> return []
    checkNamed st "transactions" (length refs)
    txs <- catMaybes <$> mapM get_transaction refs
    let times = map (\Transaction {..} -> timestamp) txs
    let net = st.net
    let url = st.priceHistoryURL
    let session = st.session
    let logger = st.logger
    rates <- map (.price) <$> getRates logger net session st.prices url code times
    return (zipWith (convert cur aaddrs) txs (rates <> repeat 0.0))
  where
    -- the walk starts at a block, so it meets no transaction of the mempool
    is_newer BlockData {height = bh} = \case
      TxRef {block = BlockRef {height = th}} -> bh <= th
      TxRef {block = MemRef {}} -> error "binfoHistory: a transaction of the mempool in a walk from a block"
    get_addr = (.balance.address)
    get_transaction TxRef {txid = h} =
      C.getTransaction p.query h
    convert cur addrs tx rate =
      let ins = tx.inputs
          outs = tx.outputs
          fins = filter (input_addr addrs) ins
          fouts = filter (output_addr addrs) outs
          vin = fromIntegral . sum $ map (.value) fins
          vout = fromIntegral . sum $ map (.value) fouts
          fee = tx.fee
          v = vout - vin
          t = tx.timestamp
          h = txHash $ transactionData tx
       in toBinfoHistory v t rate cur fee h
    input_addr addrs' StoreInput {address = Just a} =
      a `HashSet.member` addrs'
    input_addr _ _ = False
    output_addr addrs' StoreOutput {address = Just a} =
      a `HashSet.member` addrs'
    output_addr _ _ = False
    get_dates = do
      start <- secondsOf "start" r.start
      end' <- secondsOf "end" r.end
      let end = end' + 24 * 60 * 60
      startM <- C.blockAtOrAfter p.query start
      endM <- C.blockAtOrBefore p.query end
      return (startM, endM)
    conduits xpubs addrs endM =
      map (uncurry (xpub_c endM)) xpubs
        <> map (addr_c endM) (HashSet.toList addrs)
    lim endM =
      Limits
        { limit = 16,
          offset = 0,
          start = AtBlock . (.height) <$> endM
        }
    addr_c endM a =
      streamThings (p.query.getAddressTxs a) (Just (.txid)) (lim endM)
    xpub_c endM x bs =
      streamThings (p.query.xPubTxs x bs) (Just (.txid)) (lim endM)
    -- the codec of the day reads none before 1970
    secondsOf :: Text -> Day -> IO Word64
    secondsOf name d
      | t < 0 || t > toInteger (maxBound :: Word64) =
          raise st (invalidParam name (T.pack (formatTime defaultTimeLocale "%d-%m-%Y" d)))
      | otherwise = return (fromInteger t)
      where
        t = floor (utcTimeToPOSIXSeconds (UTCTime d 0)) :: Integer

-- | The price of the currency asked for, if one is, or of the default one.
priceOf :: WebState -> Maybe Text -> IO (Text, BinfoTicker)
priceOf st asked = do
  prices <- readTVarIO st.ticker
  let known c
        | HashMap.null prices = Just (c, def)
        | otherwise = (c,) <$> HashMap.lookup c prices
  case asked of
    Nothing -> return ("USD", fromMaybe def (HashMap.lookup "USD" prices))
    Just t -> maybe (raise st (invalidParam "currency" t)) return (known (T.toUpper t))

-- | The blocks of the day before a time in milliseconds, as Blockchain.info.
binfoBlocksDay :: WebState -> Pinned -> Api.BinfoBlocksDayRequest -> IO [BinfoBlockInfo]
binfoBlocksDay st p r =
  withMetrics st (.binfoBlock) $ do
    let t = min h (r.milliseconds `div` 1000)
    m <- C.blockAtOrBefore p.query t
    map toBinfoBlockInfo <$> go (d t) m
  where
    h = fromIntegral (maxBound :: H.Timestamp)
    d = subtract (24 * 3600)
    go _ Nothing = return []
    go t (Just b)
      | b.header.timestamp <= fromIntegral t =
          return []
      | otherwise = do
          b' <- p.query.getBlock b.header.prev
          (b :) <$> go t b'

-- | The balances and transactions of a wallet, as Blockchain.info.
binfoMultiAddr :: WebState -> Pinned -> Api.BinfoMultiAddrRequest -> IO BinfoMultiAddr
binfoMultiAddr st p r =
  withMetrics st (.binfoMultiaddr) $ do
    checkWallet st r.wallet
    -- the part to show may name others than the wallet, which are read too
    checkNamed st "onlyShow" (length r.onlyShow)
    let (addrs', _, saddrs, sxpubs, xspecs) = get_addrs
        numtxid = not r.txidIndex
        cashaddr = r.cashAddr
        prune = not (r.noCompact || r.noCompactOld)
        fltr = r.filter
    local' <- uncurry binfoTickerToSymbol <$> priceOf st r.currency
    offset <- fromIntegral <$> checkOffset st r.offset
    let n = binfoCount st r.count
    xbals <- getXBals st p xspecs
    xtxns <- get_xpub_tx_count xbals xspecs
    let sxbals = only_show_xbals sxpubs xbals
        xabals = compute_xabals xbals
        addrs = addrs' `HashSet.difference` HashMap.keysSet xabals
    abals <- get_abals addrs
    let sxspecs = only_show_xspecs sxpubs xspecs
        sxabals = compute_xabals sxbals
        sabals = only_show_abals saddrs abals
        sallbals = sabals <> sxabals
        sbal = compute_bal sallbals
        allbals = abals <> xabals
        abook = compute_abook addrs xbals
        sxaddrs = compute_xaddrs sxbals
        salladdrs = saddrs <> sxaddrs
        bal = compute_bal allbals
        ibal = fromIntegral sbal
    ftxs <-
      runConduit $
        getBinfoTxs
          p.query
          (pageFor offset n)
          xbals
          abook
          sxspecs
          saddrs
          salladdrs
          fltr
          numtxid
          prune
          ibal
          .| (dropC offset >> takeC n .| sinkList)
    -- counted without reading the transactions, which takes seconds for
    -- xpubs with tens of thousands of them: one xpub has its own count, from
    -- the cache when it is cached; for several xpubs and addresses, the
    -- database counts the distinct transactions of all their addresses
    ntx <- case (HashSet.toList sxspecs, HashSet.null saddrs) of
      ([x], True) -> return (HashMap.findWithDefault 0 x xtxns)
      _ -> fromIntegral <$> p.direct.getAddressesTxCount (HashSet.toList salladdrs)
    nfiltered <- case fltr of
      BinfoFilterAll -> return ntx
      _ ->
        runConduit $
          getBinfoTxs
            p.query
            1000
            xbals
            abook
            sxspecs
            saddrs
            salladdrs
            fltr
            numtxid
            prune
            ibal
            .| lengthC
    let net = st.net
    best <- get_best_block
    let baddrs = toBinfoAddrs sabals sxbals xtxns
        abaddrs = toBinfoAddrs abals xbals xtxns
        recv = sum $ map (.received) abaddrs
        sent' = sum $ map (.sent) abaddrs
        wallet =
          BinfoWallet
            { balance = bal,
              txs = ntx,
              filtered = nfiltered,
              received = recv,
              sent = sent'
            }
        coin = netBinfoSymbol net
    let block =
          BinfoBlockInfo
            { hash = H.headerHash best.header,
              height = best.height,
              timestamp = best.header.timestamp,
              index = best.height
            }
    let info =
          BinfoInfo
            { -- the peers of the server in the format of Blockchain.info:
              -- the store has none, it follows its node
              connected = 0,
              conversion = 100 * 1000 * 1000,
              fiat = local',
              crypto = coin,
              head = block
            }
    let multiaddr =
          BinfoMultiAddr
            { addresses = baddrs,
              wallet = wallet,
              txs = ftxs,
              info = info,
              recommendFee = True,
              cashAddr = cashaddr
            }
    return multiaddr
  where
    get_xpub_tx_count xbals =
      fmap HashMap.fromList
        . mapM
          ( \x ->
              (x,)
                . fromIntegral
                <$> p.query.xPubTxCount x (xBals x xbals)
          )
        . HashSet.toList
    get_best_block =
      p.query.getBestBlock >>= \case
        Nothing -> raise st ThingNotFound
        Just bh ->
          p.query.getBlock bh >>= \case
            Nothing -> raise st ThingNotFound
            Just b -> return b
    only_show_xbals sxpubs =
      HashMap.filterWithKey (\k _ -> k.key `HashSet.member` sxpubs)
    only_show_xspecs sxpubs =
      HashSet.filter (\k -> k.key `HashSet.member` sxpubs)
    only_show_abals saddrs =
      HashMap.filterWithKey (\k _ -> k `HashSet.member` saddrs)
    addr (BinfoAddr a) = Just a
    addr (BinfoXpub _) = Nothing
    xpub (BinfoXpub x) = Just x
    xpub (BinfoAddr _) = Nothing
    get_addrs =
      let (xspecs, addrs) = activeSets st r.wallet
          sh = HashSet.fromList r.onlyShow
          xpubs = HashSet.map (.key) xspecs
          actives =
            HashSet.map BinfoAddr addrs
              <> HashSet.map BinfoXpub xpubs
          sh' = if HashSet.null sh then actives else sh
          saddrs = HashSet.fromList $ mapMaybe addr $ HashSet.toList sh'
          sxpubs = HashSet.fromList $ mapMaybe xpub $ HashSet.toList sh'
       in (addrs, xpubs, saddrs, sxpubs, xspecs)
    get_abals =
      let f b = (b.address, b)
          g = HashMap.fromList . map f
       in fmap g . p.query.getBalances . HashSet.toList
    compute_xabals =
      let f b = (b.balance.address, b.balance)
       in HashMap.fromList . concatMap (map f) . HashMap.elems
    compute_bal =
      let f b = b.confirmed + b.unconfirmed
       in sum . map f . HashMap.elems
    compute_abook addrs xbals =
      let f xs xb =
            let a = xb.balance.address
                e = error "lions and tigers and bears"
                s = toSoft (listToPath xb.path)
             in (a, Just (BinfoXPubPath xs.key (fromMaybe e s)))
          amap =
            HashMap.map (const Nothing) $
              HashSet.toMap addrs
          xmap =
            HashMap.fromList
              . concatMap (uncurry (map . f))
              $ HashMap.toList xbals
       in amap <> xmap
    compute_xaddrs =
      let f = map (.balance.address)
       in HashSet.fromList . concatMap f . HashMap.elems

-- | The count of items asked for of Blockchain.info, if one is, within the
-- limits of the server.
binfoCount :: WebState -> Maybe Natural -> Int
binfoCount st i =
  let limits = st.limits
   in fromIntegral (countLimit limits.maxFullItemCount limits.defItemCount i)

-- | The balance and transactions of an address or of an extended key, as
-- Blockchain.info.
binfoRawAddr :: WebState -> Pinned -> Api.BinfoRawAddrRequest -> IO BinfoRawAddr
binfoRawAddr st p r =
  withMetrics st (.binfoAddressRaw) $
    case r.address of
      BinfoAddr addr -> do_addr addr
      BinfoXpub xpub -> do_xpub xpub
  where
    numtxid = not r.txidIndex
    n = binfoCount st r.limit
    do_xpub xpub = do
      let xspec = XPubSpec xpub r.derive
      off <- fromIntegral <$> checkOffset st r.offset
      xbals <- getXBals st p (HashSet.singleton xspec)
      checkDerive st p xspec (any (\b -> b.balance.txs > 0) (xBals xspec xbals))
      let summary = xPubSummary xspec (xBals xspec xbals)
          abook = compute_abook xpub (xBals xspec xbals)
          xspecs = HashSet.singleton xspec
          saddrs = HashSet.empty
          baddrs = HashMap.keysSet abook
          bfilter = BinfoFilterAll
          amnt = summary.confirmed + summary.unconfirmed
      txs <-
        runConduit $
          getBinfoTxs
            p.query
            (pageFor off n)
            xbals
            abook
            xspecs
            saddrs
            baddrs
            bfilter
            numtxid
            False
            (fromIntegral amnt)
            .| (dropC off >> takeC n .| sinkList)
      -- n_tx is every transaction of the xpub, as for an address, not the
      -- number on this page
      ntx <- p.query.xPubTxCount xspec (xBals xspec xbals)
      let ra =
            BinfoRawAddr
              { address = BinfoXpub xpub,
                balance = amnt,
                ntx = fromIntegral ntx,
                utxo = summary.utxo,
                received = summary.received,
                sent = fromIntegral summary.received - fromIntegral amnt,
                txs = txs
              }
      return ra
    compute_abook xpub xbals =
      let f xb =
            let a = xb.balance.address
                e = error "black hole swallows all your code"
                s = toSoft $ listToPath xb.path
                m = fromMaybe e s
             in (a, Just (BinfoXPubPath xpub m))
       in HashMap.fromList $ map f xbals
    do_addr addr = do
      off <- fromIntegral <$> checkOffset st r.offset
      bal <- fromMaybe (zeroBalance addr) <$> p.query.getBalance addr
      let abook = HashMap.singleton addr Nothing
          xspecs = HashSet.empty
          saddrs = HashSet.singleton addr
          bfilter = BinfoFilterAll
          balance = bal.confirmed + bal.unconfirmed
      txs <-
        runConduit $
          getBinfoTxs
            p.query
            (pageFor off n)
            HashMap.empty
            abook
            xspecs
            saddrs
            saddrs
            bfilter
            numtxid
            False
            (fromIntegral balance)
            .| (dropC off >> takeC n .| sinkList)
      let ra =
            BinfoRawAddr
              { address = BinfoAddr addr,
                balance,
                ntx = bal.txs,
                utxo = bal.utxo,
                received = bal.received,
                sent = fromIntegral bal.received - fromIntegral balance,
                txs
              }
      return ra

-- | What an address received.
binfoReceived :: WebState -> Pinned -> Address -> IO Word64
binfoReceived st p a =
  withMetrics st (.binfoQgetreceivedbyaddress) $ do
    b <- fromMaybe (zeroBalance a) <$> p.query.getBalance a
    return b.received

-- | What an address sent.
binfoSent :: WebState -> Pinned -> Address -> IO Word64
binfoSent st p a =
  withMetrics st (.binfoQgetsentbyaddress) $ do
    b <- fromMaybe (zeroBalance a) <$> p.query.getBalance a
    return (b.received - b.confirmed - b.unconfirmed)

-- | The balance of an address.
binfoAddrBalance :: WebState -> Pinned -> Address -> IO Word64
binfoAddrBalance st p a =
  withMetrics st (.binfoQaddressbalance) $ do
    b <- fromMaybe (zeroBalance a) <$> p.query.getBalance a
    return (b.confirmed + b.unconfirmed)

-- | The time of the first block with a transaction of an address, 0 if none.
binfoFirstSeen :: WebState -> Pinned -> Address -> IO H.Timestamp
binfoFirstSeen st p owner =
  withMetrics st (.binfoQaddressfirstseen) $ do
    -- the chain of the request's view, up to the fleet tip
    let ch = C.chainOf p.query
    bb <- ch.best
    let top = bb.height
        bot = 0
    go ch bb owner bot top
  where
    go ch bb a bot top = do
      let mid = bot + (top - bot) `div` 2
          n = top - bot < 2
      x <- hasone a bot
      y <- hasone a mid
      z <- hasone a top
      if
        | x -> getblocktime ch bb bot
        | n -> getblocktime ch bb top
        | y -> go ch bb a bot mid
        | z -> go ch bb a mid top
        | otherwise -> return 0
    getblocktime ch bb h =
      ch.ancestor h bb >>= \case
        Right (Just b) -> return b.header.timestamp
        found -> do
          let logger = st.logger
              why = either (": " <>) (const "") found
          logError logger $
            "Could not get ancestor at height "
              <> cs (show h)
              <> " for block "
              <> H.blockHashToHex (H.headerHash bb.header)
              <> cs why
          error ("Block ancestor retrieval error" <> why)
    hasone a h = do
      let l = Limits 1 0 (Just (AtBlock h))
      not . null <$> p.query.getAddressTxs a l

-- | The short balances of the addresses and xpubs of a wallet, as
-- Blockchain.info, by their text.
binfoBalances :: WebState -> Pinned -> Api.BinfoBalanceRequest -> IO (HashMap Text BinfoShortBal)
binfoBalances st p r =
  withMetrics st (.binfoBalance) $ do
    checkWallet st r.wallet
    let (xspecs, addrs) = activeSets st r.wallet
        cashaddr = r.cashAddr
    let net = st.net
    abals <- catMaybes <$> mapM (getabal net cashaddr) (HashSet.toList addrs)
    mapM_ (derivableOr400 st) xspecs
    found <- askXPubs p.door p.aside p.reading.reads (HashSet.toList xspecs)
    xbals <- mapM (getxbal net) found
    return (HashMap.fromList (abals <> xbals))
  where
    shorten bal =
      BinfoShortBal
        { final = bal.confirmed + bal.unconfirmed,
          ntx = bal.txs,
          received = bal.received
        }
    getabal net cashaddr a =
      case addrToText (shortBalNetwork cashaddr net) a of
        Nothing -> return Nothing
        Just a' ->
          p.query.getBalance a >>= \case
            Nothing -> return $ Just (a', shorten (zeroBalance a))
            Just b -> return $ Just (a', shorten b)
    getxbal net (xpub, cached) = do
      xbals <- maybe (p.query.xPubBals xpub) return cached
      ntx <- fromIntegral <$> p.query.xPubTxCount xpub xbals
      let val = sum $ map (.balance.confirmed) xbals
          zro = sum $ map (.balance.unconfirmed) xbals
          exs = [x | x@XPubBal {path = 0 : _} <- xbals]
          final = val + zro
          received = sum $ map (.balance.received) exs
          sbl = BinfoShortBal {final, ntx, received}
      return (xPubExport net xpub.key, sbl)

-- | The network to write the addresses of @\/blockchain\/balance@ for: on
-- every network of Bitcoin Cash, when @cashaddr@ is not true, the same
-- network without its CashAddr prefix, which writes the legacy form of
-- Base58 with the prefixes of the network, as Blockchain.info writes them;
-- else the network itself.
--
-- The chain of the network decides, and not a comparison with one network:
-- such a comparison with mainnet, and then with the prefix of the test
-- networks, left regtest of Bitcoin Cash in CashAddr whatever was asked.
-- An address with no Base58 form (a P2SH32 or a token-aware address) is
-- left out of the answer, as it was. The encoder of @\/blockchain\/multiaddr@
-- in haskoin-core makes the same choice.
shortBalNetwork :: Bool -> Network -> Network
shortBalNetwork cashaddr net
  | net.chain == BitcoinCash && not cashaddr = net {cashAddrPrefix = Nothing}
  | otherwise = net

-- | The pieces of the blocks at a height, as Blockchain.info: what comes
-- between the brackets of @{"blocks":[…]}@ (@binfoBlockActions@).
binfoBlocksAt :: WebState -> Pinned -> Api.BinfoBlockHeightRequest -> IO [IO (Maybe L.ByteString)]
binfoBlocksAt st p r = do
  bs <- fmap catMaybes $ p.query.getBlocksAtHeight r.height >>= mapM (p.query.getBlockHead)
  concat <$> zipWithM (binfoBlockActions st p (not r.txidIndex)) (False : repeat True) bs

-- | The pieces of a block as Blockchain.info, each an action that reads so
-- many of its transactions, a page at a time, as
-- 'Haskoin.Store.Web.Transactions.handleTxsBlock' says, and encodes them
-- with what comes before or after them: so the pieces are encoded on as
-- many cores as are read at once. A block of Blockchain.info is one item
-- of the answer, too large to hold encoded whole, so it is written here,
-- in pieces, rather than as an item of a t'Warpy.Stream.Stream'. With
-- 'True', a comma comes first, for a block that follows another.
--
-- The block is encoded without its transactions, which are the last thing
-- in it, and they are put where the empty list was. Should the encoding of
-- "Haskoin.Store.Data" come to end another way, the block is read and
-- encoded whole, as it was before.
--
-- Every piece has the transactions that it was cut for, so the commas go
-- by place: a piece without one of them is a fault, raised.
binfoBlockActions :: WebState -> Pinned -> Bool -> Bool -> BlockHead -> IO [IO (Maybe L.ByteString)]
binfoBlockActions st p numtxid follows b = do
  nhs <- fmap catMaybes $ p.query.getBlocksAtHeight (b.height + 1) >>= mapM (p.query.getBlockHead)
  txs <- p.query.getBlockTransactions pieceSize b
  let h x = H.headerHash x.header
      nxt = [h n | n <- nhs, n.header.prev == h b]
      -- as 'toBinfoBlock' makes it, with the number of the transactions
      -- that are not in it yet
      bare =
        BinfoBlock
          { hash = h b,
            version = b.header.version,
            prev = b.header.prev,
            merkle = b.header.merkle,
            timestamp = b.header.timestamp,
            bits = b.header.bits,
            next = nxt,
            fee = b.fee,
            nonce = b.header.nonce,
            ntx = fromIntegral b.count,
            size = b.size,
            index = b.height,
            main = b.main,
            height = b.height,
            weight = b.weight,
            txs = []
          }
      bytes = encodingToLazyByteString (marshalEncoding net bare)
      (before, after) = L.splitAt (L.length bytes - 3) bytes
      lead = if follows then "," else mempty
      final = length txs - 1
      page k (n, part) = do
        items <- part
        when (length items /= n) . throwIO . userError $
          "The block " <> T.unpack (H.blockHashToHex (h b)) <> " lacks some of its transactions"
        let open = if k == 0 then lead <> lazyByteString before <> "[" else ","
            close = if k == final then "]}" else mempty
        Just <$> rendered (open <> mconcat (intersperse "," (map encoded items)) <> close)
      encoded = fromEncoding . marshalEncoding net . toBinfoTxSimple numtxid
  if
    | after /= "[]}" -> do
        let whole = do
              items <- map (toBinfoTxSimple numtxid) . concat <$> mapM snd txs
              ids <- concat <$> sequence (p.query.getBlockTxIds pieceSize b)
              Just <$> rendered (lead <> fromEncoding (marshalEncoding net (toBinfoBlock (withTxIds b ids) items nxt)))
        return [whole]
    | null txs -> return [Just <$> rendered (lead <> lazyByteString bytes)]
    | otherwise -> return (zipWith page [0 :: Int ..] txs)
  where
    net = st.net

-- | The headers of a response in JSON of the Blockchain.info endpoints.
binfoType :: ResponseHeaders
binfoType = [(hContentType, "application/json; charset=utf-8")]

-- | The best block, as Blockchain.info.
binfoLatest :: WebState -> Pinned -> Api.BinfoLatestRequest -> IO BinfoHeader
binfoLatest st p r =
  withMetrics st (.binfoBlockLatest) $ do
    let numtxid = not r.txidIndex
    b <- (bestBlock p.query) >>= maybe (raise st ThingNotFound) return
    return
      BinfoHeader
        { hash = H.headerHash b.header,
          timestamp = b.header.timestamp,
          index = b.height,
          height = b.height,
          txids = map (encodeBinfoTxId numtxid) b.txs
        }

-- | The content type of a block of Blockchain.info, in hexadecimal or not.
binfoBlockType :: Bool -> ResponseHeaders
binfoBlockType hex = if hex then [(hContentType, "text/plain; charset=utf-8")] else binfoType

-- | The pieces of a block, as Blockchain.info, or in hexadecimal: those of
-- 'rawBlock', encoded where they are read.
binfoBlockOf :: WebState -> Pinned -> Api.BinfoBlockRequest -> IO [IO (Maybe L.ByteString)]
binfoBlockOf st p r = do
  bh <- case r.block of
    BinfoBlockHash bh -> return bh
    BinfoBlockIndex i -> p.query.getBlocksAtHeight i >>= maybe (raise st ThingNotFound) return . listToMaybe
  b <- maybe (raise st ThingNotFound) return =<< p.query.getBlockHead bh
  if r.hex
    then map (>>= fmap Just . rendered . foldMap rawHex) <$> rawBlock p.query b
    else binfoBlockActions st p (not r.txidIndex) False b

-- | Transaction by hash or short number. Fails with 'TxIndexConflict' if a short number matches several.
getBinfoTx ::
  Pinned ->
  BinfoTxId ->
  IO (Either Except Transaction)
getBinfoTx p txid = do
  tx <- case txid of
    BinfoTxIdHash h -> maybeToList <$> C.getTransaction p.query h
    BinfoTxIdIndex i -> C.getNumTransaction p.query i
  case tx of
    [t] -> return $ Right t
    [] -> return $ Left ThingNotFound
    ts ->
      let tids = map (.txid) ts
       in return $ Left (TxIndexConflict tids)

-- | A transaction, as Blockchain.info, or as its node sent it.
binfoTx :: WebState -> Pinned -> Api.BinfoTxRequest -> IO (Either BinfoTx Tx)
binfoTx st p r =
  withMetrics st (.binfoTxRaw) $ do
    tx <- getBinfoTx p r.txid >>= either (raise st) return
    if r.hex
      then
        p.query.getManyTxBytes [tx.txid] >>= \case
          -- the bytes as stored, which are those of the node
          [Just bytes] | Right t <- runGetS deserialize bytes -> return (Right t)
          _ -> raise st ThingNotFound
      else return (Left (toBinfoTxSimple (not r.txidIndex) tx))

-- | The value of the outputs of a transaction.
binfoTotalOut :: WebState -> Pinned -> BinfoTxId -> IO Word64
binfoTotalOut st p txid =
  withMetrics st (.binfoQtxtotalbtcoutput) $ do
    tx <- getBinfoTx p txid >>= either (raise st) return
    return $ sum $ map (.value) tx.outputs

-- | The fee of a transaction.
binfoTxFee :: WebState -> Pinned -> BinfoTxId -> IO Word64
binfoTxFee st p txid =
  withMetrics st (.binfoQtxfee) $ do
    tx <- getBinfoTx p txid >>= either (raise st) return
    let i = sum $ map (.value) $ filter f tx.inputs
        o = sum $ map (.value) tx.outputs
    return (i - o)
  where
    f StoreInput {} = True
    f StoreCoinbase {} = False

-- | What a transaction gave an address, less what it took from it.
binfoTxResult :: WebState -> Pinned -> (BinfoTxId, Address) -> IO Integer
binfoTxResult st p (txid, owner) =
  withMetrics st (.binfoQtxresult) $ do
    tx <- getBinfoTx p txid >>= either (raise st) return
    let i = toInteger $ sum $ map (.value) $ filter (f owner) tx.inputs
        o = toInteger $ sum $ map (.value) $ filter (g owner) tx.outputs
    return (o - i)
  where
    f addr StoreInput {address = Just a} = a == addr
    f _ _ = False
    g addr StoreOutput {address = Just a} = a == addr
    g _ _ = False

-- | The value of the inputs of a transaction.
binfoTotalInput :: WebState -> Pinned -> BinfoTxId -> IO Word64
binfoTotalInput st p txid =
  withMetrics st (.binfoQtxtotalbtcinput) $ do
    tx <- getBinfoTx p txid >>= either (raise st) return
    return $ sum $ map (.value) $ filter f $ tx.inputs
  where
    f StoreInput {} = True
    f StoreCoinbase {} = False

-- | The transactions of the mempool, as Blockchain.info.
binfoMempoolTxs :: WebState -> Pinned -> Api.BinfoMempoolRequest -> IO BinfoMempool
binfoMempoolTxs st p r =
  withMetrics st (.binfoMempool) $ do
    let numtxid = not r.txidIndex
        n = binfoCount st r.limit
    offset <- checkOffset st r.offset
    -- a limit of 0 would mean no limit to p.query.getMempoolPage
    txids <-
      if n <= 0
        then return []
        else
          map snd
            <$> p.query.getMempoolPage (Limits (fromIntegral n) offset Nothing)
    txs <- catMaybes <$> C.getTransactions p.query txids
    return (BinfoMempool $ map (toBinfoTxSimple numtxid) txs)

-- | The public key of an address, in hexadecimal, found in an input that
-- spends from it.
binfoPubKeyOf :: WebState -> Pinned -> Address -> IO Text
binfoPubKeyOf st p owner =
  withMetrics st (.binfoQpubkeyaddr) $ do
    mi <- strm owner
    i <- case mi of
      Nothing -> raise st ThingNotFound
      Just i -> return i
    pk <- case extr owner i of
      Left e -> raise st $ UserError e
      Right t -> return t
    return (encodeHex pk)
  where
    strm addr = do
      runConduit $ do
        let l = Limits {limit = 8, offset = 0, start = Nothing}
        streamThings (p.query.getAddressTxs addr) (Just (.txid)) l
          .| concatMapMC (C.getTransaction p.query . (.txid))
          .| concatMapC (filter (inp addr) . (.inputs))
          .| headC
    inp addr StoreInput {address = Just a} = a == addr
    inp _ _ = False
    extr addr StoreInput {script, pkscript, witness} = do
      Script sig <- decode script
      Script pks <- decode pkscript
      case addr of
        PubKeyAddress {} ->
          case sig of
            [OP_PUSHDATA _ _, OP_PUSHDATA pub _] ->
              Right pub
            [OP_PUSHDATA _ _] ->
              case pks of
                [OP_PUSHDATA pub _, OP_CHECKSIG] ->
                  Right pub
                _ -> Left "Could not parse scriptPubKey"
            _ -> Left "Could not parse scriptSig"
        WitnessPubKeyAddress {} ->
          case witness of
            [_, pub] -> return pub
            _ -> Left "Could not parse scriptPubKey"
        _ -> Left "Address does not have public key"
    extr _ _ = Left "Incorrect input type"

-- | The hash160 of an address, or its hash256, in hexadecimal; nothing for
-- an address of neither.
binfoAddressHash :: WebState -> Address -> IO Text
binfoAddressHash st addr =
  withMetrics st (.binfoQaddresstohash) . return $
    if
      | Just h <- addressHash160 addr -> encodeHex (runPutS (serialize h))
      | Just h <- addressHash256 addr -> encodeHex (runPutS (serialize h))
      | otherwise -> ""

-- | The pay-to-public-key-hash address of a hash160.
binfoHashAddress :: WebState -> Hash160 -> IO Address
binfoHashAddress st h = withMetrics st (.binfoQhashtoaddress) (return (PubKeyAddress h))

-- | The address of a public key, if the network writes it.
binfoPubKeyAddress :: WebState -> PublicKey -> IO Address
binfoPubKeyAddress st pk =
  withMetrics st (.binfoQaddrpubkey) $ do
    let addr = pubKeyAddr pk
    maybe (raise st ThingNotFound) (const (return addr)) (addrToText st.net addr)

-- | The hash160 of a public key in hexadecimal, or its hash256.
binfoPubKeyHash :: WebState -> Text -> IO Text
binfoPubKeyHash st hex =
  withMetrics st (.binfoQhashpubkey) $ do
    addr <- case eitherToMaybe . decodeSerial =<< decodeHex hex of
      Nothing -> raise st $ UserError "Could not decode public key"
      Just pk -> return (pubKeyAddr pk)
    binfoAddressHash st addr

-- | The height of the block of the request, the fleet tip
-- ('requestBlock').
binfoBlockCount :: WebState -> Pinned -> () -> IO Word32
binfoBlockCount st p _ = withMetrics st (.binfoQgetblockcount) $ (.height) <$> requestBlock p

-- | The hash of the block of the request.
binfoLatestHash :: WebState -> Pinned -> () -> IO H.BlockHash
binfoLatestHash st p _ =
  withMetrics st (.binfoQlatesthash) $ H.headerHash . (.header) <$> requestBlock p

-- | The subsidy of the block after that of the request, in coins
-- ('Haskoin.Store.Common.nextSubsidy'): a tenth of that of a block of ten
-- minutes once the chain of the request has switched to blocks of one
-- minute, on Bitcoin Cash.
binfoSubsidy :: WebState -> Pinned -> () -> IO Double
binfoSubsidy st p _ =
  withMetrics st (.binfoQbcperblock) $ do
    b <- requestBlock p
    paid <- C.nextSubsidy st.net p.query b
    return ((/ (100 * 1000 * 1000)) (fromIntegral paid))
