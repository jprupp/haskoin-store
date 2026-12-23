{-# LANGUAGE RecordWildCards #-}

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
-- the handlers of several areas share (paging, the errors of a missing
-- transaction, the extended public keys through the cache of the
-- fleet). The state that a handler answers from is its @Pinned@
-- ("Haskoin.Store.Web.Pinned"), and this module, like every module of
-- the handlers, imports nothing that could read another.
-- The handlers are split by area as the endpoints of haskoin-core
-- ("Haskoin.Store.Api") are; the server that makes routes of them is
-- "Haskoin.Store.Web".
module Haskoin.Store.Web.State
  ( WebLimits (..),
    defaultWebLimits,
    BlockLimit (..),
    readBlockLimit,
    blockTimeoutAt,
    blockTimeoutBy,
    WebState (..),
    Pricing (..),
    module Haskoin.Store.Web.Pinned,
    WebMetrics (..),
    createMetrics,
    withGaugeIncrease,
    withMetrics,
    Dated (..),
    errStatus,
    encoders,
    rawBlock,
    rawHex,
    decodedOf,
    serialEncoded,
    serialEncodedAs,
    quotedHex,
    encodedList,
    strictBytes,
    sizedBytes,
    transactionPieces,
    priceOutcome,
    priceAges,
    pieceSize,
    derivableOr400,
    checkDerive,
    paramToLimits,
    invalidParam,
    checkOffset,
    heightPast,
    checkNamed,
    BestBlock,
    newBestBlock,
    bestAnswer,
    keptBest,
    madeAnswer,
    answeredAsMade,
    validateLimit,
    saturate,
    blocksAtHeight,
    maxFormBytes,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.STM (TVar)
import Control.DeepSeq (force)
import Control.Exception (evaluate, throwIO)
import Control.Monad (filterM, forM_, when)
import Data.Bits (toIntegralSized)
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder qualified as Builder
import Data.ByteString.Builder.Extra (smallChunkSize, toLazyByteStringWith, untrimmedStrategy)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (Serial (..), runPut)
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Haskoin.Block qualified as H
import Haskoin.Network
import Haskoin.Store.Api.Blocks qualified as Api
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Codec (decodeSmall)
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
import Haskoin.Store.NodeHealth (isRegtest)
import Haskoin.Store.Web.Admission (Admission)
import Haskoin.Store.Web.Paging (pageLimit, pageOffset)
import Haskoin.Store.Web.Pieces (pieced)
import Haskoin.Store.Web.Pinned
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.WebCommon
import Haskoin.Transaction
import Haskoin.Util
import Network.HTTP.Client (Manager)
import Network.HTTP.Types
  ( Status (..),
    status400,
    status404,
    status409,
    status413,
    status500,
    status503,
  )
import Numeric.Natural (Natural)
import System.Metrics.StatsD
import Text.Read (readMaybe)
import Warpy (Encoded (..), Stream, streamEncoded, streamOfEncoded)
import Warpy.Compression (smallestCompressed)
import Warpy.Endpoint (Endpoint (..))
import Warpy.Response (Outgoing (..), Payload (..), Response (..), Streaming (..))

-- | Limits of the API.
--
-- The four limits of a page ('maxItemCount', 'maxFullItemCount',
-- 'maxOffset', 'defItemCount') are not settings of the store: a store
-- has those of @maxListItems@, @maxFullListItems@, @maxListOffset@ and
-- @defaultListItems@, which 'defaultWebLimits' gives, and a builder who wants others
-- changes those constants. They are fields only so that a test can make a
-- page small ("the caps on what one request names" of
-- @Haskoin.Store.IntegrationSpec@): a request that names 5,001 items does
-- not fit in the head of a request. 'hugeItemCount' (@hugeItems@) is a field
-- for a test too: a history of 5,001 transactions is slow to make. Each is
-- above 0.
data WebLimits = WebLimits
  { -- | maximum number of items in a list response: @maxListItems@
    maxItemCount :: !Word32,
    -- | maximum number of full transactions in a list response; also the
    -- most items that one request may name in a list (addresses,
    -- extended keys, transaction ids, blocks, heights), and the most
    -- transactions of a history of Blockchain.info: more are refused
    -- ('checkNamed'), where a longer page is cut down: @maxFullListItems@
    maxFullItemCount :: !Word32,
    -- | maximum offset of a paged query: @maxListOffset@
    maxOffset :: !Word32,
    -- | number of items in a list response when no limit is given:
    -- @defaultListItems@
    defItemCount :: !Word32,
    -- | the items of the longest list of an address, or of several, that is
    -- answered in a slot of the admission control: a longer one is huge, and
    -- takes a turn ("Haskoin.Store.Web.Admission"): @hugeItems@. A list
    -- that the database gives in one page is in hand, and never huge
    hugeItemCount :: !Int,
    -- | consecutive unused addresses after which xpub derivation stops
    xpubGap :: !Word32,
    -- | the most addresses of an xpub that a request reads, of both
    -- chains, used and unused: @defaultXPubMaxAddresses@; 0 for no limit
    -- (@--xpub-max-addresses@)
    xpubMaxAddresses :: !Word32,
    -- | seconds without a new transaction before the store is reported
    -- unhealthy
    txTimeout :: !Word64,
    -- | seconds without a new block before the store is reported
    -- unhealthy (@--block-timeout@): the limit of the chain, none, or a
    -- number of seconds ('BlockLimit')
    blockTimeout :: !BlockLimit,
    -- | most long requests answered at once: the ceiling of the limit
    -- that adapts to how busy the cores are
    -- ("Haskoin.Store.Web.Admission"); 0 is no admission control at all.
    -- The other inputs of that limit are fixed (@minRequestsPerCore@ and
    -- the others of "Haskoin.Store.Web")
    maxRequests :: !Word32
  }
  deriving (Eq, Show)

-- | The limit of the age of the best block, as the operator gave it.
data BlockLimit
  = -- | none given: the limit of the chain, which 'blockTimeoutBy' works out
    -- from the network and its block interval; no limit on regtest
    ChainLimit
  | -- | no limit, whatever the network (@-1@)
    NoLimit
  | -- | most seconds, as given, whatever the chain
    LimitSeconds !Word64
  deriving (Eq, Show)

-- | Read @--block-timeout@ and @BLOCK_TIMEOUT@: a number of seconds, or
-- @-1@ for no limit. Any other negative number is refused, and so is any
-- text that is no whole number.
readBlockLimit :: String -> Either String BlockLimit
readBlockLimit text = case readMaybe text :: Maybe Integer of
  Just (-1) -> Right NoLimit
  Just n
    | n < 0 -> Left "a block timeout is a number of seconds, or -1 for no limit: other negative numbers are refused"
    | n > toInteger (maxBound :: Word64) -> Left "the block timeout is too large"
    | otherwise -> Right (LimitSeconds (fromInteger n))
  Nothing -> Left ("cannot read a block timeout from " <> show text <> ": give seconds, or -1 for no limit")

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

-- | The most addresses of an xpub that a request reads, 65,535 (2^16 - 1),
-- of both chains, used and unused. A wallet's addresses are all derived
-- and read when its tree is built: on the benchmark @xpub-big@ (a chain
-- in memory, 8 cores), 1.4 s with a heap of 0.34 GB for 65,536
-- addresses, and 94 s with 4.3 GB for 1,000,000.
defaultXPubMaxAddresses :: Word32
defaultXPubMaxAddresses = 65535

-- | The items of a list when the request gives no @limit@, 100.
defaultListItems :: Word32
defaultListItems = 100

-- | The items of the longest list that is answered in a slot, 5,000.
hugeItems :: Int
hugeItems = 5000

-- | The limits of a page of @maxListItems@ and the others, xpub gap of
-- 32, @defaultXPubMaxAddresses@, transaction timeout of 30 minutes, and no block timeout of the
-- operator's, so that the limit follows the chain ('blockTimeoutBy'). No
-- admission control, which the executable turns on with a ceiling from
-- the number of cores.
defaultWebLimits :: WebLimits
defaultWebLimits =
  WebLimits
    { maxItemCount = maxListItems,
      maxFullItemCount = maxFullListItems,
      maxOffset = maxListOffset,
      defItemCount = defaultListItems,
      hugeItemCount = hugeItems,
      xpubGap = 32,
      xpubMaxAddresses = defaultXPubMaxAddresses,
      txTimeout = 3600 `div` 2,
      blockTimeout = ChainLimit,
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
-- * ten minutes on Bitcoin and its test networks: 4 hours; the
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

-- | The limit of the check @blocks@ in force on a network, 'Nothing' for
-- none: the operator's (@blockTimeout@ of t'WebLimits') as it is if there
-- is one, else none on regtest, else that of
-- 'blockTimeoutBy' for the interval of the block that is waited for. Given
-- the height at which the chain switched to one-minute blocks, if it has
-- ('Haskoin.Network.fasterBlocksHeight'), and the height of the best
-- block: the block waited for is the next one, as in
-- 'Haskoin.Store.Common.nextSubsidy'.
blockTimeoutAt :: WebLimits -> Network n -> Maybe H.BlockHeight -> H.BlockHeight -> Maybe Word64
blockTimeoutAt limits net switched best = case limits.blockTimeout of
  NoLimit -> Nothing
  LimitSeconds n -> Just n
  ChainLimit
    | isRegtest net -> Nothing
    | otherwise -> Just (blockTimeoutBy net.chain (blockInterval net switched (best + 1)))

-- | What every handler has besides the state that it answers from: the
-- settings of the server, its metrics, the prices, the events, and the
-- link to the node to publish through. It reads nothing of the chain, the
-- pool or the fleet: those come with the t'Pinned' of the request
-- ("Haskoin.Store.Web.Pinned"), which is the only way a handler has to
-- read them.
data WebState (n :: Net) = WebState
  { -- | the network of the store
    net :: !(Network n),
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
    -- | give a transaction to the node that the store follows, and say
    -- what it answered (@sendNode@ of "Haskoin.Store.Web.ToNode"):
    -- all that a handler has of the node, which it cannot read
    toNode :: !(Tx n -> IO Publish.Direct),
    -- | the price service; 'Nothing' on a store that serves no endpoint of
    -- Blockchain.info, which has no HTTP manager and asks for no price
    pricing :: !(Maybe Pricing),
    -- | the limit on the long requests answered at once
    admission :: !Admission,
    -- | the best block as it was last answered
    best :: !(BestBlock n)
  }

-- | What a store that serves the endpoints of Blockchain.info has to ask
-- for prices: the HTTP manager, and what its requests found.
data Pricing = Pricing
  { -- | HTTP manager for price requests
    manager :: !Manager,
    -- | what the last request to each part of the price service gave, with
    -- the times (seconds since 1970) where @\/health@ writes ages
    -- ('priceOutcome', 'priceAges')
    health :: !(TVar PriceHealth)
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
-- @health@ of t'Pricing' made ages.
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
    -- | huge lists that hold a turn
    capTurns :: !StatGauge,
    -- | huge lists that go on after their turn lapsed
    capTurnsLapsed :: !StatGauge,
    -- | requests for huge lists that wait for a turn
    capTurnsWaiting :: !StatGauge,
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
  binfoQaddrpubkey <- d "blockchain_q_addrpubkey"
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
  refused <- newStatCounter s "web.requests_refused" 1
  running <- g "requests_running"
  waiting <- g "requests_waiting"
  capLimit <- g "cap.limit"
  capDelay <- g "cap.delay_us"
  capLateness <- g "cap.lateness_us"
  capUsed <- g "cap.used"
  capRoundTrip <- g "cap.round_trip_us"
  capOverloaded <- g "cap.overloaded"
  capTurns <- g "cap.turns"
  capTurnsLapsed <- g "cap.turns_lapsed"
  capTurnsWaiting <- g "cap.turns_waiting"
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
  WebState n ->
  (WebMetrics -> StatGauge) ->
  IO a ->
  IO a
withGaugeIncrease st gf go =
  case st.metrics of
    Nothing -> go
    Just m -> withGaugeIO (gf m) go

-- | Record how long a handler takes in a timing of the web metrics.
withMetrics ::
  WebState n ->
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
data Dated = Dated !Int64 !C.ByteString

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
errStatus KeyExposure {} = status400

-- | How many pieces of a response are read and encoded at once: one for
-- each core, so that a long answer is encoded on all of them, but no more
-- than eight, which bounds what a response holds to some nine pieces, and
-- leaves cores to other requests on a large machine.
encoders :: IO Int
encoders = min 8 <$> getNumCapabilities

-- | The pages of a block serialized in the node's wire format, its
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
rawBlock :: StoreRead n -> BlockHead -> IO [IO [ByteString]]
rawBlock q b =
  q.getBlockSlices (H.headerHash b.header) <&> \case
    Just slices -> map (fmap pure) slices
    Nothing -> case map (>>= everyTx) (q.getBlockTxIds pieceSize b) of
      [] -> [return [start]]
      first : more -> ((start :) <$> first) : more
  where
    start = runPut (put b.header >> put (VarInt (fromIntegral b.count)))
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

-- | The bytes of a builder in one piece, for what is made in another
-- thread than the one that sends it.
strictBytes :: Builder -> ByteString
strictBytes = L.toStrict . Builder.toLazyByteString

-- | 'strictBytes' of a builder that writes at most about so many bytes. A
-- guess that holds makes one buffer of that size, whose unused end stays
-- with the bytes; what goes past it is written to more buffers, and all of
-- it copied into one piece.
sizedBytes :: Int -> Builder -> ByteString
sizedBytes size = L.toStrict . toLazyByteStringWith (untrimmedStrategy size smallChunkSize) L.empty

-- | A value of its bytes as stored, such as a transaction that the
-- database holds: bytes that do not decode are a fault, raised with what
-- they were meant to be.
decodedOf :: (Serial a) => String -> ByteString -> IO a
decodedOf what bytes =
  either (throwIO . userError . (("A stored " <> what <> " does not decodeSmall: ") <>)) return (decodeSmall bytes)

-- | A value stored serialized, as an item of a stream whose codec writes it
-- in hexadecimal in a JSON string (haskoin-core's @serialHexJson@): its
-- bytes go out as they are, in hexadecimal, with no decoding and no
-- encoding again. The value is decoded only if something reads it, and
-- bytes that do not decode then are a fault, raised as 'decodedOf' says.
serialEncoded :: (Serial a) => String -> ByteString -> Encoded a
serialEncoded what bytes = serialEncodedAs what (quotedHex bytes) bytes

-- | 'serialEncoded' with the JSON given ('quotedHex'), which another thread
-- made.
serialEncodedAs :: (Serial a) => String -> Builder -> ByteString -> Encoded a
serialEncodedAs what json bytes =
  Encoded
    { bytes = json,
      value = either (error . (("A stored " <> what <> " does not decodeSmall: ") <>)) id (decodeSmall bytes)
    }

-- | Bytes in hexadecimal, as a string of JSON.
quotedHex :: ByteString -> Builder
quotedHex bytes = Builder.char7 '"' <> rawHex bytes <> Builder.char7 '"'

-- | The list of an answer, all of it in hand as the JSON of each value,
-- which goes out as it is, with what reads a value from its JSON: only what
-- asks an item for its value runs that, and the server never does. An
-- answer too short to be compressed is sent as one body, like every other
-- short answer: warpy-server cannot tell that a stream is short, and would
-- compress it.
encodedList :: (ByteString -> a) -> [ByteString] -> Stream a
encodedList valueOf found
  | length found + 1 + sum (map C.length found) < smallestCompressed = streamOfEncoded items
  | otherwise = streamEncoded [return items]
  where
    items = [Encoded {bytes = Builder.byteString json, value = valueOf json} | json <- found]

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
transactionPieces :: (KnownNetwork n) => StoreRead n -> [TxHash] -> [(Int, IO [Transaction n])]
transactionPieces q = pieced pieceSize every
  where
    every hs =
      C.getTransactions q hs >>= \ts -> case [h | (h, Nothing) <- zip hs ts] of
        [] -> return (catMaybes ts)
        missing : _ ->
          throwIO . userError $
            unwords ["A list names the transaction", T.unpack (txHashToHex missing), "that its view lacks"]

-- | Transactions in a piece of a list answered piece by piece.
pieceSize :: Int
pieceSize = 100

-- | Answer with 400 if the store cannot derive the addresses of an extended
-- public key, at depth 254 or 255 ('xPubDerivable'), before anything reads
-- its balances. Every request that reads the balances
-- of an xpub checks it: those of @\/xpub@ (@xPubBalsChecked@ of
-- "Haskoin.Store.Web.XPubs"), those of Blockchain.info (@getXBals@ and
-- @binfoBalances@ of "Haskoin.Store.Web.Binfo"), and the filters of
-- @\/events@ ('Haskoin.Store.Web.Events.command').
derivableOr400 :: XPubSpec -> IO ()
derivableOr400 xs = either (throwIO . UserError) return (xPubDerivable xs.key)

-- | Answer with an error if an extended public key has no transactions with
-- the kind of address asked for, but has some with another kind: the request
-- named the wrong kind. Legacy addresses, the default kind, are not checked:
-- a request for them gets an empty wallet, as old clients expect.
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
-- transaction.
checkDerive :: (KnownChain n) => WebState n -> Pinned n -> XPubSpec -> Bool -> IO ()
checkDerive st p xs had =
  when (net.segWit && xs.deriv /= DeriveNormal && not had) $ do
    used <- filterM usedAs others
    forM_ (take 1 used) $ \d ->
      throwIO . UserError $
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
  Pinned n ->
  Maybe StartParam ->
  IO (Maybe Start)
parseStart _ Nothing = return Nothing
parseStart p (Just s) = case s of
  -- a transaction if there is one with that hash, else a block
  StartParamHash {hash = h} ->
    p.query.getTxData (TxHash h) >>= \case
      Just _ -> return (Just (AtTx (TxHash h)))
      Nothing -> fmap (AtBlock . (.height)) <$> p.query.getBlockHead (H.BlockHash h)
  StartParamHeight {height = h} -> return (Just (AtBlock (fromIntegral h)))
  StartParamTime {time = q} ->
    fmap (AtBlock . (.height)) <$> C.blockAtOrBefore (coinbaseOnly True p.query) q

-- | Pagination of a query from request parameters, within the limits for full or short items.
paramToLimits ::
  WebState n ->
  Pinned n ->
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
checkOffset :: WebState n -> Natural -> IO Word32
checkOffset st o = case pageOffset st.limits.maxOffset o of
  Right offset -> return offset
  Left most -> throwIO . UserError $ "offset exceeded: " <> show o <> " > " <> show most

-- | Refuse a Blockchain.info height above 4294967295 (the digits, as
-- 'Haskoin.Store.Data.BinfoHeightPast' keeps them) with 400 and the words of
-- an offset past the maximum. The digits are never read as a number.
heightPast :: Text -> IO a
heightPast d = throwIO . UserError $ "height exceeded: " <> T.unpack d <> " > 4294967295"

-- | Refuse a request that names a list of more items than
-- 'maxFullItemCount', with 400 and the words of an offset
-- past the maximum: @addresses exceeded: 5001 > 5000@. A page can be cut
-- down and the next one asked for; a list that the client named cannot: an
-- answer about some of its items only would be wrong without saying so, so
-- it is refused whole. The items are counted as named, repeats included.
-- One cap for every list, the one of full transactions
-- (@maxFullListItems@ says why).
checkNamed :: WebState n -> String -> Int -> IO ()
checkNamed st what n
  | toInteger n <= toInteger most = return ()
  | otherwise = throwIO . UserError $ what <> " exceeded: " <> show n <> " > " <> show most
  where
    most = st.limits.maxFullItemCount

-- | What was last made of the best block, each with the hash of its block,
-- for the requests after that one.
data BestBlock (n :: Net) = BestBlock
  { -- | the answer of @GET \/block\/best?notx=true@, with no id but that of
    -- its coinbase
    short :: !(IORef (Maybe (H.BlockHash, Outgoing))),
    -- | the answer of @GET \/block\/best@, with the ids of all its
    -- transactions
    whole :: !(IORef (Maybe (H.BlockHash, Outgoing))),
    -- | the block of the second, for the answers that are made of it for
    -- each request
    block :: !(IORef (Maybe (H.BlockHash, BlockData n)))
  }

-- | No best block yet, for a server that starts.
newBestBlock :: IO (BestBlock n)
newBestBlock = BestBlock <$> newIORef Nothing <*> newIORef Nothing <*> newIORef Nothing

-- | The answer of @GET \/block\/best@ to a request, of the block of its
-- pin, with no id but that of its coinbase if the flag is 'True'
-- ('coinbaseOnly'): read and encoded by the first request at that block,
-- and the same bytes for those after it (@ofTip@).
bestAnswer :: (KnownNetwork n) => BestBlock n -> Pinned n -> Bool -> IO Outgoing
bestAnswer best p notx =
  ofTip (if notx then best.short else best.whole) p $
    madeAnswer . Api.getBlockBest.response.send =<< pinnedBlock p notx

-- | The best block of a request, that of its pin, with the ids of all its
-- transactions: read by the first request at that block (@ofTip@).
keptBest :: BestBlock n -> Pinned n -> IO (BlockData n)
keptBest best p = ofTip best.block p (pinnedBlock p False >>= evaluate . force)

-- | The block of the pin of a request, read, as 'bestAnswer' says.
pinnedBlock :: Pinned n -> Bool -> IO (BlockData n)
pinnedBlock p notx = (coinbaseOnly notx p.query).getBlock p.block >>= maybe (throwIO ThingNotFound) return

-- | What is kept of the block of the pin of a request, if it is of that
-- block, or else what the action makes of it, kept for the requests after
-- it. What is kept is right for as long as the tip is that block: every
-- view at a block has the same data of it. Of two requests that make it at
-- once, or at two tips, the last to write is kept, and each answers with
-- what it made.
ofTip :: IORef (Maybe (H.BlockHash, a)) -> Pinned n -> IO a -> IO a
ofTip kept p make =
  readIORef kept >>= \case
    Just (h, a) | h == p.block -> return a
    _ -> do
      a <- make
      writeIORef kept (Just (p.block, a))
      return a

-- | An answer with its body made, to be kept and sent as it is from then on.
madeAnswer :: Outgoing -> IO Outgoing
madeAnswer out = case out.body of
  Bytes bs -> evaluate (L.fromStrict (L.toStrict bs)) >>= \made -> return out {body = Bytes made}
  _ -> return out

-- | An endpoint as the server answers it when its handler gives what the
-- endpoint sends for a value, made already ('madeAnswer'), and not the
-- value.
answeredAsMade :: Endpoint i o -> Endpoint i Outgoing
answeredAsMade = \case
  e@Endpoint {response = r, answerSamples = samples} ->
    e
      { response = r {send = id, receive = \_ _ _ -> Nothing, streaming = NotAStream},
        answerSamples = map r.send samples
      }

-- | Limit of a query: the requested one or the default, but no more than
-- the maximum ('pageLimit').
validateLimit :: WebLimits -> Bool -> Maybe LimitParam -> Word32
validateLimit wl full limitM = pageLimit most wl.defItemCount ((.get) <$> limitM)
  where
    most
      | full = wl.maxFullItemCount
      | otherwise = wl.maxItemCount

-- | The blocks at a height. A height that a block height cannot hold has
-- no block, as any height above the tip: a plain 'fromIntegral' would
-- keep the low bits, and answer for block 0 at @4294967296@.
blocksAtHeight :: StoreRead n -> Natural -> IO [H.BlockHash]
blocksAtHeight q h = maybe (return []) q.getBlocksAtHeight (toIntegralSized h)

-- | The most bytes of a POST form: two lists of the most items that a
-- request may name ('maxFullItemCount'), at 128 bytes an item (the longest
-- is an extended key of 111 characters with a name repeated before it,
-- @activeBech32=…&@: 125), and 4,096 spare. A longer body is refused
-- before it is read whole.
maxFormBytes :: WebLimits -> Int
maxFormBytes limits = 2 * fromIntegral limits.maxFullItemCount * 128 + 4096

-- | A natural number in a type with bounds: the largest of the type if the
-- number is larger. A plain 'fromIntegral' would keep the low bits only, and
-- turn @4294967296@ into @0@ in 32 bits.
saturate :: forall a. (Bounded a, Integral a) => Natural -> a
saturate n = fromIntegral (min n (fromIntegral (maxBound :: a)))
