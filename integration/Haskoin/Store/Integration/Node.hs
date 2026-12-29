-- |
-- Module      : Haskoin.Store.Integration.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Regtest nodes for the integration tests: Bitcoin Core for Bitcoin and
-- Bitcoin Cash Node for Bitcoin Cash ("Haskoin.Store.Integration.Programs"),
-- driven through JSON-RPC.
--
-- A regtest node gives the tests a chain they fully control: they mine blocks
-- on demand, send transactions from the wallet of the node, and sign
-- transactions that spend from the keys of the test xpubs. The store under
-- test follows the node by its RPC, its ZeroMQ messages and its block
-- files, as it follows a node in production.
--
-- A node has a workspace of its own ("Testbed"), with its data directory, its
-- configuration and the Unix socket of its ZeroMQ messages. Its RPC is TCP
-- only, on a free port of 127.0.0.1, which the tests and the store call with
-- the client of haskoin-core ("Haskoin.Bitcoind.Rpc"). The other users of the
-- machine can reach that port, so every node is given a password of its own,
-- made at random ('Haskoin.Store.Integration.Secret.newPassword'), for the
-- user of the tests and for the store alike. No node of the tests takes part
-- in the peer-to-peer network ('quietNetwork').
--
-- Only RPC calls that both nodes have are used. Bitcoin Cash Node has no
-- @generateblock@, so the reorganisation test is built on coinbase maturity
-- instead (see "Haskoin.Store.IntegrationSpec").
module Haskoin.Store.Integration.Node
  ( NodeKind (..),
    Node (..),
    withNode,
    bitcoind,
    quietNetwork,
    crashNode,
    restartNode,
    followOf,
    followReading,
    followHearing,
    zmqOf,
    freezeNode,
    thawNode,
    nodeNetwork,
    RpcError (..),
    rpc,
    ensureWallet,
    field,
    textField,
    checkOf,
    checkData,
    btc,
    sats,
    wholeOf,
    getNewAddress,
    generateTo,
    sendTo,
    sendMany,
    getRawTx,
    bestBlockHash,
    rawMempool,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (void)
import Data.ByteString.Char8 qualified as C8
import Data.Bytewise (encode)
import Data.Bytewise.Json (Number, Value (..), floatingOrInteger, object, (.=))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin (SomeNetwork (..), bchRegTest, btcRegTest, encodeHex, hmac256)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Endpoint qualified as Bitcoind
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), call, describeRpcError, password, rawMethod)
import Haskoin.Bitcoind.Rpc qualified as Rpc
import Haskoin.Bitcoind.Zmq (Topic (..))
import Haskoin.Store.Integration.Programs (bitcoinCashNode, bitcoinCore)
import Haskoin.Store.Integration.Secret (newPassword, writePrivate)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Manager.Config qualified as Follow
import Haskoin.Store.Node.Rpc (followMethods)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Testbed (Program, Ready (..), Server, folder, freePort, start, withWorkspace)
import Testbed qualified

-- | Which node software.
data NodeKind = BitcoinCore | BitcoinCashNode
  deriving (Eq, Show)

-- | A node and how to reach it.
data Node = Node
  { kind :: !NodeKind,
    -- | URL of the JSON-RPC interface, with the user and password of the
    -- store ('storeAccess'), as the store is given it
    url :: !String,
    -- | the password of the node's RPC users, made for this node
    -- ('Haskoin.Store.Integration.Secret.newPassword')
    rpcSecret :: !String,
    -- | where the JSON-RPC interface listens: a port of the loopback
    -- interface
    rpcEndpoint :: !Bitcoind.Endpoint,
    -- | the RPC of the node as the store reaches it: 'url' and 'rpcEndpoint'
    rpcConfig :: !RpcConfig,
    -- | where the node publishes what it takes over ZeroMQ, as the
    -- address that a subscriber is given: @ipc:\/\/PATH@
    zmq :: !String,
    -- | that socket's path
    zmqSocket :: !FilePath,
    -- | the node's blocks folder, which a store reads where it is, as it
    -- does in production
    blocks :: !FilePath,
    -- | the file of its configuration, which holds the password
    configFile :: !FilePath,
    -- | how to start the node again, with its data
    launch :: !(IO Server),
    -- | the node that runs now
    running :: !(IORef Server)
  }

-- | The program of a node.
bitcoind :: NodeKind -> Program
bitcoind = \case
  BitcoinCore -> bitcoinCore
  BitcoinCashNode -> bitcoinCashNode

-- | A regtest node for the action, with the options given after those of
-- 'nodeFlags': of an option given twice, both nodes take the last.
--
-- Its RPC users and their password are in a file of configuration, and not on
-- its command line. Both nodes say @Done loading@ once their RPC server
-- answers and their ZeroMQ sockets are bound.
withNode :: NodeKind -> [String] -> (Node -> IO a) -> IO a
withNode kind extra act = withWorkspace $ \w -> do
  rpcSecret <- newPassword
  port <- freePort w
  let dataDir = folder w </> "chain"
      configFile = folder w </> "node.conf"
      zmqSocket = folder w </> "zmq"
      rpcEndpoint = TcpEndpoint "127.0.0.1" port
      launch = start w (bitcoind kind) (place <> nodeFlags kind zmqSocket <> extra) (Prints "Done loading")
      place =
        [ "-regtest",
          "-datadir=" <> dataDir,
          "-conf=" <> configFile,
          "-printtoconsole",
          "-server",
          "-rpcbind=127.0.0.1:" <> show port,
          "-rpcallowip=127.0.0.1",
          "-rpcport=" <> show port
        ]
  createDirectory dataDir
  writePrivate configFile (nodeConf rpcSecret)
  running <- launch >>= newIORef
  act
    Node
      { kind,
        url = "http://store:" <> rpcSecret <> "@127.0.0.1:" <> show port <> "/",
        rpcSecret,
        rpcEndpoint,
        rpcConfig =
          RpcConfig
            { endpoint = rpcEndpoint,
              credentials = UserPassword "store" (password (T.pack rpcSecret))
            },
        zmq = "ipc://" <> zmqSocket,
        zmqSocket,
        blocks = dataDir </> "regtest" </> "blocks",
        configFile,
        launch,
        running
      }

-- | A @bitcoin.conf@ of the RPC users of a node ('storeAccess'): @test@, with
-- the password, and @store@ and @narrow@, with the password as a salt and its
-- HMAC-SHA256 (@rpcauth@, as @share\/rpcauth\/rpcauth.py@ of Bitcoin Core
-- makes it). Every line is one of the top section, which a regtest node reads.
nodeConf :: String -> String
nodeConf secret =
  unlines
    [ "rpcuser=test",
      "rpcpassword=" <> secret,
      "rpcauth=store:" <> auth,
      "rpcauth=narrow:" <> auth
    ]
  where
    auth = salt <> "$" <> T.unpack (encodeHex (encode (hmac256 (C8.pack salt) (C8.pack secret))))
    -- the salt need not be secret
    salt = "5ce1e5a1c0ffee5a1d0ddba11ca5cade"

-- | The node as a store follows it ('Haskoin.Store.Manager.FollowNode'): its RPC,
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
followReading blocks n = setBlocks (followOf n)
  where
    setBlocks :: FollowNode -> FollowNode
    setBlocks f = f {Follow.blocks = Just blocks}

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

-- | Halt the node where it is (@SIGSTOP@). Its connections stay open and it
-- answers nothing on them, as a peer that hangs does, and its RPC answers
-- nothing either until 'thawNode'.
freezeNode :: Node -> IO ()
freezeNode node = readIORef node.running >>= Testbed.freeze

-- | Let the node go on after 'freezeNode'.
thawNode :: Node -> IO ()
thawNode node = readIORef node.running >>= Testbed.thaw

-- | Kill the node (@SIGKILL@), as a crash does, and start it again with its
-- data. It is ready when this ends; Bitcoin Core then has no wallet loaded.
crashNode :: Node -> IO ()
crashNode node = do
  readIORef node.running >>= Testbed.kill
  node.launch >>= writeIORef node.running

-- | 'crashNode', but the node is asked to stop, and saves its mempool.
restartNode :: Node -> IO ()
restartNode node = do
  void (readIORef node.running >>= Testbed.stop)
  node.launch >>= writeIORef node.running

-- | Network constants of the regtest chain of a node: the network of
-- Bitcoin Core and that of Bitcoin Cash Node are of two types, so a test
-- opens the answer where it needs the network (@withNetwork@ of
-- haskoin-core, or a match on @SomeNetwork net@ in a @do@ block).
nodeNetwork :: NodeKind -> SomeNetwork
nodeNetwork BitcoinCore = SomeNetwork btcRegTest
nodeNetwork BitcoinCashNode = SomeNetwork bchRegTest

-- | The options of a regtest node that do not depend on where it runs: the
-- methods of the store's RPC users ('storeAccess'), the sizes that keep it
-- light, the topics that it publishes over ZeroMQ on the Unix socket given,
-- and the settings that keep it off the networks of the machine
-- ('quietNetwork').
nodeFlags :: NodeKind -> FilePath -> [String]
nodeFlags kind zmqSocket =
  [ "-txindex=1",
    "-fallbackfee=0.0002",
    "-dbcache=16",
    "-maxmempool=16",
    -- no check of its own mempool after each transaction, nor of
    -- its block index after each block: both nodes make them by
    -- default on regtest only, and they assert, changing nothing
    -- that the node does. Bitcoin Core's check of the whole mempool
    -- slows it down much when a test gives it thousands of transactions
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
    -- start.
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
-- Both have the password of the node ('nodeConf'), and
-- @-rpcwhitelistdefault=0@ leaves @test@ unrestricted.
storeAccess :: NodeKind -> [String]
storeAccess kind =
  [ "-rpcwhitelist=store:" <> commas (followMethods chain),
    "-rpcwhitelist=narrow:" <> commas (filter (/= "getrawmempool") (followMethods chain)),
    "-rpcwhitelistdefault=0"
  ]
  where
    commas = T.unpack . T.intercalate ","
    chain = case kind of
      BitcoinCore -> Rpc.BitcoinCore
      BitcoinCashNode -> Rpc.BitcoinCashNode

-- | Error returned by a node.
data RpcError = RpcError !Text !Value
  deriving (Show)

instance Exception RpcError

-- | Call a method of the node, as the user of the tests, and return its
-- result. The error that the node gives is t'RpcError', with its code and
-- message as the node wrote them; any other failure of the call fails.
rpc :: Node -> Text -> [Value] -> IO Value
rpc node method params = call testUser (rawMethod method params) >>= answer
  where
    answer = \case
      Right x -> return x
      Left (Rpc.RpcNodeError c m) -> throwIO (RpcError method (object ["code" .= c, "message" .= m]))
      Left (Rpc.RpcWarmingUp c m) -> throwIO (RpcError method (object ["code" .= c, "message" .= m]))
      Left e -> fail (T.unpack (method <> ": " <> describeRpcError e))
    testUser =
      RpcConfig
        { endpoint = node.rpcEndpoint,
          credentials = UserPassword "test" (password (T.pack node.rpcSecret))
        }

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
field k (Object o) = KeyMap.lookup k o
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
sats (Number n) = wholeOf (n * 100000000)
sats v = error ("Not an amount: " <> show v)

-- | The whole number of a JSON number of the node, or the nearest.
wholeOf :: (Integral a) => Number -> a
wholeOf n = either (round @Double) fromInteger (floatingOrInteger n)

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
  rpc node "sendmany" [String "", object [a .= btc v | (a, v) <- outs]]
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
