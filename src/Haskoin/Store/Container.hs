{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Container
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : Linux
--
-- The containers that a store owns: its node and its Valkey, each run by
-- rootless Podman, each alive only while the store is. This module holds
-- what both have in common: finding Podman and checking that it can run
-- them, running the @podman@ program, and the life of an owned container
-- from its start to its exit. "Haskoin.Store.Container.Image" builds their
-- images, "Haskoin.Store.Container.Node" and
-- "Haskoin.Store.Container.Valkey" run them. @docs\/containers.md@ is the
-- design as a whole.
--
-- = Rootless, with subordinate ids
--
-- The store runs its containers with the user's own rootless Podman, and
-- needs a range of subordinate user and group ids for the user
-- (@\/etc\/subuid@ and @\/etc\/subgid@): the images hold files of other
-- ids than root, and the programs run as ids of their own inside.
-- 'checkPodman' refuses a user without them, and each other thing that
-- commonly stops rootless Podman for a service account, with what to do.
-- It works around none of them.
--
-- = Protections
--
-- No program of a container runs as its root, and none can become root:
--
-- * The node runs as the store's own user and group inside its container
--   (@--userns=keep-id@): its block files, written @0600@ under @0700@,
--   belong to the store's user on the host, which reads them directly. The
--   container's root is an id of the subordinate range, which no process
--   of the container has.
-- * Valkey runs as the user @valkey@ of its Ubuntu package, an id of the
--   subordinate range on the host, with no group of the store's. Its
--   folders are open folders inside folders that only the store's user can
--   enter ("Haskoin.Store.Container.Valkey").
-- * Every container has every capability dropped, no gain of privileges,
--   a read-only root filesystem, Podman's seccomp filter, and a limit on
--   its processes where the cgroups allow one ('securityOptions',
--   'pidsLimit').
--
-- What is in force is read from the kernel once the container runs, not
-- assumed from the options: the caller logs it, as a t'Protections'.
--
-- = Owned: the container runs only while the store does
--
-- A container outlives the program that started it: Podman's monitor,
-- @conmon@, keeps it running when the store exits, and a store killed with
-- @SIGKILL@ runs no cleanup. So the container watches its owner itself.
-- Before it starts the container, the store listens on a Unix socket of
-- the run directory, the __owner socket__. The entry point of the image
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
    judgeInfo,
    hostRoot,
    checkRuntimeDir,
    PodmanDir (..),
    checkPodmanDirs,
    podmanRun,
    podmanStatus,

    -- * Errors
    ContainerError (..),

    -- * Protections
    Protections (..),
    NoPidsLimit (..),
    pidsLimit,
    securityOptions,

    -- * Owned containers
    Launch (..),
    Running (..),
    launch,
    release,
    awaitExit,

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
import Data.Aeson (Result (..), Value (..), eitherDecodeStrict', fromJSON)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as C8
import Data.Char (isDigit, isSpace)
import Data.Foldable (toList)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (dropWhileEnd, isInfixOf)
import Data.Maybe (catMaybes)
import Data.Sequence (Seq)
import Data.Sequence qualified as Seq
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.Encoding.Error qualified as T
import GHC.IO.Handle.Lock (LockMode (..), hTryLock, hUnlock)
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Store.Exception (bracket, onException)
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
    doesDirectoryExist,
    doesFileExist,
    findExecutable,
    getPermissions,
    makeAbsolute,
    removePathForcibly,
    searchable,
    writable,
  )
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Posix.Files (setFileMode)
import System.Posix.Types (UserID)
import System.Posix.User (getEffectiveUserID, getEffectiveUserName, getUserEntryForID, homeDirectory)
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
  deriving (Eq, Show, Read)

-- | Everything that can stop a container from being built, started or
-- stopped as the store needs it. Each says what to do about it in its
-- 'Show'; none has a default that hides it.
data ContainerError
  = -- | no @podman@ on the @PATH@
    PodmanNotFound
  | -- | @podman@ with these arguments exited with this code, and printed
    -- this on its standard error
    PodmanFailed ![String] !Int !Text
  | -- | this Podman is older than 4.0
    PodmanTooOld !Text
  | -- | rootless Podman without a range of subordinate user and group ids
    -- for the user: it cannot unpack the images, whose files belong to
    -- other ids than root, nor run a program as an id of its own. The
    -- user's name
    NoSubordinateIds !Text
  | -- | the store runs as root of the machine: its containers would run as
    -- root of the machine too
    PodmanAsRoot
  | -- | Podman could not make a user namespace: what it said, and the
    -- settings of the kernel that limit user namespaces, each with its value
    NoUserNamespace !Text ![(FilePath, Text)]
  | -- | the program that rootless Podman uses for the network of a
    -- container, @pasta@ or @slirp4netns@, is not installed
    NoNetworkProgram !Text
  | -- | @XDG_RUNTIME_DIR@ names a directory that Podman cannot use: the
    -- path, and why
    RuntimeDirUnusable !FilePath !Text
  | -- | @XDG_RUNTIME_DIR@ is not set, and the user has no runtime directory
    -- of its own (@\/run\/user\/UID@), which the user's systemd makes for
    -- a session or a lingering user: the path looked for, and the user's
    -- name
    NoRuntimeDir !FilePath !Text
  | -- | @HOME@ names a directory that does not exist: the path
    HomeUnusable !FilePath
  | -- | a directory where rootless Podman writes cannot be made or written
    -- by the user ('checkPodmanDirs'): which one, its path, why, and the
    -- user's name
    PodmanDirUnusable !PodmanDir !FilePath !Text !Text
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
  | -- | what the kernel enforces on a container that runs could not be
    -- read: its name, and why
    ProtectionsUnreadable !String !Text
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
  | -- | a peer for the node that the store refuses: as given, and why
    MalformedPeer !Text !Text
  | -- | a network that no node of the store runs
    UnknownNetwork !String
  | -- | the node said that it was ready and then answered JSON-RPC with
    -- this failure
    NodeNotAnswering !Text
  deriving (Eq)

instance Show ContainerError where
  show e
    | podmanSetup e = describeError e <> ". " <> withoutPodman
    | otherwise = describeError e

-- | Whether an error is one of Podman's setup, which the user can avoid by
-- not needing Podman at all ('withoutPodman'). Every constructor is named,
-- so that a new one is decided.
podmanSetup :: ContainerError -> Bool
podmanSetup = \case
    PodmanNotFound -> True
    PodmanTooOld _ -> True
    NoSubordinateIds _ -> True
    PodmanAsRoot -> True
    NoUserNamespace _ _ -> True
    NoNetworkProgram _ -> True
    RuntimeDirUnusable _ _ -> True
    NoRuntimeDir _ _ -> True
    HomeUnusable _ -> True
    PodmanDirUnusable _ _ _ _ -> True
    PodmanFailed {} -> False
    ReleaseHashMismatch {} -> False
    UnsupportedArchitecture {} -> False
    ImageBuildFailed {} -> False
    DirectoryInUse {} -> False
    SocketPathTooLong {} -> False
    ContainerExited {} -> False
    ProtectionsUnreadable {} -> False
    NodeDirectoryNewer {} -> False
    NodeDirectoryOtherKind {} -> False
    NodeDirectoryUnversioned {} -> False
    VersionFileUnreadable {} -> False
    MalformedPeer {} -> False
    UnknownNetwork {} -> False
    NodeNotAnswering {} -> False

-- | What a user can do instead of setting up Podman: the store needs it
-- only to run its own node and its own Valkey.
withoutPodman :: String
withoutPodman =
  unwords
    [ "The store needs Podman only to run a node and a Valkey of its own:",
      "instead, run a bitcoind of the user's own on this machine with ZeroMQ",
      "enabled, and a Redis on the default port 6379 or one set by its address"
    ]

-- | The message of an error, without what 'withoutPodman' adds.
describeError :: ContainerError -> String
describeError = \case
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
    PodmanAsRoot ->
      unwords
        [ "the store runs as root of the machine, so its node and its Valkey",
          "would run as root of the machine too: run the store as an",
          "ordinary user, with a range of subordinate ids"
        ]
    NoUserNamespace err limits ->
      unwords
        [ "rootless Podman could not make a user namespace (" <> T.unpack (T.strip err) <> ").",
          "The kernel's settings:",
          if null limits then "none found;" else unwords [f <> " = " <> T.unpack v <> ";" | (f, v) <- limits],
          "user.max_user_namespaces must be above 0, kernel.unprivileged_userns_clone",
          "(Debian) must be 1, and where kernel.apparmor_restrict_unprivileged_userns",
          "is 1 (Ubuntu) Podman needs the AppArmor profile that allows it user namespaces"
        ]
    NoNetworkProgram cmd ->
      unwords
        [ "rootless Podman uses",
          T.unpack cmd,
          "for the network of a container, and it is not installed:",
          "install the package passt (for pasta) or slirp4netns"
        ]
    RuntimeDirUnusable dir why ->
      unwords
        [ "XDG_RUNTIME_DIR is " <> dir <> ", which Podman cannot use (" <> T.unpack why <> "):",
          "unset it, or make it a directory of the user's own"
        ]
    NoRuntimeDir dir user ->
      unwords
        [ "XDG_RUNTIME_DIR is not set and there is no " <> dir <> ", where rootless",
          "Podman keeps the state of its containers: let the user's systemd",
          "make it at boot, as root: loginctl enable-linger",
          T.unpack user
        ]
    HomeUnusable dir ->
      unwords
        [ "HOME is " <> dir <> ", which does not exist: rootless Podman keeps its files",
          "under it, and stops on it, or makes it in passing when XDG_CONFIG_HOME is set.",
          "Create it, or unset HOME"
        ]
    PodmanDirUnusable which dir why user ->
      unwords
        [ "rootless Podman keeps",
          case which of
            ConfigHome -> "its configuration in " <> dir <> " (XDG_CONFIG_HOME, or HOME/.config),"
            DataHome -> "its images and containers in " <> dir <> " (XDG_DATA_HOME, or HOME/.local/share),",
          "and the user " <> T.unpack user <> " cannot use it (" <> T.unpack why <> "):",
          "give the user a home of its own, as useradd --create-home does (as root:",
          "chown " <> T.unpack user <> ": followed by the home directory), or set",
          "XDG_CONFIG_HOME and XDG_DATA_HOME to directories that the user can write"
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
    ProtectionsUnreadable name why ->
      "what the kernel enforces on the container " <> name <> " could not be read: " <> T.unpack why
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
    MalformedPeer peer why ->
      unwords
        [ "the peer " <> show peer <> " is refused: " <> T.unpack why <> ".",
          "A peer is HOST, HOST:PORT, [IPV6] or [IPV6]:PORT, where HOST is a name or an",
          "address; the host of the machine, seen from the node's container, is",
          "host.containers.internal"
        ]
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
    -- | whether it runs rootless; it does not only as root of a user
    -- namespace that is not the machine's ('hostRoot')
    rootless :: !Bool,
    -- | the architecture of the machine, as Podman names it: @amd64@,
    -- @arm64@
    arch :: !Text,
    -- | how many user ids its user namespace maps: the user's own and its
    -- subordinate range
    ids :: !Int,
    -- | the program of the network of rootless containers, as @pasta@
    network :: !(Maybe Text)
  }
  deriving (Eq, Show)

-- | The oldest Podman that the store takes: every option that the store
-- passes is in the manual of Podman 4.0.
minimumPodman :: [Int]
minimumPodman = [4, 0]

-- | Check that Podman can run the store's containers, and say what it
-- found. It works around nothing; in order, it refuses:
--
-- 1. an @XDG_RUNTIME_DIR@ that is not a directory that the user can write
--    ('RuntimeDirUnusable'), or, with none, no @\/run\/user\/UID@ of the
--    user's ('NoRuntimeDir'), a @HOME@ that does not exist
--    ('HomeUnusable'), and a configuration or data directory that the user
--    cannot make or write ('PodmanDirUnusable', 'checkPodmanDirs'): Podman
--    stops on each before it does anything;
-- 2. a store that runs as root of the machine ('PodmanAsRoot', 'hostRoot');
-- 3. a Podman that cannot make a user namespace ('NoUserNamespace');
-- 4. what @podman info@ says that the store cannot use ('judgeInfo'),
--    among it a user without subordinate ids ('NoSubordinateIds').
checkPodman :: Podman -> IO (Either ContainerError PodmanInfo)
checkPodman p = do
  user <- T.pack <$> getEffectiveUserName
  euid <- getEffectiveUserID
  uidMap <- T.decodeUtf8With T.lenientDecode <$> readSmall "/proc/self/uid_map"
  xdg <- lookupEnv "XDG_RUNTIME_DIR"
  home <- lookupEnv "HOME"
  runtime <- checkRuntimeDir user xdg ("/run/user" </> show euid)
  configHome <- lookupEnv "XDG_CONFIG_HOME"
  dataHome <- lookupEnv "XDG_DATA_HOME"
  homeCheck <- case home of
    Just dir | not (null dir) -> do
      exists <- doesDirectoryExist dir
      if exists
        then checkPodmanDirs user dir configHome dataHome
        else return (Left (HomeUnusable dir))
    -- with no HOME, Podman takes the home of the user's entry in the
    -- password database
    _ -> do
      entry <- getUserEntryForID euid
      checkPodmanDirs user (homeDirectory entry) configHome dataHome
  case runtime >> homeCheck of
    Left e -> return (Left e)
    Right ()
      | hostRoot euid uidMap -> return (Left PodmanAsRoot)
      | otherwise ->
          podmanStatus p infoArgs >>= \case
            (ExitSuccess, out, _) -> return $ case eitherDecodeStrict' (C8.pack out) of
              Left e -> Left (PodmanFailed infoArgs 0 (T.pack ("unreadable answer: " <> e)))
              Right v -> judgeInfo user v
            (ExitFailure code, _, err)
              -- what Podman prints when the clone of its namespace fails
              | "cannot clone" `isInfixOf` err -> Left . NoUserNamespace (T.pack err) <$> namespaceLimits
              | otherwise -> return (Left (PodmanFailed infoArgs code (T.pack err)))
  where
    infoArgs = ["info", "--format", "json"]
    namespaceLimits = catMaybes <$> mapM limit limitFiles
    limit f =
      try (readSmall f) >>= \case
        Left (_ :: IOException) -> return Nothing
        Right b -> return (Just (f, T.strip (T.decodeUtf8With T.lenientDecode b)))
    limitFiles =
      [ "/proc/sys/user/max_user_namespaces",
        "/proc/sys/kernel/unprivileged_userns_clone",
        "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
      ]

-- | A small file whole, as those of @\/proc@, which give no size.
readSmall :: FilePath -> IO C8.ByteString
readSmall f = bracket (openFile f ReadMode) hClose C8.hGetContents

-- | Whether a process of this effective user id and this @uid_map@ is root
-- of the machine: root of the first user namespace, whose map is the whole
-- range of ids onto itself. Root of another user namespace, as in a
-- container or under @unshare --user@, is an ordinary user of the machine:
-- it is not refused, and Podman runs there as it can.
hostRoot :: UserID -> Text -> Bool
hostRoot euid uidMap = euid == 0 && map T.words (T.lines uidMap) == [["0", "0", "4294967295"]]

-- | The runtime directory that rootless Podman needs, for a user, from the
-- value of @XDG_RUNTIME_DIR@ and the directory that the user's systemd
-- makes (@\/run\/user\/UID@). Set, it must be a directory that the user
-- can write. Not set, Podman takes the systemd one if it exists, and
-- without it fails to start any container: a service account with no
-- session has it only if it lingers (@loginctl enable-linger@).
checkRuntimeDir :: Text -> Maybe FilePath -> FilePath -> IO (Either ContainerError ())
checkRuntimeDir user xdg systemdDir = case xdg of
  Just dir | not (null dir) -> usable dir (RuntimeDirUnusable dir "it is not a directory") (RuntimeDirUnusable dir)
  _ -> usable systemdDir (NoRuntimeDir systemdDir user) (const (NoRuntimeDir systemdDir user))
  where
    usable :: FilePath -> ContainerError -> (Text -> ContainerError) -> IO (Either ContainerError ())
    usable dir missing unwritable = do
      exists <- doesDirectoryExist dir
      if not exists
        then return (Left missing)
        else do
          perms <- getPermissions dir
          return $
            if writable perms && searchable perms
              then Right ()
              else Left (unwritable "the user cannot write in it")

-- | Which directory of rootless Podman's own.
data PodmanDir
  = -- | where it reads its configuration: @XDG_CONFIG_HOME@, or
    -- @HOME\/.config@; it must exist or be made, and need not be written
    ConfigHome
  | -- | where it keeps its images and containers: @containers\/storage@ in
    -- @XDG_DATA_HOME@, or in @HOME\/.local\/share@; it must be written
    DataHome
  deriving (Eq, Show)

-- | Check, for a user, a home and the values of @XDG_CONFIG_HOME@ and
-- @XDG_DATA_HOME@ (unset or empty: the defaults under the home), that
-- rootless Podman can make or use its two directories ('PodmanDir'): a
-- directory that exists must be one that the user can enter, and write for
-- the data; one that does not must be in a directory that the user can
-- write, where Podman makes it. A service account whose home belongs to
-- root fails it: Podman would stop on the configuration directory
-- (@stat HOME\/.config: no such file or directory@), then on the storage
-- (@mkdir HOME\/.local: permission denied@).
--
-- The first run of Podman decides: it checks these from the user's own
-- namespace. Once its user namespace is up, Podman runs in it as root of
-- the namespace and may write in a read-only directory of the user's, so
-- a later run proves nothing.
checkPodmanDirs :: Text -> FilePath -> Maybe FilePath -> Maybe FilePath -> IO (Either ContainerError ())
checkPodmanDirs user home configHome dataHome = do
  config <- check ConfigHome (orUnder configHome ".config") False
  case config of
    Left e -> return (Left e)
    Right () -> check DataHome (orUnder dataHome (".local" </> "share") </> "containers" </> "storage") True
  where
    orUnder var deflt = case var of
      Just dir | not (null dir) -> dir
      _ -> home </> deflt
    check which dir mustWrite = do
      isDir <- doesDirectoryExist dir
      isFile <- doesFileExist dir
      let refuse why = return (Left (PodmanDirUnusable which dir why user))
      if
        | isFile -> refuse "it is not a directory"
        | isDir -> do
            perms <- getPermissions dir
            if searchable perms && (writable perms || not mustWrite)
              then return (Right ())
              else refuse (if mustWrite then "the user cannot write in it" else "the user cannot enter it")
        | otherwise ->
            nearest (takeDirectory dir) >>= \case
              Nothing -> refuse "a file stands in its path"
              Just parent -> do
                perms <- getPermissions parent
                if writable perms && searchable perms
                  then return (Right ())
                  else refuse ("it does not exist, and the user cannot make it in " <> T.pack parent)
    -- the nearest directory above that exists, where Podman makes the rest
    nearest d = do
      isDir <- doesDirectoryExist d
      isFile <- doesFileExist d
      let up = takeDirectory d
      if
        | isDir -> return (Just d)
        | isFile || up == d -> return Nothing
        | otherwise -> nearest up

-- | Judge the answer of @podman info --format json@ for a user. It
-- refuses a Podman older than 4.0 ('PodmanTooOld') and, rootless, a user
-- namespace that maps one id only ('NoSubordinateIds') and a network
-- program that is not installed ('NoNetworkProgram'): the program that
-- @host.rootlessNetworkCmd@ names, or @slirp4netns@ before Podman 5, which
-- names none.
judgeInfo :: Text -> Value -> Either ContainerError PodmanInfo
judgeInfo user v = do
  version <- text ["version", "Version"]
  arch <- text ["host", "arch"]
  let rootless = flag ["host", "security", "rootless"]
      ids = case path ["host", "idMappings", "uidmap"] v of
        Just (Array ms) ->
          sum [n | Object m <- toList ms, Just s <- [KeyMap.lookup "size" m], Success n <- [fromJSON s]]
        _ -> 0
      network = case path ["host", "rootlessNetworkCmd"] v of
        Just (String cmd) | not (T.null cmd) -> cmd
        _ -> "slirp4netns"
      installed = case path ["host", network, "executable"] v of
        Just (String exe) -> not (T.null exe)
        _ -> False
  when (numbers version < minimumPodman) (Left (PodmanTooOld version))
  when (rootless && ids < 2) (Left (NoSubordinateIds user))
  when (rootless && not installed) (Left (NoNetworkProgram network))
  return
    PodmanInfo
      { version,
        rootless,
        arch,
        ids,
        network = if rootless then Just network else Nothing
      }
  where
    path ks x = foldl (\acc k -> acc >>= field k) (Just x) ks
    field k (Object o) = KeyMap.lookup (Key.fromText k) o
    field _ _ = Nothing
    flag ks = path ks v == Just (Bool True)
    text ks = case path ks v of
      Just (String t) -> Right t
      _ -> Left (PodmanFailed ["info", "--format", "json"] 0 ("no " <> T.intercalate "." ks <> " in the answer"))
    numbers = map (read . T.unpack) . takeWhile (not . T.null) . map (T.takeWhile isDigit) . T.splitOn "."

-- | The limit on the processes of a container, where its cgroups allow
-- one: Podman's own default for the containers that it limits
-- (@DefaultPidsLimit@ of @containers.conf@). A node runs some tens of
-- threads, and @socat@ a process for each connection to its RPC.
pidsLimit :: Int
pidsLimit = 2048

-- | The options of security of every container of the store:
--
-- * @--cap-drop all@: no capability. No program needs one: the tests run
--   each with none.
-- * @--security-opt no-new-privileges@: no program can gain a privilege,
--   by a set-user-id file or otherwise.
-- * @--read-only@ and @--read-only-tmpfs=false@: the root filesystem is
--   read-only, and Podman adds no writable @\/tmp@, @\/var\/tmp@ or @\/run@
--   to it. The programs write only to the directories mounted for them.
-- * @--security-opt label=disable@: no SELinux separation. With SELinux
--   enforcing, a container may read only files labelled for containers,
--   and relabelling a node's data directory of hundreds of gigabytes would
--   take it from the store's other readers. It also lets the container
--   connect to the owner socket that the store made.
--
-- Podman's default seccomp filter stays on: no option turns it off. The
-- user that each program runs as is the caller's ('identity').
securityOptions :: [String]
securityOptions =
  [ "--cap-drop",
    "all",
    "--security-opt",
    "no-new-privileges",
    "--read-only",
    "--read-only-tmpfs=false",
    "--security-opt",
    "label=disable"
  ]

-- | What the kernel enforces on a container that runs, read from the
-- first process of the container (the entry point, whose restrictions
-- every program of the container inherits) through @\/proc@ of the host.
-- The start logs it (@describeProtections@): it is what is in force, not
-- what was asked.
data Protections = Protections
  { -- | the user id of the process on the host
    hostUid :: !Int,
    -- | its group id on the host
    hostGid :: !Int,
    -- | its effective capabilities, in hexadecimal as the kernel writes
    -- them: all zero with every capability dropped
    capabilities :: !Text,
    -- | its bounding set of capabilities: all zero when none can ever be
    -- gained
    bounding :: !Text,
    -- | whether it can gain no privilege (@NoNewPrivs@)
    noNewPrivileges :: !Bool,
    -- | whether a seccomp filter is on it
    seccompFilter :: !Bool,
    -- | whether its root filesystem is read-only
    readOnlyRoot :: !Bool,
    -- | the network interfaces that it has: only @lo@ with no network
    interfaces :: ![Text],
    -- | the limit on its processes that its cgroup has, or why it has none
    processes :: !(Either NoPidsLimit Int)
  }
  deriving (Eq, Show)

-- | Why a container has no limit on its processes.
data NoPidsLimit
  = -- | Podman did not start a container with the limit, and started one
    -- without: what it said. Rootless with the cgroupfs manager, as for a
    -- user with no systemd session, the runtime makes no cgroup where the
    -- user's is not delegated, and then refuses every limit (crun: "cannot
    -- set limits without cgroups")
    PidsLimitRefused !Text
  | -- | the limit was asked for and its cgroup does not show it: what the
    -- cgroup says
    PidsLimitNotShown !Text
  deriving (Eq, Show)

-- | How to run an owned container.
data Launch = Launch
  { podman :: !Podman,
    -- | the container's name
    name :: !String,
    -- | its label, which 'removeStale' looks for
    labelled :: !(String, String),
    -- | the run directory, mounted in the container at @\/run\/haskoin@
    runDir :: !FilePath,
    -- | the file name of the owner socket in the run directory
    owner :: !FilePath,
    -- | the options of @podman run@ that say who the programs run as:
    -- @--userns@, @--user@
    identity :: ![String],
    -- | more options of @podman run@: volumes, published ports, network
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
    reader :: !(Async ()),
    -- | what the kernel enforces on it, or why it could not be read, which
    -- does not stop the container
    protections :: !(Either ContainerError Protections)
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

-- | Whether Podman starts a container of this image, with this identity,
-- with the limit on its processes: a container of the image's
-- @\/bin\/true@ with no network, once with the limit and, if that fails,
-- once without. The first that starts says whether the limit is in force;
-- if neither does, Podman cannot run the container at all, and the
-- second's failure is the error.
probePidsLimit :: Launch -> IO (Either ContainerError (Either NoPidsLimit Int))
probePidsLimit l = do
  let base = ["run", "--rm", "--network", "none", "--entrypoint", "/bin/true"] <> securityOptions <> l.identity
      limited = base <> ["--pids-limit", show pidsLimit, l.image]
  podmanStatus l.podman limited >>= \case
    (ExitSuccess, _, _) -> return (Right (Right pidsLimit))
    (ExitFailure _, _, limitErr) ->
      podmanStatus l.podman (base <> [l.image]) >>= \case
        (ExitSuccess, _, _) -> return (Right (Left (PidsLimitRefused (T.strip (T.pack limitErr)))))
        (ExitFailure code, _, err) -> return (Left (PodmanFailed (base <> [l.image]) code (T.pack err)))

-- | Start an owned container and wait until it is ready: whether its
-- cgroups take a limit on its processes first, then
-- the owner socket, then @podman run@, then the connection of the entry
-- point, then the line that says that it is ready, then what the kernel
-- enforces on it, in t'Protections'. A container that exits before is
-- 'ContainerExited', with what it printed. The caller holds the lock of
-- the run directory ('lockDirectory'), so that the owner socket that is
-- there is a stale one.
--
-- The owner socket can be read and written by every user (@0666@), so
-- that a program that runs as another id than the store's can connect to
-- it; the caller keeps other users of the machine away from it with the
-- modes of the folders above it.
launch :: Launch -> IO (Either ContainerError Running)
launch l = do
  let ownerPath = l.runDir </> l.owner
  checkSocketPath ownerPath >>= \case
    Left e -> return (Left e)
    Right () ->
      probePidsLimit l >>= \case
        Left e -> return (Left e)
        Right limit -> start ownerPath limit
  where
    start ownerPath limit = do
      removePathForcibly ownerPath
      listener <- socket AF_UNIX Stream defaultProtocol
      withFdSocket listener setCloseOnExecIfNeeded
      bind listener (SockAddrUnix ownerPath) `onException` close listener
      setFileMode ownerPath 0o666 `onException` close listener
      listen listener 1 `onException` close listener
      (readEnd, writeEnd) <- createPipe
      let Podman path = l.podman
          (k, v) = l.labelled
          args =
            ["run", "--rm", "--name", l.name, "--label", k <> "=" <> v]
              <> securityOptions
              <> l.identity
              <> either (const []) (\n -> ["--pids-limit", show n]) limit
              <> ["--volume", l.runDir <> ":" <> runInside]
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
          failed code reader tailRef
        Left (held, _) -> do
          withFdSocket held setCloseOnExecIfNeeded
          close listener
          removePathForcibly ownerPath
          race (readMVar ready) (wait exited) >>= \case
            Right code -> do
              close held
              failed code reader tailRef
            Left () -> do
              protections <- readProtections l.podman l.name limit
              l.log $ case protections of
                Right pr -> describeProtections l.name pr
                Left e -> "Warning: " <> T.pack (describeError e)
              return (Right Running {name = l.name, exited, held, tail = tailRef, reader, protections})
    failed code reader tailRef = do
      void (waitCatch reader)
      Left . ContainerExited l.name code . toList <$> readIORef tailRef

-- | One line that says what the kernel enforces on a container.
describeProtections :: String -> Protections -> Text
describeProtections name pr =
  T.unwords
    [ "The container",
      T.pack name,
      "runs as uid",
      T.pack (show pr.hostUid),
      "and gid",
      T.pack (show pr.hostGid),
      "on the host, with the capabilities",
      pr.capabilities,
      "and the bounding set",
      pr.bounding <> ";",
      "no new privileges:",
      yes pr.noNewPrivileges <> ", seccomp:",
      yes pr.seccompFilter <> ", read-only root:",
      yes pr.readOnlyRoot <> ";",
      "interfaces:",
      T.intercalate "," pr.interfaces <> ";",
      "limit on processes:",
      either (\why -> "none (" <> T.pack (show why) <> ")") (T.pack . show) pr.processes
    ]
  where
    yes b = if b then "yes" else "no"

-- | Read what the kernel enforces on the first process of a container
-- that runs, through @\/proc@ of the host.
readProtections :: Podman -> String -> Either NoPidsLimit Int -> IO (Either ContainerError Protections)
readProtections p name limit =
  podmanRun p ["inspect", "--format", "{{.State.Pid}}", name] >>= \case
    Left e -> return (Left e)
    Right pidText
      | null pidText || not (all isDigit pidText) ->
          return (Left (ProtectionsUnreadable name ("podman gave the pid " <> T.pack (show pidText))))
      | otherwise ->
          try (readAll ("/proc" </> pidText)) >>= \case
            Left (e :: IOException) -> return (Left (ProtectionsUnreadable name (T.pack (show e))))
            Right r -> return r
  where
    readAll dir = do
      status <- textOf (dir </> "status")
      mounts <- textOf (dir </> "mountinfo")
      net <- textOf (dir </> "net" </> "dev")
      cgroup <- textOf (dir </> "cgroup")
      processes <- case limit of
        Left why -> return (Left why)
        Right _ -> pidsOf cgroup
      let entry k = case [T.words rest | ln <- T.lines status, Just rest <- [T.stripPrefix (k <> ":") ln]] of
            ws : _ -> ws
            [] -> []
          firstNumber k = case entry k of
            w : _ | not (T.null w) && T.all isDigit w -> Just (read (T.unpack w))
            _ -> Nothing
          -- the fifth field of a line of mountinfo is the mount point, the
          -- sixth its options
          readOnly =
            or
              [ T.isPrefixOf "ro" opts
              | _ : _ : _ : _ : point : opts : _ <- map T.words (T.lines mounts),
                point == "/"
              ]
          interfaces = [T.strip (T.takeWhile (/= ':') ln) | ln <- drop 2 (T.lines net), T.any (== ':') ln]
      return $ case (firstNumber "Uid", firstNumber "Gid") of
        (Just hostUid, Just hostGid) ->
          Right
            Protections
              { hostUid,
                hostGid,
                capabilities = T.unwords (entry "CapEff"),
                bounding = T.unwords (entry "CapBnd"),
                noNewPrivileges = entry "NoNewPrivs" == ["1"],
                seccompFilter = entry "Seccomp" == ["2"],
                readOnlyRoot = readOnly,
                interfaces,
                processes
              }
        _ -> Left (ProtectionsUnreadable name "no Uid or Gid in its status")
    textOf f = T.decodeUtf8With T.lenientDecode <$> readSmall f
    -- the cgroup of cgroup v2 is the line "0::PATH"
    pidsOf cgroup = case [rest | ln <- T.lines cgroup, Just rest <- [T.stripPrefix "0::" ln]] of
      rest : _ -> do
        let file = "/sys/fs/cgroup" <> T.unpack (T.strip rest) </> "pids.max"
        there <- doesFileExist file
        if not there
          then return (Left (PidsLimitNotShown ("no " <> T.pack file)))
          else do
            t <- T.strip <$> textOf file
            return $
              if not (T.null t) && T.all isDigit t
                then Right (read (T.unpack t))
                else Left (PidsLimitNotShown (T.pack file <> " says " <> t))
      [] -> return (Left (PidsLimitNotShown ("no cgroup v2 in " <> T.strip cgroup)))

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
