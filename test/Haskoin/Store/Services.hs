-- |
-- Module      : Haskoin.Store.Services
-- Stability   : experimental
--
-- The services of the store's tests: Valkey, and the regtest nodes of
-- Bitcoin Core and Bitcoin Cash Node, with one interface and two ways to
-- run them, chosen once for the whole suite ('backend'):
--
-- * 'Processes': the flake names the programs by environment variables
--   ('programVariables'), which hold their full paths in the store; each
--   service is a plain process of its program, in a folder of its own
--   ("Test.Process"). This is the way inside @nix build@, whose sandbox has
--   no network and no Podman, and in @nix develop@.
-- * 'Containers': none of the variables is set; each service is a
--   container of Podman that runs the same program of the package's flake,
--   fetched by Nix in a container ("Haskoin.Store.Integration.Image",
--   "Test.Podman.Flake"). This is the way under Stack or Cabal without Nix.
--
-- If some of the variables are set and some are not, the suite fails and
-- says which: a mix by accident would run some tests on the flake's
-- programs and some on the images, and no one would know which. If none
-- is set and Podman cannot run, it fails too, and says why; no test is
-- skipped ("Test.Backend" makes the choice).
--
-- Either way, the passwords of the services are in files of their
-- configuration, open to the user of the tests alone, and never on a
-- command line ("Haskoin.Store.Integration.Secret").
--
-- The versions that the tests expect of the plain processes are those of
-- 'release', which @scripts\/check-nix-pins@ compares with what the flake
-- builds. A test is written once, against this module; none of them asks
-- which way it runs.
module Haskoin.Store.Services
  ( Backend (..),
    backend,
    programPath,
    Valkey (..),
    withValkey,
    withNode,
    withNodeProcess,
    nodeVariable,
    nodeVersion,
    nodeOfRunning,
    Secret (..),
    withSecret,
    requireHeapStats,
  )
where

import Control.Exception (evaluate)
import Control.Monad (unless, void)
import Data.List (isInfixOf)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import GHC.Stats (getRTSStatsEnabled)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), password)
import Haskoin.Store.Integration.Node (Node (..), NodeKind (..), nodeContainer, nodeFlags, nodeOf, nodePod)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Signals (sigCONT, sigKILL, sigSTOP)
import Test.Address (Address (..))
import Test.Backend qualified as B
import Test.Hspec (expectationFailure)
import Test.Podman (ContainerSpec (..), containerName, podman, withContainer, withPod)
import Test.Process
  ( Listen (..),
    Place (..),
    Program (..),
    Ready (..),
    Running,
    VersionCheck (..),
    inFolder,
    program,
    programPlace,
    signalProgram,
    withProgram,
  )

-- | Fails the test unless the program keeps statistics of the heap, which a
-- test reads: the suite runs with @+RTS -T@ (@package.yaml@).
requireHeapStats :: IO ()
requireHeapStats = do
  enabled <- getRTSStatsEnabled
  unless enabled $ expectationFailure "The tests must run with +RTS -T to measure the heap"

-- | How the services of the suite run.
data Backend = Processes | Containers
  deriving (Eq, Show)

-- | The way that the suite runs its services, decided on the first ask and
-- kept: a failure ('B.BackendError') is the same every time.
backend :: IO Backend
backend =
  chosen >>= \case
    B.Processes _ -> return Processes
    B.Containers -> return Containers

-- | The full path of the program of a variable of 'programVariables', when
-- the services are plain processes; a loud failure when they are not.
programPath :: String -> IO FilePath
programPath var =
  chosen >>= \case
    B.Processes paths -> maybe (fail ("The variable " <> var <> " names no program of the tests")) return (Map.lookup var paths)
    B.Containers -> fail ("The services run in Podman: no program of " <> var)

-- | The choice of "Test.Backend", made once for the suite.
chosen :: IO B.Backend
chosen = evaluate chosenOnce

chosenOnce :: B.Backend
chosenOnce = unsafePerformIO (B.chooseBackend (map fst programVariables))
{-# NOINLINE chosenOnce #-}

-- | A Valkey as the tests use it, whichever way it runs: the URL that the
-- store reads, and what to do to it.
data Valkey = Valkey
  { -- | @unix:\/\/:PASSWORD\@PATH@, the Unix socket of the Valkey with
    -- its password, made for this Valkey alone; never to be shown
    url :: String,
    -- | stop it where it is, so that it answers nothing (@SIGSTOP@)
    freeze :: IO (),
    -- | let it go on (@SIGCONT@)
    thaw :: IO (),
    -- | kill it (@SIGKILL@), as a crash does
    kill :: IO ()
  }

-- | A Valkey for the action, on a Unix socket in both ways, which is
-- stopped afterwards. It wants a password, made at random for it.
withValkey :: (Valkey -> IO a) -> IO a
withValkey go =
  withSecret $ \secret ->
    chosen >>= \case
      B.Processes _ -> do
        path <- programPath "HASKOIN_TEST_VALKEY"
        withProgram (valkeyProgram secret path) $ \r ->
          go
            Valkey
              { url = redisURLOf secret.password r,
                freeze = signalProgram r sigSTOP,
                thaw = signalProgram r sigCONT,
                kill = signalProgram r sigKILL
              }
      B.Containers ->
        withContainer (redisContainer secret) $ \p ->
          let signal :: String -> IO ()
              signal sig = void (podman ["kill", "--signal", sig, containerName p (redisContainer secret).name])
           in go
                Valkey
                  { url = redisURL secret.password p,
                    freeze = signal "STOP",
                    thaw = signal "CONT",
                    kill = signal "KILL"
                  }

-- | The variables that hold the full path of each program, with the
-- program: for the flake and its documentation to name them.
programVariables :: [(String, String)]
programVariables =
  [ ("HASKOIN_TEST_BITCOIND", "Bitcoin Core's bitcoind"),
    ("HASKOIN_TEST_BCHN", "Bitcoin Cash Node's bitcoind"),
    ("HASKOIN_TEST_VALKEY", "valkey-server")
  ]

-- | The release of each program that the tests expect, by the name of its
-- attribute in the flake: what the flake builds, which
-- @scripts\/check-nix-pins@ checks.
release :: TestProgram -> String
release = \case
  BitcoindProgram -> "32.1"
  BchnProgram -> "29.2.0"
  ValkeyProgram -> "9.2.0"

-- | The programs of the tests.
data TestProgram = BitcoindProgram | BchnProgram | ValkeyProgram

-- | Valkey on a Unix socket of its folder, and on no port, with nothing
-- saved to disk and at most 128 MiB of data, and the password of its file
-- of configuration, its first argument. It says that it is ready on its
-- own output once it listens on the socket.
valkeyProgram :: Secret -> FilePath -> Program
valkeyProgram secret path =
  (program "valkey" path (AskVersion ["--version"] ("v=" <> release ValkeyProgram)))
    { listen = ListenOnSocket "redis",
      arguments = \place ->
        [ secret.valkeyConf,
          "--port",
          "0",
          "--unixsocket",
          inFolder place "redis",
          "--unixsocketperm",
          "700",
          "--dir",
          place.folder,
          "--save",
          "",
          "--appendonly",
          "no",
          "--maxmemory",
          "128mb"
        ],
      ready = ReadyOnLine "Ready to accept connections"
    }

-- | The URL of a running Valkey, as the store reads it:
-- @unix:\/\/:PASSWORD\@PATH@.
redisURLOf :: String -> Running -> String
redisURLOf secret r = case (programPlace r).address of
  UnixSocket path -> "unix://:" <> secret <> "@" <> path
  TcpPort _ port -> error ("Valkey listens on the port " <> show port <> ", not on a socket")

-- | A regtest node for the action, with the options given besides those of
-- 'nodeFlags', and a password made for it, whichever way the services run:
-- a plain process ('withNodeProcess') or a container
-- ('Haskoin.Store.Integration.Node.nodeContainer'). It is stopped
-- afterwards.
withNode :: NodeKind -> [String] -> (Node -> IO a) -> IO a
withNode kind extra go =
  withSecret $ \secret ->
    chosen >>= \case
      B.Processes _ -> withNodeProcess kind secret extra (go . nodeOfRunning kind secret.password)
      B.Containers -> do
        let c = nodeContainer secret kind
        withPod (nodePod "node" [c {command = c.command <> extra}]) $ \p -> nodeOf kind secret.password p >>= go

-- | A regtest node as a plain process of the program of its variable, with
-- its data in its folder, its RPC users and their password in the file of
-- the 'Secret', and the options of 'nodeFlags' besides those given. It
-- fails loudly when the services run in Podman.
--
-- Neither node can listen on a Unix socket for its RPC nor take port 0, so
-- it listens on a port of the loopback interface that the system hands out
-- ('ListenOnLoopback'), and it does not listen for peers at all. It
-- publishes over ZeroMQ on the socket @zmq@ of its folder, which it makes
-- itself.
--
-- Both nodes say @Done loading@ when their RPC server is up, which is
-- the sign that the node is ready; both end with "Unable to bind any endpoint
-- for RPC server" when the port is taken.
withNodeProcess :: NodeKind -> Secret -> [String] -> (Running -> IO a) -> IO a
withNodeProcess kind secret extra go = do
  path <- programPath (nodeVariable kind)
  withProgram (nodeProgram kind secret extra path) go

nodeProgram :: NodeKind -> Secret -> [String] -> FilePath -> Program
nodeProgram kind secret extra path =
  (program name path (nodeVersion kind))
    { listen = ListenOnLoopback,
      arguments = \place -> case place.address of
        TcpPort _ port ->
          [ "-regtest",
            "-datadir=" <> place.folder,
            "-conf=" <> secret.nodeConf,
            "-printtoconsole",
            "-server",
            "-rpcbind=127.0.0.1:" <> show port,
            "-rpcallowip=127.0.0.1",
            "-rpcport=" <> show port
          ]
            <> nodeFlags kind (inFolder place "zmq")
            <> extra
        UnixSocket _ -> error "A node is started on a port of the loopback interface",
      ready = ReadyOnLine "Done loading",
      portTaken = isInfixOf "Unable to bind any endpoint for RPC server"
    }
  where
    name = case kind of
      BitcoinCore -> "bitcoin-core"
      BitcoinCashNode -> "bitcoin-cash-node"

-- | The variable that names the program of a node.
nodeVariable :: NodeKind -> String
nodeVariable = \case
  BitcoinCore -> "HASKOIN_TEST_BITCOIND"
  BitcoinCashNode -> "HASKOIN_TEST_BCHN"

-- | The version that a node of the tests must say, that of its 'release':
-- Bitcoin Core says v32.1.0 of the release 32.1, and Bitcoin Cash Node
-- v29.2.0-g07576013c9 of the release 29.2.0.
nodeVersion :: NodeKind -> VersionCheck
nodeVersion kind = AskVersion ["--version"] ("v" <> threeParts (release p))
  where
    p = case kind of
      BitcoinCore -> BitcoindProgram
      BitcoinCashNode -> BchnProgram
    threeParts v = if length (filter (== '.') v) == 1 then v <> ".0" else v

-- | The node of a running 'withNodeProcess', as the tests and the store
-- reach it, with the password of its 'Secret'.
nodeOfRunning :: NodeKind -> String -> Running -> Node
nodeOfRunning kind secret r = case place.address of
  TcpPort _ port ->
    let endpoint = TcpEndpoint "127.0.0.1" port
        zmqSocket = inFolder place "zmq"
     in Node
          { kind,
            url = "http://store:" <> secret <> "@127.0.0.1:" <> show port <> "/",
            rpcSecret = secret,
            rpcEndpoint = endpoint,
            rpcConfig =
              RpcConfig
                { endpoint,
                  credentials = UserPassword "store" (password (T.pack secret))
                },
            zmq = "ipc://" <> zmqSocket,
            zmqSocket,
            blocks = place.folder </> "regtest" </> "blocks"
          }
  UnixSocket _ -> error "A node is not on a Unix socket"
  where
    place = programPlace r
