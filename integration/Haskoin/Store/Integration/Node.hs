-- |
-- Module      : Haskoin.Store.Integration.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Regtest nodes for the integration tests: Bitcoin Core for Bitcoin and
-- Bitcoin Cash Node for Bitcoin Cash, each in a container, driven through
-- JSON-RPC.
--
-- A regtest node gives the tests a chain they fully control: they mine blocks
-- on demand, send transactions from the wallet of the node, and sign
-- transactions that spend from the keys of the test xpubs. The store under
-- test follows the node by its RPC, its ZeroMQ messages and its block
-- files, as it follows a node in production.
--
-- The node runs in a container of podman-test ("Test.Podman"), whose bridge
-- joins its RPC port to a Unix socket of its pod: the tests and the store
-- call the RPC through it, with the client of haskoin-core
-- ("Haskoin.Bitcoind.Rpc"). Neither node listens on a socket itself for
-- its RPC. No node of the tests takes part in the peer-to-peer network
-- ('quietNetwork').
--
-- Only RPC calls that both nodes have are used. Bitcoin Cash Node has no
-- @generateblock@, so the reorganisation test is built on coinbase maturity
-- instead (see "Haskoin.Store.IntegrationSpec").
module Haskoin.Store.Integration.Node
  ( NodeKind (..),
    Node (..),
    nodeContainer,
    nodeContainerAt,
    nodeFlags,
    quietNetwork,
    nodePod,
    nodeOf,
    nodeAt,
    rpcSocketOf,
    followOf,
    followReading,
    followHearing,
    zmqOf,
    freezeNode,
    thawNode,
    nodeNetwork,
    RpcError (..),
    rpc,
    waitRpc,
    ensureWallet,
    field,
    textField,
    checkOf,
    checkData,
    btc,
    sats,
    getNewAddress,
    generateTo,
    sendTo,
    sendMany,
    getRawTx,
    bestBlockHash,
    rawMempool,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (Exception, throwIO)
import Control.Monad (void)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin (Network, bchRegTest, btcRegTest)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Endpoint qualified as Bitcoind
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), call, describeRpcError, password, rawMethod)
import Haskoin.Bitcoind.Rpc qualified as Rpc
import Haskoin.Bitcoind.Zmq (Topic (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Integration.Image (bchnImage, coreImage)
import Haskoin.Store.Integration.Wait (pollWithin)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Manager.Config qualified as Follow
import Haskoin.Store.Node.Rpc (followMethods)
import System.FilePath (takeDirectory, (</>))
import Test.Podman
  ( Address (..),
    ContainerSpec (..),
    Endpoint (..),
    Pod,
    PodSpec (..),
    Readiness (..),
    address,
    container,
    containerName,
    pod,
    socketFolder,
    socketInside,
  )
import Test.Podman.Command (podman)

-- | Which node software.
data NodeKind = BitcoinCore | BitcoinCashNode
  deriving (Eq, Show)

-- | A node and how to reach it.
data Node = Node
  { kind :: !NodeKind,
    -- | URL of the JSON-RPC interface, with the user and password of the
    -- store ('storeAccess'); its host is not used, since every request
    -- goes through 'rpcEndpoint'
    url :: !String,
    -- | where the JSON-RPC interface listens: a Unix socket (the bridge of
    -- a container) or a port of the loopback interface (a plain process)
    rpcEndpoint :: !Bitcoind.Endpoint,
    -- | the RPC of the node as the store reaches it: 'url' and 'rpcEndpoint'
    rpcConfig :: !RpcConfig,
    -- | where the node publishes what it takes over ZeroMQ, as the
    -- address that a subscriber is given: @ipc:\/\/PATH@
    zmq :: !String,
    -- | that socket's path
    zmqSocket :: !FilePath,
    -- | the node's blocks folder, as this machine sees it: the data
    -- directory of the node is in the folder of its pod, which the tests
    -- read, so that a store reads the node's block files where they are,
    -- as it does in production
    blocks :: !FilePath
  }

-- | The node of a pod that runs 'nodeContainer'.
nodeOf :: NodeKind -> Pod -> IO Node
nodeOf = nodeAt 0

-- | Node number @i@ of a pod that runs 'nodeContainerAt' for it.
nodeAt :: Int -> NodeKind -> Pod -> IO Node
nodeAt i kind p = do
  rpcSocket <- socketOf ("rpc" <> suffix i)
  zmqSocket <- socketOf ("zmq" <> suffix i)
  return
    Node
      { kind,
        url = "http://store:store@localhost/",
        rpcEndpoint = UnixEndpoint rpcSocket,
        rpcConfig =
          RpcConfig
            { endpoint = UnixEndpoint rpcSocket,
              credentials = UserPassword "store" (password "store")
            },
        zmq = "ipc://" <> zmqSocket,
        zmqSocket,
        blocks = takeDirectory rpcSocket </> dataFolder i </> "regtest" </> "blocks"
      }
  where
    socketOf e = case address p e of
      UnixSocket path -> return path
      a -> fail ("The endpoint " <> e <> " of the node is not a socket: " <> show a)

-- | The Unix socket of the RPC of a node of a container, for the tests
-- that put something between the store and the node. A node that is a
-- plain process listens on a port: asking it is an error.
rpcSocketOf :: Node -> FilePath
rpcSocketOf n = case n.rpcEndpoint of
  UnixEndpoint path -> path
  e -> error ("The RPC of this node is not on a Unix socket: " <> show e)

-- | The node as a store follows it ('Haskoin.Store.FollowNode'): its RPC,
-- its socket of ZeroMQ given, so that the store asks the node nothing of
-- where it publishes, and its blocks folder.
followOf :: Node -> FollowNode
followOf n =
  FollowNode
    { rpc = n.rpcConfig,
      zmq = Just (zmqOf n),
      configFile = Nothing,
      blocks = Just n.blocks
    }

-- | 'followOf', with the node's block files read in another folder.
followReading :: FilePath -> Node -> FollowNode
followReading folder n = setBlocks (followOf n)
  where
    setBlocks :: FollowNode -> FollowNode
    setBlocks f = f {Follow.blocks = Just folder}

-- | 'followOf', with its topics heard at other addresses.
followHearing :: NonEmpty (Bitcoind.Endpoint, [Topic]) -> Node -> FollowNode
followHearing addresses n = setZmq (followOf n)
  where
    setZmq :: FollowNode -> FollowNode
    setZmq f = f {Follow.zmq = Just addresses}

-- | Where a node of the tests publishes, with every topic that a store
-- hears of it ('Haskoin.Store.Node.Topics.neededTopics' and
-- 'Haskoin.Store.Node.Topics.wantedTopics'): the node publishes all of
-- its own at its one socket.
zmqOf :: Node -> NonEmpty (Bitcoind.Endpoint, [Topic])
zmqOf n = (UnixEndpoint n.zmqSocket, topics) :| []
  where
    topics = case n.kind of
      BitcoinCore -> [HashBlock, Sequence]
      BitcoinCashNode -> [HashBlock, HashTx, HashDs]

-- | Stop node number @i@ of a pod in its tracks, with @SIGSTOP@ sent from
-- outside its container: the node is the first process of the container,
-- which takes no signal sent from inside. Its connections stay open and it
-- answers nothing on them, as a peer that hangs does, and its RPC answers
-- nothing either until 'thawNode'.
freezeNode :: Pod -> Int -> NodeKind -> IO ()
freezeNode p i kind = signalNode p i kind "STOP"

-- | Let node number @i@ go on after 'freezeNode'.
thawNode :: Pod -> Int -> NodeKind -> IO ()
thawNode p i kind = signalNode p i kind "CONT"

signalNode :: Pod -> Int -> NodeKind -> String -> IO ()
signalNode p i kind sig =
  void $ podman ["kill", "--signal", sig, containerName p (nodeContainerAt i kind).name]

-- | What sets the names of node number @i@ apart: nothing for the first, so
-- that the names of a pod of one node stay as they were.
suffix :: Int -> String
suffix 0 = ""
suffix i = show i

-- | Network constants of the regtest chain of a node.
nodeNetwork :: NodeKind -> Network
nodeNetwork BitcoinCore = btcRegTest
nodeNetwork BitcoinCashNode = bchRegTest

-- | The folder of the data directory of node number @i@, in the folder of
-- its pod.
dataFolder :: Int -> FilePath
dataFolder i = "chain" <> suffix i

-- | Container of a regtest node, from the node's image of the repository
-- ("Haskoin.Store.Integration.Image"): its data directory is in the folder
-- of its pod, where the tests read its block files (@blocks@), it may use
-- 1 GiB of memory, and its caches and mempool are kept small. A shell
-- makes the data directory, which the nodes do not make themselves, and
-- gives way to the image's @bitcoind@, which is then the first process of
-- the container and takes the signals sent to it.
--
-- It runs as root of its container, not as the image's user @bitcoin@:
-- rootless, that root is the user of the tests on the machine, who must
-- read the block files, which the node writes readable by their owner
-- alone. A container of a pod cannot be given @--userns=keep-id@, which
-- would map the image's user to the tests' user.
-- Its RPC port is bridged to the socket @rpc@ of its pod: neither node
-- listens on a Unix socket for it. It publishes over ZeroMQ on the socket
-- @zmq@ of its pod, which it makes itself. It has no peers and asks the
-- router for no port ('quietNetwork').
nodeContainer :: NodeKind -> ContainerSpec
nodeContainer = nodeContainerAt 0

-- | Node number @i@ of a pod of several nodes, as 'nodeContainer' is the
-- first: the containers of a pod share its network, so each listens on an
-- RPC port of its own, ten above that of the one before, with the
-- endpoint @rpcI@ (no number for the first).
nodeContainerAt :: Int -> NodeKind -> ContainerSpec
nodeContainerAt i kind =
  ( container
      ( ( case kind of
            BitcoinCore -> "bitcoin-core"
            BitcoinCashNode -> "bitcoin-cash-node"
        )
          <> (if i == 0 then "" else "-" <> show i)
      )
      ( case kind of
          BitcoinCore -> coreImage
          BitcoinCashNode -> bchnImage
      )
  )
    { entrypoint = Just "/bin/sh",
      memory = Just "1g",
      options = ["--user", "0:0"],
      command =
        [ "-c",
          "mkdir -p " <> dataDir <> " && exec bitcoind \"$@\"",
          "node",
          "-regtest",
          "-datadir=" <> dataDir,
          "-printtoconsole",
          "-server",
          "-rpcbind=0.0.0.0",
          "-rpcallowip=0.0.0.0/0",
          "-rpcport=" <> show rpcPort
        ]
          <> nodeFlags kind (socketInside ("zmq" <> suffix i)),
      endpoints =
        [ Bridged ("rpc" <> suffix i) rpcPort,
          Native ("zmq" <> suffix i)
        ]
    }
  where
    dataDir = socketFolder </> dataFolder i
    rpcPort = 18443 + 10 * i

-- | The options of a regtest node that do not depend on how it is run: its
-- RPC user, the store's access, the sizes that keep it light, the topics
-- that it publishes over ZeroMQ on the Unix socket given, and the settings
-- that keep it off the networks of the machine ('quietNetwork'). A node of
-- a container and a plain process are given the same ones, with their own
-- @-datadir@, @-rpcbind@ and @-rpcport@.
nodeFlags :: NodeKind -> FilePath -> [String]
nodeFlags kind zmqSocket =
  [ "-rpcuser=test",
    "-rpcpassword=test",
    "-txindex=1",
    "-fallbackfee=0.0002",
    "-dbcache=16",
    "-maxmempool=16",
    -- no check of its own mempool after each transaction, nor of
    -- its block index after each block: both nodes make them by
    -- default on regtest only, and they assert, changing nothing
    -- that the node does. Bitcoin Core's check of the whole mempool
    -- made a test that gives it 4,800 transactions wait 70 seconds
    -- for it to take them, 12 a second at the end
    "-checkmempool=0",
    "-checkblockindex=0",
    -- the ids of the transactions that it takes and the hashes of
    -- the blocks that become its tip, published over ZeroMQ on a
    -- Unix socket that the node makes itself
    "-zmqpubhashtx=" <> zmqAddress,
    "-zmqpubhashblock=" <> zmqAddress
  ]
    <> map ('-' :) (quietNetwork kind)
    <> storeAccess kind
    <> case kind of
      -- releases of Bitcoin Cash Node stop serving RPC some months
      -- after they come out unless told not to; the transaction of
      -- each double-spend proof that it takes, which the mirror of
      -- its mempool reads the proofs at
      BitcoinCashNode -> ["-expire=0", "-zmqpubhashds=" <> zmqAddress]
      -- each block connected and disconnected, a block that it is
      -- told to forget included, which publishes no hashblock;
      -- Bitcoin Cash Node has no such topic
      BitcoinCore -> ["-zmqpubsequence=" <> zmqAddress]
  where
    -- The two nodes write a Unix socket differently. Bitcoin Core 32
    -- takes @ipc:\/\/@ for a port that it cannot read, and does not
    -- start: a node of a server did not, for 25 minutes, while these
    -- tests gave both nodes a TCP port and a bridge.
    zmqAddress = case kind of
      BitcoinCore -> "unix:" <> zmqSocket
      BitcoinCashNode -> "ipc://" <> zmqSocket

-- | The settings that keep a node of the tests off the networks of the
-- machine, as lines of a @bitcoin.conf@ (or options, with a dash before
-- each): every node that a test starts is given them, here and in
-- "Haskoin.Store.StartSpec".
--
-- A node that listens for peers asks the router of the machine to open
-- its port to the Internet, by NAT-PMP and PCP (@-natpmp@, on by default
-- in Bitcoin Core 32) and on Bitcoin Cash Node by UPnP too, and a router
-- that grants such mappings makes the port of a test reachable from
-- anywhere, whatever the firewall says: the router of the owner's home
-- mapped port 18444 to the machine at every run of the suite. So no node
-- listens for peers (no test connects one to another, and the store has
-- none), and the mapping and Tor's onion service are off as well, so that
-- a node that one day listens still opens nothing. Each name is one that
-- @bitcoind -help@ of the pinned node knows (the units of the pod, in
-- @containers\/pod\/@, have the same list): a name that a node does not
-- know makes it refuse to start.
quietNetwork :: NodeKind -> [String]
quietNetwork kind =
  ["listen=0", "listenonion=0", "natpmp=0"] <> case kind of
    BitcoinCore -> []
    -- Bitcoin Core 32 has no UPnP
    BitcoinCashNode -> ["upnp=0"]

-- | The users of the RPC of a node of the tests, besides @test@, which the
-- tests call as and which may call any method:
--
-- * @store@, as which the store calls the node ('url'): the node lets it
--   call the methods of the README's list for its chain, and no other.
--   So every test of a store against a node checks that the list is
--   whole ('Haskoin.Store.Node.Rpc.followMethods').
-- * @narrow@, the same methods of a store but @getrawmempool@, for the
--   test of what the store says of a method that the node refuses
--   ("Haskoin.Store.NodeAxiomsSpec").
--
-- Both have the password @store@, given as a salt and its HMAC-SHA256
-- (@-rpcauth@, as @share\/rpcauth\/rpcauth.py@ of Bitcoin Core makes it),
-- and @-rpcwhitelistdefault=0@ leaves @test@ unrestricted.
storeAccess :: NodeKind -> [String]
storeAccess kind =
  [ "-rpcauth=store:" <> storeAuth,
    "-rpcauth=narrow:" <> storeAuth,
    "-rpcwhitelist=store:" <> commas (followMethods chain),
    "-rpcwhitelist=narrow:" <> commas (filter (/= "getrawmempool") (followMethods chain)),
    "-rpcwhitelistdefault=0"
  ]
  where
    commas = T.unpack . T.intercalate ","
    chain = case kind of
      BitcoinCore -> Rpc.BitcoinCore
      BitcoinCashNode -> Rpc.BitcoinCashNode
    -- the salt, and the HMAC-SHA256 of the password under it
    storeAuth =
      "5ce1e5a1c0ffee5a1d0ddba11ca5cade$\
      \a06f97961bc5fc44b62ee4dfb78ed941734aec00f548c4c8ac5ff7f949eeeeef"

-- | Error returned by a node.
data RpcError = RpcError !Text !Value
  deriving (Show)

instance Exception RpcError

-- | Call a method of the node, as the user of the tests, and return its
-- result. The error that the node gives is t'RpcError', with its code and
-- message as the node wrote them; any other failure of the call fails.
--
-- The node's socket is a relay of @socat@ (podman-test's bridge), with
-- room for five connections that it has not taken yet. A connection that
-- finds it full fails at once (@EAGAIN@: the client's sockets do not
-- wait), with nothing sent; it is made again, every 10 ms for a second at
-- most, as a socket that waits would wait. The tests send transactions
-- four at a time while the store's mirror fetches in four parts.
rpc :: Node -> Text -> [Value] -> IO Value
rpc node method params = go (100 :: Int)
  where
    go n =
      call testUser (rawMethod method params) >>= \case
        Left (Rpc.RpcCannotConnect why)
          | n > 0,
            "Resource temporarily unavailable" `T.isInfixOf` why ->
              threadDelay 10000 >> go (n - 1)
        r -> answer r
    answer = \case
      Right x -> return x
      Left (Rpc.RpcNodeError c m) -> throwIO (RpcError method (object ["code" .= c, "message" .= m]))
      Left (Rpc.RpcWarmingUp c m) -> throwIO (RpcError method (object ["code" .= c, "message" .= m]))
      Left e -> fail (T.unpack (method <> ": " <> describeRpcError e))
    testUser = RpcConfig {endpoint = node.rpcEndpoint, credentials = UserPassword "test" (password "test")}

-- | A pod of nodes and other containers, such as a Valkey, that is given
-- to the tests once the sockets of the other containers accept
-- connections, and not the sockets of the nodes: every test then waits
-- for its node with 'waitRpc', which a node answers only once it has
-- bound its RPC, its peer-to-peer port and its ZeroMQ sockets.
--
-- The readiness of 'Test.Podman.pod' would wait for each endpoint of a
-- node too, and the RPC and the peer-to-peer port, which a bridge joins
-- to sockets of the pod, are tried from inside the pod with a
-- @podman exec@ at each look, and a @podman ps@ after each look that
-- fails. Podman takes one such command at a time for all the tests of a
-- run: with twenty processes, each took a second or two, and the start
-- of a pod ten to twenty. A node that stops at once is then seen when
-- 'waitRpc' gives up, with the logs of the pod, and not at once.
nodePod :: String -> [ContainerSpec] -> PodSpec
nodePod name cs =
  (pod name cs)
    { ready = [Accepts n | c <- cs, not (isNode c), Native n <- c.endpoints],
      readyWithin = 120
    }
  where
    -- a node has the endpoint of its RPC, whatever its number
    isNode c = any rpcEndpoint c.endpoints
    rpcEndpoint = \case
      Bridged n _ -> take 3 n == "rpc"
      _ -> False

-- | Wait until the node answers RPC calls, for up to 90 seconds. Nothing
-- signals that a node in a container has bound its RPC, so the call is
-- tried again and again ('pollWithin').
waitRpc :: Node -> IO ()
waitRpc node =
  pollWithin 90 (either (const Nothing) Just) ask >>= \case
    Just _ -> return ()
    -- once more, for the error to give
    Nothing ->
      ask >>= \case
        Right _ -> return ()
        Left e -> fail ("The node did not start: " <> show e)
  where
    ask = tryAny (rpc node "getblockchaininfo" [])

-- | Make sure the node has exactly one wallet loaded, so that wallet calls
-- need no wallet name. Bitcoin Cash Node loads a default wallet; Bitcoin Core
-- has none until one is created.
ensureWallet :: Node -> IO ()
ensureWallet node =
  rpc node "listwallets" [] >>= \case
    Array ws | not (null ws) -> return ()
    _ -> void $ rpc node "createwallet" [String "test"]

-- | Field of a JSON object.
field :: Text -> Value -> Maybe Value
field k (Object o) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

-- | The check of a type in an answer of @\/health@: the first of its list
-- @checks@ whose @type@ is that. Its fields are @ok@, @degraded@, @text@
-- and @data@.
checkOf :: Text -> Value -> Maybe Value
checkOf kind h = case field "checks" h of
  Just (Array cs) -> listToMaybe [c | c <- toList cs, field "type" c == Just (String kind)]
  _ -> Nothing

-- | A field of the data of the check of a type in an answer of
-- @\/health@.
checkData :: Text -> Text -> Value -> Maybe Value
checkData kind k h = checkOf kind h >>= field "data" >>= field k

-- | Text field of a JSON object.
textField :: Text -> Value -> Maybe Text
textField k v = case field k v of
  Just (String t) -> Just t
  _ -> Nothing

-- | Amount in satoshi as a JSON number of coins.
btc :: Word64 -> Value
btc s = Number (fromIntegral s / 100000000)

-- | JSON number of coins in satoshi.
sats :: Value -> Word64
sats (Number n) = round (n * 100000000)
sats v = error ("Not an amount: " <> show v)

asText :: Value -> IO Text
asText (String t) = return t
asText v = fail ("Expected text, got " <> show v)

-- | New address of the wallet of the node.
getNewAddress :: Node -> IO Text
getNewAddress node = rpc node "getnewaddress" [] >>= asText

-- | Mine blocks paying to an address. Returns their hashes.
generateTo :: Node -> Int -> Text -> IO [Text]
generateTo node n addr =
  rpc node "generatetoaddress" [Number (fromIntegral n), String addr] >>= \case
    Array hs -> mapM asText (toList hs)
    v -> fail ("Unexpected answer to generatetoaddress: " <> show v)

-- | Send from the wallet of the node to an address. Returns the transaction
-- hash.
sendTo :: Node -> Text -> Word64 -> IO Text
sendTo node addr amount =
  rpc node "sendtoaddress" [String addr, btc amount] >>= asText

-- | Send from the wallet of the node to several addresses in one
-- transaction. Returns the transaction hash.
sendMany :: Node -> [(Text, Word64)] -> IO Text
sendMany node outs =
  rpc node "sendmany" [String "", object [Key.fromText a .= btc v | (a, v) <- outs]]
    >>= asText

-- | Decoded transaction.
getRawTx :: Node -> Text -> IO Value
getRawTx node txid = rpc node "getrawtransaction" [String txid, Bool True]

-- | Hash of the best block.
bestBlockHash :: Node -> IO Text
bestBlockHash node = rpc node "getbestblockhash" [] >>= asText

-- | Hashes of the transactions in the mempool.
rawMempool :: Node -> IO [Text]
rawMempool node =
  rpc node "getrawmempool" [] >>= \case
    Array ts -> mapM asText (toList ts)
    v -> fail ("Unexpected answer to getrawmempool: " <> show v)
