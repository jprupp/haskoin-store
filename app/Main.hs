{-# LANGUAGE ApplicativeDo #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE RecordWildCards #-}

module Main (main) where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (ExceptionInLinkedThread (..), withAsync)
import Control.Exception (SomeException, fromException, handle, throwIO)
import Control.Monad (when)
import Data.Char (toLower)
import Data.Default (Default (..))
import Data.List (intercalate)
import Data.Maybe (fromMaybe)
import Data.Word (Word32)
import Data.String.Conversions (cs)
import Data.Text qualified as T
import GHC.Conc (getNumProcessors)
import Haskoin
  ( Network (..),
    allNets,
    netByName,
  )
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Log (LogLevel (..), logInfo, withLogger, withSource)
import Haskoin.Store
  ( Store (..),
    StoreConfig (..),
    defaultClocks,
    SettledConfig (..),
    defaultJoinAt,
    WebConfig (..),
    WebLimits (..),
    XPubConfig (..),
    defaultXPubConfig,
    runWeb,
    runWebSocket,
    withStore,
  )
import Haskoin.Store.Common (loopForever)
import Haskoin.Store.Database.Stalls (defaultBackgroundJobs)
import Haskoin.Store.NodeZmq (parseZmqAddress)
import Haskoin.Store.Runtime (runtimeMetrics)
import Haskoin.Store.Startup (StartupError (..), checkReadable, makeDataDirectory)
import Haskoin.Store.Web.Listen (parseMode, systemdSocket, withUnixSocket)
import Haskoin.Store.XPub.Indexer (Settings (..))
import NQE (receive, withSubscription)
import Numeric (showOct)
import Options.Applicative
  ( Mod,
    Parser,
    auto,
    execParser,
    flag,
    fullDesc,
    header,
    help,
    helper,
    hidden,
    info,
    long,
    maybeReader,
    metavar,
    option,
    progDesc,
    short,
    showDefault,
    showDefaultWith,
    strOption,
    switch,
    value,
  )
import System.Directory (getAppUserDataDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitSuccess, exitWith)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.Metrics.StatsD
  ( StatConfig
      ( namespace,
        reportSamples,
        reportStats,
        statsdPort,
        statsdServer
      ),
    defStatConfig,
    withStats,
  )
import System.Posix.Types (FileMode)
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
-- the list.
data Config = Config
  { dir :: !FilePath,
    -- | the folder of the block files; empty for @blocks@ in the folder
    -- of the network in 'dir'
    blocksDir :: !FilePath,
    host :: !String,
    port :: !Int,
    socketPath :: !FilePath,
    socketMode :: !FileMode,
    net :: !String,
    version :: !Bool,
    debug :: !Bool,
    maxPendingTxs :: !Int,
    maxLaggingBlocks :: !Int,
    webLimits :: !WebLimits,
    redisURL :: !String,
    redisMaxXPubs :: !Int,
    xpubWorkers :: !Int,
    xpubWait :: !Int,
    xpubHorizon :: !Int,
    xpubQueue :: !Int,
    foldDepth :: !Word32,
    foldEvery :: !Word32,
    statsd :: !Bool,
    statsdHost :: !String,
    statsdPort :: !Int,
    statsdPrefix :: !String,
    statsdNoEvents :: Bool,
    statsdAggregates :: Bool,
    tickerRefresh :: !Int,
    tickerURL :: !String,
    priceHistoryURL :: !String,
    noBlockchainInfo :: !Bool,
    healthCheckInterval :: !Int,
    accessLog :: !Bool,
    nodeRpc :: !String,
    nodeRpcSocket :: !String,
    nodeZmq :: !String,
    nodeBlocks :: !String,
    ownBlocks :: !Bool,
    tlsCert :: !String,
    tlsKey :: !String,
    bloom :: !Bool,
    noWeb :: !Bool,
    maxOpenFiles :: !Int,
    writeBufferMB :: !Int,
    maxWalMB :: !Int,
    backgroundJobs :: !Int,
    blockCacheMB :: !Int
  }

-- | Read an environment variable with a parser, or return the default if it is unset or invalid.
env :: String -> a -> (String -> Maybe a) -> IO a
env e d p = do
  ms <- lookupEnv e
  return $ fromMaybe d $ p =<< ms

-- | Default configuration, taken from environment variables where set.
defConfig :: IO Config
defConfig = do
  dir <-
    getDir
  blocksDir <-
    env "BLOCKS_DIR" "" pure
  host <-
    env "HOST" "*" pure
  port <-
    env "PORT" 3000 readMaybe
  socketPath <-
    env "SOCKET" "" pure
  socketMode <-
    env "SOCKET_MODE" 0o660 parseMode
  net <-
    env "NET" "bch" pure
  debug <-
    env "DEBUG" False parseBool
  maxPendingTxs <-
    env "MAX_PENDING_TXS" 10000 readMaybe
  maxLaggingBlocks <-
    env "MAX_LAGGING_BLOCKS" 3 readMaybe
  webLimits <-
    getWebLimits
  redisURL <-
    env "REDIS_URL" "redis://localhost:6379" pure
  redisMaxXPubs <-
    env "REDIS_MAX_XPUBS" 10000 readMaybe
  xpubWorkers <-
    env "XPUB_WORKERS" 0 readMaybe
  xpubWait <-
    env "XPUB_WAIT" 10 readMaybe
  xpubHorizon <-
    env "XPUB_HORIZON" 30 readMaybe
  xpubQueue <-
    env "XPUB_QUEUE" 1000 readMaybe
  foldDepth <-
    env "FOLD_DEPTH" 144 readMaybe
  foldEvery <-
    env "FOLD_EVERY" 6 readMaybe
  statsd <-
    env "STATSD" False parseBool
  statsdHost <-
    env "STATSD_HOST" "localhost" pure
  statsdPort <-
    env "STATSD_PORT" 8125 readMaybe
  statsdNoEvents <-
    env "STATSD_NO_EVENTS" False parseBool
  statsdAggregates <-
    env "STATSD_AGGREGATES" False parseBool
  statsdPrefix <-
    env "STATSD_PREFIX" "haskoin_store" pure
  tickerRefresh <-
    env "TICKER_REFRESH" (90 * 1000 * 1000) readMaybe
  tickerURL <-
    env "TICKER_URL" tickerString pure
  priceHistoryURL <-
    env "PRICE_HISTORY_URL" priceHistoryString pure
  noBlockchainInfo <-
    env "NO_BLOCKCHAIN_INFO" False parseBool
  healthCheckInterval <-
    env "HEALTH_CHECK_INTERVAL" 1 readMaybe
  accessLog <-
    env "ACCESS_LOG" False parseBool
  nodeRpc <-
    env "NODE_RPC" "" pure
  nodeRpcSocket <-
    env "NODE_RPC_SOCKET" "" pure
  nodeZmq <-
    env "NODE_ZMQ" "" pure
  nodeBlocks <-
    env "NODE_BLOCKS" "" pure
  ownBlocks <-
    env "OWN_BLOCKS" False parseBool
  bloom <-
    env "BLOOM" True parseBool
  noWeb <-
    env "NO_WEB" False parseBool
  tlsCert <-
    env "TLS_CERT" "" pure
  tlsKey <-
    env "TLS_KEY" "" pure
  maxOpenFiles <-
    env "MAX_OPEN_FILES" 0 readMaybe
  writeBufferMB <-
    env "WRITE_BUFFER_MB" 256 readMaybe
  maxWalMB <-
    env "MAX_WAL_MB" 1024 readMaybe
  -- one RocksDB background job a core, from 2 to 16: RocksDB's own two
  -- let compactions fall behind a fresh sync until it stopped writes
  processors <- getNumProcessors
  backgroundJobs <-
    env "BACKGROUND_JOBS" (defaultBackgroundJobs processors) readMaybe
  blockCacheMB <-
    env "BLOCK_CACHE_MB" 1024 readMaybe
  return Config {version = False, ..}
  where
    tickerString =
      "https://api.blockchain.info/ticker"
    priceHistoryString =
      "https://api.blockchain.info/price/index-series"
    getDir =
      getAppUserDataDirectory "haskoin-store" >>= \d ->
        env "DIR" d pure
    getWebLimits = do
      let d = def :: WebLimits
      maxItemCount <-
        env "MAX_ITEM_COUNT" d.maxItemCount readMaybe
      maxFullItemCount <-
        env "MAX_FULL_ITEM_COUNT" d.maxFullItemCount readMaybe
      maxOffset <-
        env "MAX_OFFSET" d.maxOffset readMaybe
      defItemCount <-
        env "DEF_ITEM_COUNT" d.defItemCount readMaybe
      xpubGap <-
        env "XPUB_GAP" d.xpubGap readMaybe
      xpubGapInit <-
        env "XPUB_GAP_INIT" d.xpubGapInit readMaybe
      blockTimeout <-
        env "BLOCK_TIMEOUT" d.blockTimeout readMaybe
      txTimeout <-
        env "TX_TIMEOUT" d.txTimeout readMaybe
      slowRequest <-
        env "SLOW_REQUEST" d.slowRequest readMaybe
      -- the limit on long requests moves between two a core and sixteen a
      -- core, for requests that wait for the disk: 64 on four cores, twice
      -- the 32 reads in flight at which the disk of a production store gave
      -- its most (README, Overload). Two a core, not one: a request spends
      -- part of its time in RocksDB and Redis, off its core, and a slot
      -- handed to a thread that has yet to run is idle until it does.
      cores <- getNumCapabilities
      maxRequests <-
        env "MAX_REQUESTS" (fromIntegral (16 * cores)) readMaybe
      minRequests <-
        env "MIN_REQUESTS" (fromIntegral (2 * cores)) readMaybe
      targetDelay <-
        env "TARGET_DELAY" d.targetDelay readMaybe
      requestQueue <-
        env "REQUEST_QUEUE" d.requestQueue readMaybe
      requestWait <-
        env "REQUEST_WAIT" d.requestWait readMaybe
      return WebLimits {..}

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
  blocksDir <-
    strOption $
      metavar "DIRECTORY"
        <> long "blocks-dir"
        <> helpEnv
          "BLOCKS_DIR"
          ( unwords
              [ "Folder of the block files of the store, in the format of the nodes",
                "(default: blocks in the folder of the network)"
              ]
          )
        <> value c.blocksDir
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
  socketMode <-
    option (maybeReader parseMode) $
      metavar "MODE"
        <> long "socket-mode"
        <> helpEnv "SOCKET_MODE" "Permissions of the Unix socket, in octal"
        <> showDefaultWith (\m -> '0' : showOct m "")
        <> value c.socketMode
  net <-
    strOption $
      metavar netNames
        <> long "net"
        <> short 'n'
        <> helpEnv "NET" "Network to connect to"
        <> showDefault
        <> value c.net
  version <-
    switch $
      long "version"
        <> short 'v'
        <> help "Show version"
  debug <-
    flag c.debug True $
      long "debug"
        <> helpEnv "DEBUG" "Show debug messages"
  maxPendingTxs <-
    option auto $
      metavar "COUNT"
        <> long "max-pending-txs"
        <> helpEnv
          "MAX_PENDING_TXS"
          ( unwords
              [ "Most transactions of the node's mempool asked for and not taken in yet,",
                "past which pending-txs of the health check is not ok"
              ]
          )
        <> showDefault
        <> value c.maxPendingTxs
  maxLaggingBlocks <-
    option auto $
      metavar "COUNT"
        <> long "max-lagging-blocks"
        <> helpEnv "MAX_LAGGING_BLOCKS" "Maximum number of unindexed blocks"
        <> showDefault
        <> value c.maxLaggingBlocks
  noWeb <-
    flag c.noWeb True $
      long "noweb"
        <> helpEnv "NO_WEB" "Disable web server"
  webLimits <- do
    maxItemCount <-
      option auto $
        metavar "COUNT"
          <> long "max-item-count"
          <> helpEnv "MAX_ITEM_COUNT" "Hard limit for simple listings (0 = inf)"
          <> showDefault
          <> value c.webLimits.maxItemCount
    maxFullItemCount <-
      option auto $
        metavar "COUNT"
          <> long "max-full-item-count"
          <> helpEnv "MAX_FULL_ITEM_COUNT" "Hard limit for full listings (0 = inf)"
          <> showDefault
          <> value c.webLimits.maxFullItemCount
    maxOffset <-
      option auto $
        metavar "OFFSET"
          <> long "max-offset"
          <> helpEnv "MAX_OFFSET" "Hard limit for offsets (0 = inf)"
          <> showDefault
          <> value c.webLimits.maxOffset
    defItemCount <-
      option auto $
        metavar "COUNT"
          <> long "def-item-count"
          <> helpEnv "DEF_ITEM_COUNT" "Soft default limit (0 = inf)"
          <> showDefault
          <> value c.webLimits.defItemCount
    xpubGap <-
      option auto $
        metavar "GAP"
          <> long "xpub-gap"
          <> helpEnv "XPUB_GAP" "Max gap for xpub queries"
          <> showDefault
          <> value c.webLimits.xpubGap
    xpubGapInit <-
      option auto $
        metavar "GAP"
          <> long "xpub-gap-init"
          <> helpEnv "XPUB_GAP_INIT" "Max gap for empty xpubs"
          <> showDefault
          <> value c.webLimits.xpubGapInit
    blockTimeout <-
      option auto $
        metavar "SECONDS"
          <> long "block-timeout"
          <> helpEnv "BLOCK_TIMEOUT" "Block lag health timeout"
          <> showDefault
          <> value c.webLimits.blockTimeout
    txTimeout <-
      option auto $
        metavar "SECONDS"
          <> long "tx-timeout"
          <> helpEnv "TX_TIMEOUT" "Last tx received health timeout"
          <> showDefault
          <> value c.webLimits.txTimeout
    slowRequest <-
      option auto $
        metavar "SECONDS"
          <> long "slow-request"
          <> helpEnv "SLOW_REQUEST" "Warn in the log of requests that take this long (0 = never)"
          <> showDefault
          <> value c.webLimits.slowRequest
    maxRequests <-
      option auto $
        metavar "INT"
          <> long "max-requests"
          <> helpEnv
            "MAX_REQUESTS"
            ( unwords
                [ "Most long requests (lists, whole blocks, xpubs) answered at once;",
                  "the limit adapts below this; the default is sixteen a core (0 = no limit)"
                ]
            )
          <> showDefault
          <> value c.webLimits.maxRequests
    minRequests <-
      option auto $
        metavar "INT"
          <> long "min-requests"
          <> helpEnv
            "MIN_REQUESTS"
            "Fewest long requests answered at once, where the limit starts; the default is two a core"
          <> showDefault
          <> value c.webLimits.minRequests
    targetDelay <-
      option auto $
        metavar "MILLISECONDS"
          <> long "target-delay"
          <> helpEnv
            "TARGET_DELAY"
            "Lower the limit on long requests when threads wait longer than this for a core"
          <> showDefault
          <> value c.webLimits.targetDelay
    requestQueue <-
      option auto $
        metavar "INT"
          <> long "request-queue"
          <> helpEnv "REQUEST_QUEUE" "Long requests that may wait for a slot; more are refused"
          <> showDefault
          <> value c.webLimits.requestQueue
    requestWait <-
      option auto $
        metavar "SECONDS"
          <> long "request-wait"
          <> helpEnv "REQUEST_WAIT" "Refuse a long request that has waited this long for a slot"
          <> showDefault
          <> value c.webLimits.requestWait
    return WebLimits {..}
  redisURL <-
    strOption $
      metavar "URL"
        <> long "redis-url"
        <> helpEnv "REDIS_URL" "Redis of the fleet: its tip, mempool and xpub cache"
        <> showDefault
        <> value c.redisURL
  redisMaxXPubs <-
    option auto $
      metavar "COUNT"
        <> long "redis-max-xpubs"
        <> helpEnv "REDIS_MAX_XPUBS" "Size of the xpub cache in Redis, at least 1"
        <> showDefault
        <> value c.redisMaxXPubs
  xpubWorkers <-
    option auto $
      metavar "COUNT"
        <> long "xpub-workers"
        <> helpEnv "XPUB_WORKERS" "Threads that index xpubs into the cache (0 for one per core)"
        <> showDefault
        <> value c.xpubWorkers
  xpubWait <-
    option auto $
      metavar "SECONDS"
        <> long "xpub-wait"
        <> helpEnv "XPUB_WAIT" "Most seconds a request waits for an xpub to be indexed"
        <> showDefault
        <> value c.xpubWait
  xpubHorizon <-
    option auto $
      metavar "SECONDS"
        <> long "xpub-horizon"
        <> helpEnv "XPUB_HORIZON" "Take no job for an xpub that would be indexed later than this"
        <> showDefault
        <> value c.xpubHorizon
  xpubQueue <-
    option auto $
      metavar "COUNT"
        <> long "xpub-queue"
        <> helpEnv "XPUB_QUEUE" "Most xpubs that requests wait for in the queue of the indexer"
        <> showDefault
        <> value c.xpubQueue
  foldDepth <-
    option auto $
      metavar "BLOCKS"
        <> long "fold-depth"
        <> helpEnv "FOLD_DEPTH" "Blocks the tip layer keeps above the settled files, 100 at least"
        <> showDefault
        <> value c.foldDepth
  foldEvery <-
    option auto $
      metavar "BLOCKS"
        <> long "fold-every"
        <> helpEnv "FOLD_EVERY" "Blocks that each fold moves into the settled files"
        <> showDefault
        <> value c.foldEvery
  statsd <-
    flag c.statsd True $
      long "statsd"
        <> helpEnv "STATSD" "Enable statsd metrics"
  statsdHost <-
    strOption $
      metavar "HOSTNAME"
        <> long "statsd-host"
        <> helpEnv "STATSD_HOST" "Host to send statsd metrics"
        <> showDefault
        <> value c.statsdHost
  statsdPort <-
    option auto $
      metavar "PORT"
        <> long "statsd-port"
        <> helpEnv "STATSD_PORT" "Port to send statsd metrics"
        <> showDefault
        <> value c.statsdPort
  statsdPrefix <-
    strOption $
      metavar "PREFIX"
        <> long "statsd-prefix"
        <> helpEnv "STATSD_PREFIX" "Prefix for statsd metrics"
        <> showDefault
        <> value c.statsdPrefix
  statsdNoEvents <-
    flag c.statsdNoEvents True $
      long "statsd-no-events"
        <> helpEnv "STATSD_NO_EVENTS" "Do not report individual events to statsd"
  statsdAggregates <-
    flag c.statsdAggregates True $
      long "statsd-aggregates"
        <> helpEnv "STATSD_AGGREGATES" "Send statistical aggregate reports to statsd every second"
  tickerRefresh <-
    option auto $
      metavar "MICROSECONDS"
        <> long "ticker-refresh"
        <> helpEnv "TICKER_REFRESH" "How often to retrieve price information"
        <> showDefault
        <> value c.tickerRefresh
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
  healthCheckInterval <-
    option auto $
      metavar "SECONDS"
        <> long "health-check-interval"
        <> helpEnv "HEALTH_CHECK_INTERVAL" "Seconds between health checks; there is one at each new block too"
        <> showDefault
        <> value c.healthCheckInterval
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
              [ "Follow this full node over its JSON-RPC: take its best chain and its mempool, unchecked,",
                "and publish transactions through it. Needed, with --node-zmq"
              ]
          )
        <> value c.nodeRpc
  nodeRpcSocket <-
    strOption $
      metavar "PATH"
        <> long "node-rpc-socket"
        <> helpEnv
          "NODE_RPC_SOCKET"
          "Send the requests of --node-rpc through this Unix socket, in place of the host and port of its URL"
        <> value c.nodeRpcSocket
  nodeZmq <-
    strOption $
      metavar "ADDRESS"
        <> long "node-zmq"
        <> helpEnv
          "NODE_ZMQ"
          ( unwords
              [ "Where the node of --node-rpc publishes over ZeroMQ (its -zmqpubhashtx and -zmqpubhashblock),",
                "such as tcp://127.0.0.1:28332 or ipc:///run/node/zmq.sock: the store hears of a transaction",
                "and of a block as the node takes them. Needed with --node-rpc, and needs it"
              ]
          )
        <> value c.nodeZmq
  nodeBlocks <-
    strOption $
      metavar "DIR"
        <> long "node-blocks"
        <> helpEnv
          "NODE_BLOCKS"
          ( unwords
              [ "The blocks folder of the node of --node-rpc, which the store reads in place and keeps no",
                "block files of its own. Without it, a node on this machine is found by its log path, and",
                "the store refuses to start if it cannot read the node's files; a node on another machine",
                "makes the store keep its own files in --blocks-dir"
              ]
          )
        <> value c.nodeBlocks
  ownBlocks <-
    flag c.ownBlocks True $
      long "own-blocks"
        <> helpEnv
          "OWN_BLOCKS"
          ( unwords
              [ "Keep block files of the store's own in --blocks-dir, taken over the node's RPC, even when",
                "the node is on this machine: a second copy of the chain"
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
  noBloom <-
    switch $
      long "no-bloom"
        <> helpEnv "BLOOM=false" "No RocksDB Bloom filters on the data that is read by key, which are on by default"
  -- it was the way to turn them on, and commands that have it must still
  -- start
  _ <- switch (long "bloom" <> hidden)
  maxOpenFiles <-
    option auto $
      metavar "COUNT"
        <> long "max-open-files"
        <> helpEnv "MAX_OPEN_FILES" "Table files that RocksDB keeps open (0 = all of them)"
        <> showDefault
        <> value c.maxOpenFiles
  writeBufferMB <-
    option auto $
      metavar "MB"
        <> long "write-buffer-mb"
        <> helpEnv "WRITE_BUFFER_MB" "RocksDB memtable budget across all column families in MiB (0 = unlimited)"
        <> showDefault
        <> value c.writeBufferMB
  maxWalMB <-
    option auto $
      metavar "MB"
        <> long "max-wal-mb"
        <> helpEnv
          "MAX_WAL_MB"
          ( unwords
              [ "RocksDB write-ahead log size in MiB that forces flushes so old",
                "log files can be deleted (0 = RocksDB default)"
              ]
          )
        <> showDefault
        <> value c.maxWalMB
  backgroundJobs <-
    option auto $
      metavar "COUNT"
        <> long "background-jobs"
        <> helpEnv
          "BACKGROUND_JOBS"
          ( unwords
              [ "RocksDB threads for flushes and compactions together",
                "(default: one a core, from 2 to 16; 0 = RocksDB default of two)"
              ]
          )
        <> showDefault
        <> value c.backgroundJobs
  blockCacheMB <-
    option auto $
      metavar "MB"
        <> long "block-cache-mb"
        <> helpEnv
          "BLOCK_CACHE_MB"
          ( unwords
              [ "RocksDB block cache of data blocks in MiB, shared by all column",
                "families; index and filter blocks stay outside it with their open",
                "tables (0 = RocksDB default of 32 MiB per column family)"
              ]
          )
        <> showDefault
        <> value c.blockCacheMB
  pure
    Config
      { bloom = c.bloom && not noBloom,
        ..
      }

-- | Network by name.
networkReader :: String -> Either String Network
networkReader s =
  case netByName s of
    Just net -> Right net
    Nothing -> Left ("--net " <> s <> ": unknown network; use one of " <> intercalate ", " (map (.name) allNets))

-- | Parse the command line and run the store. The store follows a node,
-- and needs its RPC and its ZeroMQ socket (@--node-rpc@ with @--node-zmq@):
-- without them it refuses to start
-- ('Haskoin.Store.Manager.Node.nodeMode').
--
-- A mistake of configuration, or something that the store needs and does
-- not find (Redis, a free port, a database that no other store holds), is
-- printed as one message that says what to do, and the program exits with
-- status 1 ("Haskoin.Store.Startup").
main :: IO ()
main = handle startupError $ do
  c <- execParser . opts =<< defConfig
  when c.version $ do
    putStrLn haskoinStoreVersion
    exitSuccess
  -- the cache of xpubs cannot be turned off: its size is all that is set
  when (c.redisMaxXPubs < 1) $
    misconfigured "--redis-max-xpubs (or REDIS_MAX_XPUBS) must be at least 1"
  -- the store follows a node: until it can run one of its own, it needs
  -- one to follow
  when (null c.nodeRpc && null c.nodeZmq) $
    misconfigured . T.unwords $
      [ "The store follows a node, and needs its RPC (--node-rpc or NODE_RPC)",
        "and its ZeroMQ socket (--node-zmq or NODE_ZMQ): give both"
      ]
  -- the ZeroMQ socket announces, and what it announces is fetched over
  -- the RPC: a store follows a node by both
  when (not (null c.nodeZmq) && null c.nodeRpc) $
    misconfigured . T.unwords $
      [ "--node-zmq (or NODE_ZMQ) needs --node-rpc (or NODE_RPC):",
        "what the node publishes is fetched over its RPC"
      ]
  when (not (null c.nodeRpc) && null c.nodeZmq) $
    misconfigured . T.unwords $
      [ "--node-rpc (or NODE_RPC) needs --node-zmq (or NODE_ZMQ):",
        "the store follows a node by what it publishes, and asks nothing on a clock"
      ]
  when (not (null c.nodeZmq)) $
    either (misconfigured . T.pack) (const (return ())) (parseZmqAddress c.nodeZmq)
  when (not (null c.nodeBlocks) && c.ownBlocks) $
    misconfigured . T.unwords $
      [ "--node-blocks (or NODE_BLOCKS) and --own-blocks (or OWN_BLOCKS) cannot be given together:",
        "the store reads the node's files, or keeps its own"
      ]
  case (c.tlsCert, c.tlsKey) of
    ("", "") -> return ()
    ("", _) -> misconfigured "--tls-key needs --tls-cert: give both, or neither for plain HTTP"
    (_, "") -> misconfigured "--tls-cert needs --tls-key: give both, or neither for plain HTTP"
    (certificate, key) -> checkReadable "--tls-cert" certificate >> checkReadable "--tls-key" key
  run c
  where
    misconfigured = throwIO . StartupError
    -- also from a thread linked to this one, which wraps what it throws
    startupError e = case startupOf e of
      Just (StartupError msg) -> do
        hPutStrLn stderr ("haskoin-store: " <> T.unpack msg)
        exitWith (ExitFailure 1)
      Nothing -> throwIO e
    startupOf :: SomeException -> Maybe StartupError
    startupOf e = case fromException e of
      Just s -> Just s
      Nothing -> case fromException e of
        Just (ExceptionInLinkedThread _ inner) -> startupOf inner
        Nothing -> Nothing
    opts c =
      info (helper <*> config c) $
        fullDesc
          <> progDesc "Bitcoin (BCH & BTC) block chain index with HTTP API"
          <> Options.Applicative.header
            ("haskoin-store version " <> haskoinStoreVersion)

-- | Run the store with the web server, or without it if disabled, until killed.
-- Data goes in a directory named after the network inside the data directory.
run :: Config -> IO ()
run cfg =
  withLogger level $ \logger -> do
    net <- either (throwIO . StartupError . T.pack) return $ networkReader cfg.net
    with_stats logger net $ \stats -> do
      let dir = cfg.dir </> net.name
      logInfo (withSource "haskoin-store" logger) $
        "Creating working directory (if not found): " <> cs dir
      makeDataDirectory dir
      run_store logger net stats dir $ \store ->
        if cfg.noWeb
          then withSubscription store.pub $ \sub ->
            loopForever (receive sub)
          else run_web logger stats store
  where
    run_store logger net stats dir =
      withStore
        StoreConfig
          { db = dir </> "db",
            blocks = if null cfg.blocksDir then dir </> "blocks" else cfg.blocksDir,
            -- where haskoin-store-bootstrap leaves the settled files
            settled =
              Just
                SettledConfig
                  { folder = dir </> "settled",
                    depth = cfg.foldDepth,
                    every = cfg.foldEvery,
                    joinAt = defaultJoinAt
                  },
            net = net,
            redis = Just cfg.redisURL,
            gap = cfg.webLimits.xpubGap,
            initGap = cfg.webLimits.xpubGapInit,
            redisMaxXPubs = cfg.redisMaxXPubs,
            xpubs =
              defaultXPubConfig
                { indexer =
                    defaultXPubConfig.indexer
                      { workers = cfg.xpubWorkers,
                        wait = cfg.xpubWait * 1000000,
                        horizon = cfg.xpubHorizon * 1000000,
                        room = cfg.xpubQueue
                      }
                },
            mirrorRoom = Mirror.defaultRoom,
            followRpc = if null cfg.nodeRpc then Nothing else Just cfg.nodeRpc,
            followRpcSocket = if null cfg.nodeRpcSocket then Nothing else Just cfg.nodeRpcSocket,
            followZmq = if null cfg.nodeZmq then Nothing else Just cfg.nodeZmq,
            followBlocks = if null cfg.nodeBlocks then Nothing else Just cfg.nodeBlocks,
            ownBlocks = cfg.ownBlocks,
            clocks = defaultClocks,
            stats = stats,
            bloom = cfg.bloom,
            maxOpenFiles = if cfg.maxOpenFiles > 0 then Just cfg.maxOpenFiles else Nothing,
            writeBufferSize =
              if cfg.writeBufferMB > 0
                then Just (cfg.writeBufferMB * 1024 * 1024)
                else Nothing,
            maxWalSize =
              if cfg.maxWalMB > 0
                then Just (cfg.maxWalMB * 1024 * 1024)
                else Nothing,
            backgroundJobs = if cfg.backgroundJobs > 0 then Just cfg.backgroundJobs else Nothing,
            blockCache =
              if cfg.blockCacheMB > 0
                then Just (cfg.blockCacheMB * 1024 * 1024)
                else Nothing,
            logger = logger
          }
    run_web logger stats store = do
      activated <- systemdSocket
      case activated of
        Just sock -> do
          logInfo logger "Web server on the socket that systemd passed"
          runWebSocket conf sock
        Nothing
          | null cfg.socketPath -> runWeb conf
          | otherwise -> withUnixSocket cfg.socketPath cfg.socketMode $ \sock -> do
              logInfo logger $ "Web server on the Unix socket " <> T.pack cfg.socketPath
              runWebSocket conf sock
      where
        conf =
          WebConfig
            { host = cfg.host,
              port = cfg.port,
              store = store,
              limits = cfg.webLimits,
              maxPendingTxs = cfg.maxPendingTxs,
              maxLaggingBlocks = cfg.maxLaggingBlocks,
              version = haskoinStoreVersion,
              stats = stats,
              tickerRefresh = cfg.tickerRefresh,
              tickerURL = cfg.tickerURL,
              priceHistoryURL = cfg.priceHistoryURL,
              noBlockchainInfo = cfg.noBlockchainInfo,
              healthCheckInterval = cfg.healthCheckInterval,
              accessLog = cfg.accessLog,
              nodeRpc = if null cfg.nodeRpc then Nothing else Just cfg.nodeRpc,
              nodeRpcSocket = if null cfg.nodeRpcSocket then Nothing else Just cfg.nodeRpcSocket,
              -- both or neither, which 'main' checked
              tls = case (cfg.tlsCert, cfg.tlsKey) of
                ("", _) -> Nothing
                (_, "") -> Nothing
                (certificate, key) -> Just (certificate, key),
              logger = withSource "Web" logger
            }
    with_stats logger net go
      | cfg.statsd = do
          logInfo (withSource "Main" logger) $
            "Sending stats to "
              <> T.pack cfg.statsdHost
              <> ":"
              <> cs (show cfg.statsdPort)
              <> " with prefix: "
              <> T.pack cfg.statsdPrefix
          withStats
            defStatConfig
              { statsdServer = cfg.statsdHost,
                statsdPort = cfg.statsdPort,
                namespace = cfg.statsdPrefix <> "." <> net.name,
                reportSamples = not cfg.statsdNoEvents,
                reportStats = cfg.statsdAggregates
              }
            -- the metrics of the garbage collector, beside those of the store
            (\stats -> withAsync (runtimeMetrics (withSource "Runtime" logger) stats) (\_ -> go (Just stats)))
      | otherwise = go Nothing
    level
      | cfg.debug = LevelDebug
      | otherwise = LevelInfo
