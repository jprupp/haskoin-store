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
--   ("Test.Service"). This is the way inside @nix build@, whose sandbox has
--   no network and no Podman, and in @nix develop@.
-- * 'Containers': none of the variables is set; each service is a
--   container of Podman, from the pinned images of @containers\/test-images@
--   ("Test.Podman"). This is the way under Stack or Cabal without Nix.
--
-- If some of the variables are set and some are not, the suite fails and
-- says which: a mix by accident would run some tests on the flake's
-- programs and some on the images, and no one would know which. If none
-- is set and Podman cannot run, it fails too, and says why; no test is
-- skipped.
--
-- The versions that the tests expect of the programs are those of the table
-- of the images, so that one change of a pin moves both ways. A test
-- is written once, against this module; none of them asks which way it runs.
module Haskoin.Store.Services
  ( Backend (..),
    backend,
    programVariables,
    Valkey (..),
    withValkey,
    nodeService,
    nodeOfRunning,
    newPassword,
  )
where

import Control.Exception (evaluate)
import Control.Monad (void)
import Data.List (find, isInfixOf)
import Data.Text qualified as T
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), password)
import Haskoin.Store.Integration.Image (podmanReady, testImages)
import Haskoin.Store.Integration.Node (Node (..), NodeKind (..), nodeFlags)
import Haskoin.Store.Integration.Secret (newPassword)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Signals (sigCONT, sigKILL, sigSTOP)
import Test.Podman (ContainerSpec (..), containerName, podman, withContainer)
import Test.Service
  ( Address (..),
    Listen (..),
    Place (..),
    Ready (..),
    Running,
    Service (..),
    Version (..),
    placeOf,
    signalService,
    withService,
  )

-- | How the services of the suite run.
data Backend = Processes | Containers
  deriving (Eq, Show)

-- | The way that the suite runs its services, decided on the first ask and
-- kept: a failure is the same every time.
backend :: IO Backend
backend = evaluate backendAnswer

backendAnswer :: Backend
backendAnswer = unsafePerformIO $ do
  set <- mapM (\(var, _) -> fmap ((,) var) <$> lookupEnv var) programVariables
  let given = [var | Just (var, _) <- set]
      missing = [var | (var, _) <- programVariables, var `notElem` given]
  case (given, missing) of
    (_ : _, []) -> return Processes
    ([], _) ->
      podmanReady >>= \case
        Right () -> return Containers
        Left why ->
          fail $
            "The tests have no way to run their services: none of "
              <> unwords (map fst programVariables)
              <> " is set, so they would use Podman, which cannot run: "
              <> why
              <> "\nRun them under the flake (nix build, or nix develop for Stack or Cabal)."
    _ ->
      fail $
        "Some of the variables that name the programs of the tests are set and some are not: set "
          <> unwords given
          <> ", not set "
          <> unwords missing
          <> ".\nRun the tests under the flake (all three are set), or with none of them (Podman)."
{-# NOINLINE backendAnswer #-}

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
  backend >>= \case
    Processes ->
      newPassword >>= \secret -> withService (valkeyService secret) $ \r ->
        go
          Valkey
            { url = redisURLOf secret r,
              freeze = signalService r sigSTOP,
              thaw = signalService r sigCONT,
              kill = signalService r sigKILL
            }
    Containers ->
      newPassword >>= \secret -> withContainer (redisContainer secret) $ \p ->
        let signal :: String -> IO ()
            signal sig = void (podman ["kill", "--signal", sig, containerName p (redisContainer secret).name])
         in go
              Valkey
                { url = redisURL secret p,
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

-- | The version that @containers\/test-images@ pins for an image; a name
-- that the table lacks fails loudly.
pinned :: String -> String
pinned name = case find (\(n, _, _, _) -> n == name) testImages of
  Just (_, tag, _, _) -> tag
  Nothing -> error ("containers/test-images has no image named " <> name)

-- | Valkey on a Unix socket of its folder, and on no port, with nothing
-- saved to disk and at most 128 MiB of data. It says that it is ready on its
-- own output once it listens on the socket.
valkeyService :: String -> Service
valkeyService secret =
  Service
    { name = "Valkey",
      variable = "HASKOIN_TEST_VALKEY",
      version = Version {ask = ["--version"], expected = "v=" <> pinned "valkey"},
      listen = ListenOnSocket "redis",
      arguments = \place -> case place.listening of
        UnixSocket path ->
          [ "--requirepass",
            secret,
            "--port",
            "0",
            "--unixsocket",
            path,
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
          ]
        TcpPort _ -> error "Valkey is started on a Unix socket only",
      ready = ReadyOnLine "Ready to accept connections",
      portTaken = const False
    }

-- | The URL of a running Valkey, as the store reads it:
-- @unix:\/\/:PASSWORD\@PATH@.
redisURLOf :: String -> Running -> String
redisURLOf secret r = case (placeOf r).listening of
  UnixSocket path -> "unix://:" <> secret <> "@" <> path
  TcpPort port -> error ("Valkey listens on the port " <> show port <> ", not on a socket")

-- | A regtest node, with its data in its folder, and the options of
-- 'nodeFlags' besides those given. Neither node can listen on a Unix socket
-- for its RPC nor take port 0, so it listens on a port of the loopback
-- interface that the system hands out ('ListenOnLoopback'), and it does not
-- listen for peers at all. It publishes over ZeroMQ on the socket @zmq@ of
-- its folder, which it makes itself.
--
-- Both nodes say @Done loading@ when their RPC server is up, which is
-- the sign that the node is ready; both end with "Unable to bind any endpoint
-- for RPC server" when the port is taken.
nodeService :: NodeKind -> String -> [String] -> Service
nodeService kind secret extra =
  Service
    { name = case kind of
        BitcoinCore -> "Bitcoin Core node"
        BitcoinCashNode -> "Bitcoin Cash Node",
      variable = case kind of
        BitcoinCore -> "HASKOIN_TEST_BITCOIND"
        BitcoinCashNode -> "HASKOIN_TEST_BCHN",
      version =
        Version
          { ask = ["--version"],
            expected = case kind of
              BitcoinCore -> "version v" <> pinned "bitcoin-core"
              BitcoinCashNode -> "version v" <> pinned "bitcoin-cash-node"
          },
      listen = ListenOnLoopback,
      arguments = \place -> case place.listening of
        TcpPort port ->
          [ "-regtest",
            "-datadir=" <> place.folder,
            "-printtoconsole",
            "-server",
            "-rpcbind=127.0.0.1:" <> show port,
            "-rpcallowip=127.0.0.1",
            "-rpcport=" <> show port
          ]
            <> nodeFlags kind secret (place.socketPath "zmq")
            <> extra
        UnixSocket _ -> error "A node is started on a port of the loopback interface",
      ready = ReadyOnLine "Done loading",
      portTaken = isInfixOf "Unable to bind any endpoint for RPC server"
    }

-- | The node of a running 'nodeService', as the tests and the store reach
-- it.
nodeOfRunning :: NodeKind -> String -> Running -> Node
nodeOfRunning kind secret r = case place.listening of
  TcpPort port ->
    let endpoint = TcpEndpoint "127.0.0.1" port
        zmqSocket = place.socketPath "zmq"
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
    place = placeOf r
