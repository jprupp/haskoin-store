{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.State
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The state of the web server that every handler reads: its configuration and
-- limits, the queries it answers from, its metrics, and what the handlers of
-- several areas share (paging, the errors of a missing or replaced
-- transaction, the extended public keys through the cache of the fleet).
-- The handlers are split by area as the endpoints of haskoin-core
-- ("Haskoin.Store.Api") are; the server that makes routes of them is
-- "Haskoin.Store.Web".
--
module Haskoin.Store.Web.State
  ( WebLimits (..),
    WebConfig (..),
    WebState (..),
    WebMetrics (..),
    createMetrics,
    withGaugeIncrease,
    withMetrics,
    Dated (..),
    Gone (..),
    notFoundTx,
    raise,
    errStatus,
    encoders,
    rawBlock,
    rawHex,
    rawResult,
    rawResultList,
    transactionPieces,
    priceOutcome,
    priceAges,
    pieceSize,
    derivableOr400,
    checkDerive,
    paramToLimits,
    invalidParam,
    checkOffset,
    checkNamed,
    bestBlock,
    validateLimit,
    Unindexed (..),
    xpubQuery,
    xpubHad,
    askXPubs,
    watching,
    unindexedResponseOf,
    saturate,
  )
where


import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (mapConcurrently)
import Control.Concurrent.STM (TVar)
import Control.Exception (Exception, throwIO, try)
import Control.Monad (filterM, forM, forM_, join, when)
import Data.Aeson qualified as A
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Functor ((<&>))
import Data.ByteString.Builder (Builder)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Default (Default (..))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Int (Int64)
import Data.Maybe (catMaybes, fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Haskoin.Bitcoind.Rpc (RpcConfig)
import Haskoin.Block qualified as H
import Haskoin.Network
import Haskoin.Store.Log (Logger (..))
import Haskoin.Store.Common hiding
  ( blockAtOrAfter,
    blockAtOrAfterMTP,
    blockAtOrBefore,
    getActiveBlock,
    getActiveTxData,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Common qualified as C
import Haskoin.Store.Data
import Haskoin.Store.Exception (bracket, bracket_)
import Haskoin.Store.Fleet.Member (Member (..), TipMoved (..), answeringCached, memberTip)
import Haskoin.Store.Manager
import Haskoin.Store.Web.Admission (Admission, Aside (..), aside)
import Haskoin.Store.Web.Events
import Haskoin.Store.Web.Paging (pageLimit, pageOffset)
import Haskoin.Store.Web.Pieces (Piece, around, hexOf, piece, pieceOf, pieced)
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.XPub (EntryMoved (..), XPubReads (..))
import Haskoin.Store.XPub.Service (Answer (..), XPubs, retryAfter, xpubAsk)
import Haskoin.Store.XPub.Service qualified as Door
import Haskoin.Transaction
import Haskoin.Util
import Network.HTTP.Types
  ( Status (..),
    hContentType,
    status400,
    status404,
    status409,
    status413,
    status429,
    status500,
    status503,
  )
import Network.Wai (Response, responseLBS)
import Network.Wreq.Session as Wreq (Session)
import Numeric.Natural (Natural)
import System.Metrics.StatsD


-- | Limits of the API. A value of @0@ means no limit.
data WebLimits = WebLimits
  { -- | maximum number of items in a list response
    maxItemCount :: !Word32,
    -- | maximum number of full transactions in a list response; also the
    -- most items that one request may name in a list (addresses,
    -- extended keys, transaction ids, blocks, heights), and the most
    -- transactions of a history of Blockchain.info: more are refused
    -- ('checkNamed'), where a longer page is cut down
    maxFullItemCount :: !Word32,
    -- | maximum offset of a paged query
    maxOffset :: !Word32,
    -- | number of items in a list response when no limit is given
    defItemCount :: !Word32,
    -- | consecutive unused addresses after which xpub derivation stops
    xpubGap :: !Word32,
    -- | unused addresses to look at for an xpub with no transactions
    xpubGapInit :: !Word32,
    -- | seconds without a new transaction before the store is reported
    -- unhealthy
    txTimeout :: !Word64,
    -- | seconds without a new block before the store is reported unhealthy
    blockTimeout :: !Word64,
    -- | seconds that a request may take before the log has a warning
    -- about it ('Haskoin.Store.Web.logIt')
    slowRequest :: !Word32,
    -- | most long requests answered at once: the ceiling of the limit
    -- that adapts to how busy the cores are
    -- ("Haskoin.Store.Web.Admission"); 0 is no admission control at all
    maxRequests :: !Word32,
    -- | fewest long requests answered at once: the floor of that limit,
    -- where it starts; at least one, and at most 'maxRequests'
    minRequests :: !Word32,
    -- | milliseconds that a thread ready to run may wait for its turn
    -- before the limit comes down ("Haskoin.Store.Web.Congestion")
    targetDelay :: !Word32,
    -- | requests that may wait for a slot; more are refused
    requestQueue :: !Word32,
    -- | seconds that a request may wait for a slot while the line moves
    requestWait :: !Word32
  }
  deriving (Eq, Show)

-- | 200000 items, 5000 full transactions (and items named in a list), offset up to 50000, 100 items by
-- default, xpub gaps of 32 and 20, transaction timeout of 30 minutes,
-- block timeout of four hours, and a warning for requests of five seconds.
-- No admission control, which the executable turns on with limits from the
-- number of cores; with it, a target of 25 ms, and 64 requests that may
-- wait, for a second.
instance Default WebLimits where
  def =
    WebLimits
      { maxItemCount = 200000,
        maxFullItemCount = 5000,
        maxOffset = 50000,
        defItemCount = 100,
        xpubGap = 32,
        xpubGapInit = 20,
        txTimeout = 3600 `div` 2,
        blockTimeout = 4 * 3600,
        slowRequest = 5,
        maxRequests = 0,
        minRequests = 1,
        targetDelay = 25,
        requestQueue = 64,
        requestWait = 1
      }

-- | Configuration of the web server.
data WebConfig = WebConfig
  { -- | address to listen on, such as @*@ for all
    host :: !String,
    -- | port to listen on
    port :: !Int,
    -- | running store to serve
    store :: !Store,
    -- | blocks that the database may lag behind the headers before the store
    -- is reported unhealthy
    maxLaggingBlocks :: !Int,
    -- | transactions of the node's mempool that the mirror asked for and
    -- has not taken in yet, past which @pending-txs@ of @\/health@ is
    -- not ok; it decides nothing of the health of the store
    maxPendingTxs :: !Int,
    -- | limits of the API
    limits :: !WebLimits,
    -- | version reported by the health check
    version :: !String,
    -- | StatsD client, if metrics are enabled
    stats :: !(Maybe Stats),
    -- | microseconds between updates of the price ticker
    tickerRefresh :: !Int,
    -- | URL of the price ticker service
    tickerURL :: !String,
    -- | URL of the historical price service
    priceHistoryURL :: !String,
    -- | disable the Blockchain.info compatible endpoints
    noBlockchainInfo :: !Bool,
    -- | log every request, at the level of information ('Haskoin.Store.Web.logIt')
    accessLog :: !Bool,
    -- | the JSON-RPC of the node that the store follows, with its
    -- credentials, to publish transactions through (@sendNode@). The store
    -- has it too ('Haskoin.Store.FollowNode'); 'Nothing' only in a test of
    -- the server, which then publishes nothing.
    nodeRpc :: !(Maybe RpcConfig),
    -- | a certificate and its private key, in files in PEM format, to
    -- serve HTTPS instead of HTTP; 'Nothing' for HTTP, which is the
    -- default
    tls :: !(Maybe (FilePath, FilePath)),
    -- | log messages here
    logger :: !Logger
  }

-- | State shared by all request handlers.
data WebState = WebState
  { -- | configuration
    config :: !WebConfig,
    -- | latest prices by currency code
    ticker :: !(TVar (HashMap Text BinfoTicker)),
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe WebMetrics),
    -- | HTTP session for price requests
    session :: !Wreq.Session,
    -- | the RPC of the node ('nodeRpc'), to publish through
    nodeRpcConfig :: !(Maybe RpcConfig),
    -- | when the newest transaction entered the pool, in seconds since
    -- 1970, as the events of the fleet tell it (@feedEvents@ of "Haskoin.Store.Web"), for
    -- @last-tx@ of @\/health@; 'Nothing' until one is told
    newestTx :: !(TVar (Maybe Int64)),
    -- | what the last request to each part of the price service gave, with
    -- the times (seconds since 1970) where @\/health@ writes ages
    -- ('priceOutcome', 'priceAges'); 'Nothing' on a store that serves no
    -- endpoint of Blockchain.info, and so asks for no price
    prices :: !(Maybe (TVar PriceHealth)),
    -- | the queries to answer with, the cache included ('xpubQuery'): those
    -- of one view of the database, taken for the request
    query :: !StoreRead,
    -- | the same queries without the cache, on the same view
    direct :: !StoreRead,
    -- | how the request steps aside from its slot while it waits for the
    -- indexer of xpubs ("Haskoin.Store.Web.Admission")
    aside :: !Aside,
    -- | whether Redis answered the last time it was asked
    cacheUp :: !(TVar Bool),
    -- | the events that the clients of @\/events@ read (@feedEvents@ of "Haskoin.Store.Web")
    eventLog :: !EventLog,
    -- | the limit on the long requests answered at once
    admission :: !Admission,
    -- | the reads of the caches of xpubs for this request, each xpub of one
    -- version, and the check that ends it ('Haskoin.Store.Fleet.Member.fleetSession'); outside of a
    -- request, reads of no request
    reading :: !Door.Session
  }

-- | A part of the price service after a request to it at a time: up at
-- that time if it succeeded, or down since its last success, if any.
priceOutcome :: Int64 -> Bool -> PriceService -> PriceService
priceOutcome now ok seen
  | ok = PriceUp now
  | otherwise = PriceDown $ case seen of
      PriceUp t -> Just t
      PriceDown t -> t
      PriceNotAsked -> Nothing

-- | The price service as @\/health@ writes it, at a time: the times of
-- @prices@ of t'WebState' made ages.
priceAges :: Int64 -> PriceHealth -> PriceHealth
priceAges now p = PriceHealth {ticker = age p.ticker, history = age p.history}
  where
    age = \case
      PriceUp t -> PriceUp (now - t)
      PriceDown t -> PriceDown ((now -) <$> t)
      PriceNotAsked -> PriceNotAsked

-- | StatsD metrics of the web server: a timing for each kind of request,
-- under @web.\<name\>@, error counters, a gauge of connected event
-- clients, and the metrics of admission control, under @web.cap.*@
-- ("Haskoin.Store.Web.Admission").
data WebMetrics = WebMetrics
  { -- Addresses
    addressTx :: !StatTiming,
    addressTxFull :: !StatTiming,
    addressBalance :: !StatTiming,
    addressUnspent :: !StatTiming,
    xpub :: !StatTiming,
    xpubDelete :: !StatTiming,
    xpubTxFull :: !StatTiming,
    xpubTx :: !StatTiming,
    xpubBalance :: !StatTiming,
    xpubUnspent :: !StatTiming,
    -- Transactions
    tx :: !StatTiming,
    txRaw :: !StatTiming,
    txAfter :: !StatTiming,
    txBlock :: !StatTiming,
    txBlockRaw :: !StatTiming,
    txPost :: !StatTiming,
    mempool :: !StatTiming,
    -- Blocks
    block :: !StatTiming,
    blockRaw :: !StatTiming,
    -- Blockchain
    binfoMultiaddr :: !StatTiming,
    binfoBalance :: !StatTiming,
    binfoAddressRaw :: !StatTiming,
    binfoUnspent :: !StatTiming,
    binfoTxRaw :: !StatTiming,
    binfoBlock :: !StatTiming,
    binfoBlockHeight :: !StatTiming,
    binfoBlockLatest :: !StatTiming,
    binfoBlockRaw :: !StatTiming,
    binfoMempool :: !StatTiming,
    binfoExportHistory :: !StatTiming,
    -- Blockchain /q endpoints
    binfoQaddresstohash :: !StatTiming,
    binfoQhashtoaddress :: !StatTiming,
    binfoQaddrpubkey :: !StatTiming,
    binfoQpubkeyaddr :: !StatTiming,
    binfoQhashpubkey :: !StatTiming,
    binfoQgetblockcount :: !StatTiming,
    binfoQlatesthash :: !StatTiming,
    binfoQbcperblock :: !StatTiming,
    binfoQtxtotalbtcoutput :: !StatTiming,
    binfoQtxtotalbtcinput :: !StatTiming,
    binfoQtxfee :: !StatTiming,
    binfoQtxresult :: !StatTiming,
    binfoQgetreceivedbyaddress :: !StatTiming,
    binfoQgetsentbyaddress :: !StatTiming,
    binfoQaddressbalance :: !StatTiming,
    binfoQaddressfirstseen :: !StatTiming,
    -- Errors
    serverErrors :: StatCounter,
    clientErrors :: StatCounter,
    -- | requests answered again because an entry of a cache that they read
    -- changed meanwhile (@web.reruns@, 'Haskoin.Store.Fleet.Member.fleetSession')
    reruns :: StatCounter,
    -- Admission
    refused :: StatCounter,
    running :: !StatGauge,
    waiting :: !StatGauge,
    capLimit :: !StatGauge,
    capDelay :: !StatGauge,
    capLateness :: !StatGauge,
    -- | the use of the cores that the controller sees, in hundredths
    capUsed :: !StatGauge,
    -- | the round trip that the controller sees, in microseconds
    capRoundTrip :: !StatGauge,
    capOverloaded :: !StatGauge,
    capSojourn :: !StatTiming,
    refusedFull :: !StatCounter,
    refusedWaited :: !StatCounter,
    refusedCodel :: !StatCounter,
    -- Others
    health :: !StatTiming,
    db :: !StatTiming,
    events :: !StatGauge
  }

-- | Register the web server metrics with a StatsD client.
createMetrics :: Stats -> IO WebMetrics
createMetrics s = do
  -- Addresses
  addressTx <- d "address_transactions"
  addressTxFull <- d "address_transactions_full"
  addressBalance <- d "address_balance"
  addressUnspent <- d "address_unspent"
  xpub <- d "xpub"
  xpubDelete <- d "xpub_delete"
  xpubTxFull <- d "xpub_transactions_full"
  xpubTx <- d "xpub_transactions"
  xpubBalance <- d "xpub_balances"
  xpubUnspent <- d "xpub_unspent"

  -- Transactions
  tx <- d "transaction"
  txRaw <- d "transaction_raw"
  txAfter <- d "transaction_after"
  txPost <- d "transaction_post"
  txBlock <- d "transactions_block"
  txBlockRaw <- d "transactions_block_raw"
  mempool <- d "mempool"

  -- Blocks
  block <- d "block"
  blockRaw <- d "block_raw"

  -- Blockchain
  binfoMultiaddr <- d "blockchain_multiaddr"
  binfoBalance <- d "blockchain_balance"
  binfoAddressRaw <- d "blockchain_rawaddr"
  binfoUnspent <- d "blockchain_unspent"
  binfoTxRaw <- d "blockchain_rawtx"
  binfoBlock <- d "blockchain_blocks"
  binfoBlockHeight <- d "blockchain_block_height"
  binfoBlockLatest <- d "blockchain_latestblock"
  binfoBlockRaw <- d "blockchain_rawblock"
  binfoMempool <- d "blockchain_mempool"
  binfoExportHistory <- d "blockchain_export_history"

  -- Blockchain /q endpoints
  binfoQaddresstohash <- d "blockchain_q_addresstohash"
  binfoQhashtoaddress <- d "blockchain_q_hashtoaddress"
  binfoQaddrpubkey <- d "blockckhain_q_addrpubkey"
  binfoQpubkeyaddr <- d "blockchain_q_pubkeyaddr"
  binfoQhashpubkey <- d "blockchain_q_hashpubkey"
  binfoQgetblockcount <- d "blockchain_q_getblockcount"
  binfoQlatesthash <- d "blockchain_q_latesthash"
  binfoQbcperblock <- d "blockchain_q_bcperblock"
  binfoQtxtotalbtcoutput <- d "blockchain_q_txtotalbtcoutput"
  binfoQtxtotalbtcinput <- d "blockchain_q_txtotalbtcinput"
  binfoQtxfee <- d "blockchain_q_txfee"
  binfoQtxresult <- d "blockchain_q_txresult"
  binfoQgetreceivedbyaddress <- d "blockchain_q_getreceivedbyaddress"
  binfoQgetsentbyaddress <- d "blockchain_q_getsentbyaddress"
  binfoQaddressbalance <- d "blockchain_q_addressbalance"
  binfoQaddressfirstseen <- d "blockchain_q_addressfirstseen"

  -- Errors
  serverErrors <- c "server_errors"
  clientErrors <- c "client_errors"
  reruns <- c "reruns"
  refused <- newStatCounter s "web.requests_refused" 1
  running <- g "requests_running"
  waiting <- g "requests_waiting"
  capLimit <- g "cap.limit"
  capDelay <- g "cap.delay_us"
  capLateness <- g "cap.lateness_us"
  capUsed <- g "cap.used"
  capRoundTrip <- g "cap.round_trip_us"
  capOverloaded <- g "cap.overloaded"
  capSojourn <- newStatTiming s "web.cap.sojourn" 1
  refusedFull <- newStatCounter s "web.cap.refused_full" 1
  refusedWaited <- newStatCounter s "web.cap.refused_waited" 1
  refusedCodel <- newStatCounter s "web.cap.refused_codel" 1

  -- Others
  health <- d "health"
  db <- d "dbstats"

  events <- g "events_connected"
  return WebMetrics {..}
  where
    d x = newStatTiming s ("web." <> x) 10
    g x = newStatGauge s ("web." <> x) 0
    c x = newStatCounter s ("web." <> x) 10

-- | Increase a gauge while an action runs.
withGaugeIO :: StatGauge -> IO a -> IO a
withGaugeIO g = bracket_ (incrementGauge g 1) (decrementGauge g 1)

-- | Increase a gauge of the web metrics while a handler runs.
withGaugeIncrease ::
  WebState ->
  (WebMetrics -> StatGauge) ->
  IO a ->
  IO a
withGaugeIncrease st gf go =
  case st.metrics of
    Nothing -> go
    Just m -> withGaugeIO (gf m) go

-- | Record how long a handler takes in a timing of the web metrics.
withMetrics ::
  WebState ->
  (WebMetrics -> StatTiming) ->
  IO a ->
  IO a
withMetrics st df go =
  case st.metrics of
    Nothing -> go
    Just m -> bracket time (stop m) (const go)
  where
    time = round . (* 1000) <$> getPOSIXTime
    stop m t1 = do
      t2 <- time
      addTiming (df m) (t2 - t1)

-- | The @Date@ header of a second, and that second, in seconds since 1970.
data Dated = Dated !Int !C.ByteString

-- | A transaction that a block replaced (a t'Replaced'), asked for by its id:
-- answered 410, Gone, with the transaction that replaced it and the height
-- of its block, where one that never was is 404.
--
-- The errors of the API are those of "Haskoin.Store.Data", whose client
-- reads them. This one is not among them yet, so it is answered here, in
-- the same form: the client takes it for an error it does not know.
data Gone = Gone !TxHash !Replaced
  deriving (Show)

instance Exception Gone

-- | Not found: @Gone@ if a block replaced the transaction, else 404.
notFoundTx :: WebState -> TxHash -> IO a
notFoundTx st txid = st.query.getReplaced txid >>= maybe (raise st ThingNotFound) (throwIO . Gone txid)

-- | Stop handling the request, and answer with an error (@guarded@).
raise :: WebState -> Except -> IO a
raise _ = throwIO

-- | HTTP status of an error.
errStatus :: Except -> Status
errStatus ThingNotFound = status404
errStatus BadRequest = status400
errStatus UserError {} = status400
errStatus StringError {} = status400
errStatus ServerError = status500
errStatus TxIndexConflict {} = status409
errStatus ServerTimeout = status500
errStatus RequestTooLarge = status413
errStatus BehindFleet = status503

-- | How many pieces of a response are read and encoded at once: one for
-- each core, so that a long answer is encoded on all of them, but no more
-- than eight, which bounds what a response holds to some nine pieces, and
-- leaves cores to other requests on a large machine.
encoders :: IO Int
encoders = min 8 <$> getNumCapabilities

-- | The pieces of a block serialized as in the peer-to-peer protocol, in
-- hexadecimal.
--
-- = From the block files
--
-- The store keeps the record of every block that it imports in its block
-- files ("Haskoin.Store.BlockFiles"), so the block is one read of the
-- disk, of the bytes that the node gave: the bytes of the answer are cut
-- in pieces of @rawPieceBytes@, to be written as they are made. A block
-- that the files do not hold, which the store imported before its files
-- lost it ("Haskoin.Store.Database.BlockIndex"), or any block for a store
-- without them, is made the old way: its header and the number of its
-- transactions, then its transactions as the database has them, a hundred
-- at a time. The first piece has transactions too, so that a response does
-- not begin before something of them was read. Both give the same bytes.
rawBlock :: StoreRead -> BlockData -> IO [Piece]
rawBlock q b =
  q.getBlockBytes (H.headerHash b.header) <&> \case
    Just bytes -> case slices bytes of
      first : more -> pieceOf (length b.txs) (return (rawHex first)) : map (piece . return . rawHex) more
      [] -> []
    Nothing ->
      around (hexOf b.header <> hexOf (VarInt (fromIntegral (length b.txs)))) mempty $
        map (uncurry pieceOf) (pieced pieceSize (fmap (foldMap rawHex . catMaybes) . q.getManyTxBytes) b.txs)
  where
    slices bytes
      | B.length bytes <= rawPieceBytes = [bytes]
      | otherwise = let (x, rest) = B.splitAt rawPieceBytes bytes in x : slices rest

-- | The bytes of a raw block in each piece of an answer: 256 KiB, half a
-- megabyte of hexadecimal.
rawPieceBytes :: Int
rawPieceBytes = 256 * 1024

-- | The hex of bytes as stored, such as a transaction in the format of the
-- network: read as they are, and written with the table of haskoin-core's
-- 'hexBuilder'.
rawHex :: ByteString -> Builder
rawHex = hexBuilder . L.fromStrict

-- | The pieces of the JSON of a t'RawResult', from those of the hexadecimal.
rawResult :: [Piece] -> [Piece]
rawResult = around "{\"result\":\"" "\"}"

-- | The pieces of the JSON of a t'RawResultList', from those of the
-- hexadecimal of each of its items.
rawResultList :: [[Piece]] -> [Piece]
rawResultList items =
  around "[" "]" (concat [around (comma <> "\"") "\"" item | (comma, item) <- zip ("" : repeat ",") items])

-- | Transactions by their hashes, in pieces of 'pieceSize' that are each
-- read with one multi-get. The hashes are those that the database gave,
-- of a block or of addresses, so the transactions are there; one that is
-- gone by the time its piece is read is left out, as it is when the list
-- is read at once.
transactionPieces :: StoreRead -> [TxHash] -> [(Int, IO [Transaction])]
transactionPieces q = pieced pieceSize (fmap catMaybes . C.getTransactions q)

-- | Transactions in a piece of a list answered piece by piece. With 20 the
-- first byte leaves a millisecond or two sooner and with 500 some ten
-- later; the time of the whole response is the same with all three.
pieceSize :: Int
pieceSize = 100

-- | Answer with 400 if the store cannot derive the addresses of an extended
-- public key, at depth 254 or 255 ('xPubDerivable'), before anything asks
-- the cache or the indexer for it. Every request that reads the balances
-- of an xpub checks it: those of @\/xpub@ (@xPubBalsChecked@ of
-- "Haskoin.Store.Web.XPubs"), those of Blockchain.info (@getXBals@ and
-- @binfoBalances@ of "Haskoin.Store.Web.Binfo"), and the filters of
-- @\/events@ ('command').
derivableOr400 :: WebState -> XPubSpec -> IO ()
derivableOr400 st xs = either (raise st . UserError) return (xPubDerivable xs.key)

-- | Answer with an error if an extended public key has no transactions with
-- the kind of address asked for, but has some with another kind: the request
-- named the wrong kind.
--
-- An xpub does not record which kind of address its wallet derives, and the
-- same key gives different addresses for each kind, so a request with the
-- wrong @derive@ would otherwise get an empty wallet: a valid answer, and a
-- wrong one, that a wallet would show its user as a zero balance. An error
-- says what went wrong and how to fix it.
--
-- The check costs nothing for a wallet that has transactions. For one that
-- looks unused, it reads the balances of the first addresses of each other
-- kind, as many as the store reads to decide that an xpub is unused, in one
-- read per kind. A wallet unused with every kind is a new wallet, and gets its
-- empty answer. Networks without SegWit have one kind only, and no check.
--
-- It takes whether an address that a scan of the key reads has a
-- transaction: from its balances, or from 'xpubHad' for a page of its
-- lists, which reads no balances.
checkDerive :: WebState -> XPubSpec -> Bool -> IO ()
checkDerive st xs had =
  when (net.segWit && not had) $ do
    used <- filterM usedAs others
    forM_ (take 1 used) $ \d ->
      raise st . UserError $
        unwords
          [ "This xpub has no transactions with derive=" <> name xs.deriv <> ",",
            "but has some with derive=" <> name d <> ";",
            "ask with derive=" <> name d <> "."
          ]
  where
    net = st.config.store.net
    others = filter (/= xs.deriv) [DeriveNormal, DeriveP2SH, DeriveP2WPKH]
    name = T.unpack . deriveTypeToText
    usedAs d = do
      let addrs =
            map snd . take (fromIntegral st.query.initialGap) $
              maybe [] (\external -> deriveAddresses (deriveFunction net d) external 0) $
                childKey xs.key 0
      any (\b -> b.txs > 0) <$> st.query.getBalances addrs

-- | Turn a start parameter into a position: a transaction, the block of a block
-- hash, a height, or the last block at or before a time.
parseStart ::
  WebState ->
  Maybe StartParam ->
  IO (Maybe Start)
parseStart _ Nothing = return Nothing
parseStart st (Just s) = case s of
  -- a transaction if there is one with that hash, else a block
  StartParamHash {hash = h} ->
    st.query.getTxData (TxHash h) >>= \case
      Just _ -> return (Just (AtTx (TxHash h)))
      Nothing -> fmap (AtBlock . (.height)) <$> st.query.getBlock (H.BlockHash h)
  StartParamHeight {height = h} -> return (Just (AtBlock (fromIntegral h)))
  StartParamTime {time = q} ->
    fmap (AtBlock . (.height)) <$> C.blockAtOrBefore st.query st.config.store.chainView q

-- | Pagination of a query from request parameters, within the limits for full or short items.
paramToLimits ::
  WebState ->
  Bool ->
  LimitsParam ->
  IO Limits
paramToLimits st full (LimitsParam limitM o startM) = do
  let wl = st.config.limits
  offset <- checkOffset st o.get
  Limits (validateLimit wl full limitM) offset <$> parseStart st startM

-- | The error for a value of a parameter that does not parse.
invalidParam :: Text -> Text -> Except
invalidParam name t =
  UserError . T.unpack $ "Invalid value for parameter " <> name <> ": " <> t

-- | An offset that a request asks for, as the database takes it. Responds
-- with an error if it is above the maximum of the server, or above what
-- the database can take when the server has none ('pageOffset').
checkOffset :: WebState -> Natural -> IO Word32
checkOffset st o = case pageOffset st.config.limits.maxOffset o of
  Right offset -> return offset
  Left most -> raise st . UserError $ "offset exceeded: " <> show o <> " > " <> show most

-- | Refuse a request that names a list of more items than
-- 'maxFullItemCount' (0 is no cap), with 400 and the words of an offset
-- past the maximum: @addresses exceeded: 5001 > 5000@. A page can be cut
-- down and the next one asked for; a list that the client named cannot: an
-- answer about some of its items only would be wrong without saying so, so
-- it is refused whole. The items are counted as named, repeats included.
-- One cap for every list, the one of full transactions: the answers to
-- 5,000 transaction ids or blocks are as large as a page of 5,000 full
-- transactions, which the server already gives, and 5,000 is many times
-- the longest list that clients of the production servers send.
checkNamed :: WebState -> String -> Int -> IO ()
checkNamed st what n
  | most == 0 || toInteger n <= toInteger most = return ()
  | otherwise = raise st . UserError $ what <> " exceeded: " <> show n <> " > " <> show most
  where
    most = st.config.limits.maxFullItemCount

-- | The best block, if there is one.
bestBlock :: StoreRead -> IO (Maybe BlockData)
bestBlock q = q.getBestBlock >>= maybe (return Nothing) q.getBlock

-- | Limit of a query: the requested one or the default, but no more than
-- the maximum ('pageLimit').
validateLimit :: WebLimits -> Bool -> Maybe LimitParam -> Word32
validateLimit wl full limitM = pageLimit most wl.defItemCount ((.get) <$> limitM)
  where
    most
      | full && wl.maxFullItemCount > 0 = wl.maxFullItemCount
      | otherwise = wl.maxItemCount

-- | Why a request about xpubs cannot be answered yet: the indexer refused
-- it, saying in how many microseconds to come back (429), or the job of
-- one of its xpubs failed (503). Thrown by the queries of 'xpubQuery', and
-- answered by @unindexedResponse@.
data Unindexed
  = NotYet !Int
  | JobBroke
  deriving (Eq, Show)

instance Exception Unindexed

-- | The queries that the web server answers with: those of the database,
-- with the door to the fleet's cache of xpubs in front of the queries about
-- xpubs and of the bodies of transactions (@docs\/xpub-indexing.md@).
--
-- * __The balances of an xpub__ come from the cache. On a miss the indexer
--   is asked for the xpub ('xpubAsk'), and the request waits for it, up to
--   the wait of the indexer: once it is indexed, the cache answers;
--   refused, the request is, with 429 and @Retry-After@; if its job failed,
--   with 503. An xpub evicted before the request read it is asked for once
--   more, and then the request has 503.
-- * __Its transactions, outputs and count__ come from the cache too, of
--   the version of the balances, or of 'xpubHad' for a page, which reads
--   no balances. One that is not there, because the entry was evicted
--   since, has the request answered again: v'EntryMoved'.
-- * __Bodies of transactions__ come from Redis when it has them, and from
--   the database otherwise.
--
-- The database never answers a query about an xpub (decision of
-- 2026-11-17): every answer is of one version of an entry. There is no
-- setting that turns the cache off. A store without Redis has no door
-- ('Nothing'), and answers 503 to every query about an xpub.
xpubQuery :: Maybe XPubs -> Aside -> Door.Session -> StoreRead -> StoreRead
xpubQuery gate out sess base =
  (base :: StoreRead)
    { getTxData = fmap listToMaybe' . txData . pure,
      getManyTxData = txData,
      xPubBals = balances,
      xPubUnspents = \x _ l -> cached (r.unspents x l),
      xPubTxs = \x _ l -> cached (r.transactions x l),
      xPubTxCount = \x _ -> cached (r.count x)
    }
  where
    r = sess.reads
    cached :: IO (Maybe a) -> IO a
    cached ask = ask >>= maybe (throwIO EntryMoved) return
    balances = cacheOrAsk gate out r.balances
    txData [] = return []
    txData ths = do
      fromCache <- r.bodies ths
      let missing = [h | (h, Nothing) <- zip ths fromCache]
      fromDB <- HashMap.fromList . zip missing <$> base.getManyTxData missing
      -- deleted ones are left out, wherever they come from, and the wallets
      -- that the request read say what their entries say of each
      r.wallet . map notDeleted $
        zipWith
          (\h m -> maybe (fromMaybe Nothing (HashMap.lookup h fromDB)) Just m)
          ths
          fromCache

-- | A read of the cache about an xpub, with the indexer asked for it on a
-- miss as 'xpubQuery' says; once indexed, the cache, read at one version
-- as every read of the request ('Haskoin.Store.Fleet.Member.fleetSession').
-- An xpub evicted at once is asked for again.
cacheOrAsk :: Maybe XPubs -> Aside -> (XPubSpec -> IO (Maybe a)) -> XPubSpec -> IO a
cacheOrAsk gate out read' x = read' x >>= maybe (asked (2 :: Int)) return
  where
    asked tries = case gate of
      Nothing -> throwIO JobBroke
      Just xs -> do
        a <- aside out (xpubAsk xs x)
        unindexed [a]
        read' x >>= \case
          Just found -> return found
          Nothing
            | tries > 1 -> asked (tries - 1)
            | otherwise -> throwIO JobBroke

-- | Whether an address of an xpub up to the gap has a transaction, from the
-- cache as 'xpubQuery' reads its balances, but without reading them: what
-- a page of its transactions or unspent outputs checks first, and the
-- page is then of the same version of the entry.
xpubHad :: Maybe XPubs -> Aside -> XPubReads -> XPubSpec -> IO Bool
xpubHad gate out r = cacheOrAsk gate out r.had

-- | Throw what the answers of the indexer about the xpubs of a request say,
-- if they do not all say that the cache has them now: the latest
-- @Retry-After@ of those refused, or that a job failed.
unindexed :: [Answer] -> IO ()
unindexed answers
  | not (null waits) = throwIO (NotYet (maximum waits))
  | Failed `elem` answers = throwIO JobBroke
  | otherwise = return ()
  where
    waits = [t | Refused _ t <- answers]

-- | The balances of some xpubs from the cache, with their misses all asked
-- for at once, concurrently, and read from the cache once indexed; with
-- 'Nothing' for a miss evicted at once, which the request reads through
-- its queries. If the indexer refused any, this throws, with the latest
-- @Retry-After@ of them (@unindexed@); a store without Redis throws that
-- the job failed (503).
askXPubs :: Maybe XPubs -> Aside -> XPubReads -> [XPubSpec] -> IO [(XPubSpec, Maybe [XPubBal])]
askXPubs gate out r specs = do
  found <- forM specs $ \x -> (x,) <$> r.balances x
  let misses = [x | (x, Nothing) <- found]
  answers <- case (misses, gate) of
    ([], _) -> return []
    (_, Nothing) -> throwIO JobBroke
    (_, Just xs) -> aside out (mapConcurrently (xpubAsk xs) misses)
  unindexed answers
  -- the misses that were indexed, read at one version, as every read of
  -- the request
  indexed <- HashMap.fromList <$> forM misses (\x -> (x,) <$> r.balances x)
  return [(x, maybe (join (HashMap.lookup x indexed)) Just b) | (x, b) <- found]

-- | The balances of an xpub for the filters of @\/events@, which ask the
-- indexer for an xpub that the cache does not have, as every query does.
-- A filter is not made inside a request, so it reads the cache in a
-- session of its own, at the fleet tip, taken again if the tip moves. A
-- refusal turns the HTTP stream away with 429, as any request, and the
-- websocket with 1013, try again later; so does a store that has no view
-- of the fleet tip, or no Redis.
watching :: WebState -> XPubSpec -> IO [XPubBal]
watching st x = go (3 :: Int)
  where
    go n = case st.config.store.fleet of
      Nothing -> throwIO JobBroke
      Just m ->
        memberTip m >>= \case
          Nothing -> throwIO JobBroke
          Just tip ->
            try (answeringCached m tip (balances m)) >>= \case
              Right (Just bals) -> return bals
              Right Nothing | n > 1 -> go (n - 1)
              Left TipMoved | n > 1 -> go (n - 1)
              _ -> throwIO JobBroke
    balances m q sess _ = (xpubQuery (Just m.door) (Aside id) sess q).xPubBals x <* sess.settle

-- | The response of @unindexedResponse@.
unindexedResponseOf :: Unindexed -> Response
unindexedResponseOf = \case
  NotYet t ->
    responseLBS
      status429
      [(hContentType, "application/json"), ("Retry-After", C.pack (show (retryAfter t)))]
      "{\"error\":\"server-busy\"}"
  JobBroke ->
    responseLBS
      status503
      [(hContentType, "application/json"), ("Retry-After", "1")]
      (A.encode ServerError)

-- | The only element of a list of one optional value.
listToMaybe' :: [Maybe a] -> Maybe a
listToMaybe' [x] = x
listToMaybe' _ = Nothing

-- | A natural number in a type with bounds: the largest of the type if the
-- number is larger. A plain 'fromIntegral' would keep the low bits only, and
-- turn @4294967296@ into @0@ in 32 bits.
saturate :: forall a. (Bounded a, Integral a) => Natural -> a
saturate n = fromIntegral (min n (fromIntegral (maxBound :: a)))
