{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.MirrorNodeSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The mirror of a node's mempool in a store that follows the node
-- ("Haskoin.Store.Mirror.Run", @docs\/mempool-mirror.md@), against real
-- nodes in Podman: the store's pool is the node's mempool once the node is
-- quiet, on Bitcoin Core at once, on Bitcoin Cash Node after the next
-- block for what the node let go silently, through each of the events
-- that the machine is checked against in its model: acceptance,
-- replacement, eviction, expiry, a block, a reorganisation, a lost
-- message of ZeroMQ, a crash of the node, a loss of Redis, a restart of
-- the store, a mempool larger than the room, and a fleet tip behind the
-- keeper's own block.
--
-- The transactions are those of "Haskoin.Store.MempoolSpec": chains that
-- spend outputs that anyone can spend. Each test is a group with a pod of
-- its own.
module Haskoin.Store.MirrorNodeSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.Async (link, race_, wait, withAsync)
import Control.Concurrent.STM (TVar, atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket, finally, throwIO, try)
import Haskoin.Store.Exception (tryAny)
import Control.Monad (forM_, forever, replicateM_, unless, void, when)
import Data.Aeson (Value (..), toJSON)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits (shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (newIORef)
import Data.List (sort)
import Data.Set qualified as Set
import Data.Serialize (encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin (TxOut (..), btcRegTest, hexToBlockHash, txHash, txHashToHex)
import Haskoin.Store (Store (..), StoreConfig (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Fleet.Member (Member (..), memberProofIds)
import Haskoin.Store.Fleet.Records (Record (..), readRecords)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.Integration.Valkey qualified as Valkey
import Haskoin.Store.IntegrationSpec (Server, arr, getJSON, withTestLog)
import Haskoin.Store.Paying qualified as Paying
import Haskoin.Store.MempoolSpec
  ( Bed (..),
    chainOf,
    converges,
    atRest,
    durable,
    fee,
    flush,
    fund,
    lock,
    note,
    restartKilled,
    send,
    spend,
    standing,
    submit,
    withBed,
    withBedOf,
    withMember,
    withMemberIn,
    withMemberOf,
  )
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Mirror.Run (runnerKeeps)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Zmq
  ( Message (..),
    Notice (..),
    SequenceChange (..),
    Topic (..),
    ZmqEvent (..),
    parseZmqAddress,
    zmqConnect,
  )
import Network.Socket
  ( Family (..),
    SockAddr (..),
    SocketType (..),
    accept,
    bind,
    close,
    defaultProtocol,
    listen,
    socket,
  )
import Network.Socket.ByteString (recv, sendAll)
import System.FilePath ((</>))
import System.Mem (performMajorGC)
import Test.Hspec
import Test.Podman (ContainerSpec (..), withPod)

spec :: Spec
spec = do
  usable <- runIO podmanReady
  case usable of
    Left why ->
      describe "The mirror of the mempool of a node, against real nodes" $
        it "is the mempool of the node" (pendingWith why)
    Right () -> do
      forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
        let on what = describe ("The mirror of the mempool of " <> name kind <> ", " <> what)
        on "from an empty pool" $
          it "has the node's mempool, what the node takes next, and what its block leaves" $
            mirrored kind accepts
        on "through a reorganisation" $
          it "has what the abandoned block gave back to the mempool" (mirrored kind (reorganised kind))
        on "when transactions expire" $
          it (expiryText kind) (mirrored kind (expired kind))
        on "when a message of ZeroMQ is lost" $
          it "has what the lost message said once the next message is heard, the first of a session too" $
            mirrored kind (lost kind)
        on "when the node is killed and starts without its mempool" $
          it "gives the node back what the store keeps, parents first" $
            withBedOf (durable kind) kind killed
        on "when Redis is emptied" $
          it "has the node's mempool again, and what the node takes next" (mirrored kind emptied)
        on "when the store is started again" $
          it "has what the node took and what its block left while the store was away" (mirrored kind restarted)
        on "with a room smaller than the node's mempool" $
          it "has the whole mempool, read in windows" (mirrored kind roomy)
        on "with more transactions than its bound" $
          it "keeps a flat live heap" (mirrored kind flatHeap)
        on "in a fleet of two stores, the other held back a block" $
          it "keeps what the keeper's block confirmed until the fleet tip has that block" (lagging kind)
        on "when the keeper's records hold what neither the pool nor the node has" $
          it "gives it back to the node, and lets go of what the node refuses" $
            withBedOf (durable kind) kind recorded
      describe "The mirror of the mempool of Bitcoin Core, through replacements" $
        it "has the replacements, and nothing of what they replaced" (mirrored BitcoinCore outbid)
      describe "The mirror of the mempool of Bitcoin Core, when the node evicts for room" $
        it "lets go of what the node evicted, at once" $
          withBedOf (small BitcoinCore) BitcoinCore evicted
      describe "The mirror of the mempool of Bitcoin Core, when a reorganisation passes the limits of a chain" $
        it "lets go of the descendants that the node dropped" (mirrored BitcoinCore overLimit)
      describe "The mirror of the mempool of Bitcoin Cash Node, with a double-spend proof" $
        it "answers the node's proof, by its id and by its transaction, across a take-over and a restart" $
          mirrored BitcoinCashNode proven
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"
    expiryText BitcoinCore = "lets go of what expired at once"
    expiryText BitcoinCashNode = "lets go of what expired at the next block, and has it until then"
    mirrored kind test = withBed kind test
    -- a mempool of 5 MB, the least that Bitcoin Core takes
    small kind = let c = nodeContainer kind in c {command = map smaller c.command}
    smaller a = if a == "-maxmempool=16" then "-maxmempool=5" else a

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

-- | A store that starts with an empty pool takes the node's mempool, then
-- what the node takes, and says that it is in sync; a block confirms it
-- all, and the pool is empty.
accepts :: Bed -> IO ()
accepts bed = do
  roots <- fund bed 12
  let (early, late) = splitAt 6 roots
  submit bed (map (chainOf 4) early)
  withMember bed $ \_ server -> do
    converges bed server 60
    standing server True 40
    submit bed (map (chainOf 4) late)
    converges bed server 60
    void (generateTo bed.node 1 bed.miner)
    converges bed server 60
    rawMempool bed.node `shouldReturn` []

-- | The node takes a block back, and on Bitcoin Core finds two empty ones
-- in its place (Bitcoin Cash Node has no @generateblock@): what the block
-- confirmed is in its mempool again, and in the pool.
reorganised :: NodeKind -> Bed -> IO ()
reorganised kind bed = do
  roots <- fund bed 6
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 3) roots)
    converges bed server 60
    block <- last <$> generateTo bed.node 1 bed.miner
    converges bed server 60
    void (rpc bed.node "invalidateblock" [String block])
    when (kind == BitcoinCore) $
      replicateM_ 2 (rpc bed.node "generateblock" [String bed.miner, toJSON ([] :: [Text])])
    length <$> rawMempool bed.node `shouldReturn` 18
    converges bed server 60

-- | The node's clock moves past the expiry of its mempool, and a new
-- transaction makes it let go of all that came before (@-mempoolexpiry@,
-- 336 hours). Bitcoin Core says so on @sequence@; Bitcoin Cash Node says
-- nothing, and the store has them until its next block.
expired :: NodeKind -> Bed -> IO ()
expired kind bed = do
  roots <- fund bed 5
  let (old, new) = splitAt 4 roots
  withMember bed $ \_ server -> do
    -- linked before the node publishes, so that the first message of the
    -- session, which makes the mirror read once more, is of these
    converges bed server 60
    standing server True 40
    submit bed (map (chainOf 3) old)
    converges bed server 60
    now <- round <$> getPOSIXTime :: IO Integer
    void (rpc bed.node "setmocktime" [Number (fromIntegral (now + 400 * 3600))])
    submit bed (map (chainOf 1) new)
    length <$> rawMempool bed.node `shouldReturn` 1
    case kind of
      BitcoinCore -> converges bed server 30
      BitcoinCashNode -> do
        threadDelay 3000000
        ours <- storeMempool server
        Set.size ours `shouldBe` 13
        void (generateTo bed.node 1 bed.miner)
        converges bed server 30

-- | Messages of the node's mempool are lost on their way, by a proxy of
-- ZeroMQ between the node and the store; the store does not have their
-- transactions until the next message is heard, and has them then.
--
-- The first lost is the first message of the topic in the session, which
-- no counter can show: the counter of the first message heard can be any
-- number. The mirror reads the node's mempool once more after the first
-- message heard (@docs\/mempool-mirror.md@, A1); on Bitcoin Core that
-- message is numbered above the restoring reading, since the lost one
-- came between. The second is lost later in the session, and the counter
-- of the next message shows the gap.
lost :: NodeKind -> Bed -> IO ()
lost kind bed = do
  roots <- fund bed 4
  withDropper bed.node.zmq topic $ \path dropping ->
    withRamDir $ \dir -> do
      -- the first message of the topic that the proxy hears is dropped
      atomically (writeTVar dropping True)
      -- the topics of the node, heard through the proxy
      let proxied = fmap (\(_, topics) -> (UnixEndpoint path, topics)) (zmqOf bed.node)
      withMemberOf (\c -> c {follow = Just (followHearing proxied bed.node)}) bed dir $ \_ server -> do
        case roots of
          [a, b, c, d] -> do
            -- linked first, so that the node publishes after the
            -- subscription is made, and after the reading that restores
            converges bed server 60
            standing server True 40
            submit bed [chainOf 1 a]
            -- the proxy dropped its message, and the store is at rest
            -- with nothing on its way: it does not have it, and will not
            -- until it hears of it
            atomically (readTVar dropping >>= check . not)
            atRest bed server 30
            Set.size <$> storeMempool server `shouldReturn` 0
            submit bed [chainOf 1 b]
            converges bed server 30
            Set.size <$> storeMempool server `shouldReturn` 2
            atomically (writeTVar dropping True)
            submit bed [chainOf 1 c]
            atomically (readTVar dropping >>= check . not)
            atRest bed server 30
            Set.size <$> storeMempool server `shouldReturn` 2
            submit bed [chainOf 1 d]
            converges bed server 30
            length <$> rawMempool bed.node `shouldReturn` 4
          _ -> expectationFailure "Not four roots"
  where
    topic = case kind of
      BitcoinCore -> "sequence"
      BitcoinCashNode -> "hashtx"

-- | The node is killed (@SIGKILL@), and writes no @mempool.dat@: it starts
-- with an empty mempool. The store gives it back what it keeps.
killed :: Bed -> IO ()
killed bed = withRamDir $ \dir -> do
  roots <- fund bed 6
  withMemberIn bed dir $ \_ server -> do
    submit bed (map (chainOf 3) roots)
    converges bed server 60
    had <- Set.fromList <$> rawMempool bed.node
    Set.size had `shouldBe` 18
    restartKilled bed
    -- the node has no peer and no file: what it has, it has from the store
    Paying.waitUntil 60 "the node to have its mempool back" ((== had) . Set.fromList <$> rawMempool bed.node)
    converges bed server 60

-- | Redis loses everything: the pool, the fleet tip and the lease. The
-- store takes the keeping again, and reads the node's mempool.
emptied :: Bed -> IO ()
emptied bed = do
  roots <- fund bed 8
  let (early, late) = splitAt 4 roots
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 3) early)
    converges bed server 60
    flush bed
    converges bed server 60
    submit bed (map (chainOf 3) late)
    converges bed server 60

-- | The store stops; the node takes transactions, a block and more
-- transactions; the store starts again on the same database.
restarted :: Bed -> IO ()
restarted bed = withRamDir $ \dir -> do
  roots <- fund bed 9
  let (first, rest) = splitAt 3 roots
      (second, third) = splitAt 3 rest
  withMemberIn bed dir $ \_ server -> do
    submit bed (map (chainOf 3) first)
    converges bed server 60
  submit bed (map (chainOf 3) second)
  void (generateTo bed.node 1 bed.miner)
  submit bed (map (chainOf 3) third)
  withMemberIn bed dir $ \_ server -> converges bed server 60

-- | A node's mempool of 120 transactions, and a room of 10: the machine
-- reads it in windows.
roomy :: Bed -> IO ()
roomy bed = withRamDir $ \dir -> do
  roots <- fund bed 30
  submit bed (map (chainOf 4) roots)
  withMemberOf (\c -> c {mirrorRoom = 10}) bed dir $ \_ server -> do
    converges bed server 120
    standing server True 40

-- | Four rounds of 500 transactions and a block each, through a mirror of
-- room 20. What the mirror holds, as @\/health@ says (@held@), stays within
-- its bound of three rooms and a fetch while the node takes them, and is
-- nothing once the store has them. The live heap of the whole store after
-- the last two rounds is that after the first two, within 16 MB: between
-- quiet samples it was measured to vary by up to 8 MB either way, which
-- hides a leak of less than some kilobytes a transaction at this scale.
-- The bound of the machine itself is shown by its property of a flat
-- state ("Haskoin.Store.MirrorSpec"). The store logs nothing: the log of the tests keeps
-- its last lines, megabytes of them, which a second round would fill.
flatHeap :: Bed -> IO ()
flatHeap bed = do
  enabled <- getRTSStatsEnabled
  unless enabled $ pendingWith "run with +RTS -T to measure the heap"
  roots <- fund bed 200
  let rounds = chunksOf 50 roots
      chunksOf n xs = if null xs then [] else take n xs : chunksOf n (drop n xs)
  withRamDir $ \dir ->
    withMemberOf (\c -> c {mirrorRoom = 20}) (silenced bed) dir $ \_ server -> do
      let round' chains = do
            -- what the mirror holds, looked at while the node takes them
            withAsync (forever (heldNow server >>= (`shouldSatisfy` (<= 3 * 20 + 20)) >> threadDelay 100000)) $
              \watcher -> link watcher >> submit bed (map (chainOf 10) chains)
            converges bed server 120
            heldNow server `shouldReturn` 0
            void (generateTo bed.node 1 bed.miner)
            converges bed server 60
            -- more blocks than the views that the member keeps of recent
            -- blocks, so that each measure has as many of them
            void (generateTo bed.node 8 bed.miner)
            converges bed server 60
            quiet
      measured <- mapM round' rounds
      -- the least of two rounds at each end: a store holds a few
      -- megabytes now and not a moment later, whichever the sample
      -- catches, in either direction
      let (firsts, lasts) = splitAt 2 measured
          growth = fromIntegral (minimum lasts) - fromIntegral (minimum firsts) :: Integer
      putStrLn ("heap growth over 1,000 transactions: " <> show growth <> " bytes")
      growth `shouldSatisfy` (< 16 * 1024 * 1024)
  where
    live = do
      performMajorGC
      (.gc.gcdetails_live_bytes) <$> getRTSStats
    quiet = live >>= settle (40 :: Int) (0 :: Int)
    settle left still least
      | left <= 0 || still >= 5 = return least
      | otherwise = do
          threadDelay 300000
          now <- live
          if now < least then settle (left - 1) 0 now else settle (left - 1) (still + 1) least

-- | Two stores on one Redis, each following a node of its own; the node
-- of the store that does not keep is cut off before a block of the
-- other. The fleet tip waits for it, and the pool keeps the transaction
-- that the block confirmed, and takes a child of it, until the held
-- store has the block.
lagging :: NodeKind -> IO ()
lagging kind = withTwoNodes kind $ \bed other -> do
  roots <- fund bed 1
  Paying.waitUntil 60 "the second node to have the chain" ((==) <$> bestBlockHash bed.node <*> bestBlockHash other)
  case roots of
    [root] -> withRamDir $ \dirA -> withRamDir $ \dirB -> do
      let (t, u) = case chainOf 2 root of
            [x, y] -> (x, y)
            _ -> error "not a chain of two"
      withMemberIn bed dirA $ \a server -> do
        Paying.waitUntil 60 "the first store to keep the pool" $
          maybe (return False) (atomically . runnerKeeps) a.mirror
        withMemberIn (onNode other bed) dirB $ \b _ -> do
          send bed t
          converges bed server 60
          -- the other store is live in the fleet: its report was taken, and
          -- the fleet tip waits for it
          held <- maybe (fail "no fleet") return b.fleet
          Paying.waitUntil 60 "the other store to report in the fleet" (not . null <$> readTVarIO held.reported)
          void (rpc other "setnetworkactive" [Bool False])
          member <- maybe (fail "no fleet") return a.fleet
          was <- readTVarIO member.tip
          block <- last <$> generateTo bed.node 1 bed.miner
          Paying.waitUntil 60 "the keeper to have the block" $
            (== hexToBlockHash block) <$> Q.getBestBlock a.db
          send bed u
          Paying.waitUntil 30 "the child in the pool" (Set.member (txHashToHex (txHash u)) <$> storeMempool server)
          threadDelay 3000000
          readTVarIO member.tip `shouldReturn` was
          storeMempool server `shouldReturn` Set.fromList (map (txHashToHex . txHash) [t, u])
          void (rpc other "setnetworkactive" [Bool True])
          void (rpc other "addnode" [String "127.0.0.1:18444", String "onetry"])
          converges bed server 60
          rawMempool bed.node `shouldReturn` [txHashToHex (txHash u)]
    _ -> expectationFailure "Not one root"

-- | The store keeps two transactions and stops. The node is killed, so
-- that it lacks both; Redis is emptied, so that the pool lacks both; and
-- the node takes a double spend of one of them. The store starts again,
-- takes the keeping, and gives the node its records: the node takes one
-- and refuses the other, which leaves the records.
recorded :: Bed -> IO ()
recorded bed = withRamDir $ \dir -> do
  roots <- fund bed 2
  case roots of
    [(r0, v0), r1@(op1, v1)] -> do
      let x = spend r0 [TxOut 0 note, TxOut (v0 - fee) lock]
          z = case chainOf 1 r1 of
            [tx] -> tx
            _ -> error "not one transaction"
          -- pays twice the fee: Bitcoin Core does not let z replace it
          y = spend op1 [TxOut (v1 - 2 * fee) lock]
          ids = Set.fromList . map (txHashToHex . txHash)
      withMemberIn bed dir $ \_ server -> do
        mapM_ (send bed) [x, z]
        converges bed server 60
      restartKilled bed
      rawMempool bed.node `shouldReturn` []
      flush bed
      send bed y
      withMemberIn bed dir $ \store server -> do
        converges bed server 60
        Set.fromList <$> rawMempool bed.node `shouldReturn` ids [x, y]
        records <- readRecords store.db.db
        Set.fromList [txHashToHex (txHash rec.tx) | rec <- records] `shouldBe` ids [x, y]
    _ -> expectationFailure "Not two roots"

-- | Each chain replaced at its root by a transaction that pays more.
outbid :: Bed -> IO ()
outbid bed = do
  roots <- fund bed 8
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 3) roots)
    converges bed server 60
    forM_ roots $ \(op, value) -> send bed (spend op [TxOut 0 note, TxOut (value - 30 * fee) lock])
    converges bed server 60

-- | A mempool of 5 MB filled with transactions of 90 kB, each paying more
-- than the one before: the node evicts the cheapest, and says so.
evicted :: Bed -> IO ()
evicted bed = do
  roots <- fund bed 80
  withMember bed $ \_ server -> do
    forM_ (zip [0 :: Word64 ..] roots) $ \(i, (op, value)) ->
      void (try (send bed (heavy op (value - 100000 - i * 10000))) :: IO (Either RpcError ()))
    taken <- length <$> rawMempool bed.node
    taken `shouldSatisfy` (< 80)
    converges bed server 60
  where
    -- two outputs of data of 45,000 bytes each, pushed with OP_PUSHDATA2
    heavy op change = spend op [TxOut 0 blob, TxOut 0 blob, TxOut change lock]
    blob = B.concat [B.pack [0x6a, 0x4d, 0xc8, 0xaf], B.replicate 45000 0x2a]

-- | A chain whose first five transactions a block confirmed, and whose
-- rest in the mempool is as long as the node lets it be. The node takes
-- the block back: the five are in the mempool again, the chain is past
-- the node's limit, and the node drops descendants, which it says on
-- @sequence@.
overLimit :: Bed -> IO ()
overLimit bed = do
  roots <- fund bed 1
  case roots of
    [root] -> withMember bed $ \_ server -> do
      let chain = chainOf 100 root
          (confirmed, rest) = splitAt 5 chain
      mapM_ (send bed) confirmed
      block <- last <$> generateTo bed.node 1 bed.miner
      took <- takeWhileTaken rest
      took `shouldSatisfy` (> 5)
      converges bed server 60
      void (rpc bed.node "invalidateblock" [String block])
      left <- length <$> rawMempool bed.node
      left `shouldSatisfy` (< took + 5)
      converges bed server 60
    _ -> expectationFailure "Not one root"
  where
    takeWhileTaken = go 0
    go n [] = return n
    go n (tx : more) =
      try (send bed tx) >>= \case
        Right () -> go (n + 1 :: Int) more
        Left (_ :: RpcError) -> return n

-- | A double spend that Bitcoin Cash Node refuses, and makes a proof of:
-- the keeper hears @hashds@, reads the node's proofs, and writes them to
-- Redis, where every store reads them. A store answers the proof, by its
-- id and by its transaction, as the node shows it (@getdsproof@ with
-- verbosity 3, without its descendants: "Haskoin.Store.Fleet.Proofs"),
-- and the other store of the fleet answers it too; it still does when
-- the keeper stops and the other takes over the pool, and so does a store
-- started again on the same Redis.
proven :: Bed -> IO ()
proven bed = do
  ([c], _) <- Paying.fund bed 1
  let a = Paying.spending bed.net [(c, Paying.coin)] [Paying.coin - 10000]
      b = Paying.spending bed.net [(c, Paying.coin)] [Paying.coin - 50000]
      txid = txHashToHex (txHash a)
  up <- newEmptyMVar
  stop <- newEmptyMVar
  -- the keeper: the first store of the fleet, in a thread of its own, so
  -- that it can stop while the other runs
  (i, shown) <- withAsync (withMember bed $ \store server -> putMVar up (store, server) >> takeMVar stop) $ \keeper -> do
    (store, server) <- takeMVar up
    member <- maybe (fail "no fleet") return store.fleet
    Paying.sendRaw bed.node a `shouldReturn` Right txid
    converges bed server 60
    said <- Paying.sendRaw bed.node b
    said `shouldSatisfy` either (const True) (const False)
    Paying.waitUntil 60 "the proof in Redis" (not . null <$> memberProofIds member)
    list <- rpc bed.node "getdsprooflist" [Number 0]
    let nodeIds = sort [t | String t <- arr list]
    sort <$> memberProofIds member `shouldReturn` nodeIds
    i <- case nodeIds of
      [one] -> return one
      _ -> fail ("Not one proof: " <> show nodeIds)
    shown <- nodeProof i
    answers server i txid shown
    -- each store answers once it has the chain of the fleet
    withMember bed $ \other otherServer -> do
      converges bed otherServer 60
      answers otherServer i txid shown
      putMVar stop ()
      wait keeper
      Paying.waitUntil 120 "the other store to keep the pool" $
        maybe (return False) (atomically . runnerKeeps) other.mirror
      -- the new keeper read the node's proofs again, and wrote them whole
      converges bed otherServer 60
      answers otherServer i txid shown
    return (i, shown)
  withMember bed $ \_ again -> do
    converges bed again 60
    answers again i txid shown
  where
    -- the proof as the node shows it, without the transactions that spend
    -- the one of the proof, which the store does not keep
    nodeProof i =
      rpc bed.node "getdsproof" [String i, Number 3] >>= \case
        Object o -> return (Object (foldr KeyMap.delete o ["descendants", "path"]))
        v -> fail ("Not a proof: " <> show v)
    -- the list of the store is the one proof, which it answers by its id
    -- and by its transaction alike
    answers server i txid shown = do
      getJSON server "/dsproof" `shouldReturn` (200, toJSON [i])
      getJSON server ("/dsproof/" <> T.unpack i) `shouldReturn` (200, shown)
      getJSON server ("/dsproof/" <> T.unpack txid) `shouldReturn` (200, shown)

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | How many ids the mirror holds, as @\/health@ says.
heldNow :: Server -> IO Integer
heldNow server = do
  (_, health) <- getJSON server "/health"
  case field "mempool" health >>= field "held" of
    Just (Number n) -> return (round n)
    other -> fail ("No held in the health of the mempool: " <> show other)

-- | The ids of the pool, as the store answers @\/mempool@.
storeMempool :: Server -> IO (Set.Set Text)
storeMempool server = do
  (_, m) <- getJSON server "/mempool?limit=1000000"
  return (Set.fromList [t | String t <- arr m])

-- | The bed with a log that keeps nothing: neither the store nor its web
-- server.
silenced :: Bed -> Bed
silenced Bed {pod = inPod, ..} = Bed {pod = inPod, logger = nothing, ..}
  where
    nothing = Logger {level = LevelError, source = "", push = \_ -> return ()}

-- | The bed with another node.
onNode :: Node -> Bed -> Bed
onNode n Bed {pod = inPod, ..} = Bed {pod = inPod, node = n, ..}

-- | A pod of two nodes, the second a peer of the first, and a Valkey; a bed
-- of the first, and the second.
withTwoNodes :: NodeKind -> (Bed -> Node -> IO ()) -> IO ()
withTwoNodes kind go = do
  let second = let c = nodeContainerAt 1 kind in c {command = c.command <> ["-addnode=127.0.0.1:18444"]}
  withPod (nodePod "mirror-two" [redisContainer, nodeContainer kind, second]) $ \p -> do
    node <- nodeOf kind p
    other <- nodeAt 1 kind p
    mapM_ waitRpc [node, other]
    ensureWallet node
    miner <- getNewAddress node
    void (generateTo node 150 miner)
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
        other

-- | A proxy of ZeroMQ between a node and a store, on a Unix socket of its
-- own: it hears the node as a subscriber, and publishes what it hears to
-- whoever connects, with the node's counters, but for the next message
-- of a topic once told to drop it. It hears the node with the subscriber
-- of haskoin-core ("Haskoin.Bitcoind.Zmq"), which reads what each message
-- says, and writes each body again as the node wrote it. It speaks to the
-- store as a publisher of ZMTP 3.0 speaks: a greeting each way, the
-- command @READY@ each way, then frames.
withDropper :: String -> ByteString -> (FilePath -> TVar Bool -> IO a) -> IO a
withDropper upstream topic go = withRamDir $ \dir -> do
  address <- either (fail . T.unpack) return (parseZmqAddress (T.pack upstream))
  dropping <- newTVarIO False
  let path = dir </> "zmq"
  bracket (socket AF_UNIX Stream defaultProtocol) close $ \listener -> do
    bind listener (SockAddrUnix path)
    listen listener 4
    withAsync (forever (accept listener >>= \(c, _) -> serve address dropping c)) $ \_ ->
      go path dropping
  where
    serve address dropping c = flip finally (close c) . void . tryAny $ do
      sendAll c greeting
      _ <- exactly c 64
      -- the READY of the subscriber: a short command
      header <- exactly c 2
      _ <- exactly c (fromIntegral (B.index header 1))
      sendAll c (frame True False (command "READY" [("Socket-Type", "PUB")]))
      -- the subscriptions, which the proxy does not read; the end of the
      -- connection ends the proxy's subscription
      race_ (drain c) $
        -- the network reads only raw transactions, which the proxy does
        -- not subscribe to
        zmqConnect btcRegTest address [HashTx, HashBlock, Sequence, HashDs] $ \case
          Received m | Right notice <- m.notice -> do
            skip <- atomically $ do
              d <- readTVar dropping
              let hit = d && m.topic == topic
              when hit (writeTVar dropping False)
              return hit
            unless skip $
              sendAll c $
                B.concat [frame False True m.topic, frame False True (bodyOf notice), frame False False (le m.counter)]
          _ -> return ()
    -- the body of a message as the node writes it: a hash in the order in
    -- which people write it, the reverse of its bytes, and for a change of
    -- the mempool on @sequence@ its letter and its sequence number
    bodyOf = \case
      TxHashNotice h -> B.reverse (encode h)
      BlockHashNotice h -> B.reverse (encode h)
      DoubleSpendHashNotice h -> B.reverse (encode h)
      SequenceNotice (BlockConnected h) -> B.reverse (encode h) <> "C"
      SequenceNotice (BlockDisconnected h) -> B.reverse (encode h) <> "D"
      SequenceNotice (TxAdded h n) -> B.reverse (encode h) <> "A" <> le64 n
      SequenceNotice (TxRemoved h n) -> B.reverse (encode h) <> "R" <> le64 n
      -- topics that the proxy does not subscribe to
      _ -> B.empty
    le64 n = B.pack [fromIntegral (n `shiftR` s) | s <- [0, 8 .. 56]]
    drain c = do
      b <- recv c 4096
      unless (B.null b) (drain c)
    greeting = B.concat ["\xff\0\0\0\0\0\0\0\x01\x7f", "\x03\x00", "NULL" <> B.replicate 16 0, "\0", B.replicate 31 0]
    le n = B.pack [fromIntegral (n `shiftR` s) | s <- [0, 8, 16, 24]]
    command n props =
      B.concat (B.singleton (fromIntegral (B.length n)) : n : concat [[byte k, k, word32 v, v] | (k, v) <- props])
    byte = B.singleton . fromIntegral . B.length
    word32 v = B.pack [fromIntegral (B.length v `shiftR` s) | s <- [24, 16, 8, 0]]
    -- the flags: 1 for more, 2 for a size of eight bytes, 4 for a command
    frame isCommand more payload
      | n < 256 = B.concat [B.singleton flags, B.singleton (fromIntegral n), payload]
      | otherwise = B.concat [B.singleton (flags .|. 2), long, payload]
      where
        n = B.length payload
        flags = (if isCommand then 4 else 0) .|. (if more then 1 else 0)
        long = B.pack [fromIntegral (n `shiftR` s) | s <- [56, 48 .. 0]]
    exactly c n = goRead c n []
    goRead _ 0 acc = return (B.concat (reverse acc))
    goRead c n acc = do
      chunk <- recv c (min n 65536)
      when (B.null chunk) (throwIO (userError "the subscriber closed"))
      goRead c (n - B.length chunk) (chunk : acc)
