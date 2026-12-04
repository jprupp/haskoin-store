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
-- test connects to the node over the peer-to-peer protocol, as it would to
-- the real networks.
--
-- The node runs in a container of podman-test ("Test.Podman"), whose bridge
-- joins its RPC and peer-to-peer ports to Unix sockets of its pod: the
-- tests call the RPC through one ('Haskoin.Store.Web.unixSocketManager'),
-- and the store connects to the node as the peer @unix:PATH@. Neither node
-- listens on a socket itself.
--
-- Only RPC calls that both nodes have are used. Bitcoin Cash Node has no
-- @generateblock@, so the reorganisation test is built on coinbase maturity
-- instead (see "Haskoin.Store.IntegrationSpec").
module Haskoin.Store.Integration.Node
  ( NodeKind (..),
    Node (..),
    nodeContainer,
    nodeContainerAt,
    strangerContainer,
    nodeOf,
    nodeAt,
    freezeNode,
    thawNode,
    nodeNetwork,
    RpcError (..),
    rpc,
    waitRpc,
    ensureWallet,
    field,
    textField,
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
import Control.Lens ((&), (.~), (?~), (^.))
import Control.Monad (void)
import Data.Aeson (Value (..), eitherDecode, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin (Network, bchRegTest, btcRegTest)
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Integration.Image (bchnBin, coreBin, testImage)
import Haskoin.Store.Web (unixSocketManager)
import Network.HTTP.Client (Manager, newManager)
import Network.Wreq qualified as Wreq
import System.FilePath (takeDirectory, (</>))
import Test.Podman
  ( Address (..),
    ContainerSpec (..),
    Endpoint (..),
    Pod,
    address,
    container,
    containerName,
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
    -- | URL of the JSON-RPC interface, with its user and password; its
    -- host is not used, since every request goes through 'rpcSocket'
    url :: !String,
    -- | the Unix socket of the JSON-RPC interface
    rpcSocket :: !FilePath,
    -- | an HTTP client whose connections go to 'rpcSocket'
    manager :: !Manager,
    -- | the peer of the store: the Unix socket of the peer-to-peer
    -- interface, as @unix:PATH@
    peer :: !String,
    -- | where the node publishes what it takes over ZeroMQ, as the
    -- address that a subscriber is given: @ipc:\/\/PATH@
    zmq :: !String,
    -- | the node's blocks folder, as this machine sees it: the data
    -- directory of the node is in the folder of its pod, which the tests
    -- read, so that a store reads the node's block files where they are,
    -- as it does in production
    blocks :: !FilePath
  }

-- | The node of a pod that runs 'nodeContainer' or 'strangerContainer'.
nodeOf :: NodeKind -> Pod -> IO Node
nodeOf = nodeAt 0

-- | Node number @i@ of a pod that runs 'nodeContainerAt' for it.
nodeAt :: Int -> NodeKind -> Pod -> IO Node
nodeAt i kind p = do
  rpcSocket <- socketOf ("rpc" <> suffix i)
  p2pSocket <- socketOf ("p2p" <> suffix i)
  zmqSocket <- socketOf ("zmq" <> suffix i)
  manager <- newManager (unixSocketManager rpcSocket)
  return
    Node
      { kind,
        url = "http://test:test@localhost/",
        rpcSocket,
        manager,
        peer = "unix:" <> p2pSocket,
        zmq = "ipc://" <> zmqSocket,
        blocks = takeDirectory rpcSocket </> dataFolder i </> "regtest" </> "blocks"
      }
  where
    socketOf e = case address p e of
      UnixSocket path -> return path
      a -> fail ("The endpoint " <> e <> " of the node is not a socket: " <> show a)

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

-- | Container of a regtest node, from the test image
-- ("Haskoin.Store.Integration.Image"): its data directory is in the folder
-- of its pod, where the tests read its block files ('blocks'), it may use
-- 1 GiB of memory, and its caches and mempool are kept small. A shell
-- makes the data directory, which the nodes do not make themselves, and
-- gives way to the node, which is then the first process of the
-- container and takes the signals sent to it.
-- Its RPC and peer-to-peer ports are bridged to the sockets @rpc@ and
-- @p2p@ of its pod: neither node listens on a Unix socket for those. It
-- publishes over ZeroMQ on the socket @zmq@ of its pod, which it makes
-- itself.
--
-- Every peer is whitelisted, so that the store may ask for the mempool and
-- gets transactions relayed without delay.
nodeContainer :: NodeKind -> ContainerSpec
nodeContainer = nodeContainerAt 0

-- | Node number @i@ of a pod of several nodes, as 'nodeContainer' is the
-- first: the containers of a pod share its network, so each listens on
-- ports of its own, ten above those of the one before, with endpoints
-- @rpcI@ and @p2pI@ (no number for the first). Add
-- @-addnode=127.0.0.1:18444@ to its command for the first as a peer.
nodeContainerAt :: Int -> NodeKind -> ContainerSpec
nodeContainerAt i kind =
  ( container
      ( ( case kind of
            BitcoinCore -> "bitcoin-core"
            BitcoinCashNode -> "bitcoin-cash-node"
        )
          <> (if i == 0 then "" else "-" <> show i)
      )
      testImage
  )
    { entrypoint = Just "/bin/sh",
      memory = Just "1g",
      command =
        [ "-c",
          "mkdir -p " <> dataDir <> " && exec " <> bin <> " \"$@\"",
          "node",
          "-regtest",
          "-datadir=" <> dataDir,
          "-printtoconsole",
          "-server",
          "-rpcuser=test",
          "-rpcpassword=test",
          "-rpcbind=0.0.0.0",
          "-rpcallowip=0.0.0.0/0",
          "-bind=0.0.0.0",
          "-port=" <> show p2pPort,
          "-rpcport=" <> show rpcPort,
          "-listen=1",
          "-whitelist=0.0.0.0/0",
          "-txindex=1",
          "-fallbackfee=0.0002",
          "-dbcache=16",
          "-maxmempool=16",
          -- the ids of the transactions that it takes and the hashes of
          -- the blocks that become its tip, published over ZeroMQ on a
          -- Unix socket that the node makes itself
          "-zmqpubhashtx=" <> zmqAddress,
          "-zmqpubhashblock=" <> zmqAddress
        ]
          <> case kind of
            -- releases of Bitcoin Cash Node stop serving RPC some months
            -- after they come out unless told not to; the transaction of
            -- each double-spend proof that it takes, which the mirror of
            -- its mempool reads the proofs at
            BitcoinCashNode -> ["-expire=0", "-zmqpubhashds=" <> zmqAddress]
            -- each block connected and disconnected, a block that it is
            -- told to forget included, which publishes no hashblock;
            -- Bitcoin Cash Node has no such topic
            BitcoinCore -> ["-zmqpubsequence=" <> zmqAddress],
      endpoints =
        [ Bridged ("rpc" <> suffix i) rpcPort,
          Bridged ("p2p" <> suffix i) p2pPort,
          Native ("zmq" <> suffix i)
        ]
    }
  where
    bin = case kind of
      BitcoinCore -> coreBin
      BitcoinCashNode -> bchnBin
    dataDir = socketFolder </> dataFolder i
    rpcPort = 18443 + 10 * i
    p2pPort = 18444 + 10 * i
    -- The two nodes write a Unix socket differently. Bitcoin Core 32
    -- takes @ipc:\/\/@ for a port that it cannot read, and does not
    -- start: a node of a server did not, for 25 minutes, while these
    -- tests gave both nodes a TCP port and a bridge.
    zmqAddress = case kind of
      BitcoinCore -> "unix:" <> socketInside ("zmq" <> suffix i)
      BitcoinCashNode -> "ipc://" <> socketInside ("zmq" <> suffix i)

-- | The same node without the whitelist: it treats the store as it treats
-- any peer that connected to it. It announces transactions on its timer
-- and not at once, and may close the connections of a peer that sends it an
-- invalid transaction.
--
-- Bitcoin Core gives the store its mempool and nothing more (the permission
-- @mempool@), which the tests tell the store (@peerPermissions@): once the
-- pool fills, the store asks the peers whose node allows it for their
-- mempools, and a node that does not allow it closes the connection, with
-- what it had in its mempool then never announced again. Bitcoin Cash Node
-- gets no permission: it serves Bloom filters, and answers the request of
-- any peer.
strangerContainer :: NodeKind -> ContainerSpec
strangerContainer kind =
  spec
    { name = spec.name <> "-stranger",
      command = filter (/= "-whitelist=0.0.0.0/0") spec.command <> mempoolOnly
    }
  where
    spec = nodeContainer kind
    mempoolOnly = case kind of
      BitcoinCore -> ["-whitelist=mempool@0.0.0.0/0"]
      BitcoinCashNode -> []

-- | Error returned by a node.
data RpcError = RpcError !Text !Value
  deriving (Show)

instance Exception RpcError

-- | Call a method of the node and return its result.
rpc :: Node -> Text -> [Value] -> IO Value
rpc node method params = do
  let opts =
        Wreq.defaults
          & Wreq.auth ?~ Wreq.basicAuth "test" "test"
          & Wreq.checkResponse ?~ (\_ _ -> return ())
          & Wreq.manager .~ Right node.manager
      body =
        object
          [ "jsonrpc" .= ("1.0" :: Text),
            "id" .= ("test" :: Text),
            "method" .= method,
            "params" .= params
          ]
  r <- Wreq.postWith opts node.url body
  case eitherDecode (r ^. Wreq.responseBody) of
    Left e -> fail ("Bad answer to " <> T.unpack method <> ": " <> e)
    Right v -> case (field "error" v, field "result" v) of
      (Just Null, Just x) -> return x
      (Nothing, Just x) -> return x
      (Just e, _) -> throwIO (RpcError method e)
      _ -> fail ("No result in answer to " <> T.unpack method)

-- | Wait until the node answers RPC calls, for up to 90 seconds.
waitRpc :: Node -> IO ()
waitRpc node = go (360 :: Int)
  where
    go n =
      tryAny (rpc node "getblockchaininfo" []) >>= \case
        Right _ -> return ()
        Left e
          | n <= 0 -> fail ("The node did not start: " <> show e)
          | otherwise -> threadDelay 250000 >> go (n - 1)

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
