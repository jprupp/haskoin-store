-- |
-- Module      : Haskoin.Store.NodeAxiomsSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What @docs\/mempool-ingestion.md@ assumes of a node, A1 to A8, checked
-- against Bitcoin Core and Bitcoin Cash Node in Podman.
--
-- The proofs and the model checker of the path into the pool
-- ("Haskoin.Store.Ingest") take these for granted: they are what the world
-- is assumed to do, and no proof can establish them. A test against the
-- real program can at least catch the day one of them stops being true,
-- with a new release of a node. One of them was false in the code for
-- months and nobody had written it down: "a peer announces again".
--
-- The tests speak to the node as a peer of their own, a few lines that
-- connect, shake hands and keep what the node sends, so that what is
-- checked is what the node does and not what the store makes of it.
module Haskoin.Store.NodeAxiomsSpec (spec) where

import Control.Concurrent (newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.Async (async, wait, withAsync)
import Control.Exception (IOException, bracket, try)
import Control.Monad (forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (elemIndex, sort)
import Data.Maybe (isJust, mapMaybe)
import Data.Serialize (encode, runGet, runPut)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin
  ( GetData (..),
    Inv (..),
    InvType (..),
    InvVector (..),
    Message (..),
    Network (..),
    NetworkAddress (..),
    NotFound (..),
    Ping (..),
    Pong (..),
    Tx,
    TxHash (..),
    VarString (..),
    Version (..),
    blockHashToHex,
    doubleSHA256,
    encodeHex,
    getMessage,
    inetHostAddress,
    putMessage,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.MempoolSpec (Bed (..), bare, chainOf, fund, send, submit, withBed, withBedOf)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Mirror.Node (fetchTxs, readPool)
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink)
import Haskoin.Store.NodeRpc (RpcFailure (..))
import Haskoin.Store.NodeZmq
  ( SequenceEvent (..),
    ZmqAddress (..),
    ZmqMessage (..),
    parseZmqAddress,
    sequenceEvent,
    zmqSubscribe,
  )
import Network.Socket (Socket, close)
import Network.Socket.ByteString (recv, sendAll)
import System.Timeout (timeout)
import Test.Hspec
import Test.Podman (address, connectTo)

spec :: Spec
spec = do
  usable <- runIO podmanReady
  case usable of
    Left why -> describe "What is assumed of a node" $ it "is what the nodes do" (pendingWith why)
    Right () -> forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
      let on what = describe (name kind <> " " <> what)
      on "names a transaction to a peer" $
        it "once, and never one that it took before the peer connected (A1)" (withBed kind namesOnce)
      on "asked for what a transaction that it named spends from" $
        it "sends it though it never named it, or says that it has it not (A7)" (withBed kind (sendsParents kind))
      on "that takes many transactions at once" $
        it "names them to a peer that it whitelists no faster than it chooses to (A8)" $
          withBed kind (namesAtItsPace kind)
      on "asked for its mempool by a peer that it allows" $
        it "names all of it, each after those it spends from, and sends or says it has not (A2, A3, A5)" $
          withBed kind namesAll
      on "asked for its mempool by a peer that it gives no permission" $
        it "closes the connection, or answers if it serves Bloom filters (A2)" $
          withBedOf (bare kind) kind (noSource kind)
      on "asked for its mempool over its RPC" $
        it "gives all of it, the transactions asked for, and its word for one that it has not" $
          withBed kind (overRpc kind)
      on "publishes over ZeroMQ" $
        it "the id of each transaction that it takes and the hash of each new tip, with a counter (F2)" $
          withBed kind publishes
      on "told to forget a block of a coinbase alone" $
        it "publishes no new tip, but the id of the coinbase, and on Bitcoin Core the block disconnected (F3)" $
          withBed kind (forgets kind)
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
-- The store reads this with a client of its own
-- ("Haskoin.Store.NodeZmq"), so this is also the test of that client
-- against the library of ZeroMQ that the nodes are built with.
publishes :: Bed -> IO ()
publishes bed = do
  roots <- fund bed 2
  heard <- newIORef []
  ready <- newEmptyMVar
  where' <- either fail return (parseZmqAddress bed.node.zmq)
  let listen = zmqSubscribe where' ["hashtx", "hashblock"] (putMVar ready ()) (\m -> modifyIORef' heard (m :))
      of' t = filter ((== t) . (.topic)) . reverse <$> readIORef heard
      -- until so many messages of a topic were heard, for ten seconds
      until' t n = do
        r <- timeout 10000000 (awaiting t n)
        maybe (expectationFailure ("Not " <> show n <> " messages of " <> show t)) return r
      awaiting t n = do
        got <- of' t
        if length got >= n then return () else threadDelay 100000 >> awaiting t n
  withAsync listen $ \_ -> do
    timeout 10000000 (takeMVar ready) >>= maybe (expectationFailure "No subscription to the node") return
    -- a publisher takes a moment to act on a subscription
    threadDelay 1000000
    -- A node publishes a block a moment after it finds it, and the last
    -- block that paid for this test may be published only now: on a Unix
    -- socket the subscription is there at once, and it was heard, where
    -- behind a bridge of TCP it never was. What came so far is not what
    -- the test sends.
    writeIORef heard []
    case concatMap (chainOf 1) roots of
      [a, b] -> do
        send bed a
        send bed b
        until' "hashtx" 2
        taken <- of' "hashtx"
        -- as the RPC writes an id: the reverse of its bytes
        sort (map (.body) taken) `shouldBe` sort [B.reverse (encode (txHash t)) | t <- [a, b]]
        block : _ <- generateTo bed.node 1 bed.miner
        until' "hashblock" 1
        tips <- of' "hashblock"
        map (encodeHex . (.body)) tips `shouldBe` [block]
        -- the block has both, and a coinbase: each is published again
        until' "hashtx" 5
        all' <- of' "hashtx"
        length (filter ((`elem` map (.body) taken) . (.body)) all') `shouldBe` 4
        -- each message is the one after the last of its topic
        let numbers = map (.number) all'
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
forgets :: NodeKind -> Bed -> IO ()
forgets kind bed = do
  heard <- newIORef []
  ready <- newEmptyMVar
  where' <- either fail return (parseZmqAddress bed.node.zmq)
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
  let topics = ["hashtx", "hashblock", "sequence"]
      listen = zmqSubscribe where' topics (putMVar ready ()) (\m -> modifyIORef' heard (m :))
      of' t = filter ((== t) . (.topic)) . reverse <$> readIORef heard
  withAsync listen $ \_ -> do
    timeout 10000000 (takeMVar ready) >>= maybe (expectationFailure "No subscription to the node") return
    -- a publisher takes a moment to act on a subscription, and the
    -- blocks found above may be published only now
    threadDelay 1000000
    writeIORef heard []
    void (rpc bed.node "invalidateblock" [String only])
    threadDelay 2000000
    txs <- of' "hashtx"
    tips <- of' "hashblock"
    length tips `shouldBe` 0
    events <- mapMaybe (sequenceEvent . (.body)) <$> of' "sequence"
    case kind of
      -- one event, and of no other block: no block was connected
      BitcoinCore -> [blockHashToHex h | BlockDisconnected h <- events] `shouldBe` [only]
      BitcoinCashNode -> length events `shouldBe` 0
    -- as the RPC writes an id: the reverse of its bytes
    map (encodeHex . (.body)) txs `shouldBe` [coinbase]

-- | A1. The node takes one transaction, a peer connects, and the node
-- takes another: the peer is told of the second once, and of the first
-- never.
namesOnce :: Bed -> IO ()
namesOnce bed = do
  roots <- fund bed 2
  case concatMap (chainOf 1) roots of
    [old, new] -> do
      send bed old
      withProbe bed $ \p -> do
        send bed new
        named <- namedIn <$> collect p 10
        filter (== txHash new) named `shouldBe` [txHash new]
        filter (== txHash old) named `shouldBe` []
    _ -> expectationFailure "Not two transactions"

-- | A7. The node takes a transaction, a peer connects, and the node takes
-- one that spends from the first: the peer is told of the second only
-- (A1). Asked for the first, Bitcoin Core sends it, and Bitcoin Cash Node
-- says that it has it not, though it has: it sends a peer what it named
-- to that peer and nothing else.
--
-- The path into the pool asks for what a transaction spends from when
-- the pool lacks it (@seek@ in "Haskoin.Store.Ingest"). With Bitcoin Core
-- that brings it at once. With Bitcoin Cash Node it brings it only if the
-- node named it on this connection, and otherwise the transaction waits,
-- as it did before, for the next reading of the node's mempool, which a
-- store of Bitcoin Cash always has a source for (A2).
sendsParents :: NodeKind -> Bed -> IO ()
sendsParents kind bed = do
  roots <- fund bed 1
  case concatMap (chainOf 2) roots of
    [parent, child] -> do
      send bed parent
      withProbe bed $ \p -> do
        send bed child
        named <- namedIn <$> collect p 10
        named `shouldBe` [txHash child]
        tell p (MGetData (GetData [InvVector InvTx (txHash parent).get]))
        answers <- collect p 6
        let sent = [txHash tx | MTx tx <- answers]
            denied = [TxHash h | MNotFound (NotFound ivs) <- answers, InvVector _ h <- ivs]
        (sent, denied) `shouldBe` case kind of
          BitcoinCore -> ([txHash parent], [])
          BitcoinCashNode -> ([], [txHash parent])
    _ -> expectationFailure "Not two transactions"

-- | A8. The node takes 800 transactions in a second or so, with a peer
-- that it whitelists connected. Bitcoin Core names about five hundred of
-- them at once and then seventy every five seconds: ten seconds on, the
-- peer has not been told of them all, and it has within forty-five.
-- Bitcoin Cash Node names them all in the first seconds. Both name every
-- one of them in the end (A11).
--
-- So a store of Bitcoin is behind its node whenever the node takes more
-- than fourteen transactions a second for a while, however fast the
-- store is, unless it asks the node for its mempool, which has them all
-- (A2). The path into the pool reads a peer of the network by no clock,
-- and is behind for that long: the node that a store follows names what it
-- takes at once, over ZeroMQ ("Haskoin.Store.Node.Link").
namesAtItsPace :: NodeKind -> Bed -> IO ()
namesAtItsPace kind bed = do
  roots <- fund bed 800
  let txs = concatMap (chainOf 1) roots
  withProbe bed $ \p -> do
    sender <- async (submit bed (map pure txs))
    early <- length . namedIn <$> collectUntil p 10 ((>= 800) . length . namedIn)
    -- the rest until every one is named, then six seconds more, longer
    -- than the five between two announcements of a node to a peer, for
    -- one named twice
    rest <- collectUntil p 35 ((>= 800) . (early +) . length . namedIn)
    more <- collect p 6
    let late = length (namedIn (rest <> more))
    wait sender
    case kind of
      BitcoinCore -> do
        early `shouldSatisfy` (< 800)
        early + late `shouldBe` 800
      BitcoinCashNode -> (early, late) `shouldBe` (800, 0)

-- | A2, A3 and A5. A peer that the node allows asks for its mempool: the
-- node names every transaction of it, those of a chain in their order;
-- asked for one of them, it sends it; asked for one that it never had, it
-- says so.
namesAll :: Bed -> IO ()
namesAll bed = do
  roots <- fund bed 3
  let chains = map (chainOf 5) roots
  submit bed chains
  withProbe bed $ \p -> do
    tell p MMempool
    named <- namedIn <$> collect p 6
    has <- rawMempool bed.node
    Set.fromList (map txHashToHex named) `shouldBe` Set.fromList has
    forM_ chains $ \chain -> do
      let places = mapMaybe ((`elemIndex` named) . txHash) chain
      length places `shouldBe` length chain
      places `shouldBe` sort places
    root <- case chains of
      (tx : _) : _ -> return (txHash tx)
      _ -> fail "No chain"
    let never = TxHash (doubleSHA256 ("never sent" :: ByteString))
    tell p (MGetData (GetData [InvVector InvTx root.get, InvVector InvTx never.get]))
    answers <- collect p 6
    [txHash tx | MTx tx <- answers] `shouldBe` [root]
    [TxHash h | MNotFound (NotFound ivs) <- answers, InvVector _ h <- ivs] `shouldBe` [never]

-- | A2, for a peer with no permission. Bitcoin Core closes the connection
-- of one that asks for its mempool; Bitcoin Cash Node serves Bloom
-- filters, and answers anyone.
noSource :: NodeKind -> Bed -> IO ()
noSource kind bed = do
  roots <- fund bed 1
  let txs = concatMap (chainOf 1) roots :: [Tx]
  mapM_ (send bed) txs
  withProbe bed $ \p -> do
    tell p MMempool
    case kind of
      BitcoinCore -> closes p 15 `shouldReturn` True
      BitcoinCashNode -> do
        named <- namedIn <$> collect p 8
        Set.fromList named `shouldBe` Set.fromList (map txHash txs)

-- | What the mirror of a node's mempool assumes of the RPC of the node
-- ("Haskoin.Store.Mirror.Node", @docs\/mempool-mirror.md@, A3 and A4): it
-- gives the id of every transaction of the mempool, each after those that
-- it spends from; asked for transactions, it gives each that it has and
-- says of one that it never had that it has it not. And a node that does
-- not answer, or does not let the store in, is an exception: it is never
-- taken for an empty mempool, or for a transaction that is gone.
overRpc :: NodeKind -> Bed -> IO ()
overRpc kind bed = do
  roots <- fund bed 3
  let chains = map (chainOf 5) roots
      chain = case kind of
        BitcoinCore -> Mirror.BitcoinCore
        BitcoinCashNode -> Mirror.BitcoinCashNode
  submit bed chains
  link <- linkTo bed.node.url (Just bed.node.rpcSocket)
  (named, sequenced) <- readPool link chain
  has <- rawMempool bed.node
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
  map (fmap (fmap txHash)) found `shouldBe` zip asked (map Just (take 2 mine) <> [Nothing] <> map Just (drop 13 mine))
  -- nobody listens
  deaf <- linkTo bed.node.url (Just "/nowhere/rpc.sock")
  readPool deaf chain `shouldThrow` anyException
  fetchTxs deaf asked `shouldThrow` anyException
  -- the node does not know the account
  stranger <- linkTo (T.unpack (T.replace "test:test@" "test:other@" (T.pack bed.node.url))) (Just bed.node.rpcSocket)
  bed.node.url `shouldContain` "test:test@"
  readPool stranger chain `shouldThrow` \(RpcFailure _) -> True
  fetchTxs stranger asked `shouldThrow` \(RpcFailure _) -> True
  where
    linkTo url socket =
      newNodeLink
        LinkConfig
          { net = bed.net,
            url,
            socket,
            zmq = ZmqUnix "/nowhere/zmq.sock",
            rpcWait = 1000000,
            rpcServerTimeout = 30000000,
            logger = Logger {level = LevelError, source = "", push = \_ -> return ()}
          }

-- | The transactions that messages name, in their order.
namedIn :: [Message] -> [TxHash]
namedIn msgs = [TxHash h | MInv (Inv ivs) <- msgs, InvVector t h <- ivs, t == InvTx || t == InvWitnessTx]

-------------------------------------------------------------------------------
-- A peer of the tests
-------------------------------------------------------------------------------

-- | A connection to a node, after the handshake, with the bytes read and
-- not yet made into a message.
data Probe = Probe
  { sock :: !Socket,
    net :: !Network,
    unread :: !(IORef ByteString)
  }

-- | What reading a message gave.
data Heard = Heard !Message | Quiet | Closed

-- | Connect to the node of a bed as a peer, shake hands, and run an action
-- on the connection. The peer says of itself what the network's own
-- constants say.
--
-- The handshake is over for the probe when it has the node's @version@
-- and @verack@, but for the node only when it has read the probe's
-- @verack@. Until then the node counts the probe as no peer, and a
-- transaction that it takes meanwhile is never announced to it: Bitcoin
-- Core 32.1 hands its backlog only to peers whose handshake is complete
-- (@ProcessInvBacklog@, which skips a peer with no time of its next
-- announcement, set by @SendMessages@ after the handshake), and Bitcoin
-- Cash Node relays only to peers fully connected (@RelayTransaction@).
-- On a busy machine the node read the @verack@ late, and the tests of A1
-- and A8 lost the first transactions that they sent. So the probe sends a
-- @ping@ after its @verack@ and waits for the @pong@: a node reads the
-- messages of a peer in order, one at a time, and runs @SendMessages@
-- for the peer after each, so the @pong@ comes after the node counted
-- the probe ('settled').
withProbe :: Bed -> (Probe -> IO a) -> IO a
withProbe bed f = bracket (connectTo (address bed.pod "p2p")) close $ \sock -> do
  unread <- newIORef B.empty
  let p = Probe {sock, net = bed.net, unread}
  now <- round <$> getPOSIXTime
  tell p (MVersion (version now))
  shake p False False
  settled p
  f p
  where
    nobody = NetworkAddress 0 (inetHostAddress 0 0)
    version now =
      Version
        { version = 70015,
          services = 0,
          timestamp = now,
          addrRecv = nobody,
          addrSend = nobody,
          nonce = 0x70726f6265,
          userAgent = VarString bed.net.userAgent,
          startHeight = 0,
          relay = True
        }
    shake _ True True = return ()
    shake p theirs ack =
      hear p 20000000 >>= \case
        Heard (MVersion _) -> tell p MVerAck >> shake p True ack
        Heard MVerAck -> shake p theirs True
        Heard _ -> shake p theirs ack
        _ -> fail "The node did not shake hands"

-- | Wait until the node has read everything that the probe sent so far:
-- a @ping@, and the @pong@ that answers it, within twenty seconds.
settled :: Probe -> IO ()
settled p = do
  tell p (MPing (Ping nonce))
  let await =
        hear p 20000000 >>= \case
          Heard (MPong (Pong n)) | n == nonce -> return ()
          Heard _ -> await
          _ -> fail "The node did not answer a ping after the handshake"
  await
  where
    nonce = 0x736574746c6564

-- | Send a message.
tell :: Probe -> Message -> IO ()
tell p msg = sendAll p.sock (runPut (putMessage p.net msg))

-- | The next message of the node, within so many microseconds. A ping is
-- answered here, and is a message like another.
hear :: Probe -> Int -> IO Heard
hear p micros = do
  got <- timeout micros (try message)
  case got of
    Nothing -> return Quiet
    Just (Left (_ :: IOException)) -> return Closed
    Just (Right Nothing) -> return Closed
    Just (Right (Just msg)) -> do
      case msg of
        MPing (Ping n) -> tell p (MPong (Pong n))
        _ -> return ()
      return (Heard msg)
  where
    -- a header of 24 bytes, whose bytes 16 to 19 are the length of what
    -- follows
    message = do
      header <- exactly 24
      case header of
        Nothing -> return Nothing
        Just h -> do
          let size = sum [fromIntegral (B.index h (16 + i)) * 256 ^ i | i <- [0 .. 3 :: Int]]
          payload <- exactly size
          case payload of
            Nothing -> return Nothing
            Just body -> either fail (return . Just) (runGet (getMessage p.net) (h <> body))
    -- so many bytes, or nothing if the node closed the connection first;
    -- what was read stays for the next call if this one runs out of time
    exactly n = do
      have <- readIORef p.unread
      if B.length have >= n
        then writeIORef p.unread (B.drop n have) >> return (Just (B.take n have))
        else do
          more <- recv p.sock 65536
          if B.null more
            then return Nothing
            else writeIORef p.unread (have <> more) >> exactly n

-- | Every message of the node for so many seconds.
collect :: Probe -> Int -> IO [Message]
collect p seconds = collectUntil p seconds (const False)

-- | Every message of the node for so many seconds, or until those heard,
-- in their order, are enough: a test that waits for something to happen
-- waits no longer than it takes.
collectUntil :: Probe -> Int -> ([Message] -> Bool) -> IO [Message]
collectUntil p seconds enough = do
  start <- getPOSIXTime
  let go heard = do
        now <- getPOSIXTime
        let left = fromIntegral seconds - realToFrac (now - start) :: Double
        if left <= 0 || enough (reverse heard)
          then return (reverse heard)
          else
            hear p (round (left * 1000000)) >>= \case
              Heard msg -> go (msg : heard)
              _ -> return (reverse heard)
  go []

-- | Whether the node closes the connection within so many seconds.
closes :: Probe -> Int -> IO Bool
closes p seconds = do
  start <- getPOSIXTime
  let go = do
        now <- getPOSIXTime
        let left = fromIntegral seconds - realToFrac (now - start) :: Double
        if left <= 0
          then return False
          else
            hear p (round (left * 1000000)) >>= \case
              Closed -> return True
              Quiet -> return False
              Heard _ -> go
  go
