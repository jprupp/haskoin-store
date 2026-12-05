{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE RecordWildCards #-}
module Haskoin.Store.WebSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (ErrorCall (..), throwIO, try)
import Control.Monad (forM_, when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Maybe (fromJust)
import Data.String (fromString)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Time.Clock (getCurrentTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Haskoin
  ( Address (..),
    Network (..),
    Tx (..),
    addrToText,
    allNets,
    bch,
    bchRegTest,
    bchTest3,
    bchTest4,
    btc,
    btcRegTest,
    btcTest4,
    decodeHex,
    ripemd160,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Data
  ( BlockHealth (..),
    HealthCheck (..),
    MaxHealth (..),
    MempoolHealth (..),
    NodeHealth (..),
    PriceHealth (..),
    PriceService (..),
    TimeHealth (..),
    isOK,
  )
import Haskoin.Store.Web
  ( Cost (..),
    ageDeadline,
    ailments,
    dateNow,
    inLine,
    logIt,
    newDated,
    onChange,
    rerunOn,
    shortBalNetwork,
  )
import Haskoin.Store.Web.State (priceAges, priceOutcome)
import Haskoin.Store.Api (ApiLimits (..), storeOpenApi)
import Haskoin.Store.Api.Transactions (postTx)
import Haskoin.Store.WebCommon (PostTx (..))
import Warpy.Endpoint qualified as Warpy
import Warpy.Request qualified as Warpy
import Warpy.Tree (toYaml)
import Data.Aeson (Value (..), toJSON)
import Data.Int (Int64)
import Data.Aeson.KeyMap qualified as KeyMap
import Network.HTTP.Types (status200, status404, status500, status503)
import Network.Wai (Request (..), defaultRequest, responseLBS)
import Network.Wai.Internal (ResponseReceived (..))
import System.Log.FastLogger (fromLogStr)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (choose, forAll)

-- | A transaction written by hand, in the format without witness. It has
-- version 1, one input that spends output 0 of transaction aa..aa with an
-- empty script, one output of 1000 satoshi to the script OP_TRUE, and lock
-- time 0.
plainTxHex :: ByteString
plainTxHex =
  "01000000\
  \01aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\
  \0000000000ffffffff\
  \01e8030000000000000151\
  \00000000"

-- | The same transaction in the SegWit format. The marker and flag bytes
-- 00 01 follow the version, and the input has one witness item, the byte 01.
segwitTxHex :: ByteString
segwitTxHex =
  "010000000001\
  \01aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\
  \0000000000ffffffff\
  \01e8030000000000000151\
  \010101\
  \00000000"

-- | What the log has after a request that is answered with a status, after
-- a number of milliseconds, by a server that warns of requests of a second.
logged :: Bool -> [T.Text] -> Int -> Int -> IO [T.Text]
logged = loggedSending (return ())

-- | 'logged', with what sending the response does: wait, or fail as when
-- the client leaves.
loggedSending :: IO () -> Bool -> [T.Text] -> Int -> Int -> IO [T.Text]
loggedSending send access path status wait = do
  said <- newIORef []
  let keep line = modifyIORef' said (decodeUtf8 (fromLogStr line) :)
      logger = Logger {level = LevelDebug, source = "", push = keep}
      answer = case status of
        200 -> status200
        404 -> status404
        503 -> status503
        _ -> status500
      app _ respond = threadDelay (wait * 1000) >> respond (responseLBS answer [] "")
      sending _ = send >> return ResponseReceived
  _ <- try @ErrorCall (logIt logger access 1 app defaultRequest {pathInfo = path} sending)
  reverse <$> readIORef said

-- | The level of each line of a log, as the line names it at its start.
levels :: [T.Text] -> [T.Text]
levels = map (T.takeWhile (`notElem` ['#', ']']) . T.drop 1)

-- | A health check that passes, as the store fills it in: its node
-- passes its checks, and the store follows it.
well :: HealthCheck
well =
  HealthCheck
    { blocks = BlockHealth {headers = Just 100, blocks = 100, max = 3},
      lastBlock = TimeHealth {age = 60, max = 14400},
      lastTx = TimeHealth {age = 5, max = 1800},
      pendingTxs = MaxHealth {count = 0, max = 10000},
      network = "btc",
      version = "0",
      time = 0,
      node = Just up,
      reorganising = False,
      database = Nothing,
      mempool = Nothing,
      prices = Nothing
    }

-- | The node section of a store: whether its RPC answers, its ZeroMQ
-- messages arrive, it is out of its initial download, why the store
-- stopped following it, and whether the store runs it.
nodeOf :: Bool -> Bool -> Bool -> Maybe T.Text -> Bool -> NodeHealth
nodeOf rpc zmq synced stop embedded = NodeHealth {rpc, zmq, synced, stop, embedded}

-- | A node that passes its checks, and that the store follows.
up :: NodeHealth
up = nodeOf True True True Nothing False

-- | A node that the store stopped following, for this reason.
stoppedBy :: T.Text -> NodeHealth
stoppedBy why = nodeOf True True True (Just why) False

-- | A node in its initial block download.
downloading :: NodeHealth
downloading = nodeOf True True False Nothing False

-- | 'well' with the node of a store.
withNode :: NodeHealth -> HealthCheck
withNode n = well {node = Just n}

-- | A field of a JSON object.
field :: T.Text -> Value -> Maybe Value
field k = \case
  Object o -> KeyMap.lookup (fromString (T.unpack k)) o
  _ -> Nothing

-- | The lines of a YAML file that hold a plain scalar that a reader of
-- YAML 1.1 takes for a Boolean other than @true@ and @false@ (@y@, @n@,
-- @yes@, @no@, @on@, @off@, in any case), as a key, a value or an item of
-- a list, with their numbers. The Haskell @yaml@ package is one such
-- reader: a parameter written @name: n@ is named @false@ to it.
--
-- It reads the file line by line, not as YAML: the prose of block scalars
-- (@description: |@) is skipped, and a quoted scalar is never one of the
-- words. That is enough for @swagger.yaml@, which is checked with it.
bareBooleans :: ByteString -> [(Int, T.Text)]
bareBooleans = go Nothing . zip [1 ..] . T.lines . decodeUtf8
  where
    go _ [] = []
    go block ((i, l) : ls)
      | Just k <- block, T.null (T.strip l) || indent l > k = go block ls
      | otherwise =
          [(i, l) | any boolean (scalars item)] <> go (if opens then Just (indent l) else Nothing) ls
      where
        item = dashes (T.strip l)
        (key, rest) = T.breakOn ":" item
        value = T.strip (T.drop 1 rest)
        opens = not (T.null rest) && T.take 1 value `elem` ["|", ">"]
        scalars t
          | T.null rest = flow t
          | otherwise = T.strip key : flow value
    indent = T.length . T.takeWhile (== ' ')
    dashes t = maybe t (dashes . T.strip) (T.stripPrefix "- " t)
    flow t = case T.stripSuffix "]" =<< T.stripPrefix "[" t of
      Just inner -> map T.strip (T.splitOn "," inner)
      Nothing -> [t]
    boolean t = T.toLower t `elem` ["y", "n", "yes", "no", "on", "off"]

spec :: Spec
spec = do
  describe "the deadline of an age" $ do
    -- the health check wakes when an age passes its maximum, and not
    -- before: a second after the deadline the age fails, and not at it.
    -- Ages and maximums are seconds, up to a hundred years here
    let seconds = choose (0, 100 * 365 * 86400 :: Int64)
    prop "is when an age that passes will be over its maximum" $
      forAll ((,) <$> seconds <*> seconds) $ \(age, extra) -> do
        let t = TimeHealth {age, max = age + extra}
            later s = t {age = t.age + s} :: TimeHealth
        case ageDeadline t of
          Just us -> do
            us `shouldBe` fromIntegral (extra + 1) * 1000000
            isOK (later (fromIntegral (us `div` 1000000))) `shouldBe` False
            isOK (later (fromIntegral (us `div` 1000000) - 1)) `shouldBe` True
          Nothing -> expectationFailure "no deadline for an age that passes"
    prop "is none for an age that fails already" $ forAll ((,) <$> seconds <*> seconds) $ \(most, over) ->
      ageDeadline TimeHealth {age = most + over + 1, max = most} `shouldBe` Nothing
    it "is as far as it can be for a maximum beyond what a wait can hold" $
      ageDeadline TimeHealth {age = 0, max = maxBound} `shouldBe` Just maxBound
  describe "the line of the admission controller" $
    it "takes long routes always, short ones while the gate is closed, light ones never" $
      [(c, inLine c shut) | c <- [Light, Short, Long], shut <- [False, True]]
        `shouldBe` [ (Light, False),
                     (Light, False),
                     (Short, False),
                     (Short, True),
                     (Long, True),
                     (Long, True)
                   ]
  describe "the health check of the web server" $ do
    -- it runs at a change of what it depends on and at its deadline, and
    -- not otherwise
    it "runs once, then at each change, and not while nothing changes" $ do
      v <- newTVarIO (0 :: Int)
      runs <- newTVarIO (0 :: Int)
      withAsync (rerunOn (readTVar v) (atomically (modifyTVar' runs (+ 1)) >> return Nothing)) $ \_ -> do
        atomically (readTVar runs >>= check . (== 1))
        threadDelay 300000
        first <- readTVarIO runs
        atomically (writeTVar v 1)
        atomically (readTVar runs >>= check . (== 2))
        -- and nothing more while it stays
        threadDelay 300000
        second <- readTVarIO runs
        (first, second) `shouldBe` (1, 2)
    it "runs again for a change that came while it ran" $ do
      v <- newTVarIO (0 :: Int)
      runs <- newTVarIO (0 :: Int)
      let run = do
            n <- atomically (modifyTVar' runs (+ 1) >> readTVar runs)
            -- the first run sees the state change under it
            when (n == 1) (atomically (writeTVar v 1))
            return Nothing
      withAsync (rerunOn (readTVar v) run) $ \_ -> do
        atomically (readTVar runs >>= check . (== 2))
        threadDelay 300000
        readTVarIO runs `shouldReturn` 2
    it "runs at the deadline that it gave, with nothing changed" $ do
      runs <- newTVarIO (0 :: Int)
      let run = do
            n <- atomically (modifyTVar' runs (+ 1) >> readTVar runs)
            return (if n == 1 then Just 200000 else Nothing)
      withAsync (rerunOn (return ()) run) $ \_ -> do
        threadDelay 50000
        early <- readTVarIO runs
        atomically (readTVar runs >>= check . (== 2))
        threadDelay 300000
        late <- readTVarIO runs
        (early, late) `shouldBe` (1, 2)
  describe "the reports of the gauges" $
    -- sent when they change, at most once a gap, and never while they stay
    it "gives the first value at once, a change after the gap, and nothing while it stays" $ do
      v <- newTVarIO (0 :: Int)
      sent <- newIORef []
      withAsync (onChange 200000 (readTVar v) (\x -> modifyIORef' sent (x :))) $ \_ -> do
        threadDelay 100000
        first <- readIORef sent
        -- two changes within the gap are one, given at its end
        atomically (writeTVar v 1)
        atomically (writeTVar v 2)
        threadDelay 50000
        within <- readIORef sent
        threadDelay 300000
        after' <- readIORef sent
        threadDelay 500000
        still <- readIORef sent
        (first, within, after', still) `shouldBe` ([0], [0], [2, 0], [2, 0])
  describe "the Date header" $
    -- no thread makes it: the first response of each second does
    it "is the date of the response's second, made again in the next second" $ do
      ref <- newDated
      let header = formatTime defaultTimeLocale "%a, %d %b %Y %H:%M:%S GMT"
          -- the header of the time, read before and after it, which may fall
          -- in two seconds
          within = do
            t0 <- getCurrentTime
            d <- dateNow ref
            t1 <- getCurrentTime
            return (d, [C.pack (header t0), C.pack (header t1)])
      (d0, around0) <- within
      d0 `shouldSatisfy` (`elem` around0)
      threadDelay 1100000
      (d1, around1) <- within
      d1 `shouldSatisfy` (`elem` around1)
      d1 `shouldNotBe` d0
  describe "shortBalNetwork" $ do
    -- each network of Bitcoin Cash, with a network of Bitcoin that has its
    -- legacy prefixes: every test network has the same
    let pairs = [(bch, btc), (bchTest3, btcTest4), (bchTest4, btcTest4), (bchRegTest, btcRegTest)]
        a = PubKeyAddress (ripemd160 ("shortBalNetwork" :: ByteString))
        written cashaddr net = addrToText (shortBalNetwork cashaddr net) a
    it "names every network of Bitcoin Cash" $
      map (.name) [n | n <- allNets, n.chain == bch.chain] `shouldMatchList` map ((.name) . fst) pairs
    it "writes the legacy form on every network of Bitcoin Cash, CashAddr when asked" $
      mapM_
        ( \(cash, legacy) -> do
            (cash.name, written False cash) `shouldBe` (cash.name, addrToText legacy a)
            (cash.name, written True cash) `shouldBe` (cash.name, addrToText cash a)
        )
        pairs
    it "writes the addresses of Bitcoin as they are, whatever is asked" $
      mapM_
        ( \net -> do
            (net.name, written False net) `shouldBe` (net.name, addrToText net a)
            (net.name, written True net) `shouldBe` (net.name, addrToText net a)
        )
        [btc, btcTest4, btcRegTest]
  describe "swagger.yaml" $
    it "has no bare y, n, yes, no, on or off, which YAML 1.1 reads as Booleans" $
      case storeOpenApi btc (ApiLimits (Just 20000) (Just 500) (Just 100) (Just 50000)) True of
        Left e -> expectationFailure (show e)
        Right t -> bareBooleans (BL.toStrict (toYaml t)) `shouldBe` []
  describe "log of requests" $ do
    it "has an error only for an error of the server" $ do
      levels <$> logged False ["block", "best"] 200 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["address", "x"] 404 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["health"] 503 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["block", "best"] 500 0 `shouldReturn` ["Error"]
    it "warns of a request that took long, and not of the stream of events" $ do
      slow <- logged False ["xpub", "x"] 200 1100
      levels slow `shouldBe` ["Debug", "Warn"]
      last slow `shouldSatisfy` T.isInfixOf "Slow request, 1.1 seconds: "
      levels <$> logged False ["events"] 200 1100 `shouldReturn` ["Debug"]
    it "counts the time of sending the response" $ do
      slow <- loggedSending (threadDelay 1100000) False ["block", "x", "raw"] 200 0
      levels slow `shouldBe` ["Debug", "Warn"]
      last slow `shouldSatisfy` T.isInfixOf "Slow request, 1.1 seconds: "
    it "logs a response cut short, and passes the failure on" $ do
      let leave = threadDelay 1100000 >> throwIO (ErrorCall "client left")
      cut <- loggedSending leave False ["block", "x", "raw"] 200 0
      levels cut `shouldBe` ["Debug", "Warn"]
      last cut `shouldSatisfy` T.isInfixOf "200 OK, cut short"
      let quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}
          app _ respond = respond (responseLBS status200 [] "")
          sending _ = throwIO (ErrorCall "client left")
      logIt quiet False 1 app defaultRequest sending `shouldThrow` (== ErrorCall "client left")
    it "has every request as information when the access log is on" $ do
      lines' <- logged True ["block", "best"] 200 0
      levels lines' `shouldBe` ["Info"]
      -- the address of the client, the request, the status and the time
      last lines' `shouldSatisfy` T.isInfixOf "0.0.0.0:0 GET"
      last lines' `shouldSatisfy` T.isInfixOf ": 200 OK, "
      last lines' `shouldSatisfy` T.isSuffixOf " ms\n"
      levels <$> logged True ["block", "best"] 500 0 `shouldReturn` ["Error"]
  describe "ailments" $ do
    it "names what fails of a health check" $ do
      ailments well `shouldBe` ""
      let HealthCheck {..} = well
          late = BlockHealth {headers = Just 105, blocks = 100, max = 3}
          behind = HealthCheck {blocks = late, ..}
          stopped = HealthCheck {blocks = late, node = Just (stoppedBy "its files moved."), ..}
      ailments behind `shouldBe` "5 blocks behind the headers"
      ailments stopped `shouldBe` "5 blocks behind the headers, not following its node: its files moved."
      ailments (withNode (nodeOf False False True Nothing False))
        `shouldBe` "its node's RPC does not answer, its node's ZeroMQ messages do not arrive"
      ailments (withNode downloading) `shouldBe` "its node is in its initial block download"
      let unheard = HealthCheck {blocks = BlockHealth {headers = Nothing, blocks = 100, max = 3}, ..}
      ailments unheard `shouldBe` "its node's best block not known yet"
  describe "the body of /health" $ do
    it "has a node section, and nothing of peers, consensus or warnings" $ do
      let body = toJSON well
      fmap (const ()) (field "node" body) `shouldBe` Just ()
      mapM_ (\k -> field k body `shouldBe` Nothing) ["peers", "consensus", "warnings", "validation"]
      field "ok" body `shouldBe` Just (Bool True)
    it "says that the store reorganises, and stays healthy" $ do
      let body = toJSON well {reorganising = True}
      field "reorganising" body `shouldBe` Just (Bool True)
      field "ok" body `shouldBe` Just (Bool True)
      ailments well {reorganising = True} `shouldBe` ""
    it "says how the store stands with its node, and why it stopped following it" $ do
      let node = field "node" (toJSON well)
      (node >>= field "following") `shouldBe` Just (Bool True)
      (node >>= field "stop") `shouldBe` Nothing
      mapM (\k -> node >>= field k) ["rpc", "zmq", "synced", "embedded"]
        `shouldBe` Just (map Bool [True, True, True, False])
      -- the store always reads its node's block files: no field says so
      (node >>= field "shared") `shouldBe` Nothing
      let why = "the node's chain left block 100 of the store's chain."
          off = field "node" (toJSON (withNode (stoppedBy why)))
      (off >>= field "following") `shouldBe` Just (Bool False)
      (off >>= field "stop") `shouldBe` Just (String why)
    it "fails the health when the node fails a check, and says why" $ do
      isOK well `shouldBe` True
      mapM_
        (\n -> isOK (withNode n) `shouldBe` False)
        [nodeOf False True True Nothing False, nodeOf True False True Nothing False, downloading, stoppedBy "x"]
      -- how the store is set up with its node decides nothing
      isOK (withNode (nodeOf True True True Nothing True)) `shouldBe` True
      let body = toJSON (withNode (nodeOf False True True Nothing False))
      field "ok" body `shouldBe` Just (Bool False)
      case field "text" body of
        Just (String t) -> t `shouldSatisfy` T.isInfixOf "does not answer its RPC"
        other -> expectationFailure ("No text: " <> show other)
    it "keeps the checks of the mempool, without its sources" $ do
      let pool synced = MempoolHealth {dirty = False, known = 2, held = 1, synced, primed = True}
          m = pool True
          mempool = field "mempool" (toJSON well {mempool = Just m})
      (mempool >>= field "sources") `shouldBe` Nothing
      (mempool >>= field "sourced") `shouldBe` Nothing
      mapM (\k -> mempool >>= field k) ["dirty", "known", "held", "synced", "primed"]
        `shouldBe` Just [Bool False, toJSON (2 :: Int), toJSON (1 :: Int), Bool True, Bool True]
      -- it decides nothing of the health
      isOK well {mempool = Just (pool False)} `shouldBe` True
  describe "the price service in /health" $ do
    it "is not asked, up, or down since its last success, if any" $ do
      priceOutcome 100 True PriceNotAsked `shouldBe` PriceUp 100
      priceOutcome 100 False PriceNotAsked `shouldBe` PriceDown Nothing
      priceOutcome 160 False (PriceUp 100) `shouldBe` PriceDown (Just 100)
      priceOutcome 200 False (PriceDown (Just 100)) `shouldBe` PriceDown (Just 100)
      priceOutcome 200 False (PriceDown Nothing) `shouldBe` PriceDown Nothing
      priceOutcome 200 True (PriceDown (Just 100)) `shouldBe` PriceUp 200
    it "writes ages, from the times that the store keeps" $
      priceAges 250 PriceHealth {ticker = PriceUp 200, history = PriceDown (Just 100)}
        `shouldBe` PriceHealth {ticker = PriceUp 50, history = PriceDown (Just 150)}
    it "never fails the health, whatever its state" $
      forM_ [PriceNotAsked, PriceUp 5, PriceDown Nothing, PriceDown (Just 600)] $ \st ->
        isOK well {prices = Just PriceHealth {ticker = st, history = PriceDown Nothing}} `shouldBe` True
  -- the body of POST /transactions, as the endpoint of haskoin-core reads it
  describe "the body of a transaction posted" $ do
    -- The id is the double SHA-256 of the bytes of plainTxHex, reversed. It
    -- was computed outside this library. The witness is not part of the id,
    -- so both formats of the transaction have this id.
    let txid = "deca6f028918fa8d8c0efc66f2015cd5a2b5d42c8352a7e07468983f988900c9"
        idOf = fmap (txHashToHex . txHash)
        decodeTxBody net body =
          (\(PostTx t) -> t)
            <$> Warpy.parseRequest (postTx net).request (Warpy.Incoming [] [] [] (Just (BL.fromStrict body)))
    it "reads a transaction given as hex" $
      idOf (decodeTxBody btc plainTxHex) `shouldBe` Right txid
    it "refuses a transaction given as raw bytes" $ do
      let bytes = fromJust (decodeHex (decodeUtf8 plainTxHex))
      decodeTxBody btc bytes `shouldSatisfy` isLeft
    it "ignores white space around the hex" $
      idOf (decodeTxBody btc (" " <> plainTxHex <> "\r\n")) `shouldBe` Right txid
    it "refuses bytes after the transaction" $
      decodeTxBody btc (plainTxHex <> "00") `shouldSatisfy` isLeft
    it "reads the SegWit format on Bitcoin, with its witness" $ do
      let tx = decodeTxBody btc segwitTxHex
      idOf tx `shouldBe` Right txid
      fmap (.witness) tx `shouldBe` Right [["\x01"]]
    it "reads the format without witness on Bitcoin Cash" $
      idOf (decodeTxBody bch plainTxHex) `shouldBe` Right txid
    it "refuses the SegWit format on Bitcoin Cash, which has no SegWit" $
      decodeTxBody bch segwitTxHex `shouldSatisfy` isLeft
