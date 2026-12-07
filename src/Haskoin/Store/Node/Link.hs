{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Node.Link
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The link of a store to the node that it follows: the calls of its RPC,
-- the subscription to its ZeroMQ sockets, one or several
-- ("Haskoin.Store.Node.Topics"), and whether each is up now.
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
--    Bitcoin Cash Node. No event says that a node that stopped is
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
-- = The clients of haskoin-core
--
-- The calls are those of the client of the JSON-RPC of haskoin-core
-- ("Haskoin.Bitcoind.Rpc"), each a typed method, sent in batches
-- ('rpcBatch'), with the bound of a call and the state of the link added
-- here. The methods that haskoin-core lacks, and the list of all the
-- methods that the store calls, are in "Haskoin.Store.Node.Rpc". What the
-- node publishes is read by the subscriber of haskoin-core
-- ("Haskoin.Bitcoind.Zmq"), and said to the store in its own words
-- ('Heard', 'hearNode').
module Haskoin.Store.Node.Link
  ( -- * The link
    LinkConfig (..),
    NodeLink (..),
    newNodeLink,
    NodeDown (..),

    -- * Calls
    rpcBatch,
    rpcCall,
    bestSeen,
    seenOf,
    headerAt,
    chainWork,
    bestWork,
    hashesAt,
    unexpected,

    -- * The node to follow
    checkNode,

    -- * What the node publishes
    Heard (..),
    hearNode,
    ZmqEnded (..),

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
import Control.Concurrent.Async (race)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    check,
    flushTQueue,
    modifyTVar',
    newTQueueIO,
    newTVarIO,
    readTQueue,
    readTVar,
    readTVarIO,
    swapTVar,
    writeTQueue,
    writeTVar,
  )
import Control.Exception (Exception, throwIO)
import Control.Monad (forever, unless, when)
import Data.ByteString (ByteString)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty)
import Data.Maybe (isJust)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Void (Void, absurd)
import Numeric (readHex)
import Haskoin
  ( BlockHash,
    BlockHeader,
    BlockHeight,
    Network (..),
    TxHash,
    blockHashToHex,
    headerHash,
  )
import Haskoin.Bitcoind.Endpoint (Endpoint)
import Haskoin.Bitcoind.Rpc
  ( Batch,
    ChainInfo (..),
    HeaderInfo (..),
    Method,
    NetworkInfo (..),
    NodeKind (..),
    RpcConfig,
    RpcError (..),
    getBestBlockHash,
    getBlockHash,
    getBlockHeader,
    getBlockHeaderInfo,
    getBlockchainInfo,
    getNetworkInfo,
    nodeKindOf,
    one,
    runBatch,
  )
import Haskoin.Bitcoind.Rpc.Protocol (batchCalls)
import Haskoin.Bitcoind.Zmq
  ( Continuity (..),
    Message (..),
    Notice (..),
    SequenceChange,
    Topic (..),
    ZmqEvent (..),
    describeZmqEnd,
    zmqConnect,
  )
import Haskoin.Store.Exception (finally, tryAny)
import Haskoin.Store.Follow (Seen (..))
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Node.Rpc (RpcFailure (..), describeCallFailure)
import System.Timeout (timeout)

-- | What the link needs.
data LinkConfig = LinkConfig
  { net :: !Network,
    -- | where the node's RPC answers and with what credentials
    -- (@--node-rpc@, @--node-rpc-socket@:
    -- 'Haskoin.Store.Node.Rpc.parseRpcUrl')
    rpc :: !RpcConfig,
    -- | where the node publishes, and which topics at each address: one
    -- connection to each, the link's subscription made once all are
    -- ('hearNode')
    zmq :: !(NonEmpty (Endpoint, [Topic])),
    -- | how long the link waits before it is tried again, while it is
    -- down, in microseconds: one second, as @bitcoin-cli -rpcwait@ (see
    -- the head of the module)
    rpcWait :: !Int,
    -- | how long a call of the RPC is given, in microseconds: the 30
    -- seconds of the node's @-rpcservertimeout@ (see the head of the
    -- module, and 'Haskoin.Store.Node.Rpc.rpcServerTimeout')
    rpcServerTimeout :: !Int,
    logger :: !Logger
  }

-- | The link to the node, and whether each connection is up now.
data NodeLink = NodeLink
  { config :: !LinkConfig,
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
  rpcUp <- newTVarIO False
  zmqUp <- newTVarIO False
  synced <- newTVarIO False
  asked <- newTVarIO False
  probes <- newTVarIO 0
  ups <- newTVarIO 0
  return NodeLink {config, rpcUp, zmqUp, synced, asked, probes, ups}

-- | The node did not answer a call within 'rpcServerTimeout'.
newtype NodeDown = NodeDown Text
  deriving (Show)

instance Exception NodeDown

-- | Calls of the RPC in one batch, within 'rpcServerTimeout', each with
-- its result or the error that the node gave for it. A request that gets
-- no answer that can be read, or none in time, marks the RPC down and
-- throws: t'NodeDown' when the time ran out, t'RpcFailure' otherwise, with
-- a sentence that names the methods asked
-- ('Haskoin.Store.Node.Rpc.describeCallFailure'). One that does marks it
-- up.
--
-- So a node that says no, to one call or to all, is believed, and a node
-- that does not answer says nothing: a refusal of the whole request (a
-- method that @-rpcwhitelist@ forbids, a wrong password, a node that is
-- starting) is a failure of the link, whose log says which. The call that
-- marks the RPC down logs why, once: whichever thread made it (the
-- follower, the mirror, a probe of @\/health@) may not log its failure.
rpcBatch :: NodeLink -> Batch a -> IO a
rpcBatch link b = do
  r <- timeout link.config.rpcServerTimeout (runBatch link.config.rpc b)
  case r of
    Just (Right answers) -> atomically (writeTVar link.rpcUp True) >> return answers
    Nothing -> do
      let why = T.unwords ["The node did not answer", names, "within", bound]
      down why >> throwIO (NodeDown why)
    Just (Left e) -> do
      let why = describeCallFailure (map fst (batchCalls b)) e
      down why >> throwIO (RpcFailure why)
  where
    down why = do
      was <- atomically (swapTVar link.rpcUp False)
      when was (logAt LevelWarn link.config.logger ("The RPC of the node is down: " <> why))
    names = T.intercalate ", " (map fst (batchCalls b))
    bound = T.pack (show (link.config.rpcServerTimeout `div` 1000000)) <> " seconds"

-- | One call: its result, or the error that the node gave for it.
rpcCall :: NodeLink -> Method a -> IO (Either RpcError a)
rpcCall link m = rpcBatch link (one m)

-- | One call whose error is a failure.
result :: NodeLink -> Text -> Method a -> IO a
result link name m = rpcCall link m >>= either (unexpected name) return

-- | An answer of the node that the store cannot use, as a failure that
-- names the method.
unexpected :: (Show v) => Text -> v -> IO a
unexpected name v = throwIO (RpcFailure ("Unexpected answer to " <> name <> ": " <> T.pack (take 200 (show v))))

-- | @getblockchaininfo@, whose answer also says whether the node is out
-- of its initial block download ('synced').
chainInfo :: NodeLink -> IO ChainInfo
chainInfo link = do
  info <- result link "getblockchaininfo" getBlockchainInfo
  atomically (writeTVar link.synced (not info.initialBlockDownload))
  return info

-- | Whether an error is the node's word that it has no such block or
-- transaction (@RPC_INVALID_ADDRESS_OR_KEY@, -5, in both nodes).
notFound :: RpcError -> Bool
notFound = \case
  RpcNodeError (-5) _ -> True
  _ -> False

-- | What the node says of a block (@getblockheader@ with @verbose@):
-- 'Nothing' for a block that it does not have.
seenOf :: NodeLink -> BlockHash -> IO (Maybe Seen)
seenOf link h =
  rpcCall link (getBlockHeaderInfo h) >>= \case
    Left e | notFound e -> return Nothing
    Right i -> return (Just Seen {hash = i.hash, height = i.height, onBest = i.confirmations >= 1})
    Left e -> unexpected "getblockheader" e

-- | The node's best block (@getbestblockhash@), as the node says of it.
-- The node may move between the two calls: what it says of the block is
-- what the walk reads ("Haskoin.Store.Follow").
bestSeen :: NodeLink -> IO Seen
bestSeen link = do
  best <- result link "getbestblockhash" getBestBlockHash
  seenOf link best >>= \case
    Just s -> return s
    -- a block that the node named and then forgot: the node took it
    -- back, and its best block is one below
    Nothing -> bestSeen link

-- | The height of a block and the work of the chain up to it, as the node
-- says them (@getblockheader@, its @chainwork@), if the node has the
-- block: what a member of a fleet votes with
-- ("Haskoin.Store.Fleet", @vote@). The store never works the figure out:
-- the node's is the one that its choice of chain follows.
chainWork :: NodeLink -> BlockHash -> IO (Maybe (BlockHeight, Integer))
chainWork link h =
  rpcCall link (getBlockHeaderInfo h) >>= \case
    Left e | notFound e -> return Nothing
    Right i -> case readHex (T.unpack i.chainWork) of
      [(work, "")] -> return (Just (i.height, work))
      _ -> fail ("The node's chainwork of " <> T.unpack (blockHashToHex h) <> " is not a number: " <> show i.chainWork)
    Left e -> unexpected "getblockheader" e

-- | The node's best block (@getbestblockhash@), with its height and work
-- ('Haskoin.Store.Node.Link.chainWork'). The node may move between the two calls; a block that it
-- named and then forgot is asked for again.
bestWork :: NodeLink -> IO (BlockHash, (BlockHeight, Integer))
bestWork link = do
  best <- result link "getbestblockhash" getBestBlockHash
  chainWork link best >>= \case
    Just w -> return (best, w)
    Nothing -> bestWork link

-- | The header of a block that the node has, if it has it.
headerAt :: NodeLink -> BlockHash -> IO (Maybe BlockHeader)
headerAt link h =
  rpcCall link (getBlockHeader h) >>= \case
    Left e | notFound e -> return Nothing
    Right header -> return (Just header)
    Left e -> unexpected "getblockheader" e

-- | The hashes of the best chain at heights, in one batch, up to the first
-- height that the node does not have (@RPC_INVALID_PARAMETER@, -8).
hashesAt :: NodeLink -> [BlockHeight] -> IO [BlockHash]
hashesAt link hs = rpcBatch link (traverse (one . getBlockHash) hs) >>= go
  where
    go = \case
      [] -> return []
      Right h : rest -> (h :) <$> go rest
      Left (RpcNodeError (-8) _) : _ -> return []
      Left e : _ -> unexpected "getblockhash" e

-- | Whether the node is one that the store can follow: of the store's
-- network, by its first block and by the node it is, and not pruned:
-- what it says of its chain, with why it cannot be followed, for an
-- operator, if it cannot. A node that does not answer throws.
--
-- The first block tells the main network from the test networks. Bitcoin
-- and Bitcoin Cash share their first blocks, so the node is told by its
-- user agent too ('Haskoin.Bitcoind.Rpc.nodeKindOf'): @\/Satoshi:@ for
-- Bitcoin Core, which a store of Bitcoin follows, and
-- @\/Bitcoin Cash Node:@, which a store of Bitcoin Cash follows.
checkNode :: NodeLink -> IO (ChainInfo, Maybe Text)
checkNode link = do
  info <- chainInfo link
  first <- result link "getblockhash" (getBlockHash 0)
  agent <- result link "getnetworkinfo" getNetworkInfo
  let net = link.config.net
      wanted = if isJust net.cashAddrPrefix then BitcoinCashNode else BitcoinCore
  return . (info,) $
    if
      | first /= headerHash net.genesisHeader ->
          Just (T.unwords ["The node is on another network: its first block is", blockHashToHex first])
      | nodeKindOf agent /= Just wanted ->
          Just (T.unwords ["The node", agent.subversion, "is not a node of", T.pack net.name])
      | info.pruned ->
          Just "The node is pruned: it does not have every block that the store may need"
      | otherwise -> Nothing

-- | What the store hears of its node.
data Heard
  = -- | the node took these transactions, or a block that became the tip
    -- has them
    HeardTxs ![TxHash]
  | -- | a block became the tip of the node
    HeardBlock !BlockHash
  | -- | what the node published on @sequence@, in the order in which it
    -- came: Bitcoin Core only, and only if it publishes that topic
    -- (@-zmqpubsequence@) where it publishes the others
    HeardSequence ![SequenceChange]
  | -- | the node took a double-spend proof for this transaction of its
    -- mempool (@hashds@): Bitcoin Cash Node only, and only if it publishes
    -- that topic (@-zmqpubhashds@)
    HeardProof !TxHash
  | -- | the next message heard of this topic is its first since the
    -- subscription was made: its counter can be any number, so what was
    -- lost before it cannot show. Said once a topic in a subscription,
    -- before the message (or the run of messages) that it comes with.
    HeardFirst !ByteString
  | -- | something may not have been heard: the subscription was just
    -- made ('Nothing'), or the counter of this topic skipped. Only a
    -- reading of the mempool of the node brings back what was lost. The
    -- topic is said because a loss matters only to those who hear that
    -- topic: Bitcoin Core publishes @hashtx@ for every transaction of a
    -- block that it connects, thousands at once, more than its socket
    -- keeps, and a loss there says nothing of @sequence@, which has a
    -- counter of its own and is all that the mirror hears on that node
    Missed !(Maybe ByteString)
  deriving (Eq, Show)

-- | The subscription to the node ended, with how, as
-- 'Haskoin.Bitcoind.Zmq.describeZmqEnd' says it.
newtype ZmqEnded = ZmqEnded Text
  deriving (Show)

instance Exception ZmqEnded

-- | What the reader of the socket hands to the thread that tells, in the
-- order in which it came: a message, with before it what its counter
-- says when it does not follow the last of its topic.
data Item
  = -- | the first message of a topic in the subscription comes next
    FirstOf !ByteString
  | -- | messages of this topic were lost, or the subscription was just
    -- made ('Nothing')
    Lost !(Maybe ByteString)
  | Body !Notice

-- | Subscribe to the transactions and blocks of a node (@hashtx@,
-- @hashblock@), to its changes of chain and mempool (@sequence@, which
-- Bitcoin Cash Node does not have and does not publish), and to its
-- double-spend proofs (@hashds@, which Bitcoin Core does not have), with
-- the subscriber of haskoin-core ('Haskoin.Bitcoind.Zmq.zmqConnect'), and
-- say what is heard. It does not return, and ends with t'ZmqEnded' when
-- a connection does: the caller makes it again.
--
-- A node may publish its topics on several addresses
-- ('Haskoin.Bitcoind.Zmq.Discover.discoverZmq' gives one a topic): there
-- is one connection to each address, for the topics that it carries, all
-- at once, and the first that ends ends them all. Each topic is heard on
-- one connection, so its counter tells its losses as with one address.
-- Messages of topics on two addresses come in no fixed order between
-- them, as messages of two topics come in no fixed order in what the
-- store does with them: a block is asked of the RPC whatever said it.
--
-- The ids of transactions are given together when they come together, at
-- most a thousand at once: a block that becomes the tip publishes every
-- transaction that it has, thousands in one go, and the path into the pool
-- asks the pool about a thousand ids in one question, or about one. The
-- changes of @sequence@ are given together the same way, and apart from
-- the ids: each of the two is in the order in which it came, and a block
-- or a loss comes after what came before it.
--
-- 'Missed' is said first, once every connection is made
-- ('Haskoin.Bitcoind.Zmq.Subscribed'), since what the node took before
-- was not heard; what a connection hears before the last is made is kept
-- and said after it, in its order. 'Missed' is said again whenever the
-- counter of a topic skipped ('Haskoin.Bitcoind.Zmq.Skipped'), with that
-- topic.
-- 'HeardFirst' comes before the first message of each topic
-- ('Haskoin.Bitcoind.Zmq.FirstOfTopic'), whose counter has no last to
-- follow. A message that cannot be read is counted by the subscriber, and
-- said to nobody.
hearNode :: Network -> NonEmpty (Endpoint, [Topic]) -> (Heard -> IO ()) -> IO a
hearNode net addresses tell = do
  queue <- newTQueueIO
  -- the connections made so far, and what came before the last was
  made <- newTVarIO (0 :: Int)
  early <- newTVarIO []
  let total = length addresses
      put item = do
        n <- readTVar made
        if n < total then modifyTVar' early (item :) else writeTQueue queue item
      deliver = \case
        Subscribed -> atomically $ do
          n <- (+ 1) <$> readTVar made
          writeTVar made n
          when (n == total) $ do
            writeTQueue queue (Lost Nothing)
            kept <- readTVar early
            writeTVar early []
            mapM_ (writeTQueue queue) (reverse kept)
        Received m -> atomically $ do
          case m.continuity of
            FirstOfTopic -> put (FirstOf m.topic)
            Skipped _ -> put (Lost (Just m.topic))
            Follows -> return ()
          either (const (return ())) (put . Body) m.notice
        Ended _ -> return ()
      -- what waits, in the order in which it came: runs of transactions
      -- and of changes of the sequence together, a block or a loss by
      -- itself
      batches :: IO Void
      batches = forever (atomically takeAll >>= go [] [])
      -- Everything that is in the queue, in one transaction, or the next
      -- message once there is one ('readTQueue' retries on an empty
      -- queue). No message is lost to the wait: one that came before it
      -- is in the queue, and one that comes during it wakes it. A burst
      -- is gathered by what the store does with the batch before: what
      -- the node sends meanwhile waits in the queue, and is the next
      -- batch. A sleep after the first message of a batch, to gather what
      -- comes within that time, would be a wait that nothing needs, which
      -- the first transaction after a quiet time would pay in full.
      takeAll = (:) <$> readTQueue queue <*> flushTQueue queue
      go txs evs [] = flush txs evs
      go txs evs (item : items) = case item of
        FirstOf t -> flush txs evs >> tell (HeardFirst t) >> go [] [] items
        Body (TxHashNotice t)
          | length txs >= 999 -> flush (t : txs) evs >> go [] [] items
          | otherwise -> go (t : txs) evs items
        Body (BlockHashNotice b) -> flush txs evs >> tell (HeardBlock b) >> go [] [] items
        Body (DoubleSpendHashNotice t) -> flush txs evs >> tell (HeardProof t) >> go [] [] items
        Body (SequenceNotice e)
          | length evs >= 999 -> flush txs (e : evs) >> go [] [] items
          | otherwise -> go txs (e : evs) items
        Lost t -> flush txs evs >> tell (Missed t) >> go [] [] items
        Body _ -> go txs evs items
      flush txs evs = do
        unless (null txs) (tell (HeardTxs (reverse txs)))
        unless (null evs) (tell (HeardSequence (reverse evs)))
      connection (address, topics) = zmqConnect net address topics deliver
      -- the end of the first connection that ends
      firstEnd = foldr1 (\a b -> either id id <$> race a b) (fmap connection addresses)
  race batches firstEnd >>= \case
    Left v -> absurd v
    Right end -> throwIO (ZmqEnded (describeZmqEnd end))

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
  hearNode link.config.net link.config.zmq heard `finally` atomically (writeTVar link.zmqUp False)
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
