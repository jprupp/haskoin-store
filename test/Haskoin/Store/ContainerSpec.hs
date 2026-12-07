-- | The store's own containers ("Haskoin.Store.Container" and its
-- modules) against real Podman: the images of both nodes and of Valkey,
-- built once on a machine and found by their tags afterwards; each node
-- on regtest, with the sockets, ports and files that the store relies on;
-- the users that the programs run as and the protections that the kernel
-- enforces on them; the stops, clean or by the death of the owner;
-- Valkey; and what 'checkPodman' refuses.
--
-- One node of each kind is shared by the examples that only look at it.
-- An example that stops a node, or needs a directory of its own, starts
-- its own. Every container is started under a bracket, and the owner's
-- death stops the one of the @SIGKILL@ example, so a failure leaves none.
--
-- Some examples run this test program again: as the owner of a node that
-- is killed with @SIGKILL@ (@owner-role@), and as a store whose
-- environment the example chooses, to see what 'checkPodman' says there
-- (@check-role@). The refusals that need another kind of account run the
-- real Podman through a small script of the example: with a user name that
-- @\/etc\/subuid@ does not list, and a home and a runtime directory of its
-- own, it is a new account without subordinate ids, whose Podman never
-- sees the storage of the user of the tests; under @podman unshare@ (a
-- bare @unshare@ is refused on Ubuntu, which allows user namespaces to
-- Podman only) with a limit of one user namespace, such an account who
-- cannot make one. The Podman, and the @PATH@ where the machine's programs
-- are found, are those of "Test.Podman" ('podmanProgram').
module Haskoin.Store.ContainerSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar, newEmptyMVar, readMVar, tryPutMVar)
import Control.Concurrent.Async (AsyncCancelled (..), async, cancel, waitCatch)
import Control.Exception (IOException, bracket, finally, fromException, try)
import Control.Monad (forM, forM_, forever, void, when)
import Data.Aeson (Value (..), decodeStrict')
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits (xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Bytes.Serial (serialize)
import Data.Bytes.Put (runPutS)
import Data.List (isInfixOf, isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Haskoin
  ( Address (..),
    Network (..),
    addrToText,
    allNets,
    bchRegTest,
    btcRegTest,
    doubleSHA256,
    ripemd160,
  )
import Haskoin.Store.Container
import Haskoin.Store.Container.Image
import Haskoin.Store.Container.Node
import Haskoin.Store.Container.Valkey
import Haskoin.Store.Integration.Image (podmanProgram, podmanReady)
import Haskoin.Store.Integration.Temp (withSocketDirectory)
import Network.HTTP.Client (ManagerSettings (..), defaultManagerSettings, newManager)
import Network.Socket
  ( Family (..),
    SockAddr (..),
    Socket,
    SocketType (..),
    bind,
    close,
    connect,
    defaultProtocol,
    getSocketName,
    listen,
    socket,
    tupleToHostAddress,
  )
import Network.Socket.ByteString (recv, sendAll)
import System.Directory
  ( createDirectoryIfMissing,
    createFileLink,
    doesDirectoryExist,
    doesFileExist,
    findExecutable,
    getPermissions,
    listDirectory,
    removePathForcibly,
    setOwnerExecutable,
    setOwnerWritable,
    setPermissions,
  )
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (splitSearchPath, takeFileName, (</>))
import System.IO (BufferMode (..), hFlush, hGetLine, hSetBuffering, stderr, stdout)
import System.Posix.Files (fileMode, fileOwner, getFileStatus, intersectFileModes)
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Posix.User (getEffectiveUserID, getRealUserID)
import System.Process
  ( CreateProcess (..),
    StdStream (..),
    createProcess,
    getPid,
    proc,
    readCreateProcessWithExitCode,
    waitForProcess,
  )
import Test.Hspec
import System.Timeout (timeout)
import Text.Read (readMaybe)

spec :: Spec
spec = do
  owner <- runIO (lookupEnv ownerVariable)
  checker <- runIO (lookupEnv checkVariable)
  case (owner, checker) of
    (Just what, _) -> describe "owner-role" (it "owns a node until it is killed" (ownerRole what))
    (_, Just _) -> describe "check-role" (it "says what checkPodman finds" checkRole)
    _ -> everything

-- | The variable that makes this program the owner of the @SIGKILL@
-- example: @KIND|DIRECTORY@.
ownerVariable :: String
ownerVariable = "HASKOIN_CONTAINER_OWNER"

-- | A call to a server that never answers, stopped: the stop goes on to
-- the thread, and is not made a failure of the call.
rpcStops :: IO ()
rpcStops =
  bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
    bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    listen s 1
    port <- getSocketName s >>= \case
      SockAddrInet p _ -> return p
      other -> fail ("Not an address of IPv4: " <> show other)
    manager <- newManager defaultManagerSettings
    let url = "http://127.0.0.1:" <> show port <> "/"
    call <- async (rpcCall manager url (RpcCredentials "u" "p") "getblockcount" [])
    threadDelay 200000
    cancel call
    waitCatch call >>= \case
      Left e -> fromException e `shouldBe` Just AsyncCancelled
      Right r -> expectationFailure ("The call ended with " <> show r)

-- | The variable that makes this program print what 'checkPodman' says.
checkVariable :: String
checkVariable = "HASKOIN_CONTAINER_CHECK"

everything :: Spec
everything = do
  describe "arguments" arguments
  describe "version file" versionFiles
  describe "judging Podman" judging
  describe "the RPC client" $
    it "lets a stop of its thread go on while it waits for an answer" rpcStops
  usable <- runIO podmanReady
  case usable of
    Left why -> it "runs containers" (pendingWith why)
    Right () -> do
      describe "refusals of checkPodman" refusals
      aroundAll (\act -> podmanOf >>= act) $ do
        forM_ [BitcoinCore, BitcoinCashNode] nodeSpec
        describe "Valkey" valkeySpec
        -- in a group, as every test of the module, so that each group can
        -- run in a process of its own (@slow-specs@)
        describe "a newer directory" $
          it "starts no container on a newer directory" $ \p -> withDir $ \dir -> do
            createDirectoryIfMissing True (dir </> "node")
            B.writeFile (versionFile (dir </> "node")) "bitcoin-core 33.0\n"
            log' <- logger
            r <- startNode (nodeConfig p BitcoinCore dir log')
            either show (const "a node") r `shouldBe` show (NodeDirectoryNewer (dir </> "node") "33.0" "32.1")

-- | The pure parts: the peers that a node may be given, and its credentials.
arguments :: Spec
arguments = do
  it "reads peers as both nodes split them, and refuses what they would take wrong" $ do
    let peer t = (\x -> (x.host, x.port)) <$> parsePeer t
        refused t = either (const True) (const False) (parsePeer t)
    peer "node.example" `shouldBe` Right ("node.example", Nothing)
    peer "node.example:8333" `shouldBe` Right ("node.example", Just 8333)
    peer "192.0.2.7:18444" `shouldBe` Right ("192.0.2.7", Just 18444)
    peer "[2001:db8::7]:8333" `shouldBe` Right ("2001:db8::7", Just 8333)
    peer "[2001:db8::7]" `shouldBe` Right ("2001:db8::7", Nothing)
    -- several colons and no brackets: an IPv6 address with no port
    peer "2001:db8::7" `shouldBe` Right ("2001:db8::7", Nothing)
    peer "::ffff:192.0.2.7" `shouldBe` Right ("::ffff:192.0.2.7", Nothing)
    peer "host.containers.internal:18444" `shouldBe` Right ("host.containers.internal", Just 18444)
    forM_
      [ "",
        "node.example:",
        "node.example:0",
        "node.example:65536",
        "node.example:+1",
        "node.example:8333x",
        "node .example",
        "node_example",
        "-node.example",
        "192.0.2.256",
        "192.0.2",
        "[2001:db8::7",
        "[2001:db8::7]8333",
        "[node.example]:8333",
        "2001:db8::7:8333:1:2:3:4:5",
        "2001:db8::7::1",
        "fe80::1%eth0",
        "127.0.0.1:8333",
        "localhost",
        "[::1]:8333",
        "0.0.0.0",
        "abcdefghijklmnop.onion:8333"
      ]
      $ \t -> (t, refused t) `shouldBe` (t, True)
  it "writes -connect as the nodes read it, and turns off what would find or accept others" $ do
    let p h port = Peer {host = h, port}
    peerArgument (p "2001:db8::7" (Just 8333)) `shouldBe` "[2001:db8::7]:8333"
    peerArgument (p "node.example" Nothing) `shouldBe` "node.example"
    onlyPeers BitcoinCore (p "a.example" (Just 1) :| [p "b.example" Nothing])
      `shouldBe` [ "-connect=a.example:1",
                   "-connect=b.example",
                   "-listen=0",
                   "-dnsseed=0",
                   "-fixedseeds=0",
                   "-discover=0",
                   "-natpmp=0",
                   "-listenonion=0",
                   "-i2pacceptincoming=0"
                 ]
    onlyPeers BitcoinCashNode (p "a.example" Nothing :| [])
      `shouldBe` [ "-connect=a.example",
                   "-listen=0",
                   "-dnsseed=0",
                   "-discover=0",
                   "-upnp=0",
                   "-natpmp=0",
                   "-listenonion=0"
                 ]
  it "makes -rpcauth as rpcauth.py does" $
    -- the HMAC of Python's hmac module, keyed with the salt's text
    rpcAuth "u" "0123456789abcdef0123456789abcdef" "correct horse"
      `shouldBe` "u:0123456789abcdef0123456789abcdef$\
                 \494263beb3730b1a07a6fa2701141875c6d7ae9af626f955b3e7c86d127de130"
  it "orders versions number by number" $ do
    parseVersion "32.1" `shouldBe` Just (NodeVersion [32, 1])
    (parseVersion "29.10.0" > parseVersion "29.2.0") `shouldBe` True
    parseVersion "32.x" `shouldBe` Nothing
    parseVersion "" `shouldBe` Nothing
  it "publishes the RPC from a port that no chain uses" $
    forM_ [c | n <- allNets, Right c <- [chainOf n]] $ \c ->
      openRpcPort `shouldNotSatisfy` (`elem` [c.rpcPort, c.p2pPort])
  it "knows the chains of both nodes" $ do
    ((.folder) <$> chainOf btcRegTest) `shouldBe` Right "regtest"
    ((.kind) <$> chainOf bchRegTest) `shouldBe` Right BitcoinCashNode

-- | The version file of a node's data directory.
versionFiles :: Spec
versionFiles = do
  it "writes the pinned version in a new directory" $ withDir $ \dir -> do
    checkVersionFile dir coreRelease `shouldReturn` Right ()
    B.readFile (versionFile dir) `shouldReturn` "bitcoin-core 32.1\n"
  it "takes a directory of an older or the same version, and writes its own" $ withDir $ \dir -> do
    B.writeFile (versionFile dir) "bitcoin-cash-node 29.1.0\n"
    checkVersionFile dir bchnRelease `shouldReturn` Right ()
    B.readFile (versionFile dir) `shouldReturn` "bitcoin-cash-node 29.2.0\n"
    checkVersionFile dir bchnRelease `shouldReturn` Right ()
  it "refuses a directory of a newer node" $ withDir $ \dir -> do
    B.writeFile (versionFile dir) "bitcoin-core 32.10\n"
    checkVersionFile dir coreRelease `shouldReturn` Left (NodeDirectoryNewer dir "32.10" "32.1")
    B.readFile (versionFile dir) `shouldReturn` "bitcoin-core 32.10\n"
  it "refuses the directory of the other node" $ withDir $ \dir -> do
    B.writeFile (versionFile dir) "bitcoin-core 32.1\n"
    checkVersionFile dir bchnRelease `shouldReturn` Left (NodeDirectoryOtherKind dir "bitcoin-core 32.1")
  it "refuses a directory with files and no version file" $ withDir $ \dir -> do
    B.writeFile (dir </> "blocks") ""
    checkVersionFile dir coreRelease `shouldReturn` Left (NodeDirectoryUnversioned dir)
  it "refuses a version file it cannot read" $ withDir $ \dir -> do
    B.writeFile (versionFile dir) "bitcoin-core\n"
    checkVersionFile dir coreRelease `shouldReturn` Left (VersionFileUnreadable (versionFile dir) "bitcoin-core")

-- | What 'judgeInfo', 'hostRoot' and 'checkRuntimeDir' decide, from
-- answers and directories that no Podman of this machine gives.
judging :: Spec
judging = do
  let info :: Text -> Bool -> [Int] -> [(Key.Key, Value)] -> Value
      info version rootless sizes host =
        Object . KeyMap.fromList $
          [ ("version", Object (KeyMap.fromList [("Version", String version)])),
            ( "host",
              Object . KeyMap.fromList $
                [ ("arch", String "amd64"),
                  ("security", Object (KeyMap.fromList [("rootless", Bool rootless), ("seccompEnabled", Bool True)])),
                  ("idMappings", Object (KeyMap.fromList [("uidmap", Array (foldMap (pure . size) sizes))]))
                ]
                  <> host
            )
          ]
      size n = Object (KeyMap.fromList [("size", Number (fromIntegral n))])
      program exe = Object (KeyMap.fromList [("executable", String exe)])
      pasta = [("rootlessNetworkCmd", String "pasta"), ("pasta", program "/usr/bin/pasta")]
      judged = either show (const "taken")
  it "takes Podman 4.0 and newer, rootless with sub-ids and its network program" $
    fmap (\i -> (i.ids, i.network)) (judgeInfo "u" (info "6.2.1" True [1, 65536] pasta))
      `shouldBe` Right (65537, Just "pasta")
  it "refuses a rootless user without subordinate ids" $
    judged (judgeInfo "u" (info "6.2.1" True [1] pasta)) `shouldBe` show (NoSubordinateIds "u")
  it "refuses a Podman older than 4.0" $
    judged (judgeInfo "u" (info "3.4.4" True [1, 65536] [("slirp4netns", program "/usr/bin/slirp4netns")]))
      `shouldBe` show (PodmanTooOld "3.4.4")
  it "refuses a rootless Podman whose network program is missing" $ do
    let pastaGone = info "6.2.1" True [1, 65536] [("rootlessNetworkCmd", String "pasta"), ("pasta", program "")]
        -- Podman 4 names no network program, and uses slirp4netns
        slirpGone = info "4.9.3" True [1, 65536] [("slirp4netns", Null)]
    judged (judgeInfo "u" pastaGone) `shouldBe` show (NoNetworkProgram "pasta")
    judged (judgeInfo "u" slirpGone) `shouldBe` show (NoNetworkProgram "slirp4netns")
  it "asks no sub-ids nor network program of Podman as root of a user namespace" $
    fmap (.network) (judgeInfo "u" (info "6.2.1" False [1] [])) `shouldBe` Right Nothing
  it "tells root of the machine from root of a user namespace" $ do
    hostRoot 0 "         0          0 4294967295\n" `shouldBe` True
    hostRoot 0 "         0       1000          1\n" `shouldBe` False
    hostRoot 0 "         0       1000          1\n         1     524288      65536\n" `shouldBe` False
    hostRoot 1000 "         0          0 4294967295\n" `shouldBe` False
  it "needs a runtime directory: XDG_RUNTIME_DIR, or the one of a session or of lingering" $ withDir $ \dir -> do
    let gone = dir </> "gone"
    checkRuntimeDir "u" Nothing dir `shouldReturn` Right ()
    checkRuntimeDir "u" (Just dir) gone `shouldReturn` Right ()
    judgedIO (checkRuntimeDir "u" Nothing gone) `shouldReturn` show (NoRuntimeDir gone "u")
    judgedIO (checkRuntimeDir "u" (Just gone) dir)
      `shouldReturn` show (RuntimeDirUnusable gone "it is not a directory")
  it "needs a configuration and a data directory that the user can make or write" $ withDir $ \dir -> do
    let home = dir </> "home"
        other = dir </> "other"
        dirs = checkPodmanDirs "u"
    mapM_ (createDirectoryIfMissing True) [home, other]
    judgedIO (dirs home Nothing Nothing) `shouldReturn` "taken"
    readOnly home $ do
      judgedIO (dirs home Nothing Nothing)
        `shouldReturn` show (PodmanDirUnusable ConfigHome (home </> ".config") (cannotMake home) "u")
      -- empty is unset, as for the XDG directories
      judgedIO (dirs home (Just "") (Just ""))
        `shouldReturn` show (PodmanDirUnusable ConfigHome (home </> ".config") (cannotMake home) "u")
      judgedIO (dirs home (Just other) (Just other)) `shouldReturn` "taken"
      judgedIO (dirs home (Just other) Nothing)
        `shouldReturn` show (PodmanDirUnusable DataHome (storage home) (cannotMake home) "u")
    -- a configuration directory that exists is only read
    createDirectoryIfMissing True (home </> ".config")
    readOnly (home </> ".config") (judgedIO (dirs home Nothing Nothing) `shouldReturn` "taken")
    createDirectoryIfMissing True (storage home)
    readOnly (storage home) $
      judgedIO (dirs home Nothing Nothing)
        `shouldReturn` show (PodmanDirUnusable DataHome (storage home) "the user cannot write in it" "u")
    B.writeFile (dir </> "file") ""
    judgedIO (dirs home Nothing (Just (dir </> "file" </> "x")))
      `shouldReturn` show
        (PodmanDirUnusable DataHome (dir </> "file/x/containers/storage") "a file stands in its path" "u")
  where
    judgedIO act = either show (const "taken") <$> act
    storage home = home </> ".local/share/containers/storage"
    cannotMake parent = "it does not exist, and the user cannot make it in " <> T.pack parent
    -- a directory without the user's right to write, for an action
    readOnly d act = do
      setPermissions d . setOwnerWritable False =<< getPermissions d
      act `finally` (setPermissions d . setOwnerWritable True =<< getPermissions d)

-- | The refusals of 'checkPodman' that an ordinary user can provoke, each
-- with the real Podman of the machine.
refusals :: Spec
refusals = do
  it "refuses a user without subordinate ids" $ withDir $ \dir -> withAccount $ \account -> do
    real <- realPodman
    p <- script dir "no-subids" ["exec env " <> noSubIds account <> " " <> real <> " \"$@\""]
    r <- checkPodman p
    case r of
      Left (NoSubordinateIds _) -> return ()
      other -> expectationFailure ("found " <> either show show other)
  it "refuses a Podman that cannot make a user namespace" $ withDir $ \dir -> withAccount $ \account -> do
    unshare <- findExecutable "unshare" >>= maybe (fail "no unshare on the PATH") return
    real <- realPodman
    uid <- getRealUserID
    -- the user namespace of @podman unshare@, which Podman may make where
    -- a bare @unshare@ may not (Ubuntu's AppArmor), set to have one more
    -- below it, and in it the user again, whose Podman then cannot make
    -- its own: it is told that it is not inside one of its own. The account
    -- has its own runtime directory, so that this is not the user
    -- namespace that the user's Podman keeps for its containers: the limit
    -- must never be set in that one.
    p <-
      script
        dir
        "limited"
        [ "exec env " <> noSubIds account <> " " <> real <> " unshare sh -c '",
          "  echo 1 > /proc/sys/user/max_user_namespaces",
          "  exec " <> unshare <> " --user --map-user=" <> show uid <> " --map-group=" <> show uid <> " \\",
          "    env " <> unset <> " " <> real <> " \"$@\"' podman \"$@\""
        ]
    r <- checkPodman p
    case r of
      Left (NoUserNamespace err _) -> T.unpack err `shouldSatisfy` ("cannot clone" `isInfixOf`)
      other -> expectationFailure ("found " <> either show show other)
  it "refuses a rootless Podman without its network program" $ withDir $ \dir -> do
    real <- realPodman
    -- Podman told to use slirp4netns, which it must not find: Podman 6 has
    -- none, and Podman 5 looks for it in its folders of helpers, then on
    -- the PATH, which are given here as one folder of links to every
    -- program of theirs but slirp4netns (GitHub's runner has it)
    bin <- withoutProgram (dir </> "bin") "slirp4netns"
    B.writeFile (dir </> "net.conf") $
      C8.pack $
        unlines
          [ "[network]",
            "default_rootless_network_cmd = \"slirp4netns\"",
            "[engine]",
            "helper_binaries_dir = [" <> show bin <> "]"
          ]
    p <-
      script
        dir
        "no-network"
        ["exec env PATH=" <> bin <> " CONTAINERS_CONF_OVERRIDE=" <> dir </> "net.conf " <> real <> " \"$@\""]
    -- a Podman that finds slirp4netns elsewhere, at a path of its own
    -- build, is not without it: nothing here can hide it
    (_, out, _) <- podmanStatus p ["info", "--format", "json"]
    case decodeStrict' (C8.pack out) >>= field "host" >>= field "slirp4netns" >>= field "executable" of
      Just (String exe)
        | not (T.null exe) ->
            pendingWith ("Podman finds slirp4netns at " <> T.unpack exe <> ", outside its helpers and the PATH")
      _ -> either show (const "taken") <$> checkPodman p `shouldReturn` show (NoNetworkProgram "slirp4netns")
  it "refuses an XDG_RUNTIME_DIR or a HOME that does not exist, before Podman" $ withDir $ \dir -> do
    let gone = dir </> "gone"
    checkIn [("XDG_RUNTIME_DIR", gone)]
      `shouldReturn` ["RESULT " <> show (RuntimeDirUnusable gone "it is not a directory")]
    checkIn [("HOME", gone)] `shouldReturn` ["RESULT " <> show (HomeUnusable gone)]
  it "refuses, before Podman, a home that belongs to root, where Podman then fails" $ withDir $ \dir ->
    withAccount $ \account -> do
      -- /usr belongs to root, mode 755: the home of a service account made
      -- without its own
      real <- realPodman
      p <- script dir "root-home" ["exec env " <> noSubIds account <> " HOME=/usr " <> real <> " \"$@\""]
      (code, _, err) <- podmanStatus p ["info", "--format", "json"]
      code `shouldNotBe` ExitSuccess
      err `shouldSatisfy` ("/usr/.config" `isInfixOf`)
      results <- checkIn [("HOME", "/usr"), ("XDG_CONFIG_HOME", ""), ("XDG_DATA_HOME", "")]
      results `shouldSatisfy` \case
        [r] -> "RESULT rootless Podman keeps its configuration in /usr/.config " `isPrefixOf` r
        _ -> False
  it "takes root of a user namespace for the ordinary user that it is" $ do
    real <- realPodman
    exe <- getExecutablePath
    environment <- getEnvironment
    -- root of the user namespace of @podman unshare@, which is the user's
    -- own and maps a range of subordinate ids too
    let child =
          (proc real ["unshare", exe, "--match", "check-role"])
            { env = Just ((checkVariable, "1") : ("HASKOIN_CHECK_EUID", "1") : environment),
              close_fds = True
            }
    (_, out, err) <- readCreateProcessWithExitCode child ""
    let results = [l | l <- lines out, "RESULT " `isPrefixOf` l]
    when (null results) (expectationFailure ("the child said nothing: " <> err))
    results `shouldSatisfy` all (\l -> "RESULT euid 0: " `isPrefixOf` l && not ("PodmanAsRoot" `isInfixOf` l))
  where
    realPodman = (\(Podman path) -> path) <$> podmanOf
    -- what @podman unshare@ leaves in the environment of its child to tell
    -- a Podman that it is inside its own user namespace
    unset =
      unwords
        [ "-u _CONTAINERS_USERNS_CONFIGURED -u _CONTAINERS_ROOTLESS_UID -u _CONTAINERS_ROOTLESS_GID",
          "-u CONTAINERS_GRAPHROOT -u CONTAINERS_RUNROOT"
        ]
    -- a new account: a name that /etc/subuid does not list, and a home and
    -- a runtime directory of its own, so that its Podman neither reads
    -- nor changes the storage and the state of the user of the tests
    noSubIds account =
      unwords
        [ "-u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME -u XDG_STATE_HOME",
          "-u CONTAINERS_CONF -u CONTAINERS_STORAGE_CONF -u CONTAINERS_REGISTRIES_CONF",
          "USER=haskoin-store-no-subids LOGNAME=haskoin-store-no-subids",
          "HOME=" <> account </> "home",
          "XDG_RUNTIME_DIR=" <> account </> "run"
        ]

-- | What 'checkPodman' says in this test program run again with more
-- variables in its environment: the lines of its result.
checkIn :: [(String, String)] -> IO [String]
checkIn more = do
  exe <- getExecutablePath
  environment <- getEnvironment
  -- PODMAN_TEST_SKIP: the child builds the tree of every spec, which asks
  -- 'podmanReady', and that runs Podman in the staged environment before
  -- 'checkPodman' looks at it. Podman can change what is staged: given
  -- XDG_CONFIG_HOME, as GitHub's runner sets it, it makes a HOME that does
  -- not exist, for its storage.
  let staged = (checkVariable, "1") : ("PODMAN_TEST_SKIP", "1") : more
      child =
        (proc exe ["--match", "check-role"])
          { env = Just (staged <> [(k, v) | (k, v) <- environment, k `notElem` map fst staged]),
            close_fds = True
          }
  (_, out, _) <- readCreateProcessWithExitCode child ""
  return [l | l <- lines out, "RESULT " `isPrefixOf` l]

-- | The child of 'checkIn' and of the example of root in a user namespace:
-- say what 'checkPodman' found, on a line of its own, with the effective
-- user id first if @HASKOIN_CHECK_EUID@ is set.
checkRole :: IO ()
checkRole = do
  euid <- getEffectiveUserID
  withEuid <- lookupEnv "HASKOIN_CHECK_EUID"
  p <- podmanOf
  r <- checkPodman p
  let found = case r of
        Left e -> takeWhile (/= '\n') (show e)
        Right i -> "taken, rootless " <> show i.rootless
  hSetBuffering stdout LineBuffering
  putStrLn ("RESULT " <> maybe "" (const ("euid " <> show euid <> ": ")) withEuid <> found)

-- | A folder of links to the programs of the folders of the @PATH@ and of
-- those where Podman looks for its helpers, each name to the first that a
-- search in that order finds, and none to one program: for a Podman that
-- must not find that program, whose @PATH@ and folders of helpers are then
-- this one alone. The folders of helpers are the ones that
-- Podman's @containers.conf@ names by default.
withoutProgram :: FilePath -> String -> IO FilePath
withoutProgram bin hidden = do
  path <- maybe [] splitSearchPath <$> lookupEnv "PATH"
  createDirectoryIfMissing True bin
  let helpers = ["/usr/local/libexec/podman", "/usr/local/lib/podman", "/usr/libexec/podman", "/usr/lib/podman"]
  found <- forM (path <> helpers) $ \folder -> do
    there <- doesDirectoryExist folder
    names <- if there then listDirectory folder else return []
    return [(name, folder </> name) | name <- names, name /= hidden]
  -- the first of each name, as a search of the folders in order finds it
  forM_ (Map.toList (Map.fromListWith (\_ first -> first) (concat found))) $ \(name, target) ->
    createFileLink target (bin </> name)
  return bin

-- | A script of an example that runs the real Podman in another way: its
-- lines after @#!\/bin\/sh@, as the 'Podman' of the example.
script :: FilePath -> String -> [String] -> IO Podman
script dir name ls = do
  let path = dir </> name
  B.writeFile path (C8.pack (unlines ("#!/bin/sh" : ls)))
  perms <- getPermissions path
  setPermissions path (setOwnerExecutable True perms)
  return (Podman path)

-- | The home and the runtime directory of a new account without
-- subordinate ids, in a temporary directory with a short path: small (its Podman
-- only answers @info@), and on a file system that SELinux lets @pasta@
-- use. The process that holds that account's user namespace is killed at
-- the end, and its files, which are all the user's own, are removed.
withAccount :: (FilePath -> IO a) -> IO a
withAccount act = withSocketDirectory "hsx" $ \account -> do
  forM_ ["home", "run"] (createDirectoryIfMissing True . (account </>))
  act account `finally` (killPause (account </> "run") >> makeRemovable account)

-- | Give the user the right to write every folder below a directory, so
-- that it can be removed: Podman makes some of its folders read-only.
makeRemovable :: FilePath -> IO ()
makeRemovable dir = do
  chmod <- findExecutable "chmod"
  forM_ chmod $ \c -> void (readCreateProcessWithExitCode (proc c ["-R", "u+rwx", dir]) "")

-- | Kill the process that holds the user namespace of a runtime directory,
-- if there is one.
killPause :: FilePath -> IO ()
killPause xdg = do
  let file = xdg </> "libpod" </> "tmp" </> "pause.pid"
  there <- doesFileExist file
  when there $ do
    pid <- readMaybe . C8.unpack . C8.strip <$> B.readFile file
    forM_ pid $ \n -> void (try (signalProcess sigTERM n) :: IO (Either IOException ()))

-- | What an image is and has, one line each: the version of Ubuntu, then
-- @valkey-server@, @curl@ and the node's daemon, each by its path or as
-- @no PROGRAM@.
contents :: String
contents =
  unwords
    [ "grep '^VERSION_ID=' /etc/os-release;",
      "for c in valkey-server curl",
      nodeDaemon <> ";",
      "do command -v \"$c\" || echo \"no $c\"; done"
    ]

-- | Everything about one node.
-- | The container of a node. A test runs on Bitcoin Core alone, unless the
-- store makes the container of Bitcoin Cash Node in another way for it:
-- its image (another release and its libraries), its address of ZeroMQ
-- (@ipc:\/\/@) and its arguments for peers. The protections, the ports,
-- the files and the stop are the same for both.
nodeSpec :: NodeKind -> SpecWith Podman
nodeSpec kind = describe (show kind) $ do
  it "builds its image from the pinned release" $ \p -> do
    log' <- logger
    image <- ensureImage p workDir log' (nodeRecipe (releaseOf kind)) >>= orFail
    imageExists p (nodeRecipe (releaseOf kind)) `shouldReturn` Right True
    out <- podmanRun p ["run", "--rm", "--entrypoint", nodeDaemon, image, "-version"] >>= orFail
    out `shouldSatisfy` (("v" <> T.unpack (showVersion (releaseOf kind).version)) `isInfixOf`)
  onCore $ it "refuses a release whose hash is not the one pinned" $ \p -> do
    log' <- logger
    info <- checkPodman p >>= orFail
    let real = releaseOf kind
        fake = "00000000000000000000000000000000000000000000000000000000000000ff"
        wrong = real {amd64 = fake, arm64 = fake}
        pinned = if info.arch == "arm64" then real.arm64 else real.amd64
    -- the download of the release is in the cache from the build of the
    -- right image: only the check runs again
    _ <- ensureImage p workDir log' (nodeRecipe real) >>= orFail
    buildImage p workDir log' (nodeRecipe wrong) `shouldReturn` Left (ReleaseHashMismatch real.url fake pinned)
    imageExists p (nodeRecipe wrong) `shouldReturn` Right False
  it "is Ubuntu 26.04 from the pinned digest, with the node and its libraries, and neither Valkey nor curl" $ \p -> do
    log' <- logger
    let recipe = nodeRecipe (releaseOf kind)
    lines (C8.unpack recipe.containerfile) `shouldContain` ["FROM " <> base <> " AS base"]
    base `shouldSatisfy` ("docker.io/library/ubuntu@sha256:" `isPrefixOf`)
    image <- ensureImage p workDir log' recipe >>= orFail
    out <- podmanRun p ["run", "--rm", "--entrypoint", "sh", image, "-c", contents] >>= orFail
    lines out `shouldBe` ["VERSION_ID=\"26.04\"", "no valkey-server", "no curl", nodeDaemon]
    -- every library that the daemon loads is in the image
    linked <- podmanRun p ["run", "--rm", "--entrypoint", "ldd", image, nodeDaemon] >>= orFail
    filter ("not found" `isInfixOf`) (lines linked) `shouldBe` []
  aroundAllWith (withWorld kind) $ do
    it "answers JSON-RPC on its socket, on its chain" $ \w -> do
      info <- nodeRpc w.node "getblockchaininfo" [] >>= orFail
      field "chain" info `shouldBe` Just (String "regtest")
    onCore $ it "has no wallet" $ \w -> do
      r <- nodeRpc w.node "getwalletinfo" []
      either errorCode (const 0) r `shouldBe` (-32601)
    it "publishes ZeroMQ on its socket" $ \w ->
      withUnix w.node.zmqSocket $ \s -> do
        -- the signature of ZMTP 3 that a ZeroMQ peer sends first
        greeting <- recvExactly s 10
        (B.take 1 greeting, B.drop 9 greeting) `shouldBe` ("\xff", "\x7f")
    onCore $ it "writes block files that the store's user reads" $ \w -> do
      let net = nodeNetwork kind
          addr = fromMaybe "" (addrToText net (PubKeyAddress (ripemd160 ("haskoin" :: ByteString))))
      hashes <- nodeRpc w.node "generatetoaddress" [Number 1, String addr] >>= orFail
      hash <- case hashes of
        Array a | [String h] <- toListV a -> return h
        v -> fail ("generatetoaddress gave " <> show v)
      header <- nodeRpc w.node "getblockheader" [String hash, Bool False] >>= orFail
      headerBytes <- case header of
        String hex -> return (fromHex hex)
        v -> fail ("getblockheader gave " <> show v)
      let file = w.node.blocksDir </> "blk00000.dat"
      owner <- fileOwner <$> getFileStatus file
      me <- getRealUserID
      owner `shouldBe` me
      bytes <- unXor w.node.blocksDir =<< B.readFile file
      (headerBytes `B.isInfixOf` bytes) `shouldBe` True
    onCore $ it "publishes its peer-to-peer port" $ \w -> do
      s <- socket AF_INET Stream defaultProtocol
      flip finally (close s) $ do
        connect s (SockAddrInet (fromIntegral w.p2pPort) (tupleToHostAddress (127, 0, 0, 1)))
        sendAll s (versionMessage (nodeNetwork kind))
        answer <- readCommand (nodeNetwork kind) s
        answer `shouldBe` Right "version"
    onCore $ it "publishes its RPC on 127.0.0.1 only, for the caller's credentials" $ \w -> do
      -- no idle connection kept: Bitcoin Cash Node waits 30 seconds at its
      -- stop for an open connection of its RPC to close
      manager <- newManager defaultManagerSettings {managerIdleConnectionCount = 0}
      let url = "http://127.0.0.1:" <> show w.rpcPort <> "/"
      count <- rpcCall manager url w.credentials "getblockcount" [] >>= orFail
      count `shouldSatisfy` (\case Number _ -> True; _ -> False)
      bad <- rpcCall manager url w.credentials {password = "wrong"} "getblockcount" []
      either statusOf (const 0) bad `shouldBe` 401
      ports <- podmanRun w.podman ["port", w.node.running.name] >>= orFail
      lines ports
        `shouldMatchList` [ show w.chain.p2pPort <> "/tcp -> 0.0.0.0:" <> show w.p2pPort,
                            show openRpcPort <> "/tcp -> 127.0.0.1:" <> show w.rpcPort
                          ]
    onCore . it "takes RPC connections from its own loopback only, the published port's through the entry point" $
      \w -> do
      let name = w.node.running.name
          reaches address port = do
            (code, _, _) <-
              podmanStatus
                w.podman
                ["exec", name, "socat", "-u", "OPEN:/dev/null", "TCP:" <> address <> ":" <> show port]
            return (code == ExitSuccess)
      -- the addresses of the container other than its loopback, IPv4
      others <- filter (notElem ':') . words <$> (podmanRun w.podman ["exec", name, "hostname", "-I"] >>= orFail)
      others `shouldNotBe` []
      reaches "127.0.0.1" w.chain.rpcPort `shouldReturn` True
      forM_ others $ \address -> do
        reaches address w.chain.rpcPort `shouldReturn` False
        reaches address openRpcPort `shouldReturn` True
    onCore . it "runs as the store's user, with no capability, no gain of privilege, seccomp and a read-only root" $
      \w -> do
      pr <- either (fail . show) return w.node.running.protections
      enforced pr
      me <- getRealUserID
      pr.hostUid `shouldBe` fromIntegral me
    onCore $ it "is not root in its container, and cannot become root" $ \w ->
      unprivileged w.podman w.node.running.name
    onCore $ it "refuses a write to its root filesystem, and takes one to its data directory" $ \w ->
      writes w.podman w.node.running.name
    onCore $ it "keeps its run directory to the store's user" $ \w -> do
      mode <- fileMode <$> getFileStatus (w.dir </> "run")
      intersectFileModes mode 0o777 `shouldBe` 0o700
    it "connects to its peers only, listens on nothing and publishes no port, given peers" $ \w ->
      onlyPeersExample kind w
    onCore $ it "refuses a second owner of its directory" $ \w -> do
      log' <- logger
      r <- startNode (nodeConfig w.podman kind w.dir log')
      either show (const "a node") r `shouldBe` show (DirectoryInUse (w.dir </> "run"))
  onCore $ it "publishes no port unless asked, and stops cleanly with its mempool written" $ \p -> withDir $ \dir -> do
    log' <- logger
    loaded <- newEmptyMVar
    n <- startNode (nodeConfig p kind dir (mempoolRead loaded log')) >>= orFail
    ports <- podmanRun p ["port", n.running.name] `finallyStop` n
    ports `shouldBe` Right ""
    -- the node writes its mempool at its stop only once it has read it
    readMVar loaded
    stopNode log' n `shouldReturn` ExitSuccess
    doesFileExist (dir </> "node" </> "regtest" </> "mempool.dat") `shouldReturn` True
    B.readFile (versionFile (dir </> "node"))
      `shouldReturn` (C8.pack (T.unpack (nodeKindName kind <> " " <> showVersion (releaseOf kind).version)) <> "\n")
  onCore $ it "removes a stale container of its directory" $ \p -> withDir $ \dir -> do
    log' <- logger
    image <- ensureImage p workDir log' (nodeRecipe (releaseOf kind)) >>= orFail
    let (k, v) = label (dir </> "node")
        -- the directory's own name: the tests of other processes make
        -- theirs at the same time
        stale = "haskoin-store-test-stale-" <> show kind <> "-" <> takeFileName dir
    _ <- podmanRun p ["create", "--name", stale, "--label", k <> "=" <> v, image, "-", "true"] >>= orFail
    flip finally (podmanStatus p ["rm", "--force", "--ignore", stale]) $ do
      r <- withNode (nodeConfig p kind dir log') $ \_ ->
        podmanStatus p ["container", "exists", stale]
      fmap (\(c, _, _) -> c) r `shouldBe` Right (ExitFailure 1)
  onCore $ it "stops by itself, cleanly, when its owner is killed" $ \p -> withDir $ \dir -> do
    exe <- getExecutablePath
    environment <- getEnvironment
    let child =
          (proc exe ["--match", "owner-role"])
            { env = Just ((ownerVariable, show kind <> "|" <> dir) : environment),
              std_out = CreatePipe,
              close_fds = True
            }
        name = containerName "node" (dir </> "node")
    flip finally (podmanStatus p ["rm", "--force", "--ignore", name]) $ do
      (_, Just out, _, ph) <- createProcess child
      hSetBuffering out LineBuffering
      let awaitReady =
            hGetLine out >>= \l ->
              if "READY " `isPrefixOf` l then return (drop 6 l) else awaitReady
      named <- awaitReady
      named `shouldBe` name
      getPid ph >>= maybe (fail "the owner has no pid") (signalProcess sigKILL)
      _ <- waitForProcess ph
      -- the exit of the container: it is gone, or podman waits for it
      _ <- podmanStatus p ["wait", "--ignore", name]
      logText <- B.readFile (dir </> "node" </> "regtest" </> "debug.log")
      -- "Shutdown done" on Bitcoin Core, "Shutdown: done" on Bitcoin Cash Node
      any (`B.isInfixOf` logText) ["Shutdown done", "Shutdown: done"] `shouldBe` True
      doesFileExist (dir </> "node" </> "regtest" </> "mempool.dat") `shouldReturn` True
  where
    onCore :: SpecWith a -> SpecWith a
    onCore = when (kind == BitcoinCore)
    toListV = foldr (:) []
    errorCode = \case
      RpcError c _ -> c
      _ -> 0
    statusOf = \case
      RpcBadAnswer s _ -> s
      _ -> 0
    finallyStop act n = do
      r <- act
      case r of
        Left _ -> void (stopNode (\_ -> return ()) n)
        Right _ -> return ()
      return r

-- | The protections that every container of the store has, whatever the
-- account: what the kernel says of its first process. The limit on its
-- processes is in force where the cgroups allow it; where they do not,
-- Podman refused it, and the store says so.
enforced :: Protections -> Expectation
enforced pr = do
  (pr.capabilities, pr.bounding) `shouldBe` ("0000000000000000", "0000000000000000")
  (pr.noNewPrivileges, pr.seccompFilter, pr.readOnlyRoot) `shouldBe` (True, True, True)
  case pr.processes of
    Right n -> n `shouldBe` pidsLimit
    Left (PidsLimitRefused _) -> return ()
    Left other -> expectationFailure ("a limit asked for is not in force: " <> show other)

-- | The first process of a container that runs is not root inside it, and
-- cannot become root: @setpriv@ of the image fails to take the id 0.
unprivileged :: Podman -> String -> Expectation
unprivileged p name = do
  status <- podmanRun p ["exec", name, "sh", "-c", "grep '^Uid:' /proc/1/status"] >>= orFail
  case words status of
    _ : real : _ -> real `shouldNotBe` "0"
    _ -> expectationFailure ("no Uid in " <> status)
  (code, _, err) <- podmanStatus p ["exec", name, "setpriv", "--reuid=0", "--regid=0", "--clear-groups", "true"]
  code `shouldNotBe` ExitSuccess
  err `shouldSatisfy` ("Operation not permitted" `isInfixOf`)

-- | A write to the root filesystem of a container that runs is refused,
-- and one to its @\/data@ is taken.
writes :: Podman -> String -> Expectation
writes p name = do
  (code, _, err) <- podmanStatus p ["exec", name, "sh", "-c", "echo x > /written"]
  code `shouldNotBe` ExitSuccess
  err `shouldSatisfy` ("Read-only file system" `isInfixOf`)
  podmanRun p ["exec", name, "sh", "-c", "echo x > /data/written && rm /data/written"] `shouldReturn` Right ""

-- | The owner of the @SIGKILL@ example: start a node, say that it is
-- ready, and wait to be killed.
ownerRole :: String -> IO ()
ownerRole what = do
  let (kindName, rest) = break (== '|') what
      kind = if kindName == show BitcoinCore then BitcoinCore else BitcoinCashNode
      dir = drop 1 rest
  p <- podmanOf
  log' <- logger
  loaded <- newEmptyMVar
  n <- startNode (nodeConfig p kind dir (mempoolRead loaded log')) >>= orFail
  -- the node writes its mempool at its stop only once it has read it
  readMVar loaded
  hSetBuffering stdout LineBuffering
  putStrLn ("READY " <> n.running.name)
  hFlush stdout
  forever (threadDelay 1000000000)

-- | A log that also signals when the node has read its mempool file, or
-- found none: both nodes log one of these lines once.
mempoolRead :: MVar () -> (Text -> IO ()) -> Text -> IO ()
mempoolRead loaded log' t = do
  log' t
  when (any (`T.isInfixOf` t) ["Failed to open mempool file", "Imported mempool transactions from"]) $
    void (tryPutMVar loaded ())

-- | A node shared by the examples that only look at it, with its ports
-- published on 127.0.0.1.
data World = World
  { podman :: !Podman,
    node :: !Node,
    chain :: !Chain,
    dir :: !FilePath,
    p2pPort :: !Int,
    rpcPort :: !Int,
    credentials :: !RpcCredentials
  }

-- | The shared node of a kind, with its two ports published on ports of
-- the host that the kernel found free. Another process can take one
-- between that choice and Podman's bind: Podman then says @Address
-- already in use@ and the node does not start, and this tries again with
-- other ports, at most five times.
withWorld :: NodeKind -> (World -> IO ()) -> Podman -> IO ()
withWorld kind act p = attempt (5 :: Int)
  where
    attempt n =
      worldOnce kind act p >>= \case
        Right () -> return ()
        Left e
          | "Address already in use" `isInfixOf` show e && n > 1 -> attempt (n - 1)
          | otherwise -> expectationFailure (show e)

-- | One try of 'withWorld'.
worldOnce :: NodeKind -> (World -> IO ()) -> Podman -> IO (Either ContainerError ())
worldOnce kind act p = withDir $ \dir -> do
  log' <- logger
  p2pPort <- freePort
  rpcPort <- freePort
  let credentials = RpcCredentials {user = "tester", password = "the password of the tests"}
      cfg =
        (nodeConfig p kind dir log')
          { -- on every address of the host: a container reaches the host
            -- as host.containers.internal, its address on its default
            -- route, and not its loopback
            p2p = P2pPublished "0.0.0.0" p2pPort,
            rpcPublished = Just RpcPublished {port = rpcPort, credentials}
          }
  withNode cfg $ \node ->
    act World {podman = p, node, chain = node.chain, dir, p2pPort, rpcPort, credentials}

-- | A node given one peer, the node of the world, as the user's own: the
-- connection that it makes is its only one, it tries no other address, it
-- binds no port but its RPC's in its container, it knows no address of its
-- own, and Podman publishes no port of it.
onlyPeersExample :: NodeKind -> World -> Expectation
onlyPeersExample kind w = withDir $ \dir -> do
  seen <- newIORef []
  connected <- newEmptyMVar
  shown <- logger
  let given = "host.containers.internal:" <> T.pack (show w.p2pPort)
      -- the line of each node for an outbound connection, made
      collect l = do
        shown l
        atomicModifyIORef' seen (\ls -> (l : ls, ()))
        when (any (`T.isInfixOf` l) ["New manual peer connected", "New outbound peer connected"]) $
          void (tryPutMVar connected ())
  peer <- orFail (parsePeer given)
  let cfg =
        (nodeConfig w.podman kind dir collect)
          { p2p = P2pOnly (peer :| []),
            extraArgs = ["-dbcache=16", "-maxmempool=16", "-debug=net"]
          }
  r <- withNode cfg $ \b -> do
    -- a bound for the test only: the connection is an event of the log
    timeout 120000000 (readMVar connected) >>= \case
      Just () -> return ()
      Nothing -> do
        printed <- readIORef seen
        let heading = "no connection to the peer in 120 seconds; the node printed:"
        expectationFailure (unlines (heading : map T.unpack (reverse printed)))
    peers <- nodeRpc b "getpeerinfo" [] >>= orFail
    case peers of
      Array ps -> do
        length ps `shouldBe` 1
        forM_ ps $ \p -> do
          field "inbound" p `shouldBe` Just (Bool False)
          field "addr" p `shouldBe` Just (String given)
      other -> expectationFailure ("getpeerinfo gave " <> show other)
    net <- nodeRpc b "getnetworkinfo" [] >>= orFail
    field "localaddresses" net `shouldBe` Just (Array mempty)
    forM_ (field "connections_in" net) (`shouldBe` Number 0)
    ports <- listening w.podman b.running.name
    filter (/= cfg.chain.rpcPort) ports `shouldBe` []
    podmanRun w.podman ["port", b.running.name] `shouldReturn` Right ""
  either (expectationFailure . show) return r
  ls <- readIORef seen
  let tries = [l | l <- ls, "trying " `T.isInfixOf` l, "connection" `T.isInfixOf` l]
  tries `shouldSatisfy` (not . null)
  filter (not . T.isInfixOf given) tries `shouldBe` []
  filter ("DNS seeding disabled" `T.isInfixOf`) ls `shouldSatisfy` (not . null)

-- | The TCP ports that the first process of a container listens on, from
-- its network namespace, which @\/proc@ of the host shows.
listening :: Podman -> String -> IO [Int]
listening p name = do
  pid <- podmanRun p ["inspect", "--format", "{{.State.Pid}}", name] >>= orFail
  tables <- mapM (\f -> C8.readFile ("/proc" </> pid </> "net" </> f)) ["tcp", "tcp6"]
  return
    [ port
    | table <- tables,
      _ : local : _ : state : _ <- map C8.words (drop 1 (C8.lines table)),
      -- 0A is LISTEN
      state == "0A",
      -- ADDRESS:PORT, the port in hexadecimal
      Just port <- [readMaybe ("0x" <> C8.unpack (snd (C8.breakEnd (== ':') local)))]
    ]

-- | Valkey: up on its socket, never evicting, keeping its data; as an id
-- that is not the store's, with no network and no privilege; and its files
-- removable by the store.
valkeySpec :: SpecWith Podman
valkeySpec = do
  it "is Ubuntu 26.04 from the pinned digest, with Valkey, and neither a node nor curl" $ \p -> do
    log' <- logger
    lines (C8.unpack valkeyRecipe.containerfile) `shouldContain` ["FROM " <> base <> " AS base"]
    image <- ensureImage p workDir log' valkeyRecipe >>= orFail
    out <- podmanRun p ["run", "--rm", "--entrypoint", "sh", image, "-c", contents] >>= orFail
    lines out `shouldBe` ["VERSION_ID=\"26.04\"", "/usr/bin/valkey-server", "no curl", "no " <> nodeDaemon]
  it "answers on its socket, never evicts, and keeps its data between runs" $ \p -> withDir $ \dir -> do
    cfg <- valkeyConfig p dir
    first <- withValkey cfg $ \v -> do
      resp v.socket ["PING"] `shouldReturn` "+PONG\r\n"
      resp v.socket ["CONFIG", "GET", "maxmemory-policy"]
        `shouldReturn` "*2\r\n$16\r\nmaxmemory-policy\r\n$10\r\nnoeviction\r\n"
      resp v.socket ["SET", "kept", "yes"] `shouldReturn` "+OK\r\n"
      v.url `shouldBe` "unix:" <> (dir </> "run" </> "valkey" </> "valkey.sock")
    first `shouldBe` Right ()
    doesFileExist (dir </> "valkey" </> "data" </> "dump.rdb") `shouldReturn` True
    second <- withValkey cfg $ \v -> resp v.socket ["GET", "kept"]
    second `shouldBe` Right "$3\r\nyes\r\n"
  it "runs as an id that is not the store's, with no network, no privilege and a read-only root" $ \p ->
    withDir $ \dir -> do
      cfg <- valkeyConfig p dir
      r <- withValkey cfg $ \v -> do
        pr <- either (fail . show) return v.running.protections
        enforced pr
        pr.interfaces `shouldBe` ["lo"]
        me <- getRealUserID
        pr.hostUid `shouldNotBe` fromIntegral me
        unprivileged p v.running.name
        writes p v.running.name
      r `shouldBe` Right ()
  it "leaves files that the store's user reads and removes, behind folders that only it enters" $ \p ->
    withDir $ \dir -> do
      cfg <- valkeyConfig p dir
      _ <- withValkey cfg $ \v -> resp v.socket ["SET", "kept", "yes"]
      forM_ [dir </> "run", dir </> "valkey"] $ \d -> do
        mode <- fileMode <$> getFileStatus d
        intersectFileModes mode 0o777 `shouldBe` 0o700
      snapshot <- B.readFile (dir </> "valkey" </> "data" </> "dump.rdb")
      -- a snapshot of Valkey starts with its name, of Redis with Redis's
      any (`B.isPrefixOf` snapshot) ["VALKEY", "REDIS"] `shouldBe` True
      removePathForcibly (dir </> "valkey")
      removePathForcibly (dir </> "run")
      doesDirectoryExist (dir </> "valkey") `shouldReturn` False
      doesDirectoryExist (dir </> "run") `shouldReturn` False

-- | The configuration of a Valkey of the tests, in the folders @valkey@ and
-- @run@ of a directory.
valkeyConfig :: Podman -> FilePath -> IO ValkeyConfig
valkeyConfig p dir = do
  log' <- logger
  return
    ValkeyConfig
      { podman = p,
        dataDir = dir </> "valkey",
        runDir = dir </> "run",
        workDir,
        maxMemory = Just "64mb",
        log = log'
      }

-- | One command to Valkey over a raw connection, and its whole answer.
resp :: FilePath -> [ByteString] -> IO ByteString
resp path args = withUnix path $ \s -> do
  sendAll s $
    mconcat (("*" <> C8.pack (show (length args)) <> "\r\n") : [bulk a | a <- args])
  recv s 4096
  where
    bulk a = "$" <> C8.pack (show (B.length a)) <> "\r\n" <> a <> "\r\n"

-- | The configuration of a node of the tests, with nothing published, in
-- the folders @node@ and @run@ of a directory.
nodeConfig :: Podman -> NodeKind -> FilePath -> (Text -> IO ()) -> NodeConfig
nodeConfig p kind dir log' =
  NodeConfig
    { podman = p,
      chain = either (error . show) id (chainOf (nodeNetwork kind)),
      dataDir = dir </> "node",
      runDir = dir </> "run",
      workDir,
      p2p = P2pUnpublished,
      rpcPublished = Nothing,
      extraArgs = ["-dbcache=16", "-maxmempool=16"],
      log = log'
    }

nodeNetwork :: NodeKind -> Network
nodeNetwork BitcoinCore = btcRegTest
nodeNetwork BitcoinCashNode = bchRegTest

-- | Where the tests build images: a folder of the system's temporary
-- directory, which a build empties after itself.
workDir :: FilePath
workDir = "/tmp/haskoin-store-container-builds"

podmanOf :: IO Podman
podmanOf = Podman <$> podmanProgram

-- | The lines of the containers, on the standard error when
-- @HASKOIN_TEST_LOG@ is set, else nowhere.
logger :: IO (Text -> IO ())
logger =
  lookupEnv "HASKOIN_TEST_LOG" >>= \case
    Just _ -> return (T.hPutStrLn stderr)
    Nothing -> return (\_ -> return ())

-- | A temporary directory with a short path, for the Unix sockets.
withDir :: (FilePath -> IO a) -> IO a
withDir = withSocketDirectory "hsc"

orFail :: (Show e) => Either e a -> IO a
orFail = either (fail . show) return

field :: Text -> Value -> Maybe Value
field k (Object o) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

-- | A port of 127.0.0.1 that nothing listens on now.
freePort :: IO Int
freePort = bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
  bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  getSocketName s >>= \case
    SockAddrInet port _ -> return (fromIntegral port)
    a -> fail ("not an IPv4 address: " <> show a)

withUnix :: FilePath -> (Socket -> IO a) -> IO a
withUnix path act = bracket (socket AF_UNIX Stream defaultProtocol) close $ \s -> do
  connect s (SockAddrUnix path)
  act s

recvExactly :: Socket -> Int -> IO ByteString
recvExactly s n = go B.empty
  where
    go acc
      | B.length acc >= n = return (B.take n acc)
      | otherwise =
          recv s (n - B.length acc) >>= \b ->
            if B.null b then return acc else go (acc <> b)

-- | The command of the first message of a peer, after its header and
-- payload arrived: the name in the header, after the magic of the
-- network, which must be this network's. haskoin-core does not have the
-- messages of the peer-to-peer protocol, on purpose (the store follows its
-- node and speaks to no peer), so the test builds and reads them itself:
-- the header here (@CMessageHeader@ of @src\/protocol.h@ of Bitcoin Core).
readCommand :: Network -> Socket -> IO (Either String ByteString)
readCommand net s = do
  header <- recvExactly s 24
  -- the length of the payload: four bytes, little-endian
  let lengthBytes = B.take 4 (B.drop 16 header)
      size = fromIntegral (B.foldr (\w acc -> acc * 256 + fromIntegral w) (0 :: Integer) lengthBytes)
  _ <- recvExactly s size
  return $
    if B.take 4 header /= bigEndian 4 (toInteger net.magic)
      then Left "a message of another network"
      else Right (B.takeWhile (/= 0) (B.take 12 (B.drop 4 header)))

-- | A version message as a client's, with its header: the magic of the
-- network, the command, the length and checksum of the payload, and the
-- payload of protocol 70016 with no services, no address and no relay
-- (@CMessageHeader@ of @src\/protocol.h@, and @PushNodeVersion@ of
-- @src\/net_processing.cpp@ of Bitcoin Core).
versionMessage :: Network -> ByteString
versionMessage net =
  B.concat
    [ bigEndian 4 (toInteger net.magic),
      "version" <> B.replicate 5 0,
      littleEndian 4 (toInteger (B.length payload)),
      B.take 4 (runPutS (serialize (doubleSHA256 payload))),
      payload
    ]
  where
    payload =
      B.concat
        [ littleEndian 4 70016,
          littleEndian 8 0,
          littleEndian 8 1764806400,
          address,
          address,
          littleEndian 8 7,
          B.singleton (fromIntegral (B.length agent)) <> agent,
          littleEndian 4 0,
          B.singleton 0
        ]
    -- no services, the IPv4 address 127.0.0.1 as IPv6, and port 0
    address = littleEndian 8 0 <> B.replicate 10 0 <> "\xff\xff\x7f\x00\x00\x01" <> bigEndian 2 0
    agent = "/haskoin-store-test/"

-- | A number in so many bytes, least significant first.
littleEndian :: Int -> Integer -> ByteString
littleEndian n x = B.pack [fromIntegral (x `div` (256 ^ i) `mod` 256) | i <- [0 .. n - 1]]

-- | A number in so many bytes, most significant first.
bigEndian :: Int -> Integer -> ByteString
bigEndian n = B.reverse . littleEndian n

-- | The bytes of a block file without the obfuscation of Bitcoin Core
-- (@xor.dat@, eight bytes repeated from the start of the file); a folder
-- with no @xor.dat@, as Bitcoin Cash Node's, is not obfuscated.
unXor :: FilePath -> ByteString -> IO ByteString
unXor dir bytes = do
  let keyFile = dir </> "xor.dat"
  has <- doesFileExist keyFile
  if not has
    then return bytes
    else do
      key <- B.readFile keyFile
      return (snd (B.mapAccumL (\i b -> (i + 1, b `xor` B.index key (i `mod` 8))) (0 :: Int) bytes))

fromHex :: Text -> ByteString
fromHex = B.pack . go . T.unpack
  where
    go (a : b : rest) = fromIntegral (digit a * 16 + digit b) : go rest
    go _ = []
    digit c
      | c >= '0' && c <= '9' = fromEnum c - fromEnum '0'
      | c >= 'a' && c <= 'f' = fromEnum c - fromEnum 'a' + 10
      | otherwise = fromEnum c - fromEnum 'A' + 10
