-- |
-- Module      : Haskoin.Store.IntegrationSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Tests of the whole store against regtest chains of Bitcoin Core and Bitcoin
-- Cash Node, with Redis, on the services of "Haskoin.Store.Services".
--
-- The unit tests check pieces against models; these check that the pieces
-- fit: that the store syncs from a real node, that the xpub endpoints find
-- the payments a wallet following the gap would find and no others, and that
-- the web servers of one store answer alike. Each chain gets one node, one
-- Redis and one store. The store is served more than once: the cache of
-- xpubs cannot be turned off, so all answer xpubs from it, and all read
-- the same database and the same pool.
--
-- Every test makes its own xpubs from a fixed seed, sends transactions to
-- chosen derivation paths, mines them, and checks the answers against a
-- ledger that it keeps itself: balance, transactions, unspent outputs, used
-- paths and indices. Then it compares the cached and the plain web server on every xpub and
-- Blockchain.info endpoint, with pages, starting points and filters. The cache
-- is filled in the background, so the comparison is retried for up to 30
-- seconds before it fails.
--
-- Each environment is a Valkey on a Unix socket of its own, and a node
-- with its RPC on a loopback port and its ZeroMQ publisher on a Unix
-- socket. The store follows the node through them, with @--redis-url
-- unix:PATH@, the node's RPC, and its socket of ZeroMQ given
-- ("Haskoin.Store.Integration.Node.followOf"), and reads the node's block
-- files where they are: the node's data directory is in the folder of the
-- environment ("Haskoin.Store.Integration.Node.blocks"). The web servers of
-- the store listen on Unix sockets of their own ('listening'), and the
-- tests reach them there.
--
-- No test is skipped: when the services cannot run, the suite fails
-- ("Haskoin.Store.Services"). Data is kept in a temporary directory under
-- @\/dev\/shm@ (or @$XDG_RUNTIME_DIR@). Set @HASKOIN_TEST_LOG@ to see the
-- log of the store.
module Haskoin.Store.IntegrationSpec
  ( spec,

    -- * For the other specs that run a store against a node
    Server (..),
    arr,
    getJSON,
    listening,
    nodeWeb,
    baseConfig,
    storeConfig,
    testClocks,
    webConfig,
    withTestLog,
  )
where

import Codec.Compression.GZip qualified as GZip
import Codec.Compression.Zstd.Lazy qualified as Zstd
import Control.Concurrent.Async (async, cancel, link, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM (atomically)
import Control.Concurrent.STM qualified as STM
import Control.Exception (handle, throwIO)
import Control.Monad (forM, forM_, forever, replicateM, replicateM_, unless, void, when)
import Data.Aeson (Value (..), eitherDecode, object, toJSON, (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise (decode, encode)
import Data.Foldable (toList)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, nub, sort, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Sequence qualified as Seq
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Data.Time (addDays, defaultTimeLocale, formatTime, getCurrentTime, utctDay)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( Address (..),
    BloomFlags (..),
    KnownNetwork,
    LockTime (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    TokenAmount (..),
    TokenData (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    XPrvKey,
    XPubKey (..),
    addrToText,
    addressToScriptBS,
    blockHashToHex,
    bloomCreate,
    bloomInsert,
    decodeHex,
    deriveXPubKey,
    encodeHex,
    headerHash,
    hexToBlockHash,
    hexToTxHash,
    makeXPrvKey,
    pathIndex,
    prvSubKey,
    pubSubKey,
    sha256,
    textToAddr,
    txHash,
    txHashToHex,
    xPrvWif,
    xPubAddr,
    xPubCompatWitnessAddr,
    xPubExport,
    xPubTaprootAddr,
    xPubWitnessAddr,
  )
import Haskoin qualified as H
import Haskoin.Bitcoind.Endpoint qualified as Bitcoind
import Haskoin.Bitcoind.Rpc (RpcConfig (..))
import Haskoin.Store
  ( DeriveType (..),
    HealthReads (..),
    Store (..),
    StoreClocks (..),
    StoreConfig (..),
    WebConfig (..),
    WebLimits (..),
    XPubSpec (..),
    apiLimits,
    cachePrefix,
    defaultClocks,
    defaultWebLimits,
    runWebSocket,
    withStore,
    xpubGapInit,
  )
import Haskoin.Store.Api qualified as Api
import Haskoin.Store.Api.Addresses qualified as Api
  ( getAddrTokens,
    getAddrsBalance,
    getTokenHolders,
    getTokenTxs,
    getTokenUnspent,
  )
import Haskoin.Store.Api.Binfo qualified as Api (getBinfoRawAddr)
import Haskoin.Store.Api.Blocks qualified as Api (getBlockBest)
import Haskoin.Store.Api.Client qualified as Client
import Haskoin.Store.Api.Errors (ApiError (..))
import Haskoin.Store.Api.Events (noEvents)
import Haskoin.Store.Api.Health qualified as Api (getDbStats, getHealth)
import Haskoin.Store.Api.Transactions qualified as Api (getTx, getTxRaw)
import Haskoin.Store.Api.XPubs qualified as Api (getXPubBalances)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader, readBlockBytes, readUndoData)
import Haskoin.Store.Common (StoreEvent (..))
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    BlocksHealth (..),
    Check (..),
    DatabaseHealth (..),
    DbFamilyStats (..),
    DbStats (..),
    Detail (..),
    Event (..),
    EventCommand (..),
    Except (..),
    Health (..),
    MempoolHealth (..),
    NodeHealth (..),
    RawResult (..),
    TokenBalance (..),
    Transaction (..),
    TxRef (..),
    Unspent (..),
    XPubBal (..),
    following,
    scriptTokens,
  )
import Haskoin.Store.Database.Rocks.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Exception (bracket, finally, onException, tryAny)
import Haskoin.Store.Fleet.Member (memberTip)
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Follow (defaultKeep)
import Haskoin.Store.Integration.Backoff (holdsWithin, pollWithin)
import Haskoin.Store.Integration.Image (testProgram, toolsAttribute, toolsImage)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir, withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..), Logger (..), withLogger)
import Haskoin.Store.Records (loggingTo)
import Haskoin.Store.Services (Backend (..), Valkey (..), backend, withNode, withValkey)
import Haskoin.Store.Startup (redisConnectInfo)
import Haskoin.Store.Web (rawAddrAt)
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.Web.State (maxFormBytes)
import Haskoin.Store.Web.ToNode (sendNode)
import Haskoin.Store.WebCommon
  ( GetAddrTokens (..),
    GetAddrsBalance (..),
    GetBlockBest (..),
    GetDbStats (..),
    GetHealth (..),
    GetTokenHolders (..),
    GetTokenTxs (..),
    GetTokenUnspent (..),
    GetTx (..),
    GetTxRaw (..),
    GetXPubBalances (..),
    LimitsParam (..),
    NoTx (..),
    OffsetParam (..),
  )
import Haskoin.Store.Wire
import Haskoin.Store.XPub.Tree (layerId, treeKey)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Crypto (arbitraryHash160)
import Haskoin.Util.Arbitrary.Keys (arbitraryKeyPair, arbitraryXPubKey)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx, arbitraryTxHash)
import NQE (receive, withSubscription)
import Network.HTTP.Client (Manager, ManagerSettings (..), defaultManagerSettings, newManager)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Client.Internal (socketConnection)
import Network.HTTP.Types (renderSimpleQuery)
import Network.HTTP.Types qualified as HTTP (HeaderName, statusCode)
import Network.Socket qualified as Socket
import Network.Socket.ByteString (recv, sendAll)
import Network.WebSockets qualified as WS
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import System.Log.FastLogger (fromLogStr, toLogStr)
import System.Process (readProcess)
import System.Timeout (timeout)
import Test.Hspec
import Test.QuickCheck (suchThat)
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)
import Testbed.Container
  ( ContainerSpec (..),
    Endpoint (..),
    GroupSpec (..),
    address,
    container,
    containerGroup,
    execWithin,
    socketFolder,
    withGroup,
  )
import Testbed.Container qualified as Container (Address (..))
import Testbed.Container.Flake (realise)
import Warpy.Endpoint qualified as Warpy
import Warpy.Error (Failure (..))
import Warpy.OpenApi (Trial (..), TrialRequest (..), document, trialRequests, trialTarget)
import Warpy.Stream (Stream, Whole)

-- | Each environment, a node, a Redis and a store of its own, is a group at
-- the top of the module, so that haskell-dev (of jprupp/tools) runs each in
-- a process of its own, at the same time as the others (@haskell-dev.toml@); the Nix check runs one process.
-- Their services, processes or containers, have names, ports and a temporary
-- folder of their own, so nothing is shared between them.
spec :: Spec
spec = do
  sequential $
    aroundAll (withEnvAt (Just (30 * 24 * 3600)) H.btcRegTest) $
      describe "Regtest Bitcoin Core with blocks of a month ago" $
        it "keeps what a reorganisation of an old block put back in the mempool" oldBlockTest
  -- Bitcoin Core in two environments, so that its examples run in two
  -- processes; Bitcoin Cash Node, with a third of the examples, in one
  sequential $
    aroundAll (withEnv H.btcRegTest) $
      describe "Regtest Bitcoin Core" (chainSpec BitcoinCore)
  sequential $
    aroundAll (withEnv H.btcRegTest) $
      describe "Regtest Bitcoin Core, the web server and the files" (serverSpec BitcoinCore)
  sequential $
    aroundAll (withEnv H.bchRegTest) $
      describe "Regtest Bitcoin Cash Node" (chainSpec BitcoinCashNode >> serverSpec BitcoinCashNode)

-- | What a store answers of addresses, wallets, transactions and errors,
-- and what it publishes. Each example makes its own wallet and keys, and
-- needs nothing of another.
--
-- An example runs on Bitcoin Core alone unless what it checks is something
-- that differs by chain and that the store has code for: the endpoints
-- against each node's answers, the addresses of an xpub, the client's
-- reading of the JSON of each network, the examples of the reference, the
-- tokens, each chain's multisig, and the words of each node for what it
-- has already, with the longest body of each chain ('publishTest').
-- Spends, pages of the mempool and the refusals of scripts go through the
-- same code on both chains, and run on Bitcoin Core; the refusal of
-- tokens that the node makes is in 'tokenTest'.
chainSpec :: (KnownNetwork n) => NodeKind -> SpecWith (Env n)
chainSpec kind = do
  onCore $ do
    it "sees payments up to exactly the gap, and those the gap reaches later" gapTest
    it "does not see the payment 34 addresses past the last used one" noteTest
  onCore $ do
    it "follows spends and change, confirmed and in the mempool" spendTest
    it "pages mempool transactions of the same second without duplicates" tiesTest
    it "counts every transaction of a multiaddr wallet" multiaddrTest
    it "counts as the answer and the addresses do, not distinct transactions" countsTest
  it "answers the address, block and transaction endpoints like the node" endpointsTest
  when (kind == BitcoinCore) $ do
    it "derives native and nested SegWit addresses and Taproot addresses" segwitTest
    it "refuses the wrong kind of address for an xpub" deriveTest
    it "refuses an xpub with more addresses than the most of the store" tooManyAddressesTest
    it "answers each kind of address of an xpub apart" derivationsApartTest
  when (kind == BitcoinCashNode) $
    it "takes the kind of address of an xpub and ignores it, with one entry in the cache" deriveIgnoredTest
  onCore $ do
    it "refuses unknown parameters and values it cannot read" strictTest
    it "answers an error in JSON, whatever was asked for" errorFormatTest
  it "answers with success what its reference sends when a reader tries an operation" trialsTest
  it "answers the Haskell client of haskoin-core" clientTest
  -- what each node's error code says of what it has already ('nodeSaid'),
  -- and the longest body of each chain
  it "gives what it is posted to its node, and answers what the node said" publishTest
  it "refuses under protect=true a payment that shows a key, and takes it exempt or without protect" protectTest
  onCore $
    it "publishes over the RPC of its node, refuses what the node refuses, and answers 500 without it" askTest
  when (kind == BitcoinCashNode) $
    it "publishes transactions that make and spend tokens" tokenTest
  it "publishes spends of a multisig, signed the old way and with Schnorr signatures" multisigTest
  where
    onCore :: SpecWith (Env n) -> SpecWith (Env n)
    onCore = when (kind == BitcoinCore)

-- | How the web server speaks, what it tells clients, and what the store
-- does with reorganisations, forgotten payments, a fleet and the node's
-- files: in an environment of its own beside 'chainSpec'.
--
-- A test runs on one node kind, unless the store takes another path on
-- the other for it: a payment that the node forgot, which Bitcoin Cash
-- Node does not announce as gone; the node's files, whose format differs
-- (the places of the blocks and the undo records; a reorganisation from
-- them is that of Bitcoin Core, and the reorganisations of
-- "Haskoin.Store.SharedNodeSpec" read Bitcoin Cash Node's); the refusals,
-- whose addresses differ. The rest do not depend on the node.
serverSpec :: (KnownNetwork n) => NodeKind -> SpecWith (Env n)
serverSpec kind = do
  onCore $ do
    it "speaks HTTP as browsers, proxies and long requests need it" httpTest
    it "answers in pieces what the database names, with what it would answer at once" piecesTest
    it "serves HTTPS, and nothing else, when given a certificate" tlsTest
    it "tells each client of the transactions it chose, and takes up where it left" eventsTest
    it "closes a stream of events that it still serves when it stops" stopTest
    it "keeps a stream of events open while it has nothing to tell" quietTest
    it "drops a payment double-spent in a reorganisation, and says that it reorganised meanwhile" reorgTest
  it "lets go of a payment that its node forgot, and has it again once it is posted again" resendTest
  onCore $
    it
      "follows reorganisations of 20 and 55 blocks from the node's files, healthy and answering the new chain at once"
      (\env -> deepReorgTest env 20 >> deepReorgTest env 55)
  when (kind == BitcoinCashNode) $
    it "gives the same answers from every store of a fleet, from one block and one mempool" fleetTest
  it
    "records where the node's files hold each block and its undo data, and serves raw blocks from them"
    blockFilesTest
  it "refuses every request of the corpus as it was recorded" wireTest
  onCore $ do
    it "reports a price service that does not answer, and stays healthy" pricesTest
    it "refuses a list longer than the cap, and caps a page of the mempool" capsTest
    it "answers the largest requests that the production servers see" productionTest
    it "lists no transaction of a history whose days are outside the chain" historyRangeTest
  where
    onCore :: SpecWith (Env n) -> SpecWith (Env n)
    onCore = when (kind == BitcoinCore)

-------------------------------------------------------------------------------
-- Environment
-------------------------------------------------------------------------------

-- | A node, a store syncing from it with a Redis cache, and three web
-- servers of the store: cached and plain.
data Env (n :: Net) = Env
  { kind :: !NodeKind,
    node :: !Node,
    net :: !(Network n),
    store :: !(Store n),
    -- | the first web server
    cached :: !Server,
    -- | the second web server of the same store, which answers xpubs from
    -- the same cache
    plain :: !Server,
    -- | address of the wallet of the node, to mine to
    miner :: !Text,
    -- | connection to Redis, to look at the keys
    redis :: !Redis.Connection,
    -- | the same for a store that is a member of a fleet
    memberIn :: FilePath -> StoreConfig n,
    -- | the last lines of the log of the store ('withTestLog')
    logTail :: IO [String],
    -- | the refusals of the web servers, recorded and compared with
    -- @test\/data\/wire@ ("Haskoin.Store.Wire")
    wire :: !Wire
  }

-- | Initial gap and gap of the store under test, the defaults: the first
-- is fixed ('xpubGapInit').
initGap, gap :: Word32
initGap = xpubGapInit
gap = 32

-- | The most addresses of an xpub of the store under test: small, so that
-- a wallet of one transaction passes it ('tooManyAddressesTest'), and far
-- above the wallets of the other tests.
mostAddresses :: Word32
mostAddresses = 1000

withEnv :: (KnownNetwork n) => Network n -> (Env n -> IO ()) -> IO ()
withEnv = withEnvAt Nothing

-- | The same, with the first blocks made a number of seconds in the past:
-- the node's clock is set back for them with @setmocktime@, and left so.
withEnvAt :: (KnownNetwork n) => Maybe Int -> Network n -> (Env n -> IO ()) -> IO ()
withEnvAt ago net go = do
  -- the node of the chain of the network
  let kind = H.onChain net BitcoinCore BitcoinCashNode
  -- Valkey and the node of the test, on the services of the suite
  -- ("Haskoin.Store.Services"): tests that run at once each have their own
  withValkey $ \valkey -> withNode kind [] $ \node -> do
    let redisURL = valkey.url
    waitRpc node
    -- before the wallet is made: a wallet does not look at blocks older
    -- than itself
    forM_ ago $ \secs -> do
      now <- round <$> getPOSIXTime
      void $ rpc node "setmocktime" [Number (fromIntegral (now - secs :: Int))]
    ensureWallet node
    miner <- getNewAddress node
    -- enough mature coinbases for the wallet to fund every test without
    -- long chains of unconfirmed change
    void $ generateTo node 150 miner
    withRamDir $ \dir -> withTestLog $ \logger logTail -> do
      let cfg = storeConfig net logger dir redisURL node
      withStore cfg $ \store -> do
        listening $ \(cachedSock, cachedServer) -> listening $ \(plainSock, plainServer) -> do
          wire <- newWire
          let web s = runWebRecorded wire (nodeWeb node (webConfig logger s))
          conn <- Redis.checkedConnect (either error id (redisConnectInfo redisURL))
          withAsync (web store cachedSock) $ \a1 ->
            -- a second server of the same store: the cache cannot be
            -- turned off, so both answer xpubs from it
            withAsync (web store plainSock) $ \a2 -> do
              link a1
              link a2
              let env =
                    Env
                      { kind = kind,
                        node = node,
                        net = net,
                        store = store,
                        cached = cachedServer,
                        plain = plainServer,
                        miner = miner,
                        redis = conn,
                        memberIn = \d -> storeConfig net logger d redisURL node,
                        logTail,
                        wire
                      }
              waitSynced env
              go env

-- | Print what the node and the store say of their sync, and the last lines
-- of the log of the store, to the standard error: for a store that did not
-- sync in time. The node gives its chain; the store gives its health, which
-- has its blocks, the node's headers and its link to the node; and the log
-- of its follower says which blocks it took and which it had to give back.
syncDiagnostics :: Env n -> IO ()
syncDiagnostics env = do
  say "--- the store did not sync: what the node and the store say"
  report "the node's chain" (rpc env.node "getblockchaininfo" [])
  report "the store's health" (snd <$> getJSON env.plain "/health")
  recent <- env.logTail
  say ("--- the last " <> show (length recent) <> " lines of the log of the store")
  mapM_ say recent
  say "--- end of the diagnostics"
  where
    say = hPutStrLn stderr
    report what get =
      tryAny get >>= \case
        Right v -> say (what <> ": " <> T.unpack (T.decodeUtf8Lenient (BL.toStrict (Aeson.encode v))))
        Left e -> say (what <> ": could not be read: " <> show e)

-- | A logger that prints the log of the store if @HASKOIN_TEST_LOG@ is set,
-- and discards it otherwise. Each line starts with the time it was logged
-- at, as seconds of the hour to the millisecond: what several stores do at
-- once can only be put in order, and a wait told from a hang, by the time.
withTestLogger :: (Logger -> IO a) -> IO a
withTestLogger f = withTestLog (\logger _ -> f logger)

-- | 'withTestLogger' that also keeps the last 'tailLines' lines of the log,
-- at the level of debugging whether it prints them or not, and gives them
-- to the action: what a test prints when the store does something it should
-- not, such as stop syncing, which happens too seldom to be run again with
-- the log on ('syncDiagnostics').
--
-- It keeps as many lines again of those above the level of debugging, and
-- gives them first: a store that is stuck goes on writing a line of
-- debugging for each answer and each wait for events, which pushes what
-- made it stuck out of the last lines.
withTestLog :: (Logger -> IO [String] -> IO a) -> IO a
withTestLog f = do
  kept <- newIORef Seq.empty
  said <- newIORef Seq.empty
  let remember ref line = atomicModifyIORef' ref $ \q -> (Seq.drop (Seq.length q + 1 - tailLines) (q Seq.|> line), ())
      keep line = do
        remember kept line
        unless ("[Debug" `isInfixOf` line) (remember said line)
      recent = do
        above <- toList <$> readIORef said
        every <- toList <$> readIORef kept
        return (["--- above the level of debugging"] <> above <> ["--- at every level"] <> every)
      recording printed =
        Logger
          { level = LevelDebug,
            source = "",
            priorities = False,
            push = \line -> do
              time <- stamp
              let stamped = time <> line
              keep (T.unpack (T.decodeUtf8Lenient (fromLogStr stamped)))
              printed stamped
          }
  lookupEnv "HASKOIN_TEST_LOG" >>= \case
    Just v | v `notElem` ["", "0"] -> withLogger LevelDebug $ \l -> f (recording l.push) recent
    _ -> f (recording (\_ -> return ())) recent
  where
    stamp = do
      now <- getPOSIXTime
      let (seconds, millis) = (floor (now * 1000) `mod` 3600000 :: Int) `divMod` 1000
          padded = replicate (3 - length (show millis)) '0' <> show millis
      return (toLogStr (show seconds <> "." <> padded <> " "))

-- | How many of the last lines of the log of a store a test keeps.
tailLines :: Int
tailLines = 400

-- | A store that follows a node of the tests, by its RPC and its ZeroMQ
-- socket, and reads the node's block files where they are, with the
-- default gaps, caching every used xpub, with small RocksDB buffers and
-- caches.
storeConfig :: Network n -> Logger -> FilePath -> String -> Node -> StoreConfig n
storeConfig net logger dir redisURL node =
  (baseConfig net logger dir redisURL)
    { follow = Just (followOf node)
    }

-- | What a store's configuration has in common in every test: a store with
-- no node to follow.
baseConfig :: Network n -> Logger -> FilePath -> String -> StoreConfig n
baseConfig net logger dir redisURL =
  StoreConfig
    { db = dir,
      folder = dir,
      keep = defaultKeep,
      net = net,
      redis = Just redisURL,
      gap = gap,
      maxAddresses = mostAddresses,
      xpubCache = True,
      follow = Nothing,
      -- the clocks of a store whose node holds a handful of transactions:
      -- a lease of five seconds (the member renews it every two). A store
      -- then does what it does in production, sooner, and a test waits
      -- less for it
      clocks = testClocks,
      stats = Nothing,
      blockCache = Just (16 * 1024 * 1024),
      logger = logger
    }

-- | The clocks of the stores of the tests ('storeConfig').
testClocks :: StoreClocks
testClocks = defaultClocks {lease = 5000}

webConfig :: Logger -> Store n -> WebConfig n
webConfig logger store =
  WebConfig
    { -- not used: each server of the tests is given its Unix socket
      -- ('listening')
      host = "localhost",
      port = 0,
      store = store,
      maxLaggingBlocks = 100,
      limits = defaultWebLimits,
      version = "test",
      stats = Nothing,
      -- a name that never resolves (RFC 2606): nothing is asked of a
      -- port, and the store does without its prices
      tickerURL = "http://ticker.invalid/",
      priceHistoryURL = "http://ticker.invalid/",
      noBlockchainInfo = False,
      accessLog = False,
      nodeRpc = Nothing,
      tls = Nothing,
      idleTimeout = 30,
      logger = logger,
      wrapReads = return
    }

-- | A web server that publishes through the RPC of the node of the tests,
-- as the program's does with @--node-rpc@.
nodeWeb :: Node -> WebConfig n -> WebConfig n
nodeWeb node c = c {nodeRpc = Just node.rpcConfig}

-- | A web server of the tests, on a Unix socket of its own: the URL that the
-- requests name, whose host is never looked up, the socket, and an HTTP
-- client whose every connection goes to the socket.
data Server = Server
  { url :: !String,
    socket :: !FilePath,
    manager :: !Manager
  }

-- | A request to a server, through its socket, that takes every status for
-- an answer: the request of the URL and the path, changed by the function
-- given.
send :: Server -> String -> (HTTP.Request -> HTTP.Request) -> IO (HTTP.Response BL.ByteString)
send server path change = do
  req <- HTTP.parseUrlThrow (server.url <> path)
  HTTP.httpLbs (change req) {HTTP.checkResponse = \_ _ -> return ()} server.manager

-- | A GET.
fetch :: Server -> String -> IO (HTTP.Response BL.ByteString)
fetch server path = send server path id

-- | A POST of a body of the given type.
post :: Server -> String -> C8.ByteString -> C8.ByteString -> IO (HTTP.Response BL.ByteString)
post server path kind payload = send server path $ \r ->
  r
    { HTTP.method = "POST",
      HTTP.requestBody = HTTP.RequestBodyBS payload,
      HTTP.requestHeaders = ("Content-Type", kind) : HTTP.requestHeaders r
    }

-- | A request of a method other than GET and POST, with no body.
withMethod :: C8.ByteString -> Server -> String -> IO (HTTP.Response BL.ByteString)
withMethod method server path = send server path $ \r -> r {HTTP.method = method}

-- | The status code of an answer.
statusOf :: HTTP.Response a -> Int
statusOf = HTTP.statusCode . HTTP.responseStatus

-- | A header of an answer: empty if it has none.
headerOf :: HTTP.HeaderName -> HTTP.Response a -> C8.ByteString
headerOf name r = fromMaybe "" (lookup name (HTTP.responseHeaders r))

-- | A socket that listens on a Unix socket in a folder of its own, and the
-- server that it is to a client. Tests that run at once never meet, and no
-- port of the machine is taken.
listening :: ((Socket.Socket, Server) -> IO a) -> IO a
listening f = withRamDir $ \dir -> do
  let path = dir <> "/web.sock"
  manager <- newManager (unixSocketManager path)
  bracket (Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol) Socket.close $ \s -> do
    Socket.bind s (Socket.SockAddrUnix path)
    Socket.listen s 128
    f (s, Server {url = "http://localhost", socket = path, manager})

-- | Settings of an HTTP client whose every connection goes to a Unix
-- socket, whatever host and port the URL names: for a client of a web
-- server that listens on one (@--socket@), as the tests reach the store.
unixSocketManager :: FilePath -> ManagerSettings
unixSocketManager path =
  defaultManagerSettings
    { managerRawConnection = return $ \_ _ _ -> do
        s <- Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol
        Socket.connect s (Socket.SockAddrUnix path) `onException` Socket.close s
        socketConnection s 8192
    }

-------------------------------------------------------------------------------
-- Talking to the store
-------------------------------------------------------------------------------

-- | Status and JSON body of a request. A body that is not JSON, as the
-- plain-text Blockchain.info queries give, is returned as a string.
getJSON :: Server -> String -> IO (Int, Value)
getJSON server path = do
  r <- fetch server path
  return (statusOf r, body (HTTP.responseBody r))

-- | Like 'getJSON', posting a form.
postForm :: Server -> String -> [(C8.ByteString, Text)] -> IO (Int, Value)
postForm server path params = do
  r <-
    post
      server
      path
      "application/x-www-form-urlencoded"
      (renderSimpleQuery False [(k, T.encodeUtf8 v) | (k, v) <- params])
  return (statusOf r, body (HTTP.responseBody r))

body :: BL.ByteString -> Value
body b = either (const (String (T.decodeUtf8Lenient (BL.toStrict b)))) id (eitherDecode b)

-- | A GET that offers the codings given in @Accept-Encoding@ (an empty
-- value sends no header), and the answer as it came: its
-- @Content-Encoding@, its @Content-Length@ and its bytes, not
-- decompressed.
askEncoded :: Server -> String -> [B.ByteString] -> IO (Maybe B.ByteString, Maybe B.ByteString, BL.ByteString)
askEncoded server path offered = do
  req <- HTTP.parseRequest (server.url <> path)
  let asked = req {HTTP.requestHeaders = [("Accept-Encoding", o) | o <- offered], HTTP.decompress = const False}
  r <- HTTP.httpLbs asked server.manager
  let hs = HTTP.responseHeaders r
  return (lookup "Content-Encoding" hs, lookup "Content-Length" hs, HTTP.responseBody r)

-- | Body of a successful request to the second web server.
plainJSON :: Env n -> String -> IO Value
plainJSON env path = do
  (code, v) <- getJSON env.plain path
  unless (code == 200) $
    expectationFailure ("GET " <> path <> " answered " <> show code <> ": " <> show v)
  return v

-- | Check that both web servers answer every request in the same way, and
-- successfully. The cache is updated in the background, so try for up to 30
-- seconds.
sameAnswers :: Env n -> [String] -> IO ()
sameAnswers env paths = forM_ paths $ \p -> do
  let both = (,) <$> getJSON env.cached p <*> getJSON env.plain p
      alike (a, b) = a == b && fst a == 200
  pollWithin 30 (\ab -> if alike ab then Just () else Nothing) both >>= \case
    Just () -> return ()
    Nothing -> do
      (a, b) <- both
      unless (alike (a, b)) . expectationFailure $
        "GET "
          <> p
          <> "\nstatus of the cached and the plain web server: "
          <> show (fst a, fst b)
          <> "\nfirst difference: "
          <> difference "" (snd a) (snd b)

-- | Where two JSON values first differ, with the two values there.
difference :: String -> Value -> Value -> String
difference at' (Object x) (Object y)
  | KeyMap.keys x /= KeyMap.keys y = at' <> ": keys " <> show (KeyMap.keys x) <> " and " <> show (KeyMap.keys y)
  | otherwise =
      case [ difference (at' <> "." <> show k) v w
           | (k, v) <- KeyMap.toList x,
             Just w <- [KeyMap.lookup k y],
             v /= w
           ] of
        d : _ -> d
        [] -> at' <> ": none"
difference at' (Array x) (Array y)
  | length x /= length y = at' <> ": " <> show (length x) <> " and " <> show (length y) <> " elements"
  | otherwise =
      case [ difference (at' <> "[" <> show i <> "]") v w
           | (i, v, w) <- zip3 [0 :: Int ..] (toList x) (toList y),
             v /= w
           ] of
        d : _ -> d
        [] -> at' <> ": none"
difference at' x y = at' <> ": " <> take 1000 (show x) <> " and " <> take 1000 (show y)

-- | Wait until the store has the best block of the node and every
-- transaction of its mempool, for up to 60 seconds.
waitSynced :: Env n -> IO ()
waitSynced env = do
  synced <- holdsWithin 60 $ do
    best <- bestBlockHash env.node
    pool <- rawMempool env.node
    r <- tryAny $ do
      (_, b) <- getJSON env.plain "/block/best?notx=true"
      (_, m) <- getJSON env.plain "/mempool"
      let ours = [t | String t <- arr m]
      return (textField "hash" b == Just best && all (`elem` ours) pool)
    return (either (const False) id r)
  unless synced $ do
    best <- bestBlockHash env.node
    pool <- rawMempool env.node
    (_, b) <- getJSON env.plain "/block/best?notx=true"
    (_, m) <- getJSON env.plain "/mempool"
    let ours = [t | String t <- arr m]
    syncDiagnostics env
    expectationFailure $
      "The store did not sync to block "
        <> T.unpack best
        <> "; its best block is "
        <> show (textField "hash" b)
        <> " and it lacks these transactions of the mempool of the node: "
        <> show (filter (`notElem` ours) pool)

-- | Mine blocks and wait for the store to have them.
mine :: Env n -> Int -> IO [Text]
mine env n = do
  hs <- generateTo env.node n env.miner
  waitSynced env
  return hs

-------------------------------------------------------------------------------
-- Test wallets
-------------------------------------------------------------------------------

-- | An xpub of a test, with the key to spend from it.
data XPub = XPub
  { prv :: !XPrvKey,
    spec :: !XPubSpec,
    -- | serialized xpub
    text :: !String,
    -- | derivation path of the first addresses of each chain, by output script
    scripts :: !(Map.Map Text [Word32])
  }

-- | Xpub from a seed, different for each chain.
newXPub :: Env n -> String -> DeriveType -> XPub
newXPub env seed deriv =
  XPub
    { prv = prv,
      spec = xspec,
      text = T.unpack (xPubExport env.net pub),
      scripts =
        Map.fromList
          [ (encodeHex (scriptAt x [m, i]), [m, i])
          | m <- [0, 1],
            i <- [0 .. 120]
          ]
    }
  where
    prv = either error id (makeXPrvKey (C8.pack ("haskoin-store integration " <> show env.kind <> " " <> seed)))
    pub = deriveXPubKey prv
    xspec = XPubSpec {key = pub, deriv = deriv}
    x = XPub {prv = prv, spec = xspec, text = "", scripts = Map.empty}

-- | Output script at a derivation path, computed with haskoin-core, not the
-- store. It is the same on every network: Bitcoin has every kind of address.
scriptAt :: XPub -> [Word32] -> B.ByteString
scriptAt x [m, i] = fromMaybe (error "No script for address") (addressToScriptBS (f (child (child x.spec.key m) i)))
  where
    child k n = either error id (pubSubKey k (fromMaybe (error "Hardened index") (pathIndex n)))
    f :: XPubKey -> Address 'Btc
    f = case x.spec.deriv of
      DeriveNormal -> xPubAddr
      DeriveP2SH -> xPubCompatWitnessAddr
      DeriveP2WPKH -> xPubWitnessAddr
      DeriveP2TR -> either error id . xPubTaprootAddr
scriptAt _ p = error ("Bad path: " <> show p)

-- | Address at a derivation path, on the network that reads it: the one of
-- the script of 'scriptAt'. A network without SegWit has no address for a
-- SegWit script.
addrOf :: (KnownNetwork n) => XPub -> [Word32] -> Address n
addrOf x p = either (\e -> error ("Cannot encode address: " <> e)) id (H.scriptToAddressBS (scriptAt x p))

addrText :: (KnownNetwork n) => Env n -> Address n -> Text
addrText _ = addrToText

-- | Address at a path of an xpub, as text.
at :: (KnownNetwork n) => Env n -> XPub -> [Word32] -> Text
at env x = addrText env . addrOf x

scriptHex :: Address n -> Text
scriptHex a =
  encodeHex (fromMaybe (error "No script for address") (addressToScriptBS a))

-- | Private key of the address at a path, as WIF.
wifOf :: Env n -> XPub -> [Word32] -> Text
wifOf env x [m, i] = xPrvWif env.net (child (child x.prv m) i)
  where
    child k n = either error id (prvSubKey k (fromMaybe (error "Hardened index") (pathIndex n)))
wifOf _ _ p = error ("Bad path: " <> show p)

-- | Parameter that selects the derivation of an xpub.
deriveParam :: XPub -> String
deriveParam x = case x.spec.deriv of
  DeriveNormal -> "legacy"
  DeriveP2SH -> "compat"
  DeriveP2WPKH -> "segwit"
  DeriveP2TR -> "taproot"

-------------------------------------------------------------------------------
-- Ledger: what the test expects the store to know
-------------------------------------------------------------------------------

-- | Output paid to an address of an xpub.
data Coin = Coin
  { txid :: !Text,
    vout :: !Int,
    path :: ![Word32],
    value :: !Word64
  }
  deriving (Eq, Show)

-- | The outputs paid to an xpub, which of them are spent and by what, and
-- which transactions touch which paths.
data Ledger = Ledger
  { coins :: ![Coin],
    spent :: ![((Text, Int), Text)],
    touched :: ![(Text, [Word32])]
  }

newLedger :: IO (IORef Ledger)
newLedger = newIORef (Ledger [] [] [])

-- | Add a transaction to the ledger of an xpub, reading it from the node.
record :: Env n -> XPub -> IORef Ledger -> Text -> IO ()
record env x ref txid = do
  tx <- getRawTx env.node txid
  let ins =
        [ (t, fromIntegral (sats' n))
        | i <- arr ((tx ! "vin")),
          Just t <- [textField "txid" i],
          Just n <- [field "vout" i]
        ]
      outs =
        [ (fromIntegral (sats' n), h, sats v)
        | o <- arr ((tx ! "vout")),
          Just n <- [field "n" o],
          Just v <- [field "value" o],
          Just h <- [textField "hex" =<< field "scriptPubKey" o]
        ]
  modifyIORef' ref $ \l ->
    let mine' = [c | c <- l.coins, (c.txid, c.vout) `elem` ins]
        new =
          [ Coin {txid = txid, vout = n, path = p, value = v}
          | (n, h, v) <- outs,
            Just p <- [Map.lookup h x.scripts]
          ]
     in Ledger
          { coins = l.coins <> new,
            spent = l.spent <> [((c.txid, c.vout), txid) | c <- mine'],
            touched =
              l.touched
                <> nub ([(txid, c.path) | c <- mine'] <> [(txid, c.path) | c <- new])
          }
  where
    -- integer JSON numbers
    sats' (Number n) = round n :: Integer
    sats' v = error ("Not a number: " <> show v)

-- | Unspent output at a path.
coinAt :: Ledger -> [Word32] -> Coin
coinAt l p =
  case [c | c <- l.coins, c.path == p, (c.txid, c.vout) `notElem` map fst l.spent] of
    c : _ -> c
    [] -> error ("No unspent output at " <> show p)

-- | Last used index that a wallet following the gap reaches from the used
-- indices of a chain, starting from those in the first @start@ addresses, or
-- -1 if it reaches none.
reach :: Word32 -> [Int] -> Int
reach start used = go first
  where
    first = maximum ((-1) : filter (< fromIntegral start) used)
    go l = case filter (\u -> u > l && u <= l + fromIntegral gap) used of
      [] -> l
      us -> go (maximum us)

-- | What the store should answer for an xpub.
data Expect = Expect
  { balance :: !Word64,
    txids :: ![Text],
    utxos :: ![(Text, Int)],
    used :: ![[Word32]],
    external :: !Int,
    change :: !Int
  }
  deriving (Eq, Show)

expect :: Ledger -> Expect
expect l =
  Expect
    { balance = sum [c.value | c <- live],
      txids = sort (nub [t | (t, p) <- l.touched, p `elem` visible]),
      utxos = sort [(c.txid, c.vout) | c <- live],
      used = sort visible,
      external = maximum (0 : [fromIntegral i | [0, i] <- visible]),
      change = maximum (0 : [fromIntegral i | [1, i] <- visible])
    }
  where
    paths = nub (map snd l.touched)
    ext = [fromIntegral i | [0, i] <- paths]
    chg = [fromIntegral i | [1, i] <- paths]
    lastExt = reach initGap ext
    lastChg = reach 0 chg
    visible
      | lastExt < 0 = []
      | otherwise =
          [ p
          | p@[m, i] <- paths,
            fromIntegral i <= if m == 0 then lastExt else lastChg
          ]
    live =
      [ c
      | c <- l.coins,
        c.path `elem` visible,
        (c.txid, c.vout) `notElem` map fst l.spent
      ]

-------------------------------------------------------------------------------
-- Checks
-------------------------------------------------------------------------------

-- | Check what the store says about an xpub against the ledger, then that
-- the cache says the same on every endpoint, and that the xpub is cached.
checkXPub :: Env n -> XPub -> IORef Ledger -> IO ()
checkXPub env x ref = do
  e <- expect <$> readIORef ref
  let b = "/xpub/" <> x.text
      q = "?derive=" <> deriveParam x
  summary <- plainJSON env (b <> q)
  let bal = (summary ! "balance")
      idx = (summary ! "indices")
  (num "confirmed" bal + num "unconfirmed" bal) `shouldBe` e.balance
  num "utxo" bal `shouldBe` fromIntegral (length e.utxos)
  num "external" idx `shouldBe` fromIntegral e.external
  num "change" idx `shouldBe` fromIntegral e.change
  txs <- arr <$> plainJSON env (b <> "/transactions" <> q)
  let ts = mapMaybe (textField "txid") txs
  ts `shouldBe` nub ts
  sort ts `shouldBe` e.txids
  newestFirst (map blockOf txs)
  us <- arr <$> plainJSON env (b <> "/unspent" <> q)
  sort
    [ (t, fromIntegral (num "index" u'))
    | u <- us,
      Just u' <- [field "unspent" u],
      Just t <- [textField "txid" u']
    ]
    `shouldBe` e.utxos
  bs <- arr <$> plainJSON env (b <> "/balances" <> q)
  sort
    [ p
    | xb <- bs,
      Just bb <- [field "balance" xb],
      num "txs" bb > 0,
      Just (Array p') <- [field "path" xb],
      let p = map (fromIntegral . numV) (toList p')
    ]
    `shouldBe` e.used
  let heights = nub [show h | BlockRef h _ <- map blockOf txs]
  unless (null e.used) $ do
    _ <- getJSON env.cached (b <> "/balances" <> q)
    waitCached env x
  sameAnswers env (xpubPaths x ts heights)

-- | Requests about an xpub to compare between the servers. The balances come
-- first, as they are what puts an xpub in the cache.
xpubPaths :: XPub -> [Text] -> [String] -> [String]
xpubPaths x ts heights =
  [ b <> "/balances" <> q,
    b <> q,
    t,
    t <> "&limit=1",
    t <> "&limit=2&offset=1",
    t <> "&limit=3&offset=2",
    b <> "/transactions/full" <> q <> "&limit=4",
    u,
    u <> "&limit=1",
    u <> "&limit=2&offset=1"
  ]
    <> concat
      [ [ t <> "&height=" <> s <> "&limit=2",
          t <> "&height=" <> s <> "&limit=2&offset=1",
          u <> "&height=" <> s <> "&limit=2"
        ]
      | s <- map T.unpack ts <> heights
      ]
    <> binfo
  where
    b = "/xpub/" <> x.text
    q = "?derive=" <> deriveParam x
    t = b <> "/transactions" <> q
    u = b <> "/unspent" <> q
    -- Blockchain.info names three kinds in its parameters, and no Taproot:
    -- a Taproot key is asked for only where the store added @derive@
    active = case x.spec.deriv of
      DeriveNormal -> Just "active="
      DeriveP2SH -> Just "activeP2SH="
      DeriveP2WPKH -> Just "activeBech32="
      DeriveP2TR -> Nothing
    binfo =
      concat
        [ [ m,
            m <> "&n=1",
            m <> "&n=2&offset=1",
            m <> "&filter=2",
            m <> "&filter=5",
            m <> "&filter=7",
            "/blockchain/unspent?" <> a <> x.text,
            "/blockchain/balance?" <> a <> x.text
          ]
        | Just a <- [active],
          let m = "/blockchain/multiaddr?" <> a <> x.text
        ]
        <> [ "/blockchain/rawaddr/" <> x.text <> "?derive=" <> deriveParam x,
             "/blockchain/rawaddr/" <> x.text <> "?derive=" <> deriveParam x <> "&limit=2&offset=1",
             "/blockchain/xpub/" <> x.text <> "?derive=" <> deriveParam x
           ]

-- | Block of a transaction or unspent output in a JSON answer.
blockOf :: Value -> BlockRef
blockOf v = case field "block" v of
  Just b
    | Just m <- field "mempool" b -> MemRef (fromIntegral (numV m))
    | Just h <- field "height" b,
      Just p <- field "position" b ->
        BlockRef (fromIntegral (numV h)) (fromIntegral (numV p))
  _ -> error ("No block in " <> show v)

-- | Check that blocks come newest first: the mempool, then by height and
-- position.
newestFirst :: [BlockRef] -> IO ()
newestFirst bs = bs `shouldBe` sortOn Down bs

-- | Field of a JSON object, or null.
(!) :: Value -> Text -> Value
v ! k = fromMaybe Null (field k v)

arr :: Value -> [Value]
arr (Array a) = toList a
arr v = error ("Not an array: " <> take 500 (show v))

numV :: Value -> Integer
numV (Number n) = round n
numV v = error ("Not a number: " <> show v)

num :: Text -> Value -> Word64
num k v = maybe (error ("No " <> T.unpack k <> " in " <> take 500 (show v))) (fromIntegral . numV) (field k v)

-- | Send from the wallet of the node to paths of an xpub, in one
-- transaction, and record it.
pay :: (KnownNetwork n) => Env n -> XPub -> IORef Ledger -> [([Word32], Word64)] -> IO Text
pay env x ref outs = do
  txid <- sendMany env.node [(at env x p, v) | (p, v) <- outs]
  record env x ref txid
  return txid

-- | Spend outputs of an xpub, signing with its keys, and record it.
spend :: Env n -> XPub -> IORef Ledger -> [Coin] -> [(Text, Word64)] -> IO Text
spend env x ref cs' outs = do
  let ins = [object ["txid" .= c.txid, "vout" .= c.vout] | c <- cs']
      prevs =
        [ object
            [ "txid" .= c.txid,
              "vout" .= c.vout,
              "scriptPubKey" .= encodeHex (scriptAt x c.path),
              "amount" .= btc c.value
            ]
        | c <- cs'
        ]
      wifs = nub [wifOf env x c.path | c <- cs']
  txid <- signAndSend env ins outs wifs prevs
  record env x ref txid
  return txid

-- | Create, sign with keys and send a transaction. Returns its hash.
signAndSend :: Env n -> [Value] -> [(Text, Word64)] -> [Text] -> [Value] -> IO Text
signAndSend env ins outs wifs prevs = do
  raw <- rpc env.node "createrawtransaction" [toJSON ins, object [Key.fromText a .= btc v | (a, v) <- outs]]
  reply <- rpc env.node "signrawtransactionwithkey" [raw, toJSON wifs, toJSON prevs]
  unless (field "complete" reply == Just (Bool True)) $
    expectationFailure ("Could not sign: " <> show reply)
  hex <- maybe (fail "No hex") return (field "hex" reply)
  rpc env.node "sendrawtransaction" [hex] >>= \case
    String t -> return t
    v -> fail ("Unexpected answer to sendrawtransaction: " <> show v)

-------------------------------------------------------------------------------
-- Tests
-------------------------------------------------------------------------------

-- | Payments at the edge of the gap. Index 37 is 32 past index 5, the last
-- used one before it, so it is seen; index 70 is 33 past index 37, so it is
-- not. Then a payment to index 69, 32 past index 37, makes index 70 be seen
-- too: the payment is in the mempool, past the addresses of the entry of the
-- cache, so the store derives and reads further for that request.
gapTest :: (KnownNetwork n) => Env n -> IO ()
gapTest env = do
  let x = newXPub env "gap" DeriveNormal
  ref <- newLedger
  void $
    pay env x ref $
      [([0, 0], 100000), ([0, 1], 200000), ([0, 2], 300000), ([0, 5], 400000)]
        <> [([0, 37], 500000), ([0, 70], 600000)]
  void $ mine env 1
  e1 <- expect <$> readIORef ref
  e1.used `shouldBe` [[0, 0], [0, 1], [0, 2], [0, 5], [0, 37]]
  e1.balance `shouldBe` 1500000
  checkXPub env x ref
  void $ pay env x ref [([0, 69], 700000)]
  waitSynced env
  e2 <- expect <$> readIORef ref
  e2.used `shouldBe` [[0, 0], [0, 1], [0, 2], [0, 5], [0, 37], [0, 69], [0, 70]]
  checkXPub env x ref
  void $ mine env 1
  checkXPub env x ref

-- | The wallet of the Blockchain.com comparison: receive indices 0 to 35
-- used, and a payment to index 69, 34 past index 35. With a gap of 32 it is
-- not seen, as Blockchain.com does not see it.
noteTest :: (KnownNetwork n) => Env n -> IO ()
noteTest env = do
  let x = newXPub env "blockchain.com" DeriveNormal
  ref <- newLedger
  void $ pay env x ref $ [([0, i], 10000 + fromIntegral i) | i <- [0 .. 35]] <> [([0, 69], 280348)]
  void $ mine env 1
  e <- expect <$> readIORef ref
  e.external `shouldBe` 35
  e.balance `shouldBe` sum [10000 + i | i <- [0 .. 35]]
  checkXPub env x ref
  ma <- plainJSON env ("/blockchain/multiaddr?active=" <> x.text)
  let w = (ma ! "wallet")
  num "final_balance" w `shouldBe` e.balance
  num "n_tx" w `shouldBe` 1
  case arr ((ma ! "addresses")) of
    [a] -> do
      num "account_index" a `shouldBe` 36
      num "change_index" a `shouldBe` 0
      -- one transaction pays the 36 addresses: an xpub's count is the sum
      -- of its addresses' counts
      num "n_tx" a `shouldBe` 36
    as -> expectationFailure ("Expected one xpub, got " <> show as)
  -- the raw address counts the 36 addresses of the xpub too
  rp <- plainJSON env ("/blockchain/rawaddr/" <> x.text)
  num "n_tx" rp `shouldBe` 36

-- | Spends from two addresses of an xpub at once, with change, then a spend
-- of the change while it is still in the mempool.
spendTest :: (KnownNetwork n) => Env n -> IO ()
spendTest env = do
  let x = newXPub env "spend" DeriveNormal
  ref <- newLedger
  void $ pay env x ref [([0, 0], 1000000), ([0, 1], 2000000)]
  void $ mine env 1
  checkXPub env x ref
  out1 <- getNewAddress env.node
  l1 <- readIORef ref
  void $
    spend env x ref [coinAt l1 [0, 0], coinAt l1 [0, 1]] $
      [(out1, 1500000), (at env x [1, 0], 1490000)]
  waitSynced env
  checkXPub env x ref
  out2 <- getNewAddress env.node
  l2 <- readIORef ref
  void $ spend env x ref [coinAt l2 [1, 0]] [(out2, 500000), (at env x [1, 1], 980000)]
  waitSynced env
  e <- expect <$> readIORef ref
  e.balance `shouldBe` 980000
  e.change `shouldBe` 1
  checkXPub env x ref
  void $ mine env 1
  checkXPub env x ref

-- | The counts of a wallet of an xpub and an address with more
-- transactions than a page: one payment to two addresses of the xpub, one
-- to an address of the xpub and the loose address, and a spend of the first,
-- with change. @n_tx@ and @n_tx_filtered@ of the wallet are the number of
-- transactions in the answer, and those of an address of the wallet are the
-- sums of its addresses' counts: a transaction that touches several
-- addresses counts once for each.
countsTest :: (KnownNetwork n) => Env n -> IO ()
countsTest env = do
  let x = newXPub env "counts" DeriveNormal
      xq = newXPub env "counts loose address" DeriveNormal
      q = at env xq [0, 0]
  ref <- newLedger
  void $ pay env x ref [([0, 0], 100000), ([0, 1], 110000)]
  void $ mine env 1
  t2 <- sendMany env.node [(at env x [0, 2], 120000), (q, 130000)]
  record env x ref t2
  void $ mine env 1
  l <- readIORef ref
  out <- getNewAddress env.node
  void $ spend env x ref [coinAt l [0, 0], coinAt l [0, 1]] [(out, 150000), (at env x [1, 0], 50000)]
  waitSynced env
  let active = x.text <> "|" <> T.unpack q
      m = "/blockchain/multiaddr?active=" <> active
  -- the number of transactions in the answer, and the sum of the counts of
  -- the addresses of an xpub: t1 and t3 each touch two of them
  w0 <- (! "wallet") <$> plainJSON env (m <> "&n=1")
  num "n_tx" w0 `shouldBe` 1
  num "n_tx_filtered" w0 `shouldBe` 1
  a0 <- plainJSON env (m <> "&n=1")
  sort (map (num "n_tx") (arr (a0 ! "addresses"))) `shouldBe` [1, 6]
  p3 <- plainJSON env (m <> "&n=1&filter=2")
  num "n_tx_filtered" (p3 ! "wallet") `shouldBe` 1
  num "n_tx" (p3 ! "wallet") `shouldBe` 1

-- | Mempool transactions sent one after the other, most of them in the same
-- second, touching the same addresses several times, one of them paying
-- three addresses of the xpub. The store orders those of the same second by
-- hash, and lists each once. Then page through the transactions one
-- at a time, as a client that pages does, and check that the pages add up.
tiesTest :: (KnownNetwork n) => Env n -> IO ()
tiesTest env = do
  let x = newXPub env "ties" DeriveNormal
  ref <- newLedger
  void $ pay env x ref [([0, 0], 100000)]
  void $ mine env 1
  void $ pay env x ref [([0, 1], 110000), ([0, 2], 120000), ([0, 3], 130000)]
  void $ pay env x ref [([0, 2], 140000), ([0, 4], 150000)]
  void $ pay env x ref [([0, 1], 160000), ([0, 4], 170000)]
  void $ pay env x ref [([0, 3], 180000)]
  void $ pay env x ref [([0, 0], 190000), ([0, 1], 200000)]
  waitSynced env
  checkXPub env x ref
  forM_ [env.plain, env.cached] (pagesAddUp x)
  void $ mine env 1
  checkXPub env x ref
  forM_ [env.plain, env.cached] (pagesAddUp x)
  where
    pagesAddUp x base = do
      let t = "/xpub/" <> x.text <> "/transactions?derive=legacy"
      (_, whole) <- getJSON base t
      let go acc start = do
            let p = case start of
                  Nothing -> t <> "&limit=1"
                  Just s -> t <> "&limit=1&offset=1&height=" <> T.unpack s
            (_, page) <- getJSON base p
            case mapMaybe (textField "txid") (arr page) of
              [] -> return (reverse acc)
              [h] -> go (h : acc) (Just h)
              hs -> fail ("Page of more than one: " <> show hs)
      paged <- go [] Nothing
      paged `shouldBe` mapMaybe (textField "txid") (arr whole)

-- | A multiaddr wallet of two xpubs and an address, with a transaction that
-- touches all three. The wallet counts every transaction once, whatever the
-- page size, and @onlyShow@ narrows the count.
multiaddrTest :: (KnownNetwork n) => Env n -> IO ()
multiaddrTest env = do
  let xa = newXPub env "multi a" DeriveNormal
      xb = newXPub env "multi b" DeriveNormal
      xq = newXPub env "multi address" DeriveNormal
      q = at env xq [0, 0]
  ra <- newLedger
  rb <- newLedger
  rq <- newLedger
  t1 <- sendMany env.node [(at env xa [0, 0], 100000), (at env xb [0, 0], 200000), (q, 300000)]
  forM_ [(xa, ra), (xb, rb), (xq, rq)] $ \(x, r) -> record env x r t1
  void $ pay env xa ra [([0, 1], 110000)]
  void $ pay env xb rb [([0, 1], 120000)]
  void $ mine env 1
  void $ pay env xq rq [([0, 0], 130000)]
  waitSynced env
  forM_ [(xa, ra), (xb, rb)] $ uncurry (checkXPub env)
  let active = xa.text <> "|" <> xb.text <> "|" <> T.unpack q
      m = "/blockchain/multiaddr?active=" <> active
  w1 <- plainJSON env (m <> "&n=1")
  length (arr ((w1 ! "txs"))) `shouldBe` 1
  let wallet1 = (w1 ! "wallet")
  -- the counts of the wallet are of the transactions in the answer
  num "n_tx" wallet1 `shouldBe` 1
  num "n_tx_filtered" wallet1 `shouldBe` 1
  num "final_balance" wallet1 `shouldBe` (100000 + 200000 + 300000 + 110000 + 120000 + 130000)
  w2 <- plainJSON env (m <> "&onlyShow=" <> T.unpack q)
  num "n_tx" ((w2 ! "wallet")) `shouldBe` 2
  length (arr ((w2 ! "txs"))) `shouldBe` 2
  w3 <- plainJSON env (m <> "&n=2&offset=1")
  length (arr ((w3 ! "txs"))) `shouldBe` 2
  forM_ (arr ((w1 ! "addresses"))) $ \a ->
    case textField "address" a of
      Just t
        | t == T.pack xa.text -> num "account_index" a `shouldBe` 2
        | t == T.pack xb.text -> num "account_index" a `shouldBe` 2
        | t == q -> num "final_balance" a `shouldBe` 430000
      _ -> return ()
  sameAnswers env $
    [ m,
      m <> "&n=1",
      m <> "&n=2&offset=1",
      m <> "&onlyShow=" <> T.unpack q,
      m <> "&onlyShow=" <> xa.text,
      m <> "&filter=1",
      m <> "&filter=2",
      m <> "&filter=5",
      m <> "&filter=7",
      "/blockchain/unspent?active=" <> active,
      "/blockchain/balance?active=" <> active
    ]
  -- the request as the Blockchain.com wallet sends it: a form
  posted <-
    postForm
      env.cached
      "/blockchain/multiaddr"
      [("active", T.pack active), ("n", "10"), ("offset", "0"), ("format", "json")]
  got <- getJSON env.plain (m <> "&n=10&offset=0")
  posted `shouldBe` got

-- | The endpoints that answer while they read ("Haskoin.Store.Web.Pieces"),
-- on a block and an address with more transactions than a piece has, so
-- that each answer is made of several: the bytes of a block are those that
-- the node gives, and the transactions are those that the endpoints of one
-- transaction give, all of them and in order.
piecesTest :: (KnownNetwork n) => Env n -> IO ()
piecesTest env = do
  let x = newXPub env "pieces" DeriveNormal
      a = at env x [0, 0]
      count = 130 :: Int
  replicateM_ count (rpc env.node "sendtoaddress" [String a, Number 0.0001])
  void $ mine env 1
  best <- bestBlockHash env.node
  height <- numV <$> rpc env.node "getblockcount" []
  hex <- rpc env.node "getblock" [String best, Number 0]
  ids <- maybe [] arr . field "tx" <$> plainJSON env ("/block/" <> T.unpack best)
  -- what earlier tests left in the mempool is in the block too
  length ids `shouldSatisfy` (> count)
  -- raw blocks
  let block = "/block/" <> T.unpack best
  forM_ [block <> "/raw", "/block/best/raw"] $ \p ->
    (field "result" <$> plainJSON env p) `shouldReturn` Just hex
  -- the raw block and the raw transactions of the block, sent in pieces as
  -- they are read, are compressed as they are sent: no length ahead, and
  -- the same bytes once decompressed
  forM_ [block <> "/raw", "/transactions/block/" <> T.unpack best <> "/raw"] $ \p -> do
    (_, _, plain) <- askEncoded env.plain p [""]
    (coding, len, packed) <- askEncoded env.plain p ["zstd"]
    (p, coding, len) `shouldBe` (p, Just "zstd", Nothing)
    (p, Zstd.decompress packed) `shouldBe` (p, plain)
  plainJSON env ("/block/height/" <> show height <> "/raw") `shouldReturn` toJSON [hex]
  text <- fetch env.plain ("/blockchain/rawblock/" <> T.unpack best <> "?format=hex")
  String (T.decodeUtf8Lenient (BL.toStrict (HTTP.responseBody text))) `shouldBe` hex
  lookup "Content-Length" (HTTP.responseHeaders text) `shouldBe` Nothing
  -- the transactions of a block
  let one i = "/transaction/" <> T.unpack (str i)
      str = \case
        String t -> t
        v -> error ("Not a string: " <> show v)
  singles <- mapM (plainJSON env . one) ids
  (arr <$> plainJSON env ("/transactions/block/" <> T.unpack best)) `shouldReturn` singles
  raws <- map str . arr <$> plainJSON env ("/transactions/block/" <> T.unpack best <> "/raw")
  length raws `shouldBe` length ids
  (T.concat raws `T.isSuffixOf` str hex) `shouldBe` True
  -- the block as Blockchain.info
  rb <- plainJSON env ("/blockchain/rawblock/" <> T.unpack best)
  num "n_tx" rb `shouldBe` fromIntegral (length ids)
  map (field "hash") (maybe [] arr (field "tx" rb)) `shouldBe` map Just ids
  heights <- plainJSON env ("/blockchain/block-height/" <> show height)
  fmap arr (field "blocks" heights) `shouldBe` Just [rb]
  -- the transactions of addresses and of an xpub
  refs <- arr <$> plainJSON env ("/address/" <> T.unpack a <> "/transactions?limit=200")
  length refs `shouldBe` count
  wanted <- mapM (plainJSON env . one) (mapMaybe (field "txid") refs)
  forM_
    [ "/address/" <> T.unpack a <> "/transactions/full?limit=200",
      "/address/transactions/full?limit=200&addresses=" <> T.unpack a,
      "/xpub/" <> x.text <> "/transactions/full?limit=200"
    ]
    $ \p -> (arr <$> plainJSON env p) `shouldReturn` wanted
  -- a block that is not there is an error, not a response cut short
  (code, _) <- getJSON env.plain ("/transactions/block/" <> replicate 64 'a')
  code `shouldBe` 404

-- | Endpoints that do not involve xpubs, checked against the node.
endpointsTest :: (KnownNetwork n) => Env n -> IO ()
endpointsTest env = do
  let x = newXPub env "endpoints" DeriveNormal
      a = at env x [0, 0]
  ref <- newLedger
  t1 <- pay env x ref [([0, 0], 400000)]
  void $ mine env 1
  t2 <- pay env x ref [([0, 0], 50000)]
  waitSynced env
  best <- bestBlockHash env.node
  height <- rpc env.node "getblockcount" []
  b <- plainJSON env "/block/best?notx=true"
  textField "hash" b `shouldBe` Just best
  field "height" b `shouldBe` Just height
  hs <- arr <$> plainJSON env ("/block/height/" <> show (numV height) <> "?notx=true")
  map (textField "hash") hs `shouldBe` [Just best]
  tx <- plainJSON env ("/transaction/" <> T.unpack t1)
  textField "txid" tx `shouldBe` Just t1
  -- Whether a transaction can be replaced by fee is a fact of its
  -- network and of whether a block confirms it: every unconfirmed one can
  -- on Bitcoin, whatever it signals, none on Bitcoin Cash, and none that
  -- is confirmed. The second payment signals nothing.
  field "rbf" tx `shouldBe` Just (Bool False)
  waitFor "the second payment in the store" ((== 200) . fst <$> getJSON env.plain ("/transaction/" <> T.unpack t2))
  unconfirmed <- plainJSON env ("/transaction/" <> T.unpack t2)
  field "rbf" unconfirmed `shouldBe` Just (Bool (env.net.chain == H.Bitcoin))
  rawNode <- rpc env.node "getrawtransaction" [String t1, Bool False]
  raw <- plainJSON env ("/transaction/" <> T.unpack t1 <> "/raw")
  field "result" raw `shouldBe` Just rawNode
  -- the same bytes as a list of one, and as the text of Blockchain.info
  plainJSON env ("/transactions/raw?txids=" <> T.unpack t1) `shouldReturn` toJSON [rawNode]
  rawText <- fetch env.plain ("/blockchain/rawtx/" <> T.unpack t1 <> "?format=hex")
  String (T.decodeUtf8Lenient (BL.toStrict (HTTP.responseBody rawText))) `shouldBe` rawNode
  bal <- plainJSON env ("/address/" <> T.unpack a <> "/balance")
  num "confirmed" bal `shouldBe` 400000
  num "unconfirmed" bal `shouldBe` 50000
  num "txs" bal `shouldBe` 2
  ats <- arr <$> plainJSON env ("/address/" <> T.unpack a <> "/transactions")
  mapMaybe (textField "txid") ats `shouldBe` [t2, t1]
  aus <- arr <$> plainJSON env ("/address/" <> T.unpack a <> "/unspent")
  length aus `shouldBe` 2
  pool <- arr <$> plainJSON env "/mempool"
  (String t2 `elem` pool) `shouldBe` True
  lb <- plainJSON env "/blockchain/latestblock"
  textField "hash" lb `shouldBe` Just best
  (_, count) <- getJSON env.plain "/blockchain/q/getblockcount"
  count `shouldBe` height
  rt <- plainJSON env ("/blockchain/rawtx/" <> T.unpack t1)
  textField "hash" rt `shouldBe` Just t1
  rb <- plainJSON env ("/blockchain/rawblock/" <> T.unpack best)
  textField "hash" rb `shouldBe` Just best
  ab <- plainJSON env ("/blockchain/q/addressbalance/" <> T.unpack a)
  ab `shouldBe` Number 450000
  ra <- plainJSON env ("/blockchain/rawaddr/" <> T.unpack a)
  num "n_tx" ra `shouldBe` 2
  num "final_balance" ra `shouldBe` 450000
  -- keyed in the legacy form unless cashaddr is true, on regtest of
  -- Bitcoin Cash too. The legacy prefixes of regtest are those of
  -- Bitcoin's regtest.
  let legacy = addrToText (addrOf x [0, 0] :: Address 'BtcRegTest)
      keys = \case
        Object o -> map Key.toText (KeyMap.keys o)
        v -> error ("Not an object: " <> show v)
  short <- plainJSON env ("/blockchain/balance?active=" <> T.unpack a)
  keys short `shouldBe` [legacy]
  shortCash <- plainJSON env ("/blockchain/balance?cashaddr=true&active=" <> T.unpack a)
  keys shortCash `shouldBe` [a]
  sameAnswers env $
    [ "/block/best",
      "/block/height/" <> show (numV height),
      "/transaction/" <> T.unpack t1,
      "/transaction/" <> T.unpack t2,
      "/address/" <> T.unpack a <> "/balance",
      "/address/" <> T.unpack a <> "/transactions",
      "/address/" <> T.unpack a <> "/transactions/full",
      "/address/" <> T.unpack a <> "/unspent",
      "/mempool",
      "/blockchain/rawaddr/" <> T.unpack a,
      "/blockchain/multiaddr?active=" <> T.unpack a,
      "/blockchain/unspent?active=" <> T.unpack a,
      "/blockchain/latestblock",
      "/blockchain/unconfirmed-transactions"
    ]

-- | Xpubs of native and nested SegWit and of Taproot addresses, with a
-- spend from a native SegWit address. Only Bitcoin has SegWit. The node's
-- @signrawtransactionwithkey@ does not sign a Taproot coin from its key
-- alone ("Witness program was passed an empty witness"), so the Taproot
-- wallet is paid, and not spent from.
segwitTest :: (KnownNetwork n) => Env n -> IO ()
segwitTest env = do
  let xs = newXPub env "segwit" DeriveP2WPKH
      xc = newXPub env "compat" DeriveP2SH
      xt = newXPub env "taproot" DeriveP2TR
  rs <- newLedger
  rc <- newLedger
  rt <- newLedger
  void $ pay env xs rs [([0, 0], 300000), ([0, 1], 400000)]
  void $ pay env xc rc [([0, 0], 500000), ([0, 3], 600000)]
  void $ pay env xt rt [([0, 0], 700000), ([1, 2], 800000)]
  void $ mine env 1
  checkXPub env xs rs
  checkXPub env xc rc
  checkXPub env xt rt
  out <- getNewAddress env.node
  l <- readIORef rs
  void $ spend env xs rs [coinAt l [0, 0]] [(out, 100000), (at env xs [1, 0], 190000)]
  waitSynced env
  checkXPub env xs rs
  void $ mine env 1
  checkXPub env xs rs
  checkXPub env xt rt
  sameAnswers env ["/blockchain/multiaddr?activeBech32=" <> xs.text <> "&activeP2SH=" <> xc.text]

-- | A parameter that an endpoint does not accept, or a value that it cannot
-- read, must give 400 with a message that names it, rather than an answer
-- that ignores it; and a value it can read must still be accepted.
strictTest :: (KnownNetwork n) => Env n -> IO ()
strictTest env = do
  let x = newXPub env "strict" DeriveNormal
      a = at env x [0, 0]
  (_, best) <- getJSON env.plain "/block/best"
  coinbase <- case best ! "tx" of
    Array ts | String t : _ <- toList ts -> return t
    _ -> fail "No coinbase"
  let past30 = "123456789012345678901234567890" :: String
      refused =
        [ ("/block/best?limt=5", "Unknown parameter: limt"),
          ("/block/best?notx=yes", "Invalid value for parameter notx: yes"),
          ("/block/best?pretty=true", "Unknown parameter: pretty"),
          ("/health?pretty=true", "Unknown parameter: pretty"),
          ("/events?pretty=true", "Unknown parameter: pretty"),
          ("/mempool?limit=-1", "Invalid value for parameter limit"),
          ("/address/" <> T.unpack a <> "/transactions?offset=x", "Invalid value for parameter offset"),
          ("/xpub/" <> x.text <> "?derive=Legacy", "Invalid value for parameter derive"),
          ("/blockchain/latestblock?txidindex=1", "Invalid value for parameter txidindex"),
          ("/blockchain/latestblock?format=hex", "Invalid value for parameter format"),
          ("/blockchain/rawtx/" <> T.unpack coinbase <> "?format=xml", "Invalid value for parameter format"),
          ("/blockchain/multiaddr?active=" <> x.text <> "&filter=4", "Invalid value for parameter filter"),
          ( "/blockchain/unspent?active=" <> T.unpack a <> "&confirmations=-2",
            "Invalid value for parameter confirmations"
          ),
          ("/blockchain/rawaddr/" <> T.unpack a <> "?limit=ten", "Invalid value for parameter limit"),
          -- 2^32 and more: an offset past what 32 bits hold must be
          -- compared whole with the maximum, not after losing its high bits
          ("/address/" <> T.unpack a <> "/transactions?offset=4294967296", "offset exceeded"),
          ("/mempool?offset=4294967297", "offset exceeded"),
          ("/blockchain/rawaddr/" <> T.unpack a <> "?offset=4294967296", "offset exceeded"),
          ("/blockchain/block-height/4294967296", "height exceeded: 4294967296 > 4294967295"),
          ("/blockchain/block-height/" <> past30, "height exceeded: " <> T.pack past30 <> " > 4294967295"),
          ("/blockchain/rawblock/4294967296", "height exceeded: 4294967296 > 4294967295"),
          ("/blockchain/rawblock/" <> past30, "height exceeded: " <> T.pack past30 <> " > 4294967295")
        ]
  forM_ refused $ \(p, msg) -> do
    (code, v) <- getJSON env.plain p
    (p, code, textField "error" v) `shouldBe` (p, 400, Just "user-error")
    fmap (T.isInfixOf msg) (textField "message" v) `shouldBe` Just True
  -- numbers and hashes in a path that are not what the route takes are
  -- not found, as one that does not parse at all: -1 and a time past the
  -- type once wrapped around to another, and bytes after the twenty of a
  -- hash160 were ignored
  let hash160 = "37d070b3c6716a6174080722579fbdddad39bfb3"
      unreadable =
        [ "/blockchain/block-height/x",
          "/blockchain/block-height/-1",
          "/blockchain/block-height/+1",
          "/blockchain/block-height/0x1",
          "/blockchain/rawblock/x",
          "/blockchain/blocks/x",
          "/blockchain/blocks/-1",
          "/blockchain/blocks/18446744073709551616",
          "/blockchain/q/hashtoaddress/zz",
          "/blockchain/q/hashtoaddress/" <> hash160 <> "00",
          "/blockchain/q/hashtoaddress/" <> take 38 hash160
        ]
  forM_ unreadable $ \p -> do
    (code, v) <- getJSON env.plain p
    (p, code, textField "error" v) `shouldBe` (p, 404, Just "not-found-or-invalid-arg")
  -- the largest height of 32 bits names no block yet: an empty list for a
  -- height, not found for one block
  (hcode, hv) <- getJSON env.plain "/blockchain/block-height/4294967295"
  (hcode, hv) `shouldBe` (200, object ["blocks" .= ([] :: [Value])])
  (rcode, rv) <- getJSON env.plain "/blockchain/rawblock/4294967295"
  (rcode, textField "error" rv) `shouldBe` (404, Just "not-found-or-invalid-arg")
  forM_ ["/blockchain/block-height/1", "/blockchain/blocks/1", "/blockchain/q/hashtoaddress/" <> hash160] $ \p -> do
    (code, _) <- getJSON env.plain p
    (p, code) `shouldBe` (p, 200)
  -- a key at depth 254 has no addresses two levels below it: every request
  -- that reads the balances of an xpub refuses it, from both servers
  let k = x.spec.key
      deeper = XPubKey {depth = 254, parent = k.parent, index = k.index, chain = k.chain, key = k.key}
      deep = T.unpack (xPubExport env.net deeper)
      tooDeep =
        ["/xpub/" <> deep <> e | e <- ["", "/transactions", "/transactions/full", "/balances", "/unspent"]]
          <> [ "/blockchain/" <> e <> deep
             | e <- ["multiaddr?active=", "balance?active=", "unspent?active=", "rawaddr/"]
             ]
          <> ["/events?xpub=" <> deep]
  forM_ tooDeep $ \p ->
    forM_ [env.plain, env.cached] $ \base -> do
      (code, v) <- getJSON base p
      (p, code, textField "error" v) `shouldBe` (p, 400, Just "user-error")
      fmap (T.isInfixOf "too deep to derive addresses") (textField "message" v) `shouldBe` Just True
  -- refused before anything is done: the body is not even read
  (code, v) <- postForm env.plain "/transactions" [("hex", "00")]
  (code, textField "message" v) `shouldBe` (400, Just "Unknown parameter: hex")
  forM_
    [ "/block/best?notx=true",
      "/blockchain/latestblock?format=json&txidindex=true",
      -- parameters of older clients are ignored
      "/xpub/" <> x.text <> "?derive=normal"
    ]
    $ \p -> do
      (code', _) <- getJSON env.plain p
      (p, code') `shouldBe` (p, 200)

-- | An xpub asked about with the wrong @derive@ must give an error that names
-- the right one, from the database and from the cache, and from every xpub
-- endpoint; an xpub unused with every kind must still give an empty wallet.
-- A wallet of Taproot addresses is named as one of SegWit is, and asking one
-- of SegWit with @derive=taproot@ is a wrong kind too. Legacy, the default,
-- is never a wrong kind: a wallet of SegWit asked about as legacy is empty.
deriveTest :: (KnownNetwork n) => Env n -> IO ()
deriveTest env = do
  let x = newXPub env "derive" DeriveP2WPKH
      y = newXPub env "derive-taproot" DeriveP2TR
      fresh = newXPub env "derive-fresh" DeriveP2WPKH
  ref <- newLedger
  reft <- newLedger
  void $ pay env x ref [([0, 0], 300000)]
  void $ pay env y reft [([0, 0], 310000)]
  void $ mine env 1
  checkXPub env x ref
  checkXPub env y reft
  let ends = ["", "/transactions", "/transactions/full", "/balances", "/unspent"]
      wrong k kinds =
        ["/xpub/" <> k.text <> e <> "?derive=" <> d | e <- ends, d <- kinds]
          <> ["/blockchain/rawaddr/" <> k.text <> "?derive=compat"]
      cases =
        [(p, "derive=segwit") | p <- wrong x ["compat", "taproot"]]
          <> [(p, "derive=taproot") | p <- wrong y ["compat", "segwit"]]
  forM_ cases $ \(p, named) ->
    forM_ [env.plain, env.cached] $ \base -> do
      (code, v) <- getJSON base p
      (p, code) `shouldBe` (p, 400)
      textField "error" v `shouldBe` Just "user-error"
      fmap (T.isInfixOf named) (textField "message" v) `shouldBe` Just True
  -- legacy is the default, and normal is accepted as a name for it: a
  -- wallet unused as legacy is empty, whatever its other kinds hold
  forM_ [fresh, x, y] $ \k ->
    forM_ ["", "?derive=legacy", "?derive=normal"] $ \q ->
      forM_ [env.plain, env.cached] $ \base -> do
        let p = "/xpub/" <> k.text <> q
        (code, v) <- getJSON base p
        (p, code) `shouldBe` (p, 200)
        num "confirmed" (v ! "balance") `shouldBe` 0

-- | An xpub whose scan passes the most addresses of the store is refused
-- with 400 on every endpoint of xpubs, cached or not, with the most in
-- the message; one at the most is answered. One transaction pays the
-- external chain every 30 addresses: up to index 960 the store reads
-- 960 + 1 + 32 external and 32 change addresses, 1,025, past 1,000;
-- the wallet up to index 900, 965, is under it.
tooManyAddressesTest :: (KnownNetwork n) => Env n -> IO ()
tooManyAddressesTest env = do
  let big = newXPub env "too-many" DeriveP2WPKH
      under = newXPub env "under-most" DeriveP2WPKH
  refb <- newLedger
  refu <- newLedger
  void $ pay env big refb [([0, i], 10000) | i <- [0, 30 .. 960]]
  void $ pay env under refu [([0, i], 10000) | i <- [0, 30 .. 900]]
  void $ mine env 1
  waitSynced env
  -- the ledger of a test knows the first 121 addresses of each chain
  -- ('newXPub'), so the answer is checked here
  forM_ [env.plain, env.cached] $ \base -> do
    let p = "/xpub/" <> under.text <> "?derive=segwit"
    (code, v) <- getJSON base p
    (p, code) `shouldBe` (p, 200)
    num "confirmed" (v ! "balance") `shouldBe` 31 * 10000
    num "external" (v ! "indices") `shouldBe` 900
  let paths =
        [ "/xpub/" <> big.text <> e <> "?derive=segwit"
        | e <- ["", "/transactions", "/transactions/full", "/balances", "/unspent"]
        ]
          <> ["/blockchain/" <> e <> "?activeBech32=" <> big.text | e <- ["multiaddr", "balance", "unspent"]]
  forM_ paths $ \p ->
    forM_ [env.plain, env.cached] $ \base -> do
      (code, v) <- getJSON base p
      (p, code) `shouldBe` (p, 400)
      textField "error" v `shouldBe` Just "user-error"
      fmap (T.isInfixOf ("more than " <> T.pack (show mostAddresses))) (textField "message" v) `shouldBe` Just True

-- | On Bitcoin the four kinds of address of one key are four wallets:
-- each answers with the payments to its own addresses.
derivationsApartTest :: (KnownNetwork n) => Env n -> IO ()
derivationsApartTest env = do
  let kinds = [(DeriveNormal, 310000), (DeriveP2SH, 320000), (DeriveP2WPKH, 330000), (DeriveP2TR, 340000)]
  forM_ kinds $ \(d, amount) -> do
    ref <- newLedger
    void $ pay env (newXPub env "apart" d) ref [([0, 0], amount)]
  void $ mine env 1
  waitSynced env
  forM_ kinds $ \(d, amount) -> do
    let x = newXPub env "apart" d
        p = "/xpub/" <> x.text <> "?derive=" <> deriveParam x
    sameAnswers env [p]
    v <- plainJSON env p
    num "confirmed" (v ! "balance") `shouldBe` amount

-- | On Bitcoin Cash the parameter @derive@ does nothing: every kind of
-- address of a key is its legacy addresses, so every endpoint that takes
-- an xpub gives one answer whatever the parameter says, the cache holds
-- one entry for the key, and no SegWit address, nested, native or Taproot,
-- is ever derived.
deriveIgnoredTest :: (KnownNetwork n) => Env n -> IO ()
deriveIgnoredTest env = do
  let x = newXPub env "ignored" DeriveNormal
      kinds = ["", "?derive=legacy", "?derive=normal", "?derive=compat", "?derive=segwit", "?derive=taproot"]
  ref <- newLedger
  void $ pay env x ref [([0, 0], 410000), ([1, 2], 420000)]
  void $ mine env 1
  waitSynced env
  checkXPub env x ref
  let ends = ["", "/transactions", "/transactions/full", "/balances", "/unspent"]
      xpubUrls = [["/xpub/" <> x.text <> e <> q | q <- kinds] | e <- ends]
      rawaddr = ["/blockchain/rawaddr/" <> x.text <> q | q <- kinds]
      binfo =
        [ ["/blockchain/" <> e <> "?" <> p <> "=" <> x.text | p <- ["active", "activeP2SH", "activeBech32"]]
        | e <- ["multiaddr", "balance", "unspent"]
        ]
      groups = xpubUrls <> [rawaddr] <> binfo
  forM_ groups $ \paths -> do
    sameAnswers env paths
    answers@(first : _) <- mapM (plainJSON env) paths
    forM_ (zip paths answers) $ \(p, a) -> (p, a) `shouldBe` (p, first)
  -- one entry, that of the legacy addresses
  isCached env x `shouldReturn` True
  forM_ [DeriveP2SH, DeriveP2WPKH, DeriveP2TR] $ \d ->
    isCached env (newXPub env "ignored" d) `shouldReturn` False
  -- a name that is no kind of address is still refused
  (code, _) <- getJSON env.plain ("/xpub/" <> x.text <> "?derive=nested")
  code `shouldBe` 400

-- | The places of the blocks in the node's files, after a reorganisation
-- of the tip: every block of the main chain has the place of the record
-- that the node wrote for it, and every block but the genesis block the
-- place of its undo record, which reads back with its checksum; the
-- reverted block keeps its places, as its records stay in the node's
-- files; and the raw blocks that the store serves from the files are those
-- that the node gives (@getblock HASH 0@).
blockFilesTest :: Env n -> IO ()
blockFilesTest env = do
  -- blocks that spend coins: coinbases, and change of the same block
  forM_ [1 .. 3 :: Int] $ \_ -> do
    to <- getNewAddress env.node
    forM_ [1 .. 4 :: Int] $ \_ -> void (sendTo env.node to 2000000)
    void $ mine env 1
  old <- bestBlockHash env.node
  void $ rpc env.node "invalidateblock" [String old]
  elsewhere <- getNewAddress env.node
  void $ generateTo env.node 2 elsewhere
  waitSynced env
  count <-
    rpc env.node "getblockcount" [] >>= \case
      Number n -> return (round n :: Int)
      v -> fail ("Unexpected block count: " <> show v)
  hashes <- forM [0 .. count] $ \i ->
    rpc env.node "getblockhash" [Number (fromIntegral i)] >>= \case
      String h -> return h
      v -> fail ("Unexpected block hash: " <> show v)
  reader <- openNodeReader env.net env.node.blocks >>= either throwIO return
  let hashOf = fromMaybe (error "Not a block hash") . hexToBlockHash
      holds h place = maybe False ((== Right h) . fmap headerHash . decode . B.take 80) <$> readBlockBytes reader place
  forM_ (zip [0 :: Int ..] hashes) $ \(i, h) -> do
    Just v <- getBlockFileVal env.store.db (hashOf h)
    (h, holds (hashOf h) v.block) `shouldReturnM` (h, True)
    Just bd <- Q.getBlock env.store.db (hashOf h)
    case v.undo of
      Nothing -> i `shouldBe` 0
      Just u ->
        (h, either (const False) (const True) <$> readUndoData reader u bd.header.prev) `shouldReturnM` (h, True)
    -- the raw block, from the files, is the node's
    String raw <- rpc env.node "getblock" [String h, Number 0]
    (_, answer) <- getJSON env.plain ("/block/" <> T.unpack h <> "/raw")
    (h, answer) `shouldBe` (h, object ["result" .= raw])
    (_, binfo) <- getJSON env.plain ("/blockchain/rawblock/" <> T.unpack h <> "?format=hex")
    (h, binfo == String raw) `shouldBe` (h, True)
  -- the block that the reorganisation reverted keeps its places
  Just stale <- getBlockFileVal env.store.db (hashOf old)
  holds (hashOf old) stale.block `shouldReturn` True
  closeBlockReader reader
  where
    shouldReturnM (h, act) expected = act >>= \r -> (h, r) `shouldBe` expected

-- | A payment confirmed in a block that a reorganisation takes back, and
-- double-spent in the new chain, leaves the index and the cache of xpubs;
-- the payment that won is in both. The follower says that it reorganises
-- from its first block taken back until the fleet heard of its new best
-- block. An answer of @\/health@ in that window would race the follower,
-- so the test waits for the follower's own flag to rise and to fall.
--
-- Bitcoin Cash Node cannot mine a chosen transaction (@generateblock@), so
-- the double spend is set up with coinbase maturity ('youngCoinbase').
reorgTest :: (KnownNetwork n) => Env n -> IO ()
reorgTest env = do
  let x = newXPub env "reorg" DeriveNormal
      reorganising = env.store.nodeHealth.reorganising
  ref <- newLedger
  (coinbaseSpend, cbValue) <- youngCoinbase env (newXPub env "coinbase" DeriveNormal)
  txA <- coinbaseSpend (at env x [0, 0]) (cbValue - 100000)
  record env x ref txA
  [blockX] <- mine env 1
  checkXPub env x ref
  atomically reorganising `shouldReturn` False
  raised <- async (atomically (reorganising >>= STM.check))
  header <- rpc env.node "getblockheader" [String blockX]
  parent <- maybe (fail "No parent") return (textField "previousblockhash" header)
  void $ rpc env.node "invalidateblock" [String parent]
  (txA `elem`) <$> rawMempool env.node `shouldReturn` False
  -- not to the address of the invalidated parent, which the node refuses
  -- as known to be invalid when it is mined in the same second
  other <- getNewAddress env.node
  void $ generateTo env.node 1 other
  txB <- coinbaseSpend (at env x [0, 1]) (cbValue - 200000)
  void $ mine env 2
  timeout 60000000 (wait raised) `shouldReturn` Just ()
  timeout 60000000 (atomically (reorganising >>= STM.check . not)) `shouldReturn` Just ()
  forget ref txA
  record env x ref txB
  (.txids) . expect <$> readIORef ref `shouldReturn` [txB]
  checkXPub env x ref
  -- the cache of xpubs, which the other server answers from, alike
  forM_ [env.plain, env.cached] $ \url -> do
    (_, txs) <- getJSON url ("/xpub/" <> x.text <> "/transactions?derive=" <> deriveParam x)
    mapMaybe (textField "txid") (arr txs) `shouldBe` [txB]
    fst <$> getJSON url ("/transaction/" <> T.unpack txA) `shouldReturn` 404

-- | A deep reorganisation of so many blocks: the node leaves its last
-- blocks for one more of others (@invalidateblock@, then blocks found).
-- The store takes every one back from the node's files. As soon as it
-- answers the node's best block, its @\/health@ passes, it answers each
-- block of the new chain as on the main chain and those of the old one as
-- off it, and the coinbases of the old ones are gone. Its walk ends a
-- moment later, once its member reported the block: an answer of the
-- node's best block does not wait for it. The move of the fleet tip goes
-- through the blocks on both sides up to 50 of them (@farthest@ of
-- "Haskoin.Store.Fleet"), and starts the shared mempool again beyond.
deepReorgTest :: Env n -> Int -> IO ()
deepReorgTest env depth = do
  old <- mine env depth
  coinbases <- forM old $ \h ->
    rpc env.node "getblock" [String h] >>= \b -> case field "tx" b of
      Just (Array ts) | String t : _ <- toList ts -> return t
      _ -> fail "No coinbase"
  first <- case old of
    h : _ -> return h
    [] -> fail "No block mined"
  void $ rpc env.node "invalidateblock" [String first]
  -- not to the address of the invalidated blocks, which the node refuses
  -- as known to be invalid when they are mined in the same second
  other <- getNewAddress env.node
  new <- generateTo env.node (depth + 1) other
  waitSynced env
  (code, health) <- getJSON env.plain "/health"
  -- with the checks, to say which failed
  when ((code, field "ok" health) /= (200, Just (Bool True))) $ do
    env.logTail >>= mapM_ (hPutStrLn stderr)
    expectationFailure . unwords $
      ["Not healthy at the node's best block:", show code, C8.unpack (BL.toStrict (Aeson.encode health))]
  -- the walk ends a moment after: the store answers each block as the
  -- fleet tip reaches it, so the node's best block is answered before the
  -- member's report of it ends the walk
  timeout 60000000 (atomically (env.store.nodeHealth.reorganising >>= STM.check . not)) `shouldReturn` Just ()
  let mainChain h = do
        (_, b) <- getJSON env.plain ("/block/" <> T.unpack h <> "?notx=true")
        return (h, field "mainchain" b)
  mapM mainChain new `shouldReturn` [(h, Just (Bool True)) | h <- new]
  mapM mainChain old `shouldReturn` [(h, Just (Bool False)) | h <- old]
  forM_ coinbases $ \t -> (,) t . fst <$> getJSON env.plain ("/transaction/" <> T.unpack t) `shouldReturn` (t, 404)

-- | Remove a transaction from a ledger, as if it never happened.
forget :: IORef Ledger -> Text -> IO ()
forget ref txid = modifyIORef' ref $ \l ->
  Ledger
    { coins = [c | c <- l.coins, c.txid /= txid],
      spent = [s | s@(_, t) <- l.spent, t /= txid],
      touched = [t | t@(h, _) <- l.touched, h /= txid]
    }

-- | A coinbase that may be spent in the next block and not before, and a
-- way to spend it to an address. A spend in that block is dropped by the
-- node when the parent of the block is invalidated, as the coinbase is
-- too young again.
youngCoinbase :: (KnownNetwork n) => Env n -> XPub -> IO (Text -> Word64 -> IO Text, Word64)
youngCoinbase env k = do
  void $ mine env 1
  [cbBlock] <- generateTo env.node 1 (at env k [0, 0])
  block <- rpc env.node "getblock" [String cbBlock]
  cbTxid <- case field "tx" block of
    Just (Array ts) | String t : _ <- toList ts -> return t
    _ -> fail "No coinbase"
  cbTx <- getRawTx env.node cbTxid
  cbValue <- case field "vout" cbTx of
    Just (Array os) | o : _ <- toList os, Just v <- field "value" o -> return (sats v)
    _ -> fail "No coinbase output"
  let coinbaseSpend to amount =
        signAndSend
          env
          [object ["txid" .= cbTxid, "vout" .= (0 :: Int)]]
          [(to, amount)]
          [wifOf env k [0, 0]]
          [ object
              [ "txid" .= cbTxid,
                "vout" .= (0 :: Int),
                "scriptPubKey" .= encodeHex (scriptAt k [0, 0]),
                "amount" .= btc cbValue
              ]
          ]
  -- 99 blocks on top: the coinbase may be spent in the next block
  void $ mine env 99
  return (coinbaseSpend, cbValue)

-- | A payment that the node forgot leaves the pool, which mirrors the
-- node's mempool, and comes back when a client posts it again. The payment
-- spends a coinbase in the first block where it may; invalidating the
-- parent of that block makes the coinbase too young, and the node drops
-- the payment. Once the new chain is longer the coinbase may be spent
-- again, but the node does not take the payment back by itself: the
-- store lets go of it, and has it again once it is posted, which is how a
-- wallet gets it back to the node.
resendTest :: (KnownNetwork n) => Env n -> IO ()
resendTest env = do
  let x = newXPub env "resend" DeriveNormal
  (coinbaseSpend, cbValue) <- youngCoinbase env (newXPub env "resend-coinbase" DeriveNormal)
  txA <- coinbaseSpend (at env x [0, 0]) (cbValue - 100000)
  [blockX] <- mine env 1
  waitSynced env
  -- the transaction, from the store, while a block of its chain has it
  (_, raw) <- getJSON env.plain ("/transaction/" <> T.unpack txA <> "/raw")
  tx <- maybe (fail "No raw transaction") (either fail return . txOfHex) (textField "result" raw)
  header <- rpc env.node "getblockheader" [String blockX]
  parent <- maybe (fail "No parent") return (textField "previousblockhash" header)
  void $ rpc env.node "invalidateblock" [String parent]
  -- not to the address of the invalidated parent, which the node refuses
  -- as known to be invalid when it is mined in the same second
  other <- getNewAddress env.node
  void $ generateTo env.node 1 other
  void $ mine env 2
  (txA `elem`) <$> rawMempool env.node `shouldReturn` False
  -- the pool mirrors the node: what the node forgot leaves it
  waitSynced env
  waitFor "the store to let go of the payment" $
    notElem (String txA) . arr <$> plainJSON env "/mempool?limit=1000000"
  publishTx env tx >>= \(c, r) -> (c, textField "txid" r) `shouldBe` (202, Just txA)
  (txA `elem`) <$> rawMempool env.node `shouldReturn` True
  waitFor "the store to have the payment again" $
    elem (String txA) . arr <$> plainJSON env "/mempool?limit=1000000"

-- | A payment confirmed in a block of a month ago that a reorganisation
-- reverts goes back to the mempool, and stays there while the node has
-- it. It goes back with the time of its block, older than the timeout of
-- 14 days of the store. The node decides what expires, and the pool
-- mirrors it. The node's clock is a month back when the test starts
-- ('withEnvAt'); the new blocks are made with @generateblock@ and no
-- transactions, so that the node keeps the payment.
oldBlockTest :: Env n -> IO ()
oldBlockTest env = do
  to <- getNewAddress env.node
  txA <- sendTo env.node to 100000
  waitFor "the payment in the store" ((== 200) . fst <$> getJSON env.plain ("/transaction/" <> T.unpack txA))
  [blockX] <- mine env 1
  -- the real time from now on: the new blocks are of today
  void $ rpc env.node "setmocktime" [Number 0]
  void $ rpc env.node "invalidateblock" [String blockX]
  (txA `elem`) <$> rawMempool env.node `shouldReturn` True
  replicateM_ 2 $ rpc env.node "generateblock" [String env.miner, toJSON ([] :: [Text])]
  waitSynced env
  (txA `elem`) <$> rawMempool env.node `shouldReturn` True
  -- a later payment that reaches the store marks that the store has taken
  -- in all that the node said before it: the store lets a transaction go
  -- only for what the node says, on no clock of its own
  txB <- sendTo env.node to 100000
  waitFor "the later payment in the store" ((== 200) . fst <$> getJSON env.plain ("/transaction/" <> T.unpack txB))
  (code, v) <- getJSON env.plain ("/transaction/" <> T.unpack txA)
  code `shouldBe` 200
  (field "block" v >>= field "mempool") `shouldSatisfy` isJust

-------------------------------------------------------------------------------
-- Cache
-------------------------------------------------------------------------------

-- | Try a check for up to 30 seconds, again soon after each look
-- ('holdsWithin'): for a condition that nothing signals.
waitFor :: String -> IO Bool -> IO ()
waitFor what check = do
  ok <- holdsWithin 30 check
  unless ok $ expectationFailure ("Timed out waiting for " <> what)

-- | Wait until the cache has an xpub.
waitCached :: Env n -> XPub -> IO ()
waitCached env x = waitFor ("xpub " <> x.text <> " to be cached") (isCached env x)

-- | Whether an xpub is cached.
isCached :: Env n -> XPub -> IO Bool
isCached env x =
  (== Right True)
    <$> Redis.runRedis env.redis (Redis.exists (treeKey (cachePrefix env.net) (layerId initGap gap x.spec)))

-- | Run Redis commands of a test.
redisRun :: Env n -> Redis.Redis (Either Redis.Reply a) -> IO a
redisRun env f = Redis.runRedis env.redis f >>= either (fail . show) return

-- | The page of the reference (Swagger UI, at @\/@) sends the example or
-- the default of each parameter when a reader presses "Try it out" and
-- "Execute" without typing: each such request (warpy's 'trialRequests')
-- must be answered with success, on the network of the store. The
-- operations are those of the reference that the store serves, which the
-- test holds to its @\/openapi.json@. An operation with a required part
-- that has no example is left out, as the page sends nothing for it until
-- the reader types: they are counted, and named. The stream of events is
-- read until its status, which the store sends at once.
trialsTest :: forall n. (KnownNetwork n) => Env n -> IO ()
trialsTest env = do
  let described =
        Api.storeApi env.net (apiLimits defaultWebLimits) True
          <> [document (rawAddrAt n (Api.getBinfoRawAddr @n)) | n <- ["address", "xpub"]]
      trials = trialRequests described
  -- the operations tried are those of the reference that the store serves
  (_, reference) <- getJSON env.plain "/openapi.json"
  let served =
        [ operationId
        | Object paths <- [fromMaybe Null (lookupKey "paths" reference)],
          Object ops <- KeyMap.elems paths,
          Object op <- KeyMap.elems ops,
          Just (String operationId) <- [lookupKey "operationId" (Object op)]
        ]
  sort served `shouldBe` sort [t.operationId | t <- trials]
  answers <- forM [(t, r) | t <- trials, Right r <- [t.request]] $ \(t, r) -> do
    answer <- timeout 60000000 (tried t r)
    return (t.operationId, C8.unpack t.method <> " " <> C8.unpack (trialTarget r), answer)
  let failed = [(o, target, a) | (o, target, a) <- answers, maybe True (\(code, _) -> code < 200 || code > 299) a]
      blank = [(t.operationId, names) | t <- trials, Left names <- [t.request]]
  failed `shouldBe` []
  -- what no value serves on every network, as haskoin-core's ExamplesSpec
  -- lists it
  sort blank
    `shouldBe` sort
      [ ("getDoubleSpendProof", ["id"]),
        ("getTokenHolders", ["category"]),
        ("getTokenTransactions", ["category"]),
        ("getTokenUnspent", ["category"]),
        ("postTransaction", ["body"]),
        ("getAddressPubKey", ["address"])
      ]
  (length trials, length answers) `shouldBe` (length served, length served - length blank)
  where
    lookupKey k = \case
      Object o -> KeyMap.lookup (Key.fromText k) o
      _ -> Nothing
    tried t r = do
      base <- HTTP.parseRequest (env.plain.url <> C8.unpack (trialTarget r))
      let req =
            base
              { HTTP.method = t.method,
                HTTP.requestHeaders =
                  [(h, T.encodeUtf8 v) | (h, v) <- r.headers]
                    <> [("Content-Type", ct) | Just (ct, _) <- [r.body]],
                HTTP.requestBody = HTTP.RequestBodyLBS (maybe "" snd r.body)
              }
      HTTP.withResponse req env.plain.manager $ \res -> do
        let code = HTTP.statusCode (HTTP.responseStatus res)
        -- a stream of events never ends: its status is the answer
        answer <-
          if t.template == "/events"
            then return ""
            else B.concat <$> HTTP.brConsume (HTTP.responseBody res)
        return (code, B.take 300 answer)

-- | An error is answered in JSON, whatever the request asks for, and
-- says that its form depends on the codings that the client reads
-- (@Vary: Accept-Encoding@, which the compression puts on every answer
-- of JSON), and on nothing else.
errorFormatTest :: Env n -> IO ()
errorFormatTest env = do
  let unknown = "/transaction/" <> replicate 64 'a'
      ask accept = do
        let accepting a r = r {HTTP.requestHeaders = ("Accept", a) : HTTP.requestHeaders r}
        r <- send env.plain unknown (maybe id accepting accept)
        return
          ( statusOf r,
            headerOf "Content-Type" r,
            headerOf "Vary" r,
            HTTP.responseBody r
          )
  forM_ [Just "application/octet-stream", Nothing] $ \accept -> do
    (code, kind, vary, json) <- ask accept
    (code, kind, vary) `shouldBe` (404, "application/json", "Accept-Encoding")
    (body json ! "error") `shouldBe` String "not-found-or-invalid-arg"

-- | A client of the web server of the tests, over its Unix socket. Its URL
-- is without the name of the network that 'Client.storeConfig' adds,
-- because the server of the tests has none in its paths, as
-- api.haskoin.com has.
plainClient :: forall n. (KnownNetwork n) => Env n -> IO (Client.StoreClient n)
plainClient env =
  Client.newStoreClient
    (Client.storeConfig url :: Client.StoreConfig n) {Client.url = url, Client.socket = Just env.plain.socket}
    >>= either (fail . T.unpack) return
  where
    url = T.pack env.plain.url

-- | The client of haskoin-core reads what the server answers: values
-- in the JSON of the network, plain JSON, raw transactions, errors, and the
-- lines of the events.
clientTest :: forall n. (KnownNetwork n) => Env n -> IO ()
clientTest env = do
  let x = newXPub env "client" DeriveNormal
  -- the client puts the name of the network in the path, as
  -- api.haskoin.com has it, and the server of the tests has none
  sc <- plainClient env
  let call :: (Whole o) => Warpy.Endpoint i o -> i -> IO o
      call e r = Client.storeCall sc e r >>= either (fail . show) return
      calls :: Warpy.Endpoint i (Stream a) -> i -> IO [a]
      calls e r = Client.storeStrict sc e r >>= either (fail . show) return
  heard <- newIORef []
  listener <- async . Client.storeEvents sc noEvents $ \e -> modifyIORef' heard (e :) >> return True
  -- the client is listening once it hears of a block. Its stream may not
  -- be open yet when a block comes, and the event of that block is then
  -- gone, so another block is mined at each look until it hears one.
  let heardOne =
        readIORef heard >>= \case
          [] -> False <$ mine env 1
          _ -> return True
  waitFor "the client to listen" heardOne
  ref <- newLedger
  paid <- pay env x ref [([0, 0], 100000)]
  txid <- maybe (fail "Not a hash") return (hexToTxHash paid)
  -- the node relays the payment in its own time: a block before it would
  -- confirm it without it ever entering the mempool of the store
  waitFor "the client to hear of the payment" ((EventTx txid `elem`) <$> readIORef heard)
  [mined] <- mine env 1
  block <- call (Api.getBlockBest @n) (GetBlockBest (NoTx True))
  blockHashToHex (headerHash block.header) `shouldBe` mined
  tx <- call (Api.getTx @n) (GetTx txid)
  tx.txid `shouldBe` txid
  raw <- call (Api.getTxRaw @n) (GetTxRaw txid)
  txHash raw.get `shouldBe` txid
  balances <- calls (Api.getAddrsBalance @n) (GetAddrsBalance [addrOf x [0, 0]])
  map (.confirmed.get) balances `shouldBe` [100000]
  keys <- calls (Api.getXPubBalances @n) (GetXPubBalances x.spec.key DeriveNormal)
  sum (map (.balance.confirmed.get) keys) `shouldBe` 100000
  -- the health, as the client of haskoin-core reads it
  health <- call Api.getHealth GetHealth
  health.ok `shouldBe` True
  [b.blocks | Check {detail = BlocksDetail b} <- health.checks] `shouldSatisfy` \case
    [b] -> b > 0
    _ -> False
  -- the operator having given no limit of the age of the best block, a
  -- regtest chain has none (Nothing, -1 on the wire)
  [b.maxAge | Check {detail = BlocksDetail b} <- health.checks] `shouldBe` [Nothing]
  -- the store follows its node, linked by its RPC and its socket
  [(n.rpc, n.zmq, following n) | Check {detail = NodeDetail n} <- health.checks]
    `shouldBe` [(True, True, True)]
  -- the mempool says how it stands in booleans
  [m.primed | Check {detail = MempoolDetail m} <- health.checks] `shouldSatisfy` ((== 1) . length)
  -- the database is in the check, with what RocksDB said at its last poll
  [d.errors | Check {detail = DatabaseDetail d} <- health.checks] `shouldBe` [Just 0]
  -- the state of the database, typed: the client refuses totals that are
  -- not the sums of the column families
  stats <- call Api.getDbStats GetDbStats
  map (.name) stats.families `shouldSatisfy` elem "tx"
  (stats.writeStopped, stats.backgroundErrors) `shouldBe` (Just False, Just 0)
  -- an error comes back as the error that it is
  unknown <- Client.storeCall sc (Api.getTx @n) (GetTx (TxHash (sha256 ("nothing" :: C8.ByteString))))
  either (\case Refused _ e -> Just e; _ -> Nothing) (const Nothing) unknown `shouldBe` Just (ApiExcept ThingNotFound)
  hash <- maybe (fail "Not a hash") return (hexToBlockHash mined)
  waitFor "the client to hear of the block" ((EventBlock hash `elem`) <$> readIORef heard)
  cancel listener

-- | A web server on the store of the tests, given a certificate that is
-- made for the occasion: it answers over HTTPS, and does not answer a
-- request that is not encrypted.
--
-- openssl makes the certificate and curl makes the requests ('withTools'),
-- and curl is told not to mind who signed the certificate. The server
-- listens on a Unix socket where curl reaches it.
tlsTest :: forall n. (KnownNetwork n) => Env n -> IO ()
tlsTest env = withTestLogger $ \logger -> withTools $ \tools -> do
  let subject = ["-subj", "/CN=localhost", "-days", "1"]
      files = ["-keyout", tools.there </> "key.pem", "-out", tools.there </> "cert.pem"]
  _ <- tools.run (["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes"] <> files <> subject)
  let config =
        (webConfig logger env.store) {tls = Just (tools.here </> "cert.pem", tools.here </> "key.pem")} :: WebConfig n
      status scheme = do
        let quietly = ["-sk", "-m", "5", "-o", "/dev/null", "-w", "%{http_code}"]
            url = scheme <> "://localhost/health"
        -- curl prints the status, and 000 with no answer, and then fails
        r <- tryAny (tools.run (["curl", "--unix-socket", tools.there </> "web"] <> quietly <> [url]))
        return (either (const "000") id r)
  bracket (Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol) Socket.close $ \sock -> do
    Socket.bind sock (Socket.SockAddrUnix (tools.here </> "web"))
    Socket.listen sock 128
    withAsync (runWebSocket config sock) $ \web -> do
      link web
      waitFor "the server to answer over HTTPS" ((== "200") <$> status "https")
      status "http" `shouldNotReturn` "200"

-- | Where openssl and curl run for 'tlsTest': a folder that they and the
-- tests share, as the tests see it ('here') and as the tools see it
-- ('there'), and how to run a tool there, which gives what it prints and
-- fails if the tool does.
data Tools = Tools
  { here :: FilePath,
    there :: FilePath,
    run :: [String] -> IO String
  }

-- | The tools of 'tlsTest', the way that the services of the suite run
-- ("Haskoin.Store.Services"): the programs of the machine in a temporary
-- folder, with plain processes (a Nix build gives the check both), or, with
-- Podman, the programs of the package's flake in the container of
-- 'toolsImage', with the folder of the pod. Each tool is fetched into the
-- volume of Nix that the container mounts whole, and run there by its path
-- in the store.
withTools :: (Tools -> IO a) -> IO a
withTools act =
  backend >>= \case
    Processes -> withSystemTempDirectory "tls" $ \dir ->
      act
        Tools
          { here = dir,
            there = dir,
            run = \case
              p : args -> readProcess p args ""
              [] -> fail "No program to run"
          }
    Containers -> withGroup (containerGroup "tls" [tools]) {ready = []} $ \p -> do
      path <- case address p "web" of
        Container.UnixSocket sock -> return sock
        a -> fail ("The endpoint of the server is not a socket: " <> show a)
      let run = \case
            name : args -> case toolsAttribute name of
              Just (attribute, inside) -> do
                tool <- realise (testProgram attribute inside)
                execWithin 60 p "tools" (tool : args)
              Nothing -> fail ("No tool of the flake is named " <> name)
            [] -> fail "No program to run"
      act Tools {here = takeDirectory path, there = socketFolder, run}
  where
    -- the tools image, idle until the test runs its programs; the socket
    -- of the server is in the folder of the pod, as a socket of the
    -- container would be. SELinux lets the tests connect to a socket that a
    -- container made, not a container connect to one that the tests made,
    -- so this container, which has no network and only reaches that
    -- socket, runs without its label.
    tools =
      (container "tools" toolsImage)
        { command = ["infinity"],
          memory = Just "256m",
          endpoints = [Native "web"],
          options = ["--security-opt", "label=disable"]
        }

-- | The parts of HTTP that are not about any one endpoint: a request for
-- the headers alone, the answer to a request from another site, compression, a list of addresses in the body of a
-- request, and the reference of the API at the root of the server.
httpTest :: (KnownNetwork n) => Env n -> IO ()
httpTest env = do
  let x = newXPub env "http" DeriveNormal
      addresses = T.intercalate "," [at env x [0, i] | i <- [0 .. 2]]
  -- the headers of an answer, without the answer
  headed <- withMethod "HEAD" env.plain "/block/best"
  (statusOf headed, headerOf "Content-Type" headed) `shouldBe` (200, "application/json")
  -- what may be asked from another site
  asked <- withMethod "OPTIONS" env.plain "/transactions"
  statusOf asked `shouldBe` 405
  headerOf "Allow" asked `shouldBe` "POST, GET, HEAD"
  headerOf "Access-Control-Allow-Origin" asked `shouldBe` "*"
  -- compressed with zstd for a client that reads it, whatever the order
  -- of its list, with gzip for one that reads only gzip, and the same
  -- answer; as it is for a client that says nothing
  (plainCoding, _, plain) <- askEncoded env.plain "/openapi.json" [""]
  plainCoding `shouldBe` Nothing
  (zstdCoding, zstdLength, zstd) <- askEncoded env.plain "/openapi.json" ["gzip, deflate, br, zstd"]
  (zstdCoding, zstdLength) `shouldBe` (Just "zstd", Nothing)
  Zstd.decompress zstd `shouldBe` plain
  BL.length zstd `shouldSatisfy` (< BL.length plain `div` 4)
  (gzipCoding, _, gzipped) <- askEncoded env.plain "/openapi.json" ["gzip"]
  gzipCoding `shouldBe` Just "gzip"
  GZip.decompress gzipped `shouldBe` plain
  -- an answer too short to gain is sent as it is
  let balances = "/address/balances?addresses=" <> T.unpack addresses
  (shortCoding, _, short) <- askEncoded env.plain balances ["zstd"]
  (shortCoding, BL.length short < 860) `shouldBe` (Nothing, True)
  (_, inQuery) <- getJSON env.plain balances
  -- the same list in the body of a request, where it may be as long as it likes
  (posted, inBody) <- postForm env.plain "/address/balances" [("addresses", addresses)]
  posted `shouldBe` 200
  inBody `shouldBe` inQuery
  length (arr inBody) `shouldBe` 3
  -- the reference of the API, as a page and as what the page shows
  page <- fetch env.plain "/"
  (statusOf page, headerOf "Content-Type" page) `shouldBe` (200, "text/html; charset=utf-8")
  BL.toStrict (HTTP.responseBody page) `shouldSatisfy` C8.isInfixOf "swagger-ui"
  reference <- fetch env.plain "/swagger.yaml"
  statusOf reference `shouldBe` 200
  -- one server, the one that served it, wherever it is mounted
  let described = BL.toStrict (HTTP.responseBody reference)
  described `shouldSatisfy` C8.isInfixOf "servers:\n  - url: \"./\"\n"
  described `shouldNotSatisfy` C8.isInfixOf "api.haskoin.com"

-- | Transactions posted to the store. A good one is given to the node
-- (@sendrawtransaction@) and answered 202 once the node took it; the
-- store has it a moment later, when the node says so over ZeroMQ. Posted
-- again, it is answered 202 again. What the node refuses is refused with
-- the node's reason: an output that nothing has or that a block spent, a
-- signature that does not verify, and one that pays no fee, which never
-- shows. A transaction that the store has in a block is answered 200, and
-- not sent; given to the node all the same, the node says that it has it
-- in its chain, in words that the store reads as 'Publish.InChain'.
publishTest :: (KnownNetwork n) => Env n -> IO ()
publishTest env = do
  first <- unsent env
  let firstId = txHashToHex (txHash first)
  handedOver env first
  inNode <- rpc env.node "getrawmempool" []
  arr inNode `shouldSatisfy` elem (String firstId)
  -- the node has it: it says so, and the store answers 202 again
  publishTx env first >>= \(code, _) -> code `shouldBe` 202
  -- an output that nobody knows
  let nowhere = OutPoint (TxHash (sha256 ("nowhere" :: C8.ByteString))) 0
      orphan =
        Tx first.version [TxIn nowhere i.script i.sequence | i <- take 1 first.inputs] first.outputs [] first.locktime
  publishTx env orphan >>= refusedWith missing
  -- a forged one: the outputs are not those that were signed
  second <- unsent env
  let forged = cheaper second
  publishTx env forged >>= refusedWith scriptFails
  (unseen, _) <- getJSON env.plain ("/transaction/" <> T.unpack (txHashToHex (txHash forged)))
  unseen `shouldBe` 404
  -- one that pays no fee: both nodes say why over their RPC
  free <- unsentFree env
  publishTx env free >>= refusedWith ["min relay fee not met"]
  (unpaid, _) <- getJSON env.plain ("/transaction/" <> T.unpack (txHashToHex (txHash free)))
  unpaid `shouldBe` 404
  handedOver env second
  -- more than a transaction can be long: refused before it is read whole
  let most = 2 * (if env.net.segWit then 4000000 else 1000000) + 4096
  publishBody env (C8.replicate (most + 1) '0') >>= \(c, _) -> c `shouldBe` 413
  -- an output that a block has spent
  void $ mine env 1
  publishTx env (cheaper first) >>= refusedWith missing
  -- and the transaction in that block is answered 200: nothing to send
  publishTx env first >>= \(code, v) -> (code, textField "txid" v) `shouldBe` (200, Just firstId)
  -- what the node says of it, in its own words, is that it is in its chain,
  -- as for a block that the fleet tip has not reached yet
  withTestLogger $ \logger -> sendNode logger env.node.rpcConfig first `shouldReturn` Publish.InChain
  where
    -- the message of an input that is missing or spent: Bitcoin Core and
    -- Bitcoin Cash Node say it differently
    missing = ["bad-txns-inputs-missingorspent", "Missing inputs"]

-- | Post a good transaction: it is answered 202 with its id and the word
-- that the node took it, and the store has it a moment later, when the
-- node has said so over ZeroMQ.
handedOver :: (KnownNetwork n) => Env n -> Tx n -> IO ()
handedOver env tx = do
  let txid = txHashToHex (txHash tx)
  publishTx env tx >>= \(code, v) -> do
    (code, textField "txid" v) `shouldBe` (202, Just txid)
    fmap (T.isInfixOf "full node took") (textField "message" v) `shouldBe` Just True
  waitFor "the store to have the transaction" $
    (== 200) . fst <$> getJSON env.plain ("/transaction/" <> T.unpack txid)

-- | A transaction of the node's wallet, signed and not sent.
unsent :: (KnownNetwork n) => Env n -> IO (Tx n)
unsent env = do
  to <- getNewAddress env.node
  raw <-
    rpc env.node "createrawtransaction" [toJSON ([] :: [Value]), object [Key.fromText to .= btc 300000]]
  funded <- rpc env.node "fundrawtransaction" [raw]
  reply <- rpc env.node "signrawtransactionwithwallet" [funded ! "hex"]
  case reply ! "hex" of
    String h -> either fail return (txOfHex h)
    other -> fail ("No transaction: " <> show other)

-- | Sign a raw transaction with the wallet of the node, with a hash type
-- if one is given.
signed :: (KnownNetwork n) => Env n -> Maybe Text -> Value -> IO (Tx n)
signed env hashType raw = do
  let how = maybe [] (\t -> [toJSON ([] :: [Value]), String t]) hashType
  answer <- rpc env.node "signrawtransactionwithwallet" ([raw] <> how)
  case answer ! "hex" of
    String h -> either fail return (txOfHex h)
    other -> fail ("No transaction: " <> show other)

-- | A transaction of the node's wallet that pays no fee: one coin, sent
-- whole to one address.
unsentFree :: (KnownNetwork n) => Env n -> IO (Tx n)
unsentFree env = do
  coins <- arr <$> rpc env.node "listunspent" []
  to <- getNewAddress env.node
  case coins of
    c : _ -> do
      let spent = object ["txid" .= (c ! "txid"), "vout" .= (c ! "vout")]
      rpc env.node "createrawtransaction" [toJSON [spent], object [Key.fromText to .= (c ! "amount")]]
        >>= signed env Nothing
    [] -> fail "The wallet has no coin"

-- | The same transaction paying one satoshi less: another transaction,
-- with signatures that are not of it.
cheaper :: Tx n -> Tx n
cheaper tx = withOutputs tx [TxOut (Satoshi (o.value.get - 1)) o.script | o <- tx.outputs]

-- | A transaction with other outputs, other inputs, and an input with another
-- script. Functions and not record updates, because the names of the fields
-- are also those of other types.
withOutputs :: Tx n -> [TxOut] -> Tx n
withOutputs tx outs = Tx tx.version tx.inputs outs tx.witness tx.locktime

withInputs :: Tx n -> [TxIn] -> Tx n
withInputs tx ins = Tx tx.version ins tx.outputs tx.witness tx.locktime

withScript :: B.ByteString -> TxIn -> TxIn
withScript script i = TxIn i.outpoint script i.sequence

-- | Post a transaction to publish.
publishTx :: (KnownNetwork n) => Env n -> Tx n -> IO (Int, Value)
publishTx env tx = publishBody env (T.encodeUtf8 (encodeHex (encode tx)))

-- | Post a transaction to publish to a server, with a query string.
publishAt :: (KnownNetwork n) => Server -> Text -> Tx n -> IO (Int, Value)
publishAt server query tx = do
  let bytes = T.encodeUtf8 (encodeHex (encode tx))
  r <- post server ("/transactions?" <> T.unpack query) "application/octet-stream" bytes
  return (statusOf r, body (HTTP.responseBody r))

-- | Protection against key exposure (@protect=true@), with the node's
-- wallet: a payment to an address that has spent is refused, and the node
-- does not get it; the same payment is taken when the address is exempt,
-- and another without the parameter; a sweep of an address is taken. An
-- answer says @checked@ when the rules ran, and has no such field
-- otherwise.
protectTest :: (KnownNetwork n) => Env n -> IO ()
protectTest env = do
  -- an address that has spent: two coins, and one of them sent away
  spender <- getNewAddress env.node
  replicateM_ 2 (sendTo env.node spender 1000000)
  void $ mine env 1
  coin <-
    coinsOf spender >>= \case
      c : _ -> return c
      [] -> fail "No coin of the address"
  away <- getNewAddress env.node
  paying coin [(away, 990000)] >>= publishTx env >>= \(c, _) -> c `shouldBe` 202
  void $ mine env 1
  -- three addresses of one coin each
  owners <- replicateM 3 (getNewAddress env.node)
  mapM_ (\a -> sendTo env.node a 1000000) owners
  void $ mine env 1
  coins <-
    forM owners $ \a ->
      coinsOf a >>= \case
        [c] -> return c
        other -> fail ("Not one coin of the address: " <> show (length other))
  (first, second, third) <- case coins of
    [c1, c2, c3] -> return (c1, c2, c3)
    _ -> fail "Not three coins"
  let payment c = do
        change <- getNewAddress env.node
        paying c [(spender, 500000), (change, 490000)]
  pay1 <- payment first
  (code, v) <- publishAt env.plain "protect=true" pay1
  (code, textField "error" v, textField "message" v)
    `shouldBe` (400, Just "key-exposure", Just (paysSpent spender))
  rawMempool env.node >>= (`shouldNotSatisfy` elem (txHashToHex (txHash pay1)))
  -- exempt, it goes to the node, checked
  (exempted, ev) <- publishAt env.plain ("protect=true&exempt=" <> spender) pay1
  (exempted, field "checked" ev) `shouldBe` (202, Just (Bool True))
  -- without the parameter, no rule runs
  (unprotected, uv) <- publishAt env.plain "" =<< payment second
  (unprotected, field "checked" uv) `shouldBe` (202, Nothing)
  -- a sweep of an address, to a new one, is taken under protection
  to <- getNewAddress env.node
  (swept, sv) <- publishAt env.plain "protect=true" =<< paying third [(to, 990000)]
  (swept, field "checked" sv) `shouldBe` (202, Just (Bool True))
  where
    paysSpent a = "Not sent: the transaction pays " <> a <> ", which has spent before"
    coinsOf a = arr <$> rpc env.node "listunspent" [Number 1, Number 9999999, toJSON [a]]
    -- a transaction that spends a coin of the wallet and pays so many
    -- satoshis to addresses, signed by the node
    paying c outs =
      rpc
        env.node
        "createrawtransaction"
        [ toJSON [object ["txid" .= (c ! "txid"), "vout" .= (c ! "vout")]],
          object [Key.fromText a .= btc s | (a, s) <- outs]
        ]
        >>= signed env Nothing

publishBody :: Env n -> C8.ByteString -> IO (Int, Value)
publishBody env bytes = do
  r <- post env.plain "/transactions" "application/octet-stream" bytes
  return (statusOf r, body (HTTP.responseBody r))

-- | The answer to a post is a refusal, 400, whose message holds one of
-- these pieces. A failure shows the code and the whole message.
refusedWith :: [Text] -> (Int, Value) -> Expectation
refusedWith whys (code, v) =
  (code, textField "message" v)
    `shouldSatisfy` \(c, m) -> c == 400 && maybe False (\t -> any (`T.isInfixOf` t) whys) m

-- | The pieces of the message of a refusal for a script that fails, as
-- the node says it, naming the rule of the script that failed: Bitcoin Core says
-- @block-script-verify-flag-failed@ for a rule of the chain and
-- @mempool-script-verify-flag-failed@ for one of relay, Bitcoin Cash
-- Node @mandatory-script-verify-flag-failed@ and
-- @non-mandatory-script-verify-flag@.
scriptFails :: [Text]
scriptFails = ["script-verify-flag"]

-- | A spend of a coin locked by a script of its own, here one that anyone
-- can spend, which the wallet of the node pays first. The script is in a
-- witness script hash on Bitcoin, and in a script hash on Bitcoin Cash.
-- Only the node, which runs every script, judges it.
--
-- 'unjudged' is good. 'misscripted' shows another script than the one
-- that the coin is locked to, which every node refuses.
unjudged, misscripted :: (KnownNetwork n) => Env n -> IO (Tx n)
unjudged env = spendShowing env "\x51"
misscripted env = spendShowing env "\x52"

-- | A spend of a coin locked to the script that anyone can spend, which
-- shows this script.
spendShowing :: (KnownNetwork n) => Env n -> C8.ByteString -> IO (Tx n)
spendShowing env shown = do
  let script = "\x51" :: C8.ByteString
      locked
        | env.net.segWit = H.PayWitnessScriptHash (sha256 script)
        | otherwise = H.PayScriptHash (H.addressHash script)
  (coin, _) <- payScript env locked
  tx <- spendingTo env coin
  return $
    if env.net.segWit
      then tx {witness = [[shown]]}
      else withInputs tx (map (withScript (encode (H.Script [H.opPushData shown]))) tx.inputs)

-- | A spend, signed by the wallet of the node, of a coin locked to the hash
-- of a key, whose input script holds the signature and the key.
legacySpend :: (KnownNetwork n) => Env n -> IO (Tx n)
legacySpend env = do
  a <- case env.kind of
    BitcoinCore ->
      rpc env.node "getnewaddress" [String "", String "legacy"] >>= \case
        String t -> return t
        other -> fail ("No address: " <> show other)
    BitcoinCashNode -> getNewAddress env.node
  _ <- sendTo env.node a 1000000
  void $ mine env 1
  coins <- arr <$> rpc env.node "listunspent" [Number 1, Number 9999999, toJSON [a]]
  c <- case coins of
    c : _ -> return c
    [] -> fail "No coin of the address"
  to <- getNewAddress env.node
  let amount = case c ! "amount" of
        Number n -> Number (n - 0.0001)
        other -> other
  rpc
    env.node
    "createrawtransaction"
    [toJSON [object ["txid" .= (c ! "txid"), "vout" .= (c ! "vout")]], object [Key.fromText to .= amount]]
    >>= signed env Nothing

-- | Tokens of Bitcoin Cash made by the node, confirmed, and then a spend of
-- them, signed by the node, that gives more of them than it spends.
inflatedTokens :: (KnownNetwork n) => Env n -> IO (Tx n)
inflatedTokens env = do
  coins <- arr <$> rpc env.node "listunspent" []
  to <- getNewAddress env.node
  c <- case [c | c <- coins, numV (c ! "vout") == 0] of
    c : _ -> return c
    [] -> fail "The wallet has no first output"
  let amount less = case c ! "amount" of
        Number n -> Number (n - less)
        other -> other
      holding tokens less =
        object
          [ Key.fromText to
              .= object
                [ "amount" .= amount less,
                  "tokenData" .= object ["category" .= (c ! "txid"), "amount" .= (tokens :: Text)]
                ]
          ]
      spending txid = toJSON [object ["txid" .= txid, "vout" .= (0 :: Int)]]
  genesis <-
    rpc env.node "createrawtransaction" [spending (c ! "txid"), toJSON [holding "1000" 0.001]]
      >>= signed env Nothing
  void $ rpc env.node "sendrawtransaction" [String (encodeHex (encode genesis))]
  void $ mine env 1
  rpc env.node "createrawtransaction" [spending (txHashToHex (txHash genesis)), toJSON [holding "2000" 0.002]]
    >>= signed env Nothing

-- | A store publishes through the RPC of its node, and answers what the
-- node said: the node runs every script, so a good spend of a coin that a
-- script locks is published, and one that shows another script is refused
-- with the node's reason. So is a push in a longer form than it needs
-- (more tokens out than in is in 'tokenTest'). Each that is published is
-- answered 202, and the node has it. A server whose node does not answer
-- publishes nothing, and answers 500.
askTest :: forall n. (KnownNetwork n) => Env n -> IO ()
askTest env = withTestLogger $ \logger -> listening $ \(deaf, deafServer) -> do
  let unanswered = env {plain = deafServer} :: Env n
      -- an RPC that does not answer: a port that nothing listens on
      silent =
        (webConfig logger env.store)
          { nodeRpc = Just env.node.rpcConfig {endpoint = Bitcoind.TcpEndpoint "127.0.0.1" 1}
          }
  withAsync (runWebSocket silent deaf) $ \b -> do
    link b
    waitFor "the server whose node does not answer" $
      (== 200) . fst <$> getJSON deafServer "/block/best?notx=true"
    unsent env >>= published
    -- a spend of a coin that a script locks: the node runs the script
    unjudged env >>= published
    misscripted env >>= refused scriptFails
    -- a signature pushed in a longer form than it needs
    legacy <- legacySpend env
    refused scriptFails (withInputs legacy [withScript (longer i.script) i | i <- legacy.inputs])
    -- without its node, nothing is published
    lost <- unsent env
    publishTx unanswered lost >>= \(code, _) -> code `shouldBe` 500
    (txHashToHex (txHash lost) `elem`) <$> rawMempool env.node `shouldReturn` False
    -- the store follows the chain
    kept <- unsent env
    published kept
    void $ mine env 1
    -- what the node has in a block is confirmed in its words, as for a
    -- block that the fleet tip has not reached yet
    sendNode logger env.node.rpcConfig kept `shouldReturn` Publish.InChain
  where
    published tx = do
      publishTx env tx >>= \(code, v) -> do
        code `shouldBe` 202
        fmap (T.isInfixOf "full node took") (textField "message" v) `shouldBe` Just True
      (txHashToHex (txHash tx) `elem`) <$> rawMempool env.node `shouldReturn` True
    refused whys tx = publishTx env tx >>= refusedWith whys
    -- every push with a byte of length, even where the opcode says it
    longer bytes = case decode bytes of
      Right (H.Script ops) -> encode (H.Script (map lengthened ops))
      Left _ -> bytes
    lengthened = \case
      H.OP_PUSHDATA d _ -> H.OP_PUSHDATA d H.OPDATA1
      o -> o

-- | Pay a script from the wallet of the node, and give the coin: where it
-- is, and the output that holds it.
payScript :: (KnownNetwork n) => Env n -> H.ScriptOutput -> IO (OutPoint, TxOut)
payScript env so = do
  payee <- maybe (fail "No payee for the script") return (H.outputAddress so)
  txid <- sendMany env.node [(addrText env payee, 300000)]
  waitSynced env
  funding <- getRawTx env.node txid
  vout <- case [ numV n
               | o <- arr (funding ! "vout"),
                 Just n <- [field "n" o],
                 (textField "hex" =<< field "scriptPubKey" o) == Just (scriptHex payee)
               ] of
    v : _ -> return v
    [] -> fail "No output to the script"
  spent <- maybe (fail "Not a transaction id") return (hexToTxHash txid)
  return (OutPoint spent (fromIntegral vout), TxOut (Satoshi 300000) (H.encodeSerial so))

-- | A transaction that spends a coin of 300,000 to the wallet of the
-- node, with nothing in its input yet.
spendingTo :: Env n -> OutPoint -> IO (Tx n)
spendingTo env coin = do
  to <- getNewAddress env.node
  info <- rpc env.node "getaddressinfo" [String to]
  back <- maybe (fail "No script for the address of the wallet") return (textField "scriptPubKey" info >>= decodeHex)
  return
    Tx
      { version = 2,
        inputs = [TxIn {outpoint = coin, script = "", sequence = Sequence maxBound}],
        outputs = [TxOut {value = Satoshi 299000, script = back}],
        witness = [],
        locktime = LockTime 0
      }

-- | A Schnorr signature of Bitcoin Cash, made the plain way: this is a
-- test, and the nonce is no secret worth keeping. haskoin-core verifies
-- these and does not make them.
cashSchnorr :: H.SecKey -> H.Hash256 -> C8.ByteString
cashSchnorr k h = case [sig | Just sig <- map attempt [1 ..]] of
  sig : _ -> sig
  [] -> error "No nonce"
  where
    n = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141 :: Integer
    p = 2 ^ (256 :: Int) - 2 ^ (32 :: Int) - 977 :: Integer
    word256 i = let b = H.integerToBS (fromInteger i) in C8.replicate (32 - C8.length b) '\0' <> b
    public = H.exportPubKey True (H.derivePubKey k)
    attempt nonce = do
      r <- H.derivePubKey <$> H.secKey (word256 nonce)
      let (x, y) = C8.splitAt 32 (C8.drop 1 (H.exportPubKey False r))
          square = powMod (H.bsToInteger y) ((p - 1) `div` 2) == 1
          e = H.bsToInteger (encode (H.sha256 (x <> public <> encode h))) `mod` n
      if square then Just (x <> word256 ((nonce + e * H.bsToInteger k.get) `mod` n)) else Nothing
    powMod _ 0 = 1 :: Integer
    powMod b i
      | even i = let half = powMod b (i `div` 2) in half * half `mod` p
      | otherwise = b * powMod b (i - 1) `mod` p

-- | Spends of a coin that two of three keys open, published through the
-- node. Each is made with keys of the test, not by the wallet of the
-- node, and the node takes it.
--
-- On both networks, the multisig of old, with ECDSA signatures. On
-- Bitcoin, the multisig of Taproot, a script with a Schnorr signature for
-- each key that signs. On Bitcoin Cash, the same multisig as of old
-- signed with Schnorr signatures, where a field of bits says which keys
-- signed. The same spend paying one satoshi less, which its signatures
-- are not of, is refused.
multisigTest :: forall n. (KnownNetwork n) => Env n -> IO ()
multisigTest env = do
  let secret n = fromMaybe (error "Not a secret key") (H.secKey (C8.replicate 31 '\0' <> C8.singleton n))
      (key1, key2, key3) = (secret '\x0b', secret '\x0c', secret '\x0d')
      secrets = [key1, key2, key3]
      points = map H.derivePubKey secrets
      twoOfThree = H.PayMulSig (map (H.wrapPubKey True) points) 2
      right = either (fail . ("Could not make the transaction: " <>)) return
      published tx = do
        publishTx env (cheaper tx) >>= refusedWith scriptFails
        handedOver env tx
      -- signed by the first two keys, the old way
      old locked hashType = do
        (coin, out) <- payScript env locked
        unsigned <- spendingTo env coin
        let input =
              H.SigInput
                { script = locked,
                  value = out.value,
                  tokens = Nothing,
                  outpoint = coin,
                  sighash = hashType,
                  redeem = Just twoOfThree
                }
        right (H.signTx unsigned [input] (take 2 secrets)) >>= published
  case env.kind of
    BitcoinCore -> do
      -- the script of the address is the same on every network of Bitcoin
      inWitness <- right (H.payToWitnessScriptAddress twoOfThree :: Either String (Address 'Btc))
      old (fromMaybe (error "No script") (H.addressToOutput inWitness)) H.sigHashAll
      -- Taproot: signed by the first and the third key
      let xOnly = C8.drop 1 . H.exportPubKey True
          leaf =
            H.Script $
              [H.opPushData (xOnly (H.derivePubKey key1)), H.OP_CHECKSIG]
                <> concat [[H.opPushData (xOnly k), H.OP_CHECKSIGADD] | k <- drop 1 points]
                <> [H.OP_2, H.OP_NUMEQUAL]
          internal = H.derivePubKey (secret '\x0e')
          tree = H.TaprootOutput {internalKey = internal, mast = Just (H.MASTLeaf H.tapscriptLeafVersion leaf)}
      (coin, out) <- payScript env (either error id (H.taprootScriptOutput tree))
      unsigned <- spendingTo env coin
      let leafOf = Just (H.leafHash H.tapscriptLeafVersion leaf, 0xffffffff)
      digest <- right (H.taprootSigHash unsigned [out] 0 H.sigHashDefault Nothing leafOf)
      let sign k = (H.signSchnorr k (H.hashToMsg digest)).get
          scriptSpend =
            H.ScriptPathSpend
              H.ScriptPathData
                { annex = Nothing,
                  -- an item for each key, that of the last key first
                  stack = [sign key3, "", sign key1],
                  script = leaf,
                  extIsOdd = odd (H.keyParity (either error id (H.taprootOutputKey tree))),
                  leafVersion = H.tapscriptLeafVersion,
                  internalKey = internal,
                  control = [],
                  opaqueScript = Nothing
                }
      witness <- right (H.encodeTaprootWitness scriptSpend)
      published (unsigned {witness = [witness]} :: Tx n)
    BitcoinCashNode -> do
      inScript <- right (H.payToScriptAddress twoOfThree :: Either String (Address n))
      let locked = fromMaybe (error "No script") (H.addressToOutput inScript)
      old locked (H.setForkIdFlag H.sigHashAll)
      -- Schnorr signatures of the first and the third key: bits 0 and 2
      (coin, out) <- payScript env locked
      unsigned <- spendingTo env coin
      code <- right (H.encodeOutput twoOfThree)
      digest <- right (H.txSigHashForkId unsigned code out.value 0 (H.setForkIdFlag H.sigHashAll))
      let sign k = cashSchnorr k digest <> "\x41"
          pushed = [sign key1, sign key3, H.encodeSerial twoOfThree]
          items = [H.OP_5] <> map H.opPushData pushed
      published (withInputs unsigned (map (withScript (encode (H.Script items))) unsigned.inputs))

-- | Tokens of Bitcoin Cash. A transaction of the node's wallet that makes
-- tokens, and one that spends the output that holds them, are published:
-- the store verifies their signatures, which cover the tokens, and does
-- not take them for forged. A forged spend of the tokens is refused.
--
-- Then the four endpoints of tokens answer, through the client of
-- haskoin-core: the token balance of the address that holds them,
-- the holders, the unspent outputs and the transactions of the category,
-- first with both transactions in the mempool, then confirmed by a block.
-- Both outputs hold 1000 tokens at the same address, so its balance has
-- 1000 tokens in one output and two transactions, and has received 2000.
--
-- Before all that, a spend that gives more tokens than it spends, of
-- another category, is refused with the node's reason ('inflatedTokens').
tokenTest :: forall n. (KnownNetwork n) => Env n -> IO ()
tokenTest env = do
  -- more tokens out than in: refused with the node's reason, as the
  -- refusals of 'askTest'
  inflatedTokens env >>= publishTx env >>= refusedWith ["token"]
  coins <- arr <$> rpc env.node "listunspent" []
  to <- getNewAddress env.node
  -- the category of new tokens is the transaction of a first output spent.
  -- Other tests share the node's wallet: a coin of at least one coin is
  -- large enough for the outputs below, and it is locked so that no other
  -- test spends it first.
  let large c = case c ! "amount" of
        Number n -> n >= 1
        other -> error ("Not an amount: " <> show other)
  coin <- case [c | c <- coins, numV (c ! "vout") == 0, large c] of
    c : _ -> return c
    [] -> fail "The wallet has no first output of at least one coin"
  _ <-
    rpc
      env.node
      "lockunspent"
      [Bool False, toJSON [object ["txid" .= (coin ! "txid"), "vout" .= (0 :: Int)]]]
  let amount less = case coin ! "amount" of
        Number n -> Number (n - less)
        other -> error ("Not an amount: " <> show other)
      holding less =
        object
          [ Key.fromText to
              .= object
                [ "amount" .= amount less,
                  "tokenData" .= object ["category" .= (coin ! "txid"), "amount" .= ("1000" :: Text)]
                ]
          ]
      spending txid = toJSON [object ["txid" .= txid, "vout" .= (0 :: Int)]]
      -- the spend needs the store to know what it spends
      published = handedOver env
  genesis <-
    rpc env.node "createrawtransaction" [spending (coin ! "txid"), toJSON [holding 0.001]]
      >>= signed env Nothing
  published genesis
  spendTx <-
    rpc env.node "createrawtransaction" [spending (txHashToHex (txHash genesis)), toJSON [holding 0.002]]
      >>= signed env Nothing
  publishTx env (cheaper spendTx) >>= refusedWith scriptFails
  published spendTx
  category <- case coin ! "txid" of
    String t | Just c <- hexToTxHash t -> return c
    other -> fail ("Not a category: " <> show other)
  owner <- maybe (fail "Not an address") return (textToAddr to)
  sc <- plainClient env
  let lims = apiLimits defaultWebLimits
      calls :: Warpy.Endpoint i (Stream a) -> i -> IO [a]
      calls e r = Client.storeStrict sc e r >>= either (fail . show) return
      everything = LimitsParam Nothing (OffsetParam 0) Nothing
      catPath = "/token/" <> T.unpack (txHashToHex category)
      endpoints confirmed unconfirmed = do
        let expected =
              TokenBalance
                { address = owner,
                  category,
                  confirmedTokens = TokenAmount confirmed,
                  unconfirmedTokens = TokenAmount unconfirmed,
                  nfts = 0,
                  tokenUtxo = 1,
                  tokenTxs = 2,
                  receivedTokens = TokenAmount 2000
                }
        calls (Api.getAddrTokens @n) (GetAddrTokens owner) `shouldReturn` [expected]
        calls (Api.getTokenHolders @n) (GetTokenHolders category Nothing (OffsetParam 0)) `shouldReturn` [expected]
        outs <- calls (Api.getTokenUnspent @n lims) (GetTokenUnspent category everything)
        map (.outpoint) outs `shouldBe` [OutPoint (txHash spendTx) 0]
        map (fmap (\t -> (t.category, t.amount.get)) . scriptTokens env.net . (.script)) outs
          `shouldBe` [Just (category, 1000)]
        refs <- calls (Api.getTokenTxs lims) (GetTokenTxs category everything)
        map (.txid) refs `shouldMatchList` [txHash genesis, txHash spendTx]
        -- the JSON gives the amounts as strings, as the API reference says
        (_, holders) <- getJSON env.plain (catPath <> "/holders")
        map (field "confirmed") (arr holders) `shouldBe` [Just (String (T.pack (show confirmed)))]
  endpoints 0 1000
  void (mine env 1)
  endpoints 1000 0

-- | The events of the server over a WebSocket. A client that says nothing
-- hears of every transaction; one that names an extended public key, an
-- address or a Bloom filter hears of the transactions that touch them, and
-- all hear of the block. The key is
-- followed past the gap it had when it was named. A client that comes
-- back with the hash of an event hears what came after it, and one that
-- sends what the server cannot read, a binary frame among it, is
-- disconnected.
eventsTest :: forall n. (KnownNetwork n) => Env n -> IO ()
eventsTest env = do
  let x = newXPub env "events" DeriveNormal
      y = newXPub env "events-other" DeriveNormal
      client :: String -> WS.ClientApp a -> IO a
      client = clientWith WS.defaultConnectionOptions
      clientWith :: WS.ConnectionOptions -> String -> WS.ClientApp a -> IO a
      clientWith options path app =
        bracket (Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol) Socket.close $ \s -> do
          Socket.connect s (Socket.SockAddrUnix env.plain.socket)
          WS.runClientWithSocket s "localhost" path options [] app
      json :: EventCommand n -> B.ByteString
      json = BL.toStrict . Aeson.encode
      -- every event that a client hears after saying something, in order;
      -- the server has done what it was told once it answers a ping sent
      -- after it, since it reads the commands and the ping in their order,
      -- and does each command before it reads on
      hearing path say heard = do
        ready <- newEmptyMVar
        let options = WS.defaultConnectionOptions {WS.connectionOnPong = void (tryPutMVar ready ())}
            -- a connection that the server ends fails the test, with why
            -- with the last lines of the log of the store, which say what
            -- the server did
            closed = \case
              WS.CloseRequest code why -> failing (path <> ": " <> show (code, why))
              WS.ConnectionClosed -> failing (path <> " with no reason that was read")
              e -> throwIO e
            failing what = do
              recent <- env.logTail
              mapM_ (hPutStrLn stderr) recent
              fail ("The server closed " <> what)
        listener <- async . handle closed . clientWith options path $ \c -> do
          mapM_ (WS.sendTextData c) (say :: [C8.ByteString])
          WS.sendPing c ("ready" :: C8.ByteString)
          -- frames as they come: the frame that closes the connection is
          -- read with its reason before the library answers it, which
          -- fails when the server is gone already
          forever $
            WS.receive c >>= \case
              WS.DataMessage _ _ _ (WS.Text bytes _) -> modifyIORef' heard (either error id (eitherDecode bytes) :)
              WS.DataMessage _ _ _ (WS.Binary _) -> error "A binary frame from the server"
              WS.ControlMessage (WS.Close code why) -> throwIO (WS.CloseRequest code why)
              WS.ControlMessage (WS.Ping bytes) -> WS.send c (WS.ControlMessage (WS.Pong bytes))
              WS.ControlMessage (WS.Pong _) -> void (tryPutMVar ready ())
        link listener
        timeout 30000000 (takeMVar ready) >>= maybe (fail "The server did not answer the ping of a client") return
        return listener
      eventId = \case
        EventTx h -> txHashToHex h
        EventBlock h -> blockHashToHex h
      element = \case
        PubKeyAddress h -> encode h
        _ -> error "Not the hash of a key"
      bloom = bloomInsert (bloomCreate 10 0.0000001 0 BloomUpdateNone) (element (addrOf y [0, 1] :: Address n))
  [all', key, addressLog, filtered, quiet, keyFirst, addressFirst] <- mapM (const (newIORef [])) [1 .. 7 :: Int]
  -- The key is indexed before a client names it. Named first, the server
  -- indexes it then, and ends the connection (1013, busy) or refuses to
  -- open it if it cannot within its patience. A client closed with no
  -- reason read (@ConnectionClosed@) is Warp's timeout of a silent
  -- connection: 'quietTest'.
  waitFor "the key to be indexed" ((== 200) . fst <$> getJSON env.plain ("/xpub/" <> x.text))
  listeners <-
    sequence
      [ hearing "/events" [] all',
        hearing "/events" [json (EventWatchXPub x.spec)] key,
        hearing "/events" [json (EventWatch [addrOf y [0, 0]])] addressLog,
        hearing "/events" [json (EventFilterLoad bloom)] filtered,
        -- chosen in the URL, before the first event: blocks alone, the
        -- key of an xpub, an address
        hearing "/events?quiet=true" [] quiet,
        hearing ("/events?derive=legacy&xpub=" <> x.text) [] keyFirst,
        hearing ("/events?addresses=" <> T.unpack (at env y [0, 0])) [] addressFirst
      ]
  ref <- newLedger
  other <- newLedger
  let told heard n = waitFor "a client to hear of the events" ((>= n) . length <$> readIORef heard)
      paid who ledger path = do
        txid <- pay env who ledger [(path, 100000)]
        -- one at a time, so that the order of the events is known
        told all' . (+ 1) . length =<< readIORef all'
        maybe (fail "Not a hash") (return . EventTx) (hexToTxHash txid)
  one <- paid x ref [0, 0]
  two <- paid y other [0, 0]
  three <- paid y other [0, 1]
  -- past the gap of the key as it was named, within it since its payment
  four <- paid x ref [0, gap]
  [mined] <- mine env 1
  block <- maybe (fail "Not a hash") (return . EventBlock) (hexToBlockHash mined)
  -- a second block, which every client hears, marks the end: what a
  -- client heard before it is all that it hears of the rest
  [marked] <- mine env 1
  marker <- maybe (fail "Not a hash") (return . EventBlock) (hexToBlockHash marked)
  told all' 6
  told key 4
  told addressLog 3
  told filtered 3
  told quiet 2
  told keyFirst 4
  told addressFirst 3
  mapM_ cancel listeners
  (reverse <$> readIORef all') `shouldReturn` [one, two, three, four, block, marker]
  (reverse <$> readIORef key) `shouldReturn` [one, four, block, marker]
  (reverse <$> readIORef addressLog) `shouldReturn` [two, block, marker]
  (reverse <$> readIORef filtered) `shouldReturn` [three, block, marker]
  (reverse <$> readIORef quiet) `shouldReturn` [block, marker]
  (reverse <$> readIORef keyFirst) `shouldReturn` [one, four, block, marker]
  (reverse <$> readIORef addressFirst) `shouldReturn` [two, block, marker]
  -- from an event on: what came after it
  let since = "/events?after=" <> T.unpack (eventId one)
  again <- newIORef []
  resumed <- hearing since [] again
  told again 5
  cancel resumed
  (reverse <$> readIORef again) `shouldReturn` [two, three, four, block, marker]
  -- and the same without a WebSocket, one event to a line
  streamed <- eventLines env.plain since 4
  map (either error id . eitherDecode . BL.fromStrict) streamed `shouldBe` [two, three, four, block]
  -- the stream too can be of what touches an address
  chosen <- eventLines env.plain (since <> "&addresses=" <> T.unpack (at env y [0, 1])) 2
  map (either error id . eitherDecode . BL.fromStrict) chosen `shouldBe` [three, block]
  fst <$> getJSON env.plain "/events?addresses=nonsense" `shouldReturn` 400
  fst <$> getJSON env.plain "/events?derive=segwit" `shouldReturn` 400
  -- an event that the server does not have, and a hash that is not one
  fst <$> getJSON env.plain ("/events?after=" <> replicate 64 '0') `shouldReturn` 404
  fst <$> getJSON env.plain "/events?after=nonsense" `shouldReturn` 400
  refused <- tryAny (client ("/events?after=" <> replicate 64 '0') (\_ -> return ()))
  either (const True) (const False) refused `shouldBe` True
  -- a command that cannot be read ends the connection, with the reason,
  -- and so does a binary frame. The frame that closes it is read as it
  -- comes, without the answer that the library would send: on a Unix
  -- socket the server is gone by then, and the answer fails.
  let sent message = do
        closed <- client "/events" $ \c -> do
          WS.sendDataMessage c message
          let next =
                WS.receive c >>= \case
                  WS.ControlMessage (WS.Close code why) -> return (code, why)
                  _ -> next
          next
        closed `shouldBe` (1008, "Could not read the command")
  sent (WS.Text "{\"type\":\"nonsense\"}" Nothing)
  sent (WS.Binary "\x06")

-- | The first lines of a stream of events, which has no end: the request
-- is given up once they are there.
eventLines :: Server -> String -> Int -> IO [C8.ByteString]
eventLines server path n = do
  got <- newIORef C8.empty
  let collect chunk = do
        modifyIORef' got (<> chunk)
        enough <- (>= n) . C8.count '\n' <$> readIORef got
        when enough (throwIO (userError "enough"))
  req <- HTTP.parseUrlThrow (server.url <> path)
  let reading r = do
        chunk <- HTTP.brRead (HTTP.responseBody r)
        unless (C8.null chunk) $ collect chunk >> reading r
  _ <- tryAny (HTTP.withResponse req server.manager reading)
  take n . C8.lines <$> readIORef got

-- | A web server that stops ends the requests that it still serves: a
-- stream of events, which never ends by itself, is closed with it. Warp
-- stops only the accepting of connections, so the web server ends the
-- thread of each stream itself: none waits for events of a server that is
-- gone (GHC would kill it with @thread blocked indefinitely in an STM
-- transaction@, which Warp prints).
--
-- The client reads the headers, sent at once, so that the stream is being
-- served, and then reads until the connection is closed, within a bound
-- that stands for never.
stopTest :: (KnownNetwork n) => Env n -> IO ()
stopTest env = withTestLogger $ \logger -> listening $ \(sock, server) -> do
  client <- Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol
  flip finally (Socket.close client) $ do
    withAsync (runWebSocket (webConfig logger env.store) sock) $ \web -> do
      link web
      Socket.connect client (Socket.SockAddrUnix server.socket)
      sendAll client "GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n"
      headers <- readUntil client ("\r\n\r\n" `C8.isInfixOf`) ""
      headers `shouldSatisfy` C8.isPrefixOf "HTTP/1.1 200"
    -- the server is stopped: the connection ends
    closed <- timeout 10000000 (readUntil client (const False) "")
    closed `shouldSatisfy` isJust
  where
    -- what the server sends, until it says enough or closes the
    -- connection
    readUntil c enough got
      | enough got = return got
      | otherwise =
          recv c 4096 >>= \case
            "" -> return got
            more -> readUntil c enough (got <> more)

-- | A stream of events that has nothing to tell for longer than a silent
-- connection may last (@idleTimeout@) stays open, over a WebSocket and as
-- a stream of lines, and tells the next block. Warp closes a connection
-- that sends and receives nothing for that long, a WebSocket as any
-- other unless the server pauses that for it.
--
-- The line stream is read all along, as a client reads it. It hears
-- everything, and first what the fleet kept from before the server
-- started. Warp's timer runs while a piece is being sent, and a send
-- waits while the socket is full: a client that leaves its stream unread
-- is cut at the timeout, which is how Warp lets go of a reader that is
-- gone. Warp 3.4.21 and later wait for the socket to be writable before
-- each send, which a Unix socket is while less than a quarter of its
-- buffer is taken, about 70 lines of events. CI's runs of this test that
-- read the line stream only at the end were cut after 70 lines.
--
-- The sign that the timeout has passed for both streams is a third
-- connection, opened after them, which sends nothing: Warp closes it at
-- its timeout, and the timeouts of the streams, which began before, came
-- first. Then a block is mined, which both must tell. On a failure, the
-- test prints what the line stream got and the last lines of the log.
quietTest :: (KnownNetwork n) => Env n -> IO ()
quietTest env = withTestLog $ \logger logTail -> listening $ \(sock, server) -> do
  lineClient <- unixSocket
  wsClient <- unixSocket
  silent <- unixSocket
  told <- STM.newTVarIO ""
  ended <- STM.newTVarIO False
  let diagnose = do
        got <- STM.readTVarIO told
        hPutStrLn stderr ("--- the line stream got: " <> show got)
        logTail >>= mapM_ (hPutStrLn stderr)
      -- what the line stream sends, kept as it comes, until it ends
      reading =
        recv lineClient 4096 >>= \case
          "" -> return ()
          more -> atomically (STM.modifyTVar' told (<> more)) >> reading
  flip finally (mapM_ Socket.close [lineClient, wsClient, silent]) . flip onException diagnose $
    withAsync (runWebSocket (webConfig logger env.store) {idleTimeout = 2} sock) $ \web -> do
      link web
      Socket.connect lineClient (Socket.SockAddrUnix server.socket)
      sendAll lineClient "GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n"
      headers <- readUntil lineClient ("\r\n\r\n" `C8.isInfixOf`) ""
      atomically (STM.writeTVar told headers)
      headers `shouldSatisfy` C8.isPrefixOf "HTTP/1.1 200"
      withAsync (reading `finally` atomically (STM.writeTVar ended True)) $ \_ -> do
        Socket.connect wsClient (Socket.SockAddrUnix server.socket)
        let opened = WS.runClientWithSocket wsClient "localhost" "/events?quiet=true" WS.defaultConnectionOptions []
        hash <- opened $ \c -> do
          -- nothing to tell, until a connection opened after both streams
          -- is closed for its silence
          Socket.connect silent (Socket.SockAddrUnix server.socket)
          timeout 30000000 (recv silent 4096) `shouldReturn` Just ""
          hash <-
            mine env 1 >>= \case
              [h] -> return (T.encodeUtf8 h)
              hs -> fail ("Unexpected blocks found: " <> show hs)
          let heard = WS.receiveData c >>= \m -> unless (hash `C8.isInfixOf` m) heard
          timeout 30000000 heard `shouldReturn` Just ()
          return hash
        -- the block, or the end of the line stream
        let toldOf = atomically $ do
              got <- STM.readTVar told
              over <- STM.readTVar ended
              STM.check (hash `C8.isInfixOf` got || over)
              return (hash `C8.isInfixOf` got)
        timeout 30000000 toldOf `shouldReturn` Just True
  where
    unixSocket = Socket.socket Socket.AF_UNIX Socket.Stream Socket.defaultProtocol
    readUntil c enough got
      | enough got = return got
      | otherwise =
          recv c 4096 >>= \case
            "" -> return got
            more -> readUntil c enough (got <> more)

-- | Two more stores, each with its own database, syncing from the same
-- node, as members of one fleet on the Redis of the tests, each with a web
-- server. The fleet agrees on the best block; a payment that both stores
-- hear of from the node reaches the pool once, and both answer every
-- question about it alike, with the one time that the pool has for it; and
-- when a block confirms it, the fleet moves there and the pool lets it go.
--
-- The payment is to an extended public key, which the fleet's cache of
-- them takes after the first request about it. Each store must then
-- answer about the key from the cache as it does when asked to answer from
-- its database, with the payment in the pool and after the block: the
-- cache is brought to the block by whichever store moved the tip.
fleetTest :: (KnownNetwork n) => Env n -> IO ()
fleetTest env = member "A" $ \a urlA -> member "B" $ \b urlB -> do
  one <- maybe (fail "The store is not a member of a fleet") return a.fleet
  let x = newXPub env "fleet" DeriveNormal
      q = "?derive=" <> deriveParam x
      addr = "/address/" <> T.unpack (at env x [0, 0])
      xpub = "/xpub/" <> x.text
      paths txid =
        [ addr <> "/balance",
          addr <> "/transactions/full",
          addr <> "/unspent",
          xpub <> q,
          xpub <> "/transactions/full" <> q,
          xpub <> "/unspent" <> q,
          "/mempool",
          "/transaction/" <> T.unpack txid
        ]
      atTip = waitFor "the fleet tip to be the best block of the node" $ do
        best <- bestBlockHash env.node
        tip <- memberTip one
        return (fmap blockHashToHex (tip >>= either (const Nothing) Just . decode) == Just best)
      alike what ps = waitFor what $ do
        fromA <- mapM (getJSON urlA) ps
        fromB <- mapM (getJSON urlB) ps
        return (fromA == fromB && all ((== 200) . fst) fromA)
      -- in the pool at the version that readers read: a transaction that
      -- left keeps its life until the clean-up, three tips later
      inPool txid = do
        let h = fromMaybe (error "bad txid") (hexToTxHash txid)
        life <- redisRun env (Redis.hget (cachePrefix env.net <> "pool:life") (encode h))
        published <- redisRun env (Redis.get (cachePrefix env.net <> "pool:published"))
        return . fromMaybe False $
          L.alive <$> (published >>= fmap fst . C8.readInteger) <*> (life >>= L.readLife)
      listed url = length . arr . snd <$> getJSON url (addr <> "/transactions")
      about =
        [ xpub <> q,
          xpub <> "/balances" <> q,
          xpub <> "/transactions" <> q,
          xpub <> "/transactions/full" <> q,
          xpub <> "/unspent" <> q
        ]
      cachedKey = treeKey (cachePrefix env.net) (layerId initGap gap x.spec)
      -- the cache has the key, at the fleet tip, and each store answers
      -- about it as the other store does
      throughCache what = do
        waitFor ("the cache to have the key, " <> what) $ do
          _ <- getJSON urlA (xpub <> "/balances" <> q)
          has <- redisRun env (Redis.exists cachedKey)
          tip <- memberTip one
          return (has && isJust tip)
        alike ("the two stores to answer alike from the cache, " <> what) about
  waitStore env a
  waitStore env b
  atTip
  -- what each store tells its clients from here on
  heardA <- newIORef []
  heardB <- newIORef []
  let said = \case
        StoreBestBlock h -> "block " <> blockHashToHex h
        StoreMempoolNew t -> "new " <> txHashToHex t
        StoreMempoolDelete t -> "gone " <> txHashToHex t
      -- subscribed once it says so: what comes after is heard
      listen st heard subscribed = withSubscription st.events $ \sub -> do
        putMVar subscribed ()
        forever (receive sub >>= \e -> modifyIORef' heard (said e :))
  subscribedA <- newEmptyMVar
  subscribedB <- newEmptyMVar
  listenA <- async (listen a heardA subscribedA)
  listenB <- async (listen b heardB subscribedB)
  mapM_ takeMVar [subscribedA, subscribedB]
  ref <- newLedger
  txid <- pay env x ref [([0, 0], 100000)]
  waitFor "the pool of the fleet to have the payment" (inPool txid)
  waitFor "both stores to list the payment" $ (== (1, 1)) <$> ((,) <$> listed urlA <*> listed urlB)
  alike "the two stores to answer alike, with the payment in the pool" (paths txid)
  throughCache "with the payment in the pool"
  -- the payment is unconfirmed in the answers, at the time that the pool has
  (_, unconfirmed) <- getJSON urlA ("/transaction/" <> T.unpack txid)
  (unconfirmed ! "block") `shouldSatisfy` \case
    Object o -> KeyMap.member "mempool" o
    _ -> False
  void (mine env 1)
  waitStore env a
  waitStore env b
  atTip
  inPool txid `shouldReturn` False
  alike "the two stores to answer alike, with the payment confirmed" (paths txid)
  throughCache "with the payment confirmed"
  -- both told the same events in the same order: the payment as it
  -- entered the pool, and then the block, which is not told as the
  -- payment leaving
  best <- bestBlockHash env.node
  waitFor "both stores to tell of the block" $ do
    told <- (,) <$> readIORef heardA <*> readIORef heardB
    return (("block " <> best) `elem` fst told && ("block " <> best) `elem` snd told)
  toldA <- reverse <$> readIORef heardA
  toldB <- reverse <$> readIORef heardB
  toldA `shouldBe` toldB
  toldA `shouldBe` ["new " <> txid, "block " <> best]
  cancel listenA
  cancel listenB
  -- and a client that heard of the payment from one takes up on the other
  let since = "/events?after=" <> T.unpack txid
      then' = "{\"type\":\"block\",\"id\":\"" <> T.encodeUtf8 best <> "\"}"
  eventLines urlA since 1 `shouldReturn` [then']
  eventLines urlB since 1 `shouldReturn` [then']
  (_, confirmed) <- getJSON urlB ("/transaction/" <> T.unpack txid)
  (confirmed ! "block") `shouldSatisfy` \case
    Object o -> KeyMap.member "height" o
    _ -> False
  -- /health is worked out when it is asked, and passes once the store
  -- has synced
  waitFor "the health check of a member to pass" ((== 200) . fst <$> getJSON urlA "/health")
  (_, health) <- getJSON urlA "/health"
  -- what the store and each check found, in words
  (health ! "text") `shouldSatisfy` \case
    String t -> "Healthy. It has " `T.isPrefixOf` t && " up to height " `T.isInfixOf` t
    _ -> False
  -- every check of a member of a fleet, each with its words and its data,
  -- and the prices on a network that has them
  filter (/= String "prices") [c ! "type" | c <- arr (health ! "checks")]
    `shouldBe` map String ["service", "node", "blocks", "database", "mempool", "fleet"]
  forM_ (arr (health ! "checks")) $ \c -> do
    (c ! "text") `shouldSatisfy` \case
      String t -> not (T.null t)
      _ -> False
    (c ! "data") `shouldSatisfy` \case
      Object _ -> True
      _ -> False
  -- after a reorganisation with a double spend, both stores answer alike,
  -- with the payment that won and without the one that lost
  let y = newXPub env "fleet-replaced" DeriveNormal
      aboutY = ["/xpub/" <> y.text <> p <> "?derive=" <> deriveParam y | p <- ["", "/transactions", "/unspent"]]
  (coinbaseSpend, cbValue) <- youngCoinbase env (newXPub env "fleet-coinbase" DeriveNormal)
  txA <- coinbaseSpend (at env y [0, 0]) (cbValue - 100000)
  [blockX] <- mine env 1
  header <- rpc env.node "getblockheader" [String blockX]
  parent <- maybe (fail "No parent") return (textField "previousblockhash" header)
  void $ rpc env.node "invalidateblock" [String parent]
  other <- getNewAddress env.node
  void $ generateTo env.node 1 other
  txB <- coinbaseSpend (at env y [0, 1]) (cbValue - 200000)
  void $ mine env 2
  waitStore env a
  waitStore env b
  atTip
  alike "the two stores to answer alike after the reorganisation" (aboutY <> ["/transaction/" <> T.unpack txB])
  (_, txs) <- getJSON urlA (aboutY !! 1)
  mapMaybe (textField "txid") (arr txs) `shouldBe` [txB]
  forM_ [urlA, urlB] $ \url -> fst <$> getJSON url ("/transaction/" <> T.unpack txA) `shouldReturn` 404
  where
    -- Both members and their web servers log through the logger of the
    -- tests, each with its name in front of its lines, so that all lines
    -- are in order in one buffer.
    member who f = withRamDir $ \dir -> do
      let config = env.memberIn dir
          shared = config.logger
          named = shared {push = \line -> shared.push (who <> " " <> line)} :: Logger
      withStore (loggingTo named config) $ \s ->
        listening $ \(sock, server) ->
          withAsync (runWebSocket (webConfig named s) sock) $ \web ->
            link web >> f s server

-- | Wait until a store has the best block of the node.
waitStore :: Env n -> Store n -> IO ()
waitStore env st =
  waitFor "the second store to sync" $ do
    best <- bestBlockHash env.node
    ours <- Q.getBestBlock st.db
    return (fmap blockHashToHex ours == Just best)

-------------------------------------------------------------------------------
-- The caps on what one request names
-------------------------------------------------------------------------------

-- | The lists that a request names are refused past 'maxFullItemCount',
-- with 400 and the words of an offset past the maximum, and taken at it;
-- so is a history of Blockchain.info of more transactions; and a page of
-- the mempool is cut down to 'maxItemCount'. The caps of a store are
-- constants ('maxFullListItems'): this server is given small ones, since
-- a list of 5,001 items does not fit in the head of a request.
capsTest :: forall n. (KnownNetwork n) => Env n -> IO ()
capsTest env = withTestLogger $ \logger -> do
  let x = newXPub env "caps" DeriveNormal
      a = at env x [0, 0]
  -- three transactions of the address, in a block
  replicateM_ 3 (rpc env.node "sendtoaddress" [String a, Number 0.0001])
  void $ mine env 1
  ids <-
    map (\v -> maybe "" id (textField "txid" v)) . arr
      <$> plainJSON env ("/address/" <> T.unpack a <> "/transactions")
  txid <- case ids of
    t : _ | length ids == 3 -> return t
    _ -> fail ("three transactions of the address, not " <> show (length ids))
  best <- maybe "" id . textField "hash" <$> plainJSON env "/block/best"
  today <- utctDay <$> getCurrentTime
  let day d = formatTime defaultTimeLocale "%d-%m-%Y" (addDays d today)
      many n t = T.intercalate "," (replicate n t)
      lists n =
        [ ("addresses", "/address/balances?addresses=" <> many n a),
          ("addresses", "/address/transactions?addresses=" <> many n a),
          ("addresses", "/address/transactions/full?addresses=" <> many n a),
          ("addresses", "/address/unspent?addresses=" <> many n a),
          ("txids", "/transactions?txids=" <> many n txid),
          ("txids", "/transactions/raw?txids=" <> many n txid),
          ("blocks", "/blocks?blocks=" <> many n best),
          ("heights", "/block/heights?heights=" <> many n "1"),
          -- the lists of a wallet counted together
          ("addresses", "/blockchain/balance?active=" <> many (n - 1) a <> "&activeBech32=" <> a),
          ("addresses", "/blockchain/unspent?active=" <> many (n - 1) a <> "&activeP2SH=" <> a),
          ("addresses", "/blockchain/multiaddr?active=" <> many n a),
          ("onlyShow", "/blockchain/multiaddr?active=" <> a <> "&onlyShow=" <> many n a),
          ( "addresses",
            "/blockchain/export-history?active="
              <> many n a
              <> "&start="
              <> T.pack (day (-1))
              <> "&end="
              <> T.pack (day 1)
          )
        ]
      history = "/blockchain/export-history?active=" <> T.unpack a <> "&start=" <> day (-1) <> "&end=" <> day 1
      refused server (what, path) = do
        (code, v) <- getJSON server (T.unpack path)
        (path, code, textField "error" v, textField "message" v)
          `shouldBe` (path, 400, Just "user-error", Just (what <> " exceeded: 4 > 3"))
      taken server (_, path) = do
        (code, _) <- getJSON server (T.unpack path)
        (path, code) `shouldBe` (path, 200)
  withCapped logger defaultWebLimits {maxFullItemCount = 3} $ \server -> do
    mapM_ (refused server) (lists 4)
    mapM_ (taken server) (lists 3)
    -- the same refusal in a form
    (code, v) <- postForm server "/blockchain/multiaddr" [("active", many 4 a)]
    (code, textField "message" v) `shouldBe` (400, Just "addresses exceeded: 4 > 3")
    -- a history of three transactions, at the cap
    h <- getJSON server history
    fmap (length . arr) h `shouldBe` (200, 3)
    -- the reads of protection against key exposure: a parent for each
    -- input, a balance for each address
    let named t = textToAddr t :: Maybe (Address n)
        script t = maybe (fail ("No script for " <> T.unpack t)) return (named t >>= addressToScriptBS)
        nowhere i = OutPoint (TxHash (sha256 ("nowhere" :: C8.ByteString))) i
    payee <- script a
    parent <- maybe (fail "No transaction id") return (hexToTxHash txid)
    payees <- mapM (\i -> script (at env x [0, i])) [1 .. 4]
    let manyInputs, manyPayees :: Tx n
        manyInputs =
          Tx 2 [TxIn (nowhere i) "" (Sequence maxBound) | i <- [0 .. 3]] [TxOut (Satoshi 1000) payee] [] (LockTime 0)
        manyPayees =
          Tx 2 [TxIn (OutPoint parent 0) "" (Sequence maxBound)] [TxOut (Satoshi 1000) p | p <- payees] [] (LockTime 0)
    inputs <- publishAt server "protect=true" manyInputs
    fmap (textField "message") inputs `shouldBe` (400, Just "inputs exceeded: 4 > 3")
    -- the address of the coin spent, and the four paid
    addresses <- publishAt server "protect=true" manyPayees
    fmap (textField "message") addresses `shouldBe` (400, Just "addresses exceeded: 5 > 3")
    -- the exempt list has a cap of its own; past what the head of a
    -- request can hold (50 KiB), Warp refuses it before the store reads
    -- it: 400 in plain text, and the connection closed, often before the
    -- client has read the answer
    exempt <- publishAt server ("protect=true&exempt=" <> many 501 a) manyInputs
    fmap (textField "message") exempt `shouldBe` (400, Just "exempt exceeded: 501 > 500")
    tryAny (publishAt server ("protect=true&exempt=" <> many 2000 a) manyInputs) >>= \case
      Right (overLong, _) -> overLong `shouldBe` 400
      Left _ -> return ()
  withCapped logger defaultWebLimits {maxFullItemCount = 2} $ \server -> do
    (code, v) <- getJSON server history
    (code, textField "message" v) `shouldBe` (400, Just "transactions exceeded: 3 > 2")
  -- a form is read up to the bound of its lists ('maxFormBytes'): at it,
  -- not refused for its size; one byte over, 413. The size is that of the
  -- body as sent, encoded: a cashaddr's @:@ is @%3A@
  withCapped logger defaultWebLimits {maxFullItemCount = 3} $ \server -> do
    let bound = maxFormBytes defaultWebLimits {maxFullItemCount = 3}
        encoded = B.length (renderSimpleQuery False [("active", T.encodeUtf8 a), ("pad", "")])
        formOf size = [("active", a), ("pad", T.replicate (size - encoded) "x")]
    (atBound, _) <- postForm server "/blockchain/multiaddr" (formOf bound)
    atBound `shouldNotBe` 413
    (over, v) <- postForm server "/blockchain/multiaddr" (formOf (bound + 1))
    (over, textField "error" v) `shouldBe` (413, Just "request-too-large")
  -- a height or a number of blocks beyond 32 bits is a height with no
  -- block, and not another one with the low bits of the number
  tip <- maybe 0 numV . field "height" <$> plainJSON env "/block/best"
  let beyond = "4294967296"
      same path other = do
        a1 <- getJSON env.plain path
        a2 <- getJSON env.plain other
        (path, a1) `shouldBe` (path, a2)
  same ("/block/height/" <> beyond) ("/block/height/" <> show (tip + 1))
  same ("/block/heights?heights=" <> beyond) ("/block/heights?heights=" <> show (tip + 1))
  same ("/block/height/" <> beyond <> "/raw") ("/block/height/" <> show (tip + 1) <> "/raw")
  same ("/block/heights?heights=0," <> beyond) "/block/heights?heights=0"
  getJSON env.plain ("/block/height/" <> beyond) `shouldReturn` (200, toJSON ([] :: [Value]))
  same
    ("/transaction/" <> T.unpack txid <> "/after/" <> beyond)
    ("/transaction/" <> T.unpack txid <> "/after/4294967295")
  -- the mempool: limit=0 is the maximum of a page, not all of it
  replicateM_ 2 (rpc env.node "sendtoaddress" [String a, Number 0.0001])
  waitFor "two transactions in the mempool" $ (>= 2) . length . arr <$> plainJSON env "/mempool?limit=0"
  withCapped logger defaultWebLimits {maxItemCount = 1} $ \server ->
    fmap (length . arr) <$> getJSON server "/mempool?limit=0" `shouldReturn` (200, 1)
  void $ mine env 1
  where
    withCapped logger limits go =
      listening $ \(sock, server) ->
        withAsync (runWebSocket (webConfig logger env.store) {limits} sock) $ \web -> link web >> go server

-- | A history of Blockchain.info for days before the first block, or after
-- the last, is empty; only the days of the chain list its transactions.
historyRangeTest :: Env n -> IO ()
historyRangeTest env = do
  today <- utctDay <$> getCurrentTime
  let day d = formatTime defaultTimeLocale "%d-%m-%Y" (addDays d today)
      history s e = "/blockchain/export-history?active=" <> T.unpack env.miner <> "&start=" <> s <> "&end=" <> e
  plainJSON env (history (day 5) (day 6)) `shouldReturn` toJSON ([] :: [Value])
  plainJSON env (history "01-01-1990" "02-01-1990") `shouldReturn` toJSON ([] :: [Value])
  -- the days of the chain still list its transactions
  (not . null . arr <$> plainJSON env (history (day (-1)) (day 1))) `shouldReturn` True

-- | The largest lists and pages that clients send (many addresses,
-- transaction ids and heights, the addresses of a wallet with a filter, a
-- large limit and offset) are answered with the limits of a server that
-- sets none.
productionTest :: Env n -> IO ()
productionTest env = do
  let a = env.miner
      many n t = T.intercalate "," (replicate n t)
  txid <-
    plainJSON env ("/address/" <> T.unpack a <> "/transactions") >>= \v -> case arr v of
      t : _ | Just h <- textField "txid" t -> return h
      _ -> fail "the miner has no transaction"
  forM_
    [ "/address/balances?addresses=" <> many 210 a,
      "/address/transactions?addresses=" <> many 210 a <> "&limit=10000",
      "/address/unspent?addresses=" <> many 210 a <> "&limit=10000",
      "/transactions?txids=" <> many 100 txid,
      "/block/heights?heights=" <> T.intercalate "," [T.pack (show h) | h <- [1 .. 144 :: Int]],
      "/blockchain/multiaddr?active=" <> many 20 a <> "&filter=2",
      "/blockchain/balance?active=" <> many 200 a,
      "/address/" <> a <> "/transactions?offset=50000&limit=10000"
    ]
    $ \path -> do
      (code, _) <- getJSON env.plain (T.unpack path)
      (path, code) `shouldBe` (path, 200)

-------------------------------------------------------------------------------
-- The refusals of the web server, as they were recorded
-------------------------------------------------------------------------------

-- | Send every request of the corpus ("Haskoin.Store.Wire") to a web
-- server of the store, and compare what it refused with what was recorded
-- ('refusalsTest').
wireTest :: (KnownNetwork n) => Env n -> IO ()
wireTest env = do
  samples <- samplesOf env
  let lims = apiLimits defaultWebLimits
      groups = probesOf env.net lims samples
      asks = concat [concatMap mutations (take 1 g) <> concatMap (take 1 . mutations) (drop 1 g) | g <- groups]
  writeIORef env.wire.on True
  mapM_ (sendAsk env.wire env.plain.manager (env.plain.url <> "/")) (asks <> overCaps)
  writeIORef env.wire.on False
  length asks `shouldSatisfy` (> 1000)
  refusalsTest env
  -- a wrong method: 405 with the methods of the path
  seen <- Map.fromList <$> readIORef env.wire.refusals
  fmap (T.take 25) (Map.lookup "DELETE /block/best" seen) `shouldBe` Just "405 Allow: GET, HEAD Cont"

-- | The price service of the tests does not answer (@ticker.invalid@). The
-- ticker is not asked on a test network, which has no price. Once a request
-- needs the history, @\/health@ says that the history check is degraded,
-- and the store stays healthy.
pricesTest :: Env n -> IO ()
pricesTest env = do
  let part k = do
        (_, h) <- getJSON env.plain "/health"
        let prices = [c | c <- arr (h ! "checks"), c ! "type" == String "prices"]
        return (listToMaybe prices >>= key "data" >>= key k, key "ok" h, map (! "degraded") prices)
      notAsked = Just (object ["asked" .= False])
      down = Just (object ["asked" .= True, "up" .= False, "success-age" .= Null])
  waitFor "the store to be healthy" ((== 200) . fst <$> getJSON env.plain "/health")
  (ticker, ok, _) <- part "ticker"
  (ticker, ok) `shouldBe` (notAsked, Just (Bool True))
  void $
    getJSON
      env.plain
      ("/blockchain/export-history?active=" <> T.unpack env.miner <> "&start=01-12-2026&end=01-12-2026")
  -- the price service fails: the check is degraded, and the store healthy
  part "history" >>= (`shouldBe` (down, Just (Bool True), [Bool True]))
  where
    key k = \case
      Object o -> KeyMap.lookup (Key.fromText k) o
      _ -> Nothing

-- | A list one item longer than the cap of a server with the default
-- limits ('maxFullItemCount'). Only heights fit in the head of a request:
-- 5,001 addresses or ids do not, and a form posted to a route has the
-- key of every other form posted to it, which the corpus then drops as
-- answered two ways ('refusalsTest'); 'capsTest' asks those.
overCaps :: [Ask]
overCaps = [Ask {verb = "GET", route = ["block", "heights"], params = [("heights", heights)], payload = Nothing}]
  where
    heights = T.intercalate "," (replicate (fromIntegral defaultWebLimits.maxFullItemCount + 1) "1")

-- | The refusals of the corpus, against those recorded in
-- @test\/data\/wire\/@ for the chain of the test. The corpus is the same
-- in every run ('samplesOf' draws with a seed of its own), so every request
-- recorded is asked again, and each must be refused as it was recorded; a
-- request recorded and not asked is named. With HASKOIN_WIRE_RECORD set,
-- the file is written again from this run instead.
refusalsTest :: Env n -> IO ()
refusalsTest env = do
  seen <- consistent <$> readIORef env.wire.refusals
  let file = "test/data/wire/" <> show env.kind <> ".txt"
  lookupEnv "HASKOIN_WIRE_RECORD" >>= \case
    Just _ -> T.writeFile file (T.unlines [k <> "\n  " <> v | (k, v) <- Map.toAscList seen])
    Nothing -> do
      recorded <- consistent . pairs . T.lines <$> T.readFile file
      let asked = Map.intersectionWith (,) recorded seen
          wrong = [(k, a, b) | (k, (a, b)) <- Map.toList asked, a /= b]
      -- what was recorded is asked again: the corpus is the same in every
      -- run
      take 10 (Map.keys (Map.difference recorded seen)) `shouldBe` []
      take 10 wrong `shouldBe` []
  where
    consistent kvs =
      Map.mapMaybe id (Map.fromListWith (\a b -> if a == b then a else Nothing) [(k, Just v) | (k, v) <- kvs])
    pairs = \case
      k : v : rest -> (k, T.drop 2 v) : pairs rest
      _ -> []

-- | A transaction in hexadecimal, as a node writes it.
txOfHex :: (KnownNetwork n) => Text -> Either String (Tx n)
txOfHex h = maybe (Left "not hexadecimal") decode (decodeHex h)

-- | What the store has to ask about, and what it does not have.
samplesOf :: forall n. (KnownNetwork n) => Env n -> IO (Samples n)
samplesOf env = do
  -- blocks that the chain has whatever the other examples of its
  -- environment did before, in any order: the first, and one of the 150
  -- that it starts with, deeper than any reorganisation of the tests (the
  -- tip and its height would make other requests in each order)
  (_, deep) <- getJSON env.plain "/block/height/100"
  (_, first) <- getJSON env.plain "/block/height/1"
  let key k = \case
        Object o -> KeyMap.lookup (Key.fromText k) o
        _ -> Nothing
      partsOf v = (key "hash" v, key "height" v, key "time" v, key "tx" v)
      only = \case
        Array a | b : _ <- toList a -> b
        v -> v
      text = \case
        Just (String t) -> Just t
        _ -> Nothing
      number :: (Integral i) => Maybe Value -> Maybe i
      number = \case
        Just (Number x) -> Just (truncate x)
        _ -> Nothing
      hashes = \case
        Just (Array a) -> [t | String t <- toList a]
        _ -> []
      (bh, bt, btime, btx) = partsOf (only deep)
      (oh, _, _, otx) = partsOf (only first)
  -- what the store does not have, drawn with a seed of its own, so that
  -- every run asks the same requests ('refusalsTest'); the key one that can
  -- derive its addresses (one at depth 254 or 255 is refused by every
  -- request), the transaction without witnesses, which Bitcoin Cash has none
  -- of
  let drawn g = unGen g (mkQCGen 2026) 30
      (randomBlock, randomTx, randomAddr, randomKey, pubs, h160, refused) =
        drawn $
          (,,,,,,)
            <$> arbitraryBlockHash
            <*> arbitraryTxHash
            <*> arbitraryAddress
            <*> (arbitraryXPubKey `suchThat` \k -> k.depth < 254)
            <*> replicateM 2 (snd <$> arbitraryKeyPair)
            <*> arbitraryHash160
            <*> ((\(t :: Tx n) -> t {witness = []}) <$> arbitraryTx)
  let blocks = mapMaybe (>>= H.hexToBlockHash) [text bh, text oh] <> [randomBlock]
      txids = take 3 (mapMaybe hexToTxHash (hashes btx <> hashes otx)) <> [randomTx]
      height = fromMaybe 0 (number bt)
  return
    Samples
      { blocks,
        heights = [1, height, height + 1000],
        times = maybe [] (\t -> [t, t - 600, 1231006505]) (number btime :: Maybe Word64),
        txids,
        addresses = mapMaybe textToAddr [env.miner] <> [randomAddr],
        xpubs = [(newXPub env "gap" DeriveNormal).spec.key, randomKey],
        categories = take 1 txids <> [randomTx],
        pubKeys = pubs,
        hashes = [h160],
        refused
      }
