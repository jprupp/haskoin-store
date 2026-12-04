-- | Which Redis the store uses ("Haskoin.Store.Container.RedisChoice"),
-- against real servers: each outcome of the probe with a server of its own
-- in a container that shares the network of the machine, on a free port,
-- never on 6379, which belongs to the machine.
module Haskoin.Store.Container.RedisChoiceSpec (spec) where

import Control.Exception (bracket, finally)
import Control.Monad (void)
import Data.List (isInfixOf)
import Data.Text qualified as T
import Haskoin.Store.Container (Podman (..), findPodman, podmanRun, podmanStatus)
import Haskoin.Store.Container.Image (ensureImage, valkeyRecipe)
import Haskoin.Store.Container.RedisChoice
import Haskoin.Store.Integration.Image (podmanReady)
import Network.Socket
  ( Family (..),
    SockAddr (..),
    SocketType (..),
    bind,
    close,
    defaultProtocol,
    getSocketName,
    socket,
    tupleToHostAddress,
  )
import System.IO (hClose, hGetLine, hIsEOF)
import System.Posix.Process (getProcessID)
import System.Process
  ( CreateProcess (..),
    StdStream (..),
    createPipe,
    createProcess,
    proc,
    terminateProcess,
    waitForProcess,
  )
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  it "honours the address that the user set, and refuses an empty one" $ do
    chooseRedis 1 (Just "redis://redis.example:6380/2") `shouldReturn` Right (UserRedis "redis://redis.example:6380/2")
    chooseRedis 1 (Just " ") `shouldReturn` Left EmptyRedisSetting
  it "runs its own Valkey when nothing listens on the port" $ do
    port <- freePort
    chooseRedis port Nothing `shouldReturn` Right OwnValkey
  usable <- runIO podmanReady
  case usable of
    Left why -> it "probes real servers" (pendingWith why)
    Right () -> aroundAll withImage $ do
      it "uses a Redis that answers on the loopback" $ \(p, image) -> do
        port <- freePort
        serving p image "valkey" (valkey port ["--bind", "127.0.0.1"]) "Ready to accept connections tcp" $
          chooseRedis port Nothing `shouldReturn` Right (FoundRedis "127.0.0.1" port)
      it "uses a Redis that answers on ::1 only" $ \(p, image) -> do
        port <- freePort
        serving p image "valkey-v6" (valkey port ["--bind", "::1"]) "Ready to accept connections tcp" $
          chooseRedis port Nothing `shouldReturn` Right (FoundRedis "::1" port)
      it "refuses a Redis that demands credentials, and says to set its address" $ \(p, image) -> do
        port <- freePort
        let args = valkey port ["--bind", "127.0.0.1", "--requirepass", "secret"]
        serving p image "valkey-auth" args "Ready to accept connections tcp" $
          chooseRedis port Nothing >>= \case
            Left e@(DefaultNeedsCredentials "127.0.0.1" q said) -> do
              q `shouldBe` port
              T.unpack said `shouldSatisfy` ("NOAUTH" `isInfixOf`)
              show e `shouldSatisfy` ("redis://USER:PASSWORD@127.0.0.1:" `isInfixOf`)
            other -> expectationFailure ("found " <> show other)
      it "refuses what accepts and is not Redis" $ \(p, image) -> do
        port <- freePort
        serving p image "not-redis" (socat port "SYSTEM:echo SSH-2.0-not-redis") "listening on" $
          chooseRedis port Nothing
            `shouldReturn` Left (DefaultNotRedis "127.0.0.1" port "SSH-2.0-not-redis")
      it "refuses what accepts and never answers, after the server's own busy threshold" $ \(p, image) -> do
        port <- freePort
        serving p image "silent" (socat port "EXEC:sleep 3600") "listening on" $
          chooseRedis port Nothing `shouldReturn` Left (DefaultSilent "127.0.0.1" port)
  where
    valkey port more =
      ["--entrypoint", "/usr/bin/valkey-server", "--", "--port", show port, "--save", "", "--appendonly", "no"] <> more
    socat port to =
      [ "--entrypoint",
        "/usr/bin/socat",
        "--",
        "-d",
        "-d",
        "TCP-LISTEN:" <> show port <> ",bind=127.0.0.1,reuseaddr,fork",
        to
      ]

-- | Podman, and the image of the store's Valkey, which has @valkey-server@
-- and @socat@.
withImage :: ((Podman, String) -> IO ()) -> IO ()
withImage act = do
  p <- findPodman >>= either (fail . show) return
  image <- ensureImage p "/tmp/haskoin-store-container-builds" (\_ -> return ()) valkeyRecipe
  either (fail . show) (\i -> act (p, i)) image

-- | Run an action while a container of the image serves on the network of
-- the machine: started with these arguments of @podman run@ (before the
-- image, then its own after @--@), ready when its log shows a line with
-- the text, and removed at the end, also when the action fails.
serving :: Podman -> String -> String -> [String] -> String -> IO a -> IO a
serving p image role args readyText act = do
  pid <- getProcessID
  let name = "hsr-redis-choice-" <> show pid <> "-" <> role
      (podmanArgs, programArgs) = break (== "--") args
      runArgs =
        ["run", "-d", "--rm", "--name", name, "--network", "host", "--cap-drop", "all", "--read-only"]
          <> podmanArgs
          <> [image]
          <> drop 1 programArgs
  bracket (podmanRun p runArgs >>= either (fail . show) return) (\_ -> remove name) $ \_ ->
    ready name >> act
  where
    remove name = void (podmanStatus p ["rm", "--force", "--time", "0", name])
    -- the log, followed until the line, or a bound for the test only
    ready name = do
      let Podman path = p
      -- both of its outputs: socat writes to its standard error
      (out, write) <- createPipe
      (_, _, _, ph) <-
        createProcess
          (proc path ["logs", "--follow", name])
            { std_out = UseHandle write,
              std_err = UseHandle write,
              close_fds = True
            }
      found <- timeout 60000000 (follow out) `finally` (terminateProcess ph >> void (waitForProcess ph) >> hClose out)
      case found of
        Just True -> return ()
        _ -> expectationFailure (name <> " never printed " <> show readyText)
    follow h =
      hIsEOF h >>= \case
        True -> return False
        False -> hGetLine h >>= \l -> if readyText `isInfixOf` l then return True else follow h

-- | A port that nothing listens on now, from the kernel.
freePort :: IO Int
freePort = bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  getSocketName s >>= \case
    SockAddrInet port _ -> return (fromIntegral port)
    a -> fail ("not an IPv4 address: " <> show a)
