-- |
-- The comparison of the two applications of the web server: the router of
-- the store and the routes that warpy-server makes of the endpoint values
-- of haskoin-core. A server of the tests answers with the routes of warpy,
-- and sends each request to the router too ('shadow'); what they
-- answer differently is noted, to be read by a test. The corpus is made of
-- the endpoint values: each with inputs rendered by its own request
-- ('probesOf'), and each of those changed in every way that a request can
-- be wrong ('mutations').
module Haskoin.Store.Wire
  ( -- * Comparing
    Wire (..),
    newWire,
    runWebShadow,
    expectation,
    Answer (..),

    -- * The corpus
    Samples (..),
    Probe (..),
    Ask (..),
    probesOf,
    mutations,
    sendAsk,
  )
where

import Control.Exception (SomeException, evaluate, toException, try)
import Control.Monad (unless, void)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Char8 qualified as C
import Codec.Compression.GZip qualified as GZip
import Data.ByteString.Lazy qualified as L
import Data.CaseInsensitive qualified as CI
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Char (isAlphaNum)
import Data.List (sort)
import Data.Maybe (isJust, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Calendar (fromGregorian)
import Data.Word (Word64)
import Haskoin.Block (BlockHash)
import Haskoin.Crypto.Hash (Hash160)
import Haskoin.Crypto.Keys (PublicKey, XPubKey)
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Haskoin.Util (encodeHex)
import Numeric.Natural (Natural)
import Haskoin.Network (Network)
import Haskoin.Address (Address)
import Haskoin.Store (WebApps (..), WebConfig (..), withWebApplications)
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
import Haskoin.Store.Data (BinfoAddr (..), BinfoBlockId (..), BinfoFilter (..), BinfoTxId (..), DeriveType (..))
import Haskoin.Store.WebCommon
import Haskoin.Transaction (Tx, TxHash)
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
    status404,
    status405,
    statusCode,
  )
import Network.Socket (Socket)
import Network.Wai
  ( Application,
    Request,
    rawPathInfo,
    rawQueryString,
    requestHeaders,
    requestMethod,
    responseLBS,
    responseToStream,
    setRequestBodyChunks,
    strictRequestBody,
  )
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket)
import Network.Wai.Handler.WebSockets (isWebSocketsReq)
import Network.Wai.Internal (ResponseReceived (..))
import System.Timeout (timeout)
import Warpy.Endpoint qualified as Warpy
import Warpy.Request qualified as Warpy

-------------------------------------------------------------------------------
-- Comparing
-------------------------------------------------------------------------------

-- | What the comparison saw: whether it compares, the requests compared,
-- the wrong methods that answer 405 where the router answered 404 (the one
-- change of the wire that the owner approved), and every other difference,
-- in words.
data Wire = Wire
  { on :: IORef Bool,
    compared :: IORef Int,
    approved :: IORef [Text],
    -- | the differences that only a change of warpy, warpy-server or the
    -- endpoint values of haskoin-core can remove, each with its kind
    known :: IORef [(Text, Text)],
    differences :: IORef [Text]
    , -- | each request that warpy's routes refused, with their answer, as
    -- 'expectation' writes them
    refusals :: IORef [(Text, Text)]
  }

-- | A comparison that is off.
newWire :: IO Wire
newWire = Wire <$> newIORef False <*> newIORef 0 <*> newIORef [] <*> newIORef [] <*> newIORef [] <*> newIORef []

-- | Serve a store on a socket with the router, each request also sent to
-- the routes of warpy while the comparison is on.
runWebShadow :: Wire -> WebConfig -> Socket -> IO ()
runWebShadow w config sock =
  withWebApplications config $ \apps -> runSettingsSocket defaultSettings sock (shadow w apps.old apps.new)

-- | An answer, read whole, or as far as it went in a second: a stream of
-- events does not end.
data Answer = Answer
  { status :: !Status,
    headers :: !ResponseHeaders,
    body :: !L.ByteString,
    -- | the body without the compression of the answer, where it has one
    -- and it is whole
    plain :: !L.ByteString,
    complete :: !Bool
  }

-- | Answer with the second application (warpy's routes), and compare what
-- the first (the router) answers to the same request, asked first. The
-- API has no request that removes what it asks for, so both see the same
-- state.
shadow :: Wire -> Application -> Application -> Application
shadow w old new req respond =
  readIORef w.on >>= \case
    False -> new req respond
    True
      | isWebSocketsReq req -> new req respond
      -- the documentation is generated now, and changes on purpose
      | rawPathInfo req `elem` ["/", "/swagger.yaml", "/openapi.json"] -> new req respond
      -- a stream of events lasts: compared when it is refused, and
      -- otherwise served as it comes
      | C.filter (/= '/') (rawPathInfo req) == "events" -> do
          bytes <- strictRequestBody req
          b <- answerOf new =<< withBody bytes req
          if b.status == status200
            then new req respond
            else do
              a <- answerOf old =<< withBody bytes req
              atomicModifyIORef' w.compared (\n -> (n + 1, ()))
              note w req bytes a b
              remember w req bytes b
              respond (responseLBS b.status b.headers b.body)
      | otherwise -> do
          bytes <- strictRequestBody req
          a <- answerOf old =<< withBody bytes req
          b <- answerOf new =<< withBody bytes req
          atomicModifyIORef' w.compared (\n -> (n + 1, ()))
          note w req bytes a b
          remember w req bytes b
          respond (responseLBS b.status b.headers b.body)

-- | Keep a refusal (an answer of 300 or more) as 'expectation' writes it.
remember :: Wire -> Request -> L.ByteString -> Answer -> IO ()
remember w req bytes b
  -- what a node says of a transaction drawn at random depends on the draw
  | "A node refused" `B.isInfixOf` L.toStrict b.plain = return ()
  | statusCode b.status >= 300 && b.complete = modifyIORef' w.refusals (expectation req bytes b :)
  | otherwise = return ()

-- | A request and its answer as words, with what changes from one chain of
-- the tests to the next taken out: a long piece of a path, a query or a
-- body (a hash, an address, an extended key) is written @*@, and the size
-- of a body is not given.
expectation :: Request -> L.ByteString -> Answer -> (Text, Text)
expectation req bytes b =
  ( blur (T.decodeUtf8Lenient (requestMethod req <> " " <> rawPathInfo req <> rawQueryString req))
      <> (if L.null bytes then "" else " with a body"),
    T.unwords
      ( T.pack (show (statusCode b.status))
          : [T.decodeUtf8Lenient (CI.original k) <> ": " <> T.decodeUtf8Lenient v | (k, v) <- b.headers, k `elem` kept]
      )
      <> " "
      <> blur (T.decodeUtf8Lenient (L.toStrict b.plain))
  )
  where
    kept = ["Content-Type", "Allow", "Retry-After"]
    blur = T.concat . map star . T.groupBy (\x y -> keep x == keep y)
    star t
      | T.length t > 20 && T.all keep t = "*"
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

-- | What an application answers to a request.
answerOf :: Application -> Request -> IO Answer
answerOf app req = do
  got <- newIORef Nothing
  _ <- app req $ \res -> do
    let (st, hs, streamed) = responseToStream res
    acc <- newIORef (mempty :: Builder)
    whole <- streamed $ \write ->
      isJust <$> timeout 1000000 (write (\b -> modifyIORef' acc (<> b)) (return ()))
    bytes <- toLazyByteString <$> readIORef acc
    -- a body compressed in pieces as they are sent depends on the pieces
    unpacked <-
      if lookup "Content-Encoding" hs == Just "gzip"
        then try (evaluate (L.toStrict (GZip.decompress bytes)))
        else return (Left (toException (userError "plain")))
    let plain = either (\(_ :: SomeException) -> bytes) L.fromStrict unpacked
    writeIORef got (Just (Answer st hs bytes plain whole))
    return ResponseReceived
  readIORef got >>= maybe (fail "The application did not answer") return

-- | Note what the two answers say differently.
note :: Wire -> Request -> L.ByteString -> Answer -> Answer -> IO ()
note w req bytes a b
  | same = return ()
  | a.status == status404 && b.status == status405 = do
      let allow = lookup "Allow" b.headers
          ok =
            maybe False (\m -> "OPTIONS" `B.isInfixOf` m && not (allows m)) allow
          allows m = requestMethod req `elem` C.split ',' (unspaced m)
      if ok
        then modifyIORef' w.approved ((asked <> " -> " <> maybe "" T.decodeUtf8Lenient allow) :)
        else modifyIORef' w.differences ((asked <> ": 405 with a wrong Allow: " <> showText allow) :)
  | Just kind <- knownDifference req bytes a b = modifyIORef' w.known ((kind, entry) :)
  | otherwise = modifyIORef' w.differences (entry :)
  where
    entry = T.unlines [asked, "  old: " <> shown a, "  new: " <> shown b]
    same =
      a.status == b.status
        && contract a.headers == contract b.headers
        && (a.plain == b.plain || not (a.complete && b.complete))
    unspaced = C.filter (/= ' ')
    asked =
      T.decodeUtf8Lenient (requestMethod req <> " " <> rawPathInfo req <> rawQueryString req)
        <> (if L.null bytes then "" else " with " <> T.pack (show (L.length bytes)) <> " bytes")
    shown x =
      T.pack (show (statusCode x.status))
        <> " "
        <> showText (contract x.headers)
        <> " "
        <> T.take 400 (T.decodeUtf8Lenient (L.toStrict x.plain))

-- | The kind of a difference that the store cannot remove: each needs a
-- change of a library, which the report of the change names.
--
-- * @form@: the router read a form in the body of any method whose
--   content type is @application/x-www-form-urlencoded@, and no other;
--   warpy-server reads one in the body of a @POST@ of an endpoint that is
--   also posted, whatever its content type, and in no @GET@ (so it
--   named the fields of a form posted to @\/transactions@ as unknown
--   parameters, where the new side reads the body as a transaction).
-- * @derive@: @\/blockchain\/rawaddr@ read @derive@ only for an extended
--   key; the endpoint value reads it for an address too.
-- * @nocache@: the router never read @nocache@; the endpoint values read
--   it as a boolean.
-- * @unknown@: the router named the unknown parameters of the first route
--   whose path matched, even one whose capture does not parse (which
--   warpy-server answers 404), and so named some that the route takes.
-- * @dsproof@: the router answered the proofs as
--   @application\/json; charset=utf-8@; the endpoint values answer
--   @application\/json@.
-- * @events@: the router also answered @\/events@ under @POST@; the
--   endpoint value is not also posted.
knownDifference :: Request -> L.ByteString -> Answer -> Answer -> Maybe Text
knownDifference req bytes a b
  | not (L.null bytes) && (m == methodGet || kind /= Just "application/x-www-form-urlencoded") = Just "form"
  | kind == Just "application/x-www-form-urlencoded" && says a "Unknown parameter" = Just "form"
  | "/blockchain/" `B.isPrefixOf` path && "derive" `B.isInfixOf` rawQueryString req && says b "parameter derive" =
      Just "derive"
  | says b "parameter nocache" = Just "nocache"
  | says a "Unknown parameter" && (says b "Unknown parameter" || b.status == status404) = Just "unknown"
  | "/dsproof" `B.isInfixOf` path && a.body == b.body && a.status == b.status = Just "dsproof"
  | m == methodPost && C.filter (/= '/') path == "events" && b.status == status405 = Just "events"
  | otherwise = Nothing
  where
    m = requestMethod req
    path = rawPathInfo req
    kind = lookup "Content-Type" (requestHeaders req)
    says x t = T.encodeUtf8 t `B.isInfixOf` L.toStrict x.plain

-- | The headers that are part of the contract of the API: all but the date.
contract :: ResponseHeaders -> [(B.ByteString, B.ByteString)]
contract hs = sort [(CI.foldedCase k, v) | (k, v) <- hs, k /= "Date"]

showText :: (Show a) => a -> Text
showText = T.pack . show

-------------------------------------------------------------------------------
-- The corpus
-------------------------------------------------------------------------------

-- | Values that the store has, to ask about, and values that it does not.
data Samples = Samples
  { blocks :: ![BlockHash],
    heights :: ![Natural],
    times :: ![Word64],
    txids :: ![TxHash],
    addresses :: ![Address],
    xpubs :: ![XPubKey],
    categories :: ![TxHash],
    pubKeys :: ![PublicKey],
    hashes :: ![Hash160],
    -- | a transaction to publish that the node refuses
    refused :: !Tx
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
probesOf :: Network -> Api.ApiLimits -> Samples -> [[Probe]]
probesOf net lims s =
  [ probe (Api.getBlockBest net) [GetBlockBest (NoTx b) | b <- bools],
    probe Api.getBlockBestRaw [GetBlockBestRaw],
    probe (Api.getBlockLatest net) [GetBlockLatest (NoTx b) | b <- bools],
    probe (Api.getBlock net) [GetBlock h (NoTx b) | h <- s.blocks, b <- bools],
    probe Api.getBlockRaw [GetBlockRaw h | h <- s.blocks],
    probe (Api.getBlocks net) [GetBlocks s.blocks (NoTx b) | b <- bools],
    probe (Api.getBlockHeight net) [GetBlockHeight (HeightParam h) (NoTx b) | h <- s.heights, b <- bools],
    probe Api.getBlockHeightRaw [GetBlockHeightRaw (HeightParam h) | h <- s.heights],
    probe (Api.getBlockTime net) [GetBlockTime (TimeParam t) (NoTx False) | t <- s.times],
    probe Api.getBlockTimeRaw [GetBlockTimeRaw (TimeParam t) | t <- s.times],
    probe (Api.getBlockMTP net) [GetBlockMTP (TimeParam t) (NoTx False) | t <- s.times],
    probe Api.getBlockMTPRaw [GetBlockMTPRaw (TimeParam t) | t <- s.times],
    probe (Api.getBlockHeights net) [GetBlockHeights (HeightsParam s.heights) (NoTx b) | b <- bools],
    probe (Api.getTx net) [GetTx t | t <- s.txids],
    probe Api.getTxRaw [GetTxRaw t | t <- s.txids],
    probe (Api.getTxs net) [GetTxs s.txids],
    probe Api.getTxsRaw [GetTxsRaw s.txids],
    probe (Api.getTxsBlock net) [GetTxsBlock h | h <- s.blocks],
    probe Api.getTxsBlockRaw [GetTxsBlockRaw h | h <- s.blocks],
    probe Api.getTxAfter [GetTxAfter t (HeightParam h) | t <- take 2 s.txids, h <- s.heights],
    probe (Api.postTx net) [PostTx s.refused],
    probe (Api.getAddrTxs net lims) [GetAddrTxs a l | a <- s.addresses, l <- limits],
    probe (Api.getAddrTxsFull net lims) [GetAddrTxsFull a l | a <- s.addresses, l <- limits],
    probe (Api.getAddrBalance net) [GetAddrBalance a | a <- s.addresses],
    probe (Api.getAddrUnspent net lims) [GetAddrUnspent a l | a <- s.addresses, l <- limits],
    probe (Api.getAddrsTxs net lims) [GetAddrsTxs s.addresses l | l <- limits],
    probe (Api.getAddrsTxsFull net lims) [GetAddrsTxsFull s.addresses l | l <- limits],
    probe (Api.getAddrsBalance net) [GetAddrsBalance s.addresses],
    probe (Api.getAddrsUnspent net lims) [GetAddrsUnspent s.addresses l | l <- limits],
    probe (Api.getAddrTokens net) [GetAddrTokens a | a <- s.addresses],
    probe (Api.getTokenHolders net) [GetTokenHolders c l o | c <- s.categories, (l, o) <- pages],
    probe (Api.getTokenUnspent net lims) [GetTokenUnspent c l | c <- s.categories, l <- limits],
    probe (Api.getTokenTxs lims) [GetTokenTxs c l | c <- s.categories, l <- limits],
    probe (Api.getXPub net) [GetXPub x d (NoCache c) | x <- s.xpubs, d <- derives, c <- bools],
    probe (Api.getXPubTxs net lims) [GetXPubTxs x d l (NoCache False) | x <- s.xpubs, d <- derives, l <- limits],
    probe (Api.getXPubTxsFull net lims) [GetXPubTxsFull x DeriveNormal l (NoCache False) | x <- s.xpubs, l <- limits],
    probe (Api.getXPubBalances net) [GetXPubBalances x d (NoCache False) | x <- s.xpubs, d <- derives],
    probe
      (Api.getXPubUnspent net lims)
      [GetXPubUnspent x d l (NoCache False) | x <- s.xpubs, d <- derives, l <- limits],
    probe (Api.delCachedXPub net) [DelCachedXPub x DeriveP2SH | x <- s.xpubs],
    probe Api.getMempool [GetMempool l o | (l, o) <- pages],
    probe Api.getDsProofs [Api.DsProofs],
    probe Api.getDsProof (map (T.pack . show) s.txids),
    probe Api.getHealth [GetHealth],
    probe Api.getDbStats [GetDbStats],
    probe (Api.getEvents net) events,
    probe (Api.getBinfoMultiAddr net) [multiaddr w | w <- wallets],
    probe (Api.getBinfoBalance net) [Api.BinfoBalanceRequest w c | w <- wallets, c <- bools],
    probe
      (Api.getBinfoRawAddr net)
      [ Api.BinfoRawAddrRequest a d l 0 b
      | a <- binfoAddrs, d <- derives, l <- [Nothing, Just 2], b <- bools
      ],
    probe (Api.getBinfoUnspent net) [Api.BinfoUnspentRequest w 250 0 b | w <- wallets, b <- bools],
    probe (Api.getBinfoHistory net) [Api.BinfoHistoryRequest w day day Nothing | w <- wallets],
    probe (Api.getBinfoRawTx net) [Api.BinfoTxRequest t h b | t <- binfoTxs, h <- bools, b <- bools],
    probe (Api.getBinfoBlock net) [Api.BinfoBlockRequest k h b | k <- binfoBlocks, h <- bools, b <- bools],
    probe Api.getBinfoLatest [Api.BinfoLatestRequest b | b <- bools],
    probe (Api.getBinfoMempool net) [Api.BinfoMempoolRequest l 0 b | l <- [Nothing, Just 3], b <- bools],
    probe (Api.getBinfoBlockHeight net) [Api.BinfoBlockHeightRequest (fromIntegral h) b | h <- s.heights, b <- bools],
    probe Api.getBinfoBlocksDay [Api.BinfoBlocksDayRequest (t * 1000) | t <- s.times],
    probe (Api.getAddressHash net) s.addresses,
    probe (Api.getHashAddress net) s.hashes,
    probe (Api.getPubKeyAddress net) s.pubKeys,
    probe Api.getPubKeyHash [encodeHex (runPutS (serialize k)) | k <- s.pubKeys],
    probe (Api.getAddressPubKey net) s.addresses,
    probe Api.getBlockCount [()],
    probe Api.getLatestHash [()],
    probe Api.getBlockSubsidy [()],
    probe Api.getTotalOutput binfoTxs,
    probe Api.getTotalInput binfoTxs,
    probe Api.getTxFee binfoTxs,
    probe (Api.getTxResult net) [(t, a) | t <- binfoTxs, a <- s.addresses],
    probe (Api.getReceivedByAddress net) s.addresses,
    probe (Api.getSentByAddress net) s.addresses,
    probe (Api.getAddressBalance net) s.addresses,
    probe (Api.getAddressFirstSeen net) s.addresses
  ]
  where
    bools = [False, True]
    derives = [DeriveNormal, DeriveP2SH, DeriveP2WPKH]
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
sendAsk :: H.Manager -> String -> Ask -> IO ()
sendAsk manager url a = do
  req0 <- H.parseRequest url
  let req =
        req0
          { H.method = a.verb,
            H.path = "/" <> B.intercalate "/" (map (T.encodeUtf8 . escape) a.route),
            H.queryString = renderQuery True [(T.encodeUtf8 k, Just (T.encodeUtf8 v)) | (k, v) <- a.params],
            -- both applications have the same compression: compared
            -- without it, as pieces are compressed as they are sent
            H.requestHeaders = ("Accept-Encoding", "identity") : [("Content-Type", k) | Just (k, _) <- [a.payload]],
            H.requestBody = H.RequestBodyLBS (maybe "" snd a.payload),
            H.responseTimeout = H.responseTimeoutMicro 60000000
          }
  if a.route == ["events"]
    then -- a stream of events that is not refused does not end: read
    -- what comes in a few seconds
      void (timeout 3000000 (H.withResponse req manager (\r -> H.brReadSome (H.responseBody r) 1)))
    else void (H.httpLbs req manager)
  where
    escape = T.concatMap (\c -> if c `elem` ("/?#% " :: String) then T.pack ('%' : hex c) else T.singleton c)
    hex c = let n = fromEnum c in [digit (n `div` 16), digit (n `mod` 16)]
    digit d = "0123456789ABCDEF" !! d
