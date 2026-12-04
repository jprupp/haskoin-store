-- | The store's own containers ("Haskoin.Store.Container" and its
-- modules) against real Podman: the images of both nodes and of Valkey,
-- built once on a machine and found by their tags afterwards; each node
-- on regtest, with the sockets, ports and files that the store relies on;
-- the stops, clean or by the death of the owner; and Valkey.
--
-- One node of each kind is shared by the examples that only look at it.
-- An example that stops a node, or needs a directory of its own, starts
-- its own. Every container is started under a bracket, and the owner's
-- death stops the one of the @SIGKILL@ example, so a failure leaves none.
--
-- The @SIGKILL@ example needs a process to kill: it runs this test
-- program again, with @HASKOIN_CONTAINER_OWNER@ set, as the owner of a
-- node (@owner-role@ below), and kills it once the node is ready.
module Haskoin.Store.ContainerSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar, newEmptyMVar, readMVar, tryPutMVar)
import Control.Exception (bracket, finally)
import Control.Monad (forM_, forever, void, when)
import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits (xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Bytes.Get (runGetS)
import Data.Bytes.Put (runPutS)
import Data.Either (isLeft)
import Data.List (isInfixOf, isPrefixOf)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Haskoin
  ( Address (..),
    HostAddress,
    Message (..),
    Network,
    NetworkAddress (..),
    VarString (..),
    Version (..),
    addrToText,
    bchRegTest,
    btcRegTest,
    getMessage,
    putMessage,
    ripemd160,
    sockToHostAddress,
  )
import Haskoin.Store.Container
import Haskoin.Store.Container.Image
import Haskoin.Store.Container.Node
import Haskoin.Store.Container.Valkey
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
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
    socket,
    tupleToHostAddress,
  )
import Network.Socket.ByteString (recv, sendAll)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (BufferMode (..), hFlush, hGetLine, hSetBuffering, stderr, stdout)
import System.Posix.Files (fileOwner, getFileStatus)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Posix.User (getRealUserID)
import System.Process
  ( CreateProcess (..),
    StdStream (..),
    createProcess,
    getPid,
    proc,
    waitForProcess,
  )
import Test.Hspec

spec :: Spec
spec = do
  role <- runIO (lookupEnv ownerVariable)
  case role of
    Just what -> describe "owner-role" (it "owns a node until it is killed" (ownerRole what))
    Nothing -> everything

-- | The variable that makes this program the owner of the @SIGKILL@
-- example: @KIND|DIRECTORY@.
ownerVariable :: String
ownerVariable = "HASKOIN_CONTAINER_OWNER"

everything :: Spec
everything = do
  describe "arguments" arguments
  describe "version file" versionFiles
  usable <- runIO podmanReady
  case usable of
    Left why -> it "runs containers" (pendingWith why)
    Right () -> do
      forM_ [BitcoinCore, BitcoinCashNode] nodeSpec
      describe "Valkey" valkeySpec

-- | The pure parts: what a node may be given, and its credentials.
arguments :: Spec
arguments = do
  it "takes the arguments that keep the contract" $
    checkNodeArguments ["-dbcache=4000", "--maxconnections=40", "-noblocksonly", "-txindex=1"]
      `shouldBe` Right ()
  it "refuses pruning, wallets and what the store sets" $
    forM_
      [ "-prune=550",
        "--prune",
        "-noprune",
        "-disablewallet=0",
        "-nodisablewallet",
        "-wallet=w",
        "-walletdir=/w",
        "-datadir=/x",
        "-blocksdir=/x",
        "-conf=/x",
        "-regtest",
        "-testnet4",
        "-rpcbind=0.0.0.0",
        "-rpcpassword=x",
        "-norpcauth",
        "-zmqpubrawtx=tcp://0.0.0.0:1",
        "-port=1",
        "-reindex",
        "dbcache=4"
      ]
      $ \a -> checkNodeArguments [a] `shouldSatisfy` isLeft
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
  it "starts no container on a newer directory" $ withDir $ \dir -> do
    p <- podmanOf
    createDirectoryIfMissing True (dir </> "node")
    B.writeFile (versionFile (dir </> "node")) "bitcoin-core 33.0\n"
    log' <- logger
    r <- startNode (nodeConfig p BitcoinCore dir log')
    either show (const "a node") r `shouldBe` show (NodeDirectoryNewer (dir </> "node") "33.0" "32.1")

-- | Everything about one node.
nodeSpec :: NodeKind -> Spec
nodeSpec kind = describe (show kind) $ do
  it "builds its image from the pinned release" $ do
    p <- podmanOf
    log' <- logger
    image <- ensureImage p workDir log' (nodeRecipe (releaseOf kind)) >>= orFail
    imageExists p (nodeRecipe (releaseOf kind)) `shouldReturn` Right True
    out <- podmanRun p ["run", "--rm", "--entrypoint", nodeDaemon, image, "-version"] >>= orFail
    out `shouldSatisfy` (("v" <> T.unpack (showVersion (releaseOf kind).version)) `isInfixOf`)
  it "refuses a release whose hash is not the one pinned" $ do
    p <- podmanOf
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
  aroundAll (withWorld kind) $ do
    it "answers JSON-RPC on its socket, on its chain" $ \w -> do
      info <- nodeRpc w.node "getblockchaininfo" [] >>= orFail
      field "chain" info `shouldBe` Just (String "regtest")
    it "has no wallet" $ \w -> do
      r <- nodeRpc w.node "getwalletinfo" []
      either errorCode (const 0) r `shouldBe` (-32601)
    it "publishes ZeroMQ on its socket" $ \w ->
      withUnix w.node.zmqSocket $ \s -> do
        -- the signature of ZMTP 3 that a ZeroMQ peer sends first
        greeting <- recvExactly s 10
        (B.take 1 greeting, B.drop 9 greeting) `shouldBe` ("\xff", "\x7f")
    it "writes block files that the store's user reads" $ \w -> do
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
    it "publishes its peer-to-peer port" $ \w -> do
      s <- socket AF_INET Stream defaultProtocol
      flip finally (close s) $ do
        connect s (SockAddrInet (fromIntegral w.p2pPort) (tupleToHostAddress (127, 0, 0, 1)))
        sendAll s (runPutS (putMessage (nodeNetwork kind) (MVersion (versionOf w.p2pPort))))
        answer <- readMessage (nodeNetwork kind) s
        case answer of
          Right (MVersion _) -> return ()
          other -> expectationFailure ("the node answered " <> take 200 (show (fmap (const ()) other)))
    it "publishes its RPC on 127.0.0.1 only, for the caller's credentials" $ \w -> do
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
        `shouldMatchList` [ show w.chain.p2pPort <> "/tcp -> 127.0.0.1:" <> show w.p2pPort,
                            show w.chain.rpcPort <> "/tcp -> 127.0.0.1:" <> show w.rpcPort
                          ]
    it "refuses a second owner of its directory" $ \w -> do
      log' <- logger
      r <- startNode (nodeConfig w.podman kind w.dir log')
      either show (const "a node") r `shouldBe` show (DirectoryInUse (w.dir </> "run"))
  it "publishes no port unless asked, and stops cleanly with its mempool written" $ withDir $ \dir -> do
    p <- podmanOf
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
  it "removes a stale container of its directory" $ withDir $ \dir -> do
    p <- podmanOf
    log' <- logger
    image <- ensureImage p workDir log' (nodeRecipe (releaseOf kind)) >>= orFail
    let (k, v) = label (dir </> "node")
        stale = "haskoin-store-test-stale-" <> show kind
    _ <- podmanRun p ["create", "--name", stale, "--label", k <> "=" <> v, image, "-", "true"] >>= orFail
    flip finally (podmanStatus p ["rm", "--force", "--ignore", stale]) $ do
      r <- withNode (nodeConfig p kind dir log') $ \_ ->
        podmanStatus p ["container", "exists", stale]
      fmap (\(c, _, _) -> c) r `shouldBe` Right (ExitFailure 1)
  it "stops by itself, cleanly, when its owner is killed" $ withDir $ \dir -> do
    p <- podmanOf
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

withWorld :: NodeKind -> (World -> IO ()) -> IO ()
withWorld kind act = withDir $ \dir -> do
  p <- podmanOf
  log' <- logger
  p2pPort <- freePort
  rpcPort <- freePort
  let credentials = RpcCredentials {user = "tester", password = "the password of the tests"}
      cfg =
        (nodeConfig p kind dir log')
          { p2p = P2pPublished "127.0.0.1" p2pPort,
            rpcPublished = Just RpcPublished {port = rpcPort, credentials}
          }
  r <- withNode cfg $ \node ->
    act World {podman = p, node, chain = node.chain, dir, p2pPort, rpcPort, credentials}
  either (expectationFailure . show) return r

-- | Valkey: up on its socket, never evicting, and keeping its data.
valkeySpec :: Spec
valkeySpec =
  it "answers on its socket, never evicts, and keeps its data between runs" $ withDir $ \dir -> do
    p <- podmanOf
    log' <- logger
    let cfg =
          ValkeyConfig
            { podman = p,
              dataDir = dir </> "valkey",
              runDir = dir </> "run",
              workDir,
              maxMemory = Just "64mb",
              log = log'
            }
    first <- withValkey cfg $ \v -> do
      resp v.socket ["PING"] `shouldReturn` "+PONG\r\n"
      resp v.socket ["CONFIG", "GET", "maxmemory-policy"]
        `shouldReturn` "*2\r\n$16\r\nmaxmemory-policy\r\n$10\r\nnoeviction\r\n"
      resp v.socket ["SET", "kept", "yes"] `shouldReturn` "+OK\r\n"
      v.url `shouldBe` "unix:" <> (dir </> "run" </> "valkey.sock")
    first `shouldBe` Right ()
    doesFileExist (dir </> "valkey" </> "dump.rdb") `shouldReturn` True
    second <- withValkey cfg $ \v -> resp v.socket ["GET", "kept"]
    second `shouldBe` Right "$3\r\nyes\r\n"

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
podmanOf = findPodman >>= orFail

-- | The lines of the containers, on the standard error when
-- @HASKOIN_TEST_LOG@ is set, else nowhere.
logger :: IO (Text -> IO ())
logger =
  lookupEnv "HASKOIN_TEST_LOG" >>= \case
    Just _ -> return (T.hPutStrLn stderr)
    Nothing -> return (\_ -> return ())

-- | A temporary directory with a short path, for the Unix sockets.
withDir :: (FilePath -> IO a) -> IO a
withDir = withSystemTempDirectory "hsc"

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

-- | The first message of a peer, after its header and payload arrived.
readMessage :: Network -> Socket -> IO (Either String Message)
readMessage net s = do
  header <- recvExactly s 24
  -- the length of the payload: four bytes, little-endian
  let lengthBytes = B.take 4 (B.drop 16 header)
      size = fromIntegral (B.foldr (\w acc -> acc * 256 + fromIntegral w) (0 :: Integer) lengthBytes)
  payload <- recvExactly s size
  return (runGetS (getMessage net) (header <> payload))

-- | A version message as a client's.
versionOf :: Int -> Version
versionOf port =
  Version
    { version = 70016,
      services = 0,
      timestamp = 1764806400,
      addrRecv = NetworkAddress 0 (host port),
      addrSend = NetworkAddress 0 (host 0),
      nonce = 7,
      userAgent = VarString "/haskoin-store-test/",
      startHeight = 0,
      relay = False
    }
  where
    host :: Int -> HostAddress
    host p =
      fromMaybe (error "no host") . sockToHostAddress $
        SockAddrInet (fromIntegral p) (tupleToHostAddress (127, 0, 0, 1))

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
