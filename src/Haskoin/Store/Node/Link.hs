{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Node.Link
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The link of a store to the node that it follows (@--node-rpc@ with
-- @--node-zmq@): the calls of its RPC, the subscription to its ZeroMQ
-- socket, and whether each is up now.
--
-- = The problem
--
-- A store that follows a node asks it everything through its RPC, and
-- hears what changes through its ZeroMQ socket. Either can go: the node
-- stops, restarts, hangs, or is not the node it should be. The store must
-- say so in @\/health@, and follow the node again when it is back, without
-- reading the node on a clock while all is well.
--
-- = Words used here
--
-- * __The link__: both connections together, the RPC and the
--   subscription. It is up when the last call of the RPC answered and the
--   subscription is made.
-- * __A session__: the time from the link coming up to its going down
--   ('keepLinked'). The store reads the node's mempool and its chain
--   again at the start of each, since it heard nothing in between.
-- * __A probe__: a call of @getblockchaininfo@ that a request of
--   @\/health@ asks for ('nodeAsked').
--
-- = The two waits, and where they come from
--
-- Nothing reads the node on a clock while the link is up: what changes is
-- heard (@hashblock@, @hashtx@, @sequence@, the counter of each topic).
-- Two waits are left, both those of the nodes themselves, not of the
-- store:
--
-- 1. __A call is given 'rpcServerTimeout'__, 30 seconds, the default of
--    @-rpcservertimeout@ (@DEFAULT_HTTP_SERVER_TIMEOUT@ in
--    @src\/httpserver.h@ of Bitcoin Core and of Bitcoin Cash Node): after
--    it, the node itself has given up on the request. A call that takes
--    longer marks the RPC down and ends the session. So a node that hangs
--    is found by the first call that it does not answer, and a request of
--    @\/health@ makes one ('nodeAsked'), so that @\/health@ says
--    @json-rpc@ false within that time. @\/health@ itself never waits for
--    the node.
--
-- 2. __While the link is down, it is tried again every 'rpcWait'__, one
--    second, as @bitcoin-cli -rpcwait@ tries its node: @UninterruptibleSleep(1s)@
--    in @ConnectAndCallRPC@ of @src\/bitcoin-cli.cpp@ of Bitcoin Core, and
--    @MilliSleep(1000)@ in @CommandLineRPC@ of @src\/bitcoin-cli.cpp@ of
--    Bitcoin Cash Node. No event says that a node on another machine is
--    back. The wait runs only while the link is down, and stops the
--    moment that it is up.
--
-- = What stops following
--
-- A node on another network, or a pruned node, cannot be followed: its
-- answers would be of another chain, or it would lack blocks that the
-- store needs ('checkNode'). Bytes that do not hash to the block asked for
-- are refused where the block is read ("Haskoin.Store.Follow").
--
-- = What moves to haskoin-core
--
-- The calls here are written on the store's HTTP client of the RPC
-- ("Haskoin.Store.NodeRpc") and its subscriber of ZeroMQ
-- ("Haskoin.Store.NodeZmq"). Both are to be replaced by the clients of
-- haskoin-core (@Haskoin.Bitcoind.Rpc@, @Haskoin.Bitcoind.Zmq@), whose
-- answers have the same names: the fields of t'ChainInfo' and the
-- check of the node's user agent are theirs.
module Haskoin.Store.Node.Link
  ( -- * The link
    LinkConfig (..),
    NodeLink (..),
    newNodeLink,
    NodeDown (..),

    -- * Calls
    rpcCalls,
    rpcCall,
    ChainInfo (..),
    chainInfo,
    bestSeen,
    seenOf,
    headerAt,
    hashesAt,
    blockOf,

    -- * The node to follow
    checkNode,

    -- * Sessions
    keepLinked,
    subscribe,
    awaitDown,
    nodeAsked,
    probing,
    awaitProbe,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTVarIO,
    readTVar,
    readTVarIO,
    writeTVar,
  )
import Control.Exception (Exception, throwIO)
import Control.Monad (forever, unless, when)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as B
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import Data.Serialize (decode)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader,
    BlockHeight,
    Network (..),
    blockHashToHex,
    decodeHex,
    headerHash,
    hexToBlockHash,
  )
import Haskoin.Store.Exception (finally, tryAny)
import Haskoin.Store.Follow (Seen (..))
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.NodeRpc (RpcFailure (..), nodeAnswers, nodeSession)
import Haskoin.Store.NodeZmq (Heard, ZmqAddress, hearNode)
import Network.Wreq.Session (Session)
import System.Timeout (timeout)

-- | What the link needs.
data LinkConfig = LinkConfig
  { net :: !Network,
    -- | the URL of the RPC, with its user and password
    url :: !String,
    -- | a Unix socket that the requests of the RPC go through, if any
    -- (@--node-rpc-socket@)
    socket :: !(Maybe FilePath),
    -- | where the node publishes
    zmq :: !ZmqAddress,
    -- | how long the link waits before it is tried again, while it is
    -- down, in microseconds: one second, as @bitcoin-cli -rpcwait@ (see
    -- the head of the module)
    rpcWait :: !Int,
    -- | how long a call of the RPC is given, in microseconds: the 30
    -- seconds of the node's @-rpcservertimeout@ (see the head of the
    -- module)
    rpcServerTimeout :: !Int,
    logger :: !Logger
  }

-- | The link to the node, and whether each connection is up now.
data NodeLink = NodeLink
  { config :: !LinkConfig,
    session :: !Session,
    -- | whether the last call of the RPC answered
    rpcUp :: !(TVar Bool),
    -- | whether the subscription is made
    zmqUp :: !(TVar Bool),
    -- | whether the node was out of its initial block download when it
    -- last answered @getblockchaininfo@: false until it first did
    synced :: !(TVar Bool),
    -- | whether a request of @\/health@ asked for a probe that has not
    -- been made yet
    asked :: !(TVar Bool),
    -- | how many probes were made
    probes :: !(TVar Int),
    -- | how many sessions came up
    ups :: !(TVar Int)
  }

-- | A link that is down, until the first session.
newNodeLink :: LinkConfig -> IO NodeLink
newNodeLink config = do
  session <- nodeSession config.socket
  rpcUp <- newTVarIO False
  zmqUp <- newTVarIO False
  synced <- newTVarIO False
  asked <- newTVarIO False
  probes <- newTVarIO 0
  ups <- newTVarIO 0
  return NodeLink {config, session, rpcUp, zmqUp, synced, asked, probes, ups}

-- | The node did not answer a call within 'rpcServerTimeout'.
newtype NodeDown = NodeDown Text
  deriving (Show)

instance Exception NodeDown

-- | Calls of the RPC in one batch, each with its result or the error of
-- the node, within 'rpcServerTimeout'. A batch that gets no answer that
-- can be read, or none in time, marks the RPC down and throws; one that
-- does marks it up.
rpcCalls :: NodeLink -> [(Text, [A.Value])] -> IO [Either A.Value A.Value]
rpcCalls link calls = do
  r <- tryAny (timeout link.config.rpcServerTimeout (nodeAnswers link.session link.config.url calls))
  case r of
    Right (Just answers) -> atomically (writeTVar link.rpcUp True) >> return answers
    Right Nothing -> down >> throwIO (NodeDown (T.unwords ["The node did not answer", names, "within", bound]))
    Left e -> down >> throwIO e
  where
    down = atomically (writeTVar link.rpcUp False)
    names = T.intercalate ", " (map fst calls)
    bound = T.pack (show (link.config.rpcServerTimeout `div` 1000000)) <> " seconds"

-- | One call: its result, or the error of the node.
rpcCall :: NodeLink -> Text -> [A.Value] -> IO (Either A.Value A.Value)
rpcCall link name params =
  rpcCalls link [(name, params)] >>= \case
    [r] -> return r
    _ -> throwIO (RpcFailure ("No answer to " <> T.unpack name))

-- | One call whose error is a failure.
result :: NodeLink -> Text -> [A.Value] -> IO A.Value
result link name params = rpcCall link name params >>= either (unexpected name) return

unexpected :: (Show v) => Text -> v -> IO a
unexpected name v = throwIO (RpcFailure ("Unexpected answer to " <> T.unpack name <> ": " <> take 200 (show v)))

-- | What @getblockchaininfo@ says that the store reads, with the names of
-- @Haskoin.Bitcoind.Rpc@ of haskoin-core.
data ChainInfo = ChainInfo
  { -- | @main@, @test@, @regtest@…
    chain :: !Text,
    blocks :: !BlockHeight,
    headers :: !BlockHeight,
    bestBlockHash :: !BlockHash,
    initialBlockDownload :: !Bool,
    pruned :: !Bool
  }
  deriving (Eq, Show)

-- | @getblockchaininfo@, whose answer also says whether the node is out
-- of its initial block download ('synced').
chainInfo :: NodeLink -> IO ChainInfo
chainInfo link = do
  v <- result link "getblockchaininfo" []
  info <- maybe (unexpected "getblockchaininfo" v) return (readInfo v)
  atomically (writeTVar link.synced (not info.initialBlockDownload))
  return info
  where
    readInfo = \case
      A.Object o -> do
        A.String chain <- KeyMap.lookup "chain" o
        blocks <- number =<< KeyMap.lookup "blocks" o
        headers <- number =<< KeyMap.lookup "headers" o
        bestBlockHash <- hexToBlockHash =<< text =<< KeyMap.lookup "bestblockhash" o
        A.Bool initialBlockDownload <- KeyMap.lookup "initialblockdownload" o
        A.Bool pruned <- KeyMap.lookup "pruned" o
        return ChainInfo {chain, blocks, headers, bestBlockHash, initialBlockDownload, pruned}
      _ -> Nothing

number :: (Integral n) => A.Value -> Maybe n
number = \case
  A.Number n | n >= 0 -> Just (round n)
  _ -> Nothing

text :: A.Value -> Maybe Text
text = \case
  A.String t -> Just t
  _ -> Nothing

-- | What the node says of a block (@getblockheader@ with @verbose@):
-- 'Nothing' for a block that it does not have (@RPC_INVALID_ADDRESS_OR_KEY@,
-- -5, in both nodes).
seenOf :: NodeLink -> BlockHash -> IO (Maybe Seen)
seenOf link h =
  rpcCall link "getblockheader" [A.String (blockHashToHex h), A.Bool True] >>= \case
    Left e | code e == Just (-5) -> return Nothing
    Right v | Just s <- readSeen v -> return (Just s)
    other -> unexpected "getblockheader" other
  where
    readSeen = \case
      A.Object o -> do
        hash <- hexToBlockHash =<< text =<< KeyMap.lookup "hash" o
        height <- number =<< KeyMap.lookup "height" o
        A.Number c <- KeyMap.lookup "confirmations" o
        return Seen {hash, height, onBest = c >= 1}
      _ -> Nothing

-- | The hash of a block that an answer of this call is.
hashIn :: Text -> A.Value -> IO BlockHash
hashIn name v = maybe (unexpected name v) return (hexToBlockHash =<< text v)

-- | The code of an error of the node.
code :: A.Value -> Maybe Int
code = \case
  A.Object o | Just (A.Number c) <- KeyMap.lookup "code" o -> Just (round c)
  _ -> Nothing

-- | The node's best block (@getbestblockhash@), as the node says of it.
-- The node may move between the two calls: what it says of the block is
-- what the walk reads ("Haskoin.Store.Follow").
bestSeen :: NodeLink -> IO Seen
bestSeen link = do
  best <- result link "getbestblockhash" [] >>= hashIn "getbestblockhash"
  seenOf link best >>= \case
    Just s -> return s
    -- a block that the node named and then forgot: the node took it
    -- back, and its best block is one below
    Nothing -> bestSeen link

-- | The header of a block that the node has, with its height, if it has
-- it.
headerAt :: NodeLink -> BlockHash -> IO (Maybe BlockHeader)
headerAt link h =
  rpcCall link "getblockheader" [A.String (blockHashToHex h), A.Bool False] >>= \case
    Left e | code e == Just (-5) -> return Nothing
    Right (A.String hex) | Just bytes <- decodeHex hex, Right header <- decode bytes -> return (Just header)
    other -> unexpected "getblockheader" other

-- | The hashes of the best chain at heights, in one batch, up to the first
-- height that the node does not have (@RPC_INVALID_PARAMETER@, -8).
hashesAt :: NodeLink -> [BlockHeight] -> IO [BlockHash]
hashesAt link hs = do
  answers <- rpcCalls link [("getblockhash", [A.Number (fromIntegral h)]) | h <- hs]
  go answers
  where
    go = \case
      [] -> return []
      Right v : rest | Just h <- hexToBlockHash =<< text v -> (h :) <$> go rest
      Left e : _ | code e == Just (-8) -> return []
      other : _ -> unexpected "getblockhash" other

-- | A block (@getblock HASH 0@), as its bytes say: 'Nothing' for one that
-- the node does not have. Whether the bytes are the block asked for is
-- checked by whoever asked ('Haskoin.Store.Follow.fits').
blockOf :: NodeLink -> BlockHash -> IO (Maybe Block)
blockOf link h =
  rpcCall link "getblock" [A.String (blockHashToHex h), A.Number 0] >>= \case
    Left e | code e == Just (-5) -> return Nothing
    Right (A.String hex) | Just bytes <- decodeHex hex, Right b <- decode bytes -> return (Just b)
    other -> unexpected "getblock" (B.take 200 . cs . show <$> other)

-- | Whether the node is one that the store can follow: of the store's
-- network, by its first block and by the node it is, and not pruned:
-- what it says of its chain, with why it cannot be followed, for an
-- operator, if it cannot. A node that does not answer throws.
--
-- The first block tells the main network from the test networks. Bitcoin
-- and Bitcoin Cash share their first blocks, so the node is told by its
-- user agent too, as @nodeKindOf@ of haskoin-core reads it: @\/Satoshi:@
-- for Bitcoin Core, which a store of Bitcoin follows, and
-- @\/Bitcoin Cash Node:@, which a store of Bitcoin Cash follows.
checkNode :: NodeLink -> IO (ChainInfo, Maybe Text)
checkNode link = do
  info <- chainInfo link
  first <- result link "getblockhash" [A.Number 0] >>= hashIn "getblockhash"
  agent <-
    result link "getnetworkinfo" [] >>= \case
      A.Object o | Just (A.String a) <- KeyMap.lookup "subversion" o -> return a
      other -> unexpected "getnetworkinfo" other
  let net = link.config.net
      cash = isJust net.cashAddrPrefix
      kind
        | "/Satoshi:" `T.isPrefixOf` agent = Just False
        | "/Bitcoin Cash Node:" `T.isPrefixOf` agent = Just True
        | otherwise = Nothing
  return . (info,) $
    if
      | first /= headerHash net.genesisHeader ->
          Just (T.unwords ["The node is on another network: its first block is", blockHashToHex first])
      | kind /= Just cash ->
          Just (T.unwords ["The node", agent, "is not a node of", T.pack net.name])
      | info.pruned ->
          Just "The node is pruned: it does not have every block that the store may need"
      | otherwise -> Nothing

-- | Keep the link up, forever: run a session, and when it ends, say why
-- (once for each time that the link goes down), wait 'rpcWait', and run
-- another. The wait runs only while the link is down: a session that is
-- up does not return until a call of the RPC fails or the subscription
-- ends.
keepLinked :: NodeLink -> IO () -> IO a
keepLinked link session = do
  -- the count of sessions that came up, when the link was last said down
  saidAt <- newIORef (-1)
  forever $ do
    r <- tryAny session
    atomically (writeTVar link.zmqUp False)
    ups <- readTVarIO link.ups
    said <- readIORef saidAt
    rpc <- readTVarIO link.rpcUp
    when (said /= ups) . logAt LevelWarn link.config.logger $
      "The link to the node is down"
        <> either (\e -> ": " <> cs (show e)) (const "") r
        <> (if rpc then "" else " (the RPC does not answer)")
        <> ". Trying it again every "
        <> T.pack (show (link.config.rpcWait `div` 1000))
        <> " ms"
    writeIORef saidAt ups
    threadDelay link.config.rpcWait

-- | Subscribe to what the node publishes, telling each thing heard; the
-- link's ZeroMQ is up from the moment that the subscription is made. It
-- does not return: it ends with an exception when the connection does.
subscribe :: NodeLink -> (Heard -> IO ()) -> IO a
subscribe link tell =
  hearNode link.config.zmq heard `finally` atomically (writeTVar link.zmqUp False)
  where
    -- the first thing heard is that nothing before was: the subscription
    -- is made
    heard h = do
      was <- atomically $ do
        up <- readTVar link.zmqUp
        unless up (writeTVar link.zmqUp True >> modifyTVar' link.ups (+ 1))
        return up
      unless was $
        logAt LevelInfo link.config.logger "The link to the node is up: its RPC answers, and it is subscribed to"
      tell h

-- | Wait until a call of the RPC fails: the end of a session.
awaitDown :: NodeLink -> STM ()
awaitDown link = readTVar link.rpcUp >>= check . not

-- | A request of @\/health@ asks for a probe: the answer of @\/health@ does
-- not wait for it, and reads the state of the link as it is now.
nodeAsked :: NodeLink -> IO ()
nodeAsked link = atomically (writeTVar link.asked True)

-- | Make the probes that @\/health@ asks for, forever, each a call of
-- @getblockchaininfo@ within 'rpcServerTimeout', and give what the node
-- said to the action. A probe that fails has marked the RPC down, which
-- ends the session ('awaitDown').
probing :: NodeLink -> (ChainInfo -> IO ()) -> IO a
probing link said = forever $ do
  atomically (readTVar link.asked >>= check >> writeTVar link.asked False)
  r <- tryAny (chainInfo link)
  atomically (modifyTVar' link.probes (+ 1))
  either (const (return ())) said r

-- | Wait for the next probe to be made.
awaitProbe :: NodeLink -> IO ()
awaitProbe link = do
  n <- readTVarIO link.probes
  atomically (readTVar link.probes >>= check . (> n))
