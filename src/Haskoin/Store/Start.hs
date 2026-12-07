-- |
-- Module      : Haskoin.Store.Start
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The start of a store: what it follows and where it keeps its fleet's
-- data, found on the machine or started in containers that it owns, for
-- as long as it runs ('withStart'). The decisions are those of
-- "Haskoin.Store.Resolve", pure; this module looks, asks and starts.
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
--    same folder stops here, before it starts anything, with t'StoreLocked'.
--    Everything that a store keeps is in that folder: its database, and
--    its containers' data and sockets (@node\/@,
--    @valkey\/@, @run\/@, @work\/@), so that stores of two networks share
--    nothing, and nothing of one network is read by a store of another.
-- 3. Redis: the one given, or the one on the default port, or none
--    ("Haskoin.Store.Container.RedisChoice").
-- 4. Podman, only for a container to start ("Haskoin.Store.Container"):
--    Valkey first, then the node, each waited for until it is ready, and
--    each stopped cleanly when the store stops, in the reverse order: the
--    node with its RPC @stop@ and a wait with no bound while it flushes,
--    then Valkey, which saves its snapshot.
--
-- = While the store runs
--
-- A container that exits while the store runs stops the store, with what
-- the container said, in t'ContainerStopped': the exit of its process is the
-- event, and the store waits on no clock to find it. A supervisor, such as
-- systemd, starts the store again, which starts its containers again.
--
-- = A store killed
--
-- A store killed with @SIGKILL@ closes, with its process, the owner
-- connection of each of its containers, whose entry point then stops its
-- program as a clean stop does (the ownership of "Haskoin.Store.Container").
-- The next start waits for each such container to finish its stop, then
-- removes it and starts a new one on the same data
-- ('Haskoin.Store.Container.removeStale'): it replaces them, and never
-- takes over a container whose program is stopping. The kernel lets the
-- locks go with the dead process.
module Haskoin.Store.Start
  ( StartConfig (..),
    Started (..),
    withStart,
    ContainerStopped (..),
    StoreLocked (..),
    Search (..),
    findNode,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race, waitAnyCatch)
import Control.Exception (Exception, displayException, throwIO)
import Control.Monad (unless)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (Network (..))
import Haskoin.Bitcoind.Config (NodeNetwork (..), nodeName)
import Haskoin.Bitcoind.Endpoint (Endpoint (..), describeEndpoint)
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
    Credentials (..),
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
    password,
    runBatch,
  )
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Store.Container (ContainerError (..), findPodman, lockDirectory, unlockDirectory)
import Haskoin.Store.Container.Node
  ( Chain (..),
    Node (..),
    NodeConfig (..),
    P2p (..),
    RpcCredentials (..),
    RpcPublished (..),
    chainOf,
    nodeExited,
    withNode,
  )
import Haskoin.Store.Container.RedisChoice (chooseRedis)
import Haskoin.Store.Container.Valkey (Valkey (..), ValkeyConfig (..), withValkey)
import Haskoin.Store.Container (Running (..))
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt, withSource)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Node.Rpc (describeCallFailure, getChainStates)
import Haskoin.Store.Node.Topics (neededTopics, wantedTopics)
import Haskoin.Store.Resolve
  ( FirstStep (..),
    Given (..),
    Look (..),
    NodePlan (..),
    Reading (..),
    RedisPlan (..),
    Refusal (..),
    afterGiven,
    afterLook,
    describeRefusal,
    firstStep,
    lookOfReadings,
    needsPodman,
    networkOfNode,
    redisPlan,
    unvalidatedSnapshot,
  )
import Haskoin.Store.Startup (StartupError (..), makeDataDirectory)
import System.FilePath ((</>))

-- | What the start needs: what the user gave, and what the machine is.
data StartConfig = StartConfig
  { given :: !Given,
    -- | the address of the Redis to use (@--redis-url@), or none: then the
    -- one on the default port, or the store's own Valkey
    redisUrl :: !(Maybe Text),
    -- | the default port of Redis, where the store looks
    -- ('Haskoin.Store.Container.RedisChoice.redisPort'): a test sets
    -- another, so as not to find the machine's own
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
    -- | the port of this machine, on all its addresses, at which the
    -- store's own node takes peers, unless it has peers of @--peer@: none
    -- for the chain's own port, 8333 on Bitcoin, as a node of the user's
    -- would. The program gives none; a test gives a free port, so that its
    -- nodes do not take one another's
    p2pPort :: !(Maybe Int),
    -- | the credentials of the user's own tools on the RPC of the store's
    -- node, published on @127.0.0.1@ only when they are set
    -- (@NODE_RPC_USER@ and @NODE_RPC_PASSWORD@)
    rpcPublished :: !(Maybe RpcCredentials),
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

-- | A container of the store exited while the store ran: which, and its
-- exit, or the exception of the wait.
data ContainerStopped = ContainerStopped !Text !Text
  deriving (Show)

instance Exception ContainerStopped where
  displayException (ContainerStopped which how) =
    T.unpack ("The store's own " <> which <> " stopped while the store ran (" <> how <> "): the store stops too")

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

-- | Start what the store needs, run an action with it, and stop what was
-- started however the action ends: see the head of the module. Each
-- refusal is a t'StartupError' that says what to do.
withStart :: StartConfig -> (Started -> IO a) -> IO a
withStart cfg action = do
  (nodeNet, plan) <- findNode (searchOf cfg)
  net <- maybe (refuse "The network of the node is not one that the store indexes") return (networkOfNode nodeNet)
  logAt LevelInfo logger (describePlan (searchOf cfg) net plan)
  let folder = cfg.dir </> net.name
  makeDataDirectory folder
  bracket (lockStore folder) unlockDirectory $ \_ -> do
    redis <- either (refuse . describeRefusal) return . redisPlan =<< chooseRedis cfg.redisPort cfg.redisUrl
    podman <-
      if needsPodman plan redis
        then Just <$> (findPodman >>= either (refuse . T.pack . show) return)
        else return Nothing
    withRedis podman folder redis $ \url valkeyExit ->
      withFollow podman folder net nodeNet.kind plan $ \follow nodeExit ->
        let exits = [e | Just e <- [valkeyExit, nodeExit]]
            started = Started {network = net, folder, follow, redis = url}
         in if null exits
              then action started
              else either id absurdStop <$> race (action started) (awaitStop exits)
  where
    logger = withSource "Start" cfg.logger
    refuse :: Text -> IO b
    refuse = throwIO . StartupError
    absurdStop :: ContainerStopped -> b
    absurdStop = error "Haskoin.Store.Start: awaitStop returns only by throwing"
    lockStore folder =
      lockDirectory folder "store" >>= \case
        Right lock -> return lock
        Left (DirectoryInUse _) -> throwIO (StoreLocked folder)
        Left e -> refuse (T.pack (show e))
    -- the first container to exit stops the store
    awaitStop exits = do
      (which, end) <- waitAnyCatch (map snd exits) >>= \(a, r) -> return (lookupName a exits, r)
      throwIO (ContainerStopped which (either (T.pack . displayException) (T.pack . show) end))
    lookupName a exits = case [n | (n, e) <- exits, e == a] of
      n : _ -> n
      [] -> "container"
    withRedis podman folder redis go = case (redis, podman) of
      (UseRedis url, _) -> go url Nothing
      (RunValkey, Just p) -> do
        r <-
          withValkey
            ValkeyConfig
              { podman = p,
                dataDir = folder </> "valkey",
                runDir = folder </> "run",
                workDir = folder </> "work",
                maxMemory = Nothing,
                log = logAt LevelInfo (withSource "Valkey" cfg.logger)
              }
            (\v -> go v.url (Just ("Valkey", v.running.exited)))
        either (refuse . T.pack . show) return r
      (RunValkey, Nothing) -> refuse "Haskoin.Store.Start: a Valkey to run without Podman"
    withFollow podman folder net kind plan go = case (plan, podman) of
      (FollowGiven rpc, _) ->
        go FollowNode {rpc, zmq = Nothing, configFile = Nothing, blocks = cfg.nodeBlocks, embedded = False} Nothing
      (FollowFound local, _) ->
        go
          FollowNode
            { rpc = local.rpc,
              zmq = Nothing,
              configFile = configPath local.configFile,
              blocks = Just (maybe local.blocksDirectory id cfg.nodeBlocks),
              embedded = False
            }
          Nothing
      (RunOwn peers, Just p) -> do
        chain <- either (refuse . T.pack . show) return (chainOf net)
        unless (null cfg.nodeBlocks) $
          refuse
            "--node-blocks (or NODE_BLOCKS) names the folder of a node of the user's: \
            \the store's own node has its own"
        let p2p = case peers of
              Just ps -> P2pOnly ps
              Nothing -> P2pPublished "0.0.0.0" (maybe chain.p2pPort id cfg.p2pPort)
            published = (\c -> RpcPublished {port = chain.rpcPort, credentials = c}) <$> cfg.rpcPublished
        r <-
          withNode
            NodeConfig
              { podman = p,
                chain,
                dataDir = folder </> "node",
                runDir = folder </> "run",
                workDir = folder </> "work",
                p2p,
                rpcPublished = published,
                extraArgs = [],
                log = logAt LevelInfo (withSource "Node" cfg.logger)
              }
            ( \n ->
                go
                  FollowNode
                    { rpc =
                        RpcConfig
                          { endpoint = UnixEndpoint n.rpcSocket,
                            credentials = UserPassword n.credentials.user (password n.credentials.password)
                          },
                      zmq = Just ((UnixEndpoint n.zmqSocket, ownTopics kind) :| []),
                      configFile = Nothing,
                      blocks = Just n.blocksDir,
                      embedded = True
                    }
                  (Just ("node", nodeExited n))
            )
        either (refuse . ownNodeFailure p2p) return r
      (RunOwn _, Nothing) -> refuse "Haskoin.Store.Start: a node to run without Podman"
    ownTopics kind = let (t :| ts) = neededTopics kind in t : ts <> wantedTopics kind
    -- a peer-to-peer port that another program holds: the way to run
    -- without one is to name the peers
    ownNodeFailure p2p e
      | P2pPublished _ port <- p2p,
        "already in use" `isInfixOf` show e =
          T.unwords
            [ T.pack (show e) <> ".",
              "The store's own node publishes its peer-to-peer port",
              T.pack (show port),
              "on this machine, and another program holds it, perhaps a node of the user's.",
              "Give --peer (or PEERS) to run the node with those peers alone and no port,",
              "or follow the node that holds the port with --node-rpc."
            ]
      | otherwise = T.pack (show e)

-- | The node decision, with what it needs asked of the nodes.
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

-- | The node that a store follows, as its start decides it, without
-- starting any: the node given, asked what it is, or the user's node,
-- looked for and asked; or the plan to run the store's own. A refusal is
-- a t'StartupError' that says what to do.
findNode :: Search -> IO (NodeNetwork, NodePlan)
findNode cfg = do
  decision <- case firstStep cfg.given of
    Refuse r -> refusal r
    Decided net plan -> return (net, plan)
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
          <> describeCallFailure [getNetworkInfo.name, getBlockchainInfo.name] e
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
  RunOwn peers ->
    T.unwords
      [ "No node of the user's runs",
        if cfg.given.ownNode then "to look for (--own-node):" else "where bitcoin-cli would find it:",
        "the store runs its own, on",
        T.pack net.name <> (if isJust cfg.given.network then "" else ", the default network") <> ",",
        maybe "connected to the network" (const "connected to the peers of --peer alone") peers
      ]
  where
    networkFrom = if isJust cfg.given.network then "" else ", the network that the node runs"
