-- |
-- Module      : Haskoin.Store.MempoolSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- That the shared mempool of a store converges to the mempool of its node,
-- against a real node in Podman: what @docs\/mempool-mirror.md@ guarantees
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
    Control (..),
    withNodeBed,
    withNodeBedOf,
    withMember,
    withMemberIn,
    withMemberOf,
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
import Control.Concurrent.Async (async, forConcurrently_, link, poll, wait, waitCatchSTM, withAsync)
import Control.Concurrent.STM
  ( STM,
    atomically,
    check,
    modifyTVar',
    newEmptyTMVarIO,
    newTVarIO,
    orElse,
    putTMVar,
    readTMVar,
    readTVar,
    readTVarIO,
    registerDelay,
    retry,
    writeTVar,
  )
import Control.Exception (bracket_, finally, throwIO, try)
import Control.Monad (filterM, forM, forM_, replicateM_, unless, void, when)
import Data.Aeson (Value (..), toJSON)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, transpose)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Serialize (decode, encode)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Unique (Unique, newUnique)
import Data.Word (Word64)
import Database.Redis qualified as Redis
import GHC.Clock (getMonotonicTime)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin
  ( Network,
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    addrToText,
    addressHash,
    blockHashToHex,
    btcRegTest,
    encodeHex,
    hexToTxHash,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store
  ( Store (..),
    StoreClocks (..),
    StoreConfig (..),
    WebConfig (..),
    runWebSocket,
    withStore,
  )
import Haskoin.Store.Data (BlockData (..), NodeHealth (..), TxData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..))
import Haskoin.Store.Database.Reader (DatabaseReader)
import Haskoin.Store.Fleet.CacheSpec (Standing (..), answering)
import Haskoin.Store.Fleet.Member (Member (..), farthest, memberShortfall, memberTip)
import Haskoin.Store.Fleet.Pool.Decide (Shortfall (..), shortByReorganisation)
import Haskoin.Store.Fleet.Redis (TipMoved (..))
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.Integration.Valkey qualified as Valkey
import Haskoin.Store.Integration.Wait (holdsWithin, pollWithin)
import Haskoin.Store.IntegrationSpec
  ( Server,
    arr,
    baseConfig,
    getJSON,
    listening,
    nodeWeb,
    storeConfig,
    testClocks,
    webConfig,
    withTestLog,
  )
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Mirror.Run (Rest (..), Runner, runnerKeeps, runnerRest)
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..))
import Haskoin.Store.Services (Backend (..), Secret (..), Valkey (..), backend, nodeOfRunning, withNodeProcess, withSecret, withValkey)
import Haskoin.Store.Startup (StartupError (..), redisConnectInfo)
import System.IO (hPutStrLn, stderr)
import System.Log.FastLogger (fromLogStr)
import System.Mem (performMajorGC)
import System.Posix.Signals (sigCONT, sigSTOP)
import System.Timeout (timeout)
import Test.Hspec
import Test.Podman (ContainerSpec (..), Pod, containerName, podman, withPod)
import Test.Process (restartProgram, signalProgram)
import Text.Printf (printf)

spec :: Spec
spec = do
  describe "A store given no node to follow" $
    it "does not start, and says why" refusesRpcAlone
  do
    -- A scenario runs on Bitcoin Core alone, unless what it checks is
    -- something that the nodes do differently and the store has code
    -- for: Bitcoin Cash Node publishes @hashtx@ and no @sequence@, so the
    -- mirror hears no removal, reads the mempool again at every block,
    -- and is told of the transactions of a block connected or taken
    -- back, its coinbase too ("Haskoin.Store.Mirror"). Following the node
    -- from nothing, through a block and a reorganisation, is that path
    -- end to end: 'alone' on Bitcoin Cash Node, and 'noPeerEver' on
    -- Bitcoin Core, which goes through the same steps from a longer
    -- chain. The sign of a block taken back, which differs too, is
    -- @forgets@ of "Haskoin.Store.NodeAxiomsSpec", with a store that
    -- follows the node; the rest of a reorganisation, which the fleet tip
    -- carries out, does not differ.
    describe "A store that follows its node, on Bitcoin Cash Node" $
      it "has its blocks, its mempool, what the node takes next, its next block and its new chain" $
        withNodeBed BitcoinCashNode alone
    -- Bitcoin Cash Node announces a block's transactions on @hashtx@, which
    -- may reach the store while it is a block behind; Bitcoin Core says
    -- nothing of them on @sequence@, and its races of transactions and
    -- blocks are those of 'hears', 'underTraffic' and 'unceasing'
    describe "A store whose node takes chains while it finds blocks, on Bitcoin Cash Node" $
      it "has every transaction that no block confirmed" (withNodeBed BitcoinCashNode busy)
    -- Bitcoin Cash Node announces the coinbase of a block taken back;
    -- Bitcoin Core announces nothing of it on @sequence@
    describe "A store that hears of the coinbase of a block that its node took back, on Bitcoin Cash Node" $
      it "does not show it as an unconfirmed transaction" $
        withNodeBed BitcoinCashNode staleCoinbase
    let onCore what = describe (what <> ", on Bitcoin Core")
    onCore "A store that follows its node through a reorganisation" $
      it "answers every request meanwhile, each from one state, and has its node's mempool again" $
        withNodeBed BitcoinCore reorganisesInView
    onCore "A store whose node reorganises deeper than the lag that its check of blocks allows" $
      it "stays healthy throughout" (withNodeBed BitcoinCore deeperThanLag)
    onCore "A store whose node reorganises while its mempool holds 6,000 transactions" $
      it "has its node's mempool again within a minute" (withNodeBed BitcoinCore refills)
    onCore "A store that starts at the tip with an empty pool" $
      it "takes the whole mempool of its node, and stays healthy and connected" (withNodeBed BitcoinCore atTheTip)
    -- the one loss of the pool against a real node: the others, a loss
    -- of some transactions behind the keeper and a pool let go while
    -- the store was away, are worlds of the checker of the mirror
    -- ("Haskoin.Store.MirrorSpec": @Dropped@, @PoolRestarts@ and
    -- @StoreRestarts@ of "Haskoin.Store.Mirror.Model")
    onCore "A store whose Redis loses its data while it keeps the pool" $
      it "says that the pool fills again until it has its node's mempool, and stays healthy" $
        withNodeBed BitcoinCore refillsAfterLoss
    onCore "A store that follows its node, started again" $
      it "says that its mempool is in sync within seconds, and syncing at once after a long move" $
        withNodeBed BitcoinCore readyAtOnce
    onCore "A store that follows its node, when the node freezes" $
      it "says within the bound of a call that its RPC is down, and follows the node again when it goes on" $
        withNodeBed BitcoinCore nodeStops
    onCore "A store that follows its node, when the node is stopped and started again" $
      it "follows it again, with nothing asking for its health" $
        withNodeBedDurable BitcoinCore nodeRestarts
    onCore "A store that follows its node, from no chain at all"
      $ it
        "has more than 2,500 blocks, then the mempool, said in sync, what the node finds and takes next, \
        \and its new chain"
      $ withNodeBed BitcoinCore noPeerEver
    onCore "A store that starts while its node takes transactions without a pause" $
      it "says that its mempool is in sync while they still come" (withNodeBed BitcoinCore underTraffic)
    onCore "A store whose node never stops taking transactions" $
      it "answers from each new block within seconds of it" (withNodeBedNaming 1000 BitcoinCore unceasing)
    -- the first start of a store on testnet4: the fleet's rules are the
    -- same on both chains, and the test is of them. One node for both:
    -- with an empty Redis first, then beside a store at the node's tip,
    -- which the first leaves behind it, more blocks ahead
    onCore "A store that starts far behind its node"
      $ it
        "takes no turn before it has caught up, neither restarts the pool nor lets it go, in a fleet with an \
        \empty Redis, and the fleet tip never moves back beside a store at the node's tip"
      $ withNodeBed BitcoinCore (\bed -> farBehind False bed >> farBehind True bed)
    onCore "A store that has not heard its node's best block" $
      it "fails its check of blocks with no height of the node, and takes no turn, until it hears it" $
        withNodeBed BitcoinCore unheard
    onCore "A store that follows its node through bursts of transactions" $
      it "has what the node takes as fast as the node takes it, with no reading of its mempool" $
        withNodeBed BitcoinCore hears
    -- what the store does with its Redis does not depend on the node
    onCore "A store that keeps the pool, stopped while its Redis is frozen" $
      it "stops within its lease" (withNodeBed BitcoinCore redisFrozen)
    describe "A store that follows its node through 2,000 blocks, on Bitcoin Cash Node" $
      it "keeps its heap flat" (withNodeBed BitcoinCashNode heapFlat)

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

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
    -- look until it holds, for so many twentieths of a second at most
    within :: Int -> IO Bool -> IO Bool
    within n = holdsWithin (fromIntegral n / 20)
    allowed = 3
    alarms = ["starting the shared mempool again", "let the keeping of the pool go"]
    nodeHeight =
      rpc bed.node "getblockcount" [] >>= \case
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
          watched =
            Bed
              { control = bed.control,
                node = bed.node,
                net = bed.net,
                miner = bed.miner,
                redisURL = bed.redisURL,
                logger = watching,
                logTail = bed.logTail,
                mirrors = bed.mirrors
              }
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
      let blocks k = checkData "blocks" k health
          outcome k = checkOf "blocks" health >>= field k
      (blocks "headers", blocks "lag", outcome "ok") `shouldBe` (Just Null, Just Null, Just (Bool False))
      outcome "text" `shouldSatisfy` \case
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
    (checkOf "blocks" health >>= field "ok") `shouldBe` Just (Bool True)
  where
    gated gate given =
      given {nodeBest = readTVar gate >>= \open -> if open then given.nodeBest else return Nothing} :: HealthReads
    within :: Int -> IO Bool -> IO Bool
    within n = holdsWithin (fromIntegral n / 20)

-- | Wait, for so many half seconds at most, until the health of a store
-- says this of its mempool: whether it is @synced@.
standing :: Server -> Bool -> Int -> IO ()
standing server want halves = do
  let says = do
        (_, health) <- getJSON server "/health"
        return (checkData "mempool" "synced" health)
  pollWithin (fromIntegral halves / 2) (\x -> if x == Just (Bool want) then Just () else Nothing) says >>= \case
    Just () -> return ()
    Nothing -> do
      said <- says
      unless (said == Just (Bool want)) . expectationFailure . unwords $
        ["The store does not come to say that its mempool is synced:", show want <> ";", "it says", show said]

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
    -- the store starts once the node has taken a hundred, about as many
    -- as two seconds bring
    flowing <- holdsWithin 60 ((>= 100) . length <$> rawMempool bed.node)
    unless flowing $ expectationFailure "The node does not take the transactions"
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
          let asked = fromMaybe 0 (checkData "mempool" "pending" h >>= number)
              there = nodeLinksOf h == [("json-rpc", True), ("zmq", True)]
          modifyIORef' worst $ \(p, seen, lost) ->
            (max p asked, seen || there, lost || (seen && not there))
    convergesWith sample bed server 120
    -- the store may have its node's mempool before its health is next
    -- checked, which is when it first says that it has the link: look
    -- until it does, for longer than the time between two checks
    void . holdsWithin 60 $ do
      (_, seen, _) <- readIORef worst
      if seen then return True else False <$ sample
    (waiting, seen, lost) <- readIORef worst
    -- what the health check of a store allows, by default
    waiting `shouldSatisfy` (<= 10000)
    (seen, lost) `shouldBe` (True, False)
  where
    number = \case
      Number n -> Just (round n)
      _ -> Nothing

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
    mapM (\k -> checkData "node" k health) ["synced", "following"] `shouldBe` Just (map Bool [True, True])
    (checkOf "node" health >>= field "ok") `shouldBe` Just (Bool True)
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

-- | A reorganisation of six blocks out and seven in, at a store that
-- allows a lag of three blocks (@--max-lagging-blocks@): while it takes
-- the six back, its database is up to seven blocks below the node's best.
-- Measured by its database, its check of blocks would fail for that
-- moment, with @\/health@, and its member would take no turns
-- (@memberWellBy@), though the store is only walking: its lag is that of
-- the block it walked from until its walk is over. The
-- health check logs each change of the health ("No longer healthy"), and
-- the test watches that log, so a failure that lasts a moment is seen,
-- whatever the load of the machine.
--
-- The node moves from its old best block to the new branch in one step,
-- as a node does that is given a longer branch ('branchAside'). A node
-- told to forget its blocks and then to find new ones ('reorganise')
-- climbs back one block at a time, at its own pace, and its pace is not
-- the store's to keep: in Nix's sandbox, where each write of its wallet
-- took 20 ms, Bitcoin Core found the first two new blocks, waited 180 ms
-- for its queue of notifications to drain (it waits when more than ten
-- are pending), then found the five others within a millisecond. The
-- store's walk had ended, in step with the node at the second, and the
-- node was then five blocks ahead of it: a store behind by more than its
-- lag, which the check is there to say, and no walk. Outside the sandbox
-- the same happens when the node's folder is on a disk (115 ms a write).
deeperThanLag :: Bed -> IO ()
deeperThanLag bed = withRamDir $ \dir -> do
  switch <- branchAside bed 6
  warned <- newIORef []
  let base = bed.logger
      watching =
        base
          { push = \line -> do
              let said = B8.unpack (fromLogStr line)
              when ("No longer healthy" `isInfixOf` said) (modifyIORef' warned (said :))
              base.push line
          } ::
          Logger
      strict w = w {maxLaggingBlocks = 3}
      watched =
        Bed
          { control = bed.control,
            node = bed.node,
            net = bed.net,
            miner = bed.miner,
            redisURL = bed.redisURL,
            logger = watching,
            logTail = bed.logTail,
            mirrors = bed.mirrors
          }
  withMemberWeb id strict watched dir $ \store server -> do
    converges bed server 60
    healthy <- holdsWithin 60 ((== 200) . fst <$> getJSON server "/health")
    unless healthy $ expectationFailure "The store was not healthy before the reorganisation"
    readIORef warned `shouldReturn` []
    switch
    converges bed server 120
    timeout 60000000 (atomically (store.nodeHealth.reorganising >>= check . not))
      >>= maybe (expectationFailure "The store did not end its walk") return
    fst <$> getJSON server "/health" `shouldReturn` 200
    readIORef warned `shouldReturn` []

-- | A store that follows its node through a reorganisation answers every
-- request meanwhile, each from one state, and has the node's mempool
-- again at the end. The fleet tip moves over the reorganisation as over
-- any other way: what the new blocks confirm leaves the pool, and so does
-- what spends from a transaction of the abandoned blocks that they do not
-- confirm, or from what they spend ('Haskoin.Store.Fleet.Member.changeOfWay').
--
-- The node's mempool holds the children of four parents that the last
-- three blocks confirmed, in chains of five. The node (Bitcoin Core: the
-- test needs @generateblock@) takes the three blocks back and finds four
-- in their place: the first
-- confirms a transaction that spends what the first parent spends, the
-- second confirms the second parent, the two others nothing. So the
-- children of the first parent die for good, those of the second stay,
-- and those of the two others die with the move and come back with the
-- mirror's next reading, when the node has their parents in its mempool
-- again.
--
-- All along, a thread asks the store, over HTTP, for its best block and
-- its mempool, each answered 200; and reads the pool as a request does,
-- at one pin, from the view at the fleet tip ('answering'): no transaction
-- of the pool spends an output that neither the chain at the tip nor the
-- pool has, none is confirmed there, and none spends what the chain
-- spends. A read that the tip moved under is read again, as a request
-- is. The store's @\/health@ says that it reorganises at some point,
-- and stays healthy. The move counts itself in Redis, so that every
-- @\/health@ says @restoring@ from that moment ('memberShortfall'), and
-- the keeper says it restored once the pool holds what the node took
-- back; @\/health@ then says @restoring@ false.
reorganisesInView :: Bed -> IO ()
reorganisesInView bed = withRamDir $ \dir -> do
  roots <- fund bed 4
  let chains = map (chainOf 6) roots
  -- the parents in a block, and two blocks with nothing but their
  -- coinbases after it: the three blocks to take back
  submit bed (map (take 1) chains)
  void (generateTo bed.node 3 bed.miner)
  submit bed (map (drop 1) chains)
  withMemberWeb id id bed dir $ \store server -> do
    converges bed server 120
    member <- maybe (fail "The store has no fleet") return store.fleet
    earlier <- memberShortfall member
    shortByReorganisation earlier `shouldBe` False
    stop <- newTVarIO False
    sawWalk <- newTVarIO False
    let sample (n, faults, codes) = do
          walking <- atomically store.nodeHealth.reorganising
          when walking (atomically (writeTVar sawWalk True))
          read' <- try (answering member poolFaults)
          (best, _) <- getJSON server "/block/best?notx=true"
          (pool, _) <- getJSON server "/mempool?limit=1000000"
          (health, _) <- getJSON server "/health"
          let found = case read' of
                Right (Answered fs) -> fs
                Right _ -> []
                Left TipMoved -> []
          done <- readTVarIO stop
          let now = (n + 1 :: Int, faults <> found, [c | c <- [best, pool, health], c /= 200] <> codes)
          if done then return now else sample now
    sampler <- async (sample (0, [], []))
    other <- getNewAddress bed.node
    first <- firstOfLast bed 3
    (root0, value0) <- maybe (fail "No root") return (listToMaybe roots)
    parent1 <- maybe (fail "No second chain") return (listToMaybe (concat (take 1 (drop 1 chains))))
    let rival = spend root0 [TxOut (value0 - 2 * fee) lock]
        block txs = void (rpc bed.node "generateblock" [String other, toJSON txs])
    void (rpc bed.node "invalidateblock" [String first])
    block [encodeHex (encode rival)]
    block [encodeHex (encode parent1)]
    block ([] :: [Text])
    block ([] :: [Text])
    converges bed server 120
    atomically (writeTVar stop True)
    (n, faults, codes) <- wait sampler
    hPutStrLn stderr ("Read the pool " <> show n <> " times while the store reorganised")
    faults `shouldBe` []
    codes `shouldBe` []
    readTVarIO sawWalk `shouldReturn` True
    held <- length <$> rawMempool bed.node
    -- the children of the second parent and the two last chains whole
    held `shouldBe` 5 + 2 * 6
    whole <- holdsWithin 60 (not . shortByReorganisation <$> memberShortfall member)
    unless whole $ expectationFailure "The store still says that its pool is short"
    later <- memberShortfall member
    -- the move counted itself: the pool was short from then until the
    -- keeper took in a reading made after it
    later.reorganisations `shouldSatisfy` (> earlier.reorganisations)
    (code, health) <- getJSON server "/health"
    code `shouldBe` 200
    checkData "mempool" "restoring" health `shouldBe` Just (Bool False)
  where
    -- what is wrong with the pool at the pin of a request, against the view
    -- of the fleet tip that it answers from
    poolFaults :: DatabaseReader -> PoolReads -> IO [String]
    poolFaults db pool = do
      ids <- map snd <$> pool.page 0 0
      let held = Set.fromList ids
      bodies <- map fst <$> pool.bodies ids
      fmap concat . forM (zip ids bodies) $ \(t, body) -> case body of
        Nothing -> return ["listed and without a body: " <> show t]
        Just td -> do
          confirmed <- isJust <$> Q.getTxRef db t
          let ins = [i.outpoint | i <- td.tx.inputs]
          missing <- filterM (\o -> (&&) (not (Set.member o.hash held)) . isNothing <$> Q.getTxRef db o.hash) ins
          spent <- filterM (fmap isJust . Q.getChainSpender db) ins
          return $
            ["confirmed at the tip: " <> show t | confirmed]
              <> ["spends from what is nowhere: " <> show t <> " " <> show missing | not (null missing)]
              <> ["spends what the tip spends: " <> show t | not (null spent)]

-- | A store that keeps the pool, whose Redis loses its data: the keeper
-- takes the keeping anew and its mirror reads its node's mempool into the
-- empty pool, in the open. From the loss, @\/health@ says that the pool
-- fills again, from the counts in Redis, and the mirror says so too
-- (@refilling@, @rebuilding@ of the check @fleet@ of @\/health@,
-- which is degraded then, and healthy), and says so no more once the pool
-- is the node's again. The node's mempool holds 2,400 transactions, so
-- that the refill lasts long enough for the flag to be seen.
refillsAfterLoss :: Bed -> IO ()
refillsAfterLoss bed = withRamDir $ \dir -> do
  roots <- fund bed 100
  submit bed (map (chainOf 24) roots)
  withMemberIn bed dir $ \store server -> do
    converges bed server 300
    let filling = (.refilling) <$> store.nodeHealth.mempool
    atomically filling `shouldReturn` False
    seen <- async (atomically (filling >>= check))
    flush bed
    -- at once, from Redis: no keeper filled the pool of the Redis since
    (_, lost) <- getJSON server "/health"
    checkData "fleet" "rebuilding" lost `shouldBe` Just (Bool True)
    timeout 60000000 (wait seen)
      >>= maybe (expectationFailure "The store did not say that the pool fills again") return
    converges bed server 120
    timeout 60000000 (atomically (filling >>= check . not))
      >>= maybe (expectationFailure "The store still says that the pool fills again") return
    (code, health) <- getJSON server "/health"
    code `shouldBe` 200
    checkData "fleet" "rebuilding" health `shouldBe` Just (Bool False)

-- | The store's mempool after a reorganisation, against the owner's bound:
-- losing the mempool while the store reorganises is acceptable as long as
-- it can be had again within a minute. The pool is emptied when the fleet
-- tip moves back, and filled again from the node's mempool, which the
-- store reads, fetches a thousand transactions at a time, and puts in
-- the pool a hundred to a decision ("Haskoin.Store.Mirror",
-- 'Haskoin.Store.Fleet.Member.memberPut').
--
-- The node's mempool holds 6,000 transactions, in chains of 24, and the
-- node takes back three blocks that hold nothing but their coinbases (so
-- that what is taken back is the chain, and the mempool is what a busy
-- node has), and finds four others in their place. The test runs on
-- Bitcoin Core: the refill is the fleet's and the mirror's fetch, the
-- same on both nodes. It times, from the call that makes the node forget
-- the blocks until the store has the node's best block and the same
-- mempool ('converges'), and prints it with the time at which the store
-- began to reorganise. The bound is a minute.
--
-- Measured on the release build, when the test ran on both nodes, on a
-- workstation that ran other suites at the same time, with the puts and the fetch in four parts: the 6,000
-- took 1.7 to 1.8 s on Bitcoin Core and 2.6 to 2.8 s on Bitcoin Cash
-- Node, against 1.85 and 3.09 s with the fetch on one connection, and 4.3
-- and 4.6 s with the transactions offered one at a time. What that means
-- for a mempool of mainnet is in @docs\/mempool-mirror.md@, "After a
-- reorganisation".
refills :: Bed -> IO ()
refills bed = withRamDir $ \dir -> do
  let chains = 250
      each = 24
  roots <- fund bed chains
  -- blocks with nothing but their coinbases, to be taken back
  void (generateTo bed.node 3 bed.miner)
  submit bed (map (chainOf each) roots)
  withMemberIn bed dir $ \store server -> do
    converges bed server 300
    rawMempool bed.node >>= (`shouldBe` chains * each) . length
    watch <- async $ do
      atomically (store.nodeHealth.reorganising >>= check)
      getMonotonicTime
    begun <- getMonotonicTime
    reorganiseKeeping bed 3
    converges bed server 120
    done <- getMonotonicTime
    up <- wait watch
    held <- length <$> rawMempool bed.node
    hPutStrLn stderr . unwords $
      [ "After a reorganisation of 3 blocks, with",
        show held,
        "transactions in the node's mempool: the store reorganised",
        printf "%.3f" (up - begun),
        "seconds after the node began, and had the node's mempool after",
        printf "%.3f" (done - begun)
      ]
    held `shouldBe` chains * each
    (done - begun) `shouldSatisfy` (< 60)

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
  first <- firstOfLast bed depth
  void (rpc bed.node "invalidateblock" [String first])
  between
  new <- generateTo bed.node (depth + 1) other
  length new `shouldBe` depth + 1

-- | Make the node (Bitcoin Core: the blocks must hold their coinbases
-- alone) find a branch that leaves its last so many blocks and is one
-- block longer, and keep it aside, forgotten, on its old best block:
-- the action given makes the node remember it, and the node then moves
-- to its new best block in one step, as it does when a peer gives it a
-- longer branch, with no best block in between. Run before the store
-- starts: the node goes down and back up while it finds the branch.
branchAside :: Bed -> Int -> IO (IO ())
branchAside bed depth = do
  old <- bestBlockHash bed.node
  -- not to the address of the blocks taken back ('reorganiseKeeping')
  other <- getNewAddress bed.node
  first <- firstOfLast bed depth
  void (rpc bed.node "invalidateblock" [String first])
  new <- generateTo bed.node (depth + 1) other
  (start, end) <- case (new, reverse new) of
    (h : _, e : _) | length new == depth + 1 -> return (h, e)
    _ -> fail ("The node found " <> show (length new) <> " blocks of the branch, not " <> show (depth + 1))
  void (rpc bed.node "invalidateblock" [String start])
  void (rpc bed.node "reconsiderblock" [String first])
  bestBlockHash bed.node `shouldReturn` old
  return $ do
    void (rpc bed.node "reconsiderblock" [String start])
    bestBlockHash bed.node `shouldReturn` end

-- | The hash of the first of the last so many blocks of the node's chain:
-- the block to forget to take them all back.
firstOfLast :: Bed -> Int -> IO Text
firstOfLast bed depth = do
  top <-
    rpc bed.node "getblockcount" [] >>= \case
      Number n -> return (round n :: Int)
      v -> fail ("Unexpected answer to getblockcount: " <> show v)
  rpc bed.node "getblockhash" [Number (fromIntegral (top - depth + 1))] >>= \case
    String h -> return h
    v -> fail ("Unexpected answer to getblockhash: " <> show v)

-- | Make the node (Bitcoin Core, which has @generateblock@) leave its last
-- so many blocks, and keep its mempool: it finds one more than that in
-- their place, empty, so that no block takes what its mempool holds. The
-- blocks taken back must hold nothing but their coinbases, or what they
-- confirmed joins the mempool.
reorganiseKeeping :: Bed -> Int -> IO ()
reorganiseKeeping bed depth = do
  -- not to the address of the blocks taken back, whose twins the node
  -- refuses as known to be invalid when they are made in the same second
  other <- getNewAddress bed.node
  first <- firstOfLast bed depth
  void (rpc bed.node "invalidateblock" [String first])
  replicateM_ (depth + 1) (rpc bed.node "generateblock" [String other, toJSON ([] :: [Text])])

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
    -- the store follows once that chain is the longer, and it stays so:
    -- nothing comes late, within the time that 'settles' gives
    void (generateTo bed.node 1 other)
    settles bed server 60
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
    filter ((/= 0) . fst) early `shouldBe` []
    -- and its mempool is not in sync, from the moment that it has its
    -- node to read until it has every block
    filter snd early `shouldBe` []
    converges bed server 600
    (_, health) <- getJSON server "/health"
    let count name = checkData "blocks" name health
    count "blocks" `shouldBe` count "headers"
    count "blocks" `shouldSatisfy` \case
      Just (Number n) -> n > 2500
      _ -> False
    field "ok" health `shouldBe` Just (Bool True)
    field "peers" health `shouldBe` Nothing
    nodeLinksOf health `shouldBe` [("json-rpc", True), ("zmq", True)]
    mapM (\k -> checkData "node" k health) ["synced", "following"] `shouldBe` Just (map Bool [True, True])
    (checkOf "node" health >>= field "ok") `shouldBe` Just (Bool True)
    -- with both, there is nothing to put right
    field "warnings" health `shouldBe` Nothing
    -- within the time that a node is given to answer, it says that its
    -- mempool is in sync, and has been
    standing server True 120
    (_, synced) <- getJSON server "/health"
    checkData "mempool" "primed" synced `shouldBe` Just (Bool True)
    checkData "mempool" "sync" synced `shouldBe` Nothing
    -- 'settles': the check of the proof of 'converges', after each kind
    -- of event
    void (generateTo bed.node 1 bed.miner)
    settles bed server 30
    submit bed (map (chainOf 4) later)
    settles bed server 30
    (_, later') <- getJSON server "/health"
    lookup "json-rpc" (nodeLinksOf later') `shouldBe` Just True
    reorganise bed 3 (converges bed server 60)
    settles bed server 60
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
    catchingUp :: Store -> Int -> [Tx] -> [(Int, Bool)] -> IO [(Int, Bool)]
    catchingUp store top txs seen = do
      path <- atomically (store.nodeHealth.mempool :: STM MirrorHealth)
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
          catchingUp store top txs' ((fromIntegral path.known, path.synced) : seen)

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
    bed.control.freezesNode
    flip finally (bed.control.thawsNode) $ do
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
      let says health =
            let healthy = field "ok" health == Just (Bool up)
                linked = lookup "json-rpc" (nodeLinksOf health) == Just up
             in if linked && healthy then Just health else Nothing
      pollWithin (fromIntegral (seconds :: Int)) says (snd <$> getJSON server "/health") >>= \case
        Just health -> (checkOf "node" health >>= field "ok") `shouldBe` Just (Bool up)
        Nothing -> expectationFailure ("The health does not say that the RPC is " <> (if up then "up" else "down"))

-- | A store that keeps the pool, stopped while its Redis is frozen, as a
-- Redis is when its machine stalls: the process is stopped (@SIGSTOP@), so
-- that Redis takes connections and answers nothing. The store gives the
-- keeping up as it stops ('Haskoin.Store.Fleet.Lease.releaseLease'), and
-- waited for Redis for as long as Redis did, in a cleanup that nothing
-- could cut short: the stop never ended. It must end within the lease,
-- past which the release gains nothing, and a few seconds more for the
-- rest of the stop. The bound of the test stands for never.
redisFrozen :: Bed -> IO ()
redisFrozen bed = withRamDir $ \dir -> do
  frozen <- newEmptyTMVarIO
  let member = withMemberIn bed dir $ \store _ -> do
        runner <- maybe (fail "The store has no mirror") return store.mirror
        keeps <- timeout 120000000 (atomically (runnerKeeps runner >>= check))
        when (isNothing keeps) $ expectationFailure "The store did not take the keeping of the pool"
        bed.control.freezesRedis
        atomically (putTMVar frozen ())
  withAsync member $ \stopping ->
    flip finally (bed.control.thawsRedis) $ do
      -- the store froze its Redis, or ended before it could
      atomically ((Left <$> waitCatchSTM stopping) `orElse` (Right <$> readTMVar frozen)) >>= \case
        Left (Left e) -> throwIO e
        Left (Right ()) -> expectationFailure "The store stopped before its Redis was frozen"
        Right () -> return ()
      began <- getMonotonicTime
      ended <- timeout (fromIntegral testClocks.lease * 1000 + 5000000) (wait stopping)
      took <- getMonotonicTime
      hPutStrLn stderr ("The store stopped " <> show (took - began) <> " s after its Redis froze")
      ended `shouldBe` Just ()

-- | A store that follows its node, when the node is stopped and started
-- again, as when it is upgraded, and nothing asks for the health of the
-- store meanwhile: nothing but the link itself can find the node again.
-- The node takes transactions and finds a block once it is back, which
-- the store must have. While the node is away, its socket for ZeroMQ is
-- gone and the library of ZeroMQ connects to it again by itself; the
-- counters of the node start again from nothing, which the link takes as
-- a loss, and reads everything again.
--
-- From when its link loses the node until it has checked where the new
-- run of the node holds the blocks of its chain, the store does not say
-- that it follows its node: the mirror reads the node's mempool at once,
-- and a store that said @following@ then, and began its check a moment
-- later, was healthy and in step for a client that looked, and unhealthy
-- for its next request (a sync of haskoin-wallet, 11 Dec 2026). A thread
-- watches every change of the node's part of the health, against the
-- log's word that the check is done, which comes before the check lets
-- go of @checking@.
nodeRestarts :: Bed -> IO ()
nodeRestarts bed = withRamDir $ \dir -> do
  roots <- fund bed 20
  let (earlier, later) = splitAt 10 roots
  checked <- newTVarIO False
  let base = bed.logger
      watching =
        base
          { push = \line -> do
              when ("Checked where the node's files hold the" `B.isInfixOf` fromLogStr line) $
                atomically (writeTVar checked True)
              base.push line
          } ::
          Logger
      watched =
        Bed
          { control = bed.control,
            node = bed.node,
            net = bed.net,
            miner = bed.miner,
            redisURL = bed.redisURL,
            logger = watching,
            logTail = bed.logTail,
            mirrors = bed.mirrors
          }
  withMemberIn watched dir $ \store server -> do
    submit bed (map (chainOf 4) earlier)
    converges bed server 120
    -- the check of the start, then none until the node starts again
    timeout 60000000 (atomically (readTVar checked >>= check))
      >>= maybe (expectationFailure "The store did not check its chain at its start") return
    atomically (writeTVar checked False)
    unchecked <- newTVarIO []
    withAsync (watch store checked unchecked False Nothing) $ \watcher -> do
      link watcher
      bed.control.restartsNode
      -- no wallet is needed from here: the transactions are signed by none,
      -- and the blocks are paid to an address of before
      waitRpc bed.node
      submit bed (map (chainOf 4) later)
      void (generateTo bed.node 1 bed.miner)
      settles bed server 90
    readTVarIO checked `shouldReturn` True
    readTVarIO unchecked `shouldReturn` []
  where
    -- each change of the node's part of the health: once the link lost
    -- the node, one that says the store follows it before the check of
    -- the node's new run is done is wrong
    watch store checked unchecked lost was = do
      (n, done) <- atomically $ do
        n <- store.nodeHealth.node
        done <- readTVar checked
        when (Just (n, done) == was) retry
        return (n, done)
      let lost' = lost || not n.zmq || not n.rpc
          following = n.rpc && n.zmq && isNothing n.stop && isNothing n.checking
      when (lost' && following && not done) $ atomically (modifyTVar' unchecked (n :))
      watch store checked unchecked lost' (Just (n, done))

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
      let whole = do
            (_, health) <- getJSON server "/health"
            return (nodeLinksOf health == [("json-rpc", True), ("zmq", True)])
      linked <- holdsWithin (fromIntegral (seconds :: Int)) whole
      unless linked $ expectationFailure "The store does not come to have its node"
    -- until the store has the node's mempool, for longer than the round
    -- gives it
    awaitSame server = void . holdsWithin 60 $ do
      node <- Set.fromList <$> rawMempool bed.node
      (_, m) <- getJSON server "/mempool?limit=1000000"
      let ours = Set.fromList [t | String t <- case m of v@(Array _) -> arr v; _ -> []]
      return (node == ours)
    -- how many times the store asked a source for its whole mempool
    readings = do
      said <- takeWhile (/= "--- at every level") <$> bed.logTail
      return (length (filter (\l -> "for its mempool" `isInfixOf` l || "Reading the mempool" `isInfixOf` l) said))

-- | The heap of a store does not grow with the blocks that it follows.
-- When a loop of the store of peers went through a dictionary, each of
-- six loops kept 33 to 107 bytes per message, a few hundred bytes per
-- block in all. The watch of the node's files that kept every block since
-- the node's last flush kept 1,500 bytes a block.
--
-- The store follows the node to its tip, and the heap is measured once it
-- is quiet; the node then finds 2,000 blocks more, in pieces of 400,
-- and the heap is measured again once the store has them and is quiet.
-- Measured in the middle of its work, the heap holds what a step keeps of
-- its last block, whichever the sample catches; quiet at both ends, it
-- reads tens of kilobytes. The limit, 256 kB, fails a leak of 128 bytes a
-- block: the watch's 1,500 bytes would be 3 MB here, the loops' few
-- hundred over half a megabyte. A header kept for each block, put in the
-- follower to try it (some 160 bytes), failed it with 323 kB. The test ran 5,000 blocks
-- until 2026-12-08, for a limit of 52 bytes a block, which no leak found
-- needed. The test suite runs with @+RTS -T@; without it, the test is
-- pending.
--
-- What is measured is the store alone: no web server and a logger that
-- keeps nothing. Two buffers that are bounded by design would fill during
-- the blocks and hide a leak, as they did when the test ran with them:
-- the log of @\/events@ of the web server (@logLength@, 10,000 events,
-- about 150 bytes a block event: 640 kB over 5,000 blocks), whose bound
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
      forM_ [1 .. 5 :: Int] $ \_ -> generateTo bed.node 400 bed.miner
      reaches store 120
      late <- rested
      let growth = fromIntegral late - fromIntegral early :: Integer
      growth `shouldSatisfy` (< 256 * 1024)
  where
    silent = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}
    -- the store has the best block of its node, within so many seconds
    reaches store seconds = do
      let ourBest = fmap blockHashToHex <$> Q.getBestBlock store.db
      there <- holdsWithin (fromIntegral (seconds :: Int)) ((==) <$> (Just <$> bestBlockHash bed.node) <*> ourBest)
      unless there $ do
        ours <- ourBest
        expectationFailure ("The store does not reach the best block of its node: " <> show ours)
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
        -- what the blocks left out goes in after them, all of it
        wait sending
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
-- would pass a store that cannot move its tip while anything is offered:
-- such a store imports every block and answers from an old one for as
-- long as it runs, with its health saying that all is well. Taking the
-- block's transactions out of the pool is one
-- decision, carried out only if nothing that it read has changed, and
-- every transaction offered meanwhile changed something.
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
      let answer = textField "hash" . snd <$> getJSON server "/block/best?notx=true"
      there <- holdsWithin (fromIntegral (seconds :: Int)) ((== Just best) <$> answer)
      unless there $ do
        b <- answer
        expectationFailure . unwords $
          [ "After",
            show seconds,
            "seconds, with transactions still coming, the store answers from",
            maybe "no block" T.unpack b,
            "and not from the best block of its node,",
            T.unpack best
          ]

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
--
-- Between two looks it waits on the mirrors too, not on a clock
-- ('lookUntil'): a look is made when the keeper's mirror comes to rest,
-- and again at its next event. A look reads the whole mempool of the node
-- and of the store, thousands of transactions in some tests, which the
-- stores of the twenty tests that run at once need the processors for:
-- looks on a clock fast enough to see the end at once would take them.
converges :: Bed -> Server -> Int -> IO ()
converges = convergesWith (return ())

-- | 'converges', with something to do at each look.
convergesWith :: IO () -> Bed -> Server -> Int -> IO ()
convergesWith each bed server seconds = do
  let look = each >> lookAt bed server
      done (node, ours, same, rest) = same && node == ours && rest == Nothing
  lookUntil bed seconds look done >>= \case
    True -> return ()
    False -> do
      -- the look of the failure, as it is now
      (node, ours, same, rest) <- look
      unless (done (node, ours, same, rest)) $ do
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
-- transactions, a block, a reorganisation, a store started again, a node
-- started again.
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
  let look = (\(_, _, same, rest) -> (same, rest)) <$> lookAt bed server
      done (same, rest) = same && rest == Nothing
  lookUntil bed seconds look done >>= \case
    True -> return ()
    False -> do
      (same, rest) <- look
      unless (done (same, rest)) . expectationFailure . unwords $
        [ "After",
          show seconds,
          "seconds the store is not at rest at the node's best block:",
          show same,
          show rest
        ]

-- | Look until a look passes, for so many seconds at most: whether one
-- did. A look is made only while the mirror of the store that keeps the
-- pool is quiet, which every look that passes needs ('lookAt'), and
-- between two the wait is for an event of the mirrors: the keeper's
-- mirror coming to rest, or after a look that failed at rest, any change
-- of a mirror, a new event taken or the fleet tip told. What reaches the
-- store with no event of its mirror, such as a block of the node that the
-- store has not imported, is seen at the next look, a quarter of a second
-- later at most.
lookUntil :: Bed -> Int -> IO a -> (a -> Bool) -> IO Bool
lookUntil bed seconds look done = do
  start <- getMonotonicTime
  let go = do
        seen <- mirrorRests bed
        if keeperQuiet seen
          then do
            l <- look
            if done l then return True else next (/= seen)
          else next keeperQuiet
      next until' = do
        now <- getMonotonicTime
        if now - start > fromIntegral seconds
          then return False
          else do
            runners <- map snd <$> readIORef bed.mirrors
            timer <- registerDelay 250000
            atomically $ do
              rests <- mapM runnerRest runners
              over <- readTVar timer
              check (over || until' rests)
            go
  go
  where
    keeperQuiet rests = case filter (.keeps) rests of
      [k] -> k.quiet
      _ -> False

-- | How the mirrors of the bed stand, all at once.
mirrorRests :: Bed -> IO [Rest]
mirrorRests bed = readIORef bed.mirrors >>= atomically . mapM (runnerRest . snd)

-- | One look at the node and at the store: the node's mempool, the
-- store's, whether the store answers from the node's best block, and why
-- the store is not at rest, if it is not ('converges').
lookAt :: Bed -> Server -> IO (Set.Set Text, Set.Set Text, Bool, Maybe String)
lookAt bed server = do
  -- what the node did is handed to its socket of ZeroMQ
  void (rpc bed.node "syncwithvalidationinterfacequeue" [])
  best <- bestBlockHash bed.node
  node <- Set.fromList <$> rawMempool bed.node
  first <- mirrorRests bed
  (_, b) <- getJSON server "/block/best?notx=true"
  (_, m) <- getJSON server "/mempool?limit=1000000"
  second <- mirrorRests bed
  let ours = Set.fromList [t | String t <- list m]
  return (node, ours, textField "hash" b == Just best, restOf best first second)
  where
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

-- | Give the node a transaction (a full socket of its RPC: 'rpc').
send :: Bed -> Tx -> IO ()
send bed tx = void (rpc bed.node "sendrawtransaction" [String (encodeHex (encode tx))])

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
  { -- | what the tests do to the node and the Redis of the bed
    control :: !Control,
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

-- | What the tests do to the node and the Redis of a bed, whichever way
-- they run (in the containers of a pod, or as plain processes).
data Control = Control
  { -- | stop the node where it is, so that it answers nothing (@SIGSTOP@)
    freezesNode :: IO (),
    -- | let it go on (@SIGCONT@)
    thawsNode :: IO (),
    -- | stop the node and start it again with its data, and wait until it
    -- is ready
    restartsNode :: IO (),
    freezesRedis :: IO (),
    thawsRedis :: IO ()
  }

-- | A bed on the services of the suite, in whichever way they run
-- ("Haskoin.Store.Services"): a node and a Valkey, each a plain process of
-- the flake's program or a container of a pod.
withNodeBed :: NodeKind -> (Bed -> IO ()) -> IO ()
withNodeBed = withNodeBedOf False []

-- | 'withNodeBed' on a node whose chain, wallet and mempool are kept
-- when it is stopped and started again, as a node of a server does: a plain
-- process always keeps them, in its folder, and a container of a pod does
-- not, unless it is asked to ('durable').
withNodeBedDurable :: NodeKind -> (Bed -> IO ()) -> IO ()
withNodeBedDurable = withNodeBedOf True []

-- | 'withNodeBed' on a node that, if it is Bitcoin Core, names to its peers
-- so many of the transactions that it takes a second, and thirty times
-- as many at once (@-txsendrate@), and not fourteen: at fourteen, a test
-- that gives the node thousands of transactions waits minutes for the
-- node to name them, and tests nothing more for it. Bitcoin Cash Node
-- names them as fast as it takes them. The tests of what a store does
-- while Bitcoin Core is slower than the transactions that come keep its
-- own pace ('hears'), or a pace still slower than they come ('burst').
withNodeBedNaming :: Int -> NodeKind -> (Bed -> IO ()) -> IO ()
withNodeBedNaming rate kind = withNodeBedOf False naming kind
  where
    naming = case kind of
      BitcoinCore -> ["-txsendrate=" <> show rate]
      BitcoinCashNode -> []

-- | The bed with its node given more options, and kept in a container or not.
withNodeBedOf :: Bool -> [String] -> NodeKind -> (Bed -> IO ()) -> IO ()
withNodeBedOf kept extra kind go =
  backend >>= \case
    Processes -> withProcesses extra kind go
    Containers -> withBedOf (\secret -> withOptions (if kept then durable secret kind else nodeContainer secret kind)) kind go
  where
    withOptions c = c {command = c.command <> extra}

-- | The container of a node whose chain is kept in the container, and not
-- in a tmpfs, which is lost when the container stops.
durable :: Secret -> NodeKind -> ContainerSpec
durable secret kind = c {tmpfs = [], command = map kept c.command}
  where
    c = nodeContainer secret kind
    kept a = if a == "-datadir=/chain" then "-datadir=/tmp" else a

-- | A bed on plain processes: a Valkey on a Unix socket and a node on a
-- port of the loopback interface, each in a folder of its own that is
-- removed afterwards ("Haskoin.Store.Services").
withProcesses :: [String] -> NodeKind -> (Bed -> IO ()) -> IO ()
withProcesses extra kind go =
  withValkey $ \redis -> withSecret $ \secret ->
    withNodeProcess kind secret extra $ \running -> do
      let node = nodeOfRunning kind secret.password running
      waitRpc node
      ensureWallet node
      miner <- getNewAddress node
      void $ generateTo node 150 miner
      mirrors <- newIORef []
      withTestLog $ \logger logTail ->
        go
          Bed
            { control =
                Control
                  { freezesNode = signalProgram running sigSTOP,
                    thawsNode = signalProgram running sigCONT,
                    restartsNode = restartProgram running,
                    freezesRedis = redis.freeze,
                    thawsRedis = redis.thaw
                  },
              node,
              net = nodeNetwork kind,
              miner,
              redisURL = redis.url,
              logger,
              logTail,
              mirrors
            }

-- | A bed with the container of the node given (from the password that
-- the bed makes for the node), for a node that is started with other
-- options.
withBedOf :: (Secret -> ContainerSpec) -> NodeKind -> (Bed -> IO ()) -> IO ()
withBedOf nodeSpecOf kind go = withSecret $ \secret -> withSecret $ \redisSecret ->
  withPod (nodePod "mempool" [redisContainer redisSecret, nodeSpecOf secret]) $ \p -> do
    node <- nodeOf kind secret.password p
    waitRpc node
    ensureWallet node
    miner <- getNewAddress node
    void $ generateTo node 150 miner
    mirrors <- newIORef []
    withTestLog $ \logger logTail ->
      go
        Bed
          { control =
              Control
                { freezesNode = freezeNode p 0 kind,
                  thawsNode = thawNode p 0 kind,
                  restartsNode = void (podman ["restart", "--time", "30", containerName p (nodeContainer secret kind).name]),
                  freezesRedis = signalRedis redisSecret p "STOP",
                  thawsRedis = signalRedis redisSecret p "CONT"
                },
            node,
            net = nodeNetwork kind,
            miner,
            redisURL = Valkey.redisURL redisSecret.password p,
            logger,
            logTail,
            mirrors
          }

-- | Send a signal to the Valkey container of a pod.
signalRedis :: Secret -> Pod -> String -> IO ()
signalRedis secret p sig = void (podman ["kill", "--signal", sig, containerName p (redisContainer secret).name])

-- | Empty the Valkey of the bed, between two runs of a store: a store
-- that starts with an empty Redis.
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

-- | The connections to the node that the check @node@ of @\/health@
-- says, each kind with whether it is connected.
nodeLinksOf :: Value -> [(Text, Bool)]
nodeLinksOf health =
  [(k, up) | (k, name) <- [("json-rpc", "rpc"), ("zmq", "zmq")], Just (Bool up) <- [checkData "node" name health]]

-- | 'withMemberIn' a new folder.
withMember :: Bed -> (Store -> Server -> IO a) -> IO a
withMember bed f = withRamDir $ \dir -> withMemberIn bed dir f
