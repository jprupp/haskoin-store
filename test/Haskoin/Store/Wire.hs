-- |
-- What the web server refuses, and how: a regression test of the wire. A
-- server of the tests records each request that it answers with 300 or
-- more while the recorder is on ('recorded'), with the parts that change
-- from one chain of the tests to the next blurred ('expectation'), and the
-- integration specs compare them with the answers kept in
-- @test\/data\/wire\/@.
--
-- The corpus is made of the endpoint values of haskoin-core: each with
-- inputs rendered by its own request ('probesOf'), and each of those
-- changed in every way that a request can be wrong ('mutations'). The
-- answers kept are those of the routes that warpy-server makes of the
-- endpoint values: a wrong method answers 405 with @Allow@, the boolean
-- parameters (@notx@ and the like) are refused with 400 when malformed, and
-- only the unknown parameters are named.
module Haskoin.Store.Wire
  ( -- * Recording
    Wire (..),
    newWire,
    runWebRecorded,
    Answer (..),

    -- * The corpus
    Samples (..),
    Probe (..),
    Ask (..),
    probe,
    probesOf,
    mutations,
    sendAsk,
    fetchAsk,
  )
where

import Codec.Compression.GZip qualified as GZip
import Control.Concurrent.Async (race_)
import Control.Concurrent.STM (TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO)
import Control.Exception (SomeException, evaluate, toException, try)
import Control.Monad (void, when)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (encode)
import Data.CaseInsensitive qualified as CI
import Data.Char (isAlphaNum, isDigit)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (isJust, isNothing, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Calendar (fromGregorian)
import Data.Word (Word64)
import Haskoin.Address (Address)
import Haskoin.Block (BlockHash)
import Haskoin.Crypto.Hash (Hash160)
import Haskoin.Crypto.Keys (PublicKey, XPubKey)
import Haskoin.Network (KnownNetwork, Net, Network)
import Haskoin.Store (WebConfig (..), serveWeb)
import Haskoin.Store.Api.Addresses qualified as Api
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.Api.Binfo.Query qualified as Api
import Haskoin.Store.Api.Blocks qualified as Api
import Haskoin.Store.Api.Common qualified as Api
import Haskoin.Store.Api.Events qualified as Api
import Haskoin.Store.Api.Health qualified as Api
import Haskoin.Store.Api.Mempool qualified as Api
import Haskoin.Store.Api.Transactions qualified as Api
import Haskoin.Store.Api.XPubs qualified as Api
import Haskoin.Store.Data
  ( BinfoAddr (..),
    BinfoBlockId (..),
    BinfoFilter (..),
    BinfoHeight (..),
    BinfoTxId (..),
    DeriveType (..),
  )
import Haskoin.Store.Web.Health (dbStatsEndpoint)
import Haskoin.Store.WebCommon
import Haskoin.Transaction (Tx, TxHash)
import Haskoin.Util (encodeHex)
import Network.HTTP.Client qualified as H
import Network.HTTP.Types
  ( Method,
    ResponseHeaders,
    Status,
    methodDelete,
    methodGet,
    methodHead,
    methodOptions,
    methodPost,
    methodPut,
    renderQuery,
    status200,
    statusCode,
  )
import Network.Socket (Socket)
import Network.Wai
  ( Application,
    Request,
    rawPathInfo,
    rawQueryString,
    requestMethod,
    responseLBS,
    responseToStream,
    setRequestBodyChunks,
    strictRequestBody,
  )
import Network.Wai.Handler.Warp (runSettingsSocket)
import Network.Wai.Handler.WebSockets (isWebSocketsReq)
import Network.Wai.Internal (ResponseReceived (..))
import Numeric.Natural (Natural)
import System.Timeout (timeout)
import Warpy.Endpoint qualified as Warpy
import Warpy.Request qualified as Warpy

-------------------------------------------------------------------------------
-- Recording
-------------------------------------------------------------------------------

-- | What the recorder saw: whether it records, and each request that the
-- server refused, with its answer, as 'expectation' writes them.
data Wire = Wire
  { on :: IORef Bool,
    refusals :: IORef [(Text, Text)],
    -- | how many streams of events went through unrefused: what a client
    -- of such a stream waits for, as the stream itself does not end
    passed :: TVar Int
  }

-- | A recorder that is off.
newWire :: IO Wire
newWire = Wire <$> newIORef False <*> newIORef [] <*> newTVarIO 0

-- | Serve a store on a socket, each refusal recorded while the recorder is
-- on.
runWebRecorded :: (KnownNetwork n) => Wire -> WebConfig n -> Socket -> IO ()
runWebRecorded w config sock = serveWeb config (\settings -> runSettingsSocket settings sock . recorded w)

-- | An answer, read whole; of a stream of events that is not refused,
-- which does not end, the status and headers only.
data Answer = Answer
  { status :: !Status,
    headers :: !ResponseHeaders,
    body :: !L.ByteString,
    -- | the body without the compression of the answer, where it has one
    -- and it is whole
    unpacked :: !L.ByteString,
    complete :: !Bool
  }

-- | Answer with the application, and keep what it refused. A WebSocket, the
-- documentation and a stream of events that is not refused go through as
-- they are: they do not end, or change on purpose.
recorded :: Wire -> Application -> Application
recorded w app req respond =
  readIORef w.on >>= \case
    False -> app req respond
    True
      | isWebSocketsReq req -> app req respond
      | rawPathInfo req `elem` ["/", "/swagger.yaml", "/openapi.json"] -> app req respond
      | otherwise -> do
          bytes <- strictRequestBody req
          let events = C.filter (/= '/') (rawPathInfo req) == "events"
          b <- answerOf events app =<< withBody bytes req
          if b.status == status200 && events
            then atomically (modifyTVar' w.passed (+ 1)) >> app req respond
            else do
              remember w req bytes b
              respond (responseLBS b.status b.headers b.body)

-- | Keep a refusal (an answer of 300 or more) as 'expectation' writes it.
remember :: Wire -> Request -> L.ByteString -> Answer -> IO ()
remember w req bytes b
  -- what a node says of a transaction drawn at random depends on the draw
  | "A node refused" `B.isInfixOf` L.toStrict b.unpacked = return ()
  | statusCode b.status >= 300 && b.complete = modifyIORef' w.refusals (expectation req bytes b :)
  | otherwise = return ()

-- | A request and its answer as words, with what changes from one chain of
-- the tests to the next taken out: a long piece of a path, a query or a
-- body (a hash, an address, an extended key) is written @*@, and so is a
-- number of 9 to 13 digits in a path or a query, a time in seconds or
-- milliseconds (that of a block, which the chain of each run has its own
-- of; a value out of range, of 20 digits, stays); the size of a body is not
-- given.
expectation :: Request -> L.ByteString -> Answer -> (Text, Text)
expectation req bytes b =
  ( blurWith
      (\t -> T.length t >= 9 && T.length t <= 13 && T.all isDigit t)
      (T.decodeUtf8Lenient (requestMethod req <> " " <> rawPathInfo req <> rawQueryString req))
      <> (if L.null bytes then "" else " with a body"),
    T.unwords
      ( T.pack (show (statusCode b.status))
          : [T.decodeUtf8Lenient (CI.original k) <> ": " <> T.decodeUtf8Lenient v | (k, v) <- b.headers, k `elem` kept]
      )
      <> " "
      <> blurWith (const False) (T.decodeUtf8Lenient (L.toStrict b.unpacked))
  )
  where
    kept = ["Content-Type", "Allow", "Retry-After"]
    blurWith also = T.concat . map (star also) . T.groupBy (\x y -> keep x == keep y)
    star also t
      | T.length t > 20 && T.all keep t = "*"
      | also t = "*"
      | otherwise = t
    keep c = isAlphaNum c || c == ':'

-- | The same request, with a body that can be read again.
withBody :: L.ByteString -> Request -> IO Request
withBody bytes req = do
  left <- newIORef (L.toChunks bytes)
  let next = atomicModifyIORef' left $ \case
        [] -> ([], B.empty)
        c : cs -> (cs, c)
  return (setRequestBodyChunks next req)

-- | What an application answers to a request; for a stream of events, if
-- the first argument says so, the body only of a refusal, as the stream
-- itself does not end. A minute bounds an answer that hangs.
answerOf :: Bool -> Application -> Request -> IO Answer
answerOf events app req = do
  got <- newIORef Nothing
  answered <- timeout 60000000 . app req $ \res -> do
    let (st, hs, streamed) = responseToStream res
        endless = events && st == status200
    acc <- newIORef (mempty :: Builder)
    whole <-
      if endless
        then return False
        else True <$ streamed (\write -> write (\b -> modifyIORef' acc (<> b)) (return ()))
    bytes <- toLazyByteString <$> readIORef acc
    -- a body compressed in pieces as they are sent depends on the pieces
    decoded <-
      if lookup "Content-Encoding" hs == Just "gzip"
        then try (evaluate (L.toStrict (GZip.decompress bytes)))
        else return (Left (toException (userError "plain")))
    let unpacked = either (\(_ :: SomeException) -> bytes) L.fromStrict decoded
    writeIORef got (Just (Answer st hs bytes unpacked whole))
    return ResponseReceived
  when (isNothing answered) (fail ("The application did not answer in a minute: " <> show (rawPathInfo req)))
  readIORef got >>= maybe (fail "The application did not answer") return

-------------------------------------------------------------------------------
-- The corpus
-------------------------------------------------------------------------------

-- | Values that the store has, to ask about, and values that it does not.
data Samples (n :: Net) = Samples
  { blocks :: ![BlockHash],
    heights :: ![Natural],
    times :: ![Word64],
    txids :: ![TxHash],
    addresses :: ![Address n],
    xpubs :: ![XPubKey],
    categories :: ![TxHash],
    pubKeys :: ![PublicKey],
    hashes :: ![Hash160],
    -- | a transaction to publish that the node refuses
    refused :: !(Tx n)
  }

-- | A request that an endpoint value renders, with what the comparison
-- needs to know of its endpoint: its method, whether it is also answered
-- under @POST@, which segments of its path are values, and the names of
-- its parameters.
data Probe = Probe
  { method :: !Method,
    posted :: !Bool,
    captured :: ![Bool],
    names :: ![Text],
    rendered :: !Warpy.Rendered
  }

-- | A request to send.
data Ask = Ask
  { verb :: !Method,
    route :: ![Text],
    params :: ![(Text, Text)],
    payload :: !(Maybe (B.ByteString, L.ByteString))
  }

-- | The requests of an endpoint for some inputs.
probe :: Warpy.Endpoint i o -> [i] -> [Probe]
probe e is =
  [ Probe
      { method = e.method,
        posted = isJust e.alsoPosted,
        captured = [c | p <- e.request.pieces, Just c <- [isCapture p]],
        names = Warpy.queryNames e.request,
        rendered = r
      }
  | i <- is,
    Right r <- [Warpy.renderRequest e.request i]
  ]
  where
    isCapture = \case
      Warpy.PSegment _ -> Just False
      Warpy.PCapture {} -> Just True
      _ -> Nothing

-- | Requests of every endpoint of the API, by groups of the same endpoint;
-- the first of each group is the one to change in every way.
probesOf :: forall n. (KnownNetwork n) => Network n -> Api.ApiLimits -> Samples n -> [[Probe]]
probesOf net lims s =
  [ probe (Api.getBlockBest @n) [GetBlockBest (NoTx b) | b <- bools],
    probe (Api.getBlockBestRaw net) [GetBlockBestRaw],
    probe (Api.getBlockLatest @n) [GetBlockLatest (NoTx b) | b <- bools],
    probe (Api.getBlock @n) [GetBlock h (NoTx b) | h <- s.blocks, b <- bools],
    probe (Api.getBlockRaw net) [GetBlockRaw h | h <- s.blocks],
    probe (Api.getBlocks @n) [GetBlocks s.blocks (NoTx b) | b <- bools],
    probe (Api.getBlockHeight @n) [GetBlockHeight (HeightParam h) (NoTx b) | h <- s.heights, b <- bools],
    probe (Api.getBlockHeightRaw @n) [GetBlockHeightRaw (HeightParam h) | h <- s.heights],
    probe (Api.getBlockTime @n) [GetBlockTime (TimeParam t) (NoTx False) | t <- s.times],
    probe (Api.getBlockTimeRaw net) [GetBlockTimeRaw (TimeParam t) | t <- s.times],
    probe (Api.getBlockMTP @n) [GetBlockMTP (TimeParam t) (NoTx False) | t <- s.times],
    probe (Api.getBlockMTPRaw net) [GetBlockMTPRaw (TimeParam t) | t <- s.times],
    probe (Api.getBlockHeights @n) [GetBlockHeights (HeightsParam s.heights) (NoTx b) | b <- bools],
    probe (Api.getTx @n) [GetTx t | t <- s.txids],
    probe (Api.getTxRaw @n) [GetTxRaw t | t <- s.txids],
    probe (Api.getTxs @n) [GetTxs s.txids],
    probe (Api.getTxsRaw @n) [GetTxsRaw s.txids],
    probe (Api.getTxsBlock @n) [GetTxsBlock h | h <- s.blocks],
    probe (Api.getTxsBlockRaw @n) [GetTxsBlockRaw h | h <- s.blocks],
    probe (Api.getTxAfter net) [GetTxAfter t (HeightParam h) | t <- take 2 s.txids, h <- s.heights],
    probe (Api.postTx @n) [PostTx s.refused],
    probe (Api.getAddrTxs @n lims) [GetAddrTxs a l | a <- s.addresses, l <- limits],
    probe (Api.getAddrTxsFull @n lims) [GetAddrTxsFull a l | a <- s.addresses, l <- limits],
    probe (Api.getAddrBalance @n) [GetAddrBalance a | a <- s.addresses],
    probe (Api.getAddrUnspent @n lims) [GetAddrUnspent a l | a <- s.addresses, l <- limits],
    probe (Api.getAddrsTxs @n lims) [GetAddrsTxs s.addresses l | l <- limits],
    probe (Api.getAddrsTxsFull @n lims) [GetAddrsTxsFull s.addresses l | l <- limits],
    probe (Api.getAddrsBalance @n) [GetAddrsBalance s.addresses],
    probe (Api.getAddrsUnspent @n lims) [GetAddrsUnspent s.addresses l | l <- limits],
    probe (Api.getAddrTokens @n) [GetAddrTokens a | a <- s.addresses],
    probe (Api.getTokenHolders @n) [GetTokenHolders c l o | c <- s.categories, (l, o) <- pages],
    probe (Api.getTokenUnspent @n lims) [GetTokenUnspent c l | c <- s.categories, l <- limits],
    probe (Api.getTokenTxs lims) [GetTokenTxs c l | c <- s.categories, l <- limits],
    probe (Api.getXPub net) [GetXPub x d | x <- s.xpubs, d <- derives],
    probe (Api.getXPubTxs net lims) [GetXPubTxs x d l | x <- s.xpubs, d <- derives, l <- limits],
    probe (Api.getXPubTxsFull @n lims) [GetXPubTxsFull x DeriveNormal l | x <- s.xpubs, l <- limits],
    probe (Api.getXPubBalances @n) [GetXPubBalances x d | x <- s.xpubs, d <- derives],
    probe
      (Api.getXPubUnspent @n lims)
      [GetXPubUnspent x d l | x <- s.xpubs, d <- derives, l <- limits],
    probe Api.getMempool [GetMempool l o | (l, o) <- pages],
    probe Api.getDsProofs [Api.DsProofs],
    probe Api.getDsProof (map (T.pack . show) s.txids),
    probe Api.getHealth [GetHealth],
    probe dbStatsEndpoint [GetDbStats],
    probe (Api.getEvents @n) events,
    probe (Api.getBinfoMultiAddr @n) [multiaddr w | w <- wallets],
    probe (Api.getBinfoBalance @n) [Api.BinfoBalanceRequest w c | w <- wallets, c <- bools],
    probe
      (Api.getBinfoRawAddr @n)
      [ Api.BinfoRawAddrRequest a d l 0 b
      | a <- binfoAddrs,
        d <- derives,
        l <- [Nothing, Just 2],
        b <- bools
      ],
    probe (Api.getBinfoUnspent @n) [Api.BinfoUnspentRequest w 250 0 b | w <- wallets, b <- bools],
    probe (Api.getBinfoHistory @n) [Api.BinfoHistoryRequest w day day Nothing | w <- wallets],
    probe (Api.getBinfoRawTx @n) [Api.BinfoTxRequest t h b | t <- binfoTxs, h <- bools, b <- bools],
    probe (Api.getBinfoBlock @n) [Api.BinfoBlockRequest k h b | k <- binfoBlocks, h <- bools, b <- bools],
    probe Api.getBinfoLatest [Api.BinfoLatestRequest b | b <- bools],
    probe (Api.getBinfoMempool @n) [Api.BinfoMempoolRequest l 0 b | l <- [Nothing, Just 3], b <- bools],
    probe
      (Api.getBinfoBlockHeight @n)
      [Api.BinfoBlockHeightRequest (BinfoHeightAt (fromIntegral h)) b | h <- s.heights, b <- bools],
    probe (Api.getBinfoBlocksDay net) [Api.BinfoBlocksDayRequest (t * 1000) | t <- s.times],
    probe (Api.getAddressHash @n) s.addresses,
    probe (Api.getHashAddress @n) s.hashes,
    probe (Api.getPubKeyAddress @n) s.pubKeys,
    probe Api.getPubKeyHash [encodeHex (encode k) | k <- s.pubKeys],
    -- not the miner's address, the first: its key is found only once an
    -- input spends from it, which the examples before may have done or not
    probe (Api.getAddressPubKey @n) (drop 1 s.addresses),
    probe Api.getBlockCount [()],
    probe Api.getLatestHash [()],
    probe Api.getBlockSubsidy [()],
    probe (Api.getTotalOutput net) binfoTxs,
    probe (Api.getTotalInput net) binfoTxs,
    probe (Api.getTxFee net) binfoTxs,
    probe (Api.getTxResult @n) [(t, a) | t <- binfoTxs, a <- s.addresses],
    probe (Api.getReceivedByAddress @n) s.addresses,
    probe (Api.getSentByAddress @n) s.addresses,
    probe (Api.getAddressBalance @n) s.addresses,
    probe (Api.getAddressFirstSeen @n) s.addresses
  ]
  where
    bools = [False, True]
    derives = [minBound .. maxBound]
    limits =
      [ LimitsParam (Just (LimitParam 2)) (OffsetParam 1) Nothing,
        LimitsParam Nothing (OffsetParam 0) Nothing,
        LimitsParam (Just (LimitParam 0)) (OffsetParam 0) (StartParamHeight <$> listToMaybe s.heights)
      ]
    pages = [(Just (LimitParam 2), OffsetParam 1), (Nothing, OffsetParam 0)]
    binfoAddrs = map BinfoAddr s.addresses <> map BinfoXpub s.xpubs
    wallets =
      [ Api.BinfoActive binfoAddrs [] [],
        Api.BinfoActive (map BinfoAddr s.addresses) (map BinfoXpub s.xpubs) (map BinfoXpub s.xpubs)
      ]
    multiaddr w = Api.BinfoMultiAddrRequest w [] (Just 5) 0 False False Nothing False False BinfoFilterAll
    binfoTxs = map BinfoTxIdHash s.txids
    binfoBlocks = map BinfoBlockHash s.blocks <> [BinfoBlockIndex (fromIntegral h) | h <- s.heights]
    day = fromGregorian 2026 12 1
    -- requests of events that are refused, and one that is not
    events =
      [ Api.EventsRequest (Just (T.pack (show t))) False [] Nothing [] Nothing Nothing Nothing Nothing
      | t <- take 1 s.txids
      ]
        <> [Api.EventsRequest Nothing True s.addresses Nothing [] Nothing Nothing Nothing Nothing]

-- | The request of a probe as it is, and changed in every way that a
-- request can be wrong.
mutations :: Probe -> [Ask]
mutations p =
  [base]
    <> [base {params = drop1 i} | i <- idx]
    <> [base {params = set i v} | i <- idx, v <- wrong]
    <> [base {params = q <> [q !! i]} | i <- idx]
    <> [base {params = q <> [(fst (q !! i), "zz")]} | i <- idx]
    <> [base {params = (fst (q !! i), "zz") : q} | i <- idx]
    <> [base {params = q <> [(n, v)]} | n <- p.names, n `notElem` map fst q, v <- "" : wrong]
    <> [base {params = q <> [("foo", "1")]}, base {params = q <> [("foo", ""), ("bar", "2")]}]
    <> [base {route = seg j v} | j <- caps, v <- ["zz", "", "0", "-1"]]
    <> [base {route = segs <> [""]}, base {route = "" : segs}]
    <> [ base {verb = m}
       | m <- [methodGet, methodPost, methodPut, methodDelete, methodHead, methodOptions],
         m /= p.method
       ]
    <> posts
    <> bodies
  where
    r = p.rendered
    q = r.query
    segs = r.segments
    idx = [0 .. length q - 1]
    caps = [j | (j, True) <- zip [0 ..] p.captured]
    base = Ask {verb = p.method, route = segs, params = q, payload = r.bodyOut}
    drop1 i = take i q <> drop (i + 1) q
    set i v = take i q <> [(fst (q !! i), v)] <> drop (i + 1) q
    seg j v = take j segs <> [v] <> drop (j + 1) segs
    wrong = ["zz", "-1", "1.5", "0x10", " 1", "99999999999999999999999", "18446744073709551616", "true", "1,2", "%"]
    form :: [(Text, Text)] -> Maybe (B.ByteString, L.ByteString)
    form kvs =
      Just
        ( "application/x-www-form-urlencoded",
          L.fromStrict (renderQuery False [(T.encodeUtf8 k, Just (T.encodeUtf8 v)) | (k, v) <- kvs])
        )
    posts
      | p.posted =
          [ base {verb = methodPost, params = [], payload = form q},
            base {verb = methodPost},
            base {verb = methodPost, params = take 1 q, payload = form (drop 1 q)},
            base {verb = methodPost, params = [], payload = form (q <> [("foo", "1")])},
            base {verb = methodPost, params = [], payload = form (q <> q)},
            base {verb = methodPost, params = [], payload = fmap (\(_, b) -> ("text/plain", b)) (form q)},
            base {verb = methodGet, params = [], payload = form q}
          ]
      | otherwise = []
    bodies = case r.bodyOut of
      Nothing -> []
      Just (kind, _) ->
        [ base {payload = Just (kind, b)}
        | b <- ["", "zz", "00", "0100000000000000000000", L.replicate 300000 0x61, "{\"tx\": 1}"]
        ]

-- | Send a request to a server, and read what it answers.
sendAsk :: Wire -> H.Manager -> String -> Ask -> IO ()
sendAsk w manager url a = do
  req <- requestOf url a
  if a.route == ["events"]
    then do
      -- a stream of events that is not refused does not end: read it
      -- until the recorder has let it through, or it ends refused
      before <- readTVarIO w.passed
      let through = atomically (readTVar w.passed >>= check . (> before))
          refused = H.withResponse req manager (\r -> void (H.brReadSome (H.responseBody r) 1))
      timeout 60000000 (race_ through refused) >>= \case
        Just () -> return ()
        Nothing -> fail ("A stream of events neither ended nor went through in a minute: " <> show a.params)
    else void (H.httpLbs req manager)

-- | Send a request to a server, and read its status, the type of its
-- body and its body, uncompressed. Not for a stream of events, which
-- does not end.
fetchAsk :: H.Manager -> String -> Ask -> IO (Int, Maybe B.ByteString, L.ByteString)
fetchAsk manager url a = do
  req <- requestOf url a
  r <- H.httpLbs req manager
  return (statusCode (H.responseStatus r), lookup "Content-Type" (H.responseHeaders r), H.responseBody r)

-- | The request of an ask to a server, without compression.
requestOf :: String -> Ask -> IO H.Request
requestOf url a = do
  req0 <- H.parseRequest url
  return
    req0
      { H.method = a.verb,
        H.path = "/" <> B.intercalate "/" (map (T.encodeUtf8 . escape) a.route),
        H.queryString = renderQuery True [(T.encodeUtf8 k, Just (T.encodeUtf8 v)) | (k, v) <- a.params],
        -- asked uncompressed, to be compared as it is: pieces are
        -- compressed as they are sent
        H.requestHeaders = ("Accept-Encoding", "identity") : [("Content-Type", k) | Just (k, _) <- [a.payload]],
        H.requestBody = H.RequestBodyLBS (maybe "" snd a.payload),
        H.responseTimeout = H.responseTimeoutMicro 60000000
      }
  where
    escape = T.concatMap (\c -> if c `elem` ("/?#% " :: String) then T.pack ('%' : hex c) else T.singleton c)
    hex c = let n = fromEnum c in [digit (n `div` 16), digit (n `mod` 16)]
    digit d = "0123456789ABCDEF" !! d
