-- | Which Redis the store uses ("Haskoin.Store.RedisChoice"), against
-- real servers: each outcome of the probe with a server of its own on a
-- free port, never on 6379, which belongs to the machine. A Valkey runs
-- on the services of the suite ("Haskoin.Store.Services"): a plain process
-- of the flake's program, or a container of the repository's image that
-- shares the network of the machine; what is not Redis is a server of
-- this process. The password of a Valkey that wants one is in its file of
-- configuration, and not on its command line
-- ("Haskoin.Store.Integration.Secret").
module Haskoin.Store.RedisChoiceSpec (spec) where

import Control.Concurrent (forkIO)
import Control.Concurrent.Async (withAsync)
import Control.Exception (IOException, bracket, evaluate, finally, onException, try)
import Control.Monad (forever, unless, void, when)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Text qualified as T
import Database.Redis qualified as R
import Haskoin.Store.Integration.Image (valkeyProgram)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.RedisChoice
import Haskoin.Store.Services (Backend (..), backend, programPath)
import Haskoin.Store.Startup (connectRedis)
import Network.Socket
  ( Family (..),
    SockAddr (..),
    SocketType (..),
    accept,
    bind,
    close,
    defaultProtocol,
    getSocketName,
    listen,
    socket,
    tupleToHostAddress,
  )
import Network.Socket.ByteString (sendAll)
import System.IO (hClose, hGetContents, hGetLine, hIsEOF)
import System.Posix.Process (getProcessID)
import System.Process
  ( CreateProcess (..),
    ProcessHandle,
    StdStream (..),
    createPipe,
    createProcess,
    proc,
    terminateProcess,
    waitForProcess,
  )
import Test.Hspec
import Testbed.Container (enginePath)
import Testbed.Container.Command (engineStatus)
import Testbed.Container.Flake (nixVolume, realise)
import Testbed.Container.Image (Image (..), ensureImage, flakeBase)

spec :: Spec
spec = do
  it "honours the address that the user set, and refuses an empty one" $ do
    chooseRedis 1 (Just "redis://redis.example:6380/2") `shouldReturn` Right (UserRedis "redis://redis.example:6380/2")
    chooseRedis 1 (Just " ") `shouldReturn` Left EmptyRedisSetting
  it "has no Redis when nothing listens on the port" $
    -- the port held on both addresses, bound and not listening: refused,
    -- and no other process can listen there meanwhile
    holding [v4, v6] $
      \port -> chooseRedis port Nothing `shouldReturn` Right NoRedis
  it "refuses what accepts and is not Redis" $
    -- the banner, and the connection kept: a server that closed at once
    -- would close on the unread PING, and the reset could take the
    -- banner with it
    answering (Just "SSH-2.0-not-redis\r\n") $ \port ->
      chooseRedis port Nothing
        `shouldReturn` Left (DefaultNotRedis "127.0.0.1" port "SSH-2.0-not-redis")
  it "refuses what accepts and never answers, after the server's own busy threshold" $
    answering Nothing $ \port ->
      chooseRedis port Nothing `shouldReturn` Left (DefaultSilent "127.0.0.1" port)
  sequential $ aroundAll withLauncher $ do
    it "uses a Redis that answers on the loopback" $ \l ->
      serving l "valkey" [] Nothing (valkey ["--bind", "127.0.0.1"]) $ \port ->
        chooseRedis port Nothing `shouldReturn` Right (FoundRedis "127.0.0.1" port)
    it "uses a Redis that answers on ::1 only" $ \l ->
      -- 127.0.0.1 held for the test, so that it is refused there
      serving l "valkey-v6" [v4] Nothing (valkey ["--bind", "::1"]) $ \port ->
        chooseRedis port Nothing `shouldReturn` Right (FoundRedis "::1" port)
    it "refuses a Redis that demands credentials, and says to set its address" $ \l -> withSecret $ \secret ->
      serving l "valkey-auth" [] (Just secret) (valkey ["--bind", "127.0.0.1"]) $ \port ->
        chooseRedis port Nothing >>= \case
          Left e@(DefaultNeedsCredentials "127.0.0.1" q said) -> do
            q `shouldBe` port
            T.unpack said `shouldSatisfy` ("NOAUTH" `isInfixOf`)
            show e `shouldSatisfy` ("redis://USER:PASSWORD@127.0.0.1:" `isInfixOf`)
          other -> expectationFailure ("found " <> show other)
    it "connects to a Redis that demands a password, given in the URL with no user" $ \l -> withSecret $ \secret ->
      -- the URL that README "Configuration" shows; hedis alone sent
      -- AUTH "" secret, which Valkey refuses (Haskoin.Store.Startup)
      serving l "valkey-password" [] (Just secret) (valkey ["--bind", "127.0.0.1"]) $ \port -> do
        conn <- connectRedis ("redis://:" <> secret.password <> "@127.0.0.1:" <> show port)
        R.runRedis conn R.ping `shouldReturn` Right R.Pong
        R.disconnect conn
  where
    valkey more port =
      [ "--port",
        show port,
        "--save",
        "",
        "--appendonly",
        "no",
        "--maxmemory",
        "128mb",
        "--maxmemory-policy",
        "volatile-lru"
      ]
        <> more

-- | How 'serving' starts a Valkey in the foreground, and stops it.
data Launcher = Launcher
  { -- | the program and its arguments, for a Valkey of this name, with the
    -- file of the configuration with its password, if it wants one, and
    -- the arguments of Valkey after it
    command :: String -> Maybe Secret -> [String] -> (FilePath, [String]),
    -- | stop the Valkey of this name, started as this process
    stop :: String -> ProcessHandle -> IO ()
  }

-- | The 'Launcher' of the services of the suite: the program of the flake
-- ('programPath'), which reads the file of its configuration where it is
-- and is stopped with @SIGTERM@; or the podman of the tests and the same
-- program of the package's flake, fetched into the volume of Nix of
-- testbed ("Testbed.Container.Flake"), run from there on testbed's small
-- base image, given the file of the configuration by a mount, and removed
-- at the end.
withLauncher :: (Launcher -> IO ()) -> IO ()
withLauncher act =
  backend >>= \case
    Processes -> do
      valkey <- programPath "HASKOIN_TEST_VALKEY"
      act
        Launcher
          { command = \_ secret args -> (valkey, maybe [] (\s -> [s.valkeyConf]) secret <> args),
            stop = \_ ph -> terminateProcess ph
          }
    Containers -> do
      p <- enginePath >>= maybe (fail "The services run in Podman, and enginePath found none") return
      _ <- ensureImage (Registry flakeBase)
      valkey <- realise valkeyProgram
      let inside = "/secret/valkey.conf"
      act
        Launcher
          { command = \name secret args ->
              ( p,
                ["run", "--rm", "--name", name, "--network", "host", "--cap-drop", "all", "--read-only"]
                  <> maybe [] (\s -> ["--user", "0:0", "--volume", s.valkeyConf <> ":" <> inside <> ":ro,z"]) secret
                  <> ["--volume", nixVolume <> ":/nix:ro", "--entrypoint", valkey, flakeBase]
                  <> maybe [] (const [inside]) secret
                  <> args
              ),
            stop = \name _ -> void (engineStatus 60 ["rm", "--force", "--time", "0", name])
          }

-- | A server of this process on a free port of 127.0.0.1, for an action:
-- it sends each connection the bytes given, if any, and then keeps it
-- open and reads nothing, until the action ends.
--
-- Each connection is held in a list until then: a socket of the network
-- library that nothing refers to is closed when the garbage collector
-- finds it, and a connection closed on the unread @PING@ is reset, which
-- the probe took for a port that could not be reached, at a collection
-- within its five seconds.
answering :: Maybe B.ByteString -> (Int -> IO a) -> IO a
answering banner act = bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  listen s 8
  port <-
    getSocketName s >>= \case
      SockAddrInet q _ -> return (fromIntegral q)
      a -> fail ("not an IPv4 address: " <> show a)
  held <- newIORef []
  let serve = forever $ do
        (c, _) <- accept s
        modifyIORef' held (c :)
        mapM_ (sendAll c) banner
  withAsync serve (\_ -> act port) `finally` (readIORef held >>= mapM_ close)

-- | Run an action with a port, while a Valkey serves on it on the network
-- of the machine ('Launcher'): Valkey with its arguments for the port, and
-- the file of the configuration of a 'Secret' given, in the foreground,
-- its outputs on a pipe that this reads. It is ready at the line that says that it accepts
-- connections. If the container ends first, the end of the
-- pipe says so, with no deadline, and the failure gives what it printed
-- and how it exited. At the end the Valkey is stopped, also when the
-- action fails.
--
-- The port is one that the kernel gave to a socket of this process, held
-- bound on the addresses named, and let go on the others for the server
-- to bind. Another process can take it in between: the server then says
-- @Address already in use@ and ends, and this tries again with another
-- port, at most 'attempts' times.
serving :: Launcher -> String -> [Family] -> Maybe Secret -> (Int -> [String]) -> (Int -> IO a) -> IO a
serving launcher role held secret mkArgs act = go attempts
  where
    readyText = "Ready to accept connections tcp"
    go n = do
      pid <- getProcessID
      result <- holding held $ \port -> do
        let name = "hsr-redis-choice-" <> show pid <> "-" <> role
        container name (mkArgs port) (act port)
      case result of
        Right a -> return a
        Left printed
          | any ("Address already in use" `isInfixOf`) printed && n > 1 -> go (n - 1)
          | otherwise -> fail (unlines printed)
    container name args body = do
      let (path, runArgs) = launcher.command name secret args
      (out, write) <- createPipe
      (_, _, _, ph) <-
        createProcess
          (proc path runArgs)
            { std_in = NoStream,
              std_out = UseHandle write,
              std_err = UseHandle write,
              close_fds = True
            }
      -- the child has its own copy: the pipe ends when the container does
      hClose write
      let stop = do
            launcher.stop name ph
            void (waitForProcess ph)
            hClose out
      flip finally stop $
        follow out [] >>= \case
          Right () -> do
            -- the rest of what it prints, so that it never waits on a full
            -- pipe
            void (forkIO (drain out))
            Right <$> body
          Left printed -> do
            code <- waitForProcess ph
            return (Left ((name <> " ended (" <> show code <> ") before " <> show readyText <> ":") : reverse printed))
    follow h printed =
      hIsEOF h >>= \case
        True -> return (Left printed)
        False -> hGetLine h >>= \l -> if readyText `isInfixOf` l then return (Right ()) else follow h (l : printed)
    drain h = void (try (hGetContents h >>= evaluate . length) :: IO (Either IOException Int))

-- | How many ports 'serving' and 'holding' try, each taken by another
-- process between the choice and the bind, before the test fails.
attempts :: Int
attempts = 5

-- | The two loopback addresses, as families.
v4, v6 :: Family
v4 = AF_INET
v6 = AF_INET6

-- | Run an action with a port that the kernel gave, bound and not
-- listening, without @SO_REUSEADDR@, on the loopback of each family named:
-- a connection there is refused, and no other process can listen there
-- until the action ends. A port that the kernel gave on the first family
-- and is taken on another is let go, and another is tried.
holding :: [Family] -> (Int -> IO a) -> IO a
holding families act = go attempts
  where
    go n = do
      -- the kernel's choice, on IPv4, kept or let go
      first <- socket AF_INET Stream defaultProtocol
      bind first (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
      port <-
        getSocketName first >>= \case
          SockAddrInet q _ -> return q
          a -> fail ("not an IPv4 address: " <> show a)
      unless (v4 `elem` families) (close first)
      others <- try (mapM (hold port) [f | f <- families, f /= v4])
      case others of
        Right socks -> act (fromIntegral port) `finally` mapM_ close ([first | v4 `elem` families] <> socks)
        Left (e :: IOException)
          | n > 1 -> when (v4 `elem` families) (close first) >> go (n - 1)
          | otherwise -> fail ("no port free on " <> show families <> ": " <> show e)
    hold port family = do
      s <- socket family Stream defaultProtocol
      bind s (SockAddrInet6 port 0 (0, 0, 0, 1) 0) `onException` close s
      return s
