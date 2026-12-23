{-# LANGUAGE RecordWildCards #-}

module Haskoin.Store.WebSpec (spec) where

import Control.Concurrent (forkIO, getNumCapabilities, myThreadId, threadCapability)
import Control.Concurrent.Async (Async, asyncThreadId, cancel, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar, tryReadMVar)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (ErrorCall (..), bracket, finally, throwIO, toException, try)
import Control.Monad (forM_, void, when)
import Data.Aeson (Value (..), toJSON)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.List qualified as L
import Data.Maybe (fromJust, isJust, listToMaybe)
import Data.String (fromString)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Data.Time.Clock.System (SystemTime (..))
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word32, Word64)
import GHC.Conc (BlockReason (..), ThreadStatus (..))
import Haskoin
  ( Address (..),
    BlockHeader (..),
    ChainFamily (..),
    ChainOf,
    KnownNetwork,
    Net (..),
    Network,
    SomeNetwork (..),
    Tx (..),
    addrToText,
    allNets,
    bch,
    bchChip,
    bchRegTest,
    bchTest3,
    bchTest4,
    btc,
    btcRegTest,
    btcTest4,
    decodeHex,
    headerHash,
    ripemd160,
    setFasterBlocksTime,
    sha256,
    textToAddr,
    tokenAwareAddress,
    txHash,
    txHashToHex,
    withNetwork,
  )
import Haskoin.Store.Api (ApiLimits (..), storeOpenApi)
import Haskoin.Store.Api.Transactions (postTx)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Data
  ( BinfoBalance (..),
    BlocksHealth (..),
    Check (..),
    CheckStatus (..),
    Detail (..),
    Except (BehindFleet),
    FleetHealth (..),
    Health (..),
    MempoolHealth (..),
    NodeHealth (..),
    PreparationHealth (..),
    PreparePhase (..),
    PriceHealth (..),
    PriceService (..),
    ServiceHealth (..),
    binfoAddrForm,
    binfoAddressText,
    blocksCheck,
    checkType,
    checkingText,
    zeroBalance,
  )
import Haskoin.Store.Fleet.Redis (TipMoved (..))
import Haskoin.Store.Integration.Backoff (blockedWithin, sleepForever)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Web
  ( AfterMove (..),
    afterMove,
    ageDeadline,
    ailments,
    answeredAgain,
    asksLittle,
    dateNowAt,
    heldAddresses,
    logIt,
    logItWith,
    newDatedAt,
    onChangeWith,
    ownedConnections,
    protectAsked,
    rerunOn,
    rerunOnWith,
    unlessHuge,
    untilBodyEnds,
  )
import Haskoin.Store.Web.Admission (NeedsTurn (..))
import Haskoin.Store.Web.Binfo (binfoAddrs)
import Haskoin.Store.Web.Health (HealthReport (..), reportHealth, switchedAt)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), servePreparing)
import Haskoin.Store.Web.State
  ( BlockLimit (..),
    WebLimits (..),
    blockTimeoutAt,
    blockTimeoutBy,
    defaultWebLimits,
    maxFormBytes,
    priceAges,
    priceOutcome,
    readBlockLimit,
  )
import Haskoin.Store.WebCommon (PostTx (..))
import Network.HTTP.Client
  ( Manager,
    defaultManagerSettings,
    httpLbs,
    newManager,
    parseRequest,
    responseBody,
    responseStatus,
  )
import Network.HTTP.Types (renderSimpleQuery, status200, status404, status500, status503, statusCode)
import Network.Socket
  ( Family (..),
    SockAddr (..),
    Socket,
    SocketType (..),
    bind,
    close,
    defaultProtocol,
    getSocketName,
    listen,
    socket,
    tupleToHostAddress,
  )
import Network.Wai (Request (..), Response, defaultRequest, responseLBS, responseStream, responseToStream)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket)
import Network.Wai.Internal (ResponseReceived (..))
import System.Log.FastLogger (fromLogStr)
import System.Timeout (timeout)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (choose, forAll, listOf1)
import Text.Read (readMaybe)
import Warpy.Endpoint qualified as Warpy
import Warpy.Error (describeParamError)
import Warpy.Request qualified as Warpy
import Warpy.Stream (Encoded (..), Stream (..))
import Warpy.Tree (toYaml)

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
  _ <- try @ErrorCall (logItWith (readIORef now) logger access 1 app defaultRequest {pathInfo = path} sending)
  reverse <$> readIORef said

-- | The level of each line of a log, as the line names it at its start.
levels :: [T.Text] -> [T.Text]
levels = map (T.takeWhile (`notElem` ['#', ']']) . T.drop 1)

-- | A report of the checks of a store that passes, as the store reads
-- it: its node passes its checks, and the store follows it.
well :: HealthReport
well =
  HealthReport
    { service = ServiceHealth {version = "0", net = "btc", time = 0},
      node = up,
      blocks = blocksAged 60 14400,
      mempool = poolOf True,
      fleet = Just FleetHealth {rebuilding = False, keeper = True, conflict = False, behind = False},
      prices = Nothing
    }

-- | The blocks of a store at height 100 of its node, 100 too, with the age
-- of the best header and its maximum.
blocksAged :: Int64 -> Word64 -> BlocksHealth
blocksAged age maxAge = BlocksHealth {headers = Just 100, blocks = 100, maxLag = 3, age, maxAge = Just maxAge}

-- | The limit of the age of the best block, in seconds, that each network
-- and interval must have: 4 hours for Bitcoin, 8 for Bitcoin Cash, and 90
-- minutes for Bitcoin Cash once it has switched to one-minute blocks. Said
-- here in numbers, by the name of the network, and not by 'blockTimeoutBy'.
limitOf :: SomeNetwork -> Bool -> Int64
limitOf net switched
  | switched = 90 * 60
  | "bch" `L.isPrefixOf` net.name = 8 * 3600
  | otherwise = 4 * 3600

-- | The transaction of a post, read by the endpoint of this network.
txPosted :: Network n -> PostTx n -> Tx n
txPosted _ (PostTxWith t _) = t

-- | On a network of Bitcoin Cash, an address that Base58 cannot write (a
-- P2SH32 and a token-aware one) has no text in the legacy form of the short
-- balances, and its own text when CashAddr is asked.
noLegacyForm :: forall n. (KnownNetwork n, ChainOf n ~ 'BitcoinCash) => Network n -> Expectation
noLegacyForm net =
  forM_ [p2sh32, aware] $ \a -> do
    (net.name, binfoAddressText (binfoAddrForm False) a) `shouldBe` (net.name, Nothing)
    (net.name, binfoAddressText (binfoAddrForm True) a) `shouldBe` (net.name, Just (addrToText a))
  where
    p2sh32, aware :: Address n
    p2sh32 = Script32Address (sha256 ("shortBalNetwork" :: ByteString))
    aware = fromJust (tokenAwareAddress (PubKeyAddress (ripemd160 ("shortBalNetwork" :: ByteString))))

-- | The blocks of a chain of a network, at heights from 0, with the times
-- of their headers: the main chain of a store, as 'switchedAt' reads it.
chainTimed :: Network n -> [Word32] -> [BlockHead]
chainTimed net times =
  [ BlockHead
      { height = h,
        main = True,
        work = 0,
        header = net.genesisHeader {timestamp = t, nonce = h},
        size = 0,
        weight = 0,
        count = 0,
        first = 0,
        slot = 0,
        outputs = 0,
        fee = 0,
        subsidy = 0
      }
  | (h, t) <- zip [0 ..] times
  ]

-- | The first height of the times given at which the median time past of
-- the block (of it and the ten before) is at or after a time, or none: the
-- height at which a chain of Bitcoin Cash switched to one-minute blocks.
firstMedianAtOrAfter :: Word32 -> [Word32] -> Maybe Word32
firstMedianAtOrAfter time times =
  listToMaybe
    [ fromIntegral h
    | h <- [0 .. length times - 1],
      let window = take (min h 10 + 1) (drop (h - min h 10) times),
      L.sort window !! (length window `div` 2) >= time
    ]

-- | How a chain stands for a test name: whether it has switched.
how :: Maybe a -> String
how = maybe "before its switch" (const "after its switch")

-- | The mempool of a store, synced or not.
poolOf :: Bool -> MempoolHealth
poolOf synced =
  MempoolHealth
    { synced,
      primed = True,
      restoring = False,
      dirty = False,
      known = 2,
      held = 1,
      pending = 0,
      maxPending = 10000,
      age = 5,
      maxAge = 1800
    }

-- | The check of a type of an answer.
checkOf :: T.Text -> Health -> Maybe Check
checkOf kind h = listToMaybe [c | c <- h.checks, checkType c.detail == kind]

-- | The node of a store: whether its RPC answers, its ZeroMQ messages
-- arrive, it is out of its initial download, why the store stopped
-- following it, and whether the store runs it.
nodeOf :: Bool -> Bool -> Bool -> Maybe T.Text -> NodeHealth
nodeOf rpc zmq synced stop = NodeHealth {rpc, zmq, synced, stop, checking = Nothing, reorganising = False}

-- | A node that passes its checks, and that the store follows.
up :: NodeHealth
up = nodeOf True True True Nothing

-- | A node that the store stopped following, for this reason.
stoppedBy :: T.Text -> NodeHealth
stoppedBy why = nodeOf True True True (Just why)

-- | A node in its initial block download.
downloading :: NodeHealth
downloading = nodeOf True True False Nothing

-- | The answer of a store like 'well', with its node.
withNode :: NodeHealth -> Health
withNode n = reportHealth HealthReport {node = n, ..}
  where
    HealthReport {node = _, ..} = well

-- | The answer of a store like 'well', with its blocks.
withBlocks :: BlocksHealth -> Health
withBlocks b = reportHealth HealthReport {blocks = b, ..}
  where
    HealthReport {blocks = _, ..} = well

-- | A field of the data of a check.
dataField :: T.Text -> Check -> Maybe Value
dataField k c = field "data" (toJSON c) >>= field k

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
  describe "the bound of a form" $ do
    it "is two lists of the most items at 128 bytes, and 4096 spare: 1,284,096 at the default" $ do
      maxFormBytes defaultWebLimits `shouldBe` 1284096
      maxFormBytes defaultWebLimits {maxFullItemCount = 3} `shouldBe` 4864
    it "holds the largest form of the cap: 5,000 extended keys in active lists and 5,000 in onlyShow" $ do
      -- each key named again (activeBech32=...&), as Blockchain.info
      -- clients send them; an extended public key is 111 characters (BIP
      -- 32, test vector 1)
      let xpub =
            "xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8"
              <> "YtGqsefD265TMg7usUDFdp6W1EGMcet8"
          limits = defaultWebLimits
          n = fromIntegral limits.maxFullItemCount
          form = renderSimpleQuery False (replicate n ("activeBech32", xpub) <> replicate n ("onlyShow", xpub))
      n `shouldBe` 5000
      C.length xpub `shouldBe` 111
      C.length form `shouldSatisfy` (<= maxFormBytes limits)
  describe "the limit of the age of the best block" $ do
    -- the check @blocks@ fails when the best block is older than the limit,
    -- and the limit follows the chain: 'blockTimeoutAt' on a network, by
    -- whether its chain has switched at the best block
    -- 'blockTimeoutAt' reads the chain of the network alone: one network
    -- of each chain, and Bitcoin Cash switched and not
    let cases = [(SomeNetwork btc, Nothing), (SomeNetwork bch, Nothing), (SomeNetwork bch, Just 50)]
        limitIn limits (SomeNetwork net, sw) = blockTimeoutAt limits net sw 100
    forM_ cases $ \(net, sw) ->
      it ("is " <> show (limitOf net (isJust sw) `div` 60) <> " minutes on " <> net.name <> ", " <> how sw) $
        limitIn defaultWebLimits (net, sw) `shouldBe` Just (fromIntegral (limitOf net (isJust sw)))
    it "is the operator's, as it is, whatever the chain, when one is given" $
      forM_ cases $ \c ->
        forM_ [0, 7, maxBound] $ \given ->
          limitIn defaultWebLimits {blockTimeout = LimitSeconds given} c `shouldBe` Just given
    it "scales with the interval on Bitcoin, which has no blocks of one minute" $
      map (blockTimeoutBy Bitcoin) [600, 60] `shouldBe` [4 * 3600, 24 * 60]
    it "is of the block that is waited for: one minute from the block after the switching one" $ do
      -- switched at height 50: the block after block 50 is the first of one minute
      blockTimeoutAt defaultWebLimits bch (Just 50) 50 `shouldBe` Just (90 * 60)
      blockTimeoutAt defaultWebLimits bch (Just 50) 49 `shouldBe` Just (8 * 3600)
    it "is none on regtest unless the operator gives a limit" $
      forM_ [SomeNetwork btcRegTest, SomeNetwork bchRegTest] $ \(SomeNetwork net) -> do
        blockTimeoutAt defaultWebLimits net Nothing 100 `shouldBe` Nothing
        blockTimeoutAt defaultWebLimits {blockTimeout = LimitSeconds 600} net Nothing 100 `shouldBe` Just 600
        blockTimeoutAt defaultWebLimits {blockTimeout = NoLimit} net Nothing 100 `shouldBe` Nothing
    it "is none, on any network, for -1 (NoLimit), and the chain's when not given" $
      forM_ cases $ \(SomeNetwork net, sw) -> do
        blockTimeoutAt defaultWebLimits {blockTimeout = NoLimit} net sw 100 `shouldBe` Nothing
        blockTimeoutAt defaultWebLimits {blockTimeout = ChainLimit} net sw 100
          `shouldBe` limitIn defaultWebLimits (SomeNetwork net, sw)
    it "is read from the option and the variable by one function: seconds, or -1, nothing else" $ do
      readBlockLimit "600" `shouldBe` Right (LimitSeconds 600)
      readBlockLimit "0" `shouldBe` Right (LimitSeconds 0)
      readBlockLimit "-1" `shouldBe` Right NoLimit
      readBlockLimit "-2" `shouldSatisfy` isLeft
      readBlockLimit "-18446744073709551615" `shouldSatisfy` isLeft
      readBlockLimit "18446744073709551616" `shouldSatisfy` isLeft
      readBlockLimit "soon" `shouldSatisfy` isLeft
    it "fails the check past it, and not at it or before" $
      forM_ cases $ \c -> do
        let limit = maybe 0 fromIntegral (limitIn defaultWebLimits c)
            passes age = (blocksCheck (blocksAged age (fromIntegral limit))).status == Passing
            failing age = fmap (.ok) (checkOf "blocks" (withBlocks (blocksAged age (fromIntegral limit))))
        map passes [0, limit - 1, limit, limit + 1] `shouldBe` [True, True, True, False]
        map failing [limit, limit + 1] `shouldBe` [Just True, Just False]
  describe "where the chain switched, for that limit" $ do
    let net time = setFasterBlocksTime time bchRegTest
        -- the reads of a chain
        atHeight chain h = return [headerHash b.header | b <- chain, b.height == h]
        byHash chain hash = return (listToMaybe [b | b <- chain, headerHash b.header == hash])
        gaps = choose (1, 3000)
    prop "is where the times of the headers put it, for every best block of a chain" $
      forAll ((,,) <$> listOf1 gaps <*> choose (0, 40) <*> choose (0, 600)) $ \(steps, k, extra) -> do
        let times = scanl (+) 1000000 steps
            time = 1000000 + fromIntegral (k * 600 + extra :: Int)
            chain = chainTimed (net time) times
        forM_ chain $ \best ->
          switchedAt (net time) (atHeight chain) (byHash chain) best.height
            `shouldReturn` firstMedianAtOrAfter time (take (fromIntegral best.height + 1) times)
    it "reads nothing on a network that never switches" $
      switchedAt btcRegTest (\_ -> fail "read a height") (\_ -> fail "read a block") 2 `shouldReturn` Nothing
  describe "the deadline of an age" $ do
    -- the health check wakes when an age passes its maximum, and not
    -- before: a second after the deadline the age fails, and not at it.
    -- Ages and maximums are seconds, up to a hundred years here
    let seconds = choose (0, 100 * 365 * 86400 :: Int64)
    prop "is when an age that passes will be over its maximum" $
      forAll ((,) <$> seconds <*> seconds) $ \(age, extra) -> do
        let later s = blocksAged (age + s) (fromIntegral (age + extra))
            passes b = (blocksCheck b).status == Passing
        case ageDeadline (later 0) of
          Just us -> do
            us `shouldBe` fromIntegral (extra + 1) * 1000000
            passes (later (fromIntegral (us `div` 1000000))) `shouldBe` False
            passes (later (fromIntegral (us `div` 1000000) - 1)) `shouldBe` True
          Nothing -> expectationFailure "no deadline for an age that passes"
    prop "is none for an age that fails already" $ forAll ((,) <$> seconds <*> seconds) $ \(most, over) ->
      ageDeadline (blocksAged (most + over + 1) (fromIntegral most)) `shouldBe` Nothing
    it "is as far as it can be for a maximum beyond what a wait can hold" $
      ageDeadline (blocksAged 0 maxBound) `shouldBe` Just maxBound
    it "is as far as it can be with no limit" $
      ageDeadline BlocksHealth {headers = Just 100, blocks = 100, maxLag = 3, age = 1000, maxAge = Nothing}
        `shouldBe` Just maxBound
  -- the library http2 runs a streamed body in a thread of its own, and
  -- returns from respond once the stream is closed, body or no body: here
  -- a respond that does the same, and returns at once
  describe "a streamed answer" $ do
    it "has its body stopped and ended before its handler returns" $ do
      ended <- newEmptyMVar
      running <- newEmptyMVar
      let body _ _ = (putMVar running () >> sleepForever) `finally` putMVar ended ()
          closing res = do
            _ <- forkIO (bodyOf res (\_ -> return ()) (return ()))
            takeMVar running
      untilBodyEnds closing (responseStream status200 [] body)
      tryReadMVar ended `shouldReturn` Just ()
    it "never begins a body that had not begun when its handler returned" $ do
      gate <- newEmptyMVar
      done <- newEmptyMVar
      began <- newIORef False
      let body _ _ = writeIORef began True
          closing res = void . forkIO $ do
            readMVar gate
            bodyOf res (\_ -> return ()) (return ()) `finally` putMVar done ()
      untilBodyEnds closing (responseStream status200 [] body)
      putMVar gate ()
      takeMVar done
      readIORef began `shouldReturn` False
  describe "a huge list" $ do
    -- pages of the given lengths, numbered through, that count how many
    -- times one is read
    let most = 5000
        pagesOf lengths = do
          made <- newIORef (0 :: Int)
          let cut _ [] = []
              cut from (n : ns) = [from .. from + n - 1] : cut (from + n) ns
              page xs = xs <$ modifyIORef' made (+ 1)
          return (made, map (page . Just) (cut (0 :: Int) lengths) <> [page Nothing])
        pulled = \case
          [] -> return []
          p : ps -> p >>= maybe (return []) (\xs -> (xs :) <$> pulled ps)
        needsTurn act = either (\NeedsTurn -> True) (const False) <$> try (void act)
    it "needs a turn from the first entry past the limit" $ do
      (few, small) <- pagesOf [2048, 2048, most - 4096]
      needsTurn (unlessHuge most False (Paged 9 small)) `shouldReturn` False
      readIORef few `shouldReturn` 4
      (many, large) <- pagesOf [2048, 2048, most - 4095, 2048, 2048]
      needsTurn (unlessHuge most False (Paged 9 large)) `shouldReturn` True
      -- and no page past the one that tells is read
      readIORef many `shouldReturn` 3
      (_, one) <- pagesOf [most + 1]
      needsTurn (unlessHuge most False (PagedEncoded 9 (map (fmap (fmap (map (Encoded mempty)))) one))) `shouldReturn` True
    it "is left as it is, unread, when the request has its turn" $ do
      (count, large) <- pagesOf [2048, 2048, 2048]
      unlessHuge most True (Paged 9 large) >>= \case
        Paged 9 pages -> do
          readIORef count `shouldReturn` 0
          pulled pages `shouldReturn` [[0 .. 2047], [2048 .. 4095], [4096 .. 6143]]
        _ -> expectationFailure "another kind of stream"
    it "is not one that is small, whose pages are the same and read once" $ do
      (count, small) <- pagesOf [2048, 0, 3]
      unlessHuge most False (Paged 9 small) >>= \case
        Paged 9 pages -> do
          pulled pages `shouldReturn` [[0 .. 2047], [], [2048 .. 2050]]
          readIORef count `shouldReturn` 4
        _ -> expectationFailure "another kind of stream"
    it "has its request answered again, as a tip that moved does" $
      map answeredAgain [toException NeedsTurn, toException TipMoved, toException (ErrorCall "broken")]
        `shouldBe` [True, True, False]
  describe "a request whose state moved" $
    it "is answered again only while its answer has not begun, and a few times" $
      [(started, tries, afterMove started tries) | started <- [False, True], tries <- [0, 1]]
        `shouldBe` [ (False, 0, GiveUp),
                     (False, 1, Replay),
                     (True, 0, Abort),
                     (True, 1, Abort)
                   ]
  describe "the health check of the web server" $ do
    -- it runs at a change of what it depends on and at its deadline, and
    -- not otherwise
    it "runs once, then at each change, and not while nothing changes" $ do
      v <- newTVarIO (0 :: Int)
      runs <- newTVarIO (0 :: Int)
      withAsync (rerunOn (readTVar v) (atomically (modifyTVar' runs (+ 1)) >> return Nothing)) $ \t -> backstop $ do
        atomically (readTVar runs >>= check . (== 1))
        -- waiting for a change, having run once
        first <- waitsWith [BlockedOnSTM] t (readTVarIO runs)
        atomically (writeTVar v 1)
        atomically (readTVar runs >>= check . (== 2))
        -- and nothing more while it stays
        second <- waitsWith [BlockedOnSTM] t (readTVarIO runs)
        (first, second) `shouldBe` (Just 1, Just 2)
    it "runs again for a change that came while it ran" $ do
      v <- newTVarIO (0 :: Int)
      runs <- newTVarIO (0 :: Int)
      let run = do
            n <- atomically (modifyTVar' runs (+ 1) >> readTVar runs)
            -- the first run sees the state change under it
            when (n == 1) (atomically (writeTVar v 1))
            return Nothing
      withAsync (rerunOn (readTVar v) run) $ \t -> backstop $ do
        atomically (readTVar runs >>= check . (== 2))
        waitsWith [BlockedOnSTM] t (readTVarIO runs) `shouldReturn` Just 2
    it "runs at the deadline that it gave, with nothing changed, and not before" $ do
      -- the wait for the deadline is the test's: it says when the time is up
      asked <- newEmptyMVar
      timeUp <- newEmptyMVar
      runs <- newTVarIO (0 :: Int)
      let pause us = putMVar asked us >> takeMVar timeUp
          run = do
            n <- atomically (modifyTVar' runs (+ 1) >> readTVar runs)
            return (if n == 1 then Just 200000 else Nothing)
      withAsync (rerunOnWith pause (return ()) run) $ \t -> backstop $ do
        takeMVar asked `shouldReturn` 200000
        -- waiting for the deadline or a change, which does not come
        waitsWith [BlockedOnSTM, BlockedOnMVar] t (readTVarIO runs) `shouldReturn` Just 1
        putMVar timeUp ()
        atomically (readTVar runs >>= check . (== 2))
        -- the second run gave no time: only a change wakes it
        waitsWith [BlockedOnSTM] t (readTVarIO runs) `shouldReturn` Just 2
    it "runs again at a change, while its deadline is still to come" $ do
      -- the deadline never comes: only the change can wake it
      asked <- newEmptyMVar
      v <- newTVarIO (0 :: Int)
      runs <- newTVarIO (0 :: Int)
      let pause us = putMVar asked us >> sleepForever
          run = atomically (modifyTVar' runs (+ 1)) >> return (Just 200000)
      withAsync (rerunOnWith pause (readTVar v) run) $ \t -> backstop $ do
        takeMVar asked `shouldReturn` 200000
        atomically (writeTVar v 1)
        takeMVar asked `shouldReturn` 200000
        readTVarIO runs `shouldReturn` 2
        waitsWith [BlockedOnSTM, BlockedOnMVar] t (readTVarIO runs) `shouldReturn` Just 2
  describe "the reports of the gauges" $
    -- sent when they change, at most once a gap, and never while they stay
    it "gives the first value at once, a change after the gap, and nothing while it stays" $ do
      -- the gap is the test's: it is in it until the test lets it go
      inGap <- newEmptyMVar
      gapEnds <- newEmptyMVar
      v <- newTVarIO (0 :: Int)
      sent <- newTVarIO []
      let send x = atomically (modifyTVar' sent (x :))
          reports = length <$> readTVar sent
          gap = putMVar inGap () >> takeMVar gapEnds
      withAsync (onChangeWith gap (readTVar v) send) $ \t -> backstop $ do
        atomically (reports >>= check . (== 1))
        takeMVar inGap
        -- two changes within the gap are one, given at its end
        atomically (writeTVar v 1)
        atomically (writeTVar v 2)
        waitsWith [BlockedOnMVar] t (readTVarIO sent) `shouldReturn` Just [0]
        putMVar gapEnds ()
        atomically (reports >>= check . (== 2))
        takeMVar inGap
        putMVar gapEnds ()
        -- and nothing while it stays
        waitsWith [BlockedOnSTM] t (readTVarIO sent) `shouldReturn` Just [2, 0]
  describe "the Date header" $
    -- no thread makes it: the first response of each second does
    it "is the date of the response's second, made again in the next second" $ do
      let header =
            C.pack
              . formatTime defaultTimeLocale "%a, %d %b %Y %H:%M:%S GMT"
              . posixSecondsToUTCTime
              . fromIntegral
          start = 1_766_311_200 :: Int64
      ref <- newDatedAt (MkSystemTime start 250_000_000)
      dateNowAt ref (MkSystemTime start 500_000_000) `shouldReturn` header start
      -- the last nanosecond of the second, and the first of the next
      dateNowAt ref (MkSystemTime start 999_999_999) `shouldReturn` header start
      dateNowAt ref (MkSystemTime (start + 1) 0) `shouldReturn` header (start + 1)
      dateNowAt ref (MkSystemTime (start + 1) 500_000_000) `shouldReturn` header (start + 1)
      -- a second that comes later, past those between
      dateNowAt ref (MkSystemTime (start + 61) 200_000_000) `shouldReturn` header (start + 61)
      header (start + 1) `shouldNotBe` header start
  -- What took the place of @shortBalNetwork@: the short balances of
  -- @\/blockchain\/balance@ write an address with 'binfoAddressText', in the
  -- form that 'binfoAddrForm' gives for the parameter @cashaddr@.
  describe "the address of a short balance" $ do
    -- each network of Bitcoin Cash, with a network of Bitcoin that has its
    -- legacy prefixes: every test network has the same
    let pairs =
          [ (SomeNetwork bch, SomeNetwork btc),
            (SomeNetwork bchTest3, SomeNetwork btcTest4),
            (SomeNetwork bchTest4, SomeNetwork btcTest4),
            (SomeNetwork bchChip, SomeNetwork btcTest4),
            (SomeNetwork bchRegTest, SomeNetwork btcRegTest)
          ]
        a :: Network n -> Address n
        a _ = PubKeyAddress (ripemd160 ("shortBalNetwork" :: ByteString))
        -- the address on a network as the short balances write it, and as
        -- the network does
        written cashaddr some = withNetwork some (\net -> binfoAddressText (binfoAddrForm cashaddr) (a net))
        plain some = withNetwork some (\net -> addrToText (a net))
    it "names every network of Bitcoin Cash" $
      map (.name) [n | n <- allNets, n.chain == bch.chain] `shouldMatchList` map ((.name) . fst) pairs
    it "writes the legacy form on every network of Bitcoin Cash, CashAddr when asked" $
      mapM_
        ( \(cash, legacy) -> do
            (cash.name, written False cash) `shouldBe` (cash.name, Just (plain legacy))
            (cash.name, written True cash) `shouldBe` (cash.name, Just (plain cash))
        )
        pairs
    it "writes the addresses of Bitcoin as they are, whatever is asked" $
      mapM_
        ( \net -> do
            (net.name, written False net) `shouldBe` (net.name, Just (plain net))
            (net.name, written True net) `shouldBe` (net.name, Just (plain net))
        )
        [SomeNetwork btc, SomeNetwork btcTest4, SomeNetwork btcRegTest]
    it "has no legacy form for a P2SH32 or a token-aware address of Bitcoin Cash, and CashAddr when asked" $ do
      noLegacyForm bch
      noLegacyForm bchTest3
      noLegacyForm bchTest4
      noLegacyForm bchChip
      noLegacyForm bchRegTest
  -- The loose addresses of @\/blockchain\/multiaddr@ come out of a hash map,
  -- whose order moves with the hash of an address (it did between
  -- haskoin-core 4 and 5), so the answer sorts them by their bytes.
  describe "the addresses of a multiaddr answer" $ do
    let h1 = ripemd160 ("multiaddr order 1" :: ByteString)
        h2 = ripemd160 ("multiaddr order 2" :: ByteString)
        keyHashes = [min h1 h2, max h1 h2]
        -- by kind first, then by hash: the bytes of the database's key
        ordered :: [Address 'Btc]
        ordered =
          map PubKeyAddress keyHashes
            <> map ScriptAddress keyHashes
            <> map WitnessPubKeyAddress keyHashes
        looseOf as = [b.address | b@BinfoAddrBalance {} <- binfoAddrs (HashMap.fromList as) HashMap.empty]
    it "come in the order of their bytes, not in that of the hash map" $
      looseOf [(a, zeroBalance a) | a <- reverse ordered] `shouldBe` ordered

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
      let quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}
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
    it "says what fails of a health check, in the order of the checks" $ do
      ailments (reportHealth well) `shouldBe` ""
      let HealthReport {blocks = _, node = _, ..} = well
          late = BlocksHealth {headers = Just 105, blocks = 100, maxLag = 3, age = 60, maxAge = Just 14400}
          behind = reportHealth HealthReport {blocks = late, node = up, ..}
          stopped = reportHealth HealthReport {blocks = late, node = stoppedBy "its files moved.", ..}
          lateText = (blocksCheck late).text
      lateText `shouldSatisfy` T.isPrefixOf "The database is 5 blocks behind the best header"
      ailments behind `shouldBe` lateText
      ailments stopped
        `shouldBe` T.unwords
          [ "The store no longer follows the node's chain: its follower has stopped, and it takes no new block.",
            "Reason: its files moved.",
            lateText
          ]
      ailments (withNode (nodeOf False False True Nothing))
        `shouldSatisfy` T.isPrefixOf "The node does not answer its RPC"
      ailments (withNode downloading) `shouldSatisfy` T.isPrefixOf "The node is in its initial block download"
      let unheard =
            reportHealth
              HealthReport
                { blocks = BlocksHealth {headers = Nothing, blocks = 100, maxLag = 3, age = 60, maxAge = Just 14400},
                  node = up,
                  ..
                }
      ailments unheard `shouldSatisfy` T.isPrefixOf "The best block of the node is not known yet"
      -- the first check of the store's chain, before it asks for the node's
      -- best block: the check says so
      let said = checkingText 500 2100
      ailments (withNode up {checking = Just (500, 2100)}) `shouldSatisfy` T.isInfixOf said
      said `shouldSatisfy` T.isInfixOf "where the node's files hold the blocks of its chain, at block 500 of 2100"
    -- the first check is a step of every start, not a stop of the follower:
    -- /health says so in its own words, and keeps the alarm for a real stop
    it "says the first check of the store's chain as a step of the start, and not as a stop" $ do
      let HealthReport {node = _, ..} = well
          progress = checkingText 500 2100
          starting n = reportHealth HealthReport {node = up {checking = Just (500, 2100), rpc = n}, ..}
          alarm = "no longer follows"
      (starting True).ok `shouldBe` False
      ailments (starting True) `shouldSatisfy` T.isPrefixOf progress
      ailments (starting True) `shouldSatisfy` (not . T.isInfixOf alarm)
      (checkOf "node" (starting True) >>= dataField "following") `shouldBe` Just (Bool False)
      -- what else is wrong with the node is still said
      ailments (starting False) `shouldSatisfy` T.isInfixOf "The node does not answer its RPC"
      -- a stop is still an alarm
      ailments (withNode (stoppedBy "its files moved.")) `shouldSatisfy` T.isInfixOf alarm
  describe "the body of /health" $ do
    it "has ok, degraded, text and the checks of the store in order" $ do
      let body = toJSON (reportHealth well)
      case body of
        Object o -> L.sort (KeyMap.keys o) `shouldBe` ["checks", "degraded", "ok", "text"]
        _ -> expectationFailure "not an object"
      map (checkType . (.detail)) (reportHealth well).checks
        `shouldBe` ["service", "node", "blocks", "mempool", "fleet"]
      field "ok" body `shouldBe` Just (Bool True)
      field "text" body `shouldBe` Just (String "Healthy. It has every block of its node up to height 100.")
    -- requests go on while the store walks: each reads the view at the
    -- fleet tip, which the walk does not change
    it "says that the store reorganises its chain, with requests going on, and stays healthy" $ do
      let HealthReport {node = _, ..} = well
          walking =
            NodeHealth {rpc = True, zmq = True, synced = True, stop = Nothing, checking = Nothing, reorganising = True}
          busy = reportHealth HealthReport {node = walking, ..}
      busy.ok `shouldBe` True
      ailments busy `shouldBe` ""
      busy.text `shouldBe` "Healthy. It has every block of its node up to height 100. It is reorganising its chain."
      (checkOf "node" busy >>= dataField "reorganising") `shouldBe` Just (Bool True)
      fmap (.text) (checkOf "node" busy) `shouldSatisfy` maybe False (T.isInfixOf "requests go on, from the fleet tip")
      fmap (.text) (checkOf "node" busy) `shouldSatisfy` maybe False (not . T.isInfixOf "wait")
    -- the fleet answers while its pool fills again after it was emptied,
    -- from the part that the keeper put back: degraded, and healthy
    it "is degraded while the fleet's shared mempool fills again, and stays healthy" $ do
      let HealthReport {fleet = _, ..} = well
          refill = FleetHealth {rebuilding = True, keeper = False, conflict = False, behind = False}
          filling = reportHealth HealthReport {fleet = Just refill, ..}
          fleet = checkOf "fleet" filling
      filling.ok `shouldBe` True
      fmap (.status) fleet `shouldBe` Just Degraded
      (fleet >>= dataField "rebuilding") `shouldBe` Just (Bool True)
      (fleet >>= dataField "keeper") `shouldBe` Just (Bool False)
      fmap (.text) fleet `shouldSatisfy` maybe False (T.isInfixOf "answers show only part of the mempool")
      filling.text `shouldSatisfy` T.isPrefixOf "Healthy, degraded (fleet)."
    it "fails a store whose node is in conflict with the keeper's next block, or behind it" $ do
      let HealthReport {fleet = _, ..} = well
          astray f = reportHealth HealthReport {fleet = Just f, ..}
          fleetOf c b = FleetHealth {rebuilding = False, keeper = False, conflict = c, behind = b}
      forM_ [("conflict", fleetOf True False), ("behind", fleetOf False True)] $ \(name, f) -> do
        (astray f).ok `shouldBe` False
        (checkOf "fleet" (astray f) >>= dataField name) `shouldBe` Just (Bool True)
        ailments (astray f) `shouldSatisfy` T.isInfixOf "keeper of its fleet holds next"
    it "says how the store stands with its node, and why it stopped following it" $ do
      let node = checkOf "node" (reportHealth well)
      (node >>= dataField "following") `shouldBe` Just (Bool True)
      (node >>= dataField "stop") `shouldBe` Just Null
      mapM (\k -> node >>= dataField k) ["rpc", "zmq", "synced"]
        `shouldBe` Just (map Bool [True, True, True])
      let why = "the node's chain left block 100 of the store's chain."
          off = checkOf "node" (withNode (stoppedBy why))
      (off >>= dataField "following") `shouldBe` Just (Bool False)
      (off >>= dataField "stop") `shouldBe` Just (String why)
    it "fails the health when the node fails a check, and says why" $ do
      (reportHealth well).ok `shouldBe` True
      mapM_
        (\n -> (withNode n).ok `shouldBe` False)
        [nodeOf False True True Nothing, nodeOf True False True Nothing, downloading, stoppedBy "x"]
      let body = toJSON (withNode (nodeOf False True True Nothing))
      field "ok" body `shouldBe` Just (Bool False)
      case field "text" body of
        Just (String t) -> t `shouldSatisfy` T.isInfixOf "does not answer its RPC"
        other -> expectationFailure ("No text: " <> show other)
    it "says how the mempool stands, and never fails for it" $ do
      let HealthReport {mempool = _, ..} = well
          unsynced = reportHealth HealthReport {mempool = poolOf False, ..}
          pool = checkOf "mempool" unsynced
      mapM (\k -> pool >>= dataField k) ["dirty", "known", "held", "synced", "primed"]
        `shouldBe` Just [Bool False, toJSON (2 :: Int), toJSON (1 :: Int), Bool False, Bool True]
      unsynced.ok `shouldBe` True
      fmap (.status) pool `shouldBe` Just Passing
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
    it "never fails the health, whatever its state, and is degraded when a last request failed" $
      forM_ [PriceNotAsked, PriceUp 5, PriceDown Nothing, PriceDown (Just 600)] $ \st -> do
        let HealthReport {prices = _, ..} = well
            h = reportHealth HealthReport {prices = Just PriceHealth {ticker = st, history = PriceDown Nothing}, ..}
        h.ok `shouldBe` True
        fmap (.status) (checkOf "prices" h) `shouldBe` Just Degraded
  -- the body of POST /transactions, as the endpoint of haskoin-core reads it
  describe "the web server of a store that is not ready"
    $ it
      ( "answers /health 503 with what it does, asking the store first, "
          <> "other paths behind-fleet, and leaves its socket"
      )
    $ bracket loopback close
    $ \sock -> do
      port <- portOf sock
      asked <- newIORef (0 :: Int)
      state <-
        newTVarIO
          PreparationHealth
            { phase = PrepareWaitingForIndex,
              rpc = True,
              synced = True,
              headers = Just 10,
              blocks = Just 10,
              index = Just 4,
              step = Nothing,
              problem = Nothing,
              rebuild = Nothing
            }
      manager <- newManager defaultManagerSettings
      let web = PreparingWeb {net = btcRegTest, version = "test", tls = Nothing, refresh = modifyIORef' asked (+ 1)}
          get = get' manager port
      withAsync (servePreparing web sock state) $ \_ -> do
        (code, body) <- get "/health"
        readIORef asked `shouldReturn` 1
        code `shouldBe` 503
        health :: Health <- either fail return (A.eitherDecode body)
        health.ok `shouldBe` False
        [(d.phase, d.index) | Check {detail = PreparationDetail d} <- health.checks]
          `shouldBe` [(PrepareWaitingForIndex, Just 4)]
        -- what the store says next is what the next answer says
        atomically (modifyTVar' state (\p -> p {phase = PrepareBootstrap, step = Just "blocks"}))
        (_, body2) <- get "/health"
        readIORef asked `shouldReturn` 2
        health2 :: Health <- either fail return (A.eitherDecode body2)
        [(d.phase, d.step) | Check {detail = PreparationDetail d} <- health2.checks]
          `shouldBe` [(PrepareBootstrap, Just "blocks")]
        (code', body') <- get "/block/best"
        (code', A.decode body') `shouldBe` (503, Just (A.toJSON BehindFleet))
        readIORef asked `shouldReturn` 2
      -- the socket listens still, for the store's web server
      let ok _ respond = respond (responseLBS status200 [] "ok")
      withAsync (runSettingsSocket defaultSettings sock ok) $ \_ ->
        get "/" `shouldReturn` (200, "ok")
  describe "the connections of the web server" $ do
    it "have ended once the server has" $
      bracket loopback close $ \sock -> do
        port <- portOf sock
        server <- newEmptyMVar
        answering <- newEmptyMVar
        ended <- newEmptyMVar
        let app _ _ = (putMVar answering () >> sleepForever) `finally` ending
            -- the request ends once the server waits for it, or has ended
            -- without
            ending = readMVar server >>= blockedWithin 10 [BlockedOnSTM] >>= putMVar ended
        withAsync (ownedConnections (\settings -> runSettingsSocket settings sock app)) $ \t -> do
          putMVar server (asyncThreadId t)
          manager <- newManager defaultManagerSettings
          withAsync (get' manager port "/") $ \_ -> do
            takeMVar answering
            cancel t
            tryReadMVar ended `shouldReturn` Just (Just (ThreadBlocked BlockedOnSTM))
    -- as over TLS, with a client that has stopped reading: Warp waits to say
    -- goodbye, and then for the client to close
    it "end though what ends them waits for the client, and waits again" $
      bracket loopback close $ \sock -> do
        port <- portOf sock
        answering <- newEmptyMVar
        client <- newEmptyMVar
        let app _ _ = ((putMVar answering () >> sleepForever) `finally` readMVar client) `finally` readMVar client
        withAsync (ownedConnections (\settings -> runSettingsSocket settings sock app)) $ \t ->
          -- a server that does not end by itself is let go for the test to end
          flip finally (putMVar client ()) $ do
            manager <- newManager defaultManagerSettings
            withAsync (get' manager port "/") $ \_ -> do
              takeMVar answering
              timeout 20000000 (cancel t) `shouldReturn` Just ()
    it "are held on the cores in turn" $
      bracket loopback close $ \sock -> do
        port <- portOf sock
        cores <- getNumCapabilities
        ran <- newIORef []
        let app _ respond = do
              on <- threadCapability =<< myThreadId
              modifyIORef' ran (on :)
              respond (responseLBS status200 [] "ok")
        withAsync (ownedConnections (\settings -> runSettingsSocket settings sock app)) $ \_ ->
          -- a manager of its own makes each request on a new connection
          forM_ [0 .. cores] $ \_ -> do
            manager <- newManager defaultManagerSettings
            get' manager port "/" `shouldReturn` (200, "ok")
        -- the core of each thread, and whether it is held there
        reverse <$> readIORef ran `shouldReturn` [(i `mod` cores, True) | i <- [0 .. cores]]
  describe "the protection of a transaction posted" $ do
    let posted query =
          either (Left . describeParamError) (\(PostTxWith _ p) -> Right p)
            . Warpy.parseRequest (postTx @'Btc).request
            $ Warpy.Incoming [] query [] (Just (BL.fromStrict plainTxHex))
        payee = "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2"
        payeeAddr = fromJust (textToAddr payee) :: Address 'Btc
    it "reads protect and exempt" $ do
      posted [] `shouldBe` Right Nothing
      posted [("protect", "false")] `shouldBe` Right Nothing
      posted [("protect", "true")] `shouldBe` Right (Just [])
      posted [("protect", "true"), ("exempt", payee)] `shouldBe` Right (Just [payeeAddr])
    it "refuses exempt without protect=true, in its own words" $ do
      posted [("exempt", payee)] `shouldBe` Left "exempt needs protect=true"
      posted [("protect", "false"), ("exempt", payee)] `shouldBe` Left "exempt needs protect=true"
    it "refuses a protect that is not a boolean, whatever exempt is" $
      posted [("protect", "yes"), ("exempt", payee)]
        `shouldBe` Left "Invalid value for parameter protect: yes"
    -- a post with protect=true reads for each input and address: it is
    -- long, and waits for a slot of admission; one without is short
    it "counts a post as long only with protect=true" $ do
      let asked q = protectAsked defaultRequest {queryString = q}
      asked [("protect", Just "true")] `shouldBe` True
      asked [("protect", Just "true"), ("exempt", Just "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2")] `shouldBe` True
      asked [("protect", Just "false")] `shouldBe` False
      asked [] `shouldBe` False
  describe "a long request answered on the thread of its connection" $ do
    let items n = C.intercalate "," (replicate n "a")
        asked lists q = asksLittle lists defaultRequest {queryString = q}
        named n = ("addresses", Just (items n))
        addresses = [("addresses", heldAddresses)]
    it "names few items" $ do
      asked addresses [named 1] `shouldBe` True
      asked addresses [named heldAddresses, ("limit", Just "0")] `shouldBe` True
      asked addresses [named (heldAddresses + 1)] `shouldBe` False
      asked [] [] `shouldBe` True
    it "names them once" $ do
      asked addresses [named 1, named 1] `shouldBe` False
      asked addresses [("addresses", Nothing)] `shouldBe` False
      asked addresses [] `shouldBe` False
    it "skips nothing" $ do
      asked [] [("offset", Just "5")] `shouldBe` False
      asked addresses [named 1, ("offset", Just "0")] `shouldBe` False
    -- its fields are parameters too, and nothing has read them yet
    it "brings no form" $
      asksLittle [] defaultRequest {requestHeaders = [("Content-Type", "application/x-www-form-urlencoded")]}
        `shouldBe` False
  describe "the body of a transaction posted" $ do
    -- The id is the double SHA-256 of the bytes of plainTxHex, reversed. It
    -- was computed outside this library. The witness is not part of the id,
    -- so both formats of the transaction have this id.
    let txid = "deca6f028918fa8d8c0efc66f2015cd5a2b5d42c8352a7e07468983f988900c9"
        idOf = fmap (txHashToHex . txHash)
        decodeTxBody net body =
          txPosted net
            <$> Warpy.parseRequest postTx.request (Warpy.Incoming [] [] [] (Just (BL.fromStrict body)))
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

-- | Run the body of an answer, as the sender of http2 does.
bodyOf :: Response -> (Builder -> IO ()) -> IO () -> IO ()
bodyOf res write flush = let (_, _, withBody) = responseToStream res in withBody (\b -> b write flush)

-- | A socket that listens on a port of the loopback that the system picks.
loopback :: IO Socket
loopback = do
  s <- socket AF_INET Stream defaultProtocol
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  listen s 8
  return s

portOf :: Socket -> IO Int
portOf s =
  getSocketName s >>= \case
    SockAddrInet port _ -> return (fromIntegral port)
    a -> fail ("not an IPv4 address: " <> show a)

-- | A GET of a path on the loopback, with the status and the body.
get' :: Manager -> Int -> String -> IO (Int, BL.ByteString)
get' manager port path = do
  req <- parseRequest ("http://127.0.0.1:" <> show port <> path)
  r <- httpLbs req manager
  return (statusCode (responseStatus r), responseBody r)

-- | The seconds of a "Slow request" line of the log.
slowSeconds :: T.Text -> Maybe Double
slowSeconds t = case T.breakOn "Slow request, " t of
  (_, r) | not (T.null r) -> readMaybe (T.unpack (T.takeWhile (/= ' ') (T.drop 14 r)))
  _ -> Nothing

-- | The answer of a look, once a thread waits for one of these reasons, or
-- has ended: 'Nothing' if it never does, in ten seconds.
waitsWith :: [BlockReason] -> Async a -> IO b -> IO (Maybe b)
waitsWith reasons t look = blockedWithin 10 reasons (asyncThreadId t) >>= traverse (const look)

-- | Ten seconds for a test that waits on its events in turn: a wait that
-- never ends fails the test, rather than hanging it.
backstop :: IO a -> IO a
backstop act = timeout 10000000 act >>= maybe (fail "No event came for ten seconds") return
