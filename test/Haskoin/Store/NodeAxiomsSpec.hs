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

import Control.Concurrent (MVar, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Monad (forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (elemIndex, sort)
import Data.Maybe (isJust, mapMaybe)
import Data.Serialize (encode)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.Set qualified as Set
import Data.Text qualified as T
import Haskoin
  ( TxHash (..),
    blockHashToHex,
    doubleSHA256,
    encodeHex,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.MempoolSpec (Bed (..), chainOf, fund, send, submit, withBed)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Mirror.Node (NodeTx (..), PoolRead (..), fetchTxs, readPool)
import Data.List.NonEmpty (NonEmpty (..))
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
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink)
import Haskoin.Store.Node.Rpc (RpcFailure (..))
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  usable <- runIO podmanReady
  case usable of
    Left why -> describe "What is assumed of a node" $ it "is what the nodes do" (pendingWith why)
    Right () -> forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
      let on what = describe (name kind <> " " <> what)
      on "asked for its mempool over its RPC" $
        it "gives all of it, the transactions asked for with the time it took each, and its word for one it has not" $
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
forgets :: NodeKind -> Bed -> IO ()
forgets kind bed = do
  heard <- newIORef []
  ready <- newEmptyMVar
  where' <- either (fail . T.unpack) return (parseZmqAddress (T.pack bed.node.zmq))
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
  let topics = [HashTx, HashBlock, Sequence]
      listen = zmqConnect bed.net where' topics (record heard ready)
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
    events <- mapMaybe change <$> of' "sequence"
    case kind of
      -- one event, and of no other block: no block was connected
      BitcoinCore -> [blockHashToHex h | BlockDisconnected h <- events] `shouldBe` [only]
      BitcoinCashNode -> length events `shouldBe` 0
    -- as the RPC writes an id: the reverse of its bytes
    map (encodeHex . body) txs `shouldBe` [coinbase]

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
  link <- linkTo "store" "store" bed.node.rpcSocket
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
  deaf <- linkTo "store" "store" "/nowhere/rpc.sock"
  readPool deaf chain `shouldThrow` anyException
  fetchTxs deaf asked `shouldThrow` anyException
  -- the node does not know the account
  stranger <- linkTo "store" "other" bed.node.rpcSocket
  readPool stranger chain `shouldThrow` \(RpcFailure why) -> "HTTP 401" `T.isInfixOf` why
  fetchTxs stranger asked `shouldThrow` \(RpcFailure _) -> True
  -- the node lets the account call some methods only: the failure names
  -- what was asked, and what to do
  narrow <- linkTo "narrow" "store" bed.node.rpcSocket
  fetchTxs narrow asked >>= \answers -> length answers `shouldBe` length asked
  readPool narrow chain `shouldThrow` \(RpcFailure why) ->
    all (`T.isInfixOf` why) ["getrawmempool", "HTTP 403", "-rpcwhitelist", "README"]
  where
    linkTo user pass socket =
      newNodeLink
        LinkConfig
          { net = bed.net,
            rpc = RpcConfig {endpoint = UnixEndpoint socket, credentials = UserPassword user (password pass)},
            zmq = (UnixEndpoint "/nowhere/zmq.sock", [HashBlock]) :| [],
            rpcWait = 1000000,
            rpcServerTimeout = 30000000,
            logger = Logger {level = LevelError, source = "", push = \_ -> return ()}
          }
