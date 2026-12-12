-- |
-- Module      : Test.Service
-- License     : MIT
-- Stability   : experimental
--
-- Programs that a test needs, run as plain processes: a Valkey, a node, a
-- database. A test describes the program once ('Service'): its name, its
-- arguments, where it listens and how to know that it is ready. 'withService'
-- starts it in a folder of its own, waits until it is ready, runs the test
-- and always stops it, with every process that it started, however the test
-- ends (an exception, a timeout, Ctrl-C).
--
-- Why plain processes. Nix builds a package and runs its tests inside a
-- sandbox with no network, no Podman and no container runtime, so a test
-- that asks for a container cannot run there. A program of the flake runs
-- in the sandbox as it runs on a workstation.
--
-- Which program. Never the one that the machine has first on its @PATH@:
-- the flake names each program of the tests by an environment variable
-- that holds its full path in the store ('Service.variable'), and a
-- service whose variable is not set fails with its name. Before it
-- starts, the program is asked its version and the answer is compared
-- with the one that the tests expect ('Version'): a different version is an
-- error, not a warning.
--
-- Where a program listens, in order of preference:
--
-- 1. A Unix socket in the service's own folder ('ListenOnSocket'). Nothing
--    else can use the name, and a test that runs beside another one, in the
--    same machine or in a sandbox that has its own network, never meets it.
-- 2. When the program cannot listen on a Unix socket, a TCP port of the
--    loopback interface that the system hands out ('ListenOnLoopback'). The
--    system gives the port to a socket bound to port 0, which is closed
--    again at once and its number passed to the program. Between the two,
--    another process can take that port, which the program then finds out
--    when it starts: it cannot bind, and says so. 'portTaken' recognises
--    that message, and 'withService' then asks for another port and starts
--    the program again. A program never runs on a port that someone else
--    owns, since it would not have started, and no test ever talks to a
--    program that is not its own, since the program of another test runs
--    with other credentials and in another folder.
--
-- Nothing here sleeps. A service is ready when its own output says so
-- ('ReadyOnLine') or when its socket accepts a connection ('ReadyOnConnect',
-- tried again as soon as a try fails), and a service that ends before it is
-- ready is reported at once, with its last lines. The only clock is an upper
-- bound on the wait, so that a program that hangs fails the test instead of
-- holding it for ever.
module Test.Service
  ( Service (..),
    Listen (..),
    Ready (..),
    Place (..),
    Address (..),
    Version (..),
    Running,
    ServiceError (..),
    withService,
    placeOf,
    signalService,
    restartService,
    crashService,
  )
where

import Control.Concurrent.Async (Async, async, cancel, waitCatch, waitSTM)
import Control.Concurrent.STM (TMVar, atomically, newEmptyTMVarIO, orElse, putTMVar, readTMVar)
import Control.Exception (Exception (..), IOException, SomeException, bracket, finally, handle, throwIO, try)
import Control.Monad (filterM, unless)
import Data.Char (isDigit)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, stripPrefix, tails)
import Network.Socket
  ( Family (AF_INET, AF_UNIX),
    SockAddr (SockAddrInet, SockAddrUnix),
    SocketType (Stream),
    bind,
    close,
    connect,
    defaultProtocol,
    getSocketName,
    socket,
    tupleToHostAddress,
  )
import System.Directory (doesDirectoryExist, removeDirectoryRecursive)
import System.Environment (getEnvironment, lookupEnv)
import System.Exit (ExitCode)
import System.IO (Handle, char8, hClose, hGetLine, hSetEncoding)
import System.IO.Error (isEOFError)
import System.Posix.Signals (Signal, sigKILL, sigTERM, signalProcess, signalProcessGroup)
import System.Posix.Temp (mkdtemp)
import System.Posix.Types (ProcessID)
import System.Process
  ( CreateProcess (..),
    ProcessHandle,
    StdStream (..),
    createPipe,
    createProcess,
    getPid,
    proc,
    readCreateProcessWithExitCode,
    waitForProcess,
  )
import System.Timeout (timeout)

-- | Where a service listens.
data Address
  = -- | the path of a Unix socket
    UnixSocket FilePath
  | -- | a TCP port of the loopback interface (127.0.0.1)
    TcpPort Int
  deriving (Eq, Show)

-- | How a service is reached, chosen by the test and made by 'withService'.
data Listen
  = -- | a Unix socket of that file name in the service's folder
    ListenOnSocket String
  | -- | a port of the loopback interface that the system hands out, for
    -- programs that cannot listen on a socket
    ListenOnLoopback

-- | How to know that a service is ready.
data Ready
  = -- | its output has a line with this text: the program's own signal, with
    -- nothing to try again
    ReadyOnLine String
  | -- | its address accepts a connection
    ReadyOnConnect

-- | What a service is given to start: its folder, which it may fill and
-- which is removed when the test ends, the address where it must listen,
-- and the path of a socket of that folder for what else it listens on.
data Place = Place
  { folder :: FilePath,
    listening :: Address,
    socketPath :: String -> FilePath
  }

-- | How to check which program it is: the arguments that make it print its
-- version, and the text of that version as the tests expect it (for
-- example @v32.1@). The answer must hold the text, and no digit may follow
-- it, so that @v32.1@ does not take @v32.10@.
data Version = Version
  { ask :: [String],
    expected :: String
  }

-- | A program and how to run it.
data Service = Service
  { -- | what the messages call it
    name :: String,
    -- | the environment variable that holds the full path of the program:
    -- the flake sets it, and nothing falls back on the @PATH@
    variable :: String,
    -- | how to ask the program for its version, and what it must say
    version :: Version,
    listen :: Listen,
    arguments :: Place -> [String],
    ready :: Ready,
    -- | whether a line of the output says that the program could not bind
    -- the port it was given, so that it is started again on another one
    -- (only for 'ListenOnLoopback')
    portTaken :: String -> Bool
  }

-- | Why a service did not run.
data ServiceError
  = -- | the variable that names the program is not set
    ProgramMissing String String
  | -- | the program says another version than the tests expect: the
    -- service, the program, what it said and what was expected
    WrongVersion String FilePath String String
  | -- | the service ended before it was ready, with its last lines
    EndedEarly String ExitCode [String]
  | -- | the service was not ready within the bound, with its last lines
    NotReady String Int [String]
  | -- | no folder with a path short enough for a Unix socket
    NoShortFolder

instance Show ServiceError where
  show = \case
    ProgramMissing n v ->
      "The "
        <> n
        <> " cannot start: the environment variable "
        <> v
        <> " is not set. It holds the full path of the program, which the flake sets: run the tests under it "
        <> "(nix build, or nix develop for runs with Stack or Cabal)."
    WrongVersion n path said want ->
      "The "
        <> n
        <> " is not the version that the tests expect: "
        <> path
        <> " says\n"
        <> said
        <> "\nand the tests expect "
        <> want
        <> "."
    EndedEarly n c ls -> "The " <> n <> " ended (" <> show c <> ") before it was ready:\n" <> unlines ls
    NotReady n s ls -> "The " <> n <> " was not ready in " <> show s <> " seconds:\n" <> unlines ls
    NoShortFolder -> "No temporary folder has a path short enough for a Unix socket"

instance Exception ServiceError

-- | A service that runs, and may be signalled and started again.
data Running = Running
  { place :: Place,
    service :: Service,
    exe :: FilePath,
    current :: IORef Process
  }

-- | A process of a service, with what watches it.
data Process = Process
  { handle :: ProcessHandle,
    pid :: ProcessID,
    -- | set when the process has ended
    ended :: Async ExitCode,
    -- | what reads its output
    reader :: Async (),
    -- | the last lines of its output, the newest first
    recent :: IORef [String],
    -- | set when the signal of readiness came
    signalled :: TMVar ()
  }

-- | The most that the error of a service shows of its output.
linesKept :: Int
linesKept = 40

-- | How long a service may take to be ready, in seconds. It is no pace: a
-- service is ready as soon as it says so. It is the time after which a
-- program that hangs is given up on.
readyBound :: Int
readyBound = 120

-- | Where a running service listens and where its folder is.
placeOf :: Running -> Place
placeOf = (.place)

-- | Run a service for the length of an action. See the module's comment.
withService :: Service -> (Running -> IO a) -> IO a
withService svc act = do
  exe <-
    lookupEnv svc.variable >>= \case
      Nothing -> throwIO (ProgramMissing svc.name svc.variable)
      Just p -> return p
  withFolder svc.name $ \folder -> do
    checkVersion svc exe folder
    let placeAt listening =
          Place
            { folder,
              listening,
              socketPath = \n -> folder <> "/" <> n
            }
    case svc.listen of
      ListenOnSocket file -> do
        let p = placeAt (UnixSocket (folder <> "/" <> file))
        bracket (startFirst svc exe p) stopRunning act
      ListenOnLoopback -> bracket (startOnPort svc exe placeAt (5 :: Int)) stopRunning act
  where
    startFirst s e p = do
      proc' <- launch s e p
      ref <- newIORef proc'
      let r = Running {place = p, service = s, exe = e, current = ref}
      awaitReady r proc' `onFailure` stopProcess proc'
      return r
    -- A port that the system gave and that someone took meanwhile makes
    -- the program end with a line that says so: another port, and again.
    startOnPort s e placeAt tries = do
      port <- freePort
      let p = placeAt (TcpPort port)
      proc' <- launch s e p
      ref <- newIORef proc'
      let r = Running {place = p, service = s, exe = e, current = ref}
      outcome <- try (awaitReady r proc')
      case outcome of
        Right () -> return r
        Left (err :: ServiceError) -> do
          stopProcess proc'
          taken <- any s.portTaken <$> readIORef proc'.recent
          case err of
            EndedEarly {} | taken, tries > 1 -> startOnPort s e placeAt (tries - 1)
            _ -> throwIO err
    stopRunning r = readIORef r.current >>= stopProcess

-- | The environment of a program, with its home folder in the folder of its
-- service. A program that makes folders in its home (Bitcoin Core does, even
-- to tell its version) then finds one that it may write to, as in the sandbox
-- of @nix build@, where the home is a folder that does not exist.
homeIn :: FilePath -> IO [(String, String)]
homeIn folder = (("HOME", folder) :) . filter ((/= "HOME") . fst) <$> getEnvironment

-- | Ask the program for its version and compare it with the one that the
-- tests expect.
checkVersion :: Service -> FilePath -> FilePath -> IO ()
checkVersion svc exe folder = do
  environment <- homeIn folder
  let asking = (proc exe svc.version.ask) {env = Just environment, cwd = Just folder}
  (_, said, err) <- readCreateProcessWithExitCode asking ""
  let output = said <> err
  unless (mentions svc.version.expected output) $
    throwIO (WrongVersion svc.name exe (take 300 output) svc.version.expected)
  where
    -- the text, and no digit after it
    mentions want = any startsWithWant . tails
      where
        startsWithWant t = case stripPrefix want t of
          Just (c : _) -> not (isDigit c)
          Just [] -> True
          Nothing -> False

-- | Send a signal to the process of a service (not to its children): to
-- stop it in its tracks (@SIGSTOP@) and let it go on (@SIGCONT@), or to
-- kill it as a machine that fails does.
signalService :: Running -> Signal -> IO ()
signalService r sig = readIORef r.current >>= \p -> signalProcess sig p.pid

-- | Stop a service as 'withService' does at the end, and start it again
-- with the same arguments, in the same folder and on the same address,
-- and wait until it is ready.
restartService :: Running -> IO ()
restartService r = do
  old <- readIORef r.current
  stopProcess old
  new <- launch r.service r.exe r.place
  writeIORef r.current new
  awaitReady r new `onFailure` stopProcess new

-- | Kill a service with @SIGKILL@, as a machine that fails does (it flushes
-- nothing), and start it again with the same arguments, in the same folder
-- and on the same address, and wait until it is ready.
crashService :: Running -> IO ()
crashService r = do
  old <- readIORef r.current
  handle (\(_ :: IOException) -> return ()) (signalProcessGroup sigKILL old.pid)
  -- the process is gone: this waits for its end and clears what is left
  stopProcess old
  new <- launch r.service r.exe r.place
  writeIORef r.current new
  awaitReady r new `onFailure` stopProcess new

-- | Start a process of a service in its folder, with its output (and its
-- errors) read by a thread of ours, in a group of processes of its own so
-- that it can be stopped with its children.
launch :: Service -> FilePath -> Place -> IO Process
launch svc exe p = do
  environment <- homeIn p.folder
  (out, w) <- createPipe
  -- one byte a character: a program writes what it likes (Bitcoin Core writes "…"), and a reader
  -- that decodes in the locale of the machine, which is plain ASCII in a sandbox, would stop at it
  hSetEncoding out char8
  (_, _, _, h) <-
    createProcess
      (proc exe (svc.arguments p))
        { cwd = Just p.folder,
          env = Just environment,
          std_in = NoStream,
          std_out = UseHandle w,
          std_err = UseHandle w,
          create_group = True
        }
  -- the pipe's write end belongs to the process now; ours is closed by
  -- createProcess, so the reader sees the end of the output when the
  -- process and its children end
  recent <- newIORef []
  signalled <- newEmptyTMVarIO
  reader <- async (readOutput svc out recent signalled)
  ended <- async (waitForProcess h)
  getPid h >>= \case
    Nothing -> do
      -- already waited for: the process ended before we asked for its id
      cancel reader
      cancel ended
      code <- waitForProcess h
      throwIO (EndedEarly svc.name code [])
    Just pid -> return Process {handle = h, pid, ended, reader, recent, signalled}

-- | Read the output of a process to its end, keeping its last lines, and
-- say when a line holds the text that the service names as its signal.
readOutput :: Service -> Handle -> IORef [String] -> TMVar () -> IO ()
readOutput svc out recent signalled = loop `finally` hClose out
  where
    loop = do
      outcome <- try (hGetLine out)
      case outcome of
        Left e | isEOFError e -> return ()
        Left e -> throwIO e
        Right l -> do
          -- the list is forced, or a chain of unevaluated @take@ calls would keep every line
          atomicModifyIORef' recent (\ls -> let kept = take linesKept (l : ls) in length kept `seq` (kept, ()))
          case svc.ready of
            ReadyOnLine text | text `isInfixOf` l -> atomically (putTMVarOnce signalled)
            _ -> return ()
          loop
    putTMVarOnce v = (readTMVar v >> return ()) `orElse` putTMVar v ()

-- | Wait until the process is ready, as its service says: no sooner, and
-- no later than it ends (which is an error, with its last lines) or the
-- bound passes.
awaitReady :: Running -> Process -> IO ()
awaitReady r p = do
  outcome <- timeout (readyBound * 1000000) $ case r.service.ready of
    ReadyOnLine _ -> atomically ((Right <$> readTMVar p.signalled) `orElse` (Left <$> waitSTM p.ended))
    ReadyOnConnect -> do
      -- the connection is tried again at once whenever it fails: the
      -- only wait is for the next event, the process ending or a connect
      connecting <- async (connectUntilAccepted r.place.listening)
      let result = (Right <$> waitSTM connecting) `orElse` (Left <$> waitSTM p.ended)
      atomically result `finally` cancel connecting
  recent <- readIORef p.recent
  case outcome of
    Nothing -> throwIO (NotReady r.service.name readyBound (reverse recent))
    Just (Right _) -> return ()
    Just (Left code) -> do
      -- the reader may not have read the last lines yet
      _ <- waitCatch p.reader
      final <- readIORef p.recent
      throwIO (EndedEarly r.service.name code (reverse final))

-- | Try to connect until the address accepts.
connectUntilAccepted :: Address -> IO ()
connectUntilAccepted addr = do
  ok <- try (connectOnce addr)
  case ok of
    Right () -> return ()
    Left (_ :: IOException) -> connectUntilAccepted addr

connectOnce :: Address -> IO ()
connectOnce = \case
  UnixSocket path -> go AF_UNIX (SockAddrUnix path)
  TcpPort port -> go AF_INET (SockAddrInet (fromIntegral port) (tupleToHostAddress (127, 0, 0, 1)))
  where
    go family addr = do
      s <- socket family Stream defaultProtocol
      (connect s addr) `finally` close s

-- | A port of the loopback interface that nothing has: the one that the
-- system gives to a socket bound to port 0.
freePort :: IO Int
freePort = do
  s <- socket AF_INET Stream defaultProtocol
  (do bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1))); getSocketName s)
    `finally` close s
    >>= \case
      SockAddrInet port _ -> return (fromIntegral port)
      other -> fail ("The system gave no port: " <> show other)

-- | Stop a process and its children: @SIGTERM@ to its group, which a
-- program takes as the order to end cleanly, then @SIGKILL@ to the group
-- if it is still there when the bound has passed. The kill of the group
-- that follows reaches what the process left behind. Nothing here is
-- cut short by a second Ctrl-C: it is the cleanup that leaves nothing
-- running.
stopProcess :: Process -> IO ()
stopProcess p = do
  quietly (signalProcessGroup sigTERM p.pid)
  _ <- timeout (30 * 1000000) (waitCatch p.ended)
  quietly (signalProcessGroup sigKILL p.pid)
  _ <- waitCatch p.ended
  cancel p.reader
  where
    -- the group may be gone already
    quietly :: IO () -> IO ()
    quietly = handle (\(_ :: IOException) -> return ())

-- | Run an action and, if it fails or is stopped, a cleanup after it.
onFailure :: IO a -> IO () -> IO a
onFailure act cleanup = act `onException'` cleanup
  where
    onException' a c = do
      r <- try a
      case r of
        Right x -> return x
        Left (e :: SomeException) -> c >> throwIO e

-- | A folder for the service, with a path short enough for Unix sockets
-- (at most 107 bytes). It is in memory (@\/dev\/shm@) when there is one,
-- else under the folders that the machine names for temporary files; it
-- is removed with all that is in it afterwards.
withFolder :: String -> (FilePath -> IO a) -> IO a
withFolder template =
  bracket make remove
  where
    make = do
      tmp <- lookupEnv "TMPDIR"
      xdg <- lookupEnv "XDG_RUNTIME_DIR"
      let candidates = ["/dev/shm"] <> maybe [] pure xdg <> maybe [] pure tmp <> ["/tmp"]
      usable <- filterM (\d -> (&& length d <= 60) <$> doesDirectoryExist d) candidates
      tryEach usable
    tryEach [] = throwIO NoShortFolder
    tryEach (d : ds) = do
      made <- try (mkdtemp (d <> "/" <> template <> "-"))
      case made of
        Right path -> return path
        Left (_ :: IOException) -> tryEach ds
    remove = handle (\(_ :: IOException) -> return ()) . removeDirectoryRecursive
