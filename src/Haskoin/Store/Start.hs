-- |
-- Module      : Haskoin.Store.Start
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The start of a store: the node that it follows and the Redis where it
-- keeps its fleet's data, each told by the settings or found on the
-- machine ('withStart'). The store starts neither: with none to follow,
-- or no Redis, it stops with an error that says what is missing and what
-- to set. The decisions are those of "Haskoin.Store.Resolve", pure; this
-- module looks and asks.
--
-- = In order
--
-- 1. The node: the one given is asked what it is; else the user's node is
--    looked for as its @bitcoin-cli@ finds it ("Haskoin.Bitcoind.Local")
--    and asked; a node that is starting is asked again every @rpcWait@,
--    the second of @bitcoin-cli -rpcwait@, until it says what it is. The
--    network of the store follows, as the head of
--    "Haskoin.Store.Resolve" says.
-- 2. The network's folder in @--dir@, and its lock: a second store on the
--    same folder stops here with t'StoreLocked'. Everything that a store
--    keeps is in that folder, so that stores of two networks share
--    nothing, and nothing of one network is read by a store of another.
--    The lock is the kernel's: a store that dies, even killed, lets it go.
-- 3. Redis: the one given, or the one on the default port
--    ("Haskoin.Store.RedisChoice").
module Haskoin.Store.Start
  ( StartConfig (..),
    Started (..),
    withStart,
    StoreLocked (..),
    Search (..),
    findNode,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (Exception, displayException, throwIO, try)
import Control.Monad (unless)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import GHC.IO.Handle.Lock (LockMode (..), hTryLock, hUnlock)
import Haskoin (Network (..))
import Haskoin.Bitcoind.Config (NodeNetwork (..), nodeName)
import Haskoin.Bitcoind.Endpoint (describeEndpoint)
import Haskoin.Bitcoind.Local
  ( Environment,
    LocalNode (..),
    NodeFacts (..),
    Probe (..),
    configPath,
    describeProbe,
    findDefaultNodes,
    findLocalNode,
    probeLocalNode,
  )
import Haskoin.Bitcoind.Rpc
  ( ChainInfo (..),
    NetworkInfo (..),
    NodeKind (..),
    RpcConfig (..),
    RpcError (..),
    call,
    describeRpcError,
    getBlockchainInfo,
    getNetworkInfo,
    nodeKindOf,
    one,
    runBatch,
  )
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt, withSource)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Node.Rpc (describeCallFailure, describeCallFailureAt, getChainStates)
import Haskoin.Store.RedisChoice (chooseRedis)
import Haskoin.Store.Resolve
  ( FirstStep (..),
    Given (..),
    Look (..),
    NodePlan (..),
    Reading (..),
    Refusal (..),
    afterGiven,
    afterLook,
    describeRefusal,
    firstStep,
    lookOfReadings,
    networkOfNode,
    redisPlan,
    unvalidatedSnapshot,
    withFasterBlocksTime,
  )
import Haskoin.Store.Startup (StartupError (..), makeDataDirectory)
import System.FilePath ((</>))
import System.IO (Handle, IOMode (..), hClose, openFile)
import System.IO.Error (isAlreadyInUseError)

-- | What the start needs: what the user gave, and what the machine is.
data StartConfig = StartConfig
  { given :: !Given,
    -- | the address of the Redis to use (@--redis-url@), or none: then the
    -- one on the default port
    redisUrl :: !(Maybe Text),
    -- | the default port of Redis, where the store looks
    -- ('Haskoin.Store.RedisChoice.redisPort'): a test sets another, so as
    -- not to find the machine's own
    redisPort :: !Int,
    -- | where the user's node is looked for: the home of the user who
    -- runs the store ('Haskoin.Bitcoind.Local.currentEnvironment'); a test
    -- gives a home of its own
    environment :: !Environment,
    -- | the data directory of the store (@--dir@): the network's folder is
    -- made in it
    dir :: !FilePath,
    -- | the blocks folder of the node given or found (@--node-blocks@)
    nodeBlocks :: !(Maybe FilePath),
    -- | the time of the one-minute blocks of a Bitcoin Cash regtest
    -- (@--upgrade2027-activation-time@), or none: then the network's own.
    -- Any other network refuses it ('withFasterBlocksTime')
    fasterBlocksTime :: !(Maybe Word32),
    -- | how long to wait before asking again a node that does not answer
    -- or is starting: one second, as @bitcoin-cli -rpcwait@
    -- ('Haskoin.Store.Manager.Config.StoreClocks')
    rpcWait :: !Int,
    logger :: !Logger
  }

-- | What the store starts with.
data Started = Started
  { -- | its network, given or found
    network :: !Network,
    -- | the network's folder in @--dir@, which the store holds the lock of
    folder :: !FilePath,
    -- | the node that it follows
    follow :: !FollowNode,
    -- | the address of its Redis, as 'Haskoin.Store.Startup.connectRedis'
    -- reads it
    redis :: !String
  }

-- | Another store holds the network's folder.
newtype StoreLocked = StoreLocked FilePath
  deriving (Show)

instance Exception StoreLocked where
  displayException (StoreLocked dir) =
    unwords
      [ "Another haskoin-store runs on",
        dir <> ":",
        "a store of each network has a folder of --dir to itself.",
        "Stop it, or give this one another --dir."
      ]

-- | Find what the store needs, hold the lock of its folder, and run an
-- action with it: see the head of the module. Each refusal is a
-- t'StartupError' that says what to do.
withStart :: StartConfig -> (Started -> IO a) -> IO a
withStart cfg action = do
  (nodeNet, plan) <- findNode (searchOf cfg)
  found <- maybe (refuse "The network of the node is not one that the store indexes") return (networkOfNode nodeNet)
  net <- either refuse return (withFasterBlocksTime cfg.fasterBlocksTime found)
  logAt LevelInfo logger (describePlan (searchOf cfg) net plan)
  let folder = cfg.dir </> net.name
  makeDataDirectory folder
  bracket (lockStore folder) unlockStore $ \_ -> do
    choice <- chooseRedis cfg.redisPort cfg.redisUrl
    redis <- either (refuse . describeRefusal) return (redisPlan cfg.redisPort choice)
    action Started {network = net, folder, follow = followOf plan, redis}
  where
    logger = withSource "Start" cfg.logger
    refuse :: Text -> IO b
    refuse = throwIO . StartupError
    followOf = \case
      FollowGiven rpc -> FollowNode {rpc, zmq = Nothing, configFile = Nothing, blocks = cfg.nodeBlocks}
      FollowFound local ->
        FollowNode
          { rpc = local.rpc,
            zmq = Nothing,
            configFile = configPath local.configFile,
            blocks = Just (maybe local.blocksDirectory id cfg.nodeBlocks)
          }

-- | Take the lock of the network's folder, @store.lock@, or stop with
-- t'StoreLocked' when another store holds it. The lock is the kernel's,
-- so a store that dies lets it go.
lockStore :: FilePath -> IO Handle
lockStore folder =
  -- GHC refuses a second open of a file that the process has open for
  -- writing: a second store in the same process
  try (openFile (folder </> "store.lock") ReadWriteMode) >>= \case
    Left e
      | isAlreadyInUseError e -> throwIO (StoreLocked folder)
      | otherwise -> ioError e
    Right h ->
      hTryLock h ExclusiveLock >>= \case
        True -> return h
        False -> hClose h >> throwIO (StoreLocked folder)

-- | Let the lock of 'lockStore' go.
unlockStore :: Handle -> IO ()
unlockStore h = hUnlock h >> hClose h

-- | What the search for the node to follow needs ('findNode').
data Search = Search
  { given :: !Given,
    environment :: !Environment,
    rpcWait :: !Int,
    logger :: !Logger
  }

-- | The search of a start.
searchOf :: StartConfig -> Search
searchOf cfg = Search {given = cfg.given, environment = cfg.environment, rpcWait = cfg.rpcWait, logger = cfg.logger}

-- | The node that a store follows, as its start decides it: the node
-- given, asked what it is, or the user's node, looked for and asked. A
-- refusal, a node missing among them, is a t'StartupError' that says
-- what to do.
findNode :: Search -> IO (NodeNetwork, NodePlan)
findNode cfg = do
  decision <- case firstStep cfg.given of
    AskGiven rpc -> askFacts cfg rpc >>= either refusal return . afterGiven cfg.given rpc
    LookLocally -> lookLocally cfg >>= either refusal return . (>>= afterLook cfg.given)
  case decision of
    (NodeNetwork BitcoinCore _, FollowGiven rpc) -> checkSnapshot Nothing rpc
    (NodeNetwork BitcoinCore _, FollowFound local) -> checkSnapshot (Just local) local.rpc
    _ -> return ()
  return decision
  where
    -- a node loaded from a snapshot that it has not checked is not
    -- followed ("Haskoin.Store.Resolve"); a Bitcoin Core older than 26
    -- has no getchainstates, and no snapshots
    checkSnapshot local rpc =
      call rpc getChainStates >>= \case
        Right v -> mapM_ (refusal . SnapshotUnvalidated local) (unvalidatedSnapshot v)
        Left (RpcNodeError (-32601) _) -> return ()
        Left e -> throwIO (StartupError (describeCallFailure [getChainStates.name] e))
    refusal :: Refusal -> IO b
    refusal = throwIO . StartupError . describeRefusal

-- | The node of @--node-rpc@, asked what it is: again every @rpcWait@
-- while it does not answer or is starting.
askFacts :: Search -> RpcConfig -> IO NodeFacts
askFacts cfg rpc = waiting cfg "the node of --node-rpc" ask >>= either failed return
  where
    failed e =
      throwIO . StartupError $
        "The node of --node-rpc cannot be asked what it is. "
          <> describeCallFailureAt rpc [getNetworkInfo.name, getBlockchainInfo.name] e
    -- the answer, or the error, or why to ask again
    ask = do
      r <- runBatch rpc ((,) <$> one getNetworkInfo <*> one getBlockchainInfo)
      return $ case r of
        Left e -> judged e
        Right (Left e, _) -> judged e
        Right (_, Left e) -> judged e
        Right (Right info, Right chain) ->
          Right . Right $
            NodeFacts
              { kind = nodeKindOf info,
                subversion = info.subversion,
                version = info.version,
                chain = chain.chain,
                pruned = chain.pruned,
                initialBlockDownload = chain.initialBlockDownload
              }
    judged e = case e of
      RpcCannotConnect _ -> Left (describeRpcError e)
      RpcWarmingUp _ _ -> Left (describeRpcError e)
      _ -> Right (Left e)

-- | Run an action until it gives an answer, every @rpcWait@ while it says
-- why it has none, with the first reason logged.
waiting :: Search -> Text -> IO (Either Text a) -> IO a
waiting cfg what act = do
  said <- newIORef False
  let go =
        act >>= \case
          Right a -> return a
          Left why -> do
            already <- readIORef said
            unless already $ do
              writeIORef said True
              logAt LevelWarn (withSource "Start" cfg.logger) . T.unwords $
                [ "The store waits for",
                  what <> ":",
                  why <> ".",
                  "Asking again every",
                  T.pack (show (cfg.rpcWait `div` 1000)),
                  "ms"
                ]
            threadDelay cfg.rpcWait
            go
  go

-- | Look for the user's node, and ask what answers there: see the head
-- of "Haskoin.Store.Resolve". With a network given, the node of that
-- network ('findLocalNode'). Without, the files read by the rules of each
-- node ('findDefaultNodes'), each reading probed, and the look decided
-- from what answers ('lookOfReadings'). A node that is starting is asked
-- again every @rpcWait@ until it says what it is.
lookLocally :: Search -> IO (Either Refusal Look)
lookLocally cfg = case cfg.given.network of
  Just want -> findLocalNode cfg.environment want >>= either (return . Right . LookRefused) (fmap Right . single)
  Nothing -> do
    readings <- findDefaultNodes cfg.environment
    lookOfReadings
      <$> mapM
        ( \case
            (kind, Left e) -> return (ReadingRefused kind e)
            (kind, Right local) -> Read kind local <$> probe local
        )
        readings
  where
    single local =
      probe local >>= \p -> return $ case p of
        NotRunning _ -> NothingRuns local
        Answering facts -> Found local facts
        OtherNode facts -> Found local facts
        _ -> Unusable local p
    probe local =
      waiting cfg ("the node at " <> T.pack (describeEndpoint local.rpc.endpoint)) $
        probeLocalNode local >>= \p -> return $ case p of
          Starting _ -> Left (describeProbe p)
          _ -> Right p

-- | The plan in one line of the log.
describePlan :: Search -> Network -> NodePlan -> Text
describePlan cfg net = \case
  FollowGiven _ ->
    "Following the node of --node-rpc, on " <> T.pack net.name <> networkFrom
  FollowFound local ->
    T.unwords
      [ "Found the user's node,",
        nodeName local.network.kind,
        "at",
        T.pack (describeEndpoint local.rpc.endpoint),
        "(" <> maybe "its defaults" T.pack (configPath local.configFile) <> "): the store follows it, on",
        T.pack net.name <> networkFrom
      ]
  where
    networkFrom = if isJust cfg.given.network then "" else ", the network that the node runs"
