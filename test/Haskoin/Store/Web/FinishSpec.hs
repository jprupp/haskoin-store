-- | What every request has around its route ("Haskoin.Store.Web.Finish"):
-- the headers and the body of its answer, the date, and the log.
module Haskoin.Store.Web.FinishSpec (spec) where

import Control.Exception (ErrorCall (..), evaluate, throwIO, try)
import Data.ByteString (ByteString)
import Data.ByteString.Builder qualified as B
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Data.Time.Clock.System (SystemTime (..))
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word64)
import Haskoin (Net (..))
import Haskoin.Store.Api.Binfo qualified as Api (getBinfoBalance)
import Haskoin.Store.Api.Health qualified as Api (getHealth)
import Haskoin.Store.Data (ServiceHealth (..), healthOf, serviceCheck)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Samples (withSamples)
import Haskoin.Store.Web.Finish
import Network.HTTP.Types
import Network.Wai
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Log.FastLogger (fromLogStr)
import System.Mem.StableName (makeStableName)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
import Text.Read (readMaybe)
import Warpy.Endpoint (Endpoint (..))
import Warpy.Response qualified as Warpy (Outgoing (..), Response (..))

-- | The second at which the answers of these tests are made.
aSecond :: Int64
aSecond = 1_766_311_200

-- | The @Date@ of a second.
dateOf :: Int64 -> ByteString
dateOf =
  C.pack
    . formatTime defaultTimeLocale "%a, %d %b %Y %H:%M:%S GMT"
    . posixSecondsToUTCTime
    . fromIntegral

-- | The layer at 'aSecond' of the day, given its other clock, its logger
-- and whether it has an access log. It warns of requests of a second.
layer :: IO Word64 -> Logger -> Bool -> IO Middleware
layer clock logger accessLog = do
  let time = return (MkSystemTime aSecond 0)
  headers <- newOfSecond (MkSystemTime 0 0)
  return (finishing Finishing {clock, time, logger, accessLog, slow = 1, metrics = Nothing, headers})

-- | A logger that says nothing.
quiet :: Logger
quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

-- | An answer as a client sees it: whether it is sent whole or as a
-- stream, its status, its headers in order, and its bytes.
data Seen = Seen !Bool !Status !ResponseHeaders !L.ByteString
  deriving stock (Eq, Show)

-- | What a middleware makes of an answer to a request, and the method that
-- the route sees.
seenThrough :: Middleware -> Response -> Request -> IO (Seen, Method)
seenThrough middleware answer req = do
  method <- newIORef ""
  seen <- newIORef Nothing
  let app r send = writeIORef method (requestMethod r) >> send answer
      respond res = do
        let (status, headers, withBody) = responseToStream res
            whole = case res of
              ResponseBuilder {} -> True
              _ -> False
        body <- newIORef mempty
        withBody $ \stream -> stream (\b -> modifyIORef' body (<> b)) (modifyIORef' body (<> "|"))
        bytes <- B.toLazyByteString <$> readIORef body
        writeIORef seen (Just (Seen whole status headers bytes))
        return ResponseReceived
  ResponseReceived <- middleware app req respond
  (,) <$> (readIORef seen >>= maybe (fail "No answer was sent") return) <*> readIORef method

-- | The layer as a chain of middleware, each with one thing to do, which
-- says what the answers must be.
chain :: Middleware
chain = adding ("Date", dateOf aSecond) . adding ("Access-Control-Allow-Origin", "*") . headed . compressed
  where
    adding header = modifyResponse (mapResponseHeaders (header :))
    headed app req respond
      | requestMethod req == "HEAD" =
          app req {requestMethod = "GET"} $ \res ->
            let (status, headers, _) = responseToStream res in respond (responseBuilder status headers mempty)
      | otherwise = app req respond

-- | A request, half of them with codings that the client reads.
someRequest :: Gen Request
someRequest = do
  method <- elements ["GET", "GET", "HEAD", "POST", "OPTIONS"]
  path <- elements [["health"], ["events"], ["address", "x", "balance"]]
  coding <-
    oneof
      [ return [],
        elements
          [ [("Accept-Encoding", "zstd")],
            [("accept-encoding", "gzip, deflate")],
            [("Accept-Encoding", "identity")],
            [("Accept-Encoding", "br"), ("Accept-Encoding", "gzip")],
            [("Accept-Encoding", "")]
          ]
      ]
  return defaultRequest {requestMethod = method, pathInfo = path, requestHeaders = ("Host", "store") : coding}

-- | An answer: half of them with the headers of most routes, and the rest
-- with headers that the compression reads or changes.
someAnswer :: Gen Response
someAnswer = do
  status <-
    oneof
      [ return status200,
        elements [status201, status204, status206, status304, status400, status429, status500, status503]
      ]
  headers <- oneof [elements [[json], [json, noStore], [utf8Json]], sublistOf (json : others) >>= shuffle]
  body <- elements ["", "[1,2]", L.fromStrict (C.replicate 5000 'a')]
  elements
    [ responseLBS status headers body,
      responseStream status headers (\write flush -> write "[" >> flush >> write (B.lazyByteString body) >> write "]")
    ]
  where
    json = ("Content-Type", "application/json")
    utf8Json = ("Content-Type", "application/json; charset=utf-8")
    noStore = ("Cache-Control", "no-store")
    others =
      [ noStore,
        utf8Json,
        ("Content-Type", "application/octet-stream"),
        ("content-type", "text/html; charset=utf-8"),
        ("Vary", "Origin"),
        ("Vary", "*"),
        ("Vary", "accept-encoding"),
        ("Content-Encoding", "gzip"),
        ("Content-Length", "5"),
        ("ETag", "\"x\""),
        ("Retry-After", "1"),
        ("Allow", "GET, HEAD")
      ]

-- | What the log has after a request that is answered with a status, after
-- a number of milliseconds, by a server that warns of requests of a second.
-- The milliseconds are those of a clock that the test moves: nothing waits.
logged :: Bool -> [T.Text] -> Int -> Int -> IO [T.Text]
logged = loggedSending (const (return ()))

-- | 'logged', with what sending the response does, given how to move the
-- clock by so many milliseconds: take time, or fail as when the client
-- leaves.
loggedSending :: ((Int -> IO ()) -> IO ()) -> Bool -> [T.Text] -> Int -> Int -> IO [T.Text]
loggedSending send access path status wait = do
  now <- newIORef (1_000_000_000 :: Word64)
  let move ms = modifyIORef' now (+ fromIntegral ms * 1_000_000)
  said <- newIORef []
  let keep line = modifyIORef' said (decodeUtf8 (fromLogStr line) :)
      logger = Logger {level = LevelDebug, source = "", priorities = False, push = keep}
      answer = case status of
        200 -> status200
        404 -> status404
        503 -> status503
        _ -> status500
      app _ respond = move wait >> respond (responseLBS answer [] "")
      sending _ = send move >> return ResponseReceived
  finished <- layer (readIORef now) logger access
  _ <- try @ErrorCall (finished app defaultRequest {pathInfo = path} sending)
  reverse <$> readIORef said

-- | The level of each line of a log, as the line names it at its start.
levels :: [T.Text] -> [T.Text]
levels = map (T.takeWhile (`notElem` ['#', ']']) . T.drop 1)

-- | The seconds of a "Slow request" line of the log.
slowSeconds :: T.Text -> Maybe Double
slowSeconds t = case T.breakOn "Slow request, " t of
  (_, r) | not (T.null r) -> readMaybe (T.unpack (T.takeWhile (/= ' ') (T.drop 14 r)))
  _ -> Nothing

spec :: Spec
spec = do
  describe "an answer" $ do
    it "of nothing but JSON has the date, the origin, its type and Vary, in this order" $ do
      finished <- layer (return 0) quiet False
      let headers =
            [ ("Date", dateOf aSecond),
              ("Access-Control-Allow-Origin", "*"),
              ("Content-Type", "application/json"),
              ("Vary", "Accept-Encoding")
            ]
          json = responseLBS status200 [("Content-Type", "application/json")] "{}"
      seenThrough finished json defaultRequest `shouldReturn` (Seen True status200 headers "{}", "GET")
      seenThrough finished json defaultRequest {requestMethod = "HEAD"}
        `shouldReturn` (Seen True status200 headers "", "GET")
    it "shares its headers with those of its second: of JSON, of /health and of Blockchain.info" $ do
      finished <- layer (return 0) quiet False
      let healthy = healthOf [serviceCheck ServiceHealth {version = "1", net = "btc", time = 0}]
          balances = (Api.getBinfoBalance @'Btc).response.send mempty
          health = Api.getHealth.response.send healthy
          -- the list itself: an equal one made again is another object
          headersOf own = do
            sent <- newIORef []
            ResponseReceived <- finished (\_ send -> send (responseLBS status200 own "{}")) defaultRequest $ \res -> do
              writeIORef sent =<< evaluate (responseHeaders res)
              return ResponseReceived
            makeStableName =<< evaluate =<< readIORef sent
          shares what own = do
            same <- (==) <$> headersOf own <*> headersOf own
            (what :: String, same) `shouldBe` (what, True)
      health.status `shouldBe` status200
      shares "JSON" [("Content-Type", "application/json")]
      shares "/health" health.headers
      shares "Blockchain.info" balances.headers
    -- the lists that the answers of a second share are a shorter way to the
    -- same headers, and nothing else may differ either
    prop "is what a chain of middleware makes of it, one for each header" . withSamples 500 $
      forAll someRequest $ \req ->
        forAllBlind someAnswer $ \answer -> ioProperty $ do
          finished <- layer (return 0) quiet False
          (===) <$> seenThrough finished answer req <*> seenThrough chain answer req
  describe "the Date header" $
    -- no thread makes it: the first response of each second does
    it "is the date of the response's second, made again in the next second" $ do
      ref <- newOfSecond (MkSystemTime aSecond 250_000_000)
      let dateAt s ns = do
            shared <- ofSecond ref (MkSystemTime s ns)
            -- the lists of headers carry the same date
            map (lookup "Date" . snd) shared.ready `shouldSatisfy` all (== Just (snd shared.date))
            return (snd shared.date)
      dateAt aSecond 500_000_000 `shouldReturn` dateOf aSecond
      -- the last nanosecond of the second, and the first of the next
      dateAt aSecond 999_999_999 `shouldReturn` dateOf aSecond
      dateAt (aSecond + 1) 0 `shouldReturn` dateOf (aSecond + 1)
      dateAt (aSecond + 1) 500_000_000 `shouldReturn` dateOf (aSecond + 1)
      -- a second that comes later, past those between
      dateAt (aSecond + 61) 200_000_000 `shouldReturn` dateOf (aSecond + 61)
      dateOf (aSecond + 1) `shouldNotBe` dateOf aSecond
  describe "log of requests" $ do
    it "has an error only for an error of the server" $ do
      levels <$> logged False ["block", "best"] 200 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["address", "x"] 404 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["health"] 503 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["block", "best"] 500 0 `shouldReturn` ["Error"]
    it "warns of a request that took long, and not of the stream of events" $ do
      slow <- logged False ["xpub", "x"] 200 1100
      levels slow `shouldBe` ["Debug", "Warn"]
      last slow `shouldSatisfy` T.isInfixOf "Slow request, "
      slowSeconds (last slow) `shouldBe` Just 1.1
      -- the bound itself is slow, and just under it is not
      levels <$> logged False ["xpub", "x"] 200 1000 `shouldReturn` ["Debug", "Warn"]
      levels <$> logged False ["xpub", "x"] 200 999 `shouldReturn` ["Debug"]
      levels <$> logged False ["events"] 200 1100 `shouldReturn` ["Debug"]
    it "counts the time of sending the response" $ do
      slow <- loggedSending ($ 1100) False ["block", "x", "raw"] 200 0
      levels slow `shouldBe` ["Debug", "Warn"]
      slowSeconds (last slow) `shouldBe` Just 1.1
    it "logs a response cut short, and passes the failure on" $ do
      let leave move = move 1100 >> throwIO (ErrorCall "client left")
      cut <- loggedSending leave False ["block", "x", "raw"] 200 0
      levels cut `shouldBe` ["Debug", "Warn"]
      last cut `shouldSatisfy` T.isInfixOf "200 OK, cut short"
      finished <- layer (return 0) quiet False
      let app _ respond = respond (responseLBS status200 [] "")
          sending _ = throwIO (ErrorCall "client left")
      finished app defaultRequest sending `shouldThrow` (== ErrorCall "client left")
    it "has every request as information when the access log is on" $ do
      lines' <- logged True ["block", "best"] 200 0
      levels lines' `shouldBe` ["Info"]
      -- the address of the client, the request, the status and the time
      last lines' `shouldSatisfy` T.isInfixOf "0.0.0.0:0 GET"
      last lines' `shouldSatisfy` T.isInfixOf ": 200 OK, "
      last lines' `shouldSatisfy` T.isSuffixOf " ms\n"
      levels <$> logged True ["block", "best"] 500 0 `shouldReturn` ["Error"]
