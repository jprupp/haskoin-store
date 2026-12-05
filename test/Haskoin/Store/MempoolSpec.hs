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
    withMember,
    withMemberIn,
    withMemberOf,
    durable,
    restartKilled,
    chainOf,
    converges,
    settles,
    atRest,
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
import Control.Concurrent.STM (STM, atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket_, finally, throwIO, try)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, transpose)
import Data.Maybe (fromMaybe)
import Data.ByteString.Char8 qualified as B8
import Data.Serialize (decode, encode)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Unique (Unique, newUnique)
import Data.Word (Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( Network,
    blockHashToHex,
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
import Haskoin.Store.Log (LogLevel (..), Logger (..))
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
import Haskoin.Store.NodeHealth (HealthReads (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Fleet.Member (Member (..), farthest, memberTip)
import Haskoin.Store.Fleet.Redis (fleetKeys, poolWithdrawNow)
import Haskoin.Store.Mirror.Run (Rest (..), Runner, runnerRest)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.Integration.Valkey qualified as Valkey
import Haskoin.Store.IntegrationSpec
  ( Server,
    arr,
    getJSON,
    baseConfig,
    listening,
    nodeWeb,
    storeConfig,
    testClocks,
    webConfig,
    withTestLog,
  )
import Haskoin.Store.Startup (StartupError (..), redisConnectInfo)
import Network.HTTP.Client (HttpException)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats, getRTSStatsEnabled)
import System.IO (hPutStrLn, stderr)
import System.Log.FastLogger (fromLogStr)
import System.Mem (performMajorGC)
import System.Timeout (timeout)
import Test.Hspec
import Test.Podman (ContainerSpec (..), Pod, containerName, podman, withPod)

spec :: Spec
spec = do
  describe "A store given no node to follow" $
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
      -- the first start of a store on testnet4: the fleet's rules are the
      -- same on both chains, and the test is of them
      describe "A store that starts far behind its node, in a fleet with an empty Redis, on Bitcoin Core" $
        it "takes no turn before it has caught up, and neither restarts the pool nor lets it go" $
          withBed BitcoinCore (farBehind False)
      describe "A store that has not heard its node's best block, on Bitcoin Core" $
        it "fails its check of blocks with no height of the node, and takes no turn, until it hears it" $
          withBed BitcoinCore unheard
      describe "A store that starts far behind its node, beside a store at the node's tip, on Bitcoin Core" $
        it "takes no turn before it has caught up, and the fleet tip never moves back" $
          withBed BitcoinCore (farBehind True)
      describe "A store that follows its node through bursts of transactions, on Bitcoin Core" $
        it "has what the node takes as fast as the node takes it, with no reading of its mempool" $
          withBed BitcoinCore hears
      -- Bitcoin Cash Node replaces nothing by fee
      describe "A store whose node replaces transactions by ones that pay more, on Bitcoin Core" $
        it "has the replacements, and nothing of what they replaced" (withBed BitcoinCore outbid)
      describe "A store that follows its node through 5,000 blocks, on Bitcoin Cash Node" $
        it "keeps its heap flat" (withBed BitcoinCashNode heapFlat)
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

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
    -- it has been in sync, and follows its node
    (_, synced) <- getJSON server "/health"
    (field "mempool" synced >>= field "primed") `shouldBe` Just (Bool True)
    (field "node" synced >>= field "following") `shouldBe` Just (Bool True)
    (field "mempool" synced >>= field "sync") `shouldBe` Nothing

-- | A store that starts more than 'farthest' blocks behind its node, as
-- the first store of testnet4 started on a node 100 blocks ahead of its
-- bootstrap: in a fleet whose Redis is empty, or beside another store
-- that holds the fleet tip at the node's best block. It takes no turn
-- before it has caught up, to within the lag that its health allows
-- (@--max-lagging-blocks@, at its default); the fleet tip never moves
-- back; and the store neither starts the shared mempool again ('TooFar')
-- nor lets the keeping of the pool go ('LeaseOver').
--
-- That store, before it had heard its node's best block, measured its
-- blocks against its own best block, found itself well, and took a turn:
-- with an empty Redis it set the fleet tip at its old best block, let the
-- pool go when its next check found it far behind, and once caught up
-- found the way from the tip too long, and started the pool again. And
-- its member took a turn before the web server had checked anything at
-- all, since it started well.
farBehind :: Bool -> Bed -> IO ()
farBehind occupied bed = withRamDir $ \dir -> do
  withMemberIn bed dir $ \_ server -> converges bed server 60
  let mineAway = void (generateTo bed.node (farthest + 10) bed.miner)
  if occupied
    then withRamDir $ \other -> withMemberIn bed other $ \keeper server -> do
      converges bed server 90
      mineAway
      converges bed server 60
      -- the other store has moved the fleet tip to the node's best block
      top <- nodeHeight
      atTop <- within 600 ((== Just top) <$> fleetHeight keeper)
      unless atTop $ expectationFailure "The other store did not move the fleet tip to the node's best block"
      comesBack dir top
    else do
      mineAway
      flush bed
      nodeHeight >>= comesBack dir
  where
    -- look every twentieth of a second, so many times at most, until it
    -- holds
    within n check = do
      done <- check
      if done || n <= (0 :: Int) then return done else threadDelay 50000 >> within (n - 1) check
    allowed = 3
    alarms = ["starting the shared mempool again", "let the keeping of the pool go"]
    nodeHeight = rpc bed.node "getblockcount" [] >>= \case
      Number n -> return (round n :: Integer)
      v -> fail ("Not a height: " <> show v)
    storeHeight store =
      Q.getBestBlock store.db >>= \case
        Nothing -> return 0
        Just h -> maybe 0 (toInteger . (.height)) <$> Q.getBlock store.db h
    -- the height of the fleet tip, by the node, which has every block
    fleetHeight store = case store.fleet of
      Nothing -> fail "The store has no fleet"
      Just m ->
        memberTip m >>= \case
          Nothing -> return Nothing
          Just bytes -> case decode bytes of
            Left e -> fail ("Not a block hash: " <> e)
            Right h -> do
              header <- rpc bed.node "getblockheader" [String (blockHashToHex h)]
              case field "height" header of
                Just (Number n) -> return (Just (round n :: Integer))
                _ -> fail ("No height in " <> show header)
    -- the store starts again on its folder, behind the node at this
    -- height, with a logger that keeps the warnings that must not come
    comesBack dir top = do
      warned <- newIORef []
      let base = bed.logger
          watching =
            base
              { push = \line -> do
                  let said = B8.unpack (fromLogStr line)
                  when (any (`isInfixOf` said) alarms) (modifyIORef' warned (said :))
                  base.push line
              } ::
              Logger
          strict w = w {maxLaggingBlocks = allowed}
          watched = Bed {pod = bed.pod, node = bed.node, net = bed.net, miner = bed.miner, redisURL = bed.redisURL,
                         logger = watching, logTail = bed.logTail, mirrors = bed.mirrors}
      withMemberWeb id strict watched dir $ \store _ -> do
        member <- maybe (fail "The store has no fleet") return store.fleet
        start <- storeHeight store
        start `shouldSatisfy` (< top - toInteger farthest)
        -- each look: the turns of its member, then its height, then the
        -- fleet tip: a turn counted before a height that was still behind
        -- was taken before the store caught up
        looks <- newIORef []
        let look = do
              turns <- readTVarIO member.turns
              ours <- storeHeight store
              tip <- fleetHeight store
              modifyIORef' looks ((turns, ours, tip) :)
              return (ours >= top && turns > 0 && tip == Just top)
        caught <- within 1800 look
        unless caught $ expectationFailure "The store did not catch up, take a turn and have the fleet tip at the top"
        -- a lease and two seconds more, looking still: a pool let go would
        -- be said by then
        forM_ [1 .. testClocks.lease `div` 50 + 40] $ \_ -> look >> threadDelay 50000
        seen <- reverse <$> readIORef looks
        said <- reverse <$> readIORef warned
        let tips = [t | (_, _, Just t) <- seen]
            early = [(turns, ours) | (turns, ours, _) <- seen, turns > 0, ours < top - toInteger allowed]
            back = [(t, u) | (t, u) <- zip tips (drop 1 tips), u < t]
            below = if occupied then filter (< top) tips else []
            -- every way in which it went wrong, at once
            wrong =
              ["turns taken behind the node, at heights: " <> show early | not (null early)]
                <> ["the fleet tip moved back: " <> show back | not (null back)]
                <> ["the fleet tip was below the node's best block: " <> show below | not (null below)]
                <> map ("it warned: " <>) said
        wrong `shouldBe` []

-- | A store that has not heard its node's best block since it started:
-- it cannot tell how far behind it is. Its health fails, with 503, with
-- no height of the node and no difference in its check of the blocks
-- (@null@, never a number that was not measured), and says why; its
-- member takes no turn. Once it hears that block, it is healthy. It said
-- once that it had every block up to the best header, the best header
-- being its own best block.
--
-- The window lasts a moment after a store starts, too short to look into,
-- and a store does not start while its node answers nothing (it needs the
-- node to decide where to read its blocks): the web server of a real
-- store is given what the store heard through a gate, shut and then
-- opened.
unheard :: Bed -> IO ()
unheard bed = withRamDir $ \dir -> do
  withMemberIn bed dir $ \_ server -> converges bed server 60
  gate <- newTVarIO False
  let shut w =
        w {store = w.store {nodeHealth = gated gate w.store.nodeHealth}} :: WebConfig
  withMemberWeb id shut bed dir $ \store server -> do
    -- the first check, and those after
    forM_ [1 .. 3 :: Int] $ \_ -> do
      (code, health) <- getJSON server "/health"
      code `shouldBe` 503
      let blocks k = field "blocks" health >>= field k
      (blocks "headers", blocks "diff", blocks "ok") `shouldBe` (Just Null, Just Null, Just (Bool False))
      blocks "text" `shouldSatisfy` \case
        Just (String t) -> "The best block of the node is not known yet" `T.isPrefixOf` t
        _ -> False
      threadDelay 1000000
    turns <- maybe (fail "The store has no fleet") (readTVarIO . (.turns)) store.fleet
    turns `shouldBe` 0
    atomically (writeTVar gate True)
    converges bed server 90
    healthy <- within 200 $ (== 200) . fst <$> getJSON server "/health"
    healthy `shouldBe` True
    (_, health) <- getJSON server "/health"
    (field "blocks" health >>= field "ok") `shouldBe` Just (Bool True)
  where
    gated gate given =
      given {nodeBest = readTVar gate >>= \open -> if open then given.nodeBest else return Nothing} :: HealthReads
    within n check = do
      done <- check
      if done || n <= (0 :: Int) then return done else threadDelay 50000 >> within (n - 1) check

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
-- The machine says so once it has taken in everything that its last
-- reading of the node named, whatever the node took after it: on a node
-- that never stops, a fetch is out at almost every instant, and a store
-- that waited for an instant with nothing on its way waited tens of
-- seconds under load, or for ever ("Haskoin.Store.Mirror",
-- 'Haskoin.Store.Mirror.isSynced'). This is the test of that rule against
-- real nodes; the model's run of unceasing traffic is its proof.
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
  withMemberIn bed dir $ \_ server -> settles bed server 60

-- | A store that follows its node, by its RPC and its ZeroMQ socket
-- (t'Haskoin.Store.FollowNode'): the node is its one source
-- ("Haskoin.Store.Follower"), and there is no connection of the
-- peer-to-peer protocol.
--
-- It starts from nothing on a node that has 150 blocks and a mempool.
-- It must have the blocks, which come over the RPC; the mempool, which
-- the node names when asked; what the node takes after that, which the
-- node publishes; the block that the node finds then, which it publishes
-- too; and the node's chain and mempool when it takes that block back,
-- which puts what the block had back in its mempool, and then when it
-- finds two others in its place ('reorganise'). Its health says that
-- the RPC and the socket of its node are both connected, that the node
-- is out of its initial download and that the store follows it; it is
-- healthy, and its health says nothing of peers.
alone :: Bed -> IO ()
alone bed = withRamDir $ \dir -> do
  roots <- fund bed 40
  let (earlier, later) = splitAt 20 roots
  submit bed (map (chainOf 4) earlier)
  withMemberIn bed dir $ \_ server -> do
    converges bed server 120
    (_, health) <- getJSON server "/health"
    field "peers" health `shouldBe` Nothing
    nodeLinksOf health `shouldBe` [("json-rpc", True), ("zmq", True)]
    mapM (\k -> field "node" health >>= field k) ["synced", "following", "ok"] `shouldBe` Just (map Bool [True, True, True])
    field "ok" health `shouldBe` Just (Bool True)
    -- with both, there is nothing to put right
    field "warnings" health `shouldBe` Nothing
    -- 'settles': the check of the proof of 'converges', after each kind
    -- of event
    submit bed (map (chainOf 4) later)
    settles bed server 30
    void (generateTo bed.node 1 bed.miner)
    settles bed server 30
    reorganise bed 1 (converges bed server 60)
    settles bed server 60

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
-- mempool of the node ("Haskoin.Store.Mirror.Run"): the store says that
-- its mempool is in sync as soon as it has taken in what the node named,
-- with no time to wait for. A regtest that waited twenty seconds for that
-- before each of its tests took four times as long. It prints the time, which the report of the change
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
    lookup "json-rpc" (nodeLinksOf health) `shouldBe` Just True
    standing server True 120
    void (generateTo bed.node 1 bed.miner)
    submit bed (map (chainOf 4) later)
    converges bed server 30
    (_, later') <- getJSON server "/health"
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

-- | A store that is given no node to follow: it stops at once, before it
-- opens anything, and says so. The program always gives one, found or
-- started ("Haskoin.Store.Start"); a library user who gives none has made
-- a mistake ("Haskoin.Store.Manager.Node").
refusesRpcAlone :: IO ()
refusesRpcAlone = withRamDir $ \dir -> withTestLog $ \logger _ -> do
  -- nothing is listening at these: the store must stop before it tries
  let cfg =
        (baseConfig btcRegTest logger dir "redis://127.0.0.1:1")
          { follow = Nothing
          } ::
          StoreConfig
  try (withStore cfg (\_ -> return ())) >>= \case
    Left (StartupError why) -> T.unpack why `shouldSatisfy` isInfixOf "no node to follow"
    Right () -> expectationFailure "The store started with no node to follow"

-- | A store that follows its node, when the node stops in its tracks, as a
-- node that hangs: its process is stopped (@SIGSTOP@), and its sockets
-- stay open but answer nothing. Each request of @\/health@ asks the link
-- to look at the node, and the call that it makes is given the time that
-- the node gives a request of its own (@-rpcservertimeout@, three seconds
-- here, thirty in 'Haskoin.Store.defaultClocks'): its health then says
-- that the RPC is not connected, and the store is unhealthy. When the node goes on
-- (@SIGCONT@), the link tries it again every 'rpcWait' and the store has
-- it again, with what the node took meanwhile.
nodeStops :: Bed -> IO ()
nodeStops bed = withRamDir $ \dir -> do
  roots <- fund bed 20
  let (earlier, later) = splitAt 10 roots
      bound = 3
      quick c = c {clocks = c.clocks {rpcServerTimeout = bound * 1000000}} :: StoreConfig
  withMemberWeb quick id bed dir $ \_ server -> do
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
    -- not, and the store is healthy while it is, and not while it is not
    rpcIs server up seconds = do
      (_, health) <- getJSON server "/health"
      let healthy = field "ok" health == Just (Bool up)
          linked = lookup "json-rpc" (nodeLinksOf health) == Just up
      if linked && healthy
        then (field "node" health >>= field "ok") `shouldBe` Just (Bool up)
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
    settles bed server 90

-- | A store that follows its node, by its RPC and its ZeroMQ socket
-- (t'Haskoin.Store.FollowNode'), while the node takes hundreds of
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
    -- until the store has the RPC and the socket of its node
    both server seconds = do
      (_, health) <- getJSON server "/health"
      let whole = nodeLinksOf health == [("json-rpc", True), ("zmq", True)]
      unless whole $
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

-- | The heap of a store does not grow with the blocks that it follows.
-- When a loop of the store of peers went through a dictionary, each of
-- six loops kept 33 to 107 bytes per message, a few hundred bytes per
-- block in all: over 5,000 blocks, megabytes. The watch of the node's
-- files that kept every block since the node's last flush kept 1,500
-- bytes a block, 7.5 MB here.
--
-- The store follows the node to its tip, and the heap is measured once it
-- is quiet; the node then finds 5,000 blocks more, in five pieces of a
-- thousand, and the heap is measured again once the store has them and
-- is quiet. Measured in the middle of its work, the heap holds what a
-- step keeps of its last block, whichever the sample catches; quiet at
-- both ends, it reads tens of kilobytes. The limit, 256 kB, fails a leak
-- of 52 bytes a block. The test suite runs with @+RTS -T@; without it,
-- the test is pending.
--
-- What is measured is the store alone: no web server and a logger that
-- keeps nothing. Two buffers that are bounded by design would fill during
-- the 5,000 blocks and hide a leak, as they did when the test ran with
-- them: the log of @\/events@ of the web server (@logLength@, 10,000
-- events, about 150 bytes a block event: 640 kB here), whose bound
-- "Haskoin.Store.Web.EventsSpec" tests, and the tail of the log that the
-- helpers of the tests keep (@withTestLog@, 850 kB of lines).
heapFlat :: Bed -> IO ()
heapFlat bed = do
  enabled <- getRTSStatsEnabled
  unless enabled $ pendingWith "run with +RTS -T to measure the heap"
  withRamDir $ \dir ->
    withStore (storeConfig bed.net silent dir bed.redisURL bed.node) $ \store -> do
      reaches store 60
      early <- rested
      -- in pieces, each within the time that an RPC call may take
      forM_ [1 .. 5 :: Int] $ \_ -> generateTo bed.node 1000 bed.miner
      reaches store 120
      late <- rested
      let growth = fromIntegral late - fromIntegral early :: Integer
      growth `shouldSatisfy` (< 256 * 1024)
  where
    silent = Logger {level = LevelError, source = "", push = \_ -> return ()}
    -- the store has the best block of its node, within so many seconds
    reaches store seconds = do
      start <- getPOSIXTime
      let go = do
            best <- bestBlockHash bed.node
            ours <- fmap blockHashToHex <$> Q.getBestBlock store.db
            now <- getPOSIXTime
            if ours == Just best
              then return ()
              else
                if now - start > fromIntegral (seconds :: Int)
                  then expectationFailure ("The store does not reach the best block of its node: " <> show ours)
                  else threadDelay 200000 >> go
      go
    live = do
      performMajorGC
      (.gc.gcdetails_live_bytes) <$> getRTSStats
    -- the least live heap of samples a third of a second apart, once five
    -- in a row find no less: what the store holds when it is done with
    -- what it was doing; for twelve seconds at most
    rested = live >>= settle (40 :: Int) (0 :: Int)
    settle left still least
      | left <= 0 || still >= 5 = return least
      | otherwise = do
          threadDelay 300000
          now <- live
          if now < least
            then settle (left - 1) 0 now
            else settle (left - 1) (still + 1) least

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
    left <- poolWithdrawNow conn (fleetKeys (cachePrefix bed.net) 32) 32 [encode (txHash tx) | tx : _ <- chains]
    Redis.disconnect conn
    fmap length left `shouldBe` Just 6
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
  left <- poolWithdrawNow conn (fleetKeys (cachePrefix bed.net) 32) 32 [encode (txHash tx) | tx : _ <- chains]
  Redis.disconnect conn
  fmap length left `shouldBe` Just 18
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
    settles bed server 120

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
    settles bed server 15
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
-- its mempool is that of the node, the same transactions and no other;
-- and nothing is on its way that could change that while the node stays
-- as it is.
--
-- The last is a proof, not a wait. The node is first made to hand over
-- whatever it has to publish (@syncwithvalidationinterfacequeue@), and
-- then it is read. The pool of the fleet changes only by what the
-- machine of the store that keeps it says, and by moves of the fleet
-- tip, and each reaches that store's mirror as an event
-- ('Haskoin.Store.Mirror.Run.runnerRest'): so a keeper whose mirror takes
-- no event, has none waiting, waits on no answer of the node, and was last
-- told of the node's best block, will not change the pool before the node
-- does something new. The rests of the bed's mirrors are read before and
-- after the store, and must be the same: then the pool that the store
-- showed is the pool at rest.
--
-- What this cannot see, a message still in the socket of ZeroMQ after the
-- node handed it over, or a change that a clock of the store makes, the
-- two seconds that 'converges' once waited caught when they came within
-- them. 'settles' still waits them, once for each kind of event in the
-- tests of a store against a node.
converges :: Bed -> Server -> Int -> IO ()
converges = convergesWith (return ())

-- | 'converges', with something to do at each look.
convergesWith :: IO () -> Bed -> Server -> Int -> IO ()
convergesWith each bed server seconds = do
  start <- getPOSIXTime
  let go = do
        each
        (node, ours, same, rest) <- lookAt bed server
        now <- getPOSIXTime
        if same && node == ours && rest == Nothing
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
                    show same <> ";",
                    "at rest:",
                    fromMaybe "yes" rest <> ".",
                    "The store says of its path into the pool:",
                    maybe "nothing" T.unpack (fieldOf "mempool" health >>= textField "text")
                  ]
              else threadDelay 250000 >> go
  go
  where
    fieldOf name = \case
      Object o -> KeyMap.lookup name o
      _ -> Nothing

-- | 'converges', and then two seconds in which the store goes on having
-- the best block and the mempool of its node: the wait that 'converges'
-- did each time, kept as a check of its proof. It catches what reaches a
-- store late however it comes: a message that the socket of ZeroMQ held
-- after the node handed it over, a clock of the store, or a way of
-- changing the pool that the proof does not know. The tests of a store
-- against a node use it once for each kind of event that a store takes:
-- transactions, a block, a reorganisation, a loss of Redis or of Valkey,
-- a store started again, a node started again.
settles :: Bed -> Server -> Int -> IO ()
settles bed server seconds = do
  converges bed server seconds
  threadDelay 2000000
  (node, ours, same, _) <- lookAt bed server
  unless (same && node == ours) $
    expectationFailure "The store had the mempool of its node, at rest, and no longer has two seconds later"

-- | Within so many seconds, the store answers from the node's best block,
-- and the mirror of the store that keeps the pool is at rest there, as
-- 'converges' proves it, whatever the pool holds: for a test that shows
-- what a store does not have, such as a transaction whose message was
-- lost, without waiting on a clock to see that it does not come.
atRest :: Bed -> Server -> Int -> IO ()
atRest bed server seconds = do
  start <- getPOSIXTime
  let go = do
        (_, _, same, rest) <- lookAt bed server
        now <- getPOSIXTime
        unless (same && rest == Nothing) $
          if now - start > fromIntegral seconds
            then
              expectationFailure . unwords $
                [ "After",
                  show seconds,
                  "seconds the store is not at rest at the node's best block:",
                  show same,
                  show rest
                ]
            else threadDelay 250000 >> go
  go

-- | One look at the node and at the store: the node's mempool, the
-- store's, whether the store answers from the node's best block, and why
-- the store is not at rest, if it is not ('converges').
lookAt :: Bed -> Server -> IO (Set.Set Text, Set.Set Text, Bool, Maybe String)
lookAt bed server = do
  -- what the node did is handed to its socket of ZeroMQ
  void (rpc bed.node "syncwithvalidationinterfacequeue" [])
  best <- bestBlockHash bed.node
  node <- Set.fromList <$> rawMempool bed.node
  first <- rests
  (_, b) <- getJSON server "/block/best?notx=true"
  (_, m) <- getJSON server "/mempool?limit=1000000"
  second <- rests
  let ours = Set.fromList [t | String t <- list m]
  return (node, ours, textField "hash" b == Just best, restOf best first second)
  where
    -- all at once
    rests = readIORef bed.mirrors >>= atomically . mapM (runnerRest . snd)
    restOf best first second
      | first /= second = Just "a mirror took an event while the store was read"
      | otherwise = case filter (.keeps) first of
          [k]
            | not k.quiet -> Just "the mirror of the keeper has something on its way"
            | fmap blockHashToHex k.tip /= Just best -> Just "the mirror of the keeper is not at the node's best block"
            | otherwise -> Nothing
          [] -> Just "no store keeps the pool"
          _ -> Just "more than one store keeps the pool"
    list = \case
      v@(Array _) -> arr v
      _ -> []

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
    logger :: !Logger,
    -- | the last lines of the log of the stores of the bed
    logTail :: !(IO [String]),
    -- | the mirrors of the stores of the bed that run now, each under a
    -- key of its own: what 'converges' reads of them
    mirrors :: !(IORef [(Unique, Runner)])
  }

withBed :: NodeKind -> (Bed -> IO ()) -> IO ()
withBed kind = withBedOf (nodeContainer kind) kind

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
  withPod (nodePod "mempool" [redisContainer, nodeSpec]) $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    ensureWallet node
    miner <- getNewAddress node
    void $ generateTo node 150 miner
    mirrors <- newIORef []
    withTestLog $ \logger logTail ->
      go
        Bed
          { pod = p,
            node,
            net = nodeNetwork kind,
            miner,
            redisURL = Valkey.redisURL p,
            logger,
            logTail,
            mirrors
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
  -- following the node, by its RPC and its ZeroMQ socket, and reading its
  -- block files where they are
  withStore (change (storeConfig bed.net bed.logger dir bed.redisURL bed.node)) $ \store ->
    listening $ \(sock, server) ->
      withAsync (runWebSocket (changeWeb (nodeWeb bed.node (webConfig bed.logger store))) sock) $ \running ->
        link running >> known store (f store server)
  where
    -- the mirror of the store is among those of the bed while it runs
    known store act = case store.mirror of
      Nothing -> act
      Just runner -> do
        key <- newUnique
        bracket_
          (atomicModifyIORef' bed.mirrors (\ms -> ((key, runner) : ms, ())))
          (atomicModifyIORef' bed.mirrors (\ms -> (filter ((/= key) . fst) ms, ())))
          act

-- | The connections to the node that the @node@ section of a health check
-- says, each kind with whether it is connected.
nodeLinksOf :: Value -> [(Text, Bool)]
nodeLinksOf health =
  [(k, up) | (k, name) <- [("json-rpc", "rpc"), ("zmq", "zmq")], Just (Bool up) <- [field "node" health >>= field name]]

-- | 'withMemberIn' a new folder.
withMember :: Bed -> (Store -> Server -> IO a) -> IO a
withMember bed f = withRamDir $ \dir -> withMemberIn bed dir f
