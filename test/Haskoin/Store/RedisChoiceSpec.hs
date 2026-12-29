-- | Which Redis the store uses ("Haskoin.Store.RedisChoice"), against
-- real servers: each outcome of the probe with a server of its own on a
-- free port, never on 6379, which belongs to the machine. What is not Redis
-- is a server of this process. The password of a Valkey that wants one is in
-- its file of configuration, and not on its command line
-- ("Haskoin.Store.Integration.Secret").
module Haskoin.Store.RedisChoiceSpec (spec) where

import Control.Concurrent.Async (withAsync)
import Control.Exception (bracket, finally)
import Control.Monad (forever)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Text qualified as T
import Database.Redis qualified as R
import Haskoin.Store.Integration.Programs (valkey)
import Haskoin.Store.Integration.Secret (newPassword, writePrivate)
import Haskoin.Store.Integration.Valkey (valkeyConf)
import Haskoin.Store.RedisChoice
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
import System.FilePath ((</>))
import Test.Hspec
import Testbed (Ready (..), folder, freePort, start, withWorkspace)

spec :: Spec
spec = do
  it "honours the address that the user set, and refuses an empty one" $ do
    chooseRedis 1 (Just "redis://redis.example:6380/2") `shouldReturn` Right (UserRedis "redis://redis.example:6380/2")
    chooseRedis 1 (Just " ") `shouldReturn` Left EmptyRedisSetting
  it "has no Redis when nothing listens on the port" $
    -- the port held on both addresses, bound and not listening: refused,
    -- and no other process can listen there meanwhile
    withWorkspace $ \w -> do
      port <- freePort w
      holding v4 port $ holding v6 port $ chooseRedis port Nothing `shouldReturn` Right NoRedis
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
  it "uses a Redis that answers on the loopback" $
    serving "127.0.0.1" Nothing $ \port ->
      chooseRedis port Nothing `shouldReturn` Right (FoundRedis "127.0.0.1" port)
  it "uses a Redis that answers on ::1 only" $
    serving "::1" Nothing $ \port ->
      -- 127.0.0.1 held for the test, so that it is refused there
      holding v4 port $ chooseRedis port Nothing `shouldReturn` Right (FoundRedis "::1" port)
  it "refuses a Redis that demands credentials, and says to set its address" $ do
    password <- newPassword
    serving "127.0.0.1" (Just password) $ \port ->
      chooseRedis port Nothing >>= \case
        Left e@(DefaultNeedsCredentials "127.0.0.1" q said) -> do
          q `shouldBe` port
          T.unpack said `shouldSatisfy` ("NOAUTH" `isInfixOf`)
          show e `shouldSatisfy` ("redis://USER:PASSWORD@127.0.0.1:" `isInfixOf`)
        other -> expectationFailure ("found " <> show other)
  it "connects to a Redis that demands a password, given in the URL with no user" $ do
    -- the URL that README "Configuration" shows; hedis alone sent
    -- AUTH "" secret, which Valkey refuses (Haskoin.Store.Startup)
    password <- newPassword
    serving "127.0.0.1" (Just password) $ \port -> do
      conn <- connectRedis ("redis://:" <> password <> "@127.0.0.1:" <> show port)
      R.runRedis conn R.ping `shouldReturn` Right R.Pong
      R.disconnect conn

-- | A Valkey on a free port of the address given, with a password if one is
-- given, for an action that takes the port.
serving :: String -> Maybe String -> (Int -> IO a) -> IO a
serving address password act = withWorkspace $ \w -> do
  port <- freePort w
  let configFile = folder w </> "valkey.conf"
  writePrivate configFile (maybe "" valkeyConf password)
  _ <-
    start
      w
      valkey
      ([configFile, "--bind", address, "--port", show port, "--save", "", "--appendonly", "no"] <> cache)
      (Prints "Ready to accept connections")
  act port
  where
    -- the store refuses a Redis that never evicts an entry
    cache = ["--maxmemory", "64mb", "--maxmemory-policy", "volatile-lru"]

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

-- | An address of the loopback, as a socket of its family binds it.
data Loopback = Loopback Family (Int -> SockAddr)

v4, v6 :: Loopback
v4 = Loopback AF_INET (\port -> SockAddrInet (fromIntegral port) (tupleToHostAddress (127, 0, 0, 1)))
v6 = Loopback AF_INET6 (\port -> SockAddrInet6 (fromIntegral port) 0 (0, 0, 0, 1) 0)

-- | Run an action while the port is bound on the address and not listened on,
-- without @SO_REUSEADDR@: a connection there is refused, and no other process
-- can listen there meanwhile.
holding :: Loopback -> Int -> IO a -> IO a
holding (Loopback family at) port act =
  bracket (socket family Stream defaultProtocol) close $ \s -> bind s (at port) >> act
