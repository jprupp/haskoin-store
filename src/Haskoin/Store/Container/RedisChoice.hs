-- |
-- Module      : Haskoin.Store.Container.RedisChoice
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Which Redis the store uses: the one that the user set, or the one that
-- runs on the default port of the machine, or its own Valkey in a
-- container ("Haskoin.Store.Container.Valkey"). The rule is the owner's:
-- a Redis that the user sets is honoured and no container is made for it;
-- otherwise a Redis that runs on the default port is used, and one that
-- cannot be used is an error; only when none runs does the store run its
-- own Valkey.
--
-- 'chooseRedis' makes that decision and does nothing else: it needs no
-- Podman, starts nothing and writes nothing. Its only effect is the probe
-- of the default port: a connection, one @PING@, and the close.
--
-- = What "runs on the default port" means
--
-- Something accepts a TCP connection on @127.0.0.1:6379@ or, when nothing
-- does there, on @[::1]:6379@. A refused connection on both means that no
-- Redis runs; so does a machine without the address @::1@ (no IPv6), for
-- the second. The Unix sockets that the distributions' packages may make
-- (@\/run\/redis\/redis-server.sock@, @\/run\/valkey\/valkey.sock@) are not
-- looked at: they are not the default port, and a user who wants one sets
-- it as the store's Redis.
--
-- Whatever accepts is asked @PING@, and is Redis if it answers @+PONG@. It
-- is never used on a guess: one that answers otherwise, demands a password
-- or does not answer at all is an error that says what to do
-- ('RedisProblem'). A Redis that demands a password is to be set by the
-- user, with its credentials, rather than found.
--
-- = The bound on the wait
--
-- The probe waits at most 'probeWait', five seconds: the default of the
-- server's @busy-reply-threshold@ (@lua-time-limit@ before Redis 7), after
-- which even a server that runs a long script answers its other clients,
-- with @BUSY@. A Redis on the loopback answers @PING@ in well under a
-- millisecond otherwise. A server that is silent for that long is
-- 'DefaultSilent'.
module Haskoin.Store.Container.RedisChoice
  ( RedisChoice (..),
    RedisProblem (..),
    chooseRedis,
    redisPort,
    probeWait,
  )
where

import Control.Exception (bracket, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.Encoding.Error qualified as T
import Foreign.C.Error (Errno (..), eADDRNOTAVAIL, eAFNOSUPPORT, eCONNREFUSED, eNETUNREACH)
import GHC.IO.Exception (IOException (..))
import Network.Socket
  ( AddrInfo (..),
    AddrInfoFlag (..),
    Socket,
    SocketType (..),
    close,
    connect,
    defaultHints,
    getAddrInfo,
    openSocket,
  )
import Network.Socket.ByteString (recv, sendAll)
import System.Timeout (timeout)

-- | Which Redis the store uses.
data RedisChoice
  = -- | the one that the user set, as the user set it: honoured, and not
    -- probed
    UserRedis !Text
  | -- | the one found on the default port: the address that accepted, as
    -- @getaddrinfo@ takes it (@127.0.0.1@ or @::1@), and the port
    FoundRedis !String !Int
  | -- | none runs on the default port: the store runs its own Valkey
    OwnValkey
  deriving (Eq, Show)

-- | Why the store can use neither the Redis on the default port nor its
-- own. Each says what the user can do; the store stops on it.
data RedisProblem
  = -- | the user set an empty address
    EmptyRedisSetting
  | -- | what accepted on the default port is not Redis: the address, and the
    -- first bytes that it sent, or that it closed without any
    DefaultNotRedis !String !Int !Text
  | -- | the Redis on the default port demands credentials: the address, and
    -- its answer
    DefaultNeedsCredentials !String !Int !Text
  | -- | the Redis on the default port answered @PING@ with an error: the
    -- address, and its answer
    DefaultRefusedPing !String !Int !Text
  | -- | what is on the default port did not answer within 'probeWait': the
    -- address
    DefaultSilent !String !Int
  | -- | the connection to the default port failed otherwise than refused:
    -- the address, and the error
    DefaultUnreachable !String !Int !Text
  deriving (Eq)

instance Show RedisProblem where
  show = \case
    EmptyRedisSetting ->
      "the Redis address is set and empty: set the address of a Redis, or unset it"
    DefaultNotRedis host port said ->
      unwords
        [ "something accepts connections on " <> at host port <> ", the default port of Redis,",
          "and is not Redis (" <> answered said <> "): stop it, or set the address of",
          "the Redis to use; the store runs its own Valkey only when nothing listens there"
        ]
    DefaultNeedsCredentials host port said ->
      unwords
        [ "the Redis on " <> at host port <> " demands credentials (" <> T.unpack said <> "):",
          "set its address with them, as redis://USER:PASSWORD@" <> at host port <> "/0"
        ]
    DefaultRefusedPing host port said ->
      unwords
        [ "the Redis on " <> at host port <> " answered PING with an error (" <> T.unpack said <> "):",
          "mend it, or set the address of the Redis to use"
        ]
    DefaultSilent host port ->
      unwords
        [ "something accepts connections on " <> at host port <> ", the default port of Redis,",
          "and gave no answer to PING within " <> show (probeWait `div` 1000000) <> " seconds:",
          "mend or stop it, or set the address of the Redis to use"
        ]
    DefaultUnreachable host port err ->
      unwords
        [ "the default port of Redis, " <> at host port <> ", could not be reached",
          "(" <> T.unpack err <> "): set the address of the Redis to use"
        ]
    where
      at host port = (if ':' `elem` host then "[" <> host <> "]" else host) <> ":" <> show port
      answered said = if T.null said then "it closed without an answer" else "it answered " <> show said

-- | The default port of Redis and Valkey, where the store looks.
redisPort :: Int
redisPort = 6379

-- | The longest wait of the probe, in microseconds: five seconds, the
-- default @busy-reply-threshold@ of Redis and Valkey (module header).
probeWait :: Int
probeWait = 5000000

-- | What a probe of one address found.
data Probe
  = -- | nothing listens there
    Refused
  | -- | the machine has no such address: no IPv6, for @::1@
    NoSuchAddress
  | Answered !ByteString
  | Silent
  | Failed !Text

-- | Decide which Redis the store uses (module header), from what the user
-- set and the port to look at: 'redisPort', which the tests change so as
-- not to touch the machine's own.
chooseRedis :: Int -> Maybe Text -> IO (Either RedisProblem RedisChoice)
chooseRedis port = \case
  Just set
    | T.null (T.strip set) -> return (Left EmptyRedisSetting)
    | otherwise -> return (Right (UserRedis set))
  Nothing ->
    probe "127.0.0.1" >>= \case
      Refused ->
        probe "::1" >>= \case
          Refused -> return (Right OwnValkey)
          NoSuchAddress -> return (Right OwnValkey)
          found -> return (judge "::1" found)
      found -> return (judge "127.0.0.1" found)
  where
    judge host = \case
      Refused -> Right OwnValkey
      NoSuchAddress -> Left (DefaultUnreachable host port "no such address")
      Silent -> Left (DefaultSilent host port)
      Failed err -> Left (DefaultUnreachable host port err)
      Answered bytes
        | "+PONG\r\n" `B.isPrefixOf` bytes -> Right (FoundRedis host port)
        | any (`B.isPrefixOf` bytes) ["-NOAUTH", "-WRONGPASS", "-NOPERM"] ->
            Left (DefaultNeedsCredentials host port (line bytes))
        | "-" `B.isPrefixOf` bytes, "\r\n" `B.isSuffixOf` bytes -> Left (DefaultRefusedPing host port (line bytes))
        | otherwise -> Left (DefaultNotRedis host port (line bytes))
    line = T.strip . T.takeWhile (/= '\n') . T.decodeUtf8With T.lenientDecode . B.take 120
    probe host = do
      let hints = defaultHints {addrFlags = [AI_NUMERICHOST], addrSocketType = Stream}
      infos <- try (getAddrInfo (Just hints) (Just host) (Just (show port)))
      case infos of
        Left (e :: IOException) -> return (failure e)
        Right [] -> return NoSuchAddress
        Right (info : _) ->
          timeout probeWait (try (bracket (openSocket info) close (ask info))) >>= \case
            Nothing -> return Silent
            Just (Left (e :: IOException)) -> return (failure e)
            Just (Right p) -> return p
    ask :: AddrInfo -> Socket -> IO Probe
    ask info s = do
      connect s (addrAddress info)
      sendAll s "*1\r\n$4\r\nPING\r\n"
      Answered <$> answer s
    -- what the server sends until its first line ends, or it closes
    answer s = go B.empty
      where
        go acc
          | "\n" `C8.isInfixOf` acc || B.length acc >= 512 = return acc
          | otherwise =
              recv s 512 >>= \more -> if B.null more then return acc else go (acc <> more)
    failure e = case ioe_errno e of
      Just n
        | Errno n == eCONNREFUSED -> Refused
        | Errno n `elem` [eADDRNOTAVAIL, eAFNOSUPPORT, eNETUNREACH] -> NoSuchAddress
      _ -> Failed (T.pack (show e))
