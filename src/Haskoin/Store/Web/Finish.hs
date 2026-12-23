{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Web.Finish
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What every HTTP request has around its route: its answer is counted, gets
-- the headers that all of them have, is compressed for a client that reads
-- that, and is logged. A WebSocket has none of it. It is an internal
-- module, for "Haskoin.Store.Web" and the tests.
--
-- = One layer
--
-- The server answers small requests mostly, and those cost little more
-- than what is around them. So this is one middleware ('finishing') that
-- takes the answer of the route once, and not a chain of them, where each
-- one takes the answer of the one before and makes it again with one more
-- header.
--
-- Most routes answer a 200 with one of three sets of headers: that of
-- JSON, that of @\/health@, JSON that no cache may keep, and that of the
-- Blockchain.info API and the double-spend proofs, JSON whose type names
-- its charset. Every answer of one second gets the same added to its set:
-- the date and @Access-Control-Allow-Origin: *@, with which a page of any
-- site may read the answer, in front, and @Vary: Accept-Encoding@ behind.
-- So for a client that asks for no compression the headers are one of
-- three lists, made by the first answer of the second and shared by the
-- others ('ofSecond'). Every other answer, of an error, with other headers
-- or for a client that reads zstd or gzip, goes through the compression,
-- which chooses its headers, and gets the first two in front. The order of
-- the headers is the same either way.
module Haskoin.Store.Web.Finish
  ( -- * The layer
    Finishing (..),
    newFinishing,
    finishing,
    compressed,

    -- * The headers of a second
    OfSecond (..),
    newOfSecond,
    ofSecond,

    -- * Logs
    fmtReq,
  )
where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless, when)
import Data.ByteString.Char8 qualified as C
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock.System (SystemTime (..), getSystemTime, systemToUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word32, Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Store.Exception (onException)
import Haskoin.Store.Log (LogLevel (..), Logger (..), logDebug, logError, logInfo, logWarn)
import Haskoin.Store.Web.State (WebMetrics (..))
import Network.HTTP.Types
  ( Header,
    ResponseHeaders,
    Status (..),
    hAcceptEncoding,
    hCacheControl,
    hContentType,
    hDate,
    hVary,
    methodGet,
    methodHead,
    status429,
    status503,
    statusIsClientError,
    statusIsServerError,
  )
import Network.Socket (SockAddr (SockAddrUnix))
import Network.Wai
  ( Middleware,
    Request (..),
    mapResponseHeaders,
    responseBuilder,
    responseStatus,
    responseToStream,
  )
import Network.Wai.Internal (Response (..))
import Numeric (showFFloat)
import System.Metrics.StatsD (incrementCounter)
import Warpy.Compression qualified as Compression

-- | What the layer reads and keeps. The two clocks are fields so that a
-- test moves them instead of waiting.
data Finishing = Finishing
  { -- | nanoseconds of a clock that never goes back, for how long a request
    -- took
    clock :: !(IO Word64),
    -- | the time of day, for the @Date@ header
    time :: !(IO SystemTime),
    logger :: !Logger,
    -- | whether every request is logged as information
    accessLog :: !Bool,
    -- | from how many seconds on a request gets a warning
    slow :: !Word32,
    metrics :: !(Maybe WebMetrics),
    -- | the headers of the second of the last answer
    headers :: !(IORef OfSecond)
  }

-- | The layer of a server, on the clocks of the machine: its logger,
-- whether it keeps an access log, the seconds of a slow request, and what
-- counts its answers.
newFinishing :: Logger -> Bool -> Word32 -> Maybe WebMetrics -> IO Finishing
newFinishing logger accessLog slow metrics = do
  headers <- newOfSecond =<< getSystemTime
  return Finishing {clock = getMonotonicTimeNSec, time = getSystemTime, logger, accessLog, slow, metrics, headers}

-- | Everything around a route, in one step on its answer.
--
-- A @HEAD@ is answered as the @GET@ of the same address, with its status
-- and headers and an empty body. A body in pieces is dropped unread, so
-- what it would have fetched is not fetched.
--
-- The answer is logged once its last byte is handed to the connection, or
-- when it is cut short, by the client leaving or by a failure
-- (@report@). The log has the status only, and not the answer, so that the
-- body can be collected while it is sent.
finishing :: Finishing -> Middleware
finishing f app req respond = do
  start <- f.clock
  app asked $ \res -> do
    let !status = responseStatus res
    forM_ f.metrics $ \m -> counted m req status
    now <- ofSecond f.headers =<< f.time
    let told cut = f.clock >>= \end -> report f req status (end - start) cut
    sent <- finished now res `onException` told True
    told False
    return sent
  where
    onlyHead = requestMethod req == methodHead
    asked
      | onlyHead = req {requestMethod = methodGet}
      | otherwise = req
    finished now = \case
      ResponseBuilder status hs body
        | Just made <- readyFor status hs -> respond (ResponseBuilder status made (if onlyHead then mempty else body))
      ResponseStream status hs body
        | Just made <- readyFor status hs ->
            respond (if onlyHead then ResponseBuilder status made mempty else ResponseStream status made body)
      res -> compressed (\_ answer -> answer res) asked (respond . mapResponseHeaders inFront . bodiless)
      where
        inFront hs = now.date : anyOrigin : hs
        -- where the compression would only add its @Vary@ to these headers
        readyFor status hs
          | statusCode status == 200,
            all ((/= hAcceptEncoding) . fst) (requestHeaders req),
            not (uncompressed req) =
              lookup hs now.ready
          | otherwise = Nothing
    bodiless res
      | onlyHead = let (status, hs, _) = responseToStream res in responseBuilder status hs mempty
      | otherwise = res

-- | The compression of the answers, with zstd for a client that says it
-- reads it, and with gzip for one that reads only that: JSON shrinks
-- several times over, and zstd takes a quarter of the time of gzip on a
-- long answer. The middleware also puts @Vary: Accept-Encoding@ on every
-- answer whose form depends on what the client reads, so that a cache
-- between the client and the server does not give a compressed answer to a
-- client that cannot read it.
compressed :: Middleware
compressed =
  either (error . T.unpack) id $
    Compression.compressing Compression.defaultCompression {Compression.exempt = uncompressed}

-- | The requests whose answers are not compressed: the events. That is a
-- stream that stays open for hours, of small events, which would hold a
-- compressor (1.4 MB with zstd) for each client and save little.
uncompressed :: Request -> Bool
uncompressed req = pathInfo req == ["events"]

-- | What the answers of one second share.
data OfSecond = OfSecond
  { -- | the second, since 1970
    second :: !Int64,
    -- | its @Date@
    date :: !Header,
    -- | the sets of headers that most routes answer with, each with all the
    -- headers that such an answer is sent with
    ready :: ![(ResponseHeaders, ResponseHeaders)]
  }

-- | Those of a time, to keep for 'ofSecond'.
newOfSecond :: SystemTime -> IO (IORef OfSecond)
newOfSecond now = newIORef =<< evaluate (madeAt now)

-- | The headers of a time: those kept, if they are of its second, or made
-- whole and kept. Two answers at the start of a second may each make them;
-- both make the same.
--
-- The date is from the store's own clock, so that Warp does not add its
-- own. Warp keeps the date in a value that it makes again once a second
-- and does not compute until a response needs it: the first response of
-- the second computes it, and the others wait for it. When that thread is
-- stopped in the middle, at the end of its time slice on a busy core,
-- every response waits until it runs again. Here no answer waits for
-- another thread. A thread of its own that made the date would wake an
-- idle store every second for no answer.
ofSecond :: IORef OfSecond -> SystemTime -> IO OfSecond
ofSecond ref now = do
  kept <- readIORef ref
  if systemSeconds now == kept.second
    then return kept
    else do
      made <- evaluate (madeAt now)
      writeIORef ref made
      return made

-- | The headers of a time, computed whole: the lists are written out, since
-- a list left to compute would be computed by one answer while others wait.
madeAt :: SystemTime -> OfSecond
madeAt now =
  OfSecond
    { second = systemSeconds now,
      date,
      ready =
        [ ([json], [date, anyOrigin, json, vary]),
          ([json, noStore], [date, anyOrigin, json, noStore, vary]),
          ([utf8Json], [date, anyOrigin, utf8Json, vary])
        ]
    }
  where
    json = (hContentType, "application/json")
    utf8Json = (hContentType, "application/json; charset=utf-8")
    noStore = (hCacheControl, "no-store")
    vary = (hVary, "Accept-Encoding")
    !date = (hDate, value)
    !value = C.pack (formatTime defaultTimeLocale "%a, %d %b %Y %H:%M:%S GMT" (systemToUTCTime now))

-- | The header that lets a page of any site read the answer.
anyOrigin :: Header
anyOrigin = ("Access-Control-Allow-Origin", "*")

-- | Count the errors that are answered: a 429 is refused, another 4xx a
-- client error, a 5xx a server error. The 503 of @\/health@ is an answer,
-- not an error.
counted :: WebMetrics -> Request -> Status -> IO ()
counted m req status =
  unless (status == status503 && pathInfo req == ["health"]) $
    if
      | status == status429 -> incrementCounter m.refused 1
      | statusIsClientError status -> incrementCounter m.clientErrors 1
      | statusIsServerError status -> incrementCounter m.serverErrors 1
      | otherwise -> return ()

-- | Log a request with the status of its answer, the nanoseconds that it
-- took, and whether it was cut short. Only an error of the server is
-- logged as one: a request that the server could not answer although
-- nothing was wrong with it (500).
--
-- A request that the client got wrong (400, 404) is the client's error,
-- and a public server gets them all day. A 503 is the server saying that
-- it is not ready, which its health check and its fleet already report.
-- Both are logged for debugging, as successes are; logged as errors they
-- hid the ones that are.
--
-- A request that took a number of seconds or more to answer gets a
-- warning, with how long it took. That is the one thing
-- about a single request that says something of the server: a query that
-- reads far more than it should, or a database that has become slow. The
-- time runs until the last byte of the response is handed to the
-- connection. A long answer is sent while it is read
-- ("Haskoin.Store.Web.Pieces"), so the time that its status took to make
-- says little: the reads that matter come after it. The price is that a
-- client on a slow line, or a proxy that reads slowly, can make a request
-- slow too. A response cut short is logged with what it took until then.
-- The stream of events, whose response never ends, is left out.
--
-- With the access log on, every request is logged as information instead
-- of for debugging, with the address of the client and the time it took.
-- It is off by default: a public server has a proxy in front that keeps
-- such a log, and knows the address of the client, where the server sees
-- that of the proxy unless the proxy passes it on in @X-Forwarded-For@.
-- It is for a server that is run without one. A client on a Unix socket
-- ("Haskoin.Store.Web.Listen") has no address and shows as @unix@.
--
-- Most requests write no line, so a text is made only where one is.
report :: Finishing -> Request -> Status -> Word64 -> Bool -> IO ()
report f req status took cut = do
  if
    | statusIsServerError status && status /= status503 -> logError f.logger (fmtAnswer req status cut)
    | f.accessLog ->
        logInfo f.logger $
          fmtClient req <> " " <> fmtAnswer req status cut <> ", " <> tenths (fromIntegral took / 1e6) <> " ms"
    | f.logger.level <= LevelDebug -> logDebug f.logger (fmtAnswer req status cut)
    | otherwise -> return ()
  when (took >= fromIntegral f.slow * 1_000_000_000 && pathInfo req /= ["events"]) $
    logWarn f.logger $
      "Slow request, " <> tenths (fromIntegral took / 1e9) <> " seconds: " <> fmtAnswer req status cut

-- | A request with the status of its answer, for logs.
fmtAnswer :: Request -> Status -> Bool -> Text
fmtAnswer req status cut = fmtReq req <> ": " <> fmtStatus status <> if cut then ", cut short" else ""

-- | A number with one decimal.
tenths :: Double -> Text
tenths x = T.pack (showFFloat (Just 1) x "")

-- | The address of the client of a request: what a proxy says it is, or
-- that of the connection.
fmtClient :: Request -> Text
fmtClient req = case lookup "X-Forwarded-For" (requestHeaders req) of
  Just given -> T.strip (T.takeWhile (/= ',') (T.decodeUtf8Lenient given))
  Nothing -> case remoteHost req of
    -- a client on a Unix socket has no address
    SockAddrUnix _ -> "unix"
    a -> T.pack (show a)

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
