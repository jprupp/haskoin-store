-- |
-- Module      : Haskoin.Store.Container
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The containers that a store owns: its node and its Valkey, each run by
-- rootless Podman, each alive only while the store is. This module holds
-- what both have in common: finding Podman and checking that it can run
-- them, running the @podman@ program, and the life of an owned container
-- from its start to its exit. "Haskoin.Store.Container.Image" builds their
-- images, "Haskoin.Store.Container.Node" and
-- "Haskoin.Store.Container.Valkey" run them. @docs/containers.md@ is the
-- design as a whole.
--
-- = Owned: the container runs only while the store does
--
-- A container outlives the program that started it: Podman's monitor,
-- @conmon@, keeps it running when the store exits, and a store killed with
-- @SIGKILL@ runs no cleanup. So the container watches its owner itself.
-- Before it starts the container, the store listens on a Unix socket of
-- the run directory, the /owner socket/. The entry point of the image
-- (@entrypoint.sh@ next to this module) connects to it and holds the
-- connection. When the connection ends, it sends @SIGTERM@ to the program,
-- which stops as it does at any clean stop. The kernel closes the store's
-- end however the store ends, so a store that dies stops its containers,
-- and they flush what they hold first. A container that cannot connect,
-- because no store listens, stops at once.
--
-- The alternative was to run @podman run@ as a child of the store with a
-- signal on the death of its parent (@PR_SET_PDEATHSIG@). The signal
-- follows the death of the thread that made the child, not of the
-- process, which in GHC's threaded runtime is any thread at all, and it
-- needs a helper program to set; and Podman forwards it to the container
-- only while the @podman@ process lives. The socket needs neither.
--
-- The store's ends of the owner socket are close-on-exec, and every
-- @podman@ is run with the other descriptors closed: a child process that
-- kept the connection open would keep the container running after the
-- store died.
--
-- = Events, never a poll
--
-- * The container's exit is the exit of @podman run@, which the store runs
--   attached, as a child: an 'Async' to wait on ('exited').
-- * The container is ready when its program prints the line that says so:
--   its output is read line by line, and each line goes to the caller's
--   log as well.
-- * Nothing here waits for a time. A wait that has no event to end it, such
--   as the flush of a node at its stop, is unbounded, and its progress is
--   the program's own log.
--
-- = One owner for one directory
--
-- A lock file in the run directory ('lockFile') says which process owns
-- the containers of a directory. With the lock held, a container that
-- carries the label of the directory ('label') is left from an earlier run
-- whose owner is gone: 'removeStale' waits for it to exit, and removes it.
module Haskoin.Store.Container
  ( -- * Podman
    Podman (..),
    findPodman,
    PodmanInfo (..),
    checkPodman,
    podmanRun,
    podmanStatus,

    -- * Errors
    ContainerError (..),

    -- * Owned containers
    Launch (..),
    Running (..),
    launch,
    release,
    awaitExit,
    lastLines,

    -- * Directories
    Lock,
    lockDirectory,
    unlockDirectory,
    lockFile,
    removeStale,
    label,
    containerName,
    checkSocketPath,
    absoluteDirectory,
  )
where

import Control.Concurrent.Async (Async, async, race, wait, waitCatch)
import Control.Concurrent.MVar (MVar, newEmptyMVar, readMVar, tryPutMVar)
import Control.Exception (IOException, try)
import Control.Monad (void, when)
import Data.Aeson (Value (..), eitherDecodeStrict')
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as C8
import Data.Char (isDigit, isSpace)
import Data.Foldable (toList)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (dropWhileEnd)
import Data.Sequence (Seq)
import Data.Sequence qualified as Seq
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.Encoding.Error qualified as T
import GHC.IO.Handle.Lock (LockMode (..), hTryLock, hUnlock)
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Store.Exception (onException)
import Haskoin.Util (encodeHex)
import Network.Socket
  ( Family (..),
    SockAddr (..),
    Socket,
    SocketType (..),
    accept,
    bind,
    close,
    defaultProtocol,
    listen,
    setCloseOnExecIfNeeded,
    socket,
    withFdSocket,
  )
import System.Directory
  ( createDirectoryIfMissing,
    findExecutable,
    makeAbsolute,
    removePathForcibly,
  )
import System.Exit (ExitCode (..))
import System.Posix.User (getEffectiveUserName)
import System.FilePath ((</>))
import System.IO (BufferMode (..), Handle, IOMode (..), hClose, hSetBuffering, openFile)
import System.IO.Error (isAlreadyInUseError)
import System.Process
  ( CreateProcess (..),
    StdStream (..),
    createPipe,
    createProcess,
    proc,
    readCreateProcessWithExitCode,
    waitForProcess,
  )
import Data.ByteString.Short (fromShort)

-- | The @podman@ program to run, by its path.
newtype Podman = Podman FilePath
  deriving (Eq, Show)

-- | Everything that can stop a container from being built, started or
-- stopped as the store needs it. Each says what to do about it in its
-- 'Show'; none has a default that hides it.
data ContainerError
  = -- | no @podman@ on the @PATH@
    PodmanNotFound
  | -- | @podman@ with these arguments exited with this code, and printed
    -- this on its standard error
    PodmanFailed ![String] !Int !Text
  | -- | this Podman is older than 'minimumPodman'
    PodmanTooOld !Text
  | -- | rootless Podman without a range of subordinate user and group ids
    -- for the user: it cannot unpack the images, whose files belong to
    -- other ids than root. The user's name
    NoSubordinateIds !Text
  | -- | the release archive of a node was not the one pinned: its URL, the
    -- SHA-256 pinned, and the SHA-256 of what was downloaded
    ReleaseHashMismatch !Text !Text !Text
  | -- | the machine is of an architecture for which no release is pinned
    UnsupportedArchitecture !Text
  | -- | the build of an image failed for another reason: its reference,
    -- the exit code of @podman build@ and the last lines it printed
    ImageBuildFailed !String !Int ![Text]
  | -- | another process holds the lock of this run directory
    DirectoryInUse !FilePath
  | -- | a Unix socket would have this path, longer than the 107 bytes that
    -- Linux takes
    SocketPathTooLong !FilePath
  | -- | the container exited before it was ready: its name, its exit code
    -- and the last lines that it printed
    ContainerExited !String !ExitCode ![Text]
  | -- | the node's data directory was written by a newer node than the one
    -- that this store pins: the directory, the version found, the version
    -- pinned
    NodeDirectoryNewer !FilePath !Text !Text
  | -- | the node's data directory was written by the other node software:
    -- the directory and what its version file says
    NodeDirectoryOtherKind !FilePath !Text
  | -- | the node's data directory has files and no version file: the store
    -- does not know which node wrote it
    NodeDirectoryUnversioned !FilePath
  | -- | the version file of the node's data directory cannot be read: its
    -- path and what it holds
    VersionFileUnreadable !FilePath !Text
  | -- | an argument for the node that would break what the store relies on,
    -- and why
    RefusedNodeArgument !String !Text
  | -- | a network that no node of the store runs
    UnknownNetwork !String
  | -- | the node said that it was ready and then answered JSON-RPC with
    -- this failure
    NodeNotAnswering !Text
  deriving (Eq)

instance Show ContainerError where
  show = \case
    PodmanNotFound ->
      "podman is not on the PATH: install Podman 4.0 or newer, or name it with --podman"
    PodmanFailed args code err ->
      "podman " <> unwords args <> " exited with " <> show code <> ": " <> T.unpack (T.strip err)
    PodmanTooOld v ->
      "Podman " <> T.unpack v <> " is too old: the store needs Podman 4.0 or newer"
    NoSubordinateIds user ->
      unwords
        [ "rootless Podman has no subordinate user and group ids for",
          T.unpack user <> ":",
          "add a range of 65536 to /etc/subuid and /etc/subgid",
          "(usermod --add-subuids 100000-165535 --add-subgids 100000-165535",
          T.unpack user <> "), then run podman system migrate"
        ]
    ReleaseHashMismatch url expected actual ->
      unwords
        [ "the release archive",
          T.unpack url,
          "has SHA-256",
          T.unpack actual,
          "where this store pins",
          T.unpack expected <> ":",
          "it is not the release that this store was made for, and the image was not built"
        ]
    UnsupportedArchitecture arch ->
      "no node release is pinned for the architecture " <> T.unpack arch
    ImageBuildFailed ref code ls ->
      unlines $
        ("podman build of " <> ref <> " exited with " <> show code <> "; it needs the network, its last lines:")
          : map T.unpack ls
    DirectoryInUse dir ->
      "another store owns the containers of " <> dir <> " (its lock file is held)"
    SocketPathTooLong path ->
      "the Unix socket " <> path <> " would be longer than 107 bytes: choose a shorter directory"
    ContainerExited name code ls ->
      unlines $
        ("the container " <> name <> " exited with " <> show code <> " before it was ready; its last lines:")
          : map T.unpack ls
    NodeDirectoryNewer dir found pinned ->
      unwords
        [ "the node's data directory",
          dir,
          "was last run by version",
          T.unpack found,
          "of the node, newer than the",
          T.unpack pinned,
          "that this store runs: run a store that pins",
          T.unpack found,
          "or newer"
        ]
    NodeDirectoryOtherKind dir found ->
      "the node's data directory " <> dir <> " belongs to another node: " <> T.unpack found
    NodeDirectoryUnversioned dir ->
      unwords
        [ "the node's data directory",
          dir,
          "holds files but no version file " <> show versionFileName <> ":",
          "write in it the node and the version that last ran on it,",
          "as \"bitcoin-core 32.1\" or \"bitcoin-cash-node 29.2.0\""
        ]
    VersionFileUnreadable path t ->
      "the version file " <> path <> " cannot be read: " <> show t
    RefusedNodeArgument arg why ->
      "the node argument " <> arg <> " is refused: " <> T.unpack why
    UnknownNetwork net ->
      "no node of the store runs the network " <> net
    NodeNotAnswering why ->
      "the node said it was ready, and its JSON-RPC then failed: " <> T.unpack why

-- | The name of the version file in a node's data directory: here so that
-- the error that names it needs no import of the node's module.
versionFileName :: FilePath
versionFileName = "haskoin-store-node.version"

-- | The @podman@ of the @PATH@.
findPodman :: IO (Either ContainerError Podman)
findPodman = maybe (Left PodmanNotFound) (Right . Podman) <$> findExecutable "podman"

-- | Run @podman@ and give its exit code and both of its outputs. The
-- descriptors of the store other than the three given are closed in the
-- child.
podmanStatus :: Podman -> [String] -> IO (ExitCode, String, String)
podmanStatus (Podman path) args =
  readCreateProcessWithExitCode ((proc path args) {close_fds = True}) ""

-- | Run @podman@ and give its standard output, without the white space at
-- its end, or the failure.
podmanRun :: Podman -> [String] -> IO (Either ContainerError String)
podmanRun p args =
  podmanStatus p args >>= \case
    (ExitSuccess, out, _) -> return (Right (dropWhileEnd isSpace out))
    (ExitFailure code, _, err) -> return (Left (PodmanFailed args code (T.pack err)))

-- | What 'checkPodman' found.
data PodmanInfo = PodmanInfo
  { -- | the version of Podman, as @6.2.1@
    version :: !Text,
    -- | whether it runs rootless
    rootless :: !Bool,
    -- | the architecture of the machine, as Podman names it: @amd64@,
    -- @arm64@
    arch :: !Text
  }
  deriving (Eq, Show)

-- | The oldest Podman that the store takes.
minimumPodman :: [Int]
minimumPodman = [4, 0]

-- | Check that Podman can run the store's containers: version 4.0 or
-- newer, and, rootless, a range of subordinate ids for the user, without
-- which no image unpacks ('NoSubordinateIds'). It asks @podman info@ once.
checkPodman :: Podman -> IO (Either ContainerError PodmanInfo)
checkPodman p = do
  user <- T.pack <$> getEffectiveUserName
  podmanRun p ["info", "--format", "json"] >>= \case
    Left e -> return (Left e)
    Right out -> return $ case eitherDecodeStrict' (C8.pack out) of
      Left e -> Left (PodmanFailed ["info", "--format", "json"] 0 (T.pack ("unreadable answer: " <> e)))
      Right v -> judge user v
  where
    judge user v = do
      version <- text ["version", "Version"] v
      arch <- text ["host", "arch"] v
      let rootless = case path ["host", "security", "rootless"] v of
            Just (Bool b) -> b
            _ -> False
      when (numbers version < minimumPodman) (Left (PodmanTooOld version))
      when (rootless && not (subordinate v)) (Left (NoSubordinateIds user))
      return PodmanInfo {version, rootless, arch}
    -- rootless with sub-ids maps more than the one id of the user
    subordinate v = case path ["host", "idMappings", "uidmap"] v of
      Just (Array ms) -> length ms > 1
      _ -> False
    path ks v = foldl (\acc k -> acc >>= field k) (Just v) ks
    field k (Object o) = KeyMap.lookup (Key.fromText k) o
    field _ _ = Nothing
    text ks v = case path ks v of
      Just (String t) -> Right t
      _ -> Left (PodmanFailed ["info", "--format", "json"] 0 ("no " <> T.intercalate "." ks <> " in the answer"))
    numbers = map (read . T.unpack) . takeWhile (not . T.null) . map (T.takeWhile isDigit) . T.splitOn "."

-- | How to run an owned container.
data Launch = Launch
  { podman :: !Podman,
    -- | the container's name
    name :: !String,
    -- | its label, which 'removeStale' looks for
    labelled :: !(String, String),
    -- | the run directory, mounted in the container at 'runInside'
    runDir :: !FilePath,
    -- | the file name of the owner socket in the run directory
    owner :: !FilePath,
    -- | more options of @podman run@: volumes, published ports
    options :: ![String],
    -- | the image
    image :: !String,
    -- | the arguments of the entry point after the owner socket: the TCP
    -- port to relay to @rpc.sock@, or @-@, then the program and its
    -- arguments
    command :: ![String],
    -- | whether a line that the container printed says that it is ready
    ready :: !(Text -> Bool),
    -- | where each line that the container prints goes
    log :: !(Text -> IO ())
  }

-- | An owned container that runs.
data Running = Running
  { -- | its name
    name :: !String,
    -- | the exit of @podman run@, which is the exit of the container, with
    -- the exit code of its program: an event to wait on
    exited :: !(Async ExitCode),
    -- | the store's end of the owner connection
    held :: !Socket,
    -- | the last lines that it printed
    tail :: !(IORef (Seq Text)),
    -- | the reader of its output, which ends at its exit
    reader :: !(Async ())
  }

-- | Where the run directory is in a container.
runInside :: FilePath
runInside = "/run/haskoin"

-- | The label of the containers of a directory, by its absolute path.
label :: FilePath -> (String, String)
label dir = ("io.haskoin.store.directory", dir)

-- | The name of a container of the store for a directory: the kind of
-- container, then a hash of the path, so that two stores of one machine
-- never take the same name, and a stale container of a directory has the
-- name that a new one would take.
containerName :: String -> FilePath -> String
containerName kind dir =
  "haskoin-store-" <> kind <> "-" <> take 12 (T.unpack (encodeHex (fromShort (sha256 (C8.pack dir)).get)))

-- | Start an owned container and wait until it is ready: the owner socket
-- first, then @podman run@, then the connection of the entry point, then
-- the line that says that it is ready. A container that exits before is
-- 'ContainerExited', with what it printed. The caller holds the lock of
-- the run directory ('lockDirectory'), so that the owner socket that is
-- there is a stale one.
launch :: Launch -> IO (Either ContainerError Running)
launch l = do
  let ownerPath = l.runDir </> l.owner
  checkSocketPath ownerPath >>= \case
    Left e -> return (Left e)
    Right () -> do
      removePathForcibly ownerPath
      listener <- socket AF_UNIX Stream defaultProtocol
      withFdSocket listener setCloseOnExecIfNeeded
      bind listener (SockAddrUnix ownerPath) `onException` close listener
      listen listener 1 `onException` close listener
      (readEnd, writeEnd) <- createPipe
      let Podman path = l.podman
          (k, v) = l.labelled
          args =
            ["run", "--rm", "--name", l.name, "--label", k <> "=" <> v]
              <> ["--security-opt", "label=disable", "--volume", l.runDir <> ":" <> runInside]
              <> l.options
              <> [l.image, runInside </> l.owner]
              <> l.command
      (_, _, _, ph) <-
        createProcess
          (proc path args)
            { std_in = NoStream,
              std_out = UseHandle writeEnd,
              std_err = UseHandle writeEnd,
              close_fds = True
            }
          `onException` (close listener >> hClose readEnd >> hClose writeEnd)
      ready <- newEmptyMVar
      tailRef <- newIORef Seq.empty
      hSetBuffering readEnd LineBuffering
      reader <- async (readLines l readEnd tailRef ready)
      exited <- async (waitForProcess ph)
      -- the owner connection, unless the container ends first
      race (accept listener) (wait exited) >>= \case
        Right code -> do
          close listener
          failed l.name code reader tailRef
        Left (held, _) -> do
          withFdSocket held setCloseOnExecIfNeeded
          close listener
          removePathForcibly ownerPath
          let running = Running {name = l.name, exited, held, tail = tailRef, reader}
          race (readMVar ready) (wait exited) >>= \case
            Left () -> return (Right running)
            Right code -> do
              close held
              failed l.name code reader tailRef
  where
    failed name code reader tailRef = do
      void (waitCatch reader)
      Left . ContainerExited name code . toList <$> readIORef tailRef

-- | Read the lines that a container prints until its end: each to the log,
-- the last forty kept, and the first that says that it is ready signalled.
readLines :: Launch -> Handle -> IORef (Seq Text) -> MVar () -> IO ()
readLines l h tailRef ready = go
  where
    go =
      try (C8.hGetLine h) >>= \case
        Left (_ :: IOException) -> hClose h
        Right bytes -> do
          let line = T.decodeUtf8With T.lenientDecode bytes
          l.log line
          atomicModifyIORef' tailRef (\s -> (Seq.drop (Seq.length s - 39) s Seq.|> line, ()))
          when (l.ready line) (void (tryPutMVar ready ()))
          go

-- | Close the owner connection: the entry point sends @SIGTERM@ to the
-- program, which stops cleanly. Wait for it with 'awaitExit'.
release :: Running -> IO ()
release r = close r.held

-- | Wait for the container to exit, and give the exit code of its program.
-- The wait has no bound: a node can take minutes to flush at its stop,
-- and its log says how far it is.
awaitExit :: Running -> IO ExitCode
awaitExit r = do
  code <- wait r.exited
  void (waitCatch r.reader)
  close r.held
  return code

-- | The last lines that the container printed, up to forty.
lastLines :: Running -> IO [Text]
lastLines r = toList <$> readIORef r.tail

-- | The lock of a run directory, held by the store that owns its
-- containers.
newtype Lock = Lock Handle

-- | The lock file of a kind of container in a run directory.
lockFile :: FilePath -> String -> FilePath
lockFile runDir kind = runDir </> (kind <> ".lock")

-- | Take the lock of a kind of container in a run directory, made if
-- missing, or say that another process holds it. The lock is the
-- kernel's, so a store that dies lets it go.
lockDirectory :: FilePath -> String -> IO (Either ContainerError Lock)
lockDirectory runDir kind = do
  createDirectoryIfMissing True runDir
  -- GHC refuses a second open of a file that the process has open for
  -- writing: a second owner in the same process
  try (openFile (lockFile runDir kind) ReadWriteMode) >>= \case
    Left e
      | isAlreadyInUseError e -> return (Left (DirectoryInUse runDir))
      | otherwise -> ioError e
    Right h ->
      hTryLock h ExclusiveLock >>= \case
        True -> return (Right (Lock h))
        False -> hClose h >> return (Left (DirectoryInUse runDir))

-- | Let the lock go.
unlockDirectory :: Lock -> IO ()
unlockDirectory (Lock h) = hUnlock h >> hClose h

-- | Find the containers that carry a label, left by an earlier run whose
-- owner is gone, wait for each to exit and remove it. A running one is
-- stopping already, since its owner connection closed with its owner:
-- @podman wait@ waits for that, with no bound, for a node that flushes.
-- Each container found is named to the log first.
removeStale :: Podman -> (String, String) -> (Text -> IO ()) -> IO (Either ContainerError ())
removeStale p (k, v) logIt =
  podmanRun p ["ps", "--all", "--filter", "label=" <> k <> "=" <> v, "--format", "{{.Names}}"] >>= \case
    Left e -> return (Left e)
    Right out -> go (lines out)
  where
    go [] = return (Right ())
    go (n : ns) = do
      logIt ("removing the container " <> T.pack n <> ", left by an earlier run")
      _ <- podmanStatus p ["wait", n]
      podmanStatus p ["rm", "--force", "--ignore", n] >>= \case
        (ExitSuccess, _, _) -> go ns
        (ExitFailure code, _, err) -> return (Left (PodmanFailed ["rm", n] code (T.pack err)))

-- | A Unix socket path that Linux takes: 107 bytes at most.
checkSocketPath :: FilePath -> IO (Either ContainerError ())
checkSocketPath path
  | C8.length (T.encodeUtf8 (T.pack path)) > 107 = return (Left (SocketPathTooLong path))
  | otherwise = return (Right ())

-- | A directory made if missing, by its absolute path: the path is a label
-- and part of a name, so it must not depend on the working directory.
absoluteDirectory :: FilePath -> IO FilePath
absoluteDirectory dir = do
  createDirectoryIfMissing True dir
  makeAbsolute dir
