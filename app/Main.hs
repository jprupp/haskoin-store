{-# LANGUAGE ApplicativeDo #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE RecordWildCards #-}

module Main (main) where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (ExceptionInLinkedThread (..), withAsync)
import Control.Concurrent.STM (atomically, newTVarIO, readTVarIO, writeTVar)
import Control.Exception
  ( AsyncException (UserInterrupt),
    SomeException,
    bracket,
    displayException,
    fromException,
    handle,
    throwIO,
  )
import Control.Monad (forM_, when)
import Data.Char (toLower, toUpper)
import Data.List (intercalate, isInfixOf)
import Data.Streaming.Network (bindPortTCP)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Database.Redis qualified as Redis
import Haskoin
  ( KnownNetwork,
    Network,
    SomeNetwork,
    allNets,
    netByName,
    withNetwork,
  )
import Haskoin.Bitcoind.Local (currentEnvironment)
import Haskoin.Store
  ( FollowNode (..),
    Store (..),
    StoreClocks (..),
    StoreConfig (..),
    WebConfig (..),
    WebLimits (..),
    defaultClocks,
    defaultWebLimits,
    laggingBlocks,
    readBlockLimit,
    runWebSocket,
    withStore,
  )
import Haskoin.Store.Check (checkFolders, databasesOf)
import Haskoin.Store.Common (loopForever)
import Haskoin.Store.Data (Check (..), PreparationHealth (..), PreparePhase (..), preparationCheck)
import Haskoin.Store.Database.Version (folderRefusal)
import Haskoin.Store.Follow (defaultKeep)
import Haskoin.Store.Log (LogLevel (..), Logger, logInfo, logWarn, withLogger, withSource)
import Haskoin.Store.Node.Rpc (parseRpcUrl)
import Haskoin.Store.Notify (notifyReady)
import Haskoin.Store.Prepare
  ( DatabaseRefused,
    PrepareConfig (..),
    PrepareFailed,
    RebuildNeeded,
    askAgain,
    newAsk,
    prepare,
  )
import Haskoin.Store.RedisChoice (redisPort)
import Haskoin.Store.Resolve (Given (..), fasterBlocksTimeOf, nodeNetworkFor, withFasterBlocksTime)
import Haskoin.Store.Runtime (runtimeMetrics)
import Haskoin.Store.Settled.Build.Machine (raiseOpenFiles)
import Haskoin.Store.Start (StartConfig (..), Started (..), StoreLocked, withStart)
import Haskoin.Store.Startup (StartupError (..), checkReadable, explainListen, stopOnTerminate)
import Haskoin.Store.Web.Listen (systemdSocket, withUnixSocket)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), servePreparing)
import NQE (receive, withSubscription)
import Network.Socket (Socket, close)
import Options.Applicative
  ( Mod,
    Parser,
    auto,
    eitherReader,
    execParser,
    flag,
    fullDesc,
    header,
    help,
    helper,
    info,
    long,
    metavar,
    option,
    optional,
    progDesc,
    short,
    showDefault,
    strOption,
    switch,
    value,
  )
import System.Directory (getAppUserDataDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitSuccess, exitWith)
import System.IO (hPutStrLn, stderr)
import System.Metrics.StatsD
  ( StatConfig
      ( namespace,
        reportSamples,
        reportStats,
        statsdPort,
        statsdServer
      ),
    Stats,
    defStatConfig,
    withStats,
  )
import Text.Read (readMaybe)

-- | Version of the package, set at build time.
haskoinStoreVersion :: String

#ifdef CURRENT_PACKAGE_VERSION
haskoinStoreVersion = CURRENT_PACKAGE_VERSION
#else
haskoinStoreVersion = "Unavailable"
#endif

-- | Command line configuration. Each field has a command line option and an
-- environment variable that sets its default; run @haskoin-store --help@ for
-- the list. What has no option is fixed, by a constant of the module that
-- uses it (the README's Configuration names them).
data Config = Config
  { dir :: !FilePath,
    host :: !String,
    port :: !Int,
    socketPath :: !FilePath,
    -- | the network, or none: then that of the node that the store
    -- follows
    net :: !(Maybe String),
    version :: !Bool,
    -- | check the database's files and exit, starting nothing else
    checkDatabase :: !Bool,
    debug :: !Bool,
    webLimits :: !WebLimits,
    redisURL :: !(Maybe String),
    noXPubCache :: !Bool,
    -- | where to send metrics, if anywhere: none are sent without it
    statsdHost :: !(Maybe String),
    statsdPort :: !Int,
    tickerURL :: !String,
    priceHistoryURL :: !String,
    noBlockchainInfo :: !Bool,
    accessLog :: !Bool,
    nodeRpc :: !String,
    nodeBlocks :: !String,
    -- | the time of the one-minute blocks of a Bitcoin Cash regtest, in
    -- seconds since the epoch, as given
    activationTime :: !(Maybe Integer),
    tlsCert :: !String,
    tlsKey :: !String,
    noWeb :: !Bool,
    -- | taken and ignored: the size of a cache of RocksDB, which the store
    -- no longer has
    blockCacheMB :: !(Maybe Int),
    -- | delete a database of an older version and build it again, rather
    -- than refuse it ("Haskoin.Store.Database.Version")
    replaceOldDatabase :: !Bool
  }

-- | Read an environment variable with a parser, or give the default if it
-- is unset or empty. A value that the parser refuses stops the store with
-- the name of the variable and the value: a mistyped port or size is the
-- operator's mistake, and the default in its place would run a store that
-- they did not configure.
-- The value of a variable that can hold a secret ('secretVariables') is
-- not shown.
env :: String -> a -> (String -> Maybe a) -> IO a
env e d p = envReading e d (maybe (Left Nothing) Right . p)

-- | 'env' with a parser that says why it refuses a value: the reason ends
-- the message.
envWhy :: String -> a -> (String -> Either String a) -> IO a
envWhy e d p = envReading e d (either (Left . Just) Right . p)

envReading :: String -> a -> (String -> Either (Maybe String) a) -> IO a
envReading e d p =
  lookupEnv e >>= \case
    Nothing -> return d
    Just "" -> return d
    Just text -> either (throwIO . StartupError . badVariable e text) return (p text)

-- | The message for a value of an environment variable that cannot be
-- read, with the reason if the parser gave one.
badVariable :: String -> String -> Maybe String -> Text
badVariable name text why =
  T.pack . unwords $
    [ "The environment variable",
      name,
      "cannot be read:",
      if name `elem` secretVariables then "its value, not shown here," else show text,
      "is not a value of the option that it sets (see --help)."
    ]
      <> maybe [] (\w -> [capital w <> "."]) why
      <> ["Correct it, or unset it for the default."]
  where
    capital (c : rest) = toUpper c : rest
    capital [] = []

-- | The variables that can hold a password: the URL of the node's RPC,
-- and the URL of Redis.
secretVariables :: [String]
secretVariables = ["NODE_RPC", "REDIS_URL"]

-- | Default configuration, taken from environment variables where set.
defConfig :: IO Config
defConfig = do
  dir <-
    getDir
  host <-
    env "HOST" "*" pure
  port <-
    env "PORT" 3000 readMaybe
  socketPath <-
    env "SOCKET" "" pure
  net <-
    lookupEnv "NET"
  debug <-
    env "DEBUG" False parseBool
  webLimits <-
    getWebLimits
  redisURL <-
    lookupEnv "REDIS_URL"
  noXPubCache <-
    env "NO_XPUB_CACHE" False parseBool
  statsdHost <-
    env "STATSD_HOST" Nothing (Just . Just)
  statsdPort <-
    env "STATSD_PORT" 8125 readMaybe
  tickerURL <-
    env "TICKER_URL" tickerString pure
  priceHistoryURL <-
    env "PRICE_HISTORY_URL" priceHistoryString pure
  noBlockchainInfo <-
    env "NO_BLOCKCHAIN_INFO" False parseBool
  accessLog <-
    env "ACCESS_LOG" False parseBool
  nodeRpc <-
    env "NODE_RPC" "" pure
  nodeBlocks <-
    env "NODE_BLOCKS" "" pure
  activationTime <-
    env "UPGRADE2027_ACTIVATION_TIME" Nothing (fmap Just . readMaybe)
  noWeb <-
    env "NO_WEB" False parseBool
  tlsCert <-
    env "TLS_CERT" "" pure
  tlsKey <-
    env "TLS_KEY" "" pure
  blockCacheMB <-
    env "BLOCK_CACHE_MB" Nothing (fmap Just . readMaybe)
  replaceOldDatabase <-
    env "REPLACE_OLD_DATABASE" False parseBool
  return Config {version = False, checkDatabase = False, ..}
  where
    tickerString =
      "https://api.blockchain.info/ticker"
    priceHistoryString =
      "https://api.blockchain.info/price/index-series"
    getDir =
      getAppUserDataDirectory "haskoin-store" >>= \d ->
        env "DIR" d pure
    getWebLimits = do
      let d = defaultWebLimits
      xpubGap <-
        env "XPUB_GAP" d.xpubGap readMaybe
      xpubMaxAddresses <-
        env "XPUB_MAX_ADDRESSES" d.xpubMaxAddresses readMaybe
      blockTimeout <-
        envWhy "BLOCK_TIMEOUT" d.blockTimeout readBlockLimit
      txTimeout <-
        env "TX_TIMEOUT" d.txTimeout readMaybe
      -- the limit on long requests moves between two a core
      -- (@Haskoin.Store.Web.minRequestsPerCore@) and sixteen a core, for
      -- requests that wait for the disk (docs/monitoring.md, Overload)
      cores <- getNumCapabilities
      maxRequests <-
        env "MAX_REQUESTS" (fromIntegral (16 * cores)) readMaybe
      return
        d
          { xpubGap = xpubGap,
            xpubMaxAddresses = xpubMaxAddresses,
            blockTimeout = blockTimeout,
            txTimeout = txTimeout,
            maxRequests = maxRequests
          }

-- | Names of the supported networks, separated by pipes.
netNames :: String
netNames = intercalate "|" $ map (.name) allNets

-- | Parse a boolean from @yes@, @true@, @on@, @1@ or their opposites, ignoring case.
parseBool :: String -> Maybe Bool
parseBool str = case map toLower str of
  "yes" -> Just True
  "true" -> Just True
  "on" -> Just True
  "1" -> Just True
  "no" -> Just False
  "false" -> Just False
  "off" -> Just False
  "0" -> Just False
  _ -> Nothing

-- | The help of an option, with the environment variable that sets its
-- default: every option has one, and someone who runs the store in a
-- container reads the help to find its name.
helpEnv :: String -> String -> Mod f a
helpEnv name text = help (text <> " [env: " <> name <> "]")

-- | Command line parser, with defaults from the given configuration.
config :: Config -> Parser Config
config c = do
  dir <-
    strOption $
      metavar "DIRECTORY"
        <> long "dir"
        <> short 'd'
        <> helpEnv "DIR" "Data directory"
        <> showDefault
        <> value c.dir
  host <-
    strOption $
      metavar "ADDRESS"
        <> long "host"
        <> helpEnv "HOST" "Network address to bind"
        <> showDefault
        <> value c.host
  port <-
    option auto $
      metavar "PORT"
        <> long "port"
        <> helpEnv "PORT" "REST API listening port"
        <> showDefault
        <> value c.port
  socketPath <-
    strOption $
      metavar "PATH"
        <> long "socket"
        <> helpEnv "SOCKET" "Listen on a Unix socket at this path instead of host and port"
        <> value c.socketPath
  net <-
    fmap (maybe c.net Just) . optional . strOption $
      metavar netNames
        <> long "net"
        <> short 'n'
        <> helpEnv
          "NET"
          ( unwords
              [ "Network to index. Without it, that of the node that the store follows, as the node says"
              ]
          )
  version <-
    switch $
      long "version"
        <> short 'v'
        <> help "Show version"
  checkDatabase <-
    switch $
      long "check-database"
        <> help
          ( unwords
              [ "Read the files of the database of the network (of each network in --dir, without --net) and",
                "compare them with their checksums, print each damaged file and the result, and exit: 0 if all",
                "are sound, 1 if not. Starts no node, Redis or web server, and is safe beside a running store.",
                "Files changed in place are not covered"
              ]
          )
  debug <-
    flag c.debug True $
      long "debug"
        <> helpEnv "DEBUG" "Show debug messages"
  noWeb <-
    flag c.noWeb True $
      long "noweb"
        <> helpEnv "NO_WEB" "Disable web server"
  webLimits <- do
    xpubGap <-
      option auto $
        metavar "GAP"
          <> long "xpub-gap"
          <> helpEnv "XPUB_GAP" "Max gap for xpub queries"
          <> showDefault
          <> value c.webLimits.xpubGap
    xpubMaxAddresses <-
      option auto $
        metavar "INT"
          <> long "xpub-max-addresses"
          <> helpEnv
            "XPUB_MAX_ADDRESSES"
            ( "Most addresses of an xpub that a request reads, of both chains, used and unused; "
                <> "more is refused with 400 (0 = no limit)"
            )
          <> showDefault
          <> value c.webLimits.xpubMaxAddresses
    blockTimeout <-
      option (eitherReader readBlockLimit) $
        metavar "SECONDS"
          <> long "block-timeout"
          <> helpEnv
            "BLOCK_TIMEOUT"
            ( unwords
                [ "Seconds since the best block past which the check blocks of /health fails, as given;",
                  "without it, the limit follows the chain: 4 hours on Bitcoin, 8 hours on Bitcoin Cash,",
                  "90 minutes on Bitcoin Cash once it has switched to one-minute blocks, and none on regtest;",
                  "-1 means no limit on any network"
                ]
            )
          <> value c.webLimits.blockTimeout
    txTimeout <-
      option auto $
        metavar "SECONDS"
          <> long "tx-timeout"
          <> helpEnv
            "TX_TIMEOUT"
            "Seconds without a transaction or a block past which the check mempool of /health is degraded"
          <> showDefault
          <> value c.webLimits.txTimeout
    maxRequests <-
      option auto $
        metavar "INT"
          <> long "max-requests"
          <> helpEnv
            "MAX_REQUESTS"
            ( unwords
                [ "Most long requests (lists, whole blocks, xpubs) answered at once;",
                  "the limit adapts below this, from two a core; the default is sixteen a core (0 = no limit)"
                ]
            )
          <> showDefault
          <> value c.webLimits.maxRequests
    return
      c.webLimits
        { xpubGap = xpubGap,
          xpubMaxAddresses = xpubMaxAddresses,
          blockTimeout = blockTimeout,
          txTimeout = txTimeout,
          maxRequests = maxRequests
        }
  redisURL <-
    fmap (maybe c.redisURL Just) . optional . strOption $
      metavar "URL"
        <> long "redis-url"
        <> helpEnv
          "REDIS_URL"
          ( unwords
              [ "Redis of the fleet: its tip, mempool and xpub cache. Without it, the Redis that answers on",
                "port 6379 of this machine; with none there, the store does not start"
              ]
          )
  noXPubCache <-
    flag c.noXPubCache True $
      long "no-xpub-cache"
        <> helpEnv "NO_XPUB_CACHE" "Do not use the xpub cache: make each xpub from the database"
  statsdHost <-
    fmap (maybe c.statsdHost Just) . optional . strOption $
      metavar "HOSTNAME"
        <> long "statsd-host"
        <> helpEnv "STATSD_HOST" "Send metrics to StatsD on this host; none are sent without it"
  statsdPort <-
    option auto $
      metavar "PORT"
        <> long "statsd-port"
        <> helpEnv "STATSD_PORT" "Port to send statsd metrics"
        <> showDefault
        <> value c.statsdPort
  tickerURL <-
    strOption $
      metavar "URL"
        <> long "ticker-url"
        <> helpEnv "TICKER_URL" "Blockchain.info price ticker URL"
        <> showDefault
        <> value c.tickerURL
  priceHistoryURL <-
    strOption $
      metavar "URL"
        <> long "price-history-url"
        <> helpEnv "PRICE_HISTORY_URL" "Blockchain.info price history URL"
        <> showDefault
        <> value c.priceHistoryURL
  noBlockchainInfo <-
    flag c.noBlockchainInfo True $
      long "no-blockchain-info"
        <> helpEnv "NO_BLOCKCHAIN_INFO" "Disable Blockchain.info-style API endpoints"
  accessLog <-
    flag c.accessLog True $
      long "access-log"
        <> helpEnv "ACCESS_LOG" "Log every request, with the address of the client and the time it took"
  nodeRpc <-
    strOption $
      metavar "URL"
        <> long "node-rpc"
        <> helpEnv
          "NODE_RPC"
          ( unwords
              [ "Follow this full node over its JSON-RPC, http://USER:PASSWORD@HOST:PORT/: take its best chain",
                "and its mempool, unchecked, and publish transactions through it. It must run on this machine,",
                "or its blocks folder be mounted here (--node-blocks), with files that the store can read, and",
                "publish over ZeroMQ on an address that the store reaches: the store asks it where. Without it,",
                "the store follows the node that bitcoin-cli would reach; with none there, it does not start"
              ]
          )
        <> value c.nodeRpc
  nodeBlocks <-
    strOption $
      metavar "DIR"
        <> long "node-blocks"
        <> helpEnv
          "NODE_BLOCKS"
          ( unwords
              [ "The blocks folder of the node that the store follows, which the store reads in place: it keeps no",
                "block files of its own and writes none. Without it, the folder of the node's configuration,",
                "or that of its log path. The store refuses to start if it cannot read the node's files"
              ]
          )
        <> value c.nodeBlocks
  activationTime <-
    fmap (maybe c.activationTime Just) . optional . option auto $
      metavar "SECONDS"
        <> long "upgrade2027-activation-time"
        <> helpEnv
          "UPGRADE2027_ACTIVATION_TIME"
          ( unwords
              [ "Bitcoin Cash regtest only: the time, in seconds since the epoch, when the one-minute blocks of the",
                "May 2027 upgrade begin, the same as the -upgrade2027activationtime that the node is started with.",
                "Any other network refuses it. Without it, the time of the network"
              ]
          )
  tlsCert <-
    strOption $
      metavar "FILE"
        <> long "tls-cert"
        <> helpEnv "TLS_CERT" "Serve HTTPS with this certificate chain, in PEM; needs --tls-key"
        <> value c.tlsCert
  tlsKey <-
    strOption $
      metavar "FILE"
        <> long "tls-key"
        <> helpEnv "TLS_KEY" "Private key of the certificate of --tls-cert, in PEM"
        <> value c.tlsKey
  blockCacheMB <-
    option (Just <$> auto) $
      metavar "MB"
        <> long "block-cache-mb"
        <> helpEnv
          "BLOCK_CACHE_MB"
          ( unwords
              [ "Ignored: the size of a cache of RocksDB, which the store no longer uses.",
                "It is taken so that a configuration that has it still starts"
              ]
          )
        <> value c.blockCacheMB
  replaceOldDatabase <-
    flag c.replaceOldDatabase True $
      long "replace-old-database"
        <> helpEnv
          "REPLACE_OLD_DATABASE"
          ( unwords
              [ "Delete a database of an older version, which no migration converts, and build it again from",
                "the node's files, as long as a first start; without it, the store refuses such a database.",
                "A database of a newer version is always refused"
              ]
          )
  pure Config {..}

-- | Network by name.
networkReader :: String -> Either String SomeNetwork
networkReader s =
  case netByName s of
    Just net -> Right net
    Nothing -> Left ("--net " <> s <> ": unknown network; use one of " <> intercalate ", " (map (.name) allNets))

-- | What the name of every metric that the store sends to StatsD starts
-- with, before the network: @haskoin_store.btc@ on Bitcoin.
statsdPrefix :: String
statsdPrefix = "haskoin_store"

-- | Whether the store sends each sample of a metric to StatsD as it is
-- taken: yes, and the StatsD server works out the statistics.
statsdSamples :: Bool
statsdSamples = True

-- | Whether the store also works out statistics of each metric every
-- second and sends them to StatsD (@reportStats@ of statsd-rupp): no.
statsdAggregates :: Bool
statsdAggregates = False

-- | Parse the command line and run the store. What the store follows and
-- where it keeps its fleet's data is found or started at its start
-- ("Haskoin.Store.Start"): with no argument at all, the user's node and
-- the Redis of the default port, which must run: the store starts
-- neither.
--
-- A mistake of configuration, or something that the store needs and does
-- not find (a node, Redis, a free port, a database that no other store
-- holds), is printed as one message that says what to do, and the program
-- exits with status 1 ("Haskoin.Store.Startup"). So is the loss of the
-- connection to Redis while the store runs, and a Redis that refuses a
-- write because it is full, with what to do about it. A reorganisation
-- deeper than the store keeps ends it with status 75, to be started again
-- and to build its database from nothing ("Haskoin.Store.Prepare").
main :: IO ()
main = handle startupError $ do
  -- SIGTERM, which systemd and Podman send, stops the store as SIGINT does
  _ <- stopOnTerminate
  -- the most open files that the system allows, before anything is open:
  -- the reader of the node's files and the database keep theirs open
  _ <- raiseOpenFiles
  c <- execParser . opts =<< defConfig
  when c.version $ do
    putStrLn haskoinStoreVersion
    exitSuccess
  when c.checkDatabase $ do
    name <- case c.net of
      Nothing -> return Nothing
      Just n -> either (throwIO . StartupError . T.pack) (return . Just . (.name)) (networkReader n)
    found <- databasesOf c.dir name
    folders <- either (throwIO . StartupError . T.pack) return found
    (output, sound) <- checkFolders folders
    mapM_ putStrLn output
    if sound then exitSuccess else exitWith (ExitFailure 1)
  case (c.tlsCert, c.tlsKey) of
    ("", "") -> return ()
    ("", _) -> misconfigured "--tls-key needs --tls-cert: give both, or neither for plain HTTP"
    (_, "") -> misconfigured "--tls-cert needs --tls-key: give both, or neither for plain HTTP"
    (certificate, key) -> checkReadable "--tls-cert" certificate >> checkReadable "--tls-key" key
  run c
  where
    misconfigured = throwIO . StartupError
    -- A stop that was asked for (SIGINT, or SIGTERM by stopOnTerminate)
    -- has unwound the program and closed what it had open: it is a
    -- success. Left to the runtime of GHC, it would end by sending SIGINT
    -- to itself again, which the first process of a container ignores,
    -- and exit with 255, which systemd and Podman take for a failure.
    startupError e
      | Just UserInterrupt <- fromException e = exitSuccess
    -- EX_CONFIG of sysexits: the units do not restart it
    -- (RestartPreventExitStatus=78), since only the operator can settle it
    startupError e
      | Just why <- refusedOf e = do
          hPutStrLn stderr ("haskoin-store: " <> why)
          exitWith (ExitFailure 78)
    -- EX_TEMPFAIL of sysexits: a reorganisation deeper than the store
    -- keeps left the marker @rebuild@, and the next start builds the
    -- database again from nothing ("Haskoin.Store.Prepare"); the units
    -- start it again
    startupError e
      | Just (s :: RebuildNeeded) <- rebuildOf e = do
          hPutStrLn
            stderr
            ( "haskoin-store: "
                <> displayException s
                <> " The store stops, to build its database again at its next start."
            )
          exitWith (ExitFailure 75)
    startupError e = case startupOf e of
      Just msg -> do
        hPutStrLn stderr ("haskoin-store: " <> msg)
        exitWith (ExitFailure 1)
      Nothing -> throwIO e
    -- a folder found damaged while the store runs stops it from the
    -- thread of the folds, which is linked to this one
    refusedOf :: SomeException -> Maybe String
    refusedOf e
      | Just (ExceptionInLinkedThread _ inner) <- fromException e = refusedOf inner
      | Just (s :: DatabaseRefused) <- fromException e = Just (displayException s)
      | otherwise = fromException e >>= folderRefusal
    rebuildOf :: SomeException -> Maybe RebuildNeeded
    rebuildOf e
      | Just (ExceptionInLinkedThread _ inner) <- fromException e = rebuildOf inner
      | otherwise = fromException e
    startupOf :: SomeException -> Maybe String
    startupOf e
      | Just (StartupError msg) <- fromException e = Just (T.unpack msg)
      | Just (s :: StoreLocked) <- fromException e = Just (displayException s)
      | Just (s :: PrepareFailed) <- fromException e = Just (displayException s)
      -- Redis is a hard dependency: a store that loses it stops, and
      -- whatever runs it starts it again
      | Just Redis.ConnectionLost <- fromException e =
          Just "Redis closed its connection to the store: the store stops, and runs again once started with Redis"
      -- a thread linked to this one wraps what it throws
      | Just (ExceptionInLinkedThread _ inner) <- fromException e = startupOf inner
      -- a Redis at its maxmemory refuses the writes of every store of the
      -- fleet, and none frees memory then: a person must
      | "OOM command not allowed" `isInfixOf` show e =
          Just . unwords $
            [ "Redis is full: it refused a write of the store, being at its maxmemory with no xpub cache",
              "entry left to evict. The shared mempool, and any key of another application on this Redis,",
              "fill it. Raise its maxmemory. Redis said:",
              show e
            ]
      | otherwise = Nothing
    opts c =
      info (helper <*> config c) $
        fullDesc
          <> progDesc "Bitcoin (BCH & BTC) block chain index with HTTP API"
          <> Options.Applicative.header
            ("haskoin-store version " <> haskoinStoreVersion)

-- | What the user gave that decides what the store follows, from the
-- command line: each value checked, with what is wrong said in words.
givenOf :: Config -> Either Text Given
givenOf c = do
  network <- case c.net of
    Nothing -> Right Nothing
    Just name -> do
      net <- either (Left . T.pack) Right (networkReader name)
      maybe (Left ("--net " <> T.pack name <> ": no node of the store runs that network")) (Right . Just) $
        nodeNetworkFor net
  node <-
    if null c.nodeRpc
      then Right Nothing
      else Just <$> parseRpcUrl c.nodeRpc
  Right Given {network, node}

-- | The time of the one-minute blocks that the user gave, checked: a time
-- that is not one, or a network given that is not Bitcoin Cash regtest,
-- is refused here, before the store looks for its node.
activationOf :: Config -> Either Text (Maybe Word32)
activationOf c = do
  time <- traverse fasterBlocksTimeOf c.activationTime
  case c.net of
    Nothing -> Right ()
    Just name -> do
      net <- either (Left . T.pack) Right (networkReader name)
      () <$ withFasterBlocksTime time net
  Right time

-- | Run the store with the web server, or without it if disabled, until
-- killed, on what its start found. Its data goes in a folder of
-- the data directory named after the network.
run :: Config -> IO ()
run cfg =
  withLogger level $ \logger -> do
    forM_ cfg.blockCacheMB $ \_ ->
      logWarn
        logger
        "Ignored: --block-cache-mb (or BLOCK_CACHE_MB). The store has no block cache any more, and the option can go"
    given <- either (throwIO . StartupError) return (givenOf cfg)
    fasterBlocksTime <- either (throwIO . StartupError) return (activationOf cfg)
    environment <- currentEnvironment
    let start =
          StartConfig
            { given,
              redisUrl = T.pack <$> cfg.redisURL,
              redisPort = redisPort,
              environment,
              dir = cfg.dir,
              nodeBlocks = if null cfg.nodeBlocks then Nothing else Just cfg.nodeBlocks,
              fasterBlocksTime,
              rpcWait = defaultClocks.rpcWait,
              logger
            }
    withStart start $ \started ->
      with_stats logger started.network $ \stats ->
        listening logger $ \listener ->
          -- the network is a type from here on: what follows is written
          -- for any network, and runs for the one that the store has
          withNetwork started.network $ \net -> do
            -- with an empty database, the node's initial download first,
            -- while the socket of the web server answers that the store is
            -- not ready
            preparing net started listener logger
            run_store net logger started stats $ \store -> case listener of
              Nothing -> withSubscription store.pub $ \sub -> loopForever (receive sub)
              Just sock -> run_web logger stats started store sock
  where
    -- The socket of the web server, which listens from before the
    -- preparation to the end: passed by systemd, a Unix socket, or the
    -- host and port. Nothing with --noweb.
    listening logger go
      | cfg.noWeb = go Nothing
      | otherwise =
          systemdSocket >>= \case
            Just sock -> do
              logInfo logger "Web server on the socket that systemd passed"
              go (Just sock)
            Nothing
              | null cfg.socketPath ->
                  explainListen address $ \bound ->
                    bracket (bindPortTCP cfg.port (fromString cfg.host)) close $ \sock -> do
                      bound
                      logInfo logger ("Web server on " <> address)
                      go (Just sock)
              | otherwise -> withUnixSocket cfg.socketPath $ \sock -> do
                  logInfo logger $ "Web server on the Unix socket " <> T.pack cfg.socketPath
                  go (Just sock)
      where
        address = T.pack cfg.host <> ":" <> T.pack (show cfg.port)
    preparing :: (KnownNetwork n) => Network n -> Started -> Maybe Socket -> Logger -> IO ()
    preparing net started listener logger = do
      state <-
        newTVarIO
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
      ask <- newAsk
      let serve = case listener of
            Nothing -> pure ()
            Just sock ->
              servePreparing
                PreparingWeb
                  { net,
                    version = haskoinStoreVersion,
                    tls = tlsOf,
                    refresh = askAgain ask state
                  }
                sock
                state
          said p = do
            before <- readTVarIO state
            atomically (writeTVar state p)
            -- the log has what the store does at each change of phase, and
            -- not each count or step: the bootstrap logs its steps itself
            when (before.phase /= p.phase) $
              logInfo prepLogger (preparationCheck p).text
          prepLogger = withSource "Prepare" logger
      withAsync serve $ \_ ->
        prepare
          PrepareConfig
            { net,
              folder = started.folder,
              node = started.follow,
              keep = defaultKeep,
              ask,
              rpcWait = defaultClocks.rpcWait,
              replaceOld = cfg.replaceOldDatabase,
              logger = prepLogger,
              report = said,
              ready = notifyReady
            }
    run_store :: (KnownNetwork n) => Network n -> Logger -> Started -> Maybe Stats -> (Store n -> IO a) -> IO a
    run_store net logger started stats =
      withStore
        StoreConfig
          { folder = started.folder,
            keep = defaultKeep,
            net,
            redis = Just started.redis,
            gap = cfg.webLimits.xpubGap,
            maxAddresses = cfg.webLimits.xpubMaxAddresses,
            xpubCache = not cfg.noXPubCache,
            follow = Just started.follow,
            clocks = defaultClocks,
            stats = stats,
            logger = logger
          }
    run_web :: (KnownNetwork n) => Logger -> Maybe Stats -> Started -> Store n -> Socket -> IO ()
    run_web logger stats started store sock = runWebSocket conf sock
      where
        conf =
          WebConfig
            { host = cfg.host,
              port = cfg.port,
              store = store,
              limits = cfg.webLimits,
              maxLaggingBlocks = laggingBlocks,
              version = haskoinStoreVersion,
              stats = stats,
              tickerURL = cfg.tickerURL,
              priceHistoryURL = cfg.priceHistoryURL,
              noBlockchainInfo = cfg.noBlockchainInfo,
              accessLog = cfg.accessLog,
              nodeRpc = Just started.follow.rpc,
              tls = tlsOf,
              -- Warp's own default
              idleTimeout = 30,
              logger = withSource "Web" logger,
              wrapReads = return
            }
    -- both or neither, which 'main' checked
    tlsOf = case (cfg.tlsCert, cfg.tlsKey) of
      ("", _) -> Nothing
      (_, "") -> Nothing
      (certificate, key) -> Just (certificate, key)
    with_stats logger net go = case cfg.statsdHost of
      Nothing -> go Nothing
      Just statsdHost -> do
        logInfo (withSource "Main" logger) $
          "Sending stats to "
            <> T.pack statsdHost
            <> ":"
            <> T.pack (show cfg.statsdPort)
            <> " with prefix: "
            <> T.pack statsdPrefix
        withStats
          defStatConfig
            { statsdServer = statsdHost,
              statsdPort = cfg.statsdPort,
              namespace = statsdPrefix <> "." <> net.name,
              reportSamples = statsdSamples,
              reportStats = statsdAggregates
            }
          -- the metrics of the garbage collector, beside those of the store
          (\stats -> withAsync (runtimeMetrics (withSource "Runtime" logger) stats) (\_ -> go (Just stats)))
    level
      | cfg.debug = LevelDebug
      | otherwise = LevelInfo
