{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}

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
    readTicker,
    readRates,
    timesBody,
    binfoUnspents,
    binfoHistory,
    binfoBlocksDay,
    binfoMultiAddr,
    binfoAddrs,
    binfoRawAddr,
    binfoReceived,
    binfoSent,
    binfoAddrBalance,
    binfoFirstSeen,
    binfoBalances,
    binfoBlocksAt,
    binfoLatest,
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
    dropWhileC,
    filterC,
    fuseBoth,
    headC,
    leftover,
    lift,
    mapC,
    runConduit,
    sinkList,
    takeC,
    yield,
    yieldMany,
    (.|),
  )
import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', readTVarIO, writeTVar)
import Control.Exception (throwIO)
import Control.Monad (forM_, unless, when, (>=>))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise qualified as P
import Data.Bytewise.Json (eitherDecode, encode)
import Data.Containers.ListUtils (nubOrd)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isNothing, listToMaybe, mapMaybe, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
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
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.BlockHead (BlockHead (..))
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
import Haskoin.Store.Web.BinfoParts (inParts)
import Haskoin.Store.Web.Paging (countLimit)
import Haskoin.Store.Web.Pieces (evenly, named, pieced)
import Haskoin.Store.Web.State
import Haskoin.Transaction
import Haskoin.Util
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (hContentType, hUserAgent, renderSimpleQuery)
import Numeric.Natural (Natural)
import Warpy (Part (..), Stream, stream, streamOf, streamUntil)

-- | Historical prices of the coin of the network in a currency at several times. Returns an empty list on failure.
--
-- The outcome is recorded in the history of @health@ of t'Pricing', for @\/health@.
getRates ::
  Logger ->
  Network n ->
  Pricing ->
  String ->
  Text ->
  [Word64] ->
  IO [BinfoRate]
getRates logger net pricing url currency times = do
  handleAny err $ do
    req <- priceRequest url
    r <- HTTP.httpLbs (post req) pricing.manager
    rates <- readJSON readRates r
    notePrice pricing.health (\f p -> PriceHealth {ticker = p.ticker, history = f p.history}) True
    return rates
  where
    err _ = do
      logWarn logger "Could not get historic prices"
      notePrice pricing.health (\f p -> PriceHealth {ticker = p.ticker, history = f p.history}) False
      return []
    post =
      addQuery [("base", T.encodeUtf8 (T.toUpper (T.pack net.name))), ("quote", T.encodeUtf8 currency)] . \req ->
        req
          { HTTP.method = "POST",
            HTTP.requestBody = HTTP.RequestBodyLBS (timesBody times),
            HTTP.requestHeaders = (hContentType, "application/json") : HTTP.requestHeaders req
          }

-- | The request for a URL of the price service. It names the program, keeps
-- no cookie, follows up to ten redirects, and fails with an exception on a
-- status other than 2xx.
priceRequest :: String -> IO HTTP.Request
priceRequest url = do
  req <- HTTP.parseUrlThrow url
  return req {HTTP.requestHeaders = (hUserAgent, "haskoin-store") : HTTP.requestHeaders req, HTTP.cookieJar = Nothing}

-- | Add parameters to the query string of a request.
addQuery :: [(ByteString, ByteString)] -> HTTP.Request -> HTTP.Request
addQuery params req = req {HTTP.queryString = query <> (if B.length query > 1 then "&" else "") <> added}
  where
    query = HTTP.queryString req
    added = renderSimpleQuery (B.null query) params

-- | The prices now, by currency, from the body of the price service.
readTicker :: BL.ByteString -> Either String (HashMap Text BinfoTicker)
readTicker = fmap (HashMap.fromList . Map.toList) . eitherDecode

-- | The prices of the past from the body of the price service.
readRates :: BL.ByteString -> Either String [BinfoRate]
readRates = eitherDecode

-- | The body of a request for the prices of the past: their times.
timesBody :: [Word64] -> BL.ByteString
timesBody = encode

-- | What a reader makes of the body of an answer, which must say that it is
-- JSON (a JSON content type).
readJSON :: (BL.ByteString -> Either String a) -> HTTP.Response BL.ByteString -> IO a
readJSON reader r
  | not json = throwIO . userError $ "content type of response is " <> show kind
  | otherwise = either (throwIO . userError) return (reader (HTTP.responseBody r))
  where
    kind = B.takeWhile (/= 59) . fromMaybe "unknown" $ lookup hContentType (HTTP.responseHeaders r)
    json =
      "application/json" `B.isPrefixOf` kind
        || ("application/" `B.isPrefixOf` kind && "+json" `B.isSuffixOf` kind)

-- | Update the prices of the coin of the network every @tickerRefresh@, for
-- BTC and BCH only, and record the outcome of each request in the ticker
-- of @health@ of t'Pricing', for @\/health@.
price ::
  Logger ->
  Network n ->
  Pricing ->
  String ->
  TVar (HashMap Text BinfoTicker) ->
  IO ()
price logger net pricing url v = forM_ purl $ \u -> loopForever $ do
  let err e = do
        logWarn logger $ "Could not get prices: " <> T.pack (show e)
        noted False
  handleAny err $ do
    req <- priceRequest u
    atomically . writeTVar v =<< readJSON readTicker =<< HTTP.httpLbs req pricing.manager
    noted True
  threadDelay tickerRefresh
  where
    noted = notePrice pricing.health (\f p -> PriceHealth {ticker = f p.ticker, history = p.history})
    purl = case code of
      Nothing -> Nothing
      Just x -> Just (url <> "?base=" <> x)
      where
        code
          | net.name == btc.name = Just "btc"
          | net.name == bch.name = Just "bch"
          | otherwise = Nothing

-- | The microseconds between two requests for the current prices
-- ('Haskoin.Store.Web.Binfo.price'), 90 seconds.
tickerRefresh :: Int
tickerRefresh = 90 * 1000 * 1000

-- | Record the outcome of a request to a part of the price service, now
-- ('priceOutcome').
notePrice ::
  TVar PriceHealth ->
  ((PriceService -> PriceService) -> PriceHealth -> PriceHealth) ->
  Bool ->
  IO ()
notePrice v part ok = do
  now <- round <$> getPOSIXTime
  atomically (modifyTVar' v (part (priceOutcome now ok)))

-- | Currency symbol of the coin of a network, in the Blockchain.info format.
netBinfoSymbol :: Network n -> BinfoSymbol
netBinfoSymbol net
  | net.name == btc.name =
      BinfoSymbol
        { code = "BTC",
          symbol = "BTC",
          name = "Bitcoin",
          conversion = 100 * 1000 * 1000,
          after = True,
          local = False
        }
  | net.name == bch.name =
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
checkWallet :: WebState n -> Api.BinfoActive n -> IO ()
checkWallet st w = checkNamed st "addresses" (length w.active + length w.activeP2SH + length w.activeBech32)

-- | The xpubs and addresses of a wallet of Blockchain.info. Xpubs in each
-- parameter derive legacy, nested SegWit and native SegWit addresses.
activeSets :: WebState n -> Api.BinfoActive n -> (HashSet XPubSpec, HashSet (Address n))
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
-- only those with as many confirmations as asked. From the join of unspent
-- outputs of its keys and loose addresses ('walletCoins').
binfoUnspents ::
  WebState n ->
  Pinned n ->
  Api.BinfoUnspentRequest n ->
  IO (Stream (Part (BinfoUnspents n) (BinfoUnspent n)))
binfoUnspents st p r =
  do
    checkWallet st r.wallet
    let (xspecs, addrs) = activeSets st r.wallet
        keys = HashSet.toList xspecs
        numtxid = not r.txidIndex
        limit = saturate (min 1000 r.limit)
        min_conf = saturate r.confirmations
    mapM_ derivableOr400 keys
    -- the confirmations are counted at the block of the request
    height <- requestHeight p
    let mn u = min_conf > u.confirmations
    coins <- p.query.walletCoins keys (HashSet.toList addrs)
    Pages us more <-
      conduitPages
        100
        ( coins
            .| pickOrigins addrs
            .| mapC (binfoUnspent numtxid height keys)
            .| (dropWhileC mn >> takeC limit)
        )
        return
    let bare = BinfoUnspents []
        first = Opens bare : map Inside us
    return $ case more of
      [] -> streamOf first
      _ -> streamUntil (return (Just first) : map (fmap (fmap (map Inside))) more)

-- | The origin that @unspent@ gives an output of an address that is both
-- loose in the wallet and of one of its keys, as master gives it: master
-- merged a stream for each key and one for each loose address, and of two
-- equal outputs gave the one of the stream that it had read first. That is
-- the key's for the first output of the key; the address's for an output
-- whose output before it in the key is of another address; and else the
-- other one than for that output before it.
pickOrigins :: HashSet (Address n) -> ConduitT (Origin, Unspent n) (Origin, Unspent n) IO ()
pickOrigins loose = go HashMap.empty
  where
    go before =
      await >>= \case
        Nothing -> return ()
        Just (o@(OfKey ki _ _), u) -> do
          let both = maybe False (`HashSet.member` loose) u.address
              ofKey = case HashMap.lookup ki before of
                Nothing -> True
                Just (a, k) -> a == u.address && not k
              pick = not both || ofKey
          yield (if pick then o else Loose, u)
          go (HashMap.insert ki (u.address, both && pick) before)
        Just x -> yield x >> go before

-- | An unspent output of a wallet in the Blockchain.info format, with its
-- confirmations at a height, and the path of its address if a key of the
-- wallet has it.
binfoUnspent :: Bool -> H.BlockHeight -> [XPubSpec] -> (Origin, Unspent n) -> BinfoUnspent n
binfoUnspent numtxid height keys (o, u) =
  BinfoUnspent
    { txid = u.outpoint.hash,
      index = u.outpoint.index,
      script = u.script,
      value = u.value,
      confirmations = fromIntegral conf,
      txidx = encodeBinfoTxId numtxid u.outpoint.hash,
      xpub = bookEntry keys o
    }
  where
    conf = case u.block of
      MemRef _ -> 0
      -- the unspent outputs and the view are both of the block of the
      -- request: an output above it is a fault of the store
      BlockRef h _
        | h > height ->
            error $
              "An unspent output of block "
                <> show h
                <> " is above the block of the request, "
                <> show height
        | otherwise -> height - h + 1

-- | The entry of the address book of Blockchain.info for an address of a
-- wallet: the path in its key, or 'Nothing' for a loose address.
bookEntry :: [XPubSpec] -> Origin -> Maybe (BinfoXPubPath n)
bookEntry _ Loose = Nothing
bookEntry keys (OfKey ki c i) = case drop ki keys of
  x : _ -> BinfoXPubPath x.key <$> toSoft (listToPath [c, i])
  [] -> error ("A member of a key that the wallet does not have: " <> show ki)

-- | Run an action that gives its result to a continuation of @IO ()@, such
-- as 'walletJoin', and return that result.
withResult :: ((a -> IO ()) -> IO ()) -> (a -> IO b) -> IO b
withResult run f = do
  v <- newIORef Nothing
  run (f >=> writeIORef v . Just)
  readIORef v >>= \case
    Just b -> return b
    Nothing -> throwIO (userError "A read of a wallet that did not run its action")

-- | How the transactions of a wallet are shown, as Blockchain.info.
data TxView (n :: Net) = TxView
  { -- | the keys of the join, in its order
    keys :: ![XPubSpec],
    -- | the loose addresses of the wallet, which the address book has with
    -- the addresses of its keys; a member of the join that is neither is
    -- shown, and not in the book
    loose :: !(HashSet (Address n)),
    -- | the members shown: a transaction is listed if it touches one, and
    -- the running balance is theirs
    shown :: Touch n -> Bool,
    -- | an address of the book that no transaction touches unless it
    -- touches a member of the book, if the book has any: the book of a
    -- transaction is never empty when that of the wallet is not
    -- ('toBinfoTx' leaves out the balance of a transaction without a book
    -- and with a balance of 0)
    spare :: !(Maybe (Address n)),
    numtxid :: !Bool,
    prune :: !Bool,
    filter :: !BinfoFilter,
    offset :: !Int,
    count :: !Int,
    -- | the balance of the members shown, before the newest transaction
    balance :: !Int64,
    -- | whether every member of the join is shown: then the chain of a
    -- wallet of one key can be passed over by whole ranges
    whole :: !Bool
  }

-- | The touches of a transaction, one for each address, those of a key
-- first.
touchesOf :: Group n -> HashMap (Address n) (Touch n)
touchesOf g = HashMap.fromListWith keyFirst [(t.address, t) | t <- g.touches]
  where
    keyFirst a b = case a.origin of
      OfKey {} -> a
      Loose -> b

-- | What a transaction moves at some touches.
moved :: [Touch n] -> Int64
moved ts = sum [fromIntegral t.paid - fromIntegral t.spent | t <- ts]

-- | The transactions of a wallet in the Blockchain.info format, newest
-- first, with the running balance of the members shown after each, those
-- that pass the filter after the offset; from the join ('walletJoin'). A
-- transaction is read only to be shown, or for its fee when the filter
-- needs it: the offset passes over the others by what they move. A wallet
-- of one key, all shown, passes over whole ranges of its chain after the
-- pool, by what they count for the filter and what they move (@past@ of
-- t'WalletJoin'), when it has an offset or a filter other than all.
--
-- The answer is how many transactions the list has, and its pages, read as
-- they are sent, from the request's view. Those of the pool come first and
-- are read before the answer begins, all of them: one that is not found is
-- neither in the list nor in its count.
binfoTxs :: (KnownNetwork n) => StoreRead n -> TxView n -> WalletJoin n -> IO (Int, [IO [BinfoTx n]])
binfoTxs q v w = do
  (pool, chained) <- span (inPool . fst) <$> binfoPicked bodies v w
  shown <- bodies (map fst pool)
  let pooled = [made x t | x@(g, _) <- pool, Just t <- [lookupBody g shown]]
      pages = map snd (pieced txSizes (\xs -> zipWith made xs <$> bodiesThere (map fst xs)) chained)
  return (length pooled + length chained, [return pooled | not (null pooled)] <> pages)
  where
    made (g, bb) = toBinfoTx v.numtxid (addressBook v g) v.prune bb
    -- the bodies of some groups, by the place of each in the join
    bodies [] = return HashMap.empty
    bodies gs = do
      ts <- found gs
      return (HashMap.fromList [(groupKey g, t) | (g, Just t) <- zip gs ts])
    found gs = w.refs gs >>= C.getTransactions q . map (.txid)
    bodiesThere gs = do
      ts <- found gs
      when (any isNothing ts) $
        throwIO (userError "A wallet names a transaction that its view lacks")
      return (catMaybes ts)

-- | The transactions that 'binfoTxs' lists, each with the balance before
-- it, found with a function that reads the bodies of some.
binfoPicked ::
  forall n.
  ([Group n] -> IO (HashMap (Either (UnixTime, TxHash) Word64) (Transaction n))) ->
  TxView n ->
  WalletJoin n ->
  IO [(Group n, Int64)]
binfoPicked bodies v w = case (w.past, counter) of
  (Just past, Just by)
    | v.whole && (v.offset > 0 || v.filter /= BinfoFilterAll) ->
        runConduit (w.groups .| skipping past by)
  _ -> snd <$> listed w.groups v.balance v.offset v.count
  where
    shownC = filterC (any v.shown . (.touches))
    -- the transactions of the groups of a stream that are shown and pass
    -- the filter after the offset, and the state at its end, 'Nothing' if
    -- the list is full
    listed src b left n = runConduit (src .| shownC .| fuseBoth (loop b left n) sinkList)
    -- the groups of the pool first, then those of the chain, passed over
    -- by whole ranges or read from the join if the ranges cannot say
    skipping past by = do
      pool <- poolGroups
      (state, pooled) <- lift (listed (yieldMany pool) v.balance v.offset v.count)
      case state of
        Nothing -> return pooled
        Just (b, left, n) -> do
          let counts = v.filter `notElem` [BinfoFilterAll, BinfoFilterConfirmed]
              rest = snd <$> (shownC .| fuseBoth (loop b left n) sinkList)
          -- with nothing left to pass over, a filter that every
          -- transaction passes reads from the newest
          chained <-
            if left == 0 && not counts
              then rest
              else
                lift (withResult (past by (fromIntegral left)) (traverse (afterSkip b n))) >>= \case
                  Just txs -> return txs
                  Nothing -> rest
          return (pooled <> chained)
    afterSkip b n sk = snd <$> listed sk.groups (b - sk.net) (fromIntegral sk.left) n
    poolGroups =
      await >>= \case
        Just g | inPool g -> (g :) <$> poolGroups
        Just g -> leftover g >> return []
        Nothing -> return []
    -- what a range counts for the filter, 'Nothing' for one that must be
    -- read; 'Nothing' for a filter that ranges do not count
    counter :: Maybe (Counted -> Maybe Word64)
    counter = case v.filter of
      BinfoFilterAll -> Just (Just . fromIntegral . (.distinct))
      BinfoFilterConfirmed -> Just (Just . fromIntegral . (.distinct))
      BinfoFilterReceived -> Just (decided (.received))
      BinfoFilterSent -> Just (decided (.sent))
      BinfoFilterMoved -> Just (decided (\c -> c.distinct - c.received - c.sent))
      BinfoFilterMempool -> Nothing
    decided f c = if c.unknown == 0 then Just (fromIntegral (f c)) else Nothing
    page = max 16 (min 1000 (v.offset + v.count))
    result = moved . bookOf v
    change g = moved (filter v.shown (HashMap.elems (touchesOf g)))
    feeFilter = v.filter `elem` [BinfoFilterSent, BinfoFilterReceived, BinfoFilterMoved]
    -- a filter that passes a transaction of this result, the fee aside: a
    -- result above 0 is above 0 with any fee
    needsFee g = feeFilter && result g <= 0
    loop b left n
      | n <= 0 = return Nothing
      | otherwise = do
          gs <- takeC page .| sinkList
          if null gs
            then return (Just (b, left, n))
            else do
              fees <- lift (bodies [g | g <- gs, needsFee g])
              let (b', left', picked, stop) = walk b left n (zip gs (map (`lookupBody` fees) gs))
              mapM_ yield picked
              if stop then return Nothing else loop b' left' (n - length picked)
    -- the groups of a chunk that pass the filter after the offset, each with
    -- the balance before it, and whether the list ends in the chunk
    walk b left n [] = (b, left, [], n <= 0)
    walk b left n ((g, body) : rest)
      | n <= 0 = (b, left, [], True)
      | needsFee g && isNothing body = walk b left n rest
      | otherwise = case passes g body of
          Nothing -> (b, left, [], True)
          Just ok ->
            let b' = b - change g
             in if
                  | ok && left > 0 -> walk b' (left - 1) n rest
                  | ok ->
                      let (b'', s'', ps, stop) = walk b' left (n - 1) rest
                       in (b'', s'', (g, b) : ps, stop)
                  | otherwise -> walk b' left n rest
    -- whether a transaction passes the filter, 'Nothing' to end the list
    passes g body =
      let fee = maybe 0 (\t -> fromIntegral t.fee.get) body
          r = result g + fee
          inChain = case g.at of
            ChainAt _ -> True
            PoolAt _ _ -> False
       in case v.filter of
            BinfoFilterAll -> Just True
            BinfoFilterSent -> Just (0 > r)
            BinfoFilterReceived -> Just (r > 0)
            BinfoFilterMoved -> Just (r == 0)
            BinfoFilterConfirmed -> Just inChain
            BinfoFilterMempool -> if inChain then Nothing else Just True

-- | The body of a group, of those read.
lookupBody :: Group n -> HashMap (Either (UnixTime, TxHash) Word64) a -> Maybe a
lookupBody g = HashMap.lookup (groupKey g)

-- | Whether a group is of the pool.
inPool :: Group n -> Bool
inPool g = case g.at of
  PoolAt _ _ -> True
  ChainAt _ -> False

-- | The touches of a transaction that are of the wallet.
bookOf :: TxView n -> Group n -> [Touch n]
bookOf v g = filter inBook (HashMap.elems (touchesOf g))
  where
    inBook t = case t.origin of
      OfKey {} -> True
      Loose -> t.address `HashSet.member` v.loose

-- | The address book of a transaction shown.
addressBook :: TxView n -> Group n -> HashMap (Address n) (Maybe (BinfoXPubPath n))
addressBook v g = case v.spare of
  Just a | HashMap.null m -> HashMap.singleton a Nothing
  _ -> m
  where
    m = HashMap.fromList [(t.address, bookEntry v.keys t.origin) | t <- bookOf v g]

-- | Where a group is in its join, to find it again.
groupKey :: Group n -> Either (UnixTime, TxHash) Word64
groupKey g = case g.at of
  PoolAt t h -> Left (t, h)
  ChainAt n -> Right n

-- | The history of a wallet, as Blockchain.info: what each of its
-- transactions between two days moved, with the price of the day. The
-- answer holds every transaction of the range, so a range of more
-- transactions than 'maxFullItemCount' is refused ('checkNamed'), once
-- one more than that is known, before the body of any transaction is read.
-- The prices are asked for once, by the times of the blocks; the bodies are
-- then read in pieces, as they are sent.
-- The range is of whole days, @start@ to the end of @end@; one outside the
-- chain has no transaction.
binfoHistory ::
  (KnownNetwork n) =>
  Pricing ->
  WebState n ->
  Pinned n ->
  Api.BinfoHistoryRequest n ->
  IO (Stream BinfoHistory)
binfoHistory pricing st p r = do
  checkWallet st r.wallet
  let (xspecs, addrs) = activeSets st r.wallet
  (startM, endM) <- get_dates
  (code, price') <- priceOf st r.currency
  let keys = HashSet.toList xspecs
  mapM_ derivableOr400 keys
  let cur = price'.fifteen
      capped = takeC (fromIntegral st.limits.maxFullItemCount + 1)
      -- the addresses of the wallet that a transaction touches: those of
      -- its keys and its loose addresses
      book g = HashSet.fromList [t.address | t <- g.touches, inWallet t]
      inWallet t = case t.origin of
        OfKey {} -> True
        Loose -> t.address `HashSet.member` addrs
  txs <- case (startM, endM) of
    (Just first, Just final) -> do
      let loose = HashSet.toList addrs
          range = p.query.walletJoin keys loose (Just (AtBlock final.height)) (Just first.height)
      withResult (range 16) $ \w -> do
        gs <- runConduit (w.groups .| capped .| sinkList)
        checkNamed st "transactions" (length gs)
        zip (map book gs) <$> w.refs gs
    -- a range that ends before the first block or begins after the
    -- last has no transaction
    _ -> return []
  -- the time of a transaction of the chain is that of its block
  blockTimes <-
    Map.fromList
      <$> mapM
        (\x -> (x,) . fromIntegral <$> p.query.getBlockTime x)
        (nubOrd [x | (_, TxRef {block = BlockRef x _}) <- txs])
  let timeOf ref = case ref.block of
        BlockRef x _ -> blockTimes Map.! x
        MemRef t -> t
  let net = st.net
  let url = st.priceHistoryURL
  let logger = st.logger
  rates <- map (.price) <$> getRates logger net pricing url code (map (timeOf . snd) txs)
  named txSizes (moves cur) (zip txs (rates <> repeat 0.0))
  where
    moves cur piece = do
      found <- C.getTransactions p.query [ref.txid | ((_, ref), _) <- piece]
      when (any isNothing found) $
        throwIO (userError "A wallet names a transaction that its view lacks")
      return [convert cur addrs tx rate | (((addrs, _), rate), Just tx) <- zip piece found]
    convert cur addrs tx rate =
      let ins = tx.inputs
          outs = tx.outputs
          fins = filter (input_addr addrs) ins
          fouts = filter (output_addr addrs) outs
          vin = fromIntegral . sum $ map (.value.get) fins
          vout = fromIntegral . sum $ map (.value.get) fouts
          fee = tx.fee.get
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
      startM <- C.blockAtOrAfter (coinbaseOnly True p.query) start
      endM <- C.blockAtOrBefore (coinbaseOnly True p.query) end
      return (startM, endM)
    -- the codec of the day reads none before 1970
    secondsOf :: Text -> Day -> IO Word64
    secondsOf name d
      | t < 0 || t > toInteger (maxBound :: Word64) =
          throwIO (invalidParam name (T.pack (formatTime defaultTimeLocale "%d-%m-%Y" d)))
      | otherwise = return (fromInteger t)
      where
        t = floor (utcTimeToPOSIXSeconds (UTCTime d 0)) :: Integer

-- | The price of the currency asked for, if one is, or of the default one.
priceOf :: WebState n -> Maybe Text -> IO (Text, BinfoTicker)
priceOf st asked = do
  prices <- readTVarIO st.ticker
  let known c
        | HashMap.null prices = Just (c, defaultBinfoTicker)
        | otherwise = (c,) <$> HashMap.lookup c prices
  case asked of
    Nothing -> return ("USD", fromMaybe defaultBinfoTicker (HashMap.lookup "USD" prices))
    Just t -> maybe (throwIO (invalidParam "currency" t)) return (known (T.toUpper t))

-- | The blocks of the day before a time in milliseconds, as
-- Blockchain.info, read as they are sent.
binfoBlocksDay :: WebState n -> Pinned n -> Api.BinfoBlocksDayRequest -> IO (Stream BinfoBlockInfo)
binfoBlocksDay _ p r = do
  let t = min h (r.milliseconds `div` 1000)
  m <- C.blockAtOrBefore blocks t
  heights <- maybe (return []) (\b -> since (t - 24 * 3600) b.height) m
  named (evenly 64) infos heights
  where
    blocks = coinbaseOnly True p.query
    h = fromIntegral (maxBound :: H.Timestamp)
    -- the heights down from one, to the first block that is not after the
    -- time: the times of the blocks are in memory
    since t height = do
      time <- p.query.getBlockTime height
      if time <= fromIntegral t
        then return []
        else (height :) <$> if height == 0 then return [] else since t (height - 1)
    infos hs = map toBinfoBlockInfo . catMaybes <$> (mainHashes p.query hs >>= blocks.getBlocks)

-- | The balances and transactions of a wallet, as Blockchain.info.
binfoMultiAddr ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  Api.BinfoMultiAddrRequest n ->
  IO (Stream (Part (BinfoMultiAddr n) (BinfoAddrForm, BinfoTx n)))
binfoMultiAddr st p r =
  do
    checkWallet st r.wallet
    -- the part to show may name others than the wallet, which are read too
    checkNamed st "onlyShow" (length r.onlyShow)
    let (addrs, saddrs, sxpubs, xspecs) = get_addrs
        keys = HashSet.toList xspecs
        -- the addresses shown that are not of the wallet: their
        -- transactions are listed, but they are not in the book
        extra = HashSet.toList (saddrs `HashSet.difference` addrs)
        numtxid = not r.txidIndex
        cashaddr = r.cashAddr
        prune = not (r.noCompact || r.noCompactOld)
    mapM_ derivableOr400 keys
    local' <- uncurry binfoTickerToSymbol <$> priceOf st r.currency
    offset <- fromIntegral <$> checkOffset st r.offset
    let n = binfoCount st r.count
    allBals <- get_abals (HashSet.toList addrs)
    let hint = fromIntegral (offset + n)
    withResult (p.query.walletJoin keys (HashSet.toList addrs <> extra) Nothing Nothing hint) $ \w -> do
      let totals = HashMap.fromList (zip keys w.totals)
          -- the loose addresses that a key has and uses are its own
          used a b = HashMap.member a w.owned && not (nullBalance b)
          abals = HashMap.filterWithKey (\a b -> not (used a b)) allBals
          sabals = HashMap.filterWithKey (\a _ -> a `HashSet.member` saddrs) abals
          shownKey x = x.key `HashSet.member` sxpubs
          stotals = HashMap.filterWithKey (\x _ -> shownKey x) totals
          sbal = compute_bal sabals stotals
          bal = compute_bal abals totals
          spare =
            listToMaybe (HashSet.toList addrs)
              <|> listToMaybe [a | (x, t) <- HashMap.toList totals, t.txs > 0, Just a <- [someAddress x t]]
          shown t =
            t.address `HashSet.member` saddrs || case t.origin of
              OfKey ki _ _ -> maybe False shownKey (listToMaybe (drop ki keys))
              Loose -> False
          view =
            TxView
              { keys,
                loose = addrs,
                shown,
                spare,
                numtxid,
                prune,
                filter = r.filter,
                offset,
                count = n,
                balance = fromIntegral sbal,
                whole = case keys of
                  [x] -> shownKey x && HashSet.null addrs && null extra
                  _ -> False
              }
      (listed, pages) <- binfoTxs p.query view w
      -- n_tx and n_tx_filtered of the wallet are the number of transactions
      -- in this answer
      let ntx = fromIntegral listed
          nfiltered = ntx
      let net = st.net
      best <- get_best_block
      let baddrs = binfoAddrs sabals stotals
          abaddrs = binfoAddrs abals totals
          recv = sum $ map (.received.get) abaddrs
          sent' = sum $ map (.sent.get) abaddrs
          wallet =
            BinfoWallet
              { balance = Satoshi bal,
                txs = ntx,
                filtered = nfiltered,
                received = Satoshi recv,
                sent = Satoshi sent'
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
          bare =
            BinfoMultiAddr
              { addresses = baddrs,
                wallet = wallet,
                txs = [],
                info = info,
                recommendFee = True,
                cashAddr = cashaddr
              }
      inParts bare (map (fmap (map (binfoAddrForm cashaddr,))) pages)
  where
    get_best_block =
      p.query.getBestBlock >>= \case
        Nothing -> throwIO ThingNotFound
        Just bh ->
          p.query.getBlockHead bh >>= \case
            Nothing -> throwIO ThingNotFound
            Just b -> return b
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
       in (addrs, saddrs, sxpubs, xspecs)
    get_abals =
      let f b = (b.address, b)
          g = HashMap.fromList . map f
       in fmap g . p.query.getBalances
    compute_bal abals totals =
      sum [b.confirmed.get + b.unconfirmed.get | b <- HashMap.elems abals]
        + sum [t.summary.confirmed.get + t.summary.unconfirmed.get | t <- HashMap.elems totals]
    -- an address of a key that it uses: the last of a chain
    someAddress x t =
      let at c i = childKey x.key c >>= (`childKey` i) >>= deriveFunction st.net x.deriv
       in case (t.lastExternal, t.lastChange) of
            (Just i, _) -> at 0 i
            (_, Just i) -> at 1 i
            _ -> Nothing

-- | The balances of the addresses and keys of a wallet, as Blockchain.info
-- writes them in @multiaddr@: those of the keys from their totals, the
-- received and the account index of the external chain, the change index
-- of the other, each the next index after the last used, 0 if none is.
-- The addresses of no key come after the keys, in the order of their bytes.
binfoAddrs :: (KnownNetwork n) => HashMap (Address n) (Balance n) -> HashMap XPubSpec KeyTotals -> [BinfoBalance n]
binfoAddrs abals totals = map (uncurry keyBal) (HashMap.toList totals) <> map (addrBal . snd) loose
  where
    -- in the order of the bytes of the addresses, as the database writes
    -- them: the order of a hash map changes with the hash of an address
    loose = sortOn (P.encode . fst) (HashMap.toList abals)
    keyBal x t =
      let bal = t.summary.confirmed.get + t.summary.unconfirmed.get
          received = t.summary.received.get
       in BinfoXPubBalance
            { xpub = x.key,
              txs = t.txs,
              received = Satoshi received,
              sent = Satoshi (if bal <= received then received - bal else 0),
              balance = Satoshi bal,
              external = maybe 0 (+ 1) t.lastExternal,
              change = maybe 0 (+ 1) t.lastChange
            }
    addrBal Balance {confirmed = conf, ..} =
      let sent = Satoshi (if received.get >= balance.get then received.get - balance.get else 0)
          balance = Satoshi (conf.get + unconfirmed.get)
       in BinfoAddrBalance {..}

-- | The count of items asked for of Blockchain.info, if one is, within the
-- limits of the server.
binfoCount :: WebState n -> Maybe Natural -> Int
binfoCount st i =
  let limits = st.limits
   in fromIntegral (countLimit limits.maxFullItemCount limits.defItemCount i)

-- | The balance and transactions of an address or of an extended key, as
-- Blockchain.info.
binfoRawAddr ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  Api.BinfoRawAddrRequest n ->
  IO (Stream (Part (BinfoRawAddr n) (BinfoTx n)))
binfoRawAddr st p r =
  case r.address of
    BinfoAddr addr -> do_addr addr
    BinfoXpub xpub -> do_xpub xpub
  where
    numtxid = not r.txidIndex
    n = binfoCount st r.limit
    do_xpub xpub = do
      let xspec = XPubSpec xpub r.derive
      off <- fromIntegral <$> checkOffset st r.offset
      derivableOr400 xspec
      (summary, ntx) <- p.query.xPubTotals xspec
      checkDerive st p xspec (ntx > 0)
      let amnt = summary.confirmed.get + summary.unconfirmed.get
          view = rawView off [xspec] HashSet.empty (const True) (fromIntegral amnt)
      let hint = fromIntegral (off + n)
      (_, pages) <- withResult (p.query.walletJoin [xspec] [] Nothing Nothing hint) (binfoTxs p.query view)
      -- n_tx is the sum of the counts of the xpub's addresses, not the
      -- number on this page: a transaction counts once for each of the
      -- xpub's addresses that it touches ('xPubTxCount')
      let ra =
            BinfoRawAddr
              { address = BinfoXpub xpub,
                balance = Satoshi amnt,
                ntx = ntx,
                utxo = summary.utxo,
                received = summary.received,
                sent = fromIntegral summary.received.get - fromIntegral amnt,
                txs = []
              }
      inParts ra pages
    do_addr addr = do
      off <- fromIntegral <$> checkOffset st r.offset
      bal <- fromMaybe (zeroBalance addr) <$> p.query.getBalance addr
      let balance = Satoshi (bal.confirmed.get + bal.unconfirmed.get)
          view = rawView off [] (HashSet.singleton addr) (const True) (fromIntegral balance.get)
      (_, pages) <-
        withResult
          (p.query.walletJoin [] [addr] Nothing Nothing (fromIntegral (off + n)))
          (binfoTxs p.query view)
      let ra =
            BinfoRawAddr
              { address = BinfoAddr addr,
                balance,
                ntx = bal.txs,
                utxo = bal.utxo,
                received = bal.received,
                sent = fromIntegral bal.received.get - fromIntegral balance.get,
                txs = []
              }
      inParts ra pages
    rawView off keys loose shown balance =
      TxView
        { keys,
          loose,
          shown,
          spare = Nothing,
          numtxid,
          prune = False,
          filter = BinfoFilterAll,
          offset = off,
          count = n,
          balance,
          whole = True
        }

-- | What an address received.
binfoReceived :: WebState n -> Pinned n -> Address n -> IO Word64
binfoReceived st p a =
  withMetrics st (.binfoQgetreceivedbyaddress) $ do
    b <- fromMaybe (zeroBalance a) <$> p.query.getBalance a
    return b.received.get

-- | What an address sent.
binfoSent :: WebState n -> Pinned n -> Address n -> IO Word64
binfoSent st p a =
  withMetrics st (.binfoQgetsentbyaddress) $ do
    b <- fromMaybe (zeroBalance a) <$> p.query.getBalance a
    return (b.received.get - b.confirmed.get - b.unconfirmed.get)

-- | The balance of an address.
binfoAddrBalance :: WebState n -> Pinned n -> Address n -> IO Word64
binfoAddrBalance st p a =
  withMetrics st (.binfoQaddressbalance) $ do
    b <- fromMaybe (zeroBalance a) <$> p.query.getBalance a
    return (b.confirmed.get + b.unconfirmed.get)

-- | The time of the first block with a transaction of an address, 0 if none.
binfoFirstSeen :: WebState n -> Pinned n -> Address n -> IO H.Timestamp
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
              <> T.pack (show h)
              <> " for block "
              <> H.blockHashToHex (H.headerHash bb.header)
              <> T.pack why
          error ("Block ancestor retrieval error" <> why)
    hasone a h = do
      let l = Limits 1 0 (Just (AtBlock h))
      not . null <$> p.query.getAddressTxs a l

-- | The short balances of the addresses and xpubs of a wallet, as
-- Blockchain.info, by their text.
binfoBalances ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  Api.BinfoBalanceRequest n ->
  IO (HashMap Text BinfoShortBal)
binfoBalances st p r =
  withMetrics st (.binfoBalance) $ do
    checkWallet st r.wallet
    let (xspecs, addrs) = activeSets st r.wallet
        cashaddr = r.cashAddr
    let net = st.net
    abals <- catMaybes <$> mapM (getabal cashaddr) (HashSet.toList addrs)
    mapM_ derivableOr400 xspecs
    xbals <- mapM (getxbal net) (HashSet.toList xspecs)
    return (HashMap.fromList (abals <> xbals))
  where
    shorten bal =
      BinfoShortBal
        { final = Satoshi (bal.confirmed.get + bal.unconfirmed.get),
          ntx = bal.txs,
          received = bal.received
        }
    -- on Bitcoin Cash without @cashaddr@, the legacy form of Base58, as
    -- Blockchain.info writes it; an address with no such form (a P2SH32 or
    -- a token-aware address) is left out, as in @\/blockchain\/multiaddr@
    getabal cashaddr a =
      case binfoAddressText (binfoAddrForm cashaddr) a of
        Nothing -> return Nothing
        Just a' ->
          p.query.getBalance a >>= \case
            Nothing -> return $ Just (a', shorten (zeroBalance a))
            Just b -> return $ Just (a', shorten b)
    -- from the totals of the key: its summary has what its external
    -- chain received
    getxbal net xpub = do
      (summary, ntx) <- p.query.xPubTotals xpub
      let sbl =
            BinfoShortBal
              { final = Satoshi (summary.confirmed.get + summary.unconfirmed.get),
                ntx,
                received = summary.received
              }
      return (xPubExport net xpub.key, sbl)

-- | The blocks at a height, as Blockchain.info, each in parts
-- (@binfoBlockPages@): the answer of @\/blockchain\/block-height@, which
-- warpy writes inside @{"blocks":[…]}@.
binfoBlocksAt :: WebState n -> Pinned n -> Api.BinfoBlockHeightRequest -> IO (Stream (Part (BinfoBlock n) (BinfoTx n)))
binfoBlocksAt _ p r = do
  hs <- case r.height of
    BinfoHeightAt h -> p.query.getBlocksAtHeight h
    BinfoHeightPast d -> heightPast d
  bs <- catMaybes <$> mapM p.query.getBlockHead hs
  stream . concat <$> mapM (binfoBlockPages p (not r.txidIndex)) bs

-- | The pages of a block as Blockchain.info, as warpy writes a block in
-- parts (haskoin-core's @binfoBlockForm@): first the block without its
-- transactions, then pages of them, each read as
-- 'Haskoin.Store.Web.Transactions.handleTxsBlock' says, a page at a time.
-- warpy encodes each page in the thread that reads it, so pages are
-- encoded on as many cores as are read at once.
--
-- Every page has the transactions that it was cut for: a page without one
-- of them is a fault, raised, never a block with fewer transactions than
-- its count.
binfoBlockPages :: Pinned n -> Bool -> BlockHead -> IO [IO [Part (BinfoBlock n) (BinfoTx n)]]
binfoBlockPages p numtxid b = do
  nhs <- fmap catMaybes $ p.query.getBlocksAtHeight (b.height + 1) >>= mapM (p.query.getBlockHead)
  txs <- p.query.getBlockTransactions pieceSize b
  let h x = H.headerHash x.header
      nxt = [h n | n <- nhs, n.header.prev == h b]
      -- the block without its transactions
      bare =
        BinfoBlock
          { hash = h b,
            version = b.header.version,
            prev = b.header.prev,
            merkle = b.header.merkle,
            timestamp = b.header.timestamp,
            bits = b.header.bits,
            next = nxt,
            fee = Satoshi b.fee,
            nonce = b.header.nonce,
            ntx = fromIntegral b.count,
            size = b.size,
            index = b.height,
            main = b.main,
            height = b.height,
            weight = b.weight,
            txs = []
          }
      page (n, part) = do
        items <- part
        when (length items /= n) . throwIO . userError $
          "The block " <> T.unpack (H.blockHashToHex (h b)) <> " lacks some of its transactions"
        return (map (Inside . toBinfoTxSimple numtxid) items)
  return (return [Opens bare] : map page txs)

-- | The best block, as Blockchain.info.
binfoLatest :: WebState n -> Pinned n -> Api.BinfoLatestRequest -> IO BinfoHeader
binfoLatest st p r =
  withMetrics st (.binfoBlockLatest) $ do
    let numtxid = not r.txidIndex
    b <- keptBest st.best p
    return
      BinfoHeader
        { hash = H.headerHash b.header,
          timestamp = b.header.timestamp,
          index = b.height,
          height = b.height,
          txids = map (encodeBinfoTxId numtxid) b.txs
        }

-- | A block, as Blockchain.info in parts (@binfoBlockPages@), or with
-- @format=hex@ the slices of its bytes ('rawBlock'), which warpy writes in
-- hexadecimal.
binfoBlockOf ::
  WebState n ->
  Pinned n ->
  Api.BinfoBlockRequest ->
  IO (Either (Stream (Part (BinfoBlock n) (BinfoTx n))) (Stream ByteString))
binfoBlockOf _ p r = do
  bh <- case r.block of
    BinfoBlockHash bh -> return bh
    BinfoBlockIndex i -> p.query.getBlocksAtHeight i >>= maybe (throwIO ThingNotFound) return . listToMaybe
    BinfoBlockPast d -> heightPast d
  b <- maybe (throwIO ThingNotFound) return =<< p.query.getBlockHead bh
  if r.hex
    then Right . stream <$> rawBlock p.query b
    else Left . stream <$> binfoBlockPages p (not r.txidIndex) b

-- | Transaction by hash or short number. Fails with 'TxIndexConflict' if a short number matches several.
getBinfoTx ::
  (KnownNetwork n) =>
  Pinned n ->
  BinfoTxId ->
  IO (Either Except (Transaction n))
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
binfoTx :: (KnownNetwork n) => WebState n -> Pinned n -> Api.BinfoTxRequest -> IO (Either (BinfoTx n) (Tx n))
binfoTx st p r =
  withMetrics st (.binfoTxRaw) $ do
    tx <- getBinfoTx p r.txid >>= either (throwIO) return
    if r.hex
      then
        p.query.getManyTxBytes [tx.txid] >>= \case
          -- the bytes as stored, which are those of the node
          [Just bytes] | Right t <- P.decode bytes -> return (Right t)
          _ -> throwIO ThingNotFound
      else return (Left (toBinfoTxSimple (not r.txidIndex) tx))

-- | The value of the outputs of a transaction.
binfoTotalOut :: (KnownNetwork n) => WebState n -> Pinned n -> BinfoTxId -> IO Word64
binfoTotalOut st p txid =
  withMetrics st (.binfoQtxtotalbtcoutput) $ do
    tx <- getBinfoTx p txid >>= either (throwIO) return
    return $ sum $ map (.value.get) tx.outputs

-- | The fee of a transaction.
binfoTxFee :: (KnownNetwork n) => WebState n -> Pinned n -> BinfoTxId -> IO Word64
binfoTxFee st p txid =
  withMetrics st (.binfoQtxfee) $ do
    tx <- getBinfoTx p txid >>= either (throwIO) return
    let i = sum $ map (.value.get) $ filter f tx.inputs
        o = sum $ map (.value.get) tx.outputs
    return (i - o)
  where
    f StoreInput {} = True
    f StoreCoinbase {} = False

-- | What a transaction gave an address, less what it took from it.
binfoTxResult :: (KnownNetwork n) => WebState n -> Pinned n -> (BinfoTxId, Address n) -> IO Integer
binfoTxResult st p (txid, owner) =
  withMetrics st (.binfoQtxresult) $ do
    tx <- getBinfoTx p txid >>= either (throwIO) return
    let i = toInteger $ sum $ map (.value.get) $ filter (f owner) tx.inputs
        o = toInteger $ sum $ map (.value.get) $ filter (g owner) tx.outputs
    return (o - i)
  where
    f addr StoreInput {address = Just a} = a == addr
    f _ _ = False
    g addr StoreOutput {address = Just a} = a == addr
    g _ _ = False

-- | The value of the inputs of a transaction.
binfoTotalInput :: (KnownNetwork n) => WebState n -> Pinned n -> BinfoTxId -> IO Word64
binfoTotalInput st p txid =
  withMetrics st (.binfoQtxtotalbtcinput) $ do
    tx <- getBinfoTx p txid >>= either (throwIO) return
    return $ sum $ map (.value.get) $ filter f $ tx.inputs
  where
    f StoreInput {} = True
    f StoreCoinbase {} = False

-- | The transactions of the mempool, as Blockchain.info.
binfoMempoolTxs :: (KnownNetwork n) => WebState n -> Pinned n -> Api.BinfoMempoolRequest -> IO (Stream (BinfoTx n))
binfoMempoolTxs st p r = do
  let numtxid = not r.txidIndex
      n = binfoCount st r.limit
      -- one that left the mempool since its id was listed is left out
      fetch = fmap (map (toBinfoTxSimple numtxid) . catMaybes) . C.getTransactions p.query
  offset <- checkOffset st r.offset
  -- a limit of 0 would mean no limit to p.query.getMempoolPages
  txids <-
    if n <= 0
      then return []
      else
        allPages
          =<< p.query.getMempoolPages (Limits (fromIntegral n) offset Nothing)
  named txSizes fetch txids

-- | The public key of an address, in hexadecimal, found in an input that
-- spends from it.
binfoPubKeyOf :: (KnownNetwork n) => WebState n -> Pinned n -> Address n -> IO Text
binfoPubKeyOf st p owner =
  withMetrics st (.binfoQpubkeyaddr) $ do
    mi <- strm owner
    i <- case mi of
      Nothing -> throwIO ThingNotFound
      Just i -> return i
    pk <- case extr owner i of
      Left e -> throwIO $ UserError e
      Right t -> return t
    return (encodeHex pk)
  where
    -- the transactions of the address, newest first, read 8 at a time
    strm addr =
      withResult (p.query.walletJoin [] [addr] Nothing Nothing 8) $ \w ->
        runConduit $
          w.groups
            .| chunked
            .| concatMapMC (\gs -> w.refs gs >>= C.getTransactions p.query . map (.txid))
            .| concatMapC (maybe [] (filter (inp addr) . (.inputs)))
            .| headC
    chunked = do
      gs <- takeC 8 .| sinkList
      unless (null gs) (yield gs >> chunked)
    inp addr StoreInput {address = Just a} = a == addr
    inp _ _ = False
    extr addr StoreInput {script, pkscript, witness} = do
      Script sig <- P.decode script
      Script pks <- P.decode pkscript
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

-- | The hash160 of an address, or its hash256, in hexadecimal; the empty
-- text for an address of neither.
binfoAddressHash :: WebState n -> Address n -> IO Text
binfoAddressHash st addr =
  withMetrics st (.binfoQaddresstohash) . return $
    if
      | Just h <- addressHash160 addr -> encodeHex (P.encode h)
      | Just h <- addressHash256 addr -> encodeHex (P.encode h)
      | otherwise -> ""

-- | The pay-to-public-key-hash address of a hash160.
binfoHashAddress :: WebState n -> Hash160 -> IO (Address n)
binfoHashAddress st h = withMetrics st (.binfoQhashtoaddress) (return (PubKeyAddress h))

-- | The address of a public key: its P2PKH address, which every network
-- writes.
binfoPubKeyAddress :: WebState n -> PublicKey -> IO (Address n)
binfoPubKeyAddress st pk =
  withMetrics st (.binfoQaddrpubkey) $ return (pubKeyAddr pk)

-- | The hash160 of a public key in hexadecimal, or its hash256.
binfoPubKeyHash :: WebState n -> Text -> IO Text
binfoPubKeyHash st hex =
  withMetrics st (.binfoQhashpubkey) $ do
    addr <- case eitherToMaybe . decodeSerial =<< decodeHex hex of
      Nothing -> throwIO $ UserError "Could not decode public key"
      Just pk -> return (pubKeyAddr pk)
    binfoAddressHash st addr

-- | The height of the block of the request, the fleet tip
-- ('requestHeight').
binfoBlockCount :: WebState n -> Pinned n -> () -> IO Word32
binfoBlockCount st p _ = withMetrics st (.binfoQgetblockcount) $ requestHeight p

-- | The hash of the block of the request.
binfoLatestHash :: WebState n -> Pinned n -> () -> IO H.BlockHash
binfoLatestHash st p _ = withMetrics st (.binfoQlatesthash) $ return p.block

-- | The subsidy of the block after that of the request, in coins
-- ('Haskoin.Store.Common.nextSubsidy'): a tenth of that of a block of ten
-- minutes once the chain of the request has switched to blocks of one
-- minute, on Bitcoin Cash.
binfoSubsidy :: (KnownNetwork n) => WebState n -> Pinned n -> () -> IO Double
binfoSubsidy st p _ =
  withMetrics st (.binfoQbcperblock) $ do
    paid <- C.nextSubsidy st.net p.query =<< requestHeight p
    return ((/ (100 * 1000 * 1000)) (fromIntegral paid))
