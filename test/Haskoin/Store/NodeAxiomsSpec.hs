-- |
-- Module      : Haskoin.Store.NodeAxiomsSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the mirror of a node's mempool assumes of the node
-- (@docs\/mempool-mirror.md@, "What is assumed"), checked against Bitcoin
-- Core and Bitcoin Cash Node in Podman: what it publishes over ZeroMQ, and
-- what its RPC answers.
--
-- The model checker of the mirror ("Haskoin.Store.Mirror.Model") takes
-- these for granted: they are what the world is assumed to do, and no
-- proof can establish them. A test against the real program can at least
-- catch the day one of them stops being true, with a new release of a
-- node.
module Haskoin.Store.NodeAxiomsSpec (spec) where

import Control.Concurrent (MVar, forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.Async (concurrently_, wait, withAsync)
import Control.Concurrent.STM (TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket, finally)
import Control.Monad (forM_, forever, unless, void)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Foldable (toList)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (elemIndex, sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (isJust, mapMaybe)
import Data.Serialize (encode)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin
  ( TxHash (..),
    blockHashToHex,
    doubleSHA256,
    encodeHex,
    txHash,
    txHashToHex,
  )
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), password)
import Haskoin.Bitcoind.Zmq
  ( Message (..),
    Notice (..),
    SequenceChange (..),
    Topic (..),
    ZmqEvent (..),
    parseZmqAddress,
    zmqConnect,
  )
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.Integration.Wait (holdsWithin)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.MempoolSpec (Bed (..), chainOf, converges, fund, send, submit, withMemberIn, withNodeBed)
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Mirror.Node (NodeTx (..), PoolRead (..), fetchTxs, readPool)
import Haskoin.Store.Node.Link (LinkConfig (..), NodeLink, newNodeLink)
import Haskoin.Store.Node.Rpc (RpcFailure (..))
import Network.Socket
  ( Family (..),
    ShutdownCmd (..),
    SockAddr (..),
    SocketType (..),
    accept,
    bind,
    close,
    connect,
    defaultProtocol,
    socketPort,
    tupleToHostAddress,
  )
import Network.Socket qualified as Socket
import Network.Socket.ByteString (recv, sendAll)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  do
    forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
      let on what = describe (name kind <> " " <> what)
      -- the RPC asked differs (@getrawmempool@ with or without its
      -- sequence number), and so does the sign of a block taken back
      on "asked for its mempool over its RPC"
        $ it
          ( unwords
              [ "gives all of it, the transactions asked for with the time it took each, and its word for one it",
                "has not, and is asked for the bytes of none that a block confirms while the fetch is on its way"
              ]
          )
        $ withNodeBed kind (overRpc kind)
      on "told to forget a block of a coinbase alone" $
        it "publishes no new tip, but the id of the coinbase, and on Bitcoin Core the block disconnected (F3)" $
          withNodeBed kind (forgets kind)
    -- the store hears @hashtx@ only from Bitcoin Cash Node: from Bitcoin
    -- Core it hears @sequence@, whose counter "Haskoin.Store.MirrorNodeSpec"
    -- checks when a message is lost
    describe "Bitcoin Cash Node publishes over ZeroMQ" $
      it "the id of each transaction that it takes and the hash of each new tip, with a counter (F2)" $
        withNodeBed BitcoinCashNode publishes
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | F2. A subscriber of the node's ZeroMQ socket hears the id of a
-- transaction when the node takes it, and again when a block that has it
-- becomes the tip; and the hash of that block. The ids and the hash are
-- in the order in which the RPC writes them. Each topic has a counter that
-- goes up by one with each message, which is how a subscriber knows that
-- it lost one.
--
-- The store reads this with the subscriber of haskoin-core
-- ("Haskoin.Bitcoind.Zmq"), so this is also the test of that client
-- against the library of ZeroMQ that the nodes are built with, as the
-- store subscribes.
publishes :: Bed -> IO ()
publishes bed = do
  roots <- fund bed 2
  heard <- newIORef []
  ready <- newEmptyMVar
  where' <- either (fail . T.unpack) return (parseZmqAddress (T.pack bed.node.zmq))
  let listen = zmqConnect bed.net where' [HashTx, HashBlock] (record heard ready)
      of' t = filter ((== t) . (.topic)) . reverse <$> readIORef heard
      -- until so many messages of a topic were heard, for ten seconds
      until' t n = do
        got <- holdsWithin 10 ((>= n) . length <$> of' t)
        unless got $ expectationFailure ("Not " <> show n <> " messages of " <> show t)
  withAsync listen $ \_ -> do
    timeout 10000000 (takeMVar ready) >>= maybe (expectationFailure "No subscription to the node") return
    -- A publisher takes a moment to act on a subscription, and a node
    -- publishes a block a moment after it finds it: the last block that
    -- paid for this test may be published only now. On a Unix socket the
    -- subscription is there at once, and it was heard, where behind a
    -- bridge of TCP it never was. What came so far is not what the test
    -- sends.
    hearsNode bed heard
    writeIORef heard []
    case concatMap (chainOf 1) roots of
      [a, b] -> do
        send bed a
        send bed b
        until' "hashtx" 2
        taken <- of' "hashtx"
        -- as the RPC writes an id: the reverse of its bytes
        sort (map body taken) `shouldBe` sort [B.reverse (encode (txHash t)) | t <- [a, b]]
        block : _ <- generateTo bed.node 1 bed.miner
        until' "hashblock" 1
        tips <- of' "hashblock"
        map (encodeHex . body) tips `shouldBe` [block]
        -- the block has both, and a coinbase: each is published again
        until' "hashtx" 5
        all' <- of' "hashtx"
        length (filter ((`elem` map body taken) . body) all') `shouldBe` 4
        -- each message is the one after the last of its topic
        let numbers = map (.counter) all'
        zipWith (-) (drop 1 numbers) numbers `shouldSatisfy` all (== 1)
      _ -> expectationFailure "Not two transactions"

-- | F3. A node told to forget its tip (@invalidateblock@), a block that
-- holds its coinbase alone, connects no block and publishes no
-- @hashblock@. It publishes the id of each transaction of the block that
-- it disconnects, the coinbase too, on @hashtx@; and Bitcoin Core says
-- that block disconnected on @sequence@ (@D@), which Bitcoin Cash Node
-- does not have. A store that follows its node hears a forced disconnect
-- by these ("Haskoin.Store.Follower"), and this is also the test of
-- 'sequenceEvent' against what Bitcoin Core publishes.
--
-- A store follows the node all along, and must take the block back at
-- once, with no request of @\/health@, whose probe would wake it: the test
-- times how long the store takes, from the forgetting to the block of the
-- store being the node's again. It was @forgotten@ of
-- "Haskoin.Store.MempoolSpec", a pod of its own on each node.
forgets :: NodeKind -> Bed -> IO ()
forgets kind bed = withRamDir $ \dir -> do
  heard <- newIORef []
  ready <- newEmptyMVar
  where' <- either (fail . T.unpack) return (parseZmqAddress (T.pack bed.node.zmq))
  -- an output that a transaction after the forgetting spends
  roots <- fund bed 1
  let topics = [HashTx, HashBlock, Sequence]
      listen = zmqConnect bed.net where' topics (record heard ready)
  withAsync listen $ \_ -> do
    timeout 10000000 (takeMVar ready) >>= maybe (expectationFailure "No subscription to the node") return
    -- a publisher takes a moment to act on a subscription
    hearsNode bed heard
    withMemberIn bed dir $ \_ server -> do
      -- what the mempool has goes into a first block, so that the second
      -- holds its coinbase alone
      void (generateTo bed.node 1 bed.miner)
      only <-
        generateTo bed.node 1 bed.miner >>= \case
          [h] -> return h
          hs -> fail ("Unexpected blocks found: " <> show (length hs))
      coinbase <-
        rpc bed.node "getblock" [String only] >>= \case
          Object o | Just (Array txs) <- KeyMap.lookup "tx" o, [String c] <- toList txs -> return c
          _ -> fail "Not a block of a coinbase alone"
      -- the blocks are published a moment after they are found: what came
      -- so far is not of the forgetting
      heardOnce <- holdsWithin 10 (heardBlock only coinbase <$> readIORef heard)
      unless heardOnce $ expectationFailure "The block of a coinbase alone was not heard"
      writeIORef heard []
      converges bed server 120
      told <- getPOSIXTime
      void (rpc bed.node "invalidateblock" [String only])
      converges bed server 10
      back <- getPOSIXTime
      hPutStrLn stderr ("The store took the forgotten block back " <> show (back - told) <> " after the node")
      -- All that the node publishes of the forgetting is in its socket once
      -- it has handed over what it had to publish; then a transaction that
      -- it takes, which it publishes after that, marks the end of it.
      void (rpc bed.node "syncwithvalidationinterfacequeue" [])
      marker <- case concatMap (chainOf 1) roots of
        [m] -> m <$ send bed m
        _ -> fail "Not one transaction"
      let markedIn = elemIndex (B.reverse (encode (txHash marker))) . map body
      marked <- holdsWithin 10 (isJust . markedIn . reverse <$> readIORef heard)
      unless marked $ expectationFailure "The node's transaction after the forgetting was not heard"
      msgs <- reverse <$> readIORef heard
      let forgetting = maybe msgs (`take` msgs) (markedIn msgs)
          of' t = filter ((== t) . (.topic)) forgetting
          txs = of' "hashtx"
          tips = of' "hashblock"
      length tips `shouldBe` 0
      let events = mapMaybe change (of' "sequence")
      case kind of
        -- one event, and of no other block: no block was connected
        BitcoinCore -> [blockHashToHex h | BlockDisconnected h <- events] `shouldBe` [only]
        BitcoinCashNode -> length events `shouldBe` 0
      -- as the RPC writes an id: the reverse of its bytes
      map (encodeHex . body) txs `shouldBe` [coinbase]

-- | Make the node publish, until a subscriber hears it: a block, found
-- again until both its hash and the id of its coinbase are heard, which
-- the node publishes as it connects it. A publisher of ZeroMQ acts on a
-- subscription a moment after it is made, and drops what it publishes
-- before; and what the node published before the block that is heard has
-- all come by then, since one socket carries the messages of every topic,
-- in their order. A wait of a second stood for this before: on a machine
-- that runs twenty tests at once it is not a bound, and it is a second.
hearsNode :: Bed -> IORef [Message] -> IO ()
hearsNode bed heard =
  timeout 30000000 go >>= maybe (expectationFailure "The subscriber hears nothing of the node") return
  where
    go = do
      block <-
        generateTo bed.node 1 bed.miner >>= \case
          [h] -> return h
          hs -> fail ("Unexpected blocks found: " <> show (length hs))
      coinbase <-
        rpc bed.node "getblock" [String block] >>= \case
          Object o | Just (Array txs) <- KeyMap.lookup "tx" o, String c : _ <- toList txs -> return c
          _ -> fail "Not a block with a coinbase"
      heardIt <- holdsWithin 1 (heardBlock block coinbase <$> readIORef heard)
      unless heardIt go

-- | Whether messages have the hash of a block and the id of its coinbase,
-- both as the RPC writes them.
heardBlock :: Text -> Text -> [Message] -> Bool
heardBlock block coinbase ms = any (said "hashblock" block) ms && any (said "hashtx" coinbase) ms
  where
    said t h m = m.topic == t && encodeHex (body m) == h

-- | Keep each message heard, newest first, and say when the subscription
-- is made.
record :: IORef [Message] -> MVar () -> ZmqEvent -> IO ()
record heard ready = \case
  Subscribed -> putMVar ready ()
  Received m -> modifyIORef' heard (m :)
  Ended _ -> return ()

-- | The hash of a message of @hashtx@ or @hashblock@ in the order in which
-- the RPC writes it: the reverse of its bytes. Empty for any other.
body :: Message -> ByteString
body m = case m.notice of
  Right (TxHashNotice h) -> B.reverse (encode h)
  Right (BlockHashNotice h) -> B.reverse (encode h)
  _ -> B.empty

-- | The change of a message of @sequence@.
change :: Message -> Maybe SequenceChange
change m = case m.notice of
  Right (SequenceNotice c) -> Just c
  _ -> Nothing

-- | What the mirror of a node's mempool assumes of the RPC of the node
-- ("Haskoin.Store.Mirror.Node", @docs\/mempool-mirror.md@, A3 and A4): it
-- gives the id of every transaction of the mempool, each after those that
-- it spends from; asked for transactions, it gives each that it has and
-- says of one that it never had that it has it not. And a node that does
-- not answer, or does not let the store in, is an exception: it is never
-- taken for an empty mempool, or for a transaction that is gone. A node
-- whose @-rpcwhitelist@ leaves out a method that the store calls answers
-- 403, and the failure names the method and the whitelist.
--
-- The store calls the node as the user @store@, which the node lets call
-- the methods of the README's list and no other
-- ("Haskoin.Store.Integration.Node"); the user @narrow@ is let call the
-- same but @getrawmempool@.
overRpc :: NodeKind -> Bed -> IO ()
overRpc kind bed = do
  roots <- fund bed 3
  let chains = map (chainOf 5) roots
      chain = case kind of
        BitcoinCore -> Mirror.BitcoinCore
        BitcoinCashNode -> Mirror.BitcoinCashNode
  submit bed chains
  link <- linkTo "store" bed.node.rpcSecret bed.node.rpcEndpoint
  got <- readPool link chain
  let named = got.ids
      sequenced = got.sequence
  has <- rawMempool bed.node
  -- the best block read before and after the ids, in the same batch
  best <- bestBlockHash bed.node
  (blockHashToHex got.before, blockHashToHex got.after) `shouldBe` (best, best)
  length named `shouldBe` 15
  Set.fromList (map txHashToHex named) `shouldBe` Set.fromList has
  -- the mempool sequence of Bitcoin Core, read with the ids
  isJust sequenced `shouldBe` (kind == BitcoinCore)
  -- each after those it spends from, as a peer names them (A5)
  forM_ chains $ \c -> do
    let places = mapMaybe ((`elemIndex` named) . txHash) c
    places `shouldBe` sort places
  let mine = map txHash (concat chains)
      never = TxHash (doubleSHA256 ("never sent" :: ByteString))
      asked = take 2 mine <> [never] <> drop 13 mine
  found <- fetchTxs link asked
  map (fmap (fmap (txHash . (.tx)))) found
    `shouldBe` zip asked (map Just (take 2 mine) <> [Nothing] <> map Just (drop 13 mine))
  -- each with the time at which the node took it into its mempool
  forM_ [(h, n) | (h, Just n) <- found] $ \(h, n) -> do
    entry <- rpc bed.node "getmempoolentry" [String (txHashToHex h)]
    field "time" entry `shouldBe` Just (Number (fromIntegral n.time))
  -- nobody listens
  deaf <- linkTo "store" bed.node.rpcSecret (TcpEndpoint "127.0.0.1" 1)
  readPool deaf chain `shouldThrow` anyException
  fetchTxs deaf asked `shouldThrow` anyException
  -- the node does not know the account
  stranger <- linkTo "store" "other" bed.node.rpcEndpoint
  readPool stranger chain `shouldThrow` \(RpcFailure why) -> "HTTP 401" `T.isInfixOf` why
  fetchTxs stranger asked `shouldThrow` \(RpcFailure _) -> True
  -- the node lets the account call some methods only: the failure names
  -- what was asked, and what to do
  narrow <- linkTo "narrow" bed.node.rpcSecret bed.node.rpcEndpoint
  fetchTxs narrow asked >>= \answers -> length answers `shouldBe` length asked
  readPool narrow chain `shouldThrow` \(RpcFailure why) ->
    all (`T.isInfixOf` why) ["getrawmempool", "HTTP 403", "-rpcwhitelist", "README"]
  overtaken bed (linkTo "store" bed.node.rpcSecret) mine
  where
    linkTo user pass endpoint =
      newNodeLink
        LinkConfig
          { net = bed.net,
            rpc = RpcConfig {endpoint, credentials = UserPassword user (password (T.pack pass))},
            zmq = (UnixEndpoint "/nowhere/zmq.sock", [HashBlock]) :| [],
            rpcWait = 1000000,
            rpcServerTimeout = 30000000,
            logger = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}
          }

-- | A fetch that a block overtakes ("Haskoin.Store.Mirror.Node",
-- 'fetchTxs'): the node connects a block that confirms the transactions
-- asked for while the fetch is on its way, held by a relay of the node's
-- RPC until the block is in. The fetch finds none of them, and asks the
-- node for the bytes of none. On Bitcoin Cash Node without @-txindex@,
-- each @getrawtransaction@ of a confirmed transaction reads the whole
-- block from the disk, under the node's main lock; the nodes of the tests
-- keep @-txindex@, which does not, so the relay counts the calls that
-- reach the node. Asked first for transactions of the mempool, it counts
-- one call for the bytes of each.
overtaken :: Bed -> (Endpoint -> IO NodeLink) -> [TxHash] -> IO ()
overtaken bed linkTo asked = withRelay bed.node.rpcEndpoint $ \relay -> do
  link <- linkTo (TcpEndpoint "127.0.0.1" relay.port)
  map (isJust . snd) <$> fetchTxs link asked `shouldReturn` map (const True) asked
  readTVarIO relay.raws `shouldReturn` length asked
  atomically (writeTVar relay.raws 0 >> writeTVar relay.open False)
  withAsync (fetchTxs link asked) $ \fetch -> do
    -- a request of the fetch waits in the relay
    atomically (readTVar relay.held >>= check . (> 0))
    void (generateTo bed.node 1 bed.miner)
    left <- Set.fromList <$> rawMempool bed.node
    filter ((`Set.member` left) . txHashToHex) asked `shouldBe` []
    atomically (writeTVar relay.open True)
    map snd <$> wait fetch `shouldReturn` map (const Nothing) asked
  readTVarIO relay.raws `shouldReturn` 0

-- | A relay of the node's RPC, on a port of the loopback interface that the system hands out. It holds each
-- connection that comes while it is not 'open', and counts those it holds
-- ('held'); it counts the calls of @getrawtransaction@ that it passes to
-- the node ('raws'). The client of the store opens a connection for each
-- request, so a request held is a connection held.
data Relay = Relay
  { port :: !Int,
    open :: !(TVar Bool),
    held :: !(TVar Int),
    raws :: !(TVar Int)
  }

withRelay :: Endpoint -> (Relay -> IO a) -> IO a
withRelay upstream go = do
  open <- newTVarIO True
  held <- newTVarIO 0
  raws <- newTVarIO 0
  bracket (Socket.socket AF_INET Stream defaultProtocol) close $ \listener -> do
    bind listener (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    Socket.listen listener 16
    port <- socketPort listener
    let relay = Relay {port = fromIntegral port, open, held, raws}
    withAsync (forever (accept listener >>= void . forkIO . serve relay . fst)) $ \_ -> go relay
  where
    -- a connection that fails says why, which the client's error cannot
    serve relay c = flip finally (close c) . (>>= either (said . show) return) . tryAny $ do
      atomically (modifyTVar' relay.held (+ 1))
      atomically (readTVar relay.open >>= check)
      atomically (modifyTVar' relay.held (subtract 1))
      bracket (Socket.socket AF_INET Stream defaultProtocol) close $ \n -> do
        connect n address
        -- each way ends when its sender is done, and tells the other end
        concurrently_ (up relay c n B.empty) (pipe n c)
    -- what the client sends, the calls counted in all that it sent so
    -- far, so that a name cut in two by the reads is counted once
    up relay c n sent = do
      b <- recv c 65536
      if B.null b
        then Socket.shutdown n ShutdownSend
        else do
          let sent' = sent <> b
          atomically (modifyTVar' relay.raws (+ (calls sent' - calls sent)))
          sendAll n b
          up relay c n sent'
    -- the node's RPC: a port of the loopback interface
    address = case upstream of
      TcpEndpoint _ port -> SockAddrInet (fromIntegral port) (tupleToHostAddress (127, 0, 0, 1))
      UnixEndpoint _ -> error "the node's RPC is reached on a TCP port only"
    said why = hPutStrLn stderr ("The relay of the node's RPC: " <> why)
    pipe from to = do
      b <- recv from 65536
      if B.null b then Socket.shutdown to ShutdownSend else sendAll to b >> pipe from to
    calls bs = case B.breakSubstring "\"getrawtransaction\"" bs of
      (_, rest)
        | B.null rest -> 0 :: Int
        | otherwise -> 1 + calls (B.drop 1 rest)
