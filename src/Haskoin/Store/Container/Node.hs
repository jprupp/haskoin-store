-- |
-- Module      : Haskoin.Store.Container.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store's own node: a full Bitcoin Core or Bitcoin Cash Node in a
-- rootless Podman container that the store owns ("Haskoin.Store.Container"),
-- from the image that this store pins ("Haskoin.Store.Container.Image").
--
-- = The contract with the store
--
-- * __Its block files are the store's.__ The node's data directory is a
--   directory of the host, mounted in the container. The store reads
--   @blocks\/@ in it directly ('blocksDir'), and keeps no copy. The node
--   writes them @0600@ under @0700@, so it runs as the store's own user and
--   group inside the container (@--userns=keep-id@), and every file that it
--   writes belongs to the store's user on the host. The container's root is
--   an id of the user's subordinate range, which no process of the
--   container has, and the node can gain no privilege
--   ('Haskoin.Store.Container.securityOptions'). The node never prunes
--   (@-prune=0@).
-- * __Unix sockets in the run directory, and no port of the machine.__ The
--   run directory is made @0700@: only the store's user enters it. The
--   node publishes over ZeroMQ on @zmq.sock@ itself: Bitcoin Core takes the
--   address @unix:PATH@ (and reads @ipc:\/\/@ as a host and a port, and
--   does not start), Bitcoin Cash Node @ipc:\/\/PATH@. Neither serves
--   JSON-RPC on a Unix socket, so @socat@ in the container joins @rpc.sock@
--   to the RPC port on the container's 127.0.0.1.
-- * __Credentials made at each start.__ The store's RPC user has a password
--   of 32 random bytes, made at each start and kept in memory; the node is
--   given only its salted HMAC (@-rpcauth@), which is what @podman inspect@
--   and the node's log can show.
-- * __No wallet__ (@-disablewallet=1@): its RPC methods do not exist.
-- * __A normal node on the network, or one of the user's peers only.__
--   Its peer-to-peer port is published on the host by default
--   ('P2pPublished'), and it connects to the Internet as any node does.
--   Given peers ('P2pOnly'), it connects to them and to no other,
--   discovers nothing, accepts no connection, and Podman publishes no port
--   ('onlyPeers'). Its RPC is published on 127.0.0.1 only when
--   the caller gives credentials for it ('rpcPublished'), so that a user's
--   tools reach it as they would a node run on the machine. The node
--   itself takes RPC connections from the container's loopback only: the
--   published port is the entry point's, which joins it to the node
--   ('openRpcPort').
-- * __The configuration is the store's.__ The node reads no
--   @bitcoin.conf@ (@-conf=\/dev\/null@): what it runs with is what the
--   store gives it, and the caller's extra arguments, less those that would
--   break this contract ('checkNodeArguments').
--
-- = Ready, and stopped
--
-- The node is ready when it prints @init message: Done loading@: both
-- nodes print it right after the RPC leaves its warm-up (@init.cpp@,
-- @SetRPCWarmupFinished@), so it is an event, and the RPC answers from
-- then on. One call of @getblockchaininfo@ checks it; the answer -28 of
-- the warm-up there would contradict the order of the sources, and is an
-- error ('NodeNotAnswering') rather than a reason to try again later.
--
-- A clean stop is the RPC @stop@, then a wait for the container to exit,
-- with no bound: a node can take minutes to flush its cache, and what it
-- prints while it does goes to the log. If the RPC fails, closing the
-- owner connection sends the same @SIGTERM@ that a dying store does.
--
-- = The version of the directory
--
-- The data directory holds a version file ('versionFile'): the node and
-- the version that last ran on it. A store whose pinned node is older than
-- the directory's refuses it ('NodeDirectoryNewer'): a node's databases
-- are upgraded on the way up and not down. The other node's directory is
-- refused too, and so is a directory that has files and no version file.
module Haskoin.Store.Container.Node
  ( -- * Chains
    Chain (..),
    chainOf,

    -- * Configuration
    NodeConfig (..),
    P2p (..),
    Peer (..),
    parsePeer,
    peerArgument,
    onlyPeers,
    RpcCredentials (..),
    RpcPublished (..),
    openRpcPort,
    checkNodeArguments,
    zmqTopics,

    -- * The node
    Node (..),
    startNode,
    stopNode,
    withNode,
    nodeExited,

    -- * JSON-RPC
    RpcFailure (..),
    nodeRpc,
    rpcCall,
    rpcAuth,

    -- * The version file
    versionFile,
    checkVersionFile,
  )
where

import Control.Concurrent.Async (Async)
import Control.Exception (SomeException, try)
import Control.Monad (unless)
import Data.Aeson (Result (..), Value (..), eitherDecode, encode, fromJSON, object, (.=))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as B
import Data.ByteString.Short (fromShort)
import Data.Char (isAlphaNum, isAscii, isControl, isDigit, isHexDigit, isSpace)
import Data.List (isPrefixOf)
import Data.List.NonEmpty (NonEmpty, toList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.Encoding.Error qualified as T
import Haskoin.Crypto.Hash (hmac256)
import Haskoin.Network (Network (..))
import Haskoin.Store.Container
  ( ContainerError (..),
    Launch (..),
    Lock,
    Podman,
    Running (..),
    absoluteDirectory,
    awaitExit,
    checkPodman,
    checkSocketPath,
    containerName,
    label,
    launch,
    lockDirectory,
    release,
    removeStale,
    unlockDirectory,
  )
import Haskoin.Store.Container.Image
  ( NodeKind (..),
    Release (..),
    ensureImage,
    nodeDaemon,
    nodeKindName,
    nodeRecipe,
    parseVersion,
    releaseOf,
    showVersion,
  )
import Haskoin.Store.Exception (bracket, onException)
import Haskoin.Util (encodeHex)
import Network.HTTP.Client
  ( Manager,
    RequestBody (..),
    applyBasicAuth,
    defaultManagerSettings,
    httpLbs,
    managerRawConnection,
    method,
    newManager,
    parseRequest,
    requestBody,
    requestHeaders,
    responseBody,
    responseStatus,
  )
import Network.HTTP.Client.Internal (makeConnection)
import Network.HTTP.Types (statusCode)
import Network.Socket (Family (..), SockAddr (..), SocketType (..), close, connect, defaultProtocol, socket)
import Network.Socket.ByteString (recv, sendAll)
import System.Directory (doesFileExist, listDirectory)
import System.Exit (ExitCode)
import System.FilePath ((</>))
import System.IO (IOMode (..), withBinaryFile)
import System.Posix.Files (setFileMode)

-- | A chain that a node of the store runs, and how that node is told so.
data Chain = Chain
  { -- | the node software
    kind :: !NodeKind,
    -- | the name of the network in haskoin-core: @btc@, @bchreg@
    network :: !String,
    -- | the arguments that select the chain
    flags :: ![String],
    -- | the folder of the chain in the data directory: empty for the main
    -- chain (@chainparamsbase.cpp@ of each node)
    folder :: !FilePath,
    -- | the node's default RPC port for the chain
    rpcPort :: !Int,
    -- | the node's default peer-to-peer port for the chain
    p2pPort :: !Int
  }
  deriving (Eq, Show)

-- | The chain of a network of haskoin-core, or 'UnknownNetwork'. The
-- folders and the RPC ports are those of @CreateBaseChainParams@ of each
-- node, the peer-to-peer ports those of the network.
chainOf :: Network -> Either ContainerError Chain
chainOf net = case net.name of
  "btc" -> Right (chain BitcoinCore [] "" 8332)
  "btctest" -> Right (chain BitcoinCore ["-testnet"] "testnet3" 18332)
  "btctest4" -> Right (chain BitcoinCore ["-testnet4"] "testnet4" 48332)
  "btcreg" -> Right (chain BitcoinCore ["-regtest"] "regtest" 18443)
  "bch" -> Right (chain BitcoinCashNode [] "" 8332)
  "bchtest3" -> Right (chain BitcoinCashNode ["-testnet"] "testnet3" 18332)
  "bchtest4" -> Right (chain BitcoinCashNode ["-testnet4"] "testnet4" 28332)
  "bchreg" -> Right (chain BitcoinCashNode ["-regtest"] "regtest" 18443)
  other -> Left (UnknownNetwork other)
  where
    chain kind flags folder rpcPort =
      Chain {kind, network = net.name, flags, folder, rpcPort, p2pPort = net.defaultPort}

-- | Where the node's peer-to-peer port goes.
data P2p
  = -- | published on this address and port of the host, as @0.0.0.0@ and
    -- @8333@: the default of a node on the network
    P2pPublished !String !Int
  | -- | not published: the node still connects out to its peers
    P2pUnpublished
  | -- | connected to these peers only, with no discovery and no inbound
    -- connection, and no port published ('onlyPeers'): a node that serves
    -- the store from the user's own nodes, and from no stranger
    P2pOnly !(NonEmpty Peer)
  deriving (Eq, Show)

-- | A peer that the node connects to, and to no other ('P2pOnly').
data Peer = Peer
  { -- | a name, an IPv4 address, or an IPv6 address without its brackets
    host :: !Text,
    -- | the port, or the chain's default port, as the node takes it
    port :: !(Maybe Int)
  }
  deriving (Eq, Show)

-- | Read a peer as the user gives it: @HOST@, @HOST:PORT@, @[IPV6]@,
-- @[IPV6]:PORT@, or an IPv6 address alone. These are the forms that both
-- nodes take apart in the same way (@SplitHostPort@ of
-- @util\/strencodings.cpp@, Bitcoin Core 32.1 and Bitcoin Cash Node
-- 29.2.0): a colon that follows @]@, or the only colon, starts the port,
-- and an address with several colons and no brackets is an IPv6 address
-- with no port.
--
-- Neither node refuses a malformed @-connect@: a port that is not a number
-- from 1 to 65535 stays in the host's name, whose lookup then fails, and
-- the node tries it again forever, alone, with no peer. So this refuses,
-- before the node starts, what the nodes would take wrong:
--
-- * a port that is not a number from 1 to 65535, or nothing after a colon;
-- * an IPv6 address that is not one, in brackets or alone, and an IPv4
--   address that is not four numbers from 0 to 255;
-- * a name with a character that no host name has;
-- * an address of the loopback (@localhost@, @127.0.0.0\/8@, @::1@) or no
--   address at all (@0.0.0.0@, @::@): in the node's container the
--   loopback is the node itself. The host of the machine is
--   @host.containers.internal@ there;
-- * a Tor or I2P address (@.onion@, @.i2p@): the node has no proxy to
--   reach it.
parsePeer :: Text -> Either ContainerError Peer
parsePeer given
  | T.null given = refuse "it is empty"
  | T.any (\c -> isSpace c || isControl c) given = refuse "it holds a space or a control character"
  | Just rest <- T.stripPrefix "[" given = case T.breakOn "]" rest of
      (inner, after)
        | T.null after -> refuse "its [ has no ]"
        | not (ipv6 inner) -> refuse "what is in brackets is not an IPv6 address"
        | otherwise -> case T.drop 1 after of
            "" -> peer inner Nothing
            more
              | Just p <- T.stripPrefix ":" more -> port' p >>= peer inner . Just
              | otherwise -> refuse "only :PORT may follow ]"
  | otherwise = case T.splitOn ":" given of
      [h] -> named h >> peer h Nothing
      [h, p] -> named h >> port' p >>= peer h . Just
      _
        | ipv6 given -> peer given Nothing
        | otherwise ->
            refuse "it has several colons and is not an IPv6 address; an IPv6 address with a port is [IPV6]:PORT"
  where
    refuse :: Text -> Either ContainerError a
    refuse why = Left (MalformedPeer given why)
    peer h p
      | loopback h = refuse "in the node's container this is the node itself: the host is host.containers.internal"
      | h `elem` ["0.0.0.0", "::"] = refuse "it is no address"
      | any (`T.isSuffixOf` T.toLower h) [".onion", ".i2p"] = refuse "the node has no Tor or I2P proxy to reach it"
      | otherwise = Right Peer {host = h, port = p}
    port' p
      | T.null p = refuse "nothing follows its colon"
      | T.all isDigit p, T.length p <= 5, n <- read (T.unpack p) :: Int, n >= 1, n <= 65535 = Right n
      | otherwise = refuse "its port is not a number from 1 to 65535"
    named h
      | T.null h = refuse "it has no host"
      | T.all (\c -> isDigit c || c == '.') h = if ipv4 h then Right () else refuse "it is not an IPv4 address"
      | T.length h > 253 = refuse "its name is longer than 253 characters"
      | all dnsLabel (T.splitOn "." h) = Right ()
      | otherwise = refuse "it is not a host name: letters, digits and hyphens between dots"
    dnsLabel l =
      not (T.null l)
        && T.length l <= 63
        && T.all (\c -> isAscii c && (isAlphaNum c || c == '-')) l
        && T.head l /= '-'
        && T.last l /= '-'
    loopback h =
      T.toLower h == "localhost"
        || ".localhost" `T.isSuffixOf` T.toLower h
        || (ipv4 h && T.isPrefixOf "127." h)
        || T.toLower h `elem` ["::1", "0:0:0:0:0:0:0:1"]

-- | Whether a text is an IPv4 address: four numbers from 0 to 255.
ipv4 :: Text -> Bool
ipv4 t = case T.splitOn "." t of
  parts@[_, _, _, _] -> all byte parts
  _ -> False
  where
    byte p = not (T.null p) && T.length p <= 3 && T.all isDigit p && (read (T.unpack p) :: Int) <= 255

-- | Whether a text is an IPv6 address in its text form: eight groups of
-- one to four hexadecimal digits, or fewer around one @::@, the last two
-- groups possibly an IPv4 address. No zone (@%eth0@).
ipv6 :: Text -> Bool
ipv6 t = case T.splitOn "::" t of
  [whole] -> fits (groups whole) (== 8)
  [left, right] -> fits (groups left <> groups right) (<= 7)
  _ -> False
  where
    groups g = if T.null g then [] else T.splitOn ":" g
    fits gs size = case reverse gs of
      [] -> size 0
      lastOne : others
        | ipv4 lastOne -> all hex others && size (length others + 2)
        | otherwise -> all hex gs && size (length gs)
    hex g = not (T.null g) && T.length g <= 4 && T.all isHexDigit g

-- | The value of @-connect@ for a peer: an IPv6 address in brackets, and
-- the port after a colon when there is one.
peerArgument :: Peer -> String
peerArgument p = T.unpack (bracketed <> maybe "" ((":" <>) . T.pack . show) p.port)
  where
    bracketed = if T.any (== ':') p.host then "[" <> p.host <> "]" else p.host

-- | The arguments of a node that connects to its peers and to no other,
-- discovers no address and accepts no connection: each peer as
-- @-connect@, and every option that would discover or accept set off,
-- not left to the node's defaults. Each is what @-connect@ already
-- implies in the node, set explicitly so that it cannot depend on the
-- order of what the node derives; 'checkNodeArguments' refuses each of
-- them from the caller.
--
-- Bitcoin Core 32.1:
--
-- * @-connect@ makes the node connect to those addresses only:
--   @m_use_addrman_outgoing = false@ (@init.cpp@, @AppInitMain@, at
--   @const auto connect = args.GetArgs("-connect")@), so
--   @ThreadOpenConnections@ (@net.cpp@) runs its loop over them and never
--   reaches the address manager, its feelers or the fixed seeds;
-- * @-dnsseed=0@ and @-listen=0@: what @-connect@ soft-sets
--   (@init.cpp@, @InitParameterInteraction@, "when only connecting to
--   trusted nodes, do not seed via DNS, or listen by default"); with
--   @-dnsseed=0@ the node starts no DNS seed thread and prints
--   @DNS seeding disabled@ (@net.cpp@, @CConnman::Start@);
-- * @-natpmp=0@, @-discover=0@, @-listenonion=0@ and
--   @-i2pacceptincoming=0@: what @-listen=0@ soft-sets there in turn (no
--   port mapping, no discovery of its own addresses, no Tor onion service,
--   no inbound I2P);
-- * @-fixedseeds=0@: the fixed seeds are read only in the address
--   manager's loop, which @-connect@ already skips.
--
-- Bitcoin Cash Node 29.2.0: the same @-connect@, @-dnsseed=0@ and
-- @-listen=0@ (@init.cpp@, @InitParameterInteraction@, "when only
-- connecting to trusted nodes"; @AppInitMain@,
-- @connOptions.m_use_addrman_outgoing = !gArgs.IsArgSet("-connect")@),
-- and what @-listen=0@ soft-sets: @-upnp=0@, @-natpmp=0@, @-discover=0@,
-- @-listenonion=0@. It has no @-fixedseeds@ and no I2P; both of its
-- port mappers are accepted as options even when it is built without
-- them.
--
-- Addresses that the peers send are still kept in @peers.dat@, and never
-- dialled. With @-listen=0@ the node binds no peer-to-peer port, so
-- Podman publishes none ('P2pOnly').
onlyPeers :: NodeKind -> NonEmpty Peer -> [String]
onlyPeers kind ps = ["-connect=" <> peerArgument p | p <- toList ps] <> off kind
  where
    off BitcoinCore =
      [ "-listen=0",
        "-dnsseed=0",
        "-fixedseeds=0",
        "-discover=0",
        "-natpmp=0",
        "-listenonion=0",
        "-i2pacceptincoming=0"
      ]
    off BitcoinCashNode =
      ["-listen=0", "-dnsseed=0", "-discover=0", "-upnp=0", "-natpmp=0", "-listenonion=0"]


-- | A user and a password of the node's RPC. 'Show' hides the password.
data RpcCredentials = RpcCredentials
  { user :: !Text,
    password :: !Text
  }
  deriving (Eq)

instance Show RpcCredentials where
  show c = "RpcCredentials " <> show c.user <> " <hidden>"

-- | The node's RPC published on 127.0.0.1 of the host, for the user's own
-- tools, with the user's credentials (the store reads them from
-- @NODE_RPC_USER@ and @NODE_RPC_PASSWORD@).
data RpcPublished = RpcPublished
  { -- | the port of the host
    port :: !Int,
    credentials :: !RpcCredentials
  }
  deriving (Eq, Show)

-- | The port of the container that Podman publishes for a published RPC,
-- on every address of the container: the entry point's @socat@ joins it to
-- the node's RPC on the container's 127.0.0.1, so that the node takes
-- connections from its loopback only (@-rpcallowip=127.0.0.1@), published
-- or not. It is none of the ports of the chains of 'chainOf'.
--
-- The alternative, the node on @0.0.0.0@ with an allowed range, needs the
-- address that Podman's forwarder connects from, which depends on the
-- network program and the machine: with pasta, the default of Podman 5
-- and later, a connection to the published port on the host's 127.0.0.1
-- reaches the container from the host's own address on its network
-- (192.168.1.47 on the machine where this was measured), which pasta
-- copies into the container.
openRpcPort :: Int
openRpcPort = 9332

-- | How to run the node.
data NodeConfig = NodeConfig
  { podman :: !Podman,
    chain :: !Chain,
    -- | the node's data directory on the host, made if missing
    dataDir :: !FilePath,
    -- | the run directory, shared with Valkey: sockets and locks
    runDir :: !FilePath,
    -- | where the store may build an image (a folder for its context)
    workDir :: !FilePath,
    p2p :: !P2p,
    -- | the RPC on 127.0.0.1, or not
    rpcPublished :: !(Maybe RpcPublished),
    -- | more arguments of the node, checked by 'checkNodeArguments'
    extraArgs :: ![String],
    -- | where each line goes that the build of the image, the container
    -- and this module print
    log :: !(Text -> IO ())
  }

-- | A node that runs.
data Node = Node
  { chain :: !Chain,
    release :: !Release,
    running :: !Running,
    lock :: !Lock,
    -- | the Unix socket of its JSON-RPC
    rpcSocket :: !FilePath,
    -- | the credentials of the store on it, made at this start
    credentials :: !RpcCredentials,
    -- | an HTTP client whose connections go to 'rpcSocket'
    manager :: !Manager,
    -- | the Unix socket where it publishes over ZeroMQ
    zmqSocket :: !FilePath,
    -- | that socket as a ZeroMQ subscriber names it: @ipc:\/\/PATH@
    zmqAddress :: !String,
    -- | the folder of its block and undo files, on the host
    blocksDir :: !FilePath,
    -- | its data directory, on the host
    dataDir :: !FilePath
  }

-- | The exit of the node's container, with the exit code of the node: an
-- event to wait on.
nodeExited :: Node -> Async ExitCode
nodeExited n = n.running.exited

-- | The ZeroMQ topics that the node publishes on its socket. Bitcoin Cash
-- Node has no @sequence@ (@zmqnotificationinterface.cpp@), and has
-- @hashds@, the transaction of each double-spend proof that it takes,
-- which the mirror of its mempool reads the proofs at
-- ("Haskoin.Store.Mirror.Run").
zmqTopics :: NodeKind -> [String]
zmqTopics BitcoinCore = ["hashblock", "hashtx", "sequence"]
zmqTopics BitcoinCashNode = ["hashblock", "hashtx", "hashds"]

-- | Refuse the extra arguments that would break the contract of the module
-- header: pruning, any wallet, and what the store sets itself (the chain,
-- the directories, the configuration file, the RPC and its credentials,
-- ZeroMQ, the ports, the peers and what finds or accepts them). An
-- argument is named as the node reads it: with one dash or two, with @no@
-- before its name to negate it, and with a value after @=@ or none.
checkNodeArguments :: [String] -> Either ContainerError ()
checkNodeArguments = mapM_ check
  where
    check arg = case stripDashes arg of
      Nothing -> Left (RefusedNodeArgument arg "not an option: it starts with no dash")
      Just body -> do
        let name = takeWhile (/= '=') body
            base' = if "no" `isPrefixOf` name && not (owned name) then drop 2 name else name
        refuse arg base'
    refuse arg n
      | n == "prune" = Left (RefusedNodeArgument arg "the store reads every block file; the node never prunes")
      | "wallet" `isPrefixOf` n || n == "disablewallet" =
          Left (RefusedNodeArgument arg "the node runs with no wallet")
      | owned n = Left (RefusedNodeArgument arg "the store sets it itself")
      | otherwise = Right ()
    stripDashes ('-' : '-' : rest) = Just rest
    stripDashes ('-' : rest) = Just rest
    stripDashes _ = Nothing
    owned n = n `elem` ownedNames || "zmqpub" `isPrefixOf` n || "rpc" `isPrefixOf` n
    ownedNames =
      [ "datadir",
        "blocksdir",
        "conf",
        "includeconf",
        "chain",
        "regtest",
        "testnet",
        "testnet4",
        "signet",
        "server",
        "daemon",
        "printtoconsole",
        "port",
        "bind",
        "reindex",
        "reindex-chainstate",
        "coinstatsindex",
        -- the peers, and what would find or accept others ('onlyPeers')
        "connect",
        "addnode",
        "seednode",
        "listen",
        "dnsseed",
        "fixedseeds",
        "discover",
        "natpmp",
        "upnp",
        "listenonion",
        "i2pacceptincoming",
        "whitebind"
      ]

-- | The @-rpcauth@ value of a user and a password with a salt, as
-- @share\/rpcauth\/rpcauth.py@ of Bitcoin Core makes it: the HMAC-SHA256
-- of the password keyed with the salt's text, in hexadecimal.
rpcAuth :: Text -> Text -> Text -> String
rpcAuth user salt password =
  T.unpack (user <> ":" <> salt <> "$" <> encodeHex (fromShort mac.get))
  where
    mac = hmac256 (T.encodeUtf8 salt) (T.encodeUtf8 password)

-- | Bytes from the kernel's generator, in hexadecimal.
randomHex :: Int -> IO Text
randomHex n = withBinaryFile "/dev/urandom" ReadMode $ \h -> do
  bytes <- B.hGet h n
  unless (B.length bytes == n) (ioError (userError "/dev/urandom gave too few bytes"))
  return (encodeHex bytes)

-- | The version file of a data directory.
versionFile :: FilePath -> FilePath
versionFile dir = dir </> "haskoin-store-node.version"

-- | Check the version file of a data directory against a release, as the
-- module header says, and write the release's version in it.
checkVersionFile :: FilePath -> Release -> IO (Either ContainerError ())
checkVersionFile dir r = do
  let path = versionFile dir
      pinned = showVersion r.version
  exists <- doesFileExist path
  verdict <-
    if exists
      then do
        t <- T.strip . T.decodeUtf8With T.lenientDecode <$> B.readFile path
        return $ case T.words t of
          [k, v]
            | k /= nodeKindName r.kind -> Left (NodeDirectoryOtherKind dir t)
            | Just found <- parseVersion v ->
                if found > r.version then Left (NodeDirectoryNewer dir v pinned) else Right ()
          _ -> Left (VersionFileUnreadable path t)
      else do
        others <- listDirectory dir
        return (if null others then Right () else Left (NodeDirectoryUnversioned dir))
  case verdict of
    Left e -> return (Left e)
    Right () -> do
      B.writeFile path (T.encodeUtf8 (nodeKindName r.kind <> " " <> pinned <> "\n"))
      return (Right ())

-- | Where the data directory is in the container.
dataInside :: FilePath
dataInside = "/data"

-- | Start the node: check Podman ('checkPodman') before anything else, so
-- that a store that runs no node of its own never needs Podman, then check
-- the arguments, take the lock of the run
-- directory, check the version file, build the image if Podman does not
-- have it, remove a stale container of the directory, start the container
-- and wait until the node is ready. Every failure is a 'ContainerError',
-- and leaves no container or lock behind.
startNode :: NodeConfig -> IO (Either ContainerError Node)
startNode cfg =
  -- Podman is checked first, and only on the way to a container
  checkPodman cfg.podman >>= \case
    Left e -> return (Left e)
    Right _ -> startNodeChecked cfg

-- | 'startNode' once Podman is checked.
startNodeChecked :: NodeConfig -> IO (Either ContainerError Node)
startNodeChecked cfg = do
  dataDir <- absoluteDirectory cfg.dataDir
  runDir <- absoluteDirectory cfg.runDir
  -- only the store's user enters the run directory
  setFileMode runDir 0o700
  let r = releaseOf cfg.chain.kind
      rpcSocket = runDir </> "rpc.sock"
      zmqSocket = runDir </> "zmq.sock"
  sockets <- mapM checkSocketPath [rpcSocket, zmqSocket, runDir </> "node-owner.sock"]
  case sequence_ sockets >> checkNodeArguments cfg.extraArgs of
    Left e -> return (Left e)
    Right () ->
      lockDirectory runDir "node" >>= \case
        Left e -> return (Left e)
        Right lock -> do
          result <- start dataDir runDir r rpcSocket zmqSocket lock `onException` unlockDirectory lock
          either (const (unlockDirectory lock)) (const (return ())) result
          return result
  where
    start dataDir runDir r rpcSocket zmqSocket lock =
      checkVersionFile dataDir r `andThen` \() ->
        ensureImage cfg.podman cfg.workDir cfg.log (nodeRecipe r) `andThen` \image ->
          removeStale cfg.podman (label dataDir) cfg.log `andThen` \() -> do
            salt <- randomHex 16
            password <- randomHex 32
            let credentials = RpcCredentials {user = "haskoin-store", password}
                published = cfg.rpcPublished
                zmqInside = "/run/haskoin/zmq.sock"
                zmqArg = case cfg.chain.kind of
                  BitcoinCore -> "unix:" <> zmqInside
                  BitcoinCashNode -> "ipc://" <> zmqInside
                rpcAuths =
                  rpcAuth credentials.user salt password
                    : [rpcAuth p.credentials.user salt p.credentials.password | Just p <- [published]]
                -- the RPC takes connections from the container's
                -- loopback only: those of the entry point's socat, for
                -- the socket and for the published port (openRpcPort)
                relay = case published of
                  Nothing -> show cfg.chain.rpcPort
                  Just _ -> show cfg.chain.rpcPort <> ":" <> show openRpcPort
                nodeArgs =
                  [ "-datadir=" <> dataInside,
                    "-conf=/dev/null",
                    "-server=1",
                    "-printtoconsole=1",
                    "-disablewallet=1",
                    "-prune=0",
                    -- the count of the coins at a height of the past, which
                    -- the bootstrap of an empty store checks its own against
                    -- ("Haskoin.Store.Prepare")
                    "-coinstatsindex=1",
                    "-rpcport=" <> show cfg.chain.rpcPort,
                    "-rpcbind=127.0.0.1",
                    "-rpcallowip=127.0.0.1"
                  ]
                    <> cfg.chain.flags
                    <> case cfg.p2p of
                      P2pOnly ps -> onlyPeers cfg.chain.kind ps
                      _ -> ["-listen=1", "-port=" <> show cfg.chain.p2pPort]
                    <> ["-rpcauth=" <> a | a <- rpcAuths]
                    <> ["-zmqpub" <> t <> "=" <> zmqArg | t <- zmqTopics cfg.chain.kind]
                    <> cfg.extraArgs
                options =
                  ["--volume", dataDir <> ":" <> dataInside]
                    <> case cfg.p2p of
                      P2pPublished host port ->
                        ["--publish", host <> ":" <> show port <> ":" <> show cfg.chain.p2pPort]
                      P2pUnpublished -> []
                      P2pOnly _ -> []
                    <> case published of
                      Just p -> ["--publish", "127.0.0.1:" <> show p.port <> ":" <> show openRpcPort]
                      Nothing -> []
                name = containerName "node" dataDir
            launched <-
              launch
                Launch
                  { podman = cfg.podman,
                    name,
                    labelled = label dataDir,
                    runDir,
                    owner = "node-owner.sock",
                    -- the store's user and group inside: its files are the
                    -- store's on the host
                    identity = ["--userns=keep-id"],
                    options,
                    image,
                    command = relay : nodeDaemon : nodeArgs,
                    ready = ("init message: Done loading" `T.isSuffixOf`),
                    log = cfg.log
                  }
            case launched of
              Left e -> return (Left e)
              Right running -> do
                manager <- unixManager rpcSocket
                let node =
                      Node
                        { chain = cfg.chain,
                          release = r,
                          running,
                          lock,
                          rpcSocket,
                          credentials,
                          manager,
                          zmqSocket,
                          zmqAddress = "ipc://" <> zmqSocket,
                          blocksDir = dataDir </> cfg.chain.folder </> "blocks",
                          dataDir
                        }
                nodeRpc node "getblockchaininfo" [] >>= \case
                  Right _ -> return (Right node)
                  Left failure -> do
                    release running
                    _ <- awaitExit running
                    return (Left (NodeNotAnswering (T.pack (show failure))))
    andThen act k = act >>= either (return . Left) k

-- | Stop the node cleanly: the RPC @stop@, then a wait with no bound for
-- the container to exit, while the node's log says how its flush goes. If
-- the RPC fails, the owner connection is closed, which sends the node the
-- same @SIGTERM@; the failure goes to the log. Gives the node's exit
-- code, and lets the lock of the run directory go.
stopNode :: (Text -> IO ()) -> Node -> IO ExitCode
stopNode logIt n = do
  nodeRpc n "stop" [] >>= \case
    Right _ -> return ()
    Left failure -> do
      logIt ("the RPC stop failed (" <> T.pack (show failure) <> "): stopping the node with SIGTERM")
      release n.running
  code <- awaitExit n.running
  unlockDirectory n.lock
  return code

-- | Run an action with the node, and stop it cleanly however the action
-- ends ('stopNode').
withNode :: NodeConfig -> (Node -> IO a) -> IO (Either ContainerError a)
withNode cfg act =
  bracket (startNode cfg) (either (const (return ())) (\n -> () <$ stopNode cfg.log n)) $ \case
    Left e -> return (Left e)
    Right n -> Right <$> act n

-- | Why a JSON-RPC call gave no result.
data RpcFailure
  = -- | the node answered with this error code and message; -28 is its
    -- warm-up, -32601 a method that does not exist
    RpcError !Int !Text
  | -- | the connection failed
    RpcUnreachable !Text
  | -- | the answer was not JSON-RPC: the HTTP status and the body
    RpcBadAnswer !Int !Text
  deriving (Eq, Show)

-- | Call a method of the node through its Unix socket, with the store's
-- credentials.
nodeRpc :: Node -> Text -> [Value] -> IO (Either RpcFailure Value)
nodeRpc n = rpcCall n.manager "http://localhost/" n.credentials

-- | Call a method of a node at a URL, through an HTTP client, with
-- credentials.
rpcCall :: Manager -> String -> RpcCredentials -> Text -> [Value] -> IO (Either RpcFailure Value)
rpcCall manager url creds m params = do
  req0 <- parseRequest url
  let body =
        object
          [ "jsonrpc" .= ("1.0" :: Text),
            "id" .= ("haskoin-store" :: Text),
            "method" .= m,
            "params" .= params
          ]
      req =
        applyBasicAuth (T.encodeUtf8 creds.user) (T.encodeUtf8 creds.password) $
          req0
            { method = "POST",
              requestBody = RequestBodyLBS (encode body),
              requestHeaders = [("Content-Type", "application/json")]
            }
  try (httpLbs req manager) >>= \case
    Left (e :: SomeException) -> return (Left (RpcUnreachable (T.pack (show e))))
    Right res -> do
      let status = statusCode (responseStatus res)
          raw = responseBody res
          bad = Left (RpcBadAnswer status (T.strip (T.decodeUtf8With T.lenientDecode (B.toStrict raw))))
      return $ case eitherDecode raw of
        Right (Object o) -> case (KeyMap.lookup "error" o, KeyMap.lookup "result" o) of
          (Just (Object e), _) -> case (KeyMap.lookup "code" e, KeyMap.lookup "message" e) of
            (Just c, Just (String msg)) | Success code <- fromJSON c -> Left (RpcError code msg)
            _ -> bad
          (_, Just v) | status == 200 -> Right v
          _ -> bad
        _ -> bad

-- | An HTTP client whose every connection goes to a Unix socket, whatever
-- the host of the URL.
unixManager :: FilePath -> IO Manager
unixManager path =
  newManager
    defaultManagerSettings
      { managerRawConnection = return $ \_ _ _ -> do
          s <- socket AF_UNIX Stream defaultProtocol
          connect s (SockAddrUnix path) `onException` close s
          makeConnection (recv s 65536) (sendAll s) (close s)
      }
