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
-- What every handler has besides the state that it answers from: the
-- settings and limits of the server, its metrics (@WebState@), and what
-- the handlers of several areas share (paging, the errors of a missing or
-- replaced transaction, the extended public keys through the cache of the
-- fleet). The state that a handler answers from is its @Pinned@
-- ("Haskoin.Store.Web.Pinned"), and this module, like every module of
-- the handlers, imports nothing that could read another.
-- The handlers are split by area as the endpoints of haskoin-core
-- ("Haskoin.Store.Api") are; the server that makes routes of them is
-- "Haskoin.Store.Web".
module Haskoin.Store.Web.State
  ( WebLimits (..),
    blockTimeoutAt,
    blockTimeoutBy,
    maxListItems,
    maxFullListItems,
    maxListOffset,
    defaultListItems,
    WebState (..),
    module Haskoin.Store.Web.Pinned,
    WebMetrics (..),
    createMetrics,
    withGaugeIncrease,
    withMetrics,
    Dated (..),
    raise,
    errStatus,
    encoders,
    rawBlock,
    rawHex,
    decodedOf,
    serialEncoded,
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
    unindexedResponseOf,
    unindexed,
    saturate,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (mapConcurrently)
import Control.Concurrent.STM (TVar)
import Control.Exception (Exception, throwIO)
import Control.Monad (filterM, forM, forM_, join, when)
import Data.Aeson qualified as A
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder qualified as Builder
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytes.Get (runGetS)
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (Serial (..))
import Data.Default (Default (..))
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Int (Int64)
import Data.Maybe (catMaybes, fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Haskoin.Block qualified as H
import Haskoin.Network
import Haskoin.Store.BlockHead (BlockHead (..))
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
import Haskoin.Store.Exception (bracket, bracket_)
import Haskoin.Store.Log (Logger (..))
import Haskoin.Store.Web.Admission (Admission, Aside (..), aside)
import Haskoin.Store.Web.Paging (pageLimit, pageOffset)
import Haskoin.Store.Web.Pieces (pieced)
import Haskoin.Store.Web.Pinned
import Haskoin.Store.Web.Publish qualified as Publish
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
import Warpy (Encoded (..))

-- | Limits of the API.
--
-- The four limits of a page ('maxItemCount', 'maxFullItemCount',
-- 'maxOffset', 'defItemCount') are not settings of the store: a store
-- has those of 'maxListItems', 'maxFullListItems', 'maxListOffset' and
-- 'defaultListItems', which 'def' gives, and a builder who wants others
-- changes those constants. They are fields only so that a test can make a
-- page small ("the caps on what one request names" of
-- @Haskoin.Store.IntegrationSpec@): a request that names 5,001 items does
-- not fit in the head of a request. Each is above 0.
data WebLimits = WebLimits
  { -- | maximum number of items in a list response: 'maxListItems'
    maxItemCount :: !Word32,
    -- | maximum number of full transactions in a list response; also the
    -- most items that one request may name in a list (addresses,
    -- extended keys, transaction ids, blocks, heights), and the most
    -- transactions of a history of Blockchain.info: more are refused
    -- ('checkNamed'), where a longer page is cut down: 'maxFullListItems'
    maxFullItemCount :: !Word32,
    -- | maximum offset of a paged query: 'maxListOffset'
    maxOffset :: !Word32,
    -- | number of items in a list response when no limit is given:
    -- 'defaultListItems'
    defItemCount :: !Word32,
    -- | consecutive unused addresses after which xpub derivation stops
    xpubGap :: !Word32,
    -- | seconds without a new transaction before the store is reported
    -- unhealthy
    txTimeout :: !Word64,
    -- | seconds without a new block before the store is reported
    -- unhealthy, when the operator gave one (@--block-timeout@), used as
    -- it is; 'Nothing' for the limit of the chain, which 'blockTimeoutBy'
    -- works out from the network and its block interval
    blockTimeout :: !(Maybe Word64),
    -- | most long requests answered at once: the ceiling of the limit
    -- that adapts to how busy the cores are
    -- ("Haskoin.Store.Web.Admission"); 0 is no admission control at all.
    -- The other inputs of that limit are fixed (@minRequestsPerCore@ and
    -- the others of "Haskoin.Store.Web")
    maxRequests :: !Word32
  }
  deriving (Eq, Show)

-- | The most items in a list, 200,000, a page of @\/mempool@ included.
maxListItems :: Word32
maxListItems = 200000

-- | The most full transactions in a list, 5,000; also the most items that
-- a request may name in a list, and the most transactions of a history of
-- Blockchain.info ('checkNamed'). One cap for every list, the one of full
-- transactions: the answers to 5,000 transaction ids or blocks are as
-- large as a page of 5,000 full transactions, which the server already
-- gives, and 5,000 is many times the longest list that clients of the
-- production servers send.
maxFullListItems :: Word32
maxFullListItems = 5000

-- | The largest @offset@ of a page, 50,000. A page of the pool, which has
-- no @start@, so reaches its first @maxListItems + maxListOffset@
-- transactions, 250,000 ("Haskoin.Store.Web.Mempool").
maxListOffset :: Word32
maxListOffset = 50000

-- | The items of a list when the request gives no @limit@, 100.
defaultListItems :: Word32
defaultListItems = 100

-- | The limits of a page of 'maxListItems' and the others, xpub gap of
-- 32, transaction timeout of 30 minutes, and no block timeout of the
-- operator's, so that the limit follows the chain ('blockTimeoutBy'). No
-- admission control, which the executable turns on with a ceiling from
-- the number of cores.
instance Default WebLimits where
  def =
    WebLimits
      { maxItemCount = maxListItems,
        maxFullItemCount = maxFullListItems,
        maxOffset = maxListOffset,
        defItemCount = defaultListItems,
        xpubGap = 32,
        txTimeout = 3600 `div` 2,
        blockTimeout = Nothing,
        maxRequests = 0
      }

-- | The seconds that the best block of a chain may be older than before
-- the check @blocks@ of @\/health@ fails, when the operator gave no
-- @--block-timeout@: the age past which the node is stuck, by the numbers
-- of @docs\/block-gaps.md@, which says how they were found and what they
-- do not tell apart.
--
-- The question is how likely a node that works is to show such an age.
-- The age of the best block grows until the next block is found, so it
-- reaches the longest gap between two blocks, and the limit must be above
-- the gaps that chance and the miners' habits give once in a thousand
-- years. They are, by the interval at which the next block is
-- waited for (@interval@, in seconds: 'Haskoin.Network.blockInterval' at
-- the height of the next block):
--
-- * ten minutes on Bitcoin and its test networks: 4 hours, as before; the
--   longest gap since 2012 is 2.32 hours;
-- * ten minutes on Bitcoin Cash and its test networks: 8 hours; its
--   difficulty rule lets miners move between chains, and two gaps of
--   nearly 4 hours (2024) are in six years;
-- * one minute on Bitcoin Cash, once the chain has switched: 90 minutes.
--   There is no history of such blocks, and the figure is the ten-minute
--   one scaled a tenth, with margin for what does not scale (the miners'
--   clocks, a time that trails real time).
--
-- Bitcoin never has one-minute blocks, but if a network of it were given a
-- switch, its 4 hours would scale with the interval, to 24 minutes.
blockTimeoutBy :: ChainFamily -> Word32 -> Word64
blockTimeoutBy chain interval = case (chain, interval) of
  (BitcoinCash, 600) -> 8 * 3600
  (BitcoinCash, 60) -> 90 * 60
  (_, i) -> 4 * 3600 * fromIntegral i `div` 600

-- | The limit of the check @blocks@ in force on a network: the operator's
-- (@blockTimeout@ of t'WebLimits') as it is if there is one, else that of
-- 'blockTimeoutBy' for the interval of the block that is waited for. Given
-- the height at which the chain switched to one-minute blocks, if it has
-- ('Haskoin.Network.fasterBlocksHeight'), and the height of the best
-- block: the block waited for is the next one, as in
-- 'Haskoin.Store.Common.nextSubsidy'.
blockTimeoutAt :: WebLimits -> Network -> Maybe H.BlockHeight -> H.BlockHeight -> Word64
blockTimeoutAt limits net switched best =
  fromMaybe (blockTimeoutBy net.chain (blockInterval switched (best + 1))) limits.blockTimeout

-- | What every handler has besides the state that it answers from: the
-- settings of the server, its metrics, the prices, the events, and the
-- link to the node to publish through. It reads nothing of the chain, the
-- pool or the fleet: those come with the t'Pinned' of the request
-- ("Haskoin.Store.Web.Pinned"), which is the only way a handler has to
-- read them.
data WebState = WebState
  { -- | the network of the store
    net :: !Network,
    -- | limits of the API
    limits :: !WebLimits,
    -- | log messages here
    logger :: !Logger,
    -- | URL of the historical price service
    priceHistoryURL :: !String,
    -- | latest prices by currency code
    ticker :: !(TVar (HashMap Text BinfoTicker)),
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe WebMetrics),
    -- | HTTP session for price requests
    session :: !Wreq.Session,
    -- | give a transaction to the node that the store follows, and say
    -- what it answered (@sendNode@ of "Haskoin.Store.Web.ToNode"):
    -- all that a handler has of the node, which it cannot read
    toNode :: !(Tx -> IO Publish.Direct),
    -- | what the last request to each part of the price service gave, with
    -- the times (seconds since 1970) where @\/health@ writes ages
    -- ('priceOutcome', 'priceAges'); 'Nothing' on a store that serves no
    -- endpoint of Blockchain.info, and so asks for no price
    prices :: !(Maybe (TVar PriceHealth)),
    -- | the limit on the long requests answered at once
    admission :: !Admission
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

-- | The pages of a block serialized as in the peer-to-peer protocol, its
-- bytes as they are read: warpy writes them in hexadecimal.
--
-- = From the block files
--
-- The database has the place of the record of every block that the store
-- imports in the node's block files ("Haskoin.Store.BlockFiles"), so the
-- block is read in slices of 256 KiB of the bytes that the node wrote,
-- each page one slice, read when the page is
-- ('Haskoin.Store.Database.BlockPages.blockSlices'). A block whose record
-- is not at its place, as after a crash of the node
-- ("Haskoin.Store.Database.BlockIndex"), is made from its parts: its
-- header and the number of its transactions, then its transactions, each
-- read at its own place in the node's files
-- ("Haskoin.Store.Database.Bodies"), a hundred at a time, with their ids
-- read a page at a time too ('getBlockTxIds'). The first page has
-- transactions too, so that a response does not begin before something of
-- them was read. Both give the same bytes.
--
-- A transaction of the block that cannot be read there is an error that
-- names it, never a block without it: the header says how many there are,
-- and a block with fewer is no block. Raised in the first page, it is a
-- 500; in a later one, it cuts the response short, which a client sees as
-- one that does not end ("Haskoin.Store.Web.Pieces").
rawBlock :: StoreRead -> BlockHead -> IO [IO [ByteString]]
rawBlock q b =
  q.getBlockSlices (H.headerHash b.header) <&> \case
    Just slices -> map (fmap pure) slices
    Nothing -> case map (>>= everyTx) (q.getBlockTxIds pieceSize b) of
      [] -> [return [start]]
      first : more -> ((start :) <$> first) : more
  where
    start = runPutS (serialize b.header >> serialize (VarInt (fromIntegral b.count)))
    everyTx hs =
      q.getManyTxBytes hs >>= \bs -> case [h | (h, Nothing) <- zip hs bs] of
        [] -> return (catMaybes bs)
        missing : _ ->
          throwIO . userError $
            unwords
              [ "The raw block",
                T.unpack (H.blockHashToHex (H.headerHash b.header)),
                "lacks its transaction",
                T.unpack (txHashToHex missing)
              ]

-- | The hex of bytes as stored, such as a transaction in the format of the
-- network: read as they are, and written with the table of haskoin-core's
-- 'hexBuilder'.
rawHex :: ByteString -> Builder
rawHex = hexBuilder . L.fromStrict

-- | A value of its bytes as stored, such as a transaction that the
-- database holds: bytes that do not decode are a fault, raised with what
-- they were meant to be.
decodedOf :: (Serial a) => String -> ByteString -> IO a
decodedOf what bytes =
  either (throwIO . userError . (("A stored " <> what <> " does not decode: ") <>)) return (runGetS deserialize bytes)

-- | A value stored serialized, as an item of a stream whose codec writes it
-- in hexadecimal in a JSON string (haskoin-core's @serialHexJson@): its
-- bytes go out as they are, in hexadecimal, with no decoding and no
-- encoding again. The value is decoded only if something reads it, and
-- bytes that do not decode then are a fault, raised as 'decodedOf' says.
serialEncoded :: (Serial a) => String -> ByteString -> Encoded a
serialEncoded what bytes =
  Encoded
    { bytes = Builder.char7 '"' <> rawHex bytes <> Builder.char7 '"',
      value = either (error . (("A stored " <> what <> " does not decode: ") <>)) id (runGetS deserialize bytes)
    }

-- | Transactions by their hashes, in pieces of 'pieceSize' that are each
-- read with one multi-get. The hashes are those that the request's view
-- gave, of a block or of addresses, and every piece reads the same view:
-- the chain at the request's block and the pool at the version that the
-- request took, which no write of the keeper changes. So each transaction
-- is there, and one that is not is a fault that fails the answer rather
-- than leave the transaction out: a 500 in the first piece, and in a later
-- one a response cut short ("Haskoin.Store.Web.Pieces"). A state that can
-- no longer be read, three moves of the tip later, fails the read of the
-- pool in the same way.
transactionPieces :: StoreRead -> [TxHash] -> [(Int, IO [Transaction])]
transactionPieces q = pieced pieceSize every
  where
    every hs =
      C.getTransactions q hs >>= \ts -> case [h | (h, Nothing) <- zip hs ts] of
        [] -> return (catMaybes ts)
        missing : _ ->
          throwIO . userError $
            unwords ["A list names the transaction", T.unpack (txHashToHex missing), "that its view lacks"]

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
-- @\/events@ ('Haskoin.Store.Web.Events.command').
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
checkDerive :: WebState -> Pinned -> XPubSpec -> Bool -> IO ()
checkDerive st p xs had =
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
    net = st.net
    -- every kind, Taproot too: a kind left out of this list would answer
    -- an empty wallet to a request with the wrong kind
    others = filter (/= xs.deriv) [minBound .. maxBound]
    name = T.unpack . deriveTypeToText
    usedAs d = do
      let addrs =
            map snd . take (fromIntegral p.query.initialGap) $
              maybe [] (\external -> deriveAddresses (deriveFunction net d) external 0) $
                childKey xs.key 0
      any (\b -> b.txs > 0) <$> p.query.getBalances addrs

-- | Turn a start parameter into a position: a transaction, the block of a block
-- hash, a height, or the last block at or before a time.
parseStart ::
  Pinned ->
  Maybe StartParam ->
  IO (Maybe Start)
parseStart _ Nothing = return Nothing
parseStart p (Just s) = case s of
  -- a transaction if there is one with that hash, else a block
  StartParamHash {hash = h} ->
    p.query.getTxData (TxHash h) >>= \case
      Just _ -> return (Just (AtTx (TxHash h)))
      Nothing -> fmap (AtBlock . (.height)) <$> p.query.getBlock (H.BlockHash h)
  StartParamHeight {height = h} -> return (Just (AtBlock (fromIntegral h)))
  StartParamTime {time = q} ->
    fmap (AtBlock . (.height)) <$> C.blockAtOrBefore p.query q

-- | Pagination of a query from request parameters, within the limits for full or short items.
paramToLimits ::
  WebState ->
  Pinned ->
  Bool ->
  LimitsParam ->
  IO Limits
paramToLimits st p full (LimitsParam limitM o startM) = do
  let wl = st.limits
  offset <- checkOffset st o.get
  Limits (validateLimit wl full limitM) offset <$> parseStart p startM

-- | The error for a value of a parameter that does not parse.
invalidParam :: Text -> Text -> Except
invalidParam name t =
  UserError . T.unpack $ "Invalid value for parameter " <> name <> ": " <> t

-- | An offset that a request asks for, as the database takes it. Responds
-- with an error if it is above the maximum of the server ('pageOffset').
checkOffset :: WebState -> Natural -> IO Word32
checkOffset st o = case pageOffset st.limits.maxOffset o of
  Right offset -> return offset
  Left most -> raise st . UserError $ "offset exceeded: " <> show o <> " > " <> show most

-- | Refuse a request that names a list of more items than
-- 'maxFullItemCount', with 400 and the words of an offset
-- past the maximum: @addresses exceeded: 5001 > 5000@. A page can be cut
-- down and the next one asked for; a list that the client named cannot: an
-- answer about some of its items only would be wrong without saying so, so
-- it is refused whole. The items are counted as named, repeats included.
-- One cap for every list, the one of full transactions
-- ('maxFullListItems' says why).
checkNamed :: WebState -> String -> Int -> IO ()
checkNamed st what n
  | toInteger n <= toInteger most = return ()
  | otherwise = raise st . UserError $ what <> " exceeded: " <> show n <> " > " <> show most
  where
    most = st.limits.maxFullItemCount

-- | The best block, if there is one.
bestBlock :: StoreRead -> IO (Maybe BlockData)
bestBlock q = q.getBestBlock >>= maybe (return Nothing) q.getBlock

-- | Limit of a query: the requested one or the default, but no more than
-- the maximum ('pageLimit').
validateLimit :: WebLimits -> Bool -> Maybe LimitParam -> Word32
validateLimit wl full limitM = pageLimit most wl.defItemCount ((.get) <$> limitM)
  where
    most
      | full = wl.maxFullItemCount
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
-- The database never answers a query about an xpub: every answer is of
-- one version of an entry. There is no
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
-- if they do not all say that the cache has them now: that this server
-- does not serve one of them, as a limit of the server that asking again
-- does not lift (400, with the words of the indexer, as the other limits
-- of a request); else the latest @Retry-After@ of those refused (429); or
-- that a job failed (503).
unindexed :: [Answer] -> IO ()
unindexed answers
  | why : _ <- [w | Unserved w <- answers] = throwIO (UserError (T.unpack why))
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
