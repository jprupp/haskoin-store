-- |
-- Module      : Haskoin.Store.MempoolSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- That the shared mempool of a store converges to the mempool of its node,
-- against a real node in Podman: the theorem of @docs\/mempool-ingestion.md@
-- as a test, in the situations in which stores were found not to converge.
--
-- On 21 November 2026 the btc store of a server fell 17,000 transactions
-- behind its node, and three fixes in a row each broke something else on
-- that server, because nothing reproduced the failures off it. Each test
-- here is one of them, on a regtest node whose mempool is filled the way
-- that node's was: with chains of 24 transactions, a root and its
-- descendants, all taken within seconds, each with an output of value 0
-- that holds data and one that pays, as the mints of Runes are.
--
-- The transactions spend outputs that anyone can spend, pay-to-script-hash
-- of @OP_TRUE@, so that the tests make thousands of them without a wallet
-- and without signing. Both nodes take them as standard.
--
-- A test is a group with a pod of its own, so that they run at the same
-- time, each in a process (@haskell-dev.toml@).
module Haskoin.Store.MempoolSpec
  ( spec,

    -- * For the specs of what a node does
    Bed (..),
    withBed,
    withBedOf,
    withPeerBed,
    withPeerBedOf,
    withMember,
    withMemberIn,
    withMemberOf,
    bare,
    durable,
    restartKilled,
    chainOf,
    converges,
    fund,
    flush,
    send,
    spend,
    submit,
    fee,
    lock,
    note,
    standing,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently_, link, poll, withAsync)
import Control.Concurrent.STM (STM, atomically)
import Control.Exception (finally, throwIO, try)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, transpose)
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( Network,
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    addrToText,
    btcRegTest,
    addressHash,
    encodeHex,
    hexToTxHash,
    scriptToAddressBS,
    txHash,
    txHashToHex,
  )
import Haskoin.Node (Grants)
import Haskoin.Store.Log (Logger)
import Haskoin.Store
  ( Store (..),
    StoreClocks (..),
    StoreConfig (..),
    WebConfig (..),
    cachePrefix,
    runWebSocket,
    withStore,
  )
import Haskoin.Store.Data (BlockData (..), MempoolHealth (..))
import Haskoin.Store.NodeHealth (NodeHealth (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Fleet.Redis (fleetKeys, poolWithdraw)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.Integration.Valkey qualified as Valkey
import Haskoin.Store.IntegrationSpec
  ( Server,
    arr,
    getJSON,
    grantedBy,
    listening,
    peerConfig,
    webConfig,
    withTestLog,
  )
import Haskoin.Store.Startup (StartupError (..), redisConnectInfo)
import Network.HTTP.Client (HttpException)
import System.IO (hPutStrLn, stderr)
import System.Timeout (timeout)
import Test.Hspec
import Test.Podman (ContainerSpec (..), Pod, PodSpec (..), containerName, pod, podman, withPod)

spec :: Spec
spec = do
  describe "A store given the RPC of a node without its ZeroMQ socket" $
    it "does not start, and says why" refusesRpcAlone
  usable <- runIO podmanReady
  case usable of
    Left why -> describe "The mempool of a store and that of its node" $ it "are the same" (pendingWith why)
    Right () -> do
      forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
        -- a group for each test on each node, with a pod of its own
        let on what = describe (what <> ", on " <> name kind)
        on "A store that starts from nothing" $
          it "has the mempool of its node once it has its blocks" (withBed kind fromNothing)
        on "A store that starts at the tip with an empty pool" $
          it "takes the whole mempool of its node, and stays healthy and connected" (withBed kind atTheTip)
        on "A store that was away while transactions came" $
          it "has them when it is back" (withBed kind (away False))
        on "A store that was away while transactions and a block came" $
          it "has what the block left in the mempool when it is back" (withBed kind (away True))
        on "A store whose Valkey is stopped and started again under it" $
          it "has the mempool of its node again, without being started again" (withBed kind valkeyRestart)
        on "A store whose Valkey is emptied under it" $
          it "says so, and has the mempool of its node again within fifteen seconds" $
            withBedNaming 1000 kind valkeyFlush
        on "A store whose pool let transactions go that its node still has" $
          it "has them again when it next reads the mempool of its node" (withBed kind letGo)
        on "A store whose pool lost transactions that its node then takes children of" $
          it "has them and their children at its next block" (withBed kind bereft)
        on "A store whose node takes chains while it finds blocks" $
          it "has every transaction that no block confirmed" (withBed kind busy)
        on "A store that follows its node" $
          it "has its blocks, its mempool, what the node takes next, its next block and its new chain" $
            withBed kind alone
        on "A store that follows its node, started again" $
          it "says that its mempool is in sync within seconds, and syncing at once after a long move" $
            withBed kind readyAtOnce
        on "A store that follows its node, when the node freezes" $
          it "says within the bound of a call that its RPC is down, and follows the node again when it goes on" $
            withBed kind nodeStops
        on "A store that follows its node, when the node is stopped and started again" $
          it "follows it again, with nothing asking for its health" $
            withBedOf (durable kind) kind nodeRestarts
        on "A store that follows its node, when the node is told to forget a block of a coinbase alone" $
          it "follows it at once, with nothing asking for its health" $
            withBed kind forgotten
        on "A store that follows its node, from no chain at all" $
          it "has more than 2,500 blocks, the mempool, what the node finds and takes next, and its new chain" $
            withBed kind noPeerEver
        on "A store that hears of the coinbase of a block that its node took back" $
          it "does not show it as an unconfirmed transaction" $
            withBed kind staleCoinbase
        on "A store that starts while its node takes transactions without a pause" $
          it "says that its mempool is in sync while they still come" (withBed kind underTraffic)
        on "A store whose node never stops taking transactions" $
          it "answers from each new block within seconds of it" (withBedNaming 1000 kind unceasing)
      -- the two tests of a store of peers: they go with the peer-to-peer
      -- mode
      describe "A store whose only peer is a node of somebody else, on Bitcoin Core" $
        it "takes of it what passes its own validation, a spend of a script too" $
          withBed BitcoinCore (strangers . peers)
      -- Bitcoin Cash Node names what it takes to a peer that it
      -- whitelists as fast as it takes it
      describe "A store whose node takes transactions faster than it names them, on Bitcoin Core" $
        it "has them at the node's pace, with no reading of the node's mempool by the clock" $
          withBedNaming 50 BitcoinCore (burst . peers)
      describe "A store that follows its node through bursts of transactions, on Bitcoin Core" $
        it "has what the node takes as fast as the node takes it, with no reading of its mempool" $
          withBed BitcoinCore hears
      -- Bitcoin Cash Node replaces nothing by fee
      describe "A store whose node replaces transactions by ones that pay more, on Bitcoin Core" $
        it "has the replacements, and nothing of what they replaced" (withBed BitcoinCore outbid)
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"
    -- a store of peers, with no node to follow
    peers bed = bed {following = False}

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

-- | A store with no database and an empty pool, started on a node that has
-- 150 blocks and a mempool: it has the blocks to sync first.
fromNothing :: Bed -> IO ()
fromNothing bed = do
  roots <- fund bed 40
  submit bed (map (chainOf 24) roots)
  withMember bed $ \_ server -> do
    -- its health says that its mempool is syncing, from the moment that
    -- it has its node to read
    standing server False 20
    converges bed server 90
    -- it has every block: it is healthy, whether it says so of its
    -- mempool yet or not
    (_, health) <- getJSON server "/health"
    field "ok" health `shouldBe` Just (Bool True)
    -- and within the time that a node is given to answer, it says that
    -- its mempool is in sync
    standing server True 120
    -- with its node as a source, and it has been in sync
    (_, synced) <- getJSON server "/health"
    (field "mempool" synced >>= field "sourced") `shouldBe` Just (Bool True)
    (field "mempool" synced >>= field "primed") `shouldBe` Just (Bool True)
    (field "mempool" synced >>= field "sync") `shouldBe` Nothing

-- | Wait, for so many half seconds, until the health of a store says this
-- of its mempool: whether it is @synced@.
standing :: Server -> Bool -> Int -> IO ()
standing server want halves = do
  (_, health) <- getJSON server "/health"
  let says = field "mempool" health >>= field "synced"
  unless (says == Just (Bool want)) $
    if halves <= 0
      then
        expectationFailure . unwords $
          ["The store does not come to say that its mempool is synced:", show want <> ";", "it says", show says]
      else threadDelay 500000 >> standing server want (halves - 1)

-- | A store that starts while its node takes transactions, and goes on
-- taking them: some sixty a second, as in 'unceasing'. Its health must
-- come to say that its mempool is in sync while they still come.
--
-- The machine says so at a moment when nothing that a node of the
-- operator named is on its way. On a node that is quiet there is such a
-- moment as soon as the first reading is in. This is the test that there
-- is one on a node that is not.
underTraffic :: Bed -> IO ()
underTraffic bed = do
  roots <- fund bed 200
  let slowly tx = send bed tx >> threadDelay 60000
      lanes n xs = [[x | (i, x) <- zip [0 :: Int ..] xs, i `mod` n == l] | l <- [0 .. n - 1]]
      trickle = forConcurrently_ (lanes 4 (map (chainOf 24) roots)) (mapM_ slowly . concat)
  withAsync trickle $ \sending -> do
    link sending
    threadDelay 2000000
    withMember bed $ \_ server -> do
      standing server True 120
      -- they were still coming when it said so
      poll sending >>= \case
        Nothing -> return ()
        Just _ ->
          expectationFailure "The node had stopped taking transactions before the store said that it was in sync"

-- | The experiment that was made on the server: a store whose database is
-- at the tip of its node, started with an empty pool on a node with a
-- large mempool. While it takes the mempool, its health never fails for
-- the transactions that it asked for, and it keeps its link to the node,
-- its RPC and its ZeroMQ socket.
atTheTip :: Bed -> IO ()
atTheTip bed = withRamDir $ \dir -> do
  roots <- fund bed 200
  withMemberIn bed dir $ \_ server -> converges bed server 60
  submit bed (map (chainOf 24) roots)
  flush bed
  withMemberIn bed dir $ \_ server -> do
    -- the most requests out, whether the link was seen whole, and
    -- whether it was lost after that
    worst <- newIORef (0 :: Integer, False, False)
    let sample = do
          (_, h) <- getJSON server "/health"
          let count k = fromMaybe 0 (field k h >>= field "count" >>= number)
              there = nodeLinksOf h == [("json-rpc", True), ("zmq", True)]
          modifyIORef' worst $ \(p, seen, lost) ->
            (max p (count "pending-txs"), seen || there, lost || (seen && not there))
    convergesWith sample bed server 120
    -- the store may have its node's mempool before its health is next
    -- checked, which is when it first says that it has the link: look
    -- until it does, for longer than the time between two checks
    let awaited n = do
          (_, seen, _) <- readIORef worst
          unless (seen || n <= (0 :: Int)) (threadDelay 500000 >> sample >> awaited (n - 1))
    awaited 120
    (waiting, seen, lost) <- readIORef worst
    -- what the health check of a store allows, by default
    waiting `shouldSatisfy` (<= 10000)
    (seen, lost) `shouldBe` (True, False)
  where
    number = \case
      Number n -> Just (round n)
      _ -> Nothing

-- | A store that ran, stopped, and starts again on its database and its
-- pool, after its node took transactions that it could not hear of, and
-- perhaps a block, which leaves the store behind its node when it starts.
away :: Bool -> Bed -> IO ()
away block bed = withRamDir $ \dir -> do
  roots <- fund bed 40
  let (earlier, later) = splitAt 10 roots
  withMemberIn bed dir $ \_ server -> do
    submit bed (map (chainOf 24) earlier)
    converges bed server 60
  -- half of each chain while the store is away, then a block, then the rest
  let chains = map (chainOf 24) later
  submit bed (map (take 12) chains)
  when block . void $ generateTo bed.node 1 bed.miner
  submit bed (map (drop 12) chains)
  withMemberIn bed dir $ \_ server -> converges bed server 60

-- | A node that takes 2,500 transactions in a few seconds. Bitcoin Core
-- names about five hundred of them to a peer at once, and then seventy
-- every five seconds, to a peer that it whitelists too
-- (@namesAtItsPace@ in "Haskoin.Store.NodeAxiomsSpec"): at that pace the
-- store has them all after two minutes and a half. The node here names
-- fifty a second, and 1,500 at once ('withBedNaming'): the store still
-- has a thousand to take at the node's pace, for twenty seconds, and the
-- test is not two minutes of waiting for the same. The store reads the
-- mempool of a peer of the network when it connects, and by no clock
-- after that (@sweep@ in "Haskoin.Store.Ingest"): the node announces all
-- that it takes, and the store has it at the node's pace. It read the
-- mempool every thirty seconds while transactions came, and had them all
-- 31 seconds after the first came, at the price of a reading of every
-- source every minute on a network where nothing happens. The store of
-- the node through its RPC and ZeroMQ is not late at all ('hears').
burst :: Bed -> IO ()
burst bed = do
  roots <- fund bed 2500
  withMember bed $ \_ server -> do
    converges bed server 60
    submit bed (map (chainOf 1) roots)
    converges bed server 240

-- | A store that follows its node, by its RPC and its ZeroMQ socket
-- (@--node-rpc@, @--node-zmq@): the node is its one source
-- ("Haskoin.Store.Follower"), and there is no connection of the
-- peer-to-peer protocol.
--
-- It starts from nothing on a node that has 150 blocks and a mempool.
-- It must have the blocks, which come over the RPC; the mempool, which
-- the node names when asked; what the node takes after that, which the
-- node publishes; the block that the node finds then, which it publishes
-- too; and the node's chain and mempool when it takes that block back,
-- which puts what the block had back in its mempool, and then when it
-- finds two others in its place ('reorganise'). Its health says
-- that it has no peer, and names the RPC and the socket apart, both
-- connected; it is healthy, with no peer needed while the RPC is
-- connected.
alone :: Bed -> IO ()
alone bed = withRamDir $ \dir -> do
  roots <- fund bed 40
  let (earlier, later) = splitAt 20 roots
  submit bed (map (chainOf 4) earlier)
  withMemberIn bed dir $ \_ server -> do
    converges bed server 120
    (_, health) <- getJSON server "/health"
    (field "peers" health >>= field "count") `shouldBe` Just (Number 0)
    nodeLinksOf health `shouldBe` [("json-rpc", True), ("zmq", True)]
    (field "peers" health >>= field "min") `shouldBe` Just (Number 0)
    field "ok" health `shouldBe` Just (Bool True)
    -- with both, there is nothing to put right
    field "warnings" health `shouldBe` Nothing
    submit bed (map (chainOf 4) later)
    converges bed server 30
    void (generateTo bed.node 1 bed.miner)
    converges bed server 30
    reorganise bed 1 (converges bed server 60)
    converges bed server 60

-- | A node told to forget its last block (@invalidateblock@), a block
-- that holds only its coinbase, connects no block, and publishes no
-- @hashblock@. The store that follows it must take that block back at
-- once all the same, with no request of @\/health@, whose probe would
-- wake it: it times how long the store takes, from the forgetting to the
-- block of the store being the node's again.
forgotten :: Bed -> IO ()
forgotten bed = withRamDir $ \dir -> withMemberIn bed dir $ \_ server -> do
  -- what the mempool has goes into a first block, so that the second
  -- holds its coinbase alone
  void (generateTo bed.node 1 bed.miner)
  only <-
    generateTo bed.node 1 bed.miner >>= \case
      [h] -> return h
      hs -> fail ("Unexpected blocks found: " <> show (length hs))
  rawMempool bed.node >>= (`shouldBe` 0) . length
  converges bed server 120
  told <- getPOSIXTime
  void (rpc bed.node "invalidateblock" [String only])
  bestBlockHash bed.node >>= (`shouldNotBe` only)
  converges bed server 10
  back <- getPOSIXTime
  hPutStrLn stderr ("The store took the forgotten block back " <> show (back - told) <> " after the node")

-- | Make the node leave its best chain: it takes its last blocks back, so
-- many, and finds one more than that in their place, paid to another
-- address so that they are other blocks. What the blocks taken back
-- confirmed goes back to its mempool, but their coinbases: the action
-- runs then, before the new blocks are found.
--
-- Bitcoin Core puts back only what its limits of chains of unconfirmed
-- transactions let it, 25 descendants of one by default, and drops the
-- rest without a word on ZeroMQ: a block taken back must not have the
-- parent of more than that, or the node's mempool loses what a store,
-- which reads its node's mempool to add and not to take out, keeps. The
-- mirror of the node's mempool will take such losses out.
reorganise :: Bed -> Int -> IO () -> IO ()
reorganise bed depth between = do
  other <- getNewAddress bed.node
  top <-
    rpc bed.node "getblockcount" [] >>= \case
      Number n -> return (round n :: Int)
      v -> fail ("Unexpected answer to getblockcount: " <> show v)
  first <-
    rpc bed.node "getblockhash" [Number (fromIntegral (top - depth + 1))] >>= \case
      String h -> return h
      v -> fail ("Unexpected answer to getblockhash: " <> show v)
  void (rpc bed.node "invalidateblock" [String first])
  between
  new <- generateTo bed.node (depth + 1) other
  length new `shouldBe` depth + 1

-- | A store that follows its node, started again on a database at the
-- tip. The RPC says when it has named the whole
-- mempool of the node ("Haskoin.Store.Ingest"): the store says that its
-- mempool is in sync as soon as it has taken in what the node named, and
-- not after the time that a peer is given to name it, twenty seconds by
-- default. A regtest that waited for that before each of its tests took
-- four times as long. It prints the time, which the report of the change
-- quotes.
readyAtOnce :: Bed -> IO ()
readyAtOnce bed = withRamDir $ \dir -> do
  roots <- fund bed 4
  submit bed (map (chainOf 2) roots)
  let only = withMemberIn bed dir
  only $ \_ server -> do
    converges bed server 120
    standing server True 120
    -- Twenty blocks at once. When the store learns of them in one piece
    -- it says that it is syncing at once, and reads its node again as
    -- soon as it has them; in pieces of a block or two, it goes on saying
    -- that it is in sync. Either way it is in sync a moment after it has
    -- them, with no wait for a peer, nor for the gap between readings.
    -- This is before the store is started again: the store that was
    -- stopped keeps its report in the fleet for the time of its lease
    -- ('testClocks'), and the tip of the fleet waits for it.
    hs <- generateTo bed.node 20 bed.miner
    mined <- getPOSIXTime
    converges bed server 60
    standing server True 20
    back <- getPOSIXTime
    hPutStrLn stderr ("It was in sync again " <> show (back - mined) <> " after twenty blocks were found")
    (back - mined) `shouldSatisfy` (< 10)
    length hs `shouldBe` 20
  begun <- getPOSIXTime
  only $ \_ server -> do
    standing server True 120
    ready <- getPOSIXTime
    hPutStrLn stderr ("The store said that its mempool is in sync " <> show (ready - begun) <> " after it started")
    (ready - begun) `shouldSatisfy` (< 10)

-- | A node publishes over ZeroMQ the id of every transaction of a block
-- that stops being part of its chain, the coinbase too, as it does of one
-- that it takes into its mempool. The others go back to its mempool. The
-- coinbase goes nowhere: only its block had it. And the node still gives
-- it when asked, since it keeps the block.
--
-- A store that had the node as a peer through its RPC and its ZeroMQ
-- socket, before it followed its node, took such a coinbase on the word of its node, and showed it as
-- an unconfirmed transaction that would never confirm: two of them, on
-- every store of a testnet of a server, for as long as nothing emptied
-- the pool.
--
-- The node here is told to take its last block back, and finds two
-- others in its place. The store must end with the mempool of its node,
-- which does not have the coinbase.
staleCoinbase :: Bed -> IO ()
staleCoinbase bed = withRamDir $ \dir -> do
  roots <- fund bed 4
  submit bed (map (chainOf 2) roots)
  other <-
    rpc bed.node "getnewaddress" [] >>= \case
      String a -> return a
      v -> fail ("Unexpected answer to getnewaddress: " <> show v)
  withMemberIn bed dir $ \_ server -> do
    converges bed server 120
    -- Two good blocks at one height, as when two miners find one each.
    -- The node is made to forget the first while it finds the second,
    -- paid to another address or it would be the same block, and to
    -- remember the first again. It saw that one first, and goes back to
    -- it: it takes the second back, which stays a block that it has and
    -- gives, and publishes the ids of its transactions, the coinbase
    -- among them.
    first <- generateTo bed.node 1 bed.miner
    converges bed server 30
    forM_ first $ \b -> void (rpc bed.node "invalidateblock" [String b])
    -- the store stays on the first: the second is no more work
    second <- generateTo bed.node 1 other
    forM_ first $ \b -> void (rpc bed.node "reconsiderblock" [String b])
    bestBlockHash bed.node >>= \best -> [best] `shouldBe` first
    second `shouldNotBe` first
    -- the store follows once that chain is the longer
    void (generateTo bed.node 1 other)
    converges bed server 60
    -- and it stays so: nothing comes late
    threadDelay 5000000
    converges bed server 10

-- | A store that follows its node from no chain at all, on a node whose
-- chain is longer than two thousand blocks: more than a batch of the
-- follower ("Haskoin.Store.Follower"), and more than a node gives of
-- headers in one answer, which a store of peers once had to ask for
-- twice. The other tests of such a store have 150 blocks.
--
-- It must have every block, then the mempool, then the next block and
-- the next transactions, then the node's chain and mempool when it takes
-- its last three blocks back and when it finds four others, and say all
-- along that it has no peer and that the RPC of its node is connected.
noPeerEver :: Bed -> IO ()
noPeerEver bed = withRamDir $ \dir -> do
  roots <- fund bed 60
  let (earlier, rest) = splitAt 10 roots
      (during, later) = splitAt 40 rest
  -- 2,400 more blocks, in pieces that the RPC answers in time
  forM_ [1 :: Int .. 6] $ \_ -> void (generateTo bed.node 400 bed.miner)
  submit bed (map (chainOf 4) earlier)
  top <-
    rpc bed.node "getblockcount" [] >>= \case
      Number n -> return n
      v -> fail ("Unexpected answer to getblockcount: " <> show v)
  withMemberIn bed dir $ \store server -> do
    -- While it has not every block, the store takes no transaction in:
    -- it could not place one, and most would be in a block by the time
    -- that it could. The node goes on taking some meanwhile, which it
    -- announces or names when read. A store on a server fetched and
    -- held thousands while it took its blocks, and gave them up for
    -- minutes after it had them.
    early <- catchingUp store (round top) (concatMap (chainOf 1) during) []
    length early `shouldSatisfy` (> 5)
    filter (/= 0) early `shouldBe` []
    converges bed server 600
    (_, health) <- getJSON server "/health"
    let count name = field "blocks" health >>= field name
    count "blocks" `shouldBe` count "headers"
    count "blocks" `shouldSatisfy` \case
      Just (Number n) -> n > 2500
      _ -> False
    field "ok" health `shouldBe` Just (Bool True)
    (field "peers" health >>= field "count") `shouldBe` Just (Number 0)
    lookup "json-rpc" (nodeLinksOf health) `shouldBe` Just True
    standing server True 120
    void (generateTo bed.node 1 bed.miner)
    submit bed (map (chainOf 4) later)
    converges bed server 30
    (_, later') <- getJSON server "/health"
    (field "peers" later' >>= field "count") `shouldBe` Just (Number 0)
    lookup "json-rpc" (nodeLinksOf later') `shouldBe` Just True
    reorganise bed 3 (converges bed server 60)
    converges bed server 60
  where
    -- how many transaction ids the path into the pool had a place for,
    -- each time that it was looked at before the database had every
    -- block, with the node taking one more transaction at each look
    --
    -- Both are read from the store itself, the count first and the best
    -- block of the database after it: a database that is behind at the
    -- second look was behind at the first. They are not read from the web
    -- server. It answers at the tip of the fleet, which moves after the
    -- database: in two runs of twelve it still said a lower block, the
    -- first of the chain in one, when the database had them all and the
    -- store had begun. And the height in its health is read once a second.
    catchingUp :: Store -> Int -> [Tx] -> [Int] -> IO [Int]
    catchingUp store top txs seen = do
      path <- atomically (store.nodeHealth.mempool :: STM MempoolHealth)
      height <-
        Q.getBestBlock store.db >>= \case
          Nothing -> return 0
          Just h -> maybe 0 (fromIntegral . (.height)) <$> Q.getBlock store.db h
      if height == top
        then return (reverse seen)
        else do
          txs' <- case txs of
            tx : more -> send bed tx >> return more
            [] -> return []
          threadDelay 100000
          catchingUp store top txs' (fromIntegral path.known : seen)

-- | A store that is given the RPC of its node without the node's ZeroMQ
-- socket: it stops at once, before it opens anything, and says that it
-- needs the socket. It would have nothing to tell it when the node moves,
-- and a store asks nothing on a clock ("Haskoin.Store.Manager.Node").
refusesRpcAlone :: IO ()
refusesRpcAlone = withRamDir $ \dir -> withTestLog $ \logger _ -> do
  -- nothing is listening at these: the store must stop before it tries
  let cfg =
        (peerConfig btcRegTest logger dir "redis://127.0.0.1:1" "unix:/nonexistent" mempty)
          { followRpc = Just "http://user:pass@127.0.0.1:1/",
            followRpcSocket = Nothing,
            followZmq = Nothing,
            initPeers = []
          } ::
          StoreConfig
  try (withStore cfg (\_ -> return ())) >>= \case
    Left (StartupError why) -> T.unpack why `shouldSatisfy` isInfixOf "--node-zmq"
    Right () -> expectationFailure "The store started with the RPC of its node and no ZeroMQ socket"

-- | A store that follows its node, when the node stops in its tracks, as a
-- node that hangs: its process is stopped (@SIGSTOP@), and its sockets
-- stay open but answer nothing. Each request of @\/health@ asks the link
-- to look at the node, and the call that it makes is given the time that
-- the node gives a request of its own (@-rpcservertimeout@, three seconds
-- here, thirty in 'Haskoin.Store.defaultClocks'): its health then says
-- that the RPC is not connected, and that it has no peer, which the
-- fewest peers of its configuration then judge: one here, the default
-- of @--min-peers@, so that the store is unhealthy. When the node goes on
-- (@SIGCONT@), the link tries it again every 'rpcWait' and the store has
-- it again, with what the node took meanwhile.
nodeStops :: Bed -> IO ()
nodeStops bed = withRamDir $ \dir -> do
  roots <- fund bed 20
  let (earlier, later) = splitAt 10 roots
      bound = 3
      quick c = c {clocks = c.clocks {rpcServerTimeout = bound * 1000000}} :: StoreConfig
      wanting c = c {minPeers = 1} :: WebConfig
  withMemberWeb quick wanting bed dir $ \_ server -> do
    submit bed (map (chainOf 4) earlier)
    converges bed server 120
    freezeNode bed.pod 0 bed.node.kind
    flip finally (thawNode bed.pod 0 bed.node.kind) $ do
      frozen <- getPOSIXTime
      rpcIs server False (2 * bound + 2)
      down <- getPOSIXTime
      hPutStrLn stderr ("The health said that the RPC is down " <> show (down - frozen) <> " after the node froze")
      -- the first request asked for the look, and a later one saw it fail
      (down - frozen) `shouldSatisfy` (< fromIntegral (bound + 3))
    submit bed (map (chainOf 4) later)
    void (generateTo bed.node 1 bed.miner)
    rpcIs server True 90
    converges bed server 90
  where
    -- until the health of the store says that the RPC is connected or
    -- not; the peers are none all along, and the fewest needed is none
    -- while it is, and that of the configuration while it is not
    rpcIs server up seconds = do
      (_, health) <- getJSON server "/health"
      let least = field "peers" health >>= field "min"
          configured = field "peers" health >>= field "min-peers"
      -- healthy while the RPC answers, and not while it does not
      let healthy = field "ok" health == Just (Bool up)
          linked = lookup "json-rpc" (nodeLinksOf health) == Just up
      if linked && least == (if up then Just (Number 0) else configured) && healthy
        then (field "peers" health >>= field "count") `shouldBe` Just (Number 0)
        else
          if seconds <= (0 :: Int)
            then expectationFailure ("The health does not say that the RPC is " <> (if up then "up" else "down"))
            else threadDelay 1000000 >> rpcIs server up (seconds - 1)

-- | A store that follows its node, when the node is stopped and started
-- again, as when it is upgraded, and nothing asks for the health of the
-- store meanwhile: nothing but the link itself can find the node again.
-- The node takes transactions and finds a block once it is back, which
-- the store must have. While the node is away, its socket for ZeroMQ is
-- gone and the library of ZeroMQ connects to it again by itself; the
-- counters of the node start again from nothing, which the link takes as
-- a loss, and reads everything again.
nodeRestarts :: Bed -> IO ()
nodeRestarts bed = withRamDir $ \dir -> do
  roots <- fund bed 20
  let (earlier, later) = splitAt 10 roots
  withMemberIn bed dir $ \_ server -> do
    submit bed (map (chainOf 4) earlier)
    converges bed server 120
    void (podman ["restart", "--time", "30", containerName bed.pod (nodeContainer bed.node.kind).name])
    -- no wallet is needed from here: the transactions are signed by none,
    -- and the blocks are paid to an address of before
    waitRpc bed.node
    submit bed (map (chainOf 4) later)
    void (generateTo bed.node 1 bed.miner)
    converges bed server 90

-- | A store that follows its node, by its RPC and its ZeroMQ socket
-- (@--node-rpc@, @--node-zmq@), while the node takes hundreds of
-- transactions in a few seconds, twice.
--
-- Bitcoin Core names to a peer about five hundred at once and then
-- fourteen a second (A8), so that a store that only listens to its peer
-- is behind for as long as a burst lasts, until it reads the mempool of
-- its node, every thirty seconds. Over ZeroMQ the node publishes the id
-- of each transaction as it takes it (F2), and the store fetches it over
-- the RPC: it has them all within five seconds of the last. The store
-- reads the mempool of its node by no clock, only when the link is made
-- or a message is lost; the test holds whether it does or not.
--
-- A reading of the mempool would bring them too, and one may fall in any
-- five seconds. So the test looks at two bursts, which are less than
-- thirty seconds apart: a reading cannot fall in both. In one of them at
-- least the store must have had everything with no reading, and in none
-- may it be late without one.
hears :: Bed -> IO ()
hears bed = withRamDir $ \dir -> do
  roots <- fund bed 1600
  withMemberIn bed dir $ \_ server -> do
    converges bed server 60
    both server 90
    let (first, second) = splitAt 800 roots
    rounds <- mapM (round' server) [first, second]
    -- a round that a reading fell in says nothing, and both cannot be
    filter fst rounds `shouldSatisfy` (not . null)
    [late | (True, late) <- rounds] `shouldSatisfy` all not
  where
    -- whether no reading fell in the round, and whether the store was
    -- then late
    round' server some = do
      earlier <- readings
      submit bed (map (chainOf 1) some)
      inTime <- timeout 5000000 (awaitSame server)
      later <- readings
      -- whatever happened, the store ends with the mempool of its node
      converges bed server 60
      return (later == earlier, inTime == Nothing)
    -- until the store has the RPC and the socket of its node, and no peer
    both server seconds = do
      (_, health) <- getJSON server "/health"
      let whole = nodeLinksOf health == [("json-rpc", True), ("zmq", True)]
      unless ((field "peers" health >>= field "count") == Just (Number 0) && whole) $
        if seconds <= (0 :: Int)
          then expectationFailure "The store does not come to have its node"
          else threadDelay 1000000 >> both server (seconds - 1)
    awaitSame server = do
      node <- Set.fromList <$> rawMempool bed.node
      (_, m) <- getJSON server "/mempool?limit=1000000"
      let ours = Set.fromList [t | String t <- case m of v@(Array _) -> arr v; _ -> []]
      unless (node == ours) (threadDelay 200000 >> awaitSame server)
    -- how many times the store asked a source for its whole mempool
    readings = do
      said <- takeWhile (/= "--- at every level") <$> bed.logTail
      return (length (filter (\l -> "for its mempool" `isInfixOf` l || "Reading the mempool" `isInfixOf` l) said))

-- | A node that takes chains of transactions, and then, for the first of
-- each chain, another that spends the same output and pays more: it
-- replaces the first and drops what spent from it (replace-by-fee, which
-- a node of Bitcoin does for any unconfirmed transaction). The store has
-- to follow: a node is the judge of what is in its mempool, and a store
-- that kept what its node dropped, or turned away what its node took,
-- would answer what no node would. The replacements pay ten times the
-- fees of what they replace.
outbid :: Bed -> IO ()
outbid bed = do
  roots <- fund bed 8
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 3) roots)
    converges bed server 60
    forM_ roots $ \(op, value) -> send bed (spend op [TxOut 0 note, TxOut (value - 30 * fee) lock])
    converges bed server 60

-- | A store that runs while its pool loses transactions, without the
-- store knowing, as when their keys are deleted from Redis; then its node
-- takes children of them. The pool refuses each child, for what it spends
-- from: a difference that the mirror sees itself. It tries each again at
-- the next move of the tip, which is not enough here, and reads the
-- node's mempool at that move ("What the machine could not apply" in
-- @docs\/mempool-mirror.md@), which lists what the pool lacks. So the
-- store has them all again at its next block: one that confirms none of
-- them, which the node is told to leave out.
--
-- Tried again alone, the children were refused at every block for ever,
-- and the pool held fewer transactions than the node.
bereft :: Bed -> IO ()
bereft bed = do
  roots <- fund bed 6
  let chains = map (chainOf 2) roots
  withMember bed $ \_ server -> do
    submit bed (map (take 1) chains)
    converges bed server 60
    conn <- Redis.checkedConnect (either error id (redisConnectInfo bed.redisURL))
    left <- poolWithdraw conn (fleetKeys (cachePrefix bed.net) 32) 32 [encode (txHash tx) | tx : _ <- chains]
    Redis.disconnect conn
    length left `shouldBe` 6
    submit bed (map (drop 1) chains)
    -- a block without them: both nodes leave out of a block what has a
    -- fee below nothing
    forM_ (concat chains) $ \tx ->
      rpc bed.node "prioritisetransaction" [String (txHashToHex (txHash tx)), Number 0, Number (-100000000)]
    void (generateTo bed.node 1 bed.miner)
    length <$> rawMempool bed.node `shouldReturn` 12
    converges bed server 60

-- | A store that stops, whose pool then lets go of the first transaction
-- of each chain and of all that spends it, as when another transaction
-- took their place and was itself taken out later, and that starts
-- again: the node has them all, so the store has them all again.
--
-- The fleet remembers what its pool decided on, the transactions that it
-- let go among them, and a store did not fetch what the fleet remembered:
-- on a server, a transaction that the node held for hours stayed out of
-- the store through every reading of the node's mempool. Only what the
-- pool has counts as settled now.
letGo :: Bed -> IO ()
letGo bed = withRamDir $ \dir -> do
  roots <- fund bed 6
  let chains = map (chainOf 3) roots
  withMemberIn bed dir $ \_ server -> do
    submit bed chains
    converges bed server 60
  conn <- Redis.checkedConnect (either error id (redisConnectInfo bed.redisURL))
  left <- poolWithdraw conn (fleetKeys (cachePrefix bed.net) 32) 32 [encode (txHash tx) | tx : _ <- chains]
  Redis.disconnect conn
  length left `shouldBe` 18
  withMemberIn bed dir $ \_ server -> converges bed server 60

-- | A store whose Valkey is stopped and started again while it runs, as
-- when the package of Valkey is upgraded on a server. The Valkey of the
-- tests keeps nothing, so it comes back empty: every connection of the
-- store is broken at once, the pool is gone, and the store has to notice
-- both, and fill the pool again from its node, by itself. Half of the
-- transactions come before the restart and half after.
valkeyRestart :: Bed -> IO ()
valkeyRestart bed = do
  roots <- fund bed 40
  let (earlier, later) = splitAt 20 roots
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 24) earlier)
    converges bed server 60
    void (podman ["restart", "--time", "1", containerName bed.pod redisContainer.name])
    submit bed (map (chainOf 24) later)
    converges bed server 120

-- | A store that was told that its peer is a node of somebody else
-- (@--foreign-peers@), and so has no node of its operator: it takes of
-- the peer only what it can verify. Stopped, and started again told
-- nothing of the kind, it has the peer as a node of its operator, whose
-- word it takes.
--
-- The wallet of the node pays an output: a transaction that spends coins
-- locked to one key each, with their signatures. A transaction then
-- spends that output, which is locked by a script, as all the chains of
-- these tests are. The store validates both itself, the script of the
-- second too (@docs\/validation.md@), and takes both, whoever named
-- them. Before it validated, it ran no script, and did not take the
-- second on the word of a stranger: it held it, and said so in its
-- health.
--
-- The same store with the peer as a node of its operator takes both too,
-- as every other test of this module has it.
strangers :: Bed -> IO ()
strangers bed = withRamDir $ \dir -> do
  let foreign' c = c {foreignPeers = True} :: StoreConfig
      address = case scriptToAddressBS bed.net lock >>= maybe (Left "no text") Right . addrToText bed.net of
        Right a -> a
        Left e -> error ("No address for the script: " <> e)
  (verified, scripted) <- withMemberOf foreign' bed dir $ \_ server -> do
    converges bed server 60
    -- from the wallet of the node, signed by its keys
    paid <- sendTo bed.node address 1000000
    paying <- getRawTx bed.node paid
    let index = case [n | o <- maybe [] arr (field "vout" paying), isLock o, Just (Number n) <- [field "n" o]] of
          [n] -> round n :: Word32
          _ -> error "The wallet did not pay the script once"
    hash <- maybe (fail "Not a transaction id") return (hexToTxHash paid)
    -- and what spends it, by a script
    let spending = spend (OutPoint hash index) [TxOut 990000 lock]
    send bed spending
    let spent = txHashToHex (txHash spending)
    has server paid 30
    -- the store runs the script of the second itself, and takes it
    has server spent 30
    pool server `shouldReturn` Set.fromList [paid, spent]
    Set.fromList <$> rawMempool bed.node `shouldReturn` Set.fromList [paid, spent]
    (_, health) <- getJSON server "/health"
    (field "mempool" health >>= field "held") `shouldBe` Just (Number 0)
    return (paid, spent)
  -- the same store, told nothing of the kind: the peer is a node of its
  -- operator, and what it took is taken
  withMemberIn bed dir $ \_ server -> do
    has server scripted 60
    pool server `shouldReturn` Set.fromList [verified, scripted]
  where
    isLock o = (field "scriptPubKey" o >>= textField "hex") == Just (encodeHex lock)
    pool server = do
      (_, m) <- getJSON server "/mempool?limit=1000000"
      return (Set.fromList [t | String t <- case m of v@(Array _) -> arr v; _ -> []])
    has server h seconds = do
      got <- pool server
      if Set.member h got
        then return ()
        else
          if seconds <= (0 :: Int)
            then expectationFailure ("The store does not have " <> T.unpack h)
            else threadDelay 1000000 >> has server h (seconds - 1)

-- | A store whose Valkey is emptied while it runs, as by @FLUSHALL@. Unlike
-- 'valkeyRestart', Valkey goes on answering and the store keeps its
-- connections: nothing fails, and only the epoch tells the store that the
-- pool is gone ('Haskoin.Store.Fleet.Member.noteEpoch'). The store must
-- say so, once, and have the mempool of its node again within fifteen
-- seconds. Then the node takes as much again, which the store must take
-- into the new pool.
--
-- The store reads the mempool of its node, a peer of the network, when
-- it connects and by no clock after that: what brings the pool back is
-- the store noticing, which makes it read the node again after the gap
-- between two readings (ten seconds in production, two in 'testClocks').
valkeyFlush :: Bed -> IO ()
valkeyFlush bed = do
  roots <- fund bed 40
  let (earlier, later) = splitAt 20 roots
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 24) earlier)
    converges bed server 60
    flush bed
    converges bed server 15
    lost <- said "Redis lost its data"
    lost `shouldBe` 1
    submit bed (map (chainOf 24) later)
    converges bed server 60
  where
    -- how many lines of the log of the store, above the level of
    -- debugging, have these words
    said :: String -> IO Int
    said what = length . filter (what `isInfixOf`) . takeWhile (/= "--- at every level") <$> bed.logTail

-- | A store that runs while its node takes chains and finds blocks at the
-- same time, round after round: an announcement may reach the store while
-- it is a block behind.
busy :: Bed -> IO ()
busy bed = do
  roots <- fund bed 200
  withMember bed $ \_ server -> do
    converges bed server 60
    forM_ (pieces 10 roots) $ \some ->
      withAsync (submit bed (map (chainOf 24) some)) $ \sending -> do
        link sending
        -- two blocks while the chains go in
        forM_ [1 :: Int, 2] $ \_ -> threadDelay 150000 >> generateTo bed.node 1 bed.miner
        -- what the blocks left out goes in after them
        threadDelay 500000
    converges bed server 60
  where
    pieces _ [] = []
    pieces n xs = let (a, b) = splitAt n xs in a : pieces n b

-- | A block that confirms thousands of transactions of the pool comes
-- while the node goes on taking transactions without a pause, about sixty
-- a second, as the node of a busy network always does. The store has to
-- answer from the block within seconds, while they keep coming.
--
-- The other situations here let the node go quiet before they look, and so
-- passed on a store that could not move its tip while anything was
-- offered: on a server, such a store imported every block and answered
-- from an old one for as long as it ran, with its health saying that all
-- was well. Taking the block's transactions out of the pool is one
-- decision, carried out only if nothing that it read has changed, and
-- every transaction offered meanwhile changed something
-- ('Haskoin.Store.Fleet.Pool.Decide.floorHeld').
unceasing :: Bed -> IO ()
unceasing bed = do
  -- fewer in the first load than Bitcoin Core remembers having named to
  -- a peer, 3,500: asked for one that it named before those, it says
  -- that it has it not
  roots <- fund bed 160
  let (first, rest) = splitAt 100 roots
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 24) first)
    converges bed server 180
    -- four chains at a time, the transactions of each in their order, with
    -- a pause after each: about sixty a second between them
    let slowly tx = send bed tx >> threadDelay 60000
        trickle = forConcurrently_ (lanes 4 (map (chainOf 24) rest)) (mapM_ slowly . concat)
    withAsync trickle $ \sending -> do
      link sending
      forM_ [1 :: Int, 2] $ \_ -> do
        threadDelay 3000000
        void (generateTo bed.node 1 bed.miner)
        best <- bestBlockHash bed.node
        follows server best 20
    converges bed server 180
  where
    lanes n xs = [[x | (i, x) <- zip [0 :: Int ..] xs, i `mod` n == l] | l <- [0 .. n - 1]]
    -- within so many seconds, the store answers from a block
    follows server best seconds = do
      start <- getPOSIXTime
      let go = do
            (_, b) <- getJSON server "/block/best?notx=true"
            now <- getPOSIXTime
            if textField "hash" b == Just best
              then return ()
              else
                if now - start > fromIntegral (seconds :: Int)
                  then
                    expectationFailure . unwords $
                      [ "After",
                        show seconds,
                        "seconds, with transactions still coming, the store answers from",
                        maybe "no block" T.unpack (textField "hash" b),
                        "and not from the best block of its node,",
                        T.unpack best
                      ]
                  else threadDelay 250000 >> go
      go

-------------------------------------------------------------------------------
-- Convergence
-------------------------------------------------------------------------------

-- | Within so many seconds, the store has the best block of its node and
-- its mempool is that of the node, the same transactions and no other; and
-- it is still so two seconds later, the node having taken nothing since.
converges :: Bed -> Server -> Int -> IO ()
converges = convergesWith (return ())

-- | 'converges', with something to do at each look.
convergesWith :: IO () -> Bed -> Server -> Int -> IO ()
convergesWith each bed server seconds = do
  start <- getPOSIXTime
  let go = do
        each
        (node, ours, same) <- look
        now <- getPOSIXTime
        if same && node == ours
          then return ()
          else
            if now - start > fromIntegral seconds
              then do
                recent <- bed.logTail
                (_, health) <- getJSON server "/health"
                when (Set.size node /= Set.size ours || node /= ours) $
                  hPutStrLn stderr . unlines $
                    ["--- the last lines of the log of the store"] <> recent
                expectationFailure . unwords $
                  [ "After",
                    show seconds,
                    "seconds the node has",
                    show (Set.size node),
                    "transactions in its mempool and the store",
                    show (Set.size ours) <> ":",
                    show (Set.size (node `Set.difference` ours)),
                    "that the store lacks,",
                    show (Set.size (ours `Set.difference` node)),
                    "that only the store has; same best block:",
                    show same <> ".",
                    "The store says of its path into the pool:",
                    maybe "nothing" T.unpack (fieldOf "mempool" health >>= textField "text")
                  ]
              else threadDelay 250000 >> go
  go
  -- and it stays: nothing was on its way out
  threadDelay 2000000
  (node, ours, same) <- look
  unless (same && node == ours) $
    expectationFailure "The store had the mempool of its node, and no longer has two seconds later"
  where
    look = do
      best <- bestBlockHash bed.node
      node <- Set.fromList <$> rawMempool bed.node
      (_, b) <- getJSON server "/block/best?notx=true"
      (_, m) <- getJSON server "/mempool?limit=1000000"
      let ours = Set.fromList [t | String t <- list m]
      return (node, ours, textField "hash" b == Just best)
    list = \case
      v@(Array _) -> arr v
      _ -> []
    fieldOf name = \case
      Object o -> KeyMap.lookup name o
      _ -> Nothing

-------------------------------------------------------------------------------
-- Chains of transactions
-------------------------------------------------------------------------------

-- | The script that anyone can spend: @OP_TRUE@.
redeem :: ByteString
redeem = B.singleton 0x51

-- | An output script that pays to the hash of 'redeem'.
lock :: ByteString
lock = B.concat [B.pack [0xa9, 0x14], encode (addressHash redeem), B.singleton 0x87]

-- | An output script that holds data, of value 0: @OP_RETURN@ and twenty
-- bytes.
note :: ByteString
note = B.pack [0x6a, 0x14] <> B.replicate 20 0x2a

-- | A transaction that spends an output locked by 'lock'.
spend :: OutPoint -> [TxOut] -> Tx
spend op outs = Tx 2 [TxIn op (B.pack [0x01, 0x51]) maxBound] outs [] 0

-- | What each transaction of a chain pays its node.
fee :: Word64
fee = 5000

-- | A chain of so many transactions from an output and its value: each
-- has an output of value 0 that holds data and pays the rest to the next.
chainOf :: Int -> (OutPoint, Word64) -> [Tx]
chainOf 0 _ = []
chainOf n (op, value) =
  let tx = spend op [TxOut 0 note, TxOut (value - fee) lock]
   in tx : chainOf (n - 1) (OutPoint (txHash tx) 1, value - fee)

-- | So many confirmed outputs that anyone can spend, each with its value,
-- for chains to start from: the wallet of the node pays one output, a
-- transaction splits it, and a block confirms both.
fund :: Bed -> Int -> IO [(OutPoint, Word64)]
fund bed count = do
  let each = 1000000
      total = fromIntegral count * each + 100000
  address <- case scriptToAddressBS bed.net lock >>= maybe (Left "no text") Right . addrToText bed.net of
    Right a -> return a
    Left e -> fail ("No address for the script: " <> e)
  txid <- sendTo bed.node address total
  paid <- getRawTx bed.node txid
  let outs = maybe [] arr (field "vout" paid)
      mine =
        [ n
        | o <- outs,
          (field "scriptPubKey" o >>= textField "hex") == Just (encodeHex lock),
          Just (Number n) <- [field "n" o]
        ]
  index <- case mine of
    [n] -> return (round n)
    _ -> fail "The wallet did not pay the script once"
  hash <- maybe (fail "Not a transaction id") return (hexToTxHash txid)
  let split = spend (OutPoint hash index) (replicate count (TxOut each lock))
  send bed split
  void $ generateTo bed.node 1 bed.miner
  return [(OutPoint (txHash split) i, each) | i <- [0 .. fromIntegral count - 1]]

-- | Give the node a transaction. The socket of its RPC takes few
-- connections at once, and refuses one more with an error of the HTTP
-- client: such a call is made again, a few times.
send :: Bed -> Tx -> IO ()
send bed tx = go (5 :: Int)
  where
    go n =
      try (rpc bed.node "sendrawtransaction" [String (encodeHex (encode tx))]) >>= \case
        Right _ -> return ()
        Left (e :: HttpException)
          | n > 0 -> threadDelay 100000 >> go (n - 1)
          | otherwise -> throwIO e

-- | Give the node chains of transactions, each in its order, four chains
-- at a time.
submit :: Bed -> [[Tx]] -> IO ()
submit bed chains = forConcurrently_ (transpose (groups chains)) (mapM_ (mapM_ (send bed)))
  where
    groups [] = []
    groups xs = let (a, b) = splitAt 4 xs in a : groups b

-------------------------------------------------------------------------------
-- The bed of a test
-------------------------------------------------------------------------------

-- | A node with 150 blocks, and a Valkey, in a pod: what a store needs,
-- without the store. The stores of the bed follow the node, by its RPC
-- and its ZeroMQ socket, but in the tests of the peer-to-peer mode, which
-- go with it.
data Bed = Bed
  { -- | the pod, to stop and start its containers
    pod :: !Pod,
    node :: !Node,
    net :: !Network,
    -- | address of the wallet of the node, to mine to
    miner :: !Text,
    redisURL :: !String,
    -- | what the node grants a store that is its peer, and whether the
    -- stores of the bed follow the node, by its RPC and its ZeroMQ
    -- socket, and have no peer: they do but in the tests of the
    -- peer-to-peer mode
    granted :: !Grants,
    following :: !Bool,
    logger :: !Logger,
    -- | the last lines of the log of the stores of the bed
    logTail :: !(IO [String])
  }

withBed :: NodeKind -> (Bed -> IO ()) -> IO ()
withBed kind = withBedOf (nodeContainer kind) kind

-- | 'withBed' and 'withBedOf' whose stores are peers of the node, which
-- whitelists them: for the tests of the peer-to-peer mode, which go with
-- it.
withPeerBed :: NodeKind -> (Bed -> IO ()) -> IO ()
withPeerBed kind = withPeerBedOf (nodeContainer kind) kind

withPeerBedOf :: ContainerSpec -> NodeKind -> (Bed -> IO ()) -> IO ()
withPeerBedOf c kind go = withBedOf c kind (\bed -> go bed {following = False})

-- | 'withBed' on a node that, if it is Bitcoin Core, names to its peers
-- so many of the transactions that it takes a second, and thirty times
-- as many at once (@-txsendrate@), and not fourteen: at fourteen, a test
-- that gives the node thousands of transactions waits minutes for the
-- node to name them, and tests nothing more for it. Bitcoin Cash Node
-- names them as fast as it takes them. The tests of what a store does
-- while Bitcoin Core is slower than the transactions that come keep its
-- own pace ('hears'), or a pace still slower than they come ('burst').
withBedNaming :: Int -> NodeKind -> (Bed -> IO ()) -> IO ()
withBedNaming rate kind = withBedOf naming kind
  where
    c = nodeContainer kind
    naming = case kind of
      BitcoinCore -> c {command = c.command <> ["-txsendrate=" <> show rate]}
      BitcoinCashNode -> c

-- | The container of a node that whitelists nobody: to its peers it is
-- what a node of somebody else is.
bare :: NodeKind -> ContainerSpec
bare kind = c {name = c.name <> "-bare", command = filter (/= "-whitelist=0.0.0.0/0") c.command}
  where
    c = nodeContainer kind

-- | The container of a node whose chain is kept in the container, and not
-- in a tmpfs, which is lost when the container stops: a node that is
-- stopped and started again has its chain, its wallet and its mempool
-- again, as a node of a server does.
durable :: NodeKind -> ContainerSpec
durable kind = c {tmpfs = [], command = map kept c.command}
  where
    c = nodeContainer kind
    kept a = if a == "-datadir=/chain" then "-datadir=/tmp" else a

-- | 'withBed' with the container of the node given, for a node that is
-- started with other options.
withBedOf :: ContainerSpec -> NodeKind -> (Bed -> IO ()) -> IO ()
withBedOf nodeSpec kind go =
  withPod (pod "mempool" [redisContainer, nodeSpec]) {readyWithin = 120} $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    ensureWallet node
    miner <- getNewAddress node
    void $ generateTo node 150 miner
    withTestLog $ \logger logTail ->
      go
        Bed
          { pod = p,
            node,
            net = nodeNetwork kind,
            miner,
            redisURL = Valkey.redisURL p,
            granted = grantedBy True kind,
            following = True,
            logger,
            logTail
          }

-- | Kill the node of the bed (@SIGKILL@), and start it again: it writes
-- no @mempool.dat@, and starts with an empty mempool, and the chain that
-- it had.
restartKilled :: Bed -> IO ()
restartKilled bed = do
  let container = containerName bed.pod (nodeContainer bed.node.kind).name
  -- the chain is written to disk first (@FlushStateToDisk@): a node killed
  -- with its blocks in memory starts without the last of them, and the
  -- test would be of its chain, not of its mempool
  void (rpc bed.node "gettxoutsetinfo" [])
  void (podman ["kill", "--signal", "KILL", container])
  void (podman ["start", container])
  waitRpc bed.node

-- | Empty the Valkey of the bed, as a server whose Redis lost its data.
flush :: Bed -> IO ()
flush bed = do
  conn <- Redis.checkedConnect (either error id (redisConnectInfo bed.redisURL))
  void (Redis.runRedis conn Redis.flushall)
  Redis.disconnect conn

-- | A store of the bed with its web server, on a database in a folder,
-- while an action runs.
withMemberIn :: Bed -> FilePath -> (Store -> Server -> IO a) -> IO a
withMemberIn = withMemberOf id

-- | 'withMemberIn', with the configuration of the store changed.
withMemberOf :: (StoreConfig -> StoreConfig) -> Bed -> FilePath -> (Store -> Server -> IO a) -> IO a
withMemberOf change = withMemberWeb change id

-- | 'withMemberOf', with the configuration of the web server changed too.
withMemberWeb ::
  (StoreConfig -> StoreConfig) ->
  (WebConfig -> WebConfig) ->
  Bed ->
  FilePath ->
  (Store -> Server -> IO a) ->
  IO a
withMemberWeb change changeWeb bed dir f =
  withStore (change (heard (peerConfig bed.net bed.logger dir bed.redisURL bed.node.peer bed.granted))) $ \store ->
    listening $ \(sock, server) ->
      withAsync (runWebSocket (changeWeb (web store)) sock) $ \running ->
        link running >> f store server
  where
    -- following the node, by its RPC and its ZeroMQ socket: no peer
    heard c
      | bed.following =
          c
            { followRpc = Just bed.node.url,
              followRpcSocket = Just bed.node.rpcSocket,
              followZmq = Just bed.node.zmq,
              -- the node's files are in its container: the store keeps
              -- its own, as with a node on another machine
              ownBlocks = True,
              initPeers = []
            }
      | otherwise = c
    web store
      | bed.following =
          (webConfig bed.logger store)
            { nodeRpc = Just bed.node.url,
              nodeRpcSocket = Just bed.node.rpcSocket
            } ::
            WebConfig
      | otherwise = webConfig bed.logger store

-- | The connections to the node of the operator that the peers section
-- of a health check names, each kind with whether it is connected.
nodeLinksOf :: Value -> [(Text, Bool)]
nodeLinksOf health = case field "peers" health >>= field "nodes" of
  Just v@(Array _) ->
    [(k, up) | o <- arr v, Just (String k) <- [field "kind" o], Just (Bool up) <- [field "connected" o]]
  _ -> []

-- | 'withMemberIn' a new folder.
withMember :: Bed -> (Store -> Server -> IO a) -> IO a
withMember bed f = withRamDir $ \dir -> withMemberIn bed dir f
