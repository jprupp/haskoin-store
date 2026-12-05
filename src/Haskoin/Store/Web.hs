{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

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
-- 'runWeb' serves the endpoints of "Haskoin.Store.Api" of haskoin-core and
-- a set of endpoints compatible with the Blockchain.info API under
-- @\/blockchain\/@. Responses are JSON. The routes are made of those
-- endpoint values (@webRoutes@), the same values that the Haskell client
-- renders its requests from, and the reference of the API that the server
-- serves at @\/@, @\/swagger.yaml@ and @\/openapi.json@ is generated from
-- them: no path, parameter or parser is written here, and the server, the
-- client and the reference cannot disagree.
--
-- The handlers are in modules by area, as the endpoints of haskoin-core
-- are: "Haskoin.Store.Web.Blocks", "Haskoin.Store.Web.Transactions",
-- "Haskoin.Store.Web.Mempool", "Haskoin.Store.Web.Addresses",
-- "Haskoin.Store.Web.XPubs", "Haskoin.Store.Web.Binfo" and
-- "Haskoin.Store.Web.Health", with what they share in
-- "Haskoin.Store.Web.State". This module is the server: the routes, what
-- wraps a request, the stream of events and the threads of the server.
-- New blocks and mempool transactions are streamed at @\/events@, as lines
-- of JSON or over a WebSocket.
--
-- Limits on the size of responses are set with t'WebLimits'. Errors are
-- returned as JSON with an HTTP status that depends on the 'Except'.
--
-- = Design of the API
--
-- * __One encoding.__ The API speaks JSON, which any language reads, and
--   which compression makes small. A second format would have to be kept
--   in step with the first for every change.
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
--   stops moving. A store with more to do than its cores can do still
--   answers the simple requests at once.
--
-- * __The chain and the node are read through two records.__ What the
--   server reads of the chain that the store follows comes through
--   t'ChainView', and what @\/health@ says of the node that the store
--   follows and of the mirror of its mempool through t'HealthReads'. Both
--   are built in "Haskoin.Store.Manager.Node", so that a test of the server
--   gives its own.
--
-- * __Compatibility endpoints ease migration.__ The @\/blockchain\/@ endpoints
--   follow the Blockchain.info API so that existing wallets can switch to a
--   self-hosted server with few changes.
--
-- * __Handlers are plain functions.__ A handler takes the @WebState@ and
--   the input of its endpoint, parsed by warpy-server, and returns the
--   output of the endpoint in 'IO' (or its pieces, 'toPieces'). The state
--   holds the
--   queries to answer with in @query@ ('xpubQuery': the database, with the
--   door to the fleet's cache of xpubs in front of the queries about
--   them, which asks the indexer for an xpub that it does not have).
--   The state is made for each request, around one view of the database,
--   so that everything a request reads is of one moment; a store that is a
--   member of a fleet takes the view at the block that its fleet answers
--   from, with the mempool that the fleet shares on top, and has the
--   fleet's cache of xpubs in front of the queries about them
--   ("Haskoin.Store.Fleet.Member").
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
    Except (..),
    WebLimits (..),
    Cost (..),
    runWeb,
    runWebSocket,
    serveWeb,
    unixSocketManager,
    apiLimits,

    -- * Blockchain.info
    shortBalNetwork,

    -- * Raw blocks
    rawBlock,

    -- * The Date header
    Dated,
    newDated,
    dateNow,

    -- * Reports
    onChange,

    -- * Health
    ageDeadline,
    rerunOn,

    -- * Logging
    logIt,
    ailments,

    -- * Xpubs
    Unindexed (..),
    xpubQuery,
    askXPubs,
    unindexedResponseOf,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, race_, withAsync)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTQueueIO,
    newTVarIO,
    readTQueue,
    readTVar,
    readTVarIO,
    retry,
    stateTVar,
    writeTQueue,
    writeTVar,
  )
import Control.Exception (Exception, SomeException, catch, evaluate, fromException, throwIO, try)
import Control.Monad (forM, forM_, forever, unless, when)
import Data.Aeson (ToJSON (..))
import Data.Aeson qualified as A
import Data.Aeson.Encoding (fromEncoding)
import Data.Aeson.Types (parseMaybe)
import Data.Functor ((<&>))
import Data.ByteString.Builder (lazyByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (nub)
import Data.Maybe (isJust, isNothing, maybeToList)
import Data.Serialize (Serialize, decode, encode)
import Data.String (fromString)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock (UTCTime (..), getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime, utcTimeToPOSIXSeconds)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word32, Word64)
import Haskoin.Block qualified as H
import Haskoin.Store.Log
  ( LogLevel (..),
    Logger (..),
    logDebug,
    logError,
    logInfo,
    logWarn,
    withSource,
  )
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
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Data
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Exception (bracket, bracket_, catchAny, finally, onException, tryAny)
import Haskoin.Store.Fleet.Member
  ( Member (..),
    TipMoved (..),
    answeringCached,
    memberAlive,
    memberEvents,
    memberPoolBody,
    memberTip,
    setHealthy,
  )
import Haskoin.Store.Fleet.Redis (FleetEvent (..))
import Haskoin.Store.Manager
import Haskoin.Store.NodeHealth (HealthReads (..))
import Haskoin.Store.Startup (explainListen, redisProblem)
import Haskoin.Store.Web.Admission
  ( Admission,
    Aside (..),
    Load (..),
    Refusal (..),
    Report (..),
    Settings (..),
    admittedAside,
    loadNow,
    newAdmission,
    regulate,
  )
import Haskoin.Store.Web.Events
import Haskoin.Store.Web.Pieces (Piece, toPieces)
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.Api.Addresses qualified as Api
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.Api.Binfo.Query qualified as Api
import Haskoin.Store.Api.Blocks qualified as Api
import Haskoin.Store.Api.Common qualified as Api
import Haskoin.Store.Api.Docs qualified as Api
import Haskoin.Store.Api.Errors qualified as Api
import Haskoin.Store.Api.Events qualified as Api
import Haskoin.Store.Api.Health qualified as Api
import Haskoin.Store.Api.Mempool qualified as Api
import Haskoin.Store.Api.Transactions qualified as Api
import Haskoin.Store.Api.XPubs qualified as Api
import Haskoin.Store.Api.Json qualified as Api
import Data.ByteString.Builder qualified as Builder
import Data.Foldable qualified as Foldable
import Warpy.Endpoint qualified as Warpy
import Warpy.Error qualified as Warpy
import Warpy.Request qualified as Warpy
import Warpy.Server qualified as W
import Warpy.Socket qualified as Warpy
import Haskoin.Store.XPub (EntryMoved (..))
import Haskoin.Store.XPub.Service (retryAfter, unpinned)
import Haskoin.Store.XPub.Service qualified as Door
import Haskoin.Transaction
import Haskoin.Util
import NQE
  ( subscribe,
    unsubscribe,
  )
import Network.HTTP.Types
  ( Status (..),
    hContentType,
    methodOptions,
    status200,
    status204,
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
    mapResponseHeaders,
    modifyResponse,
    responseHeaders,
    responseLBS,
    responseStatus,
  )
import Network.Wai.Handler.Warp
  ( defaultSettings,
    runSettings,
    runSettingsSocket,
    setBeforeMainLoop,
    setHost,
    setPort,
  )
import Network.Wai.Handler.WarpTLS (runTLS, runTLSSocket, tlsSettings)
import Network.Wai.Handler.WebSockets (isWebSocketsReq)
import Network.Wai.Middleware.Autohead (autohead)
import Network.Wai.Middleware.Gzip (gzip)
import Network.Wai.Middleware.Gzip qualified as Gzip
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
import Network.Wreq.Session qualified as Wreq.Session
import Numeric (showFFloat)
import System.Metrics.StatsD
import System.Timeout (timeout)
import Haskoin.Store.Web.Addresses
import Haskoin.Store.Web.Binfo
import Haskoin.Store.Web.Blocks
import Haskoin.Store.Web.Health
import Haskoin.Store.Web.Mempool
import Haskoin.Store.Web.State
import Haskoin.Store.Web.Transactions
import Haskoin.Store.Web.XPubs


-- | Run the web server forever on the host and port of the configuration.
-- Also starts a thread that updates prices, unless the Blockchain.info
-- endpoints are disabled, and a thread that runs health checks.
--
-- = HTTPS
--
-- With a certificate and a key in 'tls', the server speaks HTTPS on that
-- port, and nothing else: TLS 1.2 and 1.3, and HTTP\/2 for clients that
-- ask for it. It is off by default. A public service usually sits behind
-- a proxy that has the certificate, limits requests and spreads them over
-- servers; this is for a server by itself, and for links between machines
-- that should not be in the clear. The files are read when the server
-- starts, so a renewed certificate takes a restart.
--
-- A port that cannot be bound stops the program with a
-- t'Haskoin.Store.Startup.StartupError' that says why ('explainListen').
runWeb :: WebConfig -> IO ()
runWeb config = serveWeb config $ \app ->
  explainListen address $ \listening ->
    let settings =
          setBeforeMainLoop listening
            . setPort config.port
            . setHost (fromString config.host)
            $ defaultSettings
     in case config.tls of
          Nothing -> runSettings settings app
          Just (certificate, key) -> runTLS (tlsSettings certificate key) settings app
  where
    address = T.pack config.host <> ":" <> T.pack (show config.port)

-- | Like 'runWeb', on a socket that already listens; the host and port of the
-- configuration are ignored. Binding port 0 and passing the socket gives a
-- free port with no window in which another program can take it, which
-- finding a free port first and binding it later has. The socket may also
-- be a Unix socket, made by the store or passed by systemd
-- ("Haskoin.Store.Web.Listen").
runWebSocket :: WebConfig -> Socket -> IO ()
runWebSocket config sock = serveWeb config $ case config.tls of
  Nothing -> runSettingsSocket defaultSettings sock
  Just (certificate, key) -> runTLSSocket (tlsSettings certificate key) defaultSettings sock

-- | Run the web server with a function of Warp that serves an application.
-- The application is made by warpy-server of the endpoint values of
-- haskoin-core (@webRoutes@), behind the middleware for logs, the date,
-- compression, the header that lets any origin make requests, and the
-- counts of answers.
serveWeb :: WebConfig -> (Application -> IO ()) -> IO ()
serveWeb = withWebApplication

-- | Run an action with the application of a server, and the threads that
-- the server needs (prices, health checks, admission, the log of events)
-- for as long as it runs.
withWebApplication :: WebConfig -> (Application -> IO a) -> IO a
withWebApplication config serve = do
  ticker <- newTVarIO HashMap.empty
  metrics <- mapM createMetrics config.stats
  session <- Wreq.Session.newAPISession
  let nodeRpcConfig = config.nodeRpc
  -- when the newest transaction entered the pool, in seconds, as the
  -- events of the fleet tell it ('feedEvents'), for @last-tx@
  newestTx <- newTVarIO Nothing
  first <- healthCheck config newestTx
  -- A member of a fleet takes no turn before its store is known to be
  -- well: its blocks within the lag allowed of its node's best block,
  -- which it must have heard, and no more than 'F.farthest' behind it
  -- ('F.memberWell'). It starts unwell, and the
  -- web server is what says when it is well ('setHealthy').
  let firstWell = memberWellBy first
  forM_ config.store.fleet $ \member -> atomically (setHealthy member firstWell)
  cacheUp <- cacheCheck >>= newTVarIO
  -- requests in a row that found Redis too slow to say the tip; see 'reach'
  cacheMisses <- newTVarIO (0 :: Int)
  eventLog <- newEventLog
  admission <-
    newAdmission
      Settings
        { ceiling = fromIntegral config.limits.maxRequests,
          floor = fromIntegral config.limits.minRequests,
          target = fromIntegral config.limits.targetDelay * 1000,
          room = fromIntegral config.limits.requestQueue,
          patience = fromIntegral config.limits.requestWait * 1000000
        }
  let db = config.store.db
      -- the door to the fleet's cache of xpubs; only a store without Redis,
      -- in tests, has none, and answers about no xpub
      xpubDoor = (.door) <$> config.store.fleet
      stateOf out sess q =
        WebState
          { query = xpubQuery xpubDoor out sess q,
            direct = q,
            reading = sess,
            aside = out,
            ..
          }
      -- outside of a request, each query has a view of its own; a request
      -- has one view for all that it reads, which is let go when its
      -- response is sent
      st = stateOf (Aside id) unpinned (chainRead db)
  readAhead <- encoders
  let warpyRoutes = webRoutes st readAhead
      longNames = [r.info.name | r <- warpyRoutes, r.meta.cost == Long]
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
      -- or told that the server is full.
      aroundWeb :: W.Around Ctx Meta
      aroundWeb meta info req respond next0 =
        case meta.cost of
          Light -> do
            handled <- newIORef False
            next (Ctx st (return ()) handled req)
          Short -> scopedW (Aside id)
          Long -> case (metrics, HashMap.lookup info.name capStats) of
            (Just w, Just m) -> do
              asked <- millis
              let refused why = do
                    incrementCounter m.refused 1
                    incrementCounter (refusedBy w why) 1
                    respond fullW
              admittedAside admission refused $ \out -> do
                entered <- millis
                addTiming m.waited (entered - asked)
                addTiming w.capSojourn (entered - asked)
                bracket_
                  (atomically (modifyTVar' m.inSlot (+ 1)))
                  (atomically (modifyTVar' m.inSlot (subtract 1)))
                  (scopedW out)
                  `finally` (millis >>= \left -> addTiming m.held (left - entered))
            _ -> admittedAside admission (const (respond fullW)) scopedW
        where
          -- the handler, timed until its answer is sent, for an answer in
          -- pieces, and counted among the streams of events for one
          next ctx = gauged (timed (next0 ctx))
          timed act = case (metrics, meta.timing) of
            (Just m, Just df) -> do
              began <- millis
              act `finally` (millis >>= \ended -> addTiming (df m) (ended - began))
            _ -> act
          gauged act = if meta.events then withGaugeIncrease st (.events) act else act
          behindW = respond (W.errorResponse webErrors (Api.ApiExcept BehindFleet))
          scopedW out = case config.store.fleet of
            Nothing -> behindW
            Just member ->
              readTVarIO cacheUp >>= \case
                True -> sharedW member out (3 :: Int) False
                False -> behindW
          -- as a member of a fleet: from the view at the fleet tip, with the
          -- pool that the fleet shares on top. The tip is taken to be the
          -- one that the member read at its last turn, which saves asking
          -- Redis for it: the first read of the pool checks it, and a
          -- request that reads nothing from the pool checks it when its
          -- handler is done, unless a request saw it in Redis a moment ago
          -- ('answeringAt'). If it is not the tip any more, the request is
          -- answered again, from the tip that Redis has; so is one that read
          -- an entry of the cache of xpubs that changed or was evicted.
          sharedW member out tries fresh = do
            known <- if fresh then return Nothing else fmap encode <$> readTVarIO member.tip
            asked <- case known of
              Just tip -> return (Just (Just tip))
              Nothing -> do
                r <- timeout 2000000 (memberTip member) `catchAny` \_ -> return Nothing
                atomically (reach cacheMisses cacheUp (isJust r))
                return r
            case asked of
              Nothing -> behindW
              Just Nothing -> behindW
              Just (Just tip) -> do
                handled <- newIORef False
                let inFleet plain sess confirm = next (Ctx (stateOf out sess plain) confirm handled req)
                try (try (answeringCached member tip inFleet)) >>= \case
                  Left EntryMoved
                    | tries > 0 -> do
                        forM_ metrics (\x -> incrementCounter x.reruns 1)
                        sharedW member out (tries - 1) False
                    | otherwise -> respond (W.errorResponse webErrors Api.WalletFailed)
                  Right r -> case r of
                    Right (Just sent) -> return sent
                    Right Nothing
                      | not fresh && tries > 0 -> sharedW member out (tries - 1) True
                      | otherwise -> behindW
                    Left TipMoved ->
                      readIORef handled >>= \case
                        True -> throwIO TipMoved
                        False
                          | tries > 0 -> sharedW member out (tries - 1) True
                          | otherwise -> behindW
      fullW = W.errorResponse webErrors (Api.ServerBusy (Just 1))
      warpyApp =
        either (error . T.unpack . T.unlines) id $
          W.application
            (W.defaultSettings Api.storeInfo webErrors)
              { W.around = aroundWeb,
                -- the router of the store read forms whole, of any length
                W.maxFormBytes = maxBound,
                W.docs =
                  Just
                    W.DocsPaths
                      { W.page = [],
                        W.json = ["openapi.json"],
                        W.yaml = Just ["swagger.yaml"],
                        W.assets = []
                      },
                W.alsoAllowed = [methodOptions]
              }
            warpyRoutes
  saidWell <- newIORef Nothing
  saidRedis <- newIORef True
  -- how many new best blocks the store published, for the health check to
  -- run at each
  newBlock <- newTVarIO (0 :: Int)
  date <- newDated
  -- every loop runs under 'supervised', which logs a failure and starts the
  -- loop again: one that died once did so in silence, and the store went on
  -- without its health checks, its prices or its line of requests
  let supervise = supervised config.logger
  withAsync (supervise "Prices" (priceUpdater session ticker)) $ \_a1 ->
      withAsync (supervise "Health" (healthCheckLoop newestTx saidWell newBlock)) $ \_a2 ->
        withAsync (supervise "Redis" (redisLoop cacheUp cacheMisses saidRedis)) $ \_a4 ->
          withAsync (supervise "Admission" (admissionLoop metrics capStats admission)) $ \_a5 ->
            withAsync (supervise "Regulate" (regulate admission (reportControl metrics))) $ \_a6 ->
              withAsync (feedEvents st) $ \a3 ->
                link a3 >> do
                  let logged = logIt config.logger config.accessLog config.limits.slowRequest
                      -- a WebSocket goes to its route at once, before the log
                      -- and the rest
                      app req
                        | isWebSocketsReq req = warpyApp req
                        | otherwise =
                            (logged . dated date . anyOrigin . preflight . autohead . compressed . counted metrics)
                              warpyApp
                              req
                  serve app
  where
    priceUpdater session =
      unless config.noBlockchainInfo
        . price
          (withSource "Price" config.logger)
          config.store.net
          session
          config.tickerURL
          config.tickerRefresh
    cacheCheck = maybe (return False) memberAlive config.store.fleet
    -- what is wrong with Redis, if anything, for the log
    redisCheck = maybe (return (Just "the store has no Redis")) (redisProblem . (.redis)) config.store.fleet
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
    -- when the best block will be older than @--block-timeout@
    -- ('ageDeadline'), and not before. The member's wellness depends on the
    -- blocks alone ('memberWellBy'), so it never waits for the deadline.
    -- Until 2026-12-05 the check ran every second
    -- (@--health-check-interval@), a tenth of a second at least after the
    -- one before, and /health answered from its last result, up to a
    -- second old.
    healthCheckLoop newest saidWell newBlock =
      bracket (subscribe config.store.pub (heard newBlock)) (unsubscribe config.store.pub) $ \_ ->
        rerunOn (inputs newBlock) $ do
          h <- healthCheck config newest
          tellHealth saidWell h
          -- a store whose checks fail stops taking its turns as a member
          -- of its fleet, so that it does not hold the others back
          let well = memberWellBy h
          forM_ config.store.fleet $ \member -> atomically (setHealthy member well)
          return (ageDeadline h.lastBlock)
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
    -- Redis sends no signal when it comes back, nor when it goes away
    -- while no request asks it: whether it answers is the one thing that
    -- the store asks on a clock, every 'redisPing'. Requests find out by
    -- themselves that Redis is away ('reach'); this is how the store finds
    -- out that it is back, and how /health, which reads 'cacheUp', says
    -- within that time that it went away while no request came. The ping
    -- waits up to two seconds for a Redis that is away.
    redisLoop up misses saidRedis = loopForever $ do
      problem <- redisCheck
      atomically (writeTVar misses 0 >> writeTVar up (isNothing problem))
      tellRedis saidRedis problem
      threadDelay redisPing
    -- A change of health is logged, and nothing while it stays as it was:
    -- what /health answers is otherwise only known to whoever asks it. A
    -- store is not healthy while it syncs, which is no cause for alarm,
    -- so only a store that was healthy gets a warning.
    health' = withSource "Health" config.logger
    tellHealth said h = do
      before <- readIORef said
      writeIORef said (Just (isOK h))
      case (before, isOK h) of
        (Just True, False) -> logWarn health' ("No longer healthy: " <> ailments h)
        (Nothing, False) -> logInfo health' ("Not healthy yet: " <> ailments h)
        (Just False, True) -> logInfo health' "Healthy again"
        (Nothing, True) -> logInfo health' "Healthy"
        _ -> return ()
    -- the same for the Redis that the store answers through, with the
    -- reason that it does not answer (such as a password that it wants);
    -- without it the store answers 503 and /health says so
    tellRedis said problem = do
      before <- readIORef said
      writeIORef said (isNothing problem)
      case (before, problem) of
        (True, Just why) ->
          logWarn health' $
            "Redis does not answer (" <> why <> "): answering 503 to requests until it does"
        (False, Nothing) -> logInfo health' "Redis answers again"
        _ -> return ()
    -- what a browser asks before a request from another site that is not
    -- of the plainest kind: which methods and headers it may use. Without
    -- an answer it does not send the request.
    preflight inner req respond
      | requestMethod req == "OPTIONS" =
          respond $
            responseLBS
              status204
              [ ("Allow", allowed),
                ("Access-Control-Allow-Methods", allowed),
                ("Access-Control-Allow-Headers", "Accept, Content-Type"),
                ("Access-Control-Max-Age", "86400")
              ]
              ""
      | otherwise = inner req respond
    allowed = "GET, HEAD, POST, DELETE, OPTIONS"
    -- answers are compressed for a client that says it reads gzip: JSON
    -- shrinks several times over. The events are a stream that has to
    -- leave as it is written, and are left alone.
    compressed inner req
      | pathInfo req == ["events"] = inner req
      | otherwise = gzip Gzip.defaultGzipSettings inner req
    -- any origin may ask, and whether the answer is compressed depends on
    -- what the client said it reads, which a cache between the client and
    -- the server has to know: it must not give gzip to a client that
    -- cannot read it.
    anyOrigin = modifyResponse (mapResponseHeaders varied)
    varied headers =
      [("Access-Control-Allow-Origin", "*"), ("Vary", "Accept-Encoding")]
        <> filter ((/= "Vary") . fst) headers

-- | Give every response the @Date@ header from the store's own clock
-- ('dateNow'), so that Warp does not add its own.
--
-- Warp keeps the date in a value that it makes again once a second and
-- does not compute until a response needs it: the first response of the
-- second computes it, and the others wait for it. When that thread is
-- stopped in the middle, at the end of its time slice on a busy core,
-- every response waits until it runs again: an eventlog of an overload
-- showed 58 responses wait up to 70 ms at once on it. This date is made
-- whole by the first response of each second, which then keeps it for the
-- others ('dateNow'): no response waits for another thread.
--
-- Until 2026-12-05 a thread of its own made it twice a second. It woke an
-- idle store twice a second for no response, and with the probes of
-- "Haskoin.Store.Web.Congestion" kept GHC from ever collecting the store
-- as an idle program.
dated :: IORef Dated -> Middleware
dated ref app req respond =
  app req $ \res -> dateNow ref >>= \d -> respond (mapResponseHeaders (("Date", d) :) res)

-- | The @Date@ header of now, to keep for 'dateNow'.
newDated :: IO (IORef Dated)
newDated = getCurrentTime >>= evaluate . datedAt >>= newIORef

-- | The time now as the @Date@ header of HTTP has it: the header kept, if
-- it is of this second, or made whole and kept. Two responses at the start
-- of a second may each make it; both make the same.
dateNow :: IORef Dated -> IO C.ByteString
dateNow ref = do
  now <- getCurrentTime
  Dated kept header <- readIORef ref
  if wholeSeconds now == kept
    then return header
    else do
      d@(Dated _ made) <- evaluate (datedAt now)
      writeIORef ref d
      return made

-- | The @Date@ header of a time, computed whole.
datedAt :: UTCTime -> Dated
datedAt t = Dated (wholeSeconds t) $! C.pack (formatTime defaultTimeLocale "%a, %d %b %Y %H:%M:%S GMT" t)

-- | Whole seconds since 1970.
wholeSeconds :: UTCTime -> Int
wholeSeconds = floor . utcTimeToPOSIXSeconds

-- | Report how full the server is to StatsD, in all and the slots that
-- each long route holds, when it changes, and at most once in each period
-- at which the StatsD client flushes ('gaugeGap'). Nothing with StatsD off.
--
-- __Nothing while nothing changes.__ It waits in one STM transaction for
-- the slots taken, the line or the slots of a route to differ from what it
-- sent last; a change that came before the wait began differs already, so
-- none is missed. A gauge keeps its value in StatsD until it is set again,
-- so sending only the changes says the same as sending every second, as
-- this did until 2026-12-05, waking an idle store each second. The gap
-- after each report keeps a busy store to one report a period, as before.
admissionLoop :: Maybe WebMetrics -> HashMap Text CapStats -> Admission -> IO ()
admissionLoop Nothing _ _ = return ()
admissionLoop (Just m) capStats admission = onChange gaugeGap now send
  where
    now = do
      l <- loadNow admission
      slots <- traverse (readTVar . (.inSlot)) capStats
      return (l.busy, l.waiting, slots)
    send (busy, waiting, slots) = do
      setGauge m.running busy
      setGauge m.waiting waiting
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
rerunOn state run = loopForever $ do
  before <- atomically state
  due <- run
  let changed = atomically (state >>= check . (/= before))
  case due of
    Nothing -> changed
    Just us -> race_ (threadDelay us) changed

-- | Give a value to an action when it differs from the one given last, and
-- the first at once, forever, with at least so many microseconds between
-- two: the reports of @admissionLoop@.
--
-- It waits in one STM transaction for the value to differ, so a change
-- that came before the wait began is seen at once, and nothing wakes
-- while the value stays as it is. Changes within the gap after a report
-- are one: the next report gives the value as it is then.
onChange :: (Eq a) => Int -> STM a -> (a -> IO ()) -> IO b
onChange gap read' act = go Nothing
  where
    go sent = do
      v <- atomically $ do
        v <- read'
        when (Just v == sent) retry
        return v
      act v
      threadDelay gap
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
    -- | milliseconds that a request waited for its slot; zero for most
    waited :: !StatTiming,
    -- | milliseconds that a request held its slot, to the last byte sent
    held :: !StatTiming,
    -- | slots held now
    running :: !StatGauge,
    -- | slots held now, which @admissionLoop@ reports when it changes: a
    -- gauge that each request moved up and down would drift with every
    -- datagram lost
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
      logError (withSource name logger) ("The loop stopped, and starts again: " <> cs (show e))
      threadDelay 1000000
      supervised logger name loop

-- | Note whether a request found Redis quick enough to say the fleet tip,
-- in the count of requests in a row that did not and the flag that says
-- that Redis answers ('cacheUp'). A request that found it quick sets the
-- flag and clears the count; it takes three in a row that did not to
-- clear the flag. One slow answer, such as one behind a long script of
-- another store, once cleared the flag of every store at once, and the
-- fleet answered 503 until their next checks, up to five seconds later.
-- The health check sets the flag too, and clears the count.
reach :: TVar Int -> TVar Bool -> Bool -> STM ()
reach misses up quick
  | quick = writeTVar misses 0 >> writeTVar up True
  | otherwise = do
      n <- (+ 1) <$> readTVar misses
      writeTVar misses n
      when (n >= 3) (writeTVar up False)

-- | Serve the events over a WebSocket that a client asks to open, from
-- where in the log and with the choice that opening it gives
-- ('eventsOpenWith'): refused before it opens if that fails.
serveEventsSocket :: WebState -> IO (Either Except (Word64, TVar Watch)) -> PendingConnection -> IO ()
serveEventsSocket s open pending =
          try open >>= \case
            Left u -> turnBusy u
            Right (Left e) -> turnAway pending e
            Right (Right (start, watch)) -> do
              conn <- acceptRequest pending
              -- websockets only sees pongs while reading, which the
              -- thread that hears the commands does
              withPingPong pingPong conn $ \c ->
                race_ (hear c watch) (tell c watch start) `catch` gone
  where
    pingPong = defaultPingPongOptions {pingInterval = 30, pongTimeout = 60}
    net = s.config.store.net
    gap = s.query.maxGap
    -- a client that leaves is not an error to report
    gone :: WebSockets.ConnectionException -> IO ()
    gone _ = return ()
    -- the commands of the client, until one cannot be done
    hear c watch = do
      message <- WebSockets.receiveDataMessage c
      let read' = case message of
            WebSockets.Text bytes _ -> A.decode bytes >>= parseMaybe (unmarshalValue net)
            WebSockets.Binary _ -> Nothing
      case read' of
        Nothing -> refuse c "Could not read the command"
        Just cmd ->
          try (try (command net gap (watching s) watch cmd)) >>= \case
            Right (Right (Right ())) -> hear c watch
            Right (Right (Left why)) -> refuse c why
            Right (Left (_ :: Except)) -> refuse c "Could not do the command"
            Left u -> busy c u
    -- 1008: the message is against what the server allows
    refuse c why = WebSockets.sendCloseCode c 1008 (T.pack why)
    -- 1013: try again later, as 429 or 503 says to a request, for an xpub
    -- that the indexer refused or could not read
    busy c u = WebSockets.sendCloseCode c 1013 (T.pack ("Busy: try again in " <> show (secondsOf u) <> " s"))
    secondsOf = \case
      NotYet t -> retryAfter t
      JobBroke -> 1
    -- the 429 or 503 of @unindexedResponse@, before the websocket opens
    turnBusy u =
      let r = unindexedResponseOf u
       in rejectRequestWith
            pending
            WebSockets.defaultRejectRequest
              { WebSockets.rejectBody = case u of
                  NotYet _ -> "{\"error\":\"server-busy\"}"
                  JobBroke -> L.toStrict (A.encode ServerError),
                WebSockets.rejectCode = statusCode (responseStatus r),
                WebSockets.rejectMessage = statusMessage (responseStatus r),
                WebSockets.rejectHeaders = responseHeaders r
              }
    -- the events from a place in the log on, those that the client chose
    tell c watch from =
      atomically (readEvents s.eventLog from) >>= \case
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
eventsStart :: WebState -> Maybe Text -> IO (Either Except Word64)
eventsStart st = \case
  Nothing -> Right <$> atomically (eventsEnd st.eventLog)
  Just hex -> case (H.hexToBlockHash hex, hexToTxHash hex) of
    (Nothing, Nothing) -> return (Left (UserError "The parameter after is not a hash"))
    (block, tx) -> maybe (Left ThingNotFound) Right <$> atomically (eventsAfter st.eventLog block tx)

-- | Write what happens into the log of events for as long as the server
-- runs, each transaction that enters with what the database has of it
-- ('seenOf'), for the clients that choose what they hear about.
--
-- A member of a fleet, as every store is, writes what the fleet tells
-- ('memberEvents'), from the start of what Redis keeps, so
-- that the logs of all the servers of a fleet hold the same events and a
-- client can take up on any of them. Without a fleet, in tests, it writes
-- what the block store publishes.
feedEvents :: WebState -> IO ()
feedEvents st = case own.fleet of
  Just member -> memberEvents member True $ \ms event -> do
    case event of
      FleetEntered _ -> atomically (writeTVar st.newestTx (Just (ms `div` 1000)))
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
          Right (_, True) -> getPOSIXTime >>= \t -> atomically (writeTVar st.newestTx (Just (round t)))
          _ -> return ()
        happened e
  where
    own = st.config.store
    local = \case
      StoreBestBlock b -> Just (Left b)
      StoreMempoolNew t -> Just (Right (t, True))
      StoreMempoolDelete t -> Just (Right (t, False))
    fleet = \case
      FleetBlock h -> Left <$> hash h
      FleetEntered h -> Right . (,True) <$> hash h
      FleetLeft h -> Right . (,False) <$> hash h
    hash :: (Serialize x) => C.ByteString -> Maybe x
    hash = either (const Nothing) Just . decode
    fleetBody t m =
      memberPoolBody m t <&> \case
        Right td -> td
        Left TipMoved -> Nothing
    happened = \case
      Left b -> atomically (appendEvent st.eventLog (BlockArrived b))
      Right (t, False) -> atomically (appendEvent st.eventLog (TxLeft t))
      Right (t, True) -> do
        -- a transaction that cannot be read is told to every client
        -- (and one that the tip kept moving under, as in a reorganisation)
        known <- maybe (st.direct.getTxData t) (fleetBody t) own.fleet `catchAny` \_ -> return Nothing
        atomically (appendEvent st.eventLog (TxEntered t (seenOf own.net <$> known)))

-- | Microseconds until an age that passes now will be over its maximum,
-- for the health check to wake then: 'Nothing' for one that fails already,
-- which only an event makes pass again. A deadline further than an 'Int'
-- of microseconds holds (about 290,000 years) is that far: the check
-- wakes then, finds the age passing still, and waits again.
ageDeadline :: TimeHealth -> Maybe Int
ageDeadline t
  | isOK t = Just (fromInteger (min (toInteger (maxBound :: Int)) us))
  | otherwise = Nothing
  where
    us = (toInteger t.max - toInteger t.age + 1) * 1000000

-- | Microseconds between two pings of Redis by the web server: five
-- seconds, how late @\/health@ may say that Redis went away while no
-- request came, or that it is back.
redisPing :: Int
redisPing = 5000000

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
-- warning, with how long it took (0 for never). That is the one thing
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
logIt logger access slow app req respond = do
  start <- getPOSIXTime
  app req $ \res -> do
    sent <- respond res `onException` report start res True
    report start res False
    return sent
  where
    report start res cut = do
      took <- subtract start <$> getPOSIXTime
      let s = responseStatus res
          msg = fmtReq req <> ": " <> fmtStatus s <> if cut then ", cut short" else ""
          seconds = cs (showFFloat (Just 1) (realToFrac took :: Double) "")
          millis = cs (showFFloat (Just 1) (realToFrac took * 1000 :: Double) "")
          client = case lookup "X-Forwarded-For" (requestHeaders req) of
            Just given -> T.strip (T.takeWhile (/= ',') (T.decodeUtf8Lenient given))
            Nothing -> case remoteHost req of
              -- a client on a Unix socket has no address
              SockAddrUnix _ -> "unix"
              a -> cs (show a)
      if
        | statusIsServerError s && s /= status503 -> logError logger msg
        | access -> logInfo logger (client <> " " <> msg <> ", " <> millis <> " ms")
        | logger.level <= LevelDebug -> logDebug logger msg
        | otherwise -> return ()
      when (slow > 0 && took >= fromIntegral slow && pathInfo req /= ["events"]) $
        logWarn logger ("Slow request, " <> seconds <> " seconds: " <> msg)

-- | Describe a request for logs.
fmtReq :: Request -> Text
fmtReq req =
  let m = requestMethod req
      v = httpVersion req
      p = rawPathInfo req
      q = rawQueryString req
   in T.decodeUtf8 (m <> " " <> p <> q <> " " <> cs (show v))

-- | Describe a response status for logs.
fmtStatus :: Status -> Text
fmtStatus s = cs (show (statusCode s)) <> " " <> cs (statusMessage s)

-- | What a request to a route may cost the server, roughly. A 'Light' or
-- 'Short' route is answered at once; only so many 'Long' ones run at once
-- ("Haskoin.Store.Web.Admission"), and the next ones wait their turn.
--
-- It is the route that has a cost, and not the request: a list may turn out
-- to have one item, and is 'Long' all the same. Telling by the request
-- would mean reading what it asks for before deciding to, which is the
-- work that a full server is trying not to do.
data Cost
  = -- | answered from memory alone, like a health check
    Light
  | -- | one thing looked up by its key: a transaction, a balance, a block
    Short
  | -- | as much as its parameters ask for: a list, the transactions of a
    -- block, the addresses of an extended public key
    Long
  deriving stock (Eq, Show)

-- | What @withWebApplication@ needs to know of a route of warpy, beside
-- what warpy-server knows of it ('W.RouteInfo'): its cost, which decides
-- how it is admitted, the timing of an answer in pieces, which lasts until
-- its last piece is sent, and whether it is a stream of events, which the
-- gauge of events counts for as long as it lasts.
data Meta = Meta
  { cost :: !Cost,
    timing :: !(Maybe (WebMetrics -> StatTiming)),
    events :: !Bool
  }

-- | What 'W.around' gives the handler of a route of warpy: the state that
-- it answers from (in the view of the fleet, for a route that is not
-- light), what to run once it has answered to confirm that the tip did
-- not move under it, the flag that says that it has answered, and the
-- request, which the log of an error names.
data Ctx = Ctx
  { state :: WebState,
    confirm :: IO (),
    handled :: IORef Bool,
    request :: Request
  }

-- | The errors of the API ('Api.storeErrors'), with those of the handlers
-- of the store beside 'Except': a wallet that is not in the cache yet or
-- whose reading failed ('Unindexed'), and a transaction that another
-- replaced (@Gone@). A tip that moved under a request is thrown on, to
-- 'W.around', which answers the request again.
webErrors :: Warpy.Errors Api.ApiError
webErrors =
  Api.storeErrors
    { Warpy.caught = caughtError,
      Warpy.internal = \e ->
        if movedError e then throwIO e else return (Api.ApiExcept ServerError)
    }

-- | The error of the API that an exception of a handler is, if it is one.
caughtError :: SomeException -> Maybe Api.ApiError
caughtError e
  | Just x <- fromException e = Just (Api.ApiExcept x)
  | Just (NotYet t) <- fromException e = Just (Api.ServerBusy (Just (fromIntegral (retryAfter t))))
  | Just JobBroke <- fromException e = Just Api.WalletFailed
  | Just (Gone txid r) <- fromException e = Just (Api.replaced txid r.by r.height)
  | otherwise = Nothing

-- | Whether an exception says that the tip moved under a request, which is
-- then answered again (@sharedW@ of @withWebApplication@).
movedError :: SomeException -> Bool
movedError e =
  isJust (fromException e :: Maybe TipMoved) || isJust (fromException e :: Maybe EntryMoved)

-- | Count the errors that the routes of warpy answer, as the router of the
-- store counted them: a 429 is refused, another 4xx a client error, a 5xx
-- a server error. The 503 of @\/health@ is an answer, not an error.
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

-- | Run the handler of a route of warpy as the router of the store ran its
-- handlers: the reads
-- settled after it, an error of the store thrown on to be answered, any
-- other logged with the request and answered as a 'ServerError'; and once
-- it has answered, the tip confirmed and the request marked as answered.
guardW :: Ctx -> IO a -> IO a
guardW ctx act =
  tryAny (act <* ctx.state.reading.settle) >>= \case
    Right x -> answered >> return x
    Left e
      | movedError e -> throwIO e
      | isJust (caughtError e) -> answered >> throwIO e
      | otherwise -> do
          logError ctx.state.config.logger $ fmtReq ctx.request <> ": " <> cs (show e)
          answered
          throwIO ServerError
  where
    answered = ctx.confirm >> writeIORef ctx.handled True

-- | 'guardW' for an answer in pieces, whose first piece is read before the
-- status is sent: the request has answered once that piece is read.
guardPieces :: Ctx -> IO (W.Pieces o) -> IO (W.Pieces o)
guardPieces ctx make =
  tryAny make >>= \case
    Left e -> guardW ctx (throwIO e)
    Right p -> case p.actions of
      [] -> guardW ctx (return p)
      first : rest -> return p {W.actions = guardW ctx first : rest}

-- | 'guardPieces' for bytes with nothing between their pieces
-- ('toPieces'): the first piece is read here, in the handler, as the router
-- read it, and not in a thread of its own. Most of these answers are of one
-- piece, a transaction or a small block, and a thread for it cost a tenth
-- more of the processor's time per request than the router took.
guardRaw :: Ctx -> IO (W.Pieces o) -> IO (W.Pieces o)
guardRaw ctx make =
  tryAny make >>= \case
    Left e -> guardW ctx (throwIO e)
    Right p -> case p.actions of
      [] -> guardW ctx (return p)
      first : rest -> do
        bytes <- guardW ctx (first >>= \b -> evaluate (L.length b) >> return b)
        return p {W.before = p.before <> lazyByteString bytes, W.actions = rest}

-- | Give a route another action, for a route whose answer the forms of
-- warpy-server do not make: its headers chosen by the request, or a
-- WebSocket refused before it opens.
withAction :: W.Action Ctx -> W.Route Ctx m -> W.Route Ctx m
withAction a r = r {W.action = a}

-- | The routes of the API, made of the endpoint values of haskoin-core
-- ("Haskoin.Store.Api"), each with its cost and its handler. A handler
-- gets the request parsed, and answers from the state that 'W.around'
-- gives it; answers in pieces are read up to so many pieces ahead.
webRoutes :: WebState -> Int -> [W.Route Ctx Meta]
webRoutes st n =
  [ short (Api.getBlockBest net) handleBlockBest,
    short (Api.getBlockHeight net) handleBlockHeight,
    short (Api.getBlockTime net) handleBlockTime,
    short (Api.getBlockMTP net) handleBlockMTP,
    short (Api.getBlock net) handleBlock,
    short (Api.getTx net) handleTx,
    pieces Short (.txRaw) Api.getTxRaw handleTxRaw,
    short (Api.postTx net) publishTx,
    long (Api.getAddrTxs net lims) handleAddrTxs,
    short (Api.getAddrBalance net) handleAddrBalance,
    long (Api.getAddrUnspent net lims) handleAddrUnspent,
    long (Api.getAddrTokens net) handleAddrTokens,
    long (Api.getTokenHolders net) handleTokenHolders,
    long (Api.getTokenUnspent net lims) handleTokenUnspent,
    long (Api.getTokenTxs lims) handleTokenTxs,
    light Api.getHealth handleHealth,
    long Api.getMempool handleMempool,
    long Api.getDsProofs dsProofs,
    short Api.getDsProof dsProof,
    long (Api.getBlocks net) handleBlocks,
    pieces Long (.blockRaw) Api.getBlockRaw handleBlockRaw,
    pieces Long (.blockRaw) Api.getBlockBestRaw handleBlockBestRaw,
    long (Api.getBlockLatest net) handleBlockLatest,
    long (Api.getBlockHeights net) handleBlockHeights,
    pieces Long (.blockRaw) Api.getBlockHeightRaw handleBlockHeightRaw,
    pieces Long (.blockRaw) Api.getBlockTimeRaw handleBlockTimeRaw,
    pieces Long (.blockRaw) Api.getBlockMTPRaw handleBlockMTPRaw,
    long (Api.getTxs net) handleTxs,
    pieces Long (.txRaw) Api.getTxsRaw handleTxsRaw,
    listed (.txBlock) (Api.getTxsBlock net) handleTxsBlock,
    pieces Long (.txBlockRaw) Api.getTxsBlockRaw handleTxsBlockRaw,
    long Api.getTxAfter handleTxAfter,
    long (Api.getAddrsTxs net lims) handleAddrsTxs,
    listed (.addressTxFull) (Api.getAddrTxsFull net lims) handleAddrTxsFull,
    listed (.addressTxFull) (Api.getAddrsTxsFull net lims) handleAddrsTxsFull,
    long (Api.getAddrsBalance net) handleAddrsBalance,
    long (Api.getAddrsUnspent net lims) handleAddrsUnspent,
    eventsRoute,
    eventsSocketRoute,
    light Api.getDbStats dbStats,
    long (Api.getXPub net) handleXPub,
    long (Api.getXPubTxs net lims) handleXPubTxs,
    listed (.xpubTxFull) (Api.getXPubTxsFull net lims) handleXPubTxsFull,
    long (Api.getXPubBalances net) handleXPubBalances,
    long (Api.getXPubUnspent net lims) handleXPubUnspent,
    short (Api.delCachedXPub net) handleDelXPub
  ]
    <> (if st.config.noBlockchainInfo then [] else binfoRoutes)
  where
    net = st.config.store.net
    lims = apiLimits st.config.limits
    binfoRoutes =
      [ long (Api.getBinfoMultiAddr net) binfoMultiAddr,
        long (Api.getBinfoBalance net) binfoBalances,
        long (Api.getBinfoRawAddr net) binfoRawAddr,
        long (rawAddrAt "address" (Api.getBinfoRawAddr net)) binfoRawAddr,
        long (rawAddrAt "xpub" (Api.getBinfoRawAddr net)) binfoRawAddr,
        long (Api.getBinfoUnspent net) binfoUnspents,
        short (Api.getBinfoRawTx net) binfoTx,
        binfoBlockRoute,
        short Api.getBinfoLatest binfoLatest,
        long (Api.getBinfoMempool net) binfoMempoolTxs,
        pieces Long (.binfoBlockHeight) (Api.getBinfoBlockHeight net) binfoBlocksAt,
        long Api.getBinfoBlocksDay binfoBlocksDay,
        long (Api.getBinfoHistory net) binfoHistory,
        short (Api.getAddressHash net) binfoAddressHash,
        short (Api.getHashAddress net) binfoHashAddress,
        short (Api.getPubKeyAddress net) binfoPubKeyAddress,
        short (Api.getAddressPubKey net) binfoPubKeyOf,
        short Api.getPubKeyHash binfoPubKeyHash,
        short Api.getBlockCount binfoBlockCount,
        short Api.getLatestHash binfoLatestHash,
        short Api.getBlockSubsidy binfoSubsidy,
        short Api.getTotalOutput binfoTotalOut,
        short Api.getTotalInput binfoTotalInput,
        short Api.getTxFee binfoTxFee,
        short (Api.getTxResult net) binfoTxResult,
        long (Api.getReceivedByAddress net) binfoReceived,
        long (Api.getSentByAddress net) binfoSent,
        short (Api.getAddressBalance net) binfoAddrBalance,
        long (Api.getAddressFirstSeen net) binfoFirstSeen
      ]
    -- routes of a whole answer, by their cost
    light, short, long :: Warpy.Endpoint i o -> (WebState -> i -> IO o) -> W.Route Ctx Meta
    light = whole Light
    short = whole Short
    long = whole Long
    whole c e h = W.withMeta (Meta c Nothing False) (W.serveWith e (\ctx i -> guardW ctx (h ctx.state i)))
    -- routes answered in pieces of the store, timed until the last is sent
    pieces ::
      Cost -> (WebMetrics -> StatTiming) -> Warpy.Endpoint i o -> (WebState -> i -> IO [Piece]) -> W.Route Ctx Meta
    pieces c df e h =
      W.withMeta (Meta c (Just df) False) $
        W.servePiecesWith e (\ctx i -> guardRaw ctx (toPieces n =<< h ctx.state i))
    -- routes of lists of transactions read a part at a time
    listed ::
      (WebMetrics -> StatTiming) ->
      Warpy.Endpoint i [Transaction] ->
      (WebState -> i -> IO [(Int, IO [Transaction])]) ->
      W.Route Ctx Meta
    listed df e h =
      W.withMeta (Meta Long (Just df) False) $
        W.servePiecesWith e $ \ctx i ->
          guardPieces ctx (W.arrayPieces n (Api.transactionJson net) . map snd <$> h ctx.state i)
    -- the content type of a block of Blockchain.info is that of what it is
    -- in, which the request chooses
    binfoBlockRoute =
      let e = Api.getBinfoBlock net
          answer ctx r =
            W.Streamed status200 (binfoBlockType r.hex)
              <$> guardRaw ctx (toPieces n =<< binfoBlockOf ctx.state r)
       in W.withMeta (Meta Long (Just (.binfoBlockRaw)) False) $
            withAction
              (W.Http (\ctx inc -> answer ctx <$> Warpy.parseRequest e.request inc))
              (W.serveWith e (\_ _ -> throwIO ServerError))
    -- the line stream of events, which a client may hold for days: its
    -- headers are sent at once, and then each event as it comes
    eventsRoute =
      let e = Api.getEvents net
       in W.withMeta (Meta Light Nothing True) $
            withAction
              (W.Http (\ctx inc -> eventLines ctx <$> Warpy.parseRequest e.request inc))
              (W.serveWith e (\_ _ -> throwIO ServerError))
    -- the events over a WebSocket, refused before it opens as the router
    -- refused it ('serveEventsSocket')
    eventsSocketRoute =
      let e = Api.eventsSocket net
       in W.withMeta (Meta Light Nothing True) $
            withAction
              ( W.Socket $ \ctx inc ->
                  (\r -> serveEventsSocket ctx.state (eventsOpenWith ctx.state r)) <$> Warpy.parseRequest e.request inc
              )
              (W.serveSocketWith e (\_ _ _ -> return ()))

-- | @\/blockchain\/rawaddr\/:addr@ under another name of the path, as the
-- store answers it at @\/blockchain\/address\/:addr@ and
-- @\/blockchain\/xpub\/:addr@.
rawAddrAt :: Text -> Warpy.Endpoint i o -> Warpy.Endpoint i o
rawAddrAt name e =
  e
    { Warpy.request = e.request {Warpy.pieces = map rename e.request.pieces},
      Warpy.operationId = Just ("getBinfoRawAddr_" <> name),
      Warpy.summary = e.summary <> ", at /blockchain/" <> name
    }
  where
    rename = \case
      Warpy.PSegment "rawaddr" -> Warpy.PSegment name
      other -> other

-- | The limits of the server, as the endpoint values document them.
apiLimits :: WebLimits -> Api.ApiLimits
apiLimits wl =
  Api.ApiLimits
    { maxItems = positive wl.maxItemCount,
      maxFullItems = positive wl.maxFullItemCount,
      defItems = positive wl.defItemCount,
      maxOffset = positive wl.maxOffset
    }
  where
    positive x = if x > 0 then Just x else Nothing

-- | The line stream of events of @\/events@: its headers sent at once, then
-- the events that the client chose, as they come. A client that falls too
-- far behind falls off the log, and its stream is cut.
eventLines :: Ctx -> Api.EventsRequest -> IO W.Reply
eventLines ctx r = guardW ctx $ do
  (start, watch) <- eventsOpenWith st r >>= either throwIO return
  at <- newIORef start
  let next = do
        from <- readIORef at
        atomically (readEvents st.eventLog from) >>= \case
          Nothing -> throwIO FellBehind
          Just entries -> do
            writeIORef at (from + fromIntegral (length entries))
            fmap (Builder.toLazyByteString . mconcat) . forM (Foldable.toList entries) $ \e -> do
              wanted <- atomically (stateTVar watch (relevant st.config.store.net st.query.maxGap e.seen))
              return (if wanted then fromEncoding (toEncoding e.event) <> "\n" else mempty)
  -- one piece at a time, in order, each the events after the last; the
  -- first one empty, for the status to go at once
  return (W.Streamed status200 [(hContentType, "application/json")] (W.rawPieces 1 (return mempty : repeat next)))
  where
    st = ctx.state

-- | The end of a stream of events whose client fell off the log.
data FellBehind = FellBehind
  deriving (Show)

instance Exception FellBehind

-- | Open the events of a client from what its request asks, parsed by
-- warpy: where in the log to begin, and what the client hears about from
-- the start (its addresses, xpub, filter and whether it is quiet).
eventsOpenWith :: WebState -> Api.EventsRequest -> IO (Either Except (Word64, TVar Watch))
eventsOpenWith st r =
  eventsStart st r.after >>= \case
    Left e -> return (Left e)
    Right start -> case commands of
      Left why -> return (Left (UserError why))
      Right cmds -> do
        watch <- newTVarIO everything
        let run [] = return (Right (start, watch))
            run (cmd : rest) =
              command own.net st.query.maxGap (watching st) watch cmd >>= \case
                Left why -> return (Left (UserError why))
                Right () -> run rest
        run cmds
  where
    own = st.config.store
    commands = do
      filters <- case r.filter of
        Nothing -> Right []
        Just hex -> do
          -- the numbers of a filter are zero when left out
          let number = maybe 0 id
              json =
                A.object
                  [ "type" A..= A.String "filterload",
                    "filter" A..= hex,
                    "functions" A..= number r.functions,
                    "tweak" A..= number r.tweak,
                    "flags" A..= number r.flags
                  ]
          maybe (Left "Could not read parameter filter") (Right . pure) (parseMaybe (unmarshalValue own.net) json)
      when (isNothing r.xpub && not (null r.derive)) (Left "Parameter derive needs xpub")
      let types = if null r.derive then [DeriveNormal] else nub r.derive
      return $
        [EventNone | r.quiet]
          <> [EventWatch r.addresses | not (null r.addresses)]
          <> [EventWatchXPub XPubSpec {key, deriv} | key <- maybeToList r.xpub, deriv <- types]
          <> filters
