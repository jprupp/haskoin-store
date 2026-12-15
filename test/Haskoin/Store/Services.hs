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
--   ("Testbed.Process"). This is the way inside @nix build@, whose sandbox has
--   no network and no Podman, and in @nix develop@.
-- * 'Containers': none of the variables is set; each service is a
--   container of Podman that runs the same program of the package's flake,
--   fetched by Nix in a container ("Haskoin.Store.Integration.Image",
--   "Testbed.Container.Flake"). This is the way under Stack or Cabal without Nix.
--
-- If some of the variables are set and some are not, the suite fails and
-- says which: a mix by accident would run some tests on the flake's
-- programs and some on the images, and no one would know which. If none
-- is set and Podman cannot run, it fails too, and says why; no test is
-- skipped ("Testbed" makes the choice).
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
    inProcessOfItsOwn,
  )
where

import Control.Exception (evaluate)
import Control.Monad (unless, void)
import Data.List (intercalate, isInfixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text qualified as T
import GHC.Stats (getRTSStatsEnabled)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), password)
import Haskoin.Store.Integration.Node (Node (..), NodeKind (..), nodeContainer, nodeFlags, nodeGroup, nodeOf)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Signals (sigCONT, sigKILL, sigSTOP)
import System.Process (proc, readCreateProcessWithExitCode)
import System.Process qualified as P
import Test.Hspec (Spec, expectationFailure, it, runIO)
import Test.Hspec.Core.Spec (getSpecDescriptionPath)
import Testbed qualified
import Testbed.Address (Address (..))
import Testbed.Container (ContainerSpec (..), containerName, engine, withContainer, withGroup)
import Testbed.Process
  ( Listen (..),
    Place (..),
    Process (..),
    Ready (..),
    RunningProcess,
    VersionCheck (..),
    inFolder,
    process,
    processPlace,
    signalProcess,
    withProcess,
  )

-- | Fails the test unless the program keeps statistics of the heap, which a
-- test reads: the suite runs with @+RTS -T@ (@package.yaml@).
requireHeapStats :: IO ()
requireHeapStats = do
  enabled <- getRTSStatsEnabled
  unless enabled $ expectationFailure "The tests must run with +RTS -T to measure the heap"

-- | An example that runs in a process of its own. A test that measures or
-- changes the whole process (its live heap, its capabilities, its
-- signals) cannot share it with the other tests of the suite, which run
-- side by side in one process.
--
-- The example is this program again, started with @--match@ on its own
-- path, which runs only that item; it passes when that process passes, and
-- shows its output when it fails. The child gets no @+RTS@ options of its
-- own, so those of the program's @-with-rtsopts@ apply. The variables are
-- added to the child's environment: @GLIBC_TUNABLES@ is joined to the
-- one the parent has, the others replace it. In the child the item runs
-- the action itself.
inProcessOfItsOwn :: [(String, String)] -> String -> IO () -> Spec
inProcessOfItsOwn extra name action = do
  path <- getSpecDescriptionPath
  child <- runIO (isJust <$> lookupEnv childVariable)
  if child
    then it name action
    else it name $ do
      self <- getExecutablePath
      outer <- getEnvironment
      let joined (key, value)
            | key == "GLIBC_TUNABLES" = (key, maybe value (<> (":" <> value)) (lookup key outer))
            | otherwise = (key, value)
          kept = filter ((`notElem` (childVariable : map fst extra)) . fst) outer
          vars = (childVariable, "1") : map joined extra
          match = "/" <> intercalate "/" (path <> [name]) <> "/"
      -- --fail-on=empty: a path that names no item fails, rather than pass
      (code, out, err) <-
        readCreateProcessWithExitCode
          (proc self ["--fail-on=empty", "--match", match]) {P.env = Just (vars <> kept)}
          ""
      unless (code == ExitSuccess) $
        expectationFailure (unlines ["the child process ended " <> show code, out, err])
  where
    childVariable = "HASKOIN_STORE_TEST_CHILD"

-- | How the services of the suite run.
data Backend = Processes | Containers
  deriving (Eq, Show)

-- | The way that the suite runs its services, decided on the first ask and
-- kept: a failure ('Testbed.RunnerError') is the same every time.
backend :: IO Backend
backend =
  chosen >>= \case
    Testbed.Processes _ -> return Processes
    Testbed.Containers -> return Containers

-- | The full path of the program of a variable of 'programVariables', when
-- the services are plain processes; a loud failure when they are not.
programPath :: String -> IO FilePath
programPath var =
  chosen >>= \case
    Testbed.Processes paths ->
      maybe (fail ("The variable " <> var <> " names no program of the tests")) return (Map.lookup var paths)
    Testbed.Containers -> fail ("The services run in Podman: no program of " <> var)

-- | The choice of "Testbed", made once for the suite.
chosen :: IO Testbed.Runner
chosen = evaluate chosenOnce

chosenOnce :: Testbed.Runner
chosenOnce = unsafePerformIO (Testbed.chooseRunner (map fst programVariables))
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
      Testbed.Processes _ -> do
        path <- programPath "HASKOIN_TEST_VALKEY"
        withProcess (valkeyServer secret path) $ \r ->
          go
            Valkey
              { url = redisURLOf secret.password r,
                freeze = signalProcess r sigSTOP,
                thaw = signalProcess r sigCONT,
                kill = signalProcess r sigKILL
              }
      Testbed.Containers ->
        withContainer (redisContainer secret) $ \p ->
          let signal :: String -> IO ()
              signal sig = void (engine ["kill", "--signal", sig, containerName p (redisContainer secret).name])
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
valkeyServer :: Secret -> FilePath -> Process
valkeyServer secret path =
  (process "valkey" path (AskVersion ["--version"] ("v=" <> release ValkeyProgram)))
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
          "128mb",
          "--maxmemory-policy",
          "volatile-lru"
        ],
      ready = ReadyOnLine "Ready to accept connections"
    }

-- | The URL of a running Valkey, as the store reads it:
-- @unix:\/\/:PASSWORD\@PATH@.
redisURLOf :: String -> RunningProcess -> String
redisURLOf secret r = case (processPlace r).address of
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
      Testbed.Processes _ -> withNodeProcess kind secret extra (go . nodeOfRunning kind secret.password)
      Testbed.Containers -> do
        let c = nodeContainer secret kind
        withGroup (nodeGroup "node" [c {command = c.command <> extra}]) $ \p -> nodeOf kind secret.password p >>= go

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
withNodeProcess :: NodeKind -> Secret -> [String] -> (RunningProcess -> IO a) -> IO a
withNodeProcess kind secret extra go = do
  path <- programPath (nodeVariable kind)
  withProcess (nodeProgram kind secret extra path) go

nodeProgram :: NodeKind -> Secret -> [String] -> FilePath -> Process
nodeProgram kind secret extra path =
  (process name path (nodeVersion kind))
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
nodeOfRunning :: NodeKind -> String -> RunningProcess -> Node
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
    place = processPlace r
