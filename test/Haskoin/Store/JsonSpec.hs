-- |
-- Module      : Haskoin.Store.JsonSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The JSON that the store itself writes and reads, byte for byte. The types
-- of the web API have their JSON in haskoin-client, and are recorded there.
--
-- The files of @test\/data\/json@ hold what is right:
--
-- * @written.txt@: a line for each value of 'writings', its name and the
--   bytes that are written for it, with a tab between.
-- * @read.txt@: a line for each document, with three fields between tabs:
--   what reads it (a name of 'readers'), the document, and @refused@ or
--   what was read. A refusal in the store's own words has them after a
--   colon, where @...@ stands for the piece of the document that they
--   quote. Every byte of the document that is not printable ASCII, and the
--   percent sign, is written as a percent sign and two digits. Lines that
--   are empty or begin with @#@ are comments.
-- * @openapi-btc.json@ and @openapi-bch.json@: the bytes of
--   @\/openapi.json@ on a network, in lines: a line break stands after each
--   @},@, and is not of the document. They change with the documentation of
--   the API, and are then made again.
--
-- A double-spend proof is read as the node shows it, and what was read is
-- given as the bytes that go into Redis for it, where the other stores of
-- the fleet, of this version or another, read them: so the lines of
-- @proof@ in @read.txt@ are also what is written of proofs.
--
-- The document of @events-btc@ and @events-bch@ is the query string of
-- @\/events@, whose filter is read as the command of a client is. What is
-- read of it is recorded as the commands that it stands for, and the server
-- is asked for each as a stream and as a WebSocket.
--
-- What comes from the network comes in pieces, so the bodies of the price
-- service and the commands are read whole and cut at every place, and must
-- be read alike.
--
-- Run with @HASKOIN_STORE_WRITE_JSON=1@ the module writes the files and
-- does not compare: @written.txt@ and the files of @\/openapi.json@ whole,
-- and the results of @read.txt@ for the documents that it has. To add a
-- document, add a line without the third field, and run it so.
module Haskoin.Store.JsonSpec (spec) where

import Control.Exception (bracket, try)
import Control.Monad (forM, forM_)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (char7, toLazyByteString)
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise.Json qualified as A
import Data.Char (chr, digitToInt)
import Data.HashMap.Strict qualified as HashMap
import Data.List (nub, sortOn)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( BlockHash,
    KnownNetwork,
    Network,
    TxHash,
    bch,
    bchRegTest,
    btc,
    btcRegTest,
    hexToBlockHash,
    hexToTxHash,
    txHashToHex,
  )
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Store.Api.Events qualified as Api
import Haskoin.Store.Data
import Haskoin.Store.Fleet.CacheSpec (Bed (..), withBedOn, withBedWeb)
import Haskoin.Store.Fleet.Proofs
  ( ProofEntry (..),
    ProofFailure (..),
    proofEntry,
    proofValue,
    readProof,
    writeProofSet,
  )
import Haskoin.Store.Fleet.Redis (FleetKeys (..), fleetKeys)
import Haskoin.Store.Fleet.RedisSpec (keeperTenure, withRedis)
import Haskoin.Store.IntegrationSpec (Server (..))
import Haskoin.Store.Node.Rpc
  ( getChainStates,
    getCoinStatsIndex,
    getDsProofList,
    getTxOutSetInfoAt,
    getTxOutSetInfoUnindexed,
  )
import Haskoin.Store.Resolve (unvalidatedSnapshot)
import Haskoin.Store.Web (askedCommands, eventMessage, readCommand, refusalBody)
import Haskoin.Store.Web.Binfo (readRates, readTicker, timesBody)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), preparingHealth)
import Haskoin.Store.Web.State (rawHex)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (HeaderName, hContentType, parseQueryText, statusCode)
import Network.WebSockets qualified as WebSockets
import System.Environment (lookupEnv)
import Test.Hspec
import Warpy.Error (describeParamError)
import Warpy.Request (Incoming (..), parseRequest)

-- | The bytes that the store writes for a value.
writtenAs :: (A.ToJSON a) => a -> ByteString
writtenAs = BL.toStrict . A.encode

-- | What the store reads from bytes.
readAs :: (A.FromJSON a) => ByteString -> Either String a
readAs = A.eitherDecodeStrict

spec :: Spec
spec = describe "the JSON of the store" $ do
  it "is written, byte for byte, as recorded" $
    recorded writtenFile (C8.unlines [TE.encodeUtf8 name <> "\t" <> bytes | (name, bytes) <- writings])
  it "is read as recorded, and refused where it was" $ do
    file <- B.readFile documentsFile
    now <- mapM (either fail return . again) (C8.lines file)
    recorded documentsFile (C8.unlines now)
  it "is read with a filter of 36,000 bytes, and refused with one more" $ do
    longestFilter btcRegTest
    longestFilter bchRegTest
  around withRedis $ do
    it "is kept in Redis for a double-spend proof as recorded, and read from it" $ \(conn, fresh) -> do
      keys <- fresh
      tenure <- keeperTenure conn keys
      let place = keys.prefix <> "fleet:dsproofs"
      proofs <- acceptedProofs
      length proofs `shouldSatisfy` (> 20)
      forM_ proofs $ \(document, kept) -> do
        entry <- either fail return (readAs document >>= proofEntry)
        let dspid = TE.encodeUtf8 entry.dspid
        writeProofSet conn keys tenure [entry] `shouldReturn` True
        Redis.runRedis conn (Redis.hgetall place) `shouldReturn` Right [(dspid, kept)]
        -- as another store of the fleet, of any version, wrote it
        Redis.runRedis conn (Redis.hset place (pure (dspid, kept))) `shouldReturn` Right 0
        readProof conn keys entry.dspid `shouldReturn` Just entry
        readProof conn keys (txHashToHex entry.txid) `shouldReturn` Just entry
    it "is refused in Redis for a double-spend proof with the reason recorded" $ \(conn, fresh) -> do
      keys <- fresh
      refused <- refusedProofs
      length refused `shouldSatisfy` (> 20)
      forM_ refused $ \(document, result) -> do
        _ <- Redis.runRedis conn (Redis.hset (keys.prefix <> "fleet:dsproofs") (pure ("proof", document)))
        try (readProof conn keys "proof") >>= \case
          Left (CorruptProof key why) -> (document, key, refusal document why) `shouldBe` (document, "proof", result)
          other -> expectationFailure (show (document, other))
    it "is served for a double-spend proof as it is kept" $ \redis ->
      withBedOn bchRegTest redis $ \bed -> do
        let keys = fleetKeys bed.prefix 32
        tenure <- keeperTenure bed.conn keys
        proofs <- acceptedProofs
        withBedWeb bed $ \server _ ->
          forM_ proofs $ \(document, kept) -> do
            entry <- either fail return (readAs document >>= proofEntry)
            writeProofSet bed.conn keys tenure [entry] `shouldReturn` True
            forM_ [entry.dspid, txHashToHex entry.txid] $ \i ->
              asked server ("/dsproof/" <> T.unpack i) "" []
                `shouldReturn` Answer {status = 200, kind = Just "application/json; charset=utf-8", body = kept}
    it "is served as the documentation of the API of Bitcoin as recorded" $ \redis ->
      withBedOn btcRegTest redis (documentation "test/data/json/openapi-btc.json")
    it "is served as the documentation of the API of Bitcoin Cash as recorded" $ \redis ->
      withBedOn bchRegTest redis (documentation "test/data/json/openapi-bch.json")
    it "opens the events of Bitcoin, or is their refusal, as recorded" $ \redis ->
      withBedOn btcRegTest redis (eventsOpened "events-btc")
    it "opens the events of Bitcoin Cash, or is their refusal, as recorded" $ \redis ->
      withBedOn bchRegTest redis (eventsOpened "events-bch")

writtenFile, documentsFile :: FilePath
writtenFile = "test/data/json/written.txt"
documentsFile = "test/data/json/read.txt"

-- | A file is as recorded, or is recorded.
recorded :: FilePath -> ByteString -> Expectation
recorded path now =
  lookupEnv "HASKOIN_STORE_WRITE_JSON" >>= \case
    Just _ -> B.writeFile path now
    Nothing -> do
      was <- B.readFile path
      take 10 (differing (C8.lines was) (C8.lines now)) `shouldBe` []

-- | The lines that are not alike, as recorded and as they are now.
differing :: [ByteString] -> [ByteString] -> [(Maybe ByteString, Maybe ByteString)]
differing (a : as) (b : bs) = [(Just a, Just b) | a /= b] <> differing as bs
differing as bs = [(Just a, Nothing) | a <- as] <> [(Nothing, Just b) | b <- bs]

-- | The documents that something reads, each with its bytes and its result.
documentsOf :: ByteString -> IO [(ByteString, ByteString)]
documentsOf reader = do
  file <- B.readFile documentsFile
  sequence
    [ either fail (return . (,result)) (unescaped document)
    | [name, document, result] <- C8.split '\t' <$> C8.lines file,
      name == reader
    ]

-- | The documents of proofs that are accepted, each with the bytes that are
-- kept for it.
acceptedProofs :: IO [(ByteString, ByteString)]
acceptedProofs = do
  documents <- documentsOf "proof"
  return [(document, kept) | (document, result) <- documents, Just kept <- [B.stripPrefix "read " result]]

-- | The documents of proofs that are refused, each with its result.
refusedProofs :: IO [(ByteString, ByteString)]
refusedProofs = filter (B.isPrefixOf "refused" . snd) <$> documentsOf "proof"

--------------------------------------------------------------------------------
-- What is read
--------------------------------------------------------------------------------

-- | A line of the file of documents, with what is read today.
again :: ByteString -> Either String ByteString
again line
  | B.null line || "#" `B.isPrefixOf` line = Right line
  | kind : document : _ <- C8.split '\t' line = do
      reader <- maybe (Left ("No reader " <> show kind)) Right (lookup kind readers)
      bytes <- unescaped document
      Right (C8.intercalate "\t" [kind, document, either id ("read " <>) (reader bytes)])
  | otherwise = Left ("Not a line of documents: " <> show line)

-- | The bytes of a document.
unescaped :: ByteString -> Either String ByteString
unescaped = fmap C8.pack . go . C8.unpack
  where
    go = \case
      '%' : a : b : rest -> (chr (16 * digitToInt a + digitToInt b) :) <$> go rest
      '%' : _ -> Left "A percent sign without two digits"
      c : rest -> (c :) <$> go rest
      [] -> Right []

-- | What reads a document, by its name in the file, and what is read, in
-- bytes, or the result of its refusal.
readers :: [(ByteString, ByteString -> Either ByteString ByteString)]
readers =
  [ -- a proof of the node's list, and of Redis: its bytes in Redis
    ("proof", tree (fmap (writtenAs . proofValue) . proofEntry)),
    -- the fields that a proof is filed under
    ("proof-place", tree (fmap (\e -> shown (e.dspid, e.txid, e.outpoint)) . proofEntry)),
    ("getdsprooflist", tree (fmap (shown . map (.dspid)) . answerOf getDsProofList)),
    ("getchainstates", tree (fmap (shown . unvalidatedSnapshot) . answerOf getChainStates)),
    ("getindexinfo", tree (fmap shown . answerOf getCoinStatsIndex)),
    ("ticker", inPieces (fmap (shown . sortOn fst . HashMap.toList) . readTicker)),
    ("rates", inPieces (fmap shown . readRates)),
    ("command-btc", inPieces (commandOf btcRegTest)),
    ("command-bch", inPieces (commandOf bchRegTest)),
    ("events-btc", first inWords . fmap commandsShown . commandsOf btcRegTest),
    ("events-bch", first inWords . fmap commandsShown . commandsOf bchRegTest)
  ]
  where
    shown :: (Show a) => a -> ByteString
    shown = C8.pack . show
    -- a tree of JSON that the store takes apart
    tree :: (A.Value -> Either String ByteString) -> ByteString -> Either ByteString ByteString
    tree f b = first (refusal b) (readAs b >>= f)
    answerOf :: Method a -> A.Value -> Either String a
    answerOf m = first T.unpack . m.result
    commandsShown :: (KnownNetwork n) => [EventCommand n] -> ByteString
    commandsShown = C8.unwords . map writtenAs

-- | The result of a document of a tree that is refused, for a reason: with
-- it where the document is JSON, since the reason is then the store's own.
refusal :: ByteString -> String -> ByteString
refusal document why = case readAs document of
  Left _ -> "refused"
  Right (_ :: A.Value) -> inWords why

-- | The result of a refusal in the store's own words, without the piece of
-- the document that they quote after a colon.
inWords :: String -> ByteString
inWords why = "refused: " <> own <> (if B.null quoted then "" else ": ...")
  where
    (own, quoted) = B.breakSubstring ": " (C8.pack why)

-- | The result of a document whole, which must be that of the document in
-- pieces: cut in two at every place, and with every byte by itself.
inPieces :: (BL.ByteString -> Either String ByteString) -> ByteString -> Either ByteString ByteString
inPieces reader b = case nub (map (first (const "refused") . reader) (BL.fromStrict b : bytes : cut)) of
  [result] -> result
  _ -> Left "read otherwise in pieces"
  where
    bytes = BL.fromChunks (map B.singleton (B.unpack b))
    cut = [BL.fromChunks [B.take n b, B.drop n b] | n <- [1 .. B.length b - 1]]

-- | What the server reads from a message of a client of the events.
commandOf :: forall n. (KnownNetwork n) => Network n -> BL.ByteString -> Either String ByteString
commandOf _ b = maybe (Left "Not a command") (Right . writtenAs) (readCommand @n (WebSockets.Text b Nothing))

-- | The commands that a query string of the events stands for, or the words
-- of its refusal.
commandsOf :: forall n. (KnownNetwork n) => Network n -> ByteString -> Either String [EventCommand n]
commandsOf _ query =
  first (T.unpack . describeParamError) (parseRequest (Api.eventsRequest @n) incoming) >>= askedCommands
  where
    incoming =
      Incoming
        { captures = [],
          query = [(name, fromMaybe "" value) | (name, value) <- parseQueryText query],
          headers = [],
          bodyBytes = Nothing
        }

-- | The longest filter that a node takes is read, as a command and as the
-- parameters of the events, and one of a byte more is not. A Bloom filter
-- of 36,000 bytes is @MAX_BLOOM_FILTER_SIZE@ of the nodes.
longestFilter :: forall n. (KnownNetwork n) => Network n -> Expectation
longestFilter net = do
  let filterOf n = C8.replicate (2 * n) 'a'
      command n =
        "{\"type\":\"filterload\",\"filter\":\"" <> filterOf n <> "\",\"functions\":1,\"tweak\":2,\"flags\":0}"
      query n = "filter=" <> filterOf n <> "&functions=1&tweak=2&flags=0"
  commandOf net (BL.fromStrict (command 36000)) `shouldBe` Right (command 36000)
  commandOf net (BL.fromStrict (command 36001)) `shouldBe` Left "Not a command"
  fmap (map writtenAs) (commandsOf net (query 36000)) `shouldBe` Right [command 36000]
  fmap (map writtenAs) (commandsOf net (query 36001)) `shouldBe` Left "Could not read parameter filter"

--------------------------------------------------------------------------------
-- What is served
--------------------------------------------------------------------------------

-- | An answer of the server: its status, its content type and its body.
data Answer = Answer {status :: !Int, kind :: !(Maybe ByteString), body :: !ByteString}
  deriving (Eq, Show)

-- | The answer to a path, a query string and headers. The body of a stream
-- of events or of a WebSocket that opened has no end, and is not read.
asked :: Server -> String -> ByteString -> [(HeaderName, ByteString)] -> IO Answer
asked server path query headers = do
  req <- HTTP.parseRequest (server.url <> path)
  bracket
    (HTTP.responseOpen req {HTTP.queryString = query, HTTP.requestHeaders = headers} server.manager)
    HTTP.responseClose
    $ \r -> do
      let status = statusCode (HTTP.responseStatus r)
          endless = status == 101 || (path == "/events" && status == 200)
      body <- if endless then return "" else B.concat <$> HTTP.brConsume (HTTP.responseBody r)
      return Answer {status, kind = lookup hContentType (HTTP.responseHeaders r), body}

-- | The documentation of the API, as recorded in a file, and its page.
documentation :: (KnownNetwork n) => FilePath -> Bed n -> IO ()
documentation path bed = withBedWeb bed $ \server _ -> do
  answer <- asked server "/openapi.json" "" []
  (answer.status, answer.kind) `shouldBe` (200, Just "application/json")
  -- a line break is never a byte of JSON written without white space
  C8.elem '\n' answer.body `shouldBe` False
  recorded path (lined answer.body)
  -- the page that shows it has the look of the store
  page <- asked server "/" "" []
  (page.status, page.kind) `shouldBe` (200, Just "text/html; charset=utf-8")
  look <- foldMap (B.readFile . ("src/Haskoin/Store/Web/" <>)) ["docs-head.html", "docs-font.html"]
  page.body `shouldSatisfy` B.isInfixOf look
  where
    lined b = case B.breakSubstring "}," b of
      (line, rest)
        | B.null rest -> line
        | otherwise -> line <> "},\n" <> lined (B.drop 2 rest)

-- | The server answers every query string of the events as recorded: it opens
-- them, as a stream and as a WebSocket, or refuses both with the words.
eventsOpened :: (KnownNetwork n) => ByteString -> Bed n -> IO ()
eventsOpened reader bed = do
  queries <- documentsOf reader
  length queries `shouldSatisfy` (> 20)
  withBedWeb bed $ \server _ -> do
    wrong <- forM queries $ \(query, result) -> do
      stream <- asked server "/events" query []
      socket <- asked server "/events" query upgrade
      let expected = case B.stripPrefix "refused: " result of
            Just why -> (refusedWith why, refusedWith why)
            Nothing -> (opened 200 (Just "application/json"), opened 101 Nothing)
      return [(query, (stream, socket), expected) | (stream, socket) /= expected]
    concat wrong `shouldBe` []
  where
    opened status kind = Answer {status, kind, body = ""}
    refusedWith why =
      Answer
        { status = 400,
          kind = Just "application/json",
          body = "{\"error\":\"user-error\",\"message\":\"" <> why <> "\"}"
        }
    upgrade =
      [ ("Connection", "Upgrade"),
        ("Upgrade", "websocket"),
        ("Sec-WebSocket-Version", "13"),
        ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==")
      ]

--------------------------------------------------------------------------------
-- What is written
--------------------------------------------------------------------------------

-- | Every value whose JSON is recorded, with its name.
writings :: [(Text, ByteString)]
writings =
  -- the arguments of the calls of the node
  [ ("params getchainstates", writtenAs getChainStates.params),
    ("params getdsprooflist", writtenAs getDsProofList.params),
    ("params gettxoutsetinfo at a block", writtenAs (getTxOutSetInfoAt block).params),
    ("params gettxoutsetinfo unindexed", writtenAs getTxOutSetInfoUnindexed.params),
    ("params getindexinfo", writtenAs getCoinStatsIndex.params)
  ]
    -- the body of a request for the prices of the past
    <> [ ("times " <> name, BL.toStrict (timesBody (times :: [Word64])))
       | (name, times) <-
           [ ("none", []),
             ("one", [1231006505]),
             ("smallest and largest", [minBound, maxBound]),
             ("around the powers of ten", [10 ^ i + d - 1 | i <- [1 .. 19 :: Int], d <- [0, 1]]),
             ("many", [1500000000, 1500086400 .. 1525920000])
           ]
       ]
    -- the health of a store that is not ready
    <> [("preparing " <> name, health) | (name, health) <- preparations]
    -- errors, with the codes and the texts of this package
    <> [ ("error " <> name, BL.toStrict (refusalBody e))
       | (name, e) <-
           [ ("behind the fleet", BehindFleet),
             ("not found", ThingNotFound),
             ("parameter", UserError "Parameter filter needs functions, tweak and flags"),
             ("of a node, quoted", UserError "A node refused the transaction: \"bad-txns\" \\ <&> /"),
             ("of a node, odd text", UserError (T.unpack oddText)),
             ("empty", UserError ""),
             ("key exposure", KeyExposure "exempt exceeded")
           ]
       ]
    -- the events of a WebSocket
    <> [ ("event of a transaction", BL.toStrict (eventMessage (EventTx transaction))),
         ("event of a block", BL.toStrict (eventMessage (EventBlock block)))
       ]
    -- bytes that go out as they are stored
    <> [ ("hex " <> name, BL.toStrict (toLazyByteString (char7 '"' <> rawHex bytes <> char7 '"')))
       | (name, bytes) <- [("none", ""), ("one", "\0"), ("every byte", B.pack [minBound .. maxBound])]
       ]

preparations :: [(Text, ByteString)]
preparations =
  [ ("mainnet of Bitcoin, " <> T.pack (show phase), at btc 1700000000 bare {phase})
  | phase <- [minBound .. maxBound]
  ]
    <> [ ("mainnet of Bitcoin Cash", at bch 1700000000 bare),
         ("test chain of Bitcoin", at btcRegTest 0 bare),
         ("test chain of Bitcoin Cash", at bchRegTest maxBound bare),
         ("every field", at btc 1700000000 full),
         ("least numbers", at btc 1700000000 full {headers = Just 0, blocks = Just 0, index = Just 0}),
         ( "greatest numbers",
           at btc 1700000000 full {headers = Just maxBound, blocks = Just maxBound, index = Just maxBound}
         ),
         ("odd text", at btc 1700000000 full {step = Just oddText, problem = Just "", rebuild = Just "\"\\/"})
       ]
  where
    at net now p =
      writtenAs (preparingHealth PreparingWeb {net, version = "1.2.3", tls = Nothing, refresh = return ()} now p)
    bare =
      PreparationHealth
        { phase = PrepareStarting,
          rpc = False,
          synced = False,
          headers = Nothing,
          blocks = Nothing,
          index = Nothing,
          step = Nothing,
          problem = Nothing,
          rebuild = Nothing
        }
    full =
      PreparationHealth
        { phase = PrepareBootstrap,
          rpc = True,
          synced = True,
          headers = Just 900000,
          blocks = Just 899999,
          index = Just 1,
          step = Just "reading the blocks",
          problem = Just "the node does not answer",
          rebuild = Just "a bootstrap did not end"
        }

-- | Every control character of ASCII and DEL, quotes and slashes, what HTML
-- would escape, and characters of two, three and four bytes in UTF-8, the
-- separators that JavaScript does not take in a string among them.
oddText :: Text
oddText = T.pack (['\0' .. '\x1f'] <> "\x7f\"\\/<>&'\x80\xe9\xff\x20ac\x2028\x2029\xfffd\xffff\x10000\x1f600\x10ffff")

block :: BlockHash
block = fromMaybe (error "Not a hash") (hexToBlockHash (T.replicate 8 "00c1f9e7"))

transaction :: TxHash
transaction = fromMaybe (error "Not a hash") (hexToTxHash (T.replicate 8 "a1b2c3d4"))
