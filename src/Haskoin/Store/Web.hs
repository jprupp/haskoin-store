{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Web
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- REST API server of Haskoin Store, on warpy-server, WAI and Warp.
--
-- 'runWebSocket' serves the endpoints of "Haskoin.Store.Api" of haskoin-client and
-- a set of endpoints compatible with the Blockchain.info API under
-- @\/blockchain\/@. Responses are JSON. The routes are made of those
-- endpoint values (@webRoutes@), the same values that the Haskell client
-- renders its requests from, and the reference of the API that the server
-- serves at @\/@, @\/swagger.yaml@ and @\/openapi.json@ is generated from
-- them: no path, parameter or parser is written here, and the server, the
-- client and the reference cannot disagree.
--
-- The handlers are in modules by area, as the endpoints of haskoin-client
-- are: "Haskoin.Store.Web.Blocks", "Haskoin.Store.Web.Transactions",
-- "Haskoin.Store.Web.Mempool", "Haskoin.Store.Web.Addresses",
-- "Haskoin.Store.Web.XPubs", "Haskoin.Store.Web.Binfo" and
-- "Haskoin.Store.Web.Health", with what they share in
-- "Haskoin.Store.Web.State". This module is the server: the routes, what
-- wraps a request, the stream of events and the threads of the server.
-- New blocks and mempool transactions are streamed at @\/events@, as lines
-- of JSON or over a WebSocket.
--
-- Limits on the size of responses are those of t'WebLimits'. Errors are
-- returned as JSON with an HTTP status that depends on the 'Except'.
--
-- = Design of the API
--
-- * __One encoding.__ The API speaks JSON, which any language reads, and
--   which compression makes two to six times smaller: zstd for a client
--   that reads it, else gzip ("Warpy.Compression"). A second format would
--   have to be kept in step with the first for every change.
--
-- * __Limits protect the server.__ A single request for every transaction of a
--   busy address could take minutes and gigabytes. t'WebLimits' caps list sizes
--   and offsets, and lower caps apply to full transactions, which are much larger
--   than references.
--
-- * __Health is measured, not assumed.__ The store reports itself unhealthy when
--   lags behind its node, stops receiving blocks, or has lost its node. Load
--   balancers can route around an instance that is still syncing or cannot
--   reach its node.
--
-- * __Slow event clients are dropped.__ Each @\/events@ client gets a bounded
--   queue. A client that falls too far behind is disconnected rather than allowed
--   to make the server buffer events without limit.
--
-- * __Long requests take turns.__ Only so many long requests, lists,
--   whole blocks and xpubs, are answered at once, as many as the cores keep
--   up with ("Haskoin.Store.Web.Admission", "Haskoin.Store.Web.Congestion");
--   the next ones wait in a short line, and are refused with 429 when it
--   stops moving. Lists of more than 5,000 entries ('hugeItemCount') take
--   turns apart from the others, one a core. A store with more to do than
--   its cores can do still answers the simple requests at once.
--
-- * __A request reads one state, and the node is a report.__ What a
--   request reads of the chain, heights and searches by time included,
--   comes from its view of the database at the fleet tip
--   ('Haskoin.Store.Common.chainOf'), never from the store's newest block
--   or its node's best header, which run ahead of the tip. What @\/health@
--   says of the node that the store follows and of the mirror of its
--   mempool comes through t'HealthReads', built in
--   "Haskoin.Store.Manager.Node", so that a test of the server gives its
--   own.
--
-- * __Compatibility endpoints ease migration.__ The @\/blockchain\/@ endpoints
--   follow the Blockchain.info API so that existing wallets can switch to a
--   self-hosted server with few changes.
--
-- * __Handlers are plain functions of one state.__ A handler takes the
--   settings of the server (@WebState@), the state that its request
--   answers from (@Pinned@) and the input of its endpoint, parsed by
--   warpy-server, and returns the output of the endpoint in 'IO' (a long
--   one as a t'Stream' of pages, read as it is written). The @Pinned@ is
--   made for each request in one place (@withPinned@): the view of the database at the fleet tip, the
--   pool in Redis at the version that the request pins, and the balances
--   of an xpub read once for the request ('fleetQuery'), so that
--   everything a request reads is of one state
--   ("Haskoin.Store.Fleet.Member"). It is the only way a handler has to
--   read: @WebState@ holds no database, no Redis, no fleet and no node,
--   and the modules of the handlers import none of the modules that could
--   read one ("Haskoin.Store.Web.Pinned", @docs\/one-fleet.md@, "One
--   state for a request").
--   What wraps a request, its admission, the view of the fleet tip that
--   it reads and its metrics, is warpy-server's @around@ (@aroundWeb@),
--   which runs once the route is found and before its parameters are read,
--   and so admits or refuses a request before any work for it. A handler
--   stops early by throwing an 'Except', which the API's errors of
--   haskoin-core make the response (@webErrors@). There is no monad
--   transformer: a reader monad would hide the state.
module Haskoin.Store.Web
  ( -- * Web
    WebConfig (..),
    laggingBlocks,
    Reads (..),
    Pinned (..),
    ProofReads (..),
    Except (..),
    WebLimits (..),
    defaultWebLimits,
    BlockLimit (..),
    readBlockLimit,
    Cost (..),
    protectAsked,
    asksLittle,
    heldAddresses,
    heldTxs,
    AfterMove (..),
    afterMove,
    answeredAgain,
    admissionSettings,
    unlessHuge,
    untilBodyEnds,
    runWebSocket,
    serveWeb,
    ownedConnections,
    apiLimits,
    rawAddrAt,

    -- * Blockchain.info

    -- * Raw blocks
    rawBlock,
    rawHex,

    -- * The Date header
    Dated,
    newDatedAt,
    dateNowAt,

    -- * Reports
    onChangeWith,

    -- * Health
    ageDeadline,
    rerunOn,
    rerunOnWith,

    -- * Logging
    logIt,
    logItWith,
    ailments,
  )
where

import Control.Concurrent (ThreadId, forkOnWithUnmask, getNumCapabilities, killThread, myThreadId, threadDelay)
import Control.Concurrent.Async (link, race_, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTQueueIO,
    newTVarIO,
    orElse,
    readTQueue,
    readTVar,
    readTVarIO,
    registerDelay,
    retry,
    stateTVar,
    writeTQueue,
    writeTVar,
  )
import Control.Exception (Exception, SomeException, catch, evaluate, fromException, mask_, throwIO, try)
import Control.Exception qualified as E
import Control.Monad (forM, forM_, forever, unless, when)
import Data.Aeson qualified as A
import Data.Aeson.Types (parseMaybe)
import Data.Bifunctor (bimap)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (Serial)
import Data.Foldable qualified as Foldable
import Data.Functor ((<&>))
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub)
import Data.Maybe (catMaybes, isJust, isNothing, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Time.Clock.System (SystemTime (..), getSystemTime, systemToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word32, Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Block qualified as H
import Haskoin.Network (KnownNetwork, Net)
import Haskoin.Store.Api.Addresses qualified as Api
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.Api.Binfo.Query qualified as Api
import Haskoin.Store.Api.Blocks qualified as Api
import Haskoin.Store.Api.Common qualified as Api
import Haskoin.Store.Api.Docs qualified as Api
import Haskoin.Store.Api.Errors qualified as Api
import Haskoin.Store.Api.Events qualified as Api
import Haskoin.Store.Api.Mempool qualified as Api
import Haskoin.Store.Api.Transactions qualified as Api
import Haskoin.Store.Api.XPubs qualified as Api
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Codec (decodeSmall, encodeSmall)
import Haskoin.Store.Common hiding
  ( blockAtOrAfter,
    blockAtOrAfterMTP,
    blockAtOrBefore,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Data
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Exception (bracket, bracket_, finally, onException, tryAny)
import Haskoin.Store.Fleet.Member
  ( Member (..),
    TipMoved (..),
    answeringFrom,
    fleetQuery,
    memberAwaitTip,
    memberEvents,
    memberFreshView,
    memberPoolBody,
    memberProof,
    memberProofIds,
    memberTip,
    setHealthy,
  )
import Haskoin.Store.Fleet.PoolView (PoolView (..))
import Haskoin.Store.Fleet.Proofs (proofValue)
import Haskoin.Store.Fleet.Redis (FleetEvent (..))
import Haskoin.Store.Log
  ( LogLevel (..),
    Logger (..),
    logDebug,
    logError,
    logInfo,
    logWarn,
    withSource,
  )
import Haskoin.Store.Manager
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..))
import Haskoin.Store.Web.Addresses
import Haskoin.Store.Web.Admission
  ( Admission,
    Load (..),
    NeedsTurn (..),
    Refusal (..),
    Report (..),
    Settings (..),
    Turns (..),
    admitted,
    apart,
    loadNow,
    newAdmission,
    orTurned,
    regulate,
    turned,
  )
import Haskoin.Store.Web.Binfo
import Haskoin.Store.Web.Blocks
import Haskoin.Store.Web.Certificates (newPriceSession)
import Haskoin.Store.Web.Config (Feeds (..), Reads (..), WebConfig (..), laggingBlocks)
import Haskoin.Store.Web.Events
import Haskoin.Store.Web.Health
import Haskoin.Store.Web.Mempool
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.Web.State
import Haskoin.Store.Web.ToNode (sendNode)
import Haskoin.Store.Web.Transactions
import Haskoin.Store.Web.XPubs
import Haskoin.Transaction
import NQE
  ( subscribe,
    unsubscribe,
  )
import Network.HTTP.Types
  ( Status (..),
    hContentType,
    methodGet,
    methodHead,
    status429,
    status503,
    statusIsClientError,
    statusIsServerError,
  )
import Network.Socket (SockAddr (SockAddrUnix), Socket)
import Network.Wai
  ( Application,
    Middleware,
    Request (..),
    ResponseReceived,
    mapResponseHeaders,
    responseBuilder,
    responseStatus,
    responseToStream,
  )
import Network.Wai.Handler.Warp
  ( defaultSettings,
    runSettingsSocket,
    setFork,
    setTimeout,
  )
import Network.Wai.Handler.Warp qualified as Warp
import Network.Wai.Handler.WarpTLS (runTLSSocket, tlsSettings)
import Network.Wai.Handler.WebSockets (isWebSocketsReq)
import Network.Wai.Internal (Response (ResponseStream))
import Network.WebSockets
  ( PendingConnection,
    acceptRequest,
    rejectRequestWith,
    sendTextData,
  )
import Network.WebSockets qualified as WebSockets
import Network.WebSockets.Connection.PingPong
  ( PingPongOptions (..),
    defaultPingPongOptions,
    withPingPong,
  )
import Numeric (showFFloat)
import System.Metrics.StatsD
-- Nothing of it is used: the import is what keeps its version bound (package.yaml)
import System.TimeManager ()
import System.Timeout (timeout)
import Warpy.Compression qualified as Compression
import Warpy.Cors qualified as Cors
import Warpy.Endpoint qualified as Warpy
import Warpy.Error qualified as Warpy
import Warpy.OpenApi qualified as OpenApi
import Warpy.Request qualified as Warpy
import Warpy.Server qualified as W
import Warpy.Socket qualified as Warpy
import Warpy.Stream (Stream (..), readingAhead, stream, streamOf, streamUntil)

-- | Run the web server forever on a socket that already listens; the host
-- and port of the configuration are ignored. Binding port 0 and passing the
-- socket gives a free port with no window in which another program can take
-- it, which finding a free port first and binding it later has. The socket
-- may also be a Unix socket, made by the store or passed by systemd
-- ("Haskoin.Store.Web.Listen").
--
-- = HTTPS
--
-- With a certificate and a key in 'tls', the server speaks HTTPS on that
-- socket, and nothing else: TLS 1.2 and 1.3, and HTTP\/2 for clients that
-- ask for it. It is off by default. A public service usually sits behind
-- a proxy that has the certificate, limits requests and spreads them over
-- servers; this is for a server by itself, and for links between machines
-- that should not be in the clear. The files are read when the server
-- starts, so a renewed certificate takes a restart.
runWebSocket :: (KnownNetwork n) => WebConfig n -> Socket -> IO ()
runWebSocket config sock = serveWeb config $ \owned -> case config.tls of
  Nothing -> runSettingsSocket owned sock
  Just (certificate, key) -> runTLSSocket (tlsSettings certificate key) owned sock

-- | Run the web server with a function of Warp that serves an application
-- with the settings given. The application is made by warpy-server of the
-- endpoint values of haskoin-client (@webRoutes@), behind the middleware for
-- logs, the date, compression, the header that lets any origin make
-- requests, and the counts of answers. The settings are Warp's defaults,
-- with connections that are held on the cores in turn and end with the
-- server ('ownedConnections'), and the timeout of a silent connection of
-- the configuration (@idleTimeout@): build on them, and do not start from
-- 'defaultSettings'.
serveWeb :: (KnownNetwork n) => WebConfig n -> (Warp.Settings -> Application -> IO ()) -> IO ()
serveWeb = withWebApplication

-- | Run Warp with settings whose connections are held on the cores in
-- turn, and end when it ends: each connection that is still open then has
-- its thread killed, which closes the connection.
--
-- = Connections that end with the server
--
-- Warp forks a thread for each connection, and stopping Warp stops its
-- loop that accepts them and nothing else: a connection goes on until its
-- client closes it or a request of it fails. A stream of events, which
-- never ends, would wait for events of a server that is gone, and any
-- other request still served would read a store that is closing.
--
-- So each thread of a connection is forked here ('setFork'), and kept in
-- a set while it runs. The parent adds it, under a mask, before the
-- thread may start, so a thread is never running unseen; the thread takes
-- itself out as it ends. This returns once the set is empty: a thread that
-- is killed has cleanups to run, and may have to stop another that answers
-- for it ('apart'), and the store that it reads must not be closed before.
-- Warp's graceful shutdown waits for the connections to end by themselves,
-- and a stream of events does not.
--
-- The threads that are still there after a second are killed again, and so
-- on each second, since Warp's own cleanup may wait for the client. Over
-- TLS it says goodbye, which waits for ever if the client has stopped
-- reading and the socket is full, and then gives the client 5 seconds to
-- close too. Each kill ends one such wait. It does not cut short what the
-- store gives back, a view, a slot or a thread apart: those cleanups cannot
-- be interrupted ("Haskoin.Store.Exception"). A limit on the wait, in place
-- of the kills, would return with a thread that may still read the store.
--
-- Over HTTP\/2 that holds for the thread of the connection alone. The
-- library has told the threads that answer its requests to stop by then,
-- and does not wait for them.
--
-- = Held on the cores in turn
--
-- The thread of each connection starts on the next core and stays there
-- ('forkOnWithUnmask'). When a request arrives, GHC's manager of input and
-- output wakes the thread on its core, and the core then has two threads
-- to run. GHC gives one that is not held to a core that has none, and
-- wakes that core for it. So a connection that is not held runs nearly
-- each request on another core, and pays for one more wake of a thread of
-- the system.
--
-- The price: a request waits for whatever else computes on its core, and
-- cannot go to an idle one. So nothing may compute for long on the thread
-- of a connection: long work runs 'apart', on a thread that is not held.
ownedConnections :: (Warp.Settings -> IO a) -> IO a
ownedConnections run = do
  live <- newTVarIO (Set.empty :: Set ThreadId)
  started <- newIORef (0 :: Int)
  let fork :: ((forall b. IO b -> IO b) -> IO ()) -> IO ()
      fork io = mask_ $ do
        added <- newEmptyMVar
        core <- atomicModifyIORef' started (\count -> (count + 1, count))
        let gone = myThreadId >>= \me -> atomically (modifyTVar' live (Set.delete me))
        t <- forkOnWithUnmask core $ \unmask -> (readMVar added >> io unmask) `E.finally` gone
        atomically (modifyTVar' live (Set.insert t))
        putMVar added ()
      -- it runs where no exception gets in ('finally'), a 'timeout' neither
      end = do
        readTVarIO live >>= mapM_ killThread
        late <- registerDelay 1000000
        ended <- atomically $ (True <$ (readTVar live >>= check . Set.null)) `orElse` (False <$ (readTVar late >>= check))
        unless ended end
  run (setFork fork defaultSettings) `finally` end

-- | The fewest long requests answered at once for each core: the floor of
-- the limit that adapts ("Haskoin.Store.Web.Admission"), where it starts,
-- two a core. Two, not one: a request spends part of its time on the disk
-- and Redis, off its core, and a slot handed to a thread that has yet to
-- run is idle until it does. Never above the ceiling,
-- @maxRequests@ of t'WebLimits'.
minRequestsPerCore :: Int
minRequestsPerCore = 2

-- | The microseconds that a thread ready to run may wait for a core before
-- the limit on long requests comes down, 25 ms: the target of the
-- controller ("Haskoin.Store.Web.Congestion"), which @docs\/congestion-control.md@
-- explains.
targetDelay :: Int
targetDelay = 25000

-- | The long requests that may wait for a slot, 64; more are refused with
-- 429: a bound for safety, which CoDel should leave untouched
-- ("Haskoin.Store.Web.Admission").
requestQueue :: Int
requestQueue = 64

-- | The microseconds that a long request may wait for a slot while the line
-- moves, one second; then it is refused with 429: the other bound for
-- safety ('requestQueue').
requestWait :: Int
requestWait = 1000000

-- | The huge lists answered at once for each core, one: a huge list is read
-- and encoded by several threads and seldom waits for the disk, so a few of
-- them use every core, and more only hold more memory.
hugeTurnsPerCore :: Int
hugeTurnsPerCore = 1

-- | The microseconds that a request for a huge list may wait for its turn,
-- given the seconds that a silent connection lives (@idleTimeout@ of
-- t'WebConfig'): two thirds of them, 20 seconds in the program.
--
-- Warp does not pause that timeout for a request over HTTP\/2, as it does
-- over HTTP\/1.1: one that waited as long would have its stream or its
-- connection cut, with no 429. The last third is for what the request does
-- before it asks for a turn, and for the first byte of an answer whose turn
-- came late.
hugeWait :: Int -> Int
hugeWait idle = idle * 2000000 `div` 3

-- | The microseconds that a huge list keeps its turn while others wait for
-- one, five seconds: many times what the largest takes a client that reads
-- fast.
hugeKeep :: Int
hugeKeep = 5000000

-- | How a server admits the long requests, given its cores, the ceiling of
-- the limit (@maxRequests@ of t'WebLimits') and the seconds that a silent
-- connection lives (@idleTimeout@ of t'WebConfig').
--
-- The huge lists in progress, with a turn or after it lapsed, are never
-- more than the ceiling: as many as could hold a slot if there were no
-- turns, so that slow readers of them have no more requests refused.
admissionSettings :: Int -> Int -> Int -> Settings
admissionSettings cores most idle =
  Settings
    { ceiling = most,
      floor = minRequestsPerCore * cores,
      target = targetDelay,
      room = requestQueue,
      patience = requestWait,
      huge =
        Turns
          { atOnce,
            places = most - atOnce,
            -- as many requests as the slots and their line hold
            askers = requestQueue + most - atOnce,
            longest = hugeWait idle,
            keep = hugeKeep
          }
    }
  where
    atOnce = max 1 (min most (hugeTurnsPerCore * cores))

-- | The seconds that a request may take before the log warns of it, five
-- ('logIt').
slowRequest :: Word32
slowRequest = 5

-- | Run an action with the settings and the application of a server, and
-- the threads that the server needs (prices, health checks, admission,
-- the log of events) for as long as it runs.
withWebApplication :: forall n a. (KnownNetwork n) => WebConfig n -> (Warp.Settings -> Application -> IO a) -> IO a
withWebApplication config serve = do
  ticker <- newTVarIO HashMap.empty
  metrics <- mapM createMetrics config.stats
  -- the HTTP client of the prices of Blockchain.info, the only requests
  -- of the store to the outside, and the authorities it trusts
  -- ("Haskoin.Store.Web.Certificates"); a store without the prices has no
  -- client, loads no certificates, asks for nothing and logs nothing of it
  pricing <-
    if config.noBlockchainInfo
      then return Nothing
      else do
        manager <- newPriceSession config.logger
        health <- newTVarIO PriceHealth {ticker = PriceNotAsked, history = PriceNotAsked}
        return (Just Pricing {manager, health})
  -- the one thing a handler may do with the node: give it a transaction
  let toNode tx = maybe (return Publish.Unavailable) (\rpc -> sendNode config.logger rpc tx) config.nodeRpc
  -- when the newest transaction entered the pool, in seconds, as the
  -- events of the fleet tell it ('feedEvents'), for the check @mempool@
  newestTx <- newTVarIO Nothing
  let prices = (.health) <$> pricing
  best <- newIORef Nothing
  eventLog <- newEventLog
  healthKept <- newHealthKept
  let feeds = Feeds {newestTx, best, eventLog}
  first <- gatherHealth config feeds prices
  -- A member of a fleet takes no turn before its store is known to be
  -- well: its blocks within the lag allowed of its node's best block,
  -- which it must have heard, and no more than 'Haskoin.Store.Fleet.farthest' behind it
  -- ('Haskoin.Store.Fleet.memberWell'). It starts unwell, and the
  -- web server is what says when it is well ('setHealthy').
  let firstWell = memberWellBy first.blocks
  forM_ config.store.fleet $ \member -> atomically (setHealthy member firstWell)
  cores <- getNumCapabilities
  admission <- newAdmission (admissionSettings cores (fromIntegral config.limits.maxRequests) config.idleTimeout)
  bestSent <- newBestBlock
  -- what every handler has besides the state that it answers from: the
  -- settings, metrics and the link to the node, the best block as it was
  -- last answered, and nothing that reads the chain, the pool or the
  -- fleet; a request reads those through the t'Pinned' that 'withPinned'
  -- makes for it
  let st =
        WebState
          { net = config.store.net,
            limits = config.limits,
            logger = config.logger,
            priceHistoryURL = config.priceHistoryURL,
            best = bestSent,
            ..
          }
  readAhead <- encoders
  let warpyRoutes = webRoutes config feeds healthKept st readAhead
      longNames = [r.info.name | r <- warpyRoutes, r.meta.cost == Long || isJust r.meta.longWhen]
  -- the metrics of each long route, by its name
  capStats <- case config.stats of
    Nothing -> return HashMap.empty
    Just s ->
      fmap HashMap.fromList . forM (nub longNames) $ \n ->
        (n,) <$> createCapStats s n
  let refusedBy w = \case
        LineFull -> w.refusedFull
        WaitedTooLong -> w.refusedWaited
        Overloaded -> w.refusedCodel
      millis = round . (* 1000) <$> getPOSIXTime :: IO Int
      -- what wraps a request: 'W.around' runs after the route is found and
      -- before its parameters are read. A light route reads nothing from
      -- the database, and is answered at once, with no view of it: the
      -- stream of events, which never ends, would hold one for as long as
      -- its client listens. A short one is answered from a view of the
      -- fleet tip, and a long one in a slot of the admission controller,
      -- or told that the server is full. One that finds its list huge
      -- ('unlessHuge') gives its slot and its view back, and is answered
      -- from the start in a turn ('orTurned'). The slot is asked for by the
      -- thread of the connection, which also makes and sends the answer if
      -- the request asks for little (@little@ of t'Meta'). Any other long
      -- answer, and each one in a turn, is made and sent by a thread apart
      -- ('apart').
      aroundWeb :: W.Around (Ctx n) Meta
      aroundWeb meta info req respond next0 =
        case costOf meta req of
          -- a report of the store's own state: no pinned state
          Light -> do
            handled <- newIORef False
            next (Ctx st Nothing (return ()) handled False req)
          Short -> scopedW False
          Long -> orTurned admission $ \turn ->
            let stays = not turn && maybe False (`asksLittle` req) meta.little
             in within
                  (if turn then turned admission else admitted admission)
                  (if stays then scopedW turn else apart (scopedW turn))
        where
          -- a long request, let in by a slot or by a turn
          within ::
            ((Refusal -> IO ResponseReceived) -> IO ResponseReceived -> IO ResponseReceived) ->
            IO ResponseReceived ->
            IO ResponseReceived
          within enter act = case (metrics, HashMap.lookup info.name capStats) of
            (Just w, Just m) -> do
              asked <- millis
              let refused why = do
                    incrementCounter m.refused 1
                    incrementCounter (refusedBy w why) 1
                    respond fullW
              enter refused $ do
                entered <- millis
                addTiming m.waited (entered - asked)
                addTiming w.capSojourn (entered - asked)
                bracket_
                  (atomically (modifyTVar' m.inSlot (+ 1)))
                  (atomically (modifyTVar' m.inSlot (subtract 1)))
                  act
                  `finally` (millis >>= \left -> addTiming m.held (left - entered))
            _ -> enter (const (respond fullW)) act
          -- the handler, timed until its answer is sent and, for the
          -- events, counted among the open streams; the view that the
          -- body of a streamed answer reads lasts until the body ends
          -- ('untilBodyEnds')
          next ctx = gauged (timed (next0 ctx (untilBodyEnds respond)))
          timed act = case (metrics, meta.timing) of
            (Just m, Just df) -> do
              began <- millis
              act `finally` (millis >>= \ended -> addTiming (df m) (ended - began))
            _ -> act
          gauged act = if meta.events then withGaugeIncrease st (.events) act else act
          behindW = respond (W.errorResponse webErrors (Api.ApiExcept BehindFleet))
          -- the effect of a write is done once in the request, however
          -- many times it is answered: its t'Once' is made here, outside
          -- of the answers (t'Once')
          scopedW turn = case config.store.fleet of
            Nothing -> behindW
            Just member -> newOnce >>= \o -> sharedW member turn o (3 :: Int) False
          -- as a member of a fleet: from the view at the fleet tip, with the
          -- pool that the fleet shares on top. The tip is taken to be the
          -- one that the member read at its last turn, which saves asking
          -- Redis for it first: the first read of the pool checks it, and a
          -- request that reads none asks Redis for it
          -- when its handler is done ('answeringAt'). So no request is
          -- answered at a tip older than the one that Redis had when it
          -- began. If it is not the tip any more, the request is
          -- answered again, from the tip that Redis has.
          --
          -- A first try takes the view of the pool in memory instead, if it
          -- is fresh ('memberFreshView'): its tip and version, with no read
          -- of Redis for them. A request answered again takes them from
          -- Redis.
          sharedW member turn o tries fresh = do
            view <- if fresh then return Nothing else memberFreshView member
            known <- case view of
              Just v -> return (Just v.tip)
              Nothing | fresh -> return Nothing
              Nothing -> fmap encodeSmall <$> readTVarIO member.tip
            asked <- case known of
              Just tip -> return (Just (Just tip))
              Nothing -> timeout 2000000 (memberTip member)
            case asked of
              Nothing -> behindW
              Just Nothing -> behindW
              Just (Just tip) -> do
                handled <- newIORef False
                let inFleet p confirm = next (Ctx st (Just p) confirm handled turn req)
                    -- a read found the state moved: the request is answered
                    -- again, unless it has begun its answer ('afterMove')
                    moved :: (Exception e) => e -> IO ResponseReceived -> IO ResponseReceived -> IO ResponseReceived
                    moved e again giveUp =
                      readIORef handled >>= \started -> case afterMove started tries of
                        Replay -> again
                        Abort -> throwIO e
                        GiveUp -> giveUp
                try (withPinned config member view tip o inFleet) >>= \case
                  Right (Just sent) -> return sent
                  Right Nothing
                    | not fresh && tries > 0 -> sharedW member turn o (tries - 1) True
                    -- the tip is a block that the store has not imported
                    -- yet: the request waits for it, and the others wait
                    -- in line meanwhile ('memberAwaitTip')
                    | otherwise ->
                        memberAwaitTip member tip >>= \case
                          True -> sharedW member turn o tries True
                          False -> behindW
                  Left TipMoved -> moved TipMoved (sharedW member turn o (tries - 1) True) behindW
      fullW = W.errorResponse webErrors (Api.ServerBusy (Just 1))
      warpyApp =
        either (error . T.unpack . T.unlines) id $
          W.application
            (W.defaultSettings (Api.storeInfo {OpenApi.version = T.pack config.version}) webErrors)
              { W.around = aroundWeb,
                -- a form is read whole, up to what its lists may hold; a longer
                -- body is refused 413 as it is read ('maxFormBytes')
                W.maxFormBytes = maxFormBytes config.limits,
                -- and read a body as a form when its type said so, in any
                -- method
                W.readsForm = const isForm,
                -- a capture that does not parse is the route's parameter,
                -- after its unknown parameters, and answered 404
                W.badCapture = W.RefusedByRoute,
                W.docs =
                  Just
                    W.DocsPaths
                      { W.page = [],
                        W.json = ["openapi.json"],
                        W.yaml = Just ["swagger.yaml"],
                        W.assets = []
                      }
              }
            warpyRoutes
  saidWell <- newIORef Nothing
  -- how many new best blocks the store published, for the health check to
  -- run at each
  newBlock <- newTVarIO (0 :: Int)
  date <- newDated
  -- every loop runs under 'supervised', which logs a failure and starts the
  -- loop again
  let supervise = supervised config.logger
  withAsync (supervise "Prices" (priceUpdater pricing ticker)) $ \_a1 ->
    withAsync (supervise "Health" (healthCheckLoop feeds prices saidWell newBlock)) $ \_a2 ->
      withAsync (supervise "Admission" (admissionLoop metrics capStats admission)) $ \_a5 ->
        withAsync (supervise "Regulate" (regulate admission (reportControl metrics))) $ \_a6 ->
          withAsync (feedEvents config feeds) $ \a3 ->
            link a3 >> do
              let logged = logIt config.logger config.accessLog slowRequest
                  -- a WebSocket goes to its route at once, before the log
                  -- and the rest
                  app req
                    | isWebSocketsReq req = warpyApp req
                    | otherwise =
                        ( logged
                            . dated date
                            . Cors.anyOrigin
                            . headed
                            . compressed
                            . counted metrics
                        )
                          warpyApp
                          req
              ownedConnections (\settings -> serve (setTimeout config.idleTimeout settings) app)
  where
    priceUpdater pricing ticker' =
      forM_ pricing $ \p ->
        price
          (withSource "Price" config.logger)
          config.store.net
          p
          config.tickerURL
          ticker'
    -- The check that the web server runs by itself, for what it says
    -- without a request: the log of its changes of health ('tellHealth'),
    -- and whether the member of the fleet may take its turns
    -- ('setHealthy'). A request of /health works out its own answer, ages
    -- included, when it comes ('handleHealth').
    --
    -- __It runs when what it depends on changes, and at the deadline of an
    -- age.__ Whether the store is healthy depends on the node (its link and
    -- the follower's stop), on the node's best block and the store's, and on
    -- the age of the best block. The first three are state that the store
    -- keeps in STM, and so is whether the mirror says that the mempool is
    -- in sync: after a long move of the chain it says @syncing@ as soon as
    -- the store knows of the move ("Haskoin.Store.Mirror.Run"), and the
    -- log of the check is to say the same at the same moment. The check
    -- reads them in one transaction before it runs,
    -- and waits after it for one to differ ('inputs'), so a change that comes
    -- during the check runs it again at once, and none is lost. The store's
    -- best block is told by the follower ('StoreBestBlock'), which counts it
    -- in the same transaction. The age is the clock alone: the check wakes
    -- when the best block will be older than its limit ('blockTimeoutAt')
    -- ('ageDeadline'), and not before. The member's wellness depends on the
    -- blocks alone ('memberWellBy'), so it never waits for the deadline.
    healthCheckLoop feeds priced saidWell newBlock =
      bracket (subscribe config.store.pub (heard newBlock)) (unsubscribe config.store.pub) $ \_ ->
        rerunOn (inputs newBlock) $ do
          r <- gatherHealth config feeds priced
          tellHealth saidWell (reportHealth r)
          -- a store whose checks fail stops taking its turns as a member
          -- of its fleet, so that it does not hold the others back
          let well = memberWellBy r.blocks
          forM_ config.store.fleet $ \member -> atomically (setHealthy member well)
          return (ageDeadline r.blocks)
    -- what the check depends on, but the clock: the best blocks that the
    -- store published, how it stands with its node, the node's best block
    -- with when the store heard of it, and whether the mempool is in sync
    inputs newBlock = do
      published <- readTVar newBlock
      node <- config.store.nodeHealth.node
      best <- config.store.nodeHealth.nodeBest
      synced <- (.synced) <$> config.store.nodeHealth.mempool
      return (published, node, (\(c, seen) -> (c.height, c.header.timestamp, seen)) <$> best, synced)
    heard newBlock = \case
      StoreBestBlock _ -> modifyTVar' newBlock (+ 1)
      _ -> return ()
    -- A change of health is logged, and nothing while it stays as it was:
    -- what /health answers is otherwise only known to whoever asks it. A
    -- store is not healthy while it syncs, which is no cause for alarm,
    -- so only a store that was healthy gets a warning.
    health' = withSource "Health" config.logger
    tellHealth said h = do
      before <- readIORef said
      writeIORef said (Just h.ok)
      case (before, h.ok) of
        (Just True, False) -> logWarn health' ("No longer healthy: " <> ailments h)
        (Nothing, False) -> logInfo health' ("Not healthy yet: " <> ailments h)
        (Just False, True) -> logInfo health' "Healthy again"
        (Nothing, True) -> logInfo health' "Healthy"
        _ -> return ()
    -- answers are compressed with zstd for a client that says it reads
    -- it, and with gzip for one that reads only that: JSON shrinks several
    -- times over, and zstd takes a quarter of the time of gzip on a long
    -- answer. The middleware also puts @Vary: Accept-Encoding@ on every
    -- answer whose form depends on what the client reads, so that a cache
    -- between the client and the server does not give a compressed answer
    -- to a client that cannot read it; nothing else here touches @Vary@.
    -- The events are left alone: a stream that stays open for hours, of
    -- small events, which would hold a compressor (1.4 MB with zstd) for
    -- each client and save little.
    compressed =
      either (error . T.unpack) id $
        Compression.compressing
          Compression.defaultCompression {Compression.exempt = \req -> pathInfo req == ["events"]}

-- | Give every response the @Date@ header from the store's own clock
-- (@dateNow@), so that Warp does not add its own.
--
-- Warp keeps the date in a value that it makes again once a second and
-- does not compute until a response needs it: the first response of the
-- second computes it, and the others wait for it. When that thread is
-- stopped in the middle, at the end of its time slice on a busy core,
-- every response waits until it runs again. This date is made whole by the
-- first response of each second, which then keeps it for the others
-- (@dateNow@): no response waits for another thread. A thread of its own
-- that made it would wake an idle store twice a second for no response.
dated :: IORef Dated -> Middleware
dated ref app req respond =
  app req $ \res -> dateNow ref >>= \d -> respond (mapResponseHeaders (("Date", d) :) res)

-- | Answer a @HEAD@ as the @GET@ of the same address, with its status and
-- headers and an empty body. A body in pieces is dropped unread, so what
-- it would have fetched is not fetched.
headed :: Middleware
headed app req respond
  | req.requestMethod == methodHead =
      app req {requestMethod = methodGet} $ \res ->
        let (status, headers, _) = responseToStream res
         in respond (responseBuilder status headers mempty)
  | otherwise = app req respond

-- | The @Date@ header of now, to keep for @dateNow@.
newDated :: IO (IORef Dated)
newDated = getSystemTime >>= newDatedAt

-- | @newDated@ at a time given: what a test tells it.
newDatedAt :: SystemTime -> IO (IORef Dated)
newDatedAt t = evaluate (datedAt t) >>= newIORef

-- | The time now as the @Date@ header of HTTP has it: the header kept, if
-- it is of this second, or made whole and kept. Two responses at the start
-- of a second may each make it; both make the same.
dateNow :: IORef Dated -> IO C.ByteString
dateNow ref = getSystemTime >>= dateNowAt ref

-- | @dateNow@ at a time given: what a test tells it.
dateNowAt :: IORef Dated -> SystemTime -> IO C.ByteString
dateNowAt ref now = do
  Dated kept header <- readIORef ref
  if systemSeconds now == kept
    then return header
    else do
      d@(Dated _ made) <- evaluate (datedAt now)
      writeIORef ref d
      return made

-- | The @Date@ header of a time, computed whole.
datedAt :: SystemTime -> Dated
datedAt t = Dated (systemSeconds t) $! C.pack (formatTime defaultTimeLocale "%a, %d %b %Y %H:%M:%S GMT" utc)
  where
    utc = systemToUTCTime t

-- | Report how full the server is to StatsD, in all and the slots and turns
-- that each long route holds, when it changes, and at most once in each period
-- at which the StatsD client flushes ('gaugeGap'). Nothing with StatsD off.
--
-- __Nothing while nothing changes.__ It waits in one STM transaction for
-- the slots or turns taken, or those that wait, to differ from what it
-- sent last; a change that came before the wait began differs already, so
-- none is missed. A gauge keeps its value in StatsD until it is set again,
-- so sending only the changes says the same as sending every second,
-- without waking an idle store each second. The gap after each report
-- keeps a busy store to one report a period.
admissionLoop :: Maybe WebMetrics -> HashMap Text CapStats -> Admission -> IO ()
admissionLoop Nothing _ _ = return ()
admissionLoop (Just m) capStats admission = onChange gaugeGap now send
  where
    now = do
      l <- loadNow admission
      slots <- traverse (readTVar . (.inSlot)) capStats
      return ((l.busy, l.waiting), (l.turns, l.lapsed, l.asking), slots)
    send ((busy, waiting), (turns, lapsed, asking), slots) = do
      setGauge m.running (busy + turns + lapsed)
      setGauge m.waiting (waiting + asking)
      setGauge m.capTurns turns
      setGauge m.capTurnsLapsed lapsed
      setGauge m.capTurnsWaiting asking
      forM_ (HashMap.intersectionWith (,) capStats slots) $ \(c, n) -> setGauge c.running n

-- | Run an action at once, and again each time a state differs from what
-- it was when the action began, or when the microseconds that the action
-- gives are up, forever: the health check of the web server.
--
-- It reads the state in one STM transaction before each run, and waits
-- after it, in another, for the state to differ from that reading: a
-- change that comes during a run, or between the run and the wait, makes
-- the wait return at once, so none is lost, and changes during one run
-- are one. With no time given, nothing but a change wakes it. The time is
-- a wait of GHC's timer manager: a check that comes late under load is
-- harmless, as it decides nothing that a request does not work out again.
rerunOn :: (Eq s) => STM s -> IO (Maybe Int) -> IO a
rerunOn = rerunOnWith threadDelay

-- | 'rerunOn' with the wait for the time that a run gives: a test waits
-- for what it says instead of a clock.
rerunOnWith :: (Eq s) => (Int -> IO ()) -> STM s -> IO (Maybe Int) -> IO a
rerunOnWith pause state run = loopForever $ do
  before <- atomically state
  due <- run
  let changed = atomically (state >>= check . (/= before))
  case due of
    Nothing -> changed
    Just us -> race_ (pause us) changed

-- | Give a value to an action when it differs from the one given last, and
-- the first at once, forever, with at least so many microseconds between
-- two: the reports of @admissionLoop@.
--
-- It waits in one STM transaction for the value to differ, so a change
-- that came before the wait began is seen at once, and nothing wakes
-- while the value stays as it is. Changes within the gap after a report
-- are one: the next report gives the value as it is then.
onChange :: (Eq a) => Int -> STM a -> (a -> IO ()) -> IO b
onChange gap = onChangeWith (threadDelay gap)

-- | @onChange@ with the gap after each report as an action: a test waits
-- for what it says instead of a clock.
onChangeWith :: (Eq a) => IO () -> STM a -> (a -> IO ()) -> IO b
onChangeWith pause read' act = go Nothing
  where
    go sent = do
      v <- atomically $ do
        v <- read'
        when (Just v == sent) retry
        return v
      act v
      pause
      go (Just v)

-- | Microseconds between two reports of the gauges of the web server
-- (@admissionLoop@): the period at which the StatsD client flushes what it
-- aggregates (@flushInterval@ of statsd-rupp, which the store does not
-- change), one second.
gaugeGap :: Int
gaugeGap = (defStatConfig :: StatConfig).flushInterval * 1000

-- | Report a step of the controller of the limit to StatsD
-- ("Haskoin.Store.Web.Congestion"): the limit, the 90th percentile of the
-- delay of the scheduler without the pauses of GHC's collector, which the
-- limit follows, and with them, in microseconds, and whether the line is
-- overloaded, as 1 or 0.
reportControl :: Maybe WebMetrics -> Report -> IO ()
reportControl Nothing _ = return ()
reportControl (Just m) r = do
  setGauge m.capLimit r.limit
  setGauge m.capDelay r.delay
  setGauge m.capLateness r.lateness
  setGauge m.capUsed r.used
  setGauge m.capRoundTrip r.roundTrip
  setGauge m.capOverloaded (if r.overloaded then 1 else 0)

-- | The metrics of one long route under the limit on requests
-- ("Haskoin.Store.Web.Admission"), under @web.cap.\<route\>.*@.
--
-- The totals of @WebMetrics@ say that the server is full, and not with
-- what: which routes hold the slots and for how long, which wait, and
-- which are refused. They also tell a route that is slow from
-- one that waits: the timing of a request ('withMetrics') starts when its
-- handler does, after the wait.
data CapStats = CapStats
  { -- | requests refused
    refused :: !StatCounter,
    -- | milliseconds that a request waited for its slot, zero for most, or
    -- for its turn
    waited :: !StatTiming,
    -- | milliseconds that a request held its slot or its turn, to the last
    -- byte sent
    held :: !StatTiming,
    -- | slots and turns held now, those that lapsed included
    running :: !StatGauge,
    -- | slots and turns held now, which @admissionLoop@ reports when it
    -- changes: a gauge that each request moved up and down would drift with
    -- every datagram lost
    inSlot :: !(TVar Int)
  }

-- | Register the metrics of a long route. Every sample is sent: long
-- requests are few, and one in ten of them would say little.
createCapStats :: Stats -> Text -> IO CapStats
createCapStats s n =
  CapStats
    <$> newStatCounter s (key "refused") 1
    <*> newStatTiming s (key "waited") 1
    <*> newStatTiming s (key "held") 1
    <*> newStatGauge s (key "running") 0
    <*> newTVarIO 0
  where
    key k = T.unpack ("web.cap." <> n <> "." <> k)

-- | Run a loop of the web server for as long as the server runs: an
-- exception that it throws is logged as an error, and the loop starts again
-- a second later. A loop that ends by itself, as one with nothing to do,
-- stays ended.
supervised :: Logger -> Text -> IO a -> IO b
supervised logger name loop =
  tryAny loop >>= \case
    Right _ -> forever (threadDelay maxBound)
    Left e -> do
      logError (withSource name logger) ("The loop stopped, and starts again: " <> T.pack (show e))
      threadDelay 1000000
      supervised logger name loop

-- | Serve the events over a WebSocket that a client asks to open, from
-- where in the log and with the choice that opening it gives
-- ('eventsOpenWith'): refused before it opens if that fails.
--
-- Once it is open, Warp's timeout of a silent connection is paused for
-- it ('Warp.pauseTimeout' of the request), and the pings of the server
-- alone find a client that is gone (@pongTimeout@). Warp closes a
-- connection that sends and receives nothing for its timeout
-- (@idleTimeout@, 30 seconds in the program), which would cut off a client
-- that hears no event for that long, such as one of blocks alone, with no
-- reason given.
serveEventsSocket ::
  (KnownNetwork n) =>
  WebConfig n ->
  Feeds n ->
  WebState n ->
  Request ->
  IO (Either Except (Word64, TVar (Watch n))) ->
  PendingConnection ->
  IO ()
serveEventsSocket config feeds s req open pending =
  (either Left id <$> try open) >>= \case
    Left e -> turnAway pending e
    Right (start, watch) -> do
      conn <- acceptRequest pending
      Warp.pauseTimeout req
      -- websockets only sees pongs while reading, which the
      -- thread that hears the commands does
      withPingPong pingPong conn $ \c ->
        race_ (hear c watch) (tell c watch start) `catch` gone
  where
    pingPong = defaultPingPongOptions {pingInterval = 30, pongTimeout = 60}
    net = s.net
    gap = (chainRead config.store.db).maxGap
    -- a client that leaves is not an error to report
    gone :: WebSockets.ConnectionException -> IO ()
    gone _ = return ()
    -- the commands of the client, until one cannot be done
    hear c watch = do
      message <- WebSockets.receiveDataMessage c
      let read' = case message of
            WebSockets.Text bytes _ -> A.decode bytes >>= parseMaybe A.parseJSON
            WebSockets.Binary _ -> Nothing
      case read' of
        Nothing -> refuse c "Could not read the command"
        Just cmd ->
          try (command net gap (watching config) watch cmd) >>= \case
            Right (Right ()) -> hear c watch
            Right (Left why) -> refuse c why
            Left (_ :: Except) -> refuse c "Could not do the command"
    -- 1008: the message is against what the server allows
    refuse c why = WebSockets.sendCloseCode c 1008 (T.pack why)
    -- the events from a place in the log on, those that the client chose
    tell c watch from =
      atomically (readEvents feeds.eventLog from) >>= \case
        Nothing -> WebSockets.sendClose c ("Event queue full" :: Text)
        Just entries -> do
          forM_ entries $ \e -> do
            wanted <- atomically (stateTVar watch (relevant net gap e.seen))
            when wanted $ sendTextData c (A.encode e.event)
          tell c watch (from + fromIntegral (length entries))

-- | Refuse to open a WebSocket, with an error of the store.
turnAway :: PendingConnection -> Except -> IO ()
turnAway pending e =
  rejectRequestWith
    pending
    WebSockets.defaultRejectRequest
      { WebSockets.rejectBody = L.toStrict (A.encode e),
        WebSockets.rejectCode = statusCode (errStatus e),
        WebSockets.rejectMessage = statusMessage (errStatus e),
        WebSockets.rejectHeaders = [("Content-Type", "application/json")]
      }

-- | Where a client of the events starts reading the log: at the end, or
-- after the event that it says it heard last, named by the hash of its
-- block or transaction. 404 when the log has no event with that hash: the
-- client cannot know what it missed, and has to read what it follows again
-- and listen from the end.
eventsStart :: Feeds n -> Maybe Text -> IO (Either Except Word64)
eventsStart feeds = \case
  Nothing -> Right <$> atomically (eventsEnd feeds.eventLog)
  Just hex -> case (H.hexToBlockHash hex, hexToTxHash hex) of
    (Nothing, Nothing) -> return (Left (UserError "The parameter after is not a hash"))
    (block, tx) -> maybe (Left ThingNotFound) Right <$> atomically (eventsAfter feeds.eventLog block tx)

-- | Write what happens into the log of events for as long as the server
-- runs, each transaction that enters with what the database has of it
-- ('seenOf'), for the clients that choose what they hear about.
--
-- A member of a fleet, as every store is, writes what the fleet tells
-- ('memberEvents'), from the start of what Redis keeps, so
-- that the logs of all the servers of a fleet hold the same events and a
-- client can take up on any of them. Without a fleet, in tests, it writes
-- what the block store publishes.
feedEvents :: (KnownNetwork n) => WebConfig n -> Feeds n -> IO ()
feedEvents config feeds = case own.fleet of
  Just member -> memberEvents member True $ \ms event -> do
    case event of
      FleetEntered _ -> atomically (writeTVar feeds.newestTx (Just (ms `div` 1000)))
      _ -> return ()
    mapM_ happened (fleet event)
  Nothing -> do
    queue <- newTQueueIO
    let listen = mapM_ (writeTQueue queue) . local
    bracket (subscribe own.pub listen) (unsubscribe own.pub) $ \_ ->
      forever $ do
        e <- atomically (readTQueue queue)
        -- without a fleet the store's own clock says when a transaction
        -- entered
        case e of
          Right (_, True) -> getPOSIXTime >>= \t -> atomically (writeTVar feeds.newestTx (Just (round t)))
          _ -> return ()
        happened e
  where
    own = config.store
    local = \case
      StoreBestBlock b -> Just (Left b)
      StoreMempoolNew t -> Just (Right (t, True))
      StoreMempoolDelete t -> Just (Right (t, False))
    fleet = \case
      FleetBlock h -> Left <$> hash h
      FleetEntered h -> Right . (,True) <$> hash h
      FleetLeft h -> Right . (,False) <$> hash h
    hash :: (Serial x) => C.ByteString -> Maybe x
    hash = either (const Nothing) Just . decodeSmall
    fleetBody t m =
      memberPoolBody m t <&> \case
        Right td -> td
        Left TipMoved -> Nothing
    happened = \case
      Left b -> atomically (appendEvent feeds.eventLog (BlockArrived b))
      Right (t, False) -> atomically (appendEvent feeds.eventLog (TxLeft t))
      Right (t, True) -> do
        -- a transaction that cannot be read is told to every client
        -- (and one that the tip kept moving under, as in a reorganisation)
        known <- maybe ((chainRead own.db).getTxData t) (fleetBody t) own.fleet
        atomically (appendEvent feeds.eventLog (TxEntered t (seenOf <$> known)))

-- | Microseconds until the age of the best header, which passes now, will
-- be over its maximum, for the health check to wake then: 'Nothing' for
-- one that fails already, which only an event makes pass again. A
-- deadline further than an 'Int' of microseconds holds (about 290,000
-- years) is that far: the check wakes then, finds the age passing still,
-- and waits again.
ageDeadline :: BlocksHealth -> Maybe Int
ageDeadline b = case b.maxAge of
  -- no limit: the age never fails, so the check never wakes for it
  Nothing -> Just maxBound
  Just limit
    | toInteger b.age <= toInteger limit -> Just (fromInteger (min (toInteger (maxBound :: Int)) (us limit)))
    | otherwise -> Nothing
  where
    us limit = (toInteger limit - toInteger b.age + 1) * 1000000

-- | Middleware that logs every request with its response status. Only an
-- error of the server is logged as one: a request that the server could
-- not answer although nothing was wrong with it (500).
--
-- A request that the client got wrong (400, 404) is the client's error,
-- and a public server gets them all day. A 503 is the server saying that
-- it is not ready, which its health check and its fleet already report.
-- Both are logged for debugging, as successes are; logged as errors they
-- hid the ones that are.
--
-- A request that took a number of seconds or more to answer gets a
-- warning, with how long it took: @slowRequest@ in a store, less in a
-- test of it. That is the one thing
-- about a single request that says something of the server: a query that
-- reads far more than it should, or a database that has become slow. The
-- time runs until the last byte of the response is handed to the
-- connection. A long answer is sent while it is read
-- ("Haskoin.Store.Web.Pieces"), so the time that its status took to make
-- says little: the reads that matter come after it. The price is that a
-- client on a slow line, or a proxy that reads slowly, can make a request
-- slow too. A response cut short, by the client leaving or by a failure,
-- is logged with what it took until then. The stream of events, whose
-- response never ends, is left out.
--
-- With the access log on, every request is logged as information instead
-- of for debugging, with the address of the client and the time it took.
-- It is off by default: a public server has a proxy in front that keeps
-- such a log, and knows the address of the client, where the server sees
-- that of the proxy unless the proxy passes it on in @X-Forwarded-For@.
-- It is for a server that is run without one. A client on a Unix socket
-- ("Haskoin.Store.Web.Listen") has no address and shows as @unix@.
logIt :: Logger -> Bool -> Word32 -> Middleware
logIt = logItWith getMonotonicTimeNSec

-- | 'logIt' with the clock it reads, in nanoseconds: a test moves it
-- instead of waiting.
logItWith :: IO Word64 -> Logger -> Bool -> Word32 -> Middleware
logItWith clock logger access slow app req respond = do
  start <- clock
  app req $ \res -> do
    sent <- respond res `onException` report start res True
    report start res False
    return sent
  where
    report start res cut = do
      took <- subtract start <$> clock
      let s = responseStatus res
          msg = fmtReq req <> ": " <> fmtStatus s <> if cut then ", cut short" else ""
          seconds = T.pack (showFFloat (Just 1) (fromIntegral took / 1e9 :: Double) "")
          millis = T.pack (showFFloat (Just 1) (fromIntegral took / 1e6 :: Double) "")
          client = case lookup "X-Forwarded-For" (requestHeaders req) of
            Just given -> T.strip (T.takeWhile (/= ',') (T.decodeUtf8Lenient given))
            Nothing -> case remoteHost req of
              -- a client on a Unix socket has no address
              SockAddrUnix _ -> "unix"
              a -> T.pack (show a)
      if
        | statusIsServerError s && s /= status503 -> logError logger msg
        | access -> logInfo logger (client <> " " <> msg <> ", " <> millis <> " ms")
        | logger.level <= LevelDebug -> logDebug logger msg
        | otherwise -> return ()
      when (took >= fromIntegral slow * 1_000_000_000 && pathInfo req /= ["events"]) $
        logWarn logger ("Slow request, " <> seconds <> " seconds: " <> msg)

-- | Describe a request for logs.
fmtReq :: Request -> Text
fmtReq req =
  let m = requestMethod req
      v = httpVersion req
      p = rawPathInfo req
      q = rawQueryString req
   in T.decodeUtf8 (m <> " " <> p <> q <> " " <> T.encodeUtf8 (T.pack (show v)))

-- | Describe a response status for logs.
fmtStatus :: Status -> Text
fmtStatus s = T.pack (show (statusCode s)) <> " " <> T.decodeUtf8Lenient (statusMessage s)

-- | What a request to a route may cost the server, roughly. A 'Light' or
-- 'Short' route is answered at once; only so many 'Long' ones run at once
-- ("Haskoin.Store.Web.Admission"), and the next ones wait their turn.
--
-- It is the route that has a cost, and not the request: a list may turn out
-- to have one item, and is 'Long' all the same. Telling by the request
-- would mean reading what it asks for before deciding to, which is the
-- work that a full server is trying not to do.
--
-- One exception, which reads no parameter: a route may say when a request
-- to it is long from its raw query string (@longWhen@ of the route's @Meta@). A post
-- of a transaction is 'Short', and long with @protect=true@, which reads
-- as many transactions and balances as the transaction has inputs and
-- addresses.
--
-- The cost says how a request is admitted. Which thread then answers a
-- long one does depend on the request ('asksLittle').
data Cost
  = -- | answered from memory alone, like a health check
    Light
  | -- | one thing looked up by its key: a transaction, a balance, a block
    Short
  | -- | as much as its parameters ask for: a list, the transactions of a
    -- block, the addresses of an extended public key
    Long
  deriving stock (Eq, Show)

-- | The balances of an xpub for the filters of @\/events@. A filter is not
-- made inside a request, so it reads them with a pinned state of its own,
-- at the fleet tip ('withPinned'), taken again if the tip moves. A store
-- that has no view of the fleet tip, or no Redis, or whose tip keeps
-- moving, fails the filter with a 'ServerError'.
watching :: (KnownNetwork n) => WebConfig n -> XPubSpec -> IO [XPubBal n]
watching config x = go (3 :: Int)
  where
    go n = case config.store.fleet of
      Nothing -> throwIO ServerError
      Just m ->
        memberTip m >>= \case
          Nothing -> throwIO ServerError
          Just tip -> do
            o <- newOnce
            try (withPinned config m Nothing tip o (\p _ -> p.query.xPubBals x)) >>= \case
              Right (Just bals) -> return bals
              Right Nothing | n > 1 -> go (n - 1)
              Left TipMoved | n > 1 -> go (n - 1)
              _ -> throwIO ServerError

-- | Make the state that a request answers from, and answer it: the one
-- place where a t'Pinned' is made.
--
-- It takes the fleet tip that the request took ('answeringFrom'): the view
-- of the store's database at that block, the pool at the version that the
-- store's view of it holds, or else that the first read of the pool pins, and the balances of extended keys read
-- once ('fleetQuery'), with the double-spend proofs and the
-- t'Once' of the request, which it keeps when it is answered again. The
-- handler gets nothing else to read with: no database, no Redis, no
-- member of the fleet ("Haskoin.Store.Web.Pinned"). 'Nothing' if the
-- store has no view of that block.
--
-- The configuration may wrap the reads that it is made of ('wrapReads'):
-- 'return' in a store, and in a test a wrapper that moves the state
-- between two reads.
withPinned ::
  (KnownNetwork n) =>
  WebConfig n ->
  Member n ->
  Maybe PoolView ->
  C.ByteString ->
  Once (Publish.Decision n) ->
  (Pinned n -> IO () -> IO a) ->
  IO (Maybe a)
withPinned config m view tip o action = case decodeSmall tip of
  Left _ -> return Nothing
  Right block ->
    answeringFrom m view tip $ \pin r pool confirm -> do
      given <-
        config.wrapReads
          Reads
            { pool,
              proofs =
                ProofReads
                  { ids = memberProofIds m,
                    proof = fmap (fmap proofValue) . memberProof m
                  }
            }
      query <- fleetQuery m pin r given.pool
      action
        Pinned
          { block,
            query,
            proofs = given.proofs,
            effect = o
          }
        confirm

-- | The pinned state of a request to a route that reads one: every route
-- but the light ones, which 'W.around' answers without one. A route that
-- reads and has none is a fault of the server, and fails loudly.
pinnedOf :: Ctx n -> IO (Pinned n)
pinnedOf ctx = maybe (throwIO (userError "A route that reads the fleet's state was given none")) return ctx.pinned

-- | Where the body of a streamed answer is ('untilBodyEnds').
data BodyState
  = -- | not begun
    BodyWaits
  | -- | running, in this thread
    BodyRuns !ThreadId
  | -- | ended, or never to begin
    BodyEnded
  deriving stock (Eq)

-- | Send an answer, and return only once its body, if it is streamed, has
-- ended or will never begin: the view of the database that the body reads
-- is let go when the handler returns, and a body that read it after that
-- would read a view that is released.
--
-- On HTTP\/1.1, Warp runs the body inside @respond@, in the thread of the
-- request, and this changes nothing. On HTTP\/2, which Warp speaks to a
-- client that asks for it (by TLS, or by the preface of HTTP\/2 on plain
-- TCP), the library @http2@ runs the body in a thread of its own
-- (@sendStreaming@ of @Network.HTTP2.Server.Worker@), and @respond@
-- returns when the sender is done with the stream
-- (@syncWithSender'@ of @Network.HTTP2.H2.Sync@): at the end of the body,
-- but also as soon as the stream is closed, by a reset of the client or a
-- timeout, with the body still running or not begun. So when @respond@
-- returns, a body that runs is stopped, and waited for; one that has not
-- begun never will.
--
-- An answer that is not streamed has no body to wait for, and is sent as
-- it is: a file keeps the way Warp sends files.
untilBodyEnds :: (Response -> IO a) -> Response -> IO a
untilBodyEnds respond = \case
  ResponseStream status headers body -> do
    state <- newTVarIO BodyWaits
    let held write flush = E.mask $ \restore -> do
          me <- myThreadId
          begins <-
            atomically $
              readTVar state >>= \case
                BodyWaits -> True <$ writeTVar state (BodyRuns me)
                _ -> return False
          when begins $
            restore (body write flush) `E.finally` atomically (writeTVar state BodyEnded)
    respond (ResponseStream status headers held) `E.finally` stopped state
  other -> respond other
  where
    stopped state = do
      me <- myThreadId
      running <-
        atomically $
          readTVar state >>= \case
            BodyWaits -> Nothing <$ writeTVar state BodyEnded
            BodyRuns t -> return (Just t)
            BodyEnded -> return Nothing
      forM_ running $ \t -> when (t /= me) $ do
        killThread t
        atomically (readTVar state >>= check . (== BodyEnded))

-- | What a request does when a read found that the state it answers from
-- moved: the fleet tip (@TipMoved@).
data AfterMove
  = -- | answer it again from the start, from the new state
    Replay
  | -- | its answer has begun: the client has a status, maybe bytes, of the
    -- old state, and a second answer would follow them on the connection.
    -- The move is thrown on, and Warp cuts the connection short
    Abort
  | -- | it was answered again as many times as it may be: answer an error
    GiveUp
  deriving stock (Eq, Show)

-- | What a request does after a move ('AfterMove'), from whether its
-- answer has begun (the flag @handled@ of @Ctx@, set when the handler
-- has its answer, or the first piece of an answer in pieces) and how many
-- more times it may be answered. Both moves go through it, so that no
-- move can have a request answered twice on one connection.
afterMove :: Bool -> Int -> AfterMove
afterMove started tries
  | started = Abort
  | tries > 0 = Replay
  | otherwise = GiveUp

-- | What @withWebApplication@ needs to know of a route of warpy, beside
-- what warpy-server knows of it ('W.RouteInfo'): its cost, which decides
-- how it is admitted, the timing of an answer in pieces, which lasts until
-- its last piece is sent, and whether it is a stream of events, which the
-- gauge of events counts for as long as it lasts.
data Meta = Meta
  { cost :: !Cost,
    timing :: !(Maybe (WebMetrics -> StatTiming)),
    events :: !Bool,
    -- | when a request to a route that is not 'Long' is long all the
    -- same, told from its raw query string before its parameters are read
    -- (@POST \/transactions?protect=true@): see 'Cost'
    longWhen :: !(Maybe (Request -> Bool)),
    -- | the parameters that list what a request to a 'Long' route names,
    -- each with the most that it may name, if the thread of the connection
    -- answers one that asks for little ('asksLittle'); 'Nothing' if a
    -- thread apart answers them all
    little :: !(Maybe [(C.ByteString, Int)])
  }

-- | The cost of a request to a route: that of the route, or 'Long' when
-- its 'longWhen' says so.
costOf :: Meta -> Request -> Cost
costOf meta req = case meta.longWhen of
  Just long | long req -> Long
  _ -> meta.cost

-- | A request that asks for protection (@protect=true@, in the words that
-- its codec reads: exactly @true@), which reads the parents of the inputs
-- and the balances of the addresses of its transaction.
protectAsked :: Request -> Bool
protectAsked req = ("protect", Just "true") `elem` queryString req

-- | Whether a long request asks for so little that the thread of its
-- connection, which is held on a core, may answer it: it has each of these
-- parameters once, with no more items than the number beside it, and it
-- skips nothing (@offset@), since what is skipped is read too.
--
-- The answer may still be long: a few addresses can have a huge list. Its
-- first pages are then read here, and the rest in a turn, on a thread
-- apart ('unlessHuge').
--
-- It is told from the query alone. So a request that brings a form is not
-- little, whatever its query says: the body can name anything, and is yet
-- to be read.
asksLittle :: [(C.ByteString, Int)] -> Request -> Bool
asksLittle lists req =
  not (isForm (lookup hContentType (requestHeaders req)))
    && isNothing (lookup "offset" query)
    && all few lists
  where
    query = queryString req
    few (name, most) = case [value | (key, value) <- query, key == name] of
      [Just items] -> C.count ',' items < most
      _ -> False

-- | The most addresses that a request may name and be answered on the
-- thread of its connection ('asksLittle').
heldAddresses :: Int
heldAddresses = 100

-- | The most transactions that a request may name and be answered on the
-- thread of its connection ('asksLittle'): those of a list too short to be
-- shared with other cores ('fewestShared'). Staying on that thread is there
-- to save the wake of another core, which is little beside the work of a
-- longer list, and which sharing does anyway.
--
-- It is far below 'heldAddresses' because a transaction can be large, and
-- a list of them is read, encoded and compressed whole, as one piece: 100
-- of 100 kB each are 20 MB of hexadecimal.
heldTxs :: Int
heldTxs = fewestShared - 1

-- | Whether a request with this content type brings a form, whose fields are
-- parameters like those of its query.
isForm :: Maybe C.ByteString -> Bool
isForm = (== Just "application/x-www-form-urlencoded")

-- | What 'W.around' gives the handler of a route of warpy: the settings of
-- the server, the state that it answers from (for a route that is not
-- light), with the t'Once' through which a write does its effect, made
-- once for the request and kept when it is answered again, what to run
-- once it has answered to confirm that the tip did not move under it, the
-- flag that says that it has answered, whether it may answer a huge list,
-- and the request, which the log of an error names.
data Ctx (n :: Net) = Ctx
  { state :: WebState n,
    -- | the state that the request answers from; 'Nothing' for a report of
    -- the store's own state (a route that is light), which reads none
    pinned :: Maybe (Pinned n),
    confirm :: IO (),
    handled :: IORef Bool,
    -- | whether the request has a turn, and may answer a huge list
    -- ('unlessHuge')
    turn :: Bool,
    request :: Request
  }

-- | The errors of the API ('Api.storeErrors'), with those of the handlers
-- of the store beside 'Except'. What has a request answered again
-- ('answeredAgain') is thrown on, to 'W.around'.
webErrors :: Warpy.Errors Api.ApiError
webErrors =
  Api.storeErrors
    { Warpy.caught = caughtError,
      Warpy.internal = \e ->
        if answeredAgain e then throwIO e else return (Api.ApiExcept ServerError)
    }

-- | The error of the API that an exception of a handler is, if it is one.
caughtError :: SomeException -> Maybe Api.ApiError
caughtError e
  | Just x <- fromException e = Just (Api.ApiExcept x)
  | otherwise = Nothing

-- | Whether an exception says that a request is to be answered again: the
-- tip moved under it (@sharedW@ of @withWebApplication@), or its list is
-- huge and it has no turn ('orTurned').
answeredAgain :: SomeException -> Bool
answeredAgain e = isJust (fromException e :: Maybe TipMoved) || isJust (fromException e :: Maybe NeedsTurn)

-- | The stream of a list, given the entries of the longest that is not huge
-- ('hugeItemCount') and whether the request has a turn: without one, a huge
-- list throws t'NeedsTurn'.
--
-- What a request asks for does not say how long its list is: a wallet asks
-- for all the outputs of its addresses with no limit, and most have a few.
-- So the pages are read, before the answer begins, until they end or hold
-- too many; the stream then gives those pages without reading them again.
-- A list in hand is one page at most, and never huge.
unlessHuge :: Int -> Bool -> Stream a -> IO (Stream a)
unlessHuge most turn = \case
  Paged k pages | not turn -> Paged k <$> small 0 pages
  PagedEncoded k pages | not turn -> PagedEncoded k <$> small 0 pages
  s -> return s
  where
    small :: Int -> [IO (Maybe [b])] -> IO [IO (Maybe [b])]
    small _ [] = return []
    small before (page : more) =
      page >>= \case
        Nothing -> return [return Nothing]
        Just xs
          | n > most -> throwIO NeedsTurn
          | otherwise -> (return (Just xs) :) <$> small n more
          where
            n = before + length xs

-- | Count the errors that the routes of warpy answer: a 429 is refused,
-- another 4xx a client error, a 5xx a server error. The 503 of @\/health@ is an answer, not an error.
counted :: Maybe WebMetrics -> Middleware
counted Nothing app req respond = app req respond
counted (Just m) app req respond = app req $ \res -> do
  let s = responseStatus res
  unless (pathInfo req == ["health"] && s == status503) $
    if
      | s == status429 -> incrementCounter m.refused 1
      | statusIsClientError s -> incrementCounter m.clientErrors 1
      | statusIsServerError s -> incrementCounter m.serverErrors 1
      | otherwise -> return ()
  respond res

-- | Run the handler of a route of warpy: an error of the store thrown on to
-- be answered, any other logged with the request and answered as a
-- 'ServerError'; and once it has answered, the tip confirmed and the
-- request marked as answered.
guardW :: Ctx n -> IO a -> IO a
guardW ctx act =
  tryAny act >>= \case
    Right x -> answered >> return x
    Left e
      | answeredAgain e -> throwIO e
      | isJust (caughtError e) -> answered >> throwIO e
      | otherwise -> do
          logError ctx.state.logger $ fmtReq ctx.request <> ": " <> T.pack (show e)
          answered
          throwIO ServerError
  where
    answered = ctx.confirm >> writeIORef ctx.handled True

-- | 'guardW' for an answer in pieces, whose first piece is read before the
-- status is sent: the request has answered once that piece is read.
guardFirst :: Ctx n -> IO [IO a] -> IO [IO a]
guardFirst ctx make =
  tryAny make >>= \case
    Left e -> guardW ctx (throwIO e)
    Right [] -> guardW ctx (return [])
    Right (first : rest) -> return (guardW ctx first : rest)

-- | 'guardW' for a stream: one in pages as 'guardFirst', one in hand as a
-- whole answer.
guardStream :: Ctx n -> IO (Stream a) -> IO (Stream a)
guardStream ctx make =
  tryAny make >>= \case
    Left e -> guardW ctx (throwIO e)
    Right (Paged k pages) -> Paged k <$> guardFirst ctx (return pages)
    Right (PagedEncoded k pages) -> PagedEncoded k <$> guardFirst ctx (return pages)
    Right s -> guardW ctx (return s)

-- | 'guardStream' for an answer that is one of two streams, as the request
-- chooses: a block of Blockchain.info in JSON or in hexadecimal.
guardChoice :: Ctx n -> IO (Either (Stream a) (Stream b)) -> IO (Either (Stream a) (Stream b))
guardChoice ctx make =
  tryAny make >>= \case
    Left e -> guardW ctx (throwIO e)
    Right (Left s) -> Left <$> guardStream ctx (return s)
    Right (Right s) -> Right <$> guardStream ctx (return s)

-- | Give a route another action, for a route whose answer the forms of
-- warpy-server do not make: its headers chosen by the request, or a
-- WebSocket refused before it opens.
withAction :: W.Action (Ctx n) -> W.Route (Ctx n) m -> W.Route (Ctx n) m
withAction a r = r {W.action = a}

-- | The routes of the API, made of the endpoint values of haskoin-client
-- ("Haskoin.Store.Api"), each with its cost and its handler. A handler
-- gets the request parsed, and answers from the state that 'W.around'
-- gives it; answers in pages are read up to so many pages ahead.
--
-- A long route is answered on a thread apart, unless it is one of those
-- marked @asking@, with the parameters that list what a request names: the
-- thread of the connection answers a request to them that asks for little
-- ('asksLittle').
--
-- A route is of one of three kinds, chosen here:
--
-- * __a read__ (@short@, @long@, @streamed@, @inTurns@, @listed@): it
--   answers from its t'Pinned', and is answered again from the start, from
--   a new one, when a read finds the tip moved (@computed@: a read that
--   reads nothing, a sum of its input);
-- * __a write__ (@write@: @POST \/transactions@): it may
--   read the view for its check, and does its effect once in the request
--   (t'Once'), however many times the request is answered;
-- * __a report__ (@light@: @\/health@, @\/dbstats@, the events): it reads
--   the store's own state, not the fleet's, and is answered at once. It
--   gets no t'Pinned', and is given what it reads of the store here.
webRoutes ::
  forall n. (KnownNetwork n) => WebConfig n -> Feeds n -> HealthKept -> WebState n -> Int -> [W.Route (Ctx n) Meta]
webRoutes config feeds healthKept st n =
  [ short (answeredAsMade (Api.getBlockBest @n)) handleBlockBest,
    shortList Api.getBlockHeight handleBlockHeight,
    short Api.getBlockTime handleBlockTime,
    short Api.getBlockMTP handleBlockMTP,
    short Api.getBlock handleBlock,
    short Api.getTx handleTx,
    short Api.getTxRaw handleTxRaw,
    write protectAsked Api.postTx publishTx,
    asking [] $ inTurns (.addressTx) (Api.getAddrTxs lims) handleAddrTxs,
    short Api.getAddrBalance handleAddrBalance,
    asking [] $ inTurns (.addressUnspent) (Api.getAddrUnspent lims) handleAddrUnspent,
    longList Api.getAddrTokens handleAddrTokens,
    longList Api.getTokenHolders handleTokenHolders,
    longList (Api.getTokenUnspent lims) handleTokenUnspent,
    longList (Api.getTokenTxs lims) handleTokenTxs,
    light healthEndpoint (handleHealth config feeds healthKept),
    longList Api.getMempool handleMempool,
    longList Api.getDsProofs dsProofs,
    short Api.getDsProof dsProof,
    longList Api.getBlocks handleBlocks,
    streamed Long (.blockRaw) (Api.getBlockRaw net) handleBlockRaw,
    streamed Long (.blockRaw) (Api.getBlockBestRaw net) handleBlockBestRaw,
    longList Api.getBlockLatest handleBlockLatest,
    longList Api.getBlockHeights handleBlockHeights,
    streamed Long (.blockRaw) Api.getBlockHeightRaw handleBlockHeightRaw,
    streamed Long (.blockRaw) (Api.getBlockTimeRaw net) handleBlockTimeRaw,
    streamed Long (.blockRaw) (Api.getBlockMTPRaw net) handleBlockMTPRaw,
    asking [("txids", heldTxs)] $ streamed Long (.tx) Api.getTxs handleTxs,
    asking [("txids", heldTxs)] $ streamed Long (.txRaw) Api.getTxsRaw handleTxsRaw,
    listed (.txBlock) Api.getTxsBlock handleTxsBlock,
    streamed Long (.txBlockRaw) Api.getTxsBlockRaw handleTxsBlockRaw,
    long (Api.getTxAfter net) handleTxAfter,
    asking [("addresses", heldAddresses)] $ inTurns (.addressTx) (Api.getAddrsTxs lims) handleAddrsTxs,
    listed (.addressTxFull) (Api.getAddrTxsFull lims) handleAddrTxsFull,
    listed (.addressTxFull) (Api.getAddrsTxsFull lims) handleAddrsTxsFull,
    asking [("addresses", heldAddresses)] $ longList Api.getAddrsBalance handleAddrsBalance,
    asking [("addresses", heldAddresses)] $ inTurns (.addressUnspent) (Api.getAddrsUnspent lims) handleAddrsUnspent,
    eventsRoute,
    eventsSocketRoute,
    light dbStatsEndpoint (dbStats config.store.db),
    long (Api.getXPub net) handleXPub,
    longList (Api.getXPubTxs net lims) handleXPubTxs,
    listed (.xpubTxFull) (Api.getXPubTxsFull lims) handleXPubTxsFull,
    longList Api.getXPubBalances handleXPubBalances,
    longList (Api.getXPubUnspent lims) handleXPubUnspent
  ]
    <> maybe [] binfoRoutes st.pricing
  where
    net = st.net
    lims = apiLimits st.limits
    -- the endpoints of Blockchain.info exist only on a store with prices
    binfoRoutes pricing =
      [ long Api.getBinfoMultiAddr binfoMultiAddr,
        long Api.getBinfoBalance binfoBalances,
        long Api.getBinfoRawAddr binfoRawAddr,
        long (rawAddrAt "address" Api.getBinfoRawAddr) binfoRawAddr,
        long (rawAddrAt "xpub" Api.getBinfoRawAddr) binfoRawAddr,
        long Api.getBinfoUnspent binfoUnspents,
        short Api.getBinfoRawTx binfoTx,
        binfoBlockRoute,
        short Api.getBinfoLatest binfoLatest,
        long Api.getBinfoMempool binfoMempoolTxs,
        binfoBlocksRoute,
        longList (Api.getBinfoBlocksDay net) binfoBlocksDay,
        longList Api.getBinfoHistory (binfoHistory pricing),
        computed Api.getAddressHash binfoAddressHash,
        computed Api.getHashAddress binfoHashAddress,
        computed Api.getPubKeyAddress binfoPubKeyAddress,
        short Api.getAddressPubKey binfoPubKeyOf,
        computed Api.getPubKeyHash binfoPubKeyHash,
        short Api.getBlockCount binfoBlockCount,
        short Api.getLatestHash binfoLatestHash,
        short Api.getBlockSubsidy binfoSubsidy,
        short (Api.getTotalOutput net) binfoTotalOut,
        short (Api.getTotalInput net) binfoTotalInput,
        short (Api.getTxFee net) binfoTxFee,
        short Api.getTxResult binfoTxResult,
        long Api.getReceivedByAddress binfoReceived,
        long Api.getSentByAddress binfoSent,
        short Api.getAddressBalance binfoAddrBalance,
        long Api.getAddressFirstSeen binfoFirstSeen
      ]
    -- a report of the store's own state, answered at once, with no pinned
    -- state ('handleHealth', 'dbStats', given what they read of the store)
    light :: Warpy.Endpoint i o -> (WebState n -> i -> IO o) -> W.Route (Ctx n) Meta
    light e h = W.withMeta (Meta Light Nothing False Nothing Nothing) (W.serveWith e (\ctx i -> guardW ctx (h ctx.state i)))
    -- a long route of which the thread of the connection answers a request
    -- that asks for little, by the parameters that list what it names
    asking :: [(C.ByteString, Int)] -> W.Route c Meta -> W.Route c Meta
    asking lists r = r {W.meta = r.meta {little = Just lists}}
    -- routes of a whole answer from the pinned state, by their cost
    short, long :: Warpy.Endpoint i o -> (WebState n -> Pinned n -> i -> IO o) -> W.Route (Ctx n) Meta
    short = whole Short Nothing
    long = whole Long Nothing
    whole c l e h =
      W.withMeta (Meta c Nothing False l Nothing) $
        W.serveWith e (\ctx i -> guardW ctx (pinnedOf ctx >>= \p -> h ctx.state p i))
    -- a route that writes: its handler does its effect through the t'Once'
    -- of its t'Pinned', and a request answered again does it no more; it
    -- is short, and long when its request says so
    write :: (Request -> Bool) -> Warpy.Endpoint i o -> (WebState n -> Pinned n -> i -> IO o) -> W.Route (Ctx n) Meta
    write l = whole Short (Just l)
    -- a route of a sum that reads nothing, such as an address of a hash:
    -- answered as the short ones, and given no state to read
    computed :: Warpy.Endpoint i o -> (WebState n -> i -> IO o) -> W.Route (Ctx n) Meta
    computed e h = short e (\s _ -> h s)
    -- routes of a stream read a page at a time while it is written, so
    -- many pages ahead, timed until the last is sent
    streamed ::
      Cost ->
      (WebMetrics -> StatTiming) ->
      Warpy.Endpoint i (Stream o) ->
      (WebState n -> Pinned n -> i -> IO (Stream o)) ->
      W.Route (Ctx n) Meta
    streamed c df e h =
      W.withMeta (Meta c (Just df) False Nothing Nothing) $
        W.serveWith e (\ctx i -> guardStream ctx (pinnedOf ctx >>= \p -> readingAhead n <$> h ctx.state p i))
    -- routes of a stream that may be a huge list, then answered in a turn
    inTurns ::
      (WebMetrics -> StatTiming) ->
      Warpy.Endpoint i (Stream o) ->
      (WebState n -> Pinned n -> i -> IO (Stream o)) ->
      W.Route (Ctx n) Meta
    inTurns df e h =
      W.withMeta (Meta Long (Just df) False Nothing Nothing) $
        W.serveWith e $ \ctx i ->
          guardStream ctx $
            pinnedOf ctx >>= \p -> h ctx.state p i >>= fmap (readingAhead n) . unlessHuge st.limits.hugeItemCount ctx.turn
    -- routes of lists of transactions read a part at a time
    listed ::
      (WebMetrics -> StatTiming) ->
      Warpy.Endpoint i (Stream (Transaction n)) ->
      (WebState n -> Pinned n -> i -> IO [(Int, IO [Transaction n])]) ->
      W.Route (Ctx n) Meta
    listed df e h = streamed Long df e (\s p i -> stream . map snd <$> h s p i)
    -- routes of a list from the pinned state, bounded by the limits of the
    -- server: its items read whole, in hand
    shortList,
      longList ::
        Warpy.Endpoint i (Stream o) -> (WebState n -> Pinned n -> i -> IO [o]) -> W.Route (Ctx n) Meta
    shortList e h = short e (\s p i -> streamOf <$> h s p i)
    longList e h = long e (\s p i -> streamOf <$> h s p i)
    -- a block of Blockchain.info: in JSON, in parts (the block, then its
    -- transactions), or in hexadecimal, as the request chooses; warpy sets
    -- the content type of each
    binfoBlockRoute =
      W.withMeta (Meta Long (Just (.binfoBlockRaw)) False Nothing Nothing) $
        W.serveWith
          Api.getBinfoBlock
          ( \ctx i ->
              guardChoice ctx $
                pinnedOf ctx >>= \p -> bimap (readingAhead n) (readingAhead n) <$> binfoBlockOf ctx.state p i
          )
    binfoBlocksRoute = streamed Long (.binfoBlockHeight) Api.getBinfoBlockHeight binfoBlocksAt
    -- the line stream of events, which a client may hold for days: its
    -- headers are sent at once, and then each event as it comes
    eventsRoute =
      let e = Api.getEvents
       in W.withMeta (Meta Light Nothing True Nothing Nothing) (W.serveWith e (eventLines config feeds))
    -- the events over a WebSocket, refused before it opens
    -- ('serveEventsSocket')
    eventsSocketRoute =
      let e = Api.eventsSocket
       in W.withMeta (Meta Light Nothing True Nothing Nothing) $
            withAction
              ( W.Socket $ \ctx inc ->
                  (\r -> return (serveEventsSocket config feeds ctx.state ctx.request (eventsOpenWith config feeds r)))
                    <$> Warpy.parseRequest e.request inc
              )
              (W.serveSocketWith e (\_ _ -> return (\_ -> return ())))

-- | @\/blockchain\/rawaddr\/:addr@ under another name of the path, as the
-- store answers it at @\/blockchain\/address\/:addr@ and
-- @\/blockchain\/xpub\/:addr@.
rawAddrAt :: Text -> Warpy.Endpoint i o -> Warpy.Endpoint i o
rawAddrAt name e =
  Warpy.summarised
    (e.summary <> ", at /blockchain/" <> name)
    (Warpy.aliasAt ("getBinfoRawAddr_" <> name) rename e)
  where
    rename s = if s == "rawaddr" then name else s

-- | The limits of the server, as the endpoint values document them.
apiLimits :: WebLimits -> Api.ApiLimits
apiLimits wl =
  Api.ApiLimits
    { maxItems = Just wl.maxItemCount,
      maxFullItems = Just wl.maxFullItemCount,
      defItems = Just wl.defItemCount,
      maxOffset = Just wl.maxOffset
    }

-- | The line stream of events of @\/events@: its headers sent at once, then
-- the events that the client chose, as they come. A client that falls too
-- far behind falls off the log, and its stream is cut.
--
-- A client that hears nothing for longer than Warp's timeout of a silent
-- connection (@idleTimeout@) is not cut off: Warp pauses that timeout
-- while the body of a streamed answer runs, and runs it only while it
-- sends a piece (@sendFragment@ of @Network.Wai.Handler.Warp.Response@).
-- A send waits while the socket is full, so a client that leaves its
-- stream unread for that long while events wait for it is cut, as Warp
-- lets go of any reader that is gone. The stream is not exempt from it:
-- while a send waits, the stream reads no more of the log and cannot fall
-- off it, and nothing else would end it. The test @quietTest@ holds a
-- silent stream, read by its client, to staying open.
eventLines :: (KnownNetwork n) => WebConfig n -> Feeds n -> Ctx n -> Api.EventsRequest n -> IO (Stream Event)
eventLines config feeds ctx r = guardW ctx $ do
  (start, watch) <- eventsOpenWith config feeds r >>= either throwIO return
  at <- newIORef start
  let next = do
        from <- readIORef at
        atomically (readEvents feeds.eventLog from) >>= \case
          Nothing -> throwIO FellBehind
          Just entries -> do
            writeIORef at (from + fromIntegral (length entries))
            fmap (Just . catMaybes) . forM (Foldable.toList entries) $ \e -> do
              wanted <- atomically (stateTVar watch (relevant st.net (chainRead config.store.db).maxGap e.seen))
              return (if wanted then Just e.event else Nothing)
  -- one page at a time, in order, each the events after the last; the
  -- first one empty, for the status to go at once
  return (readingAhead 1 (streamUntil (return (Just []) : repeat next)))
  where
    st = ctx.state

-- | The end of a stream of events whose client fell off the log.
data FellBehind = FellBehind
  deriving (Show)

instance Exception FellBehind

-- | Open the events of a client from what its request asks, parsed by
-- warpy: where in the log to begin, and what the client hears about from
-- the start (its addresses, xpub, filter and whether it is quiet).
eventsOpenWith ::
  (KnownNetwork n) =>
  WebConfig n ->
  Feeds n ->
  Api.EventsRequest n ->
  IO (Either Except (Word64, TVar (Watch n)))
eventsOpenWith config feeds r =
  eventsStart feeds r.after >>= \case
    Left e -> return (Left e)
    Right start -> case commands of
      Left why -> return (Left (UserError why))
      Right cmds -> do
        watch <- newTVarIO everything
        let run [] = return (Right (start, watch))
            run (cmd : rest) =
              command own.net (chainRead own.db).maxGap (apart . watching config) watch cmd >>= \case
                Left why -> return (Left (UserError why))
                Right () -> run rest
        run cmds
  where
    own = config.store
    commands = do
      filters <- case r.filter of
        Nothing -> Right []
        Just hex -> do
          -- a filter says its numbers: none is made up for one left out
          (functions, tweak, flags) <- case (r.functions, r.tweak, r.flags) of
            (Just a, Just b, Just c) -> Right (a, b, c)
            _ -> Left "Parameter filter needs functions, tweak and flags"
          let json =
                A.object
                  [ "type" A..= A.String "filterload",
                    "filter" A..= hex,
                    "functions" A..= functions,
                    "tweak" A..= tweak,
                    "flags" A..= flags
                  ]
          maybe (Left "Could not read parameter filter") (Right . pure) (parseMaybe A.parseJSON json)
      when (isNothing r.xpub && not (null r.derive)) (Left "Parameter derive needs xpub")
      let types = if null r.derive then [DeriveNormal] else nub r.derive
      return $
        [EventNone | r.quiet]
          <> [EventWatch r.addresses | not (null r.addresses)]
          <> [EventWatchXPub XPubSpec {key, deriv} | key <- maybeToList r.xpub, deriv <- types]
          <> filters
