-- |
-- Module      : Haskoin.Store.Startup
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Errors that stop the store from starting, said in words that tell an
-- operator what is wrong and what to do about it.
--
-- = Why
--
-- A store needs a few things from its machine before it can run: a Redis
-- (or Valkey) to share with its fleet, a data directory that it can write,
-- a database that no other process holds, a port or a Unix socket to listen
-- on, and the certificate and key of HTTPS if it is to speak it. When one
-- is missing, the library that finds out throws an exception about its own
-- part, such as @Network.Socket.connect: \<socket: 123\>: does not exist
-- (Connection refused)@ for a Redis that is not running, or a lock that is
-- held for a second store on the same directory. Those say what
-- failed, deep down, but not what it was for: the operator has to guess
-- which of the store's connections it was, and how to fix it.
--
-- This module turns each of those failures into a t'StartupError': one
-- paragraph that names the thing that is missing, the setting that points
-- at it (option and environment variable), and the usual fix. The program
-- prints it and exits with status 1, without the backtrace of an uncaught
-- exception, which is noise for a mistake of configuration.
--
-- = Where the checks are
--
-- Each check sits where the thing is first used, rather than in a list of
-- checks run up front: a check made in advance can pass, and the real use
-- fail a moment later for the same reason, with the old message.
--
-- * Redis: 'connectRedis', the first thing that 'Haskoin.Store.withStore'
--   does, before it opens the database or the network, so that a store
--   without Redis stops at once instead of after the database opened.
-- * The database: 'explainDatabase', around the opening of its folder.
-- * The data directory: 'makeDataDirectory'.
-- * The web server: 'explainListen', around the binding of its port, and
--   'checkReadable' for the files of HTTPS.
--
-- Errors while the store runs are not stopped here. A Redis that goes away
-- later ends the store: its exception reaches the program, which says
-- that it is Redis's, and whatever runs the store starts it again.
module Haskoin.Store.Startup
  ( -- * The error
    StartupError (..),

    -- * Redis
    connectRedis,
    redisConnectInfo,
    shownRedisUrl,
    evictionProblem,

    -- * Files and directories
    makeDataDirectory,
    checkReadable,

    -- * Explanations of other failures
    explainDatabase,
    explainListen,

    -- * Stopping
    stopOnTerminate,
  )
where

import Control.Concurrent (myThreadId)
import Control.Exception
  ( AsyncException (UserInterrupt),
    Exception (..),
    Handler (..),
    IOException,
    SomeException,
    catch,
    catches,
    throwIO,
    throwTo,
    try,
  )
import Data.ByteString.Char8 qualified as C
import Data.Char (chr, digitToInt, isHexDigit)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Database.Redis qualified as R
import Haskoin.Store.Database.Folder (FolderFailure (..))
import Haskoin.Store.Database.Version (folderRefusal)
import Haskoin.Store.Prepare (DatabaseRefused (..))
import Sediment (OpenFailure (LockHeld))
import System.Directory (createDirectoryIfMissing)
import System.IO (IOMode (ReadMode), withFile)
import System.IO.Error
  ( ioeGetErrorString,
    ioeGetFileName,
    isAlreadyInUseError,
    isDoesNotExistError,
    isPermissionError,
  )
import System.Posix.Signals (installHandler, sigTERM)
import System.Posix.Signals qualified as Signals
import System.Timeout (timeout)
import Text.Read (readMaybe)

-- | A reason why the store cannot start, in words for the operator. The
-- program prints the text alone and exits with status 1 ('displayException'
-- is the text).
newtype StartupError = StartupError Text
  deriving (Show, Eq)

instance Exception StartupError where
  displayException (StartupError t) = T.unpack t

-- | Throw a t'StartupError' made of these lines, joined with spaces.
failWith :: [Text] -> IO a
failWith = throwIO . StartupError . T.unwords

-- | What every message about Redis ends with: what it is for, and how to
-- point the store at it.
redisHint :: Text
redisHint =
  T.unwords
    [ "haskoin-store needs a Redis or Valkey server to run: it keeps the tip,",
      "the mempool and the xpub cache that the stores of a fleet share.",
      "Start one (for example `valkey-server` or `redis-server`), or point the store",
      "at a running one with --redis-url or REDIS_URL (redis://[:password@]host:port[/db])."
    ]

-- | How to connect to the Redis of a URL: the default Redis,
-- @redis:\/\/localhost:6379@, for an empty one; the Unix socket at PATH for
-- @unix:PATH@ and @unix:\/\/\/PATH@, with a login for
-- @unix:\/\/[USER]:PASSWORD\@\/PATH@; and what hedis
-- reads of a @redis:\/\/@ URL otherwise, or why it cannot.
--
-- A password with no user, @redis:\/\/:PASSWORD\@HOST:PORT@, is the
-- password of the default user. hedis 0.16 reads an empty user there and
-- sends @AUTH \"\" PASSWORD@, which a server with users (Redis 6 and
-- later, Valkey) refuses as a wrong password; so an empty user is no user,
-- and hedis sends @AUTH PASSWORD@, as @redis-cli -a@ does.
--
-- The user and the password may hold percent escapes, as in any URL: a
-- password with characters that a URL cannot hold as they are (@\@@, @:@,
-- @\/@, @%@ and the like) is written @%40@ and so on, and decoded here, as
-- @redis-cli -u@ and the clients of other languages decode it. hedis
-- leaves them as written. An escape that is not two hexadecimal digits is
-- refused.
--
-- A socket takes no database in the URL, and a password only in the
-- @unix:\/\/@ form. The tests reach their Redis through a socket, so that
-- tests that run at once each have their own without a port of the machine.
redisConnectInfo :: String -> Either String R.ConnectInfo
redisConnectInfo = \case
  "" -> Right R.defaultConnectInfo
  'u' : 'n' : 'i' : 'x' : ':' : '/' : '/' : rest -> socketUrl rest
  'u' : 'n' : 'i' : 'x' : ':' : path
    | null path -> Left "a Unix socket needs a path"
    | otherwise -> Right R.defaultConnectInfo {R.connectAddr = R.ConnectAddrUnixSocket path}
  url -> unescaped . noEmptyUser =<< R.parseConnectInfo url
  where
    -- @unix:\/\/[USER]:PASSWORD\@\/PATH@, or @unix:\/\/\/PATH@ with none
    socketUrl rest = case break (== '/') rest of
      ("", path@('/' : _)) -> Right R.defaultConnectInfo {R.connectAddr = R.ConnectAddrUnixSocket path}
      (authority, path@('/' : _))
        | (login, '@' : "") <- break (== '@') authority,
          (user, ':' : pass) <- break (== ':') login ->
            unescaped . noEmptyUser $
              R.defaultConnectInfo
                { R.connectAddr = R.ConnectAddrUnixSocket path,
                  R.connectAuth = Just (C.pack pass),
                  R.connectUsername = Just (C.pack user)
                }
        | otherwise -> Left "a URL of a Unix socket with a login is unix://USER:PASSWORD@/PATH, or unix://:PASSWORD@/PATH for the default user"
      _ -> Left "a URL of a Unix socket needs an absolute path, unix:///PATH"
    noEmptyUser info
      | info.connectUsername == Just "" = info {R.connectUsername = Nothing}
      | otherwise = info
    unescaped info = do
      auth <- traverse unescape info.connectAuth
      user <- traverse unescape info.connectUsername
      return info {R.connectAuth = auth, R.connectUsername = user}
    unescape = fmap C.pack . go . C.unpack
    go = \case
      [] -> Right []
      '%' : a : b : more | isHexDigit a, isHexDigit b -> (chr (16 * digitToInt a + digitToInt b) :) <$> go more
      '%' : _ -> Left "a percent escape of the user or the password of the Redis URL is not two hexadecimal digits"
      c : more -> (c :) <$> go more

-- | A URL of Redis as a message may show it: the password replaced by
-- @***@ (all of what is before the \@ when it names no user). A message
-- of the start goes to the journal or a screen, which are no place for a
-- password.
shownRedisUrl :: String -> Text
shownRedisUrl url = case T.breakOn "://" whole of
  (scheme, rest)
    | not (T.null rest),
      (authority, path) <- T.break (== '/') (T.drop 3 rest),
      (withAt, hostPort) <- T.breakOnEnd "@" authority,
      not (T.null withAt) ->
        let user = T.takeWhile (/= ':') (T.dropEnd 1 withAt)
            hidden = if T.any (== ':') withAt then user <> ":***" else "***"
         in scheme <> "://" <> hidden <> "@" <> hostPort <> path
  _ -> whole
  where
    whole = T.pack url

-- | The microseconds that the start gives Redis to answer a command: six
-- seconds, one more than the bound of the connection (five, the
-- @connectTimeout@ that 'connectRedis' gives hedis). hedis connects at the
-- first command, so the first answer includes the connection: a server
-- that does not accept it is told as such, by hedis's bound, before this
-- one ends.
redisAnswerWait :: Int
redisAnswerWait = 6000000

-- | Connect to the Redis of the fleet at this URL (empty for the default,
-- @redis:\/\/localhost:6379@, and @unix:PATH@ or @unix:\/\/@ for a Unix socket, as
-- 'redisConnectInfo' reads it), and make sure that it answers: a ping must
-- come back as @PONG@. Throws a t'StartupError' that says what went wrong:
-- the URL is not one of Redis, nothing listens there, the name of the host
-- is unknown, Redis wants a password or another one, or it does not accept
-- the connection within five seconds or answer within six
-- (@redisAnswerWait@), or it would not evict the xpub cache, or may evict
-- other keys of the store's ('evictionProblem').
--
-- The check of the answer is the point: @checkedConnect@ of hedis only
-- makes sure that a reply came, and a Redis that wants a password replies
-- to a ping with an error, so without the check a store would start and
-- then answer 503 to every request.
connectRedis :: String -> IO R.Connection
connectRedis url = do
  info <- either badURL return (redisConnectInfo url)
  -- hedis waits for ever by default for a host that drops the packets
  let info' = info {R.connectTimeout = Just (fromMaybe 5 info.connectTimeout)}
  conn <- R.connect info' `catch` \(e :: IOException) -> unreachable (show e)
  answer <-
    try (timeout redisAnswerWait (R.runRedis conn R.ping)) >>= \case
      Left e -> failed e
      Right r -> return r
  case answer of
    Nothing ->
      failWith ["Redis at", shown, "did not answer within six seconds.", redisHint]
    Just (Right R.Pong) -> do
      -- a server that does not evict the cache only, or may evict the pool's keys,
      -- is refused before use
      memory <- try (timeout redisAnswerWait (R.runRedis conn (R.sendRequest ["INFO", "memory"])))
      case memory of
        Right (Just (Right text)) ->
          either (failWith . (["Redis at", shown] <>) . pure) (const (return conn)) (evictionProblem text)
        Right (Just (Left reply)) ->
          failWith
            [ "Redis at",
              shown,
              "refused INFO memory:",
              replyText reply <> ".",
              "The store reads it to make sure that the server evicts only the xpub cache:",
              "let the store's user run INFO (the ACL category @dangerous holds it)."
            ]
        Right Nothing -> failWith ["Redis at", shown, "did not answer INFO memory within six seconds.", redisHint]
        Left e -> failed e
    Just (Right other) ->
      failWith ["Redis at", shown, "answered a ping with", T.pack (show other) <> ".", redisHint]
    Just (Left reply) -> replied reply
  where
    shown = if null url then "redis://localhost:6379" else shownRedisUrl url
    badURL :: String -> IO b
    badURL why =
      failWith
        [ "--redis-url (or REDIS_URL)",
          T.pack (show (shownRedisUrl url)),
          "is not a Redis URL:",
          T.pack why <> ".",
          "It should look like redis://localhost:6379, redis://:password@host:port/db,",
          "or unix:/path/to/redis.sock."
        ]
    unreachable :: String -> IO b
    unreachable why
      | "refused" `isInfixOf` why =
          failWith ["Cannot connect to Redis at", shown <> ": nothing is listening there.", redisHint]
      | "does not exist" `isInfixOf` why || "Name or service not known" `isInfixOf` why =
          failWith ["Cannot connect to Redis at", shown <> ": the host name is unknown.", redisHint]
      | otherwise =
          failWith ["Cannot connect to Redis at", shown <> ":", T.pack why <> ".", redisHint]
    failed :: SomeException -> IO a
    failed e
      | Just (io :: IOException) <- fromException e = unreachable (show io)
      | Just (R.ConnectTimeout _) <- fromException e =
          failWith ["Redis at", shown, "did not accept a connection within five seconds.", redisHint]
      | Just (R.ConnectAuthError reply) <- fromException e = replied reply
      | Just (R.ConnectSelectError reply) <- fromException e =
          failWith
            [ "Redis at",
              shown,
              "refused the database number in the URL:",
              replyText reply <> ".",
              "Use a database that the server has (0 to 15 by default)."
            ]
      | otherwise = throwIO e
    replied :: R.Reply -> IO b
    replied reply
      | any (`T.isPrefixOf` msg) ["NOAUTH", "WRONGPASS", "ERR AUTH", "ERR invalid password"] =
          failWith
            [ "Redis at",
              shown,
              "refused the store:",
              msg <> ".",
              "It needs a password, or another one: put it in the URL,",
              "as redis://:password@host:port, or redis://user:password@host:port."
            ]
      | otherwise =
          failWith ["Redis at", shown, "answered with an error:", msg <> ".", redisHint]
      where
        msg = replyText reply

-- | Why the store cannot use a Redis whose @INFO memory@ says this, if
-- it cannot. The store sets an expiry on every entry of the xpub cache and
-- on no other key, and leaves it to Redis to evict entries when it needs
-- the memory. That works only with a @volatile-@ policy, which evicts keys
-- that have an expiry and no other, and with a @maxmemory@ above 0, the
-- bound at which it starts:
--
-- * an @allkeys-@ policy may evict any key, the shared mempool's among
--   them, with nothing to say so;
-- * @noeviction@, or @maxmemory@ 0 or not said, would never evict an
--   entry: the cache would grow until the pool's writes fail and every
--   store of the fleet stops;
-- * a policy that is none of these, or not said, leaves it unknown what
--   the server does.
--
-- The check is of the server, not of this store, whether or not it uses
-- the cache: another store of the fleet may. It reads @INFO memory@ only,
-- which managed services answer when they refuse @CONFIG@. A change made
-- while the store runs, by @CONFIG SET@, is not seen.
evictionProblem :: C.ByteString -> Either Text ()
evictionProblem info = case (policies, limit) of
  ([], _) ->
    Left . T.unwords $
      [ "does not say its maxmemory-policy in INFO memory, so nothing says that it evicts the xpub cache",
        "and never the shared mempool.",
        howTo
      ]
  (policy : _, _)
    | "allkeys-" `T.isPrefixOf` policy ->
        Left . T.unwords $
          [ "has the maxmemory-policy",
            policy <> ",",
            "which lets it evict any key when it is full, the keys of the shared mempool among them,",
            "with nothing to say so.",
            howTo
          ]
    | policy == "noeviction" ->
        Left . T.unwords $
          [ "has the maxmemory-policy noeviction, so it would never evict an entry of the xpub cache:",
            "the cache would grow until the writes of the shared mempool fail and every store stops.",
            howTo
          ]
    | not ("volatile-" `T.isPrefixOf` policy) ->
        Left . T.unwords $
          ["has the maxmemory-policy", policy <> ",", "which the store does not know.", howTo]
  (policy : _, configured)
    | maybe True (<= 0) configured ->
        Left . T.unwords $
          [ "has the maxmemory-policy",
            policy <> ",",
            "but no maxmemory (0, or not said, or not a number), so it would never evict an entry of the xpub",
            "cache: the cache would grow until the writes of the shared mempool fail and every store stops.",
            howTo
          ]
  _ -> Right ()
  where
    policies = values "maxmemory_policy:"
    limit = listToMaybe (values "maxmemory:") >>= \v -> readMaybe (T.unpack v) :: Maybe Integer
    -- the first line that has the name exactly: not maxmemory_human: nor
    -- maxmemory_policy:
    values name =
      [ T.strip (T.pack (C.unpack v))
      | l <- C.lines info,
        Just v <- [C.stripPrefix name (C.filter (/= '\r') l)]
      ]
    howTo =
      T.unwords
        [ "Set the two lines maxmemory <size> (for example 2gb) and maxmemory-policy volatile-lru in its",
          "configuration (valkey.conf), or run CONFIG SET maxmemory <size> and",
          "CONFIG SET maxmemory-policy volatile-lru, or set the matching parameters of a managed service.",
          "Or give the store another Redis with --redis-url."
        ]

-- | The text of a reply of Redis, for a message.
replyText :: R.Reply -> Text
replyText =
  T.dropWhileEnd (== '.') . T.strip . \case
    R.Error e -> T.pack (C.unpack e)
    R.SingleLine s -> T.pack (C.unpack s)
    other -> T.pack (show other)

-- | Make the data directory of the store, and its parents, if they are not
-- there. Throws a t'StartupError' that names the directory and the option
-- (@--dir@, @DIR@) if it cannot be made.
makeDataDirectory :: FilePath -> IO ()
makeDataDirectory dir =
  createDirectoryIfMissing True dir `catch` \(e :: IOException) ->
    failWith
      [ "Cannot create the data directory",
        T.pack dir <> ":",
        T.pack (reason e) <> ".",
        "Set --dir (or DIR) to a directory that the user running haskoin-store can write."
      ]
  where
    reason e
      | isPermissionError e = "permission denied"
      | isDoesNotExistError e = "a parent directory does not exist and cannot be made"
      | otherwise = ioeGetErrorString e

-- | Make sure that a file named by an option can be read, before a library
-- tries and fails with a message that does not name the option. The first
-- argument is the option, such as @--tls-cert@.
checkReadable :: Text -> FilePath -> IO ()
checkReadable option path =
  withFile path ReadMode (\_ -> return ()) `catch` \(e :: IOException) ->
    failWith
      [ option,
        T.pack path <> ":",
        T.pack (reason e) <> "."
      ]
  where
    reason e
      | isDoesNotExistError e = "no such file"
      | isPermissionError e = "the user running haskoin-store may not read it"
      | otherwise = ioeGetErrorString e

-- | Open the database in this directory with a function in the style of
-- @withX@, and run an action with it, explaining the usual failures of the
-- opening: another process holds the database (most often a store that is
-- still running, with the same @--dir@ and network), or the user may not
-- write it. A folder that this store can never open (a manifest of another
-- format or unreadable, another version) is a t'Haskoin.Store.Prepare.DatabaseRefused', which
-- ends the program with 78, not 1: see 'folderRefusal'. Only the opening is explained: once the action has started,
-- an error of the action goes through as it is, since it is not about
-- opening the database.
explainDatabase :: forall r a. FilePath -> ((r -> IO a) -> IO a) -> (r -> IO a) -> IO a
explainDatabase dir open action = do
  started <- newIORef False
  let opening :: (Exception e) => (e -> IO a) -> e -> IO a
      opening say e =
        readIORef started >>= \case
          True -> throwIO e
          False -> say e
  open (\r -> writeIORef started True >> action r)
    `catches` [Handler (opening refused), Handler (opening explain)]
  where
    refused :: FolderFailure -> IO a
    refused = \case
      FolderNotOpened _ (LockHeld _) ->
        failWith
          [ "The database in",
            T.pack dir,
            "is in use by another process, most likely another haskoin-store",
            "with the same --dir and --net. Stop that one first,",
            "or give this one a data directory of its own with --dir."
          ]
      e -> case folderRefusal e of
        -- only the operator can settle it: exit 78, which is not restarted
        Just why -> throwIO (DatabaseRefused (T.pack why))
        Nothing -> failWith [T.pack (displayException e)]
    explain (e :: IOException)
      | "Permission denied" `isInfixOf` why =
          failWith
            [ about <> "permission denied.",
              "Run haskoin-store as the user that owns the directory, or set --dir to another one."
            ]
      | otherwise =
          failWith [about <> T.pack (ioeGetErrorString e) <> "."]
      where
        why = show e
        -- the file is said too: it may not be one of the database
        about =
          "Cannot open the database in " <> T.pack dir <> ": " <> maybe "" ((<> ": ") . T.pack) (ioeGetFileName e)

-- | Run an action that binds the web server to this address (as the
-- operator gave it, such as @127.0.0.1:3000@ or a socket's path), and
-- explain why it could not: the address is in use, the port needs root,
-- or the host is not an address of this machine. The action gets an
-- action to run as soon as it listens (Warp's @setBeforeMainLoop@): only
-- errors before then are explained, and those after go through as they
-- are, since they are not about binding.
explainListen :: Text -> (IO () -> IO a) -> IO a
explainListen address action = do
  listening <- newIORef False
  action (writeIORef listening True) `catch` \(e :: IOException) ->
    readIORef listening >>= \case
      True -> throwIO e
      False -> explain e
  where
    explain e
      | isAlreadyInUseError e || "in use" `isInfixOf` show e =
          failWith
            [ "Cannot listen on",
              address <> ": another program is using it, perhaps another haskoin-store.",
              "Stop it, or choose another port with --port (or PORT), or another socket with --socket."
            ]
      | isPermissionError e =
          failWith
            [ "Cannot listen on",
              address <> ": permission denied.",
              "Ports below 1024 need root: use a higher --port, or a proxy in front of the store."
            ]
      | "Cannot assign requested address" `isInfixOf` show e || isDoesNotExistError e =
          failWith
            [ "Cannot listen on",
              address <> ": the host is not an address of this machine.",
              "Set --host (or HOST) to one of its addresses, or to * for all of them."
            ]
      | otherwise =
          failWith ["Cannot listen on", address <> ":", T.pack (ioeGetErrorString e)]

-- | Make SIGTERM stop the program as SIGINT does: from now on it reaches
-- the thread that calls this, the main thread of the program, as the
-- exception 'UserInterrupt', which unwinds the program through everything
-- that it has open. It gives back the handler that was there.
--
-- SIGTERM is what systemd, Podman and Kubernetes send to stop a service,
-- and the runtime of GHC handles only SIGINT. Without this the store is
-- killed where it stands, with its database open and its leases in Redis
-- held for the fleet to wait out; as the first process of a container,
-- which ignores a signal that it has no handler for, it is not stopped
-- at all until the kill that follows.
stopOnTerminate :: IO Signals.Handler
stopOnTerminate = do
  thread <- myThreadId
  installHandler sigTERM (Signals.Catch (throwTo thread UserInterrupt)) Nothing
