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
-- that the machine is checked against in its model: replacement,
-- eviction, expiry, a block, a lost message of ZeroMQ, a loss of Redis, a
-- restart of the store, and a fleet tip behind the keeper's own block.
-- Acceptance and a reorganisation are those of a store that follows its
-- node in "Haskoin.Store.MempoolSpec", which are not repeated here.
--
-- The transactions are those of "Haskoin.Store.MempoolSpec": chains that
-- spend outputs that anyone can spend. Each test is a group with a pod of
-- its own.
module Haskoin.Store.MirrorNodeSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race_, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.STM (TVar, atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Exception (bracket, finally, throwIO, try)
import Control.Monad (forM_, forever, unless, void, when)
import Data.Bits (shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Bytewise.Json (Value (..), toJSON)
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.IORef (readIORef)
import Data.List (sort)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Haskoin (KnownNetwork, Net (..), Satoshi (..), TxOut (..), txHash, txHashToHex)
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
import Haskoin.Store (Store (..), StoreConfig (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Fleet.Member (memberProofIds)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.IntegrationSpec (Server, arr, getJSON)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.MempoolSpec
  ( Bed (..),
    atRest,
    chainOf,
    converges,
    fee,
    fund,
    lock,
    note,
    send,
    spend,
    standing,
    submit,
    withMember,
    withMemberIn,
    withMemberOf,
    withNodeBed,
    withNodeBedOf,
  )
import Haskoin.Store.Mirror.Run (Rest (..), runnerKeeps, runnerRest)
import Haskoin.Store.Paying qualified as Paying
import Haskoin.Store.Services (inProcessOfItsOwn, requireHeapStats)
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

spec :: Spec
spec = do
  do
    -- A scenario runs on Bitcoin Core alone, unless the mirror takes
    -- another path on Bitcoin Cash Node for it ("Haskoin.Store.Mirror",
    -- t'Haskoin.Store.Mirror.Chain'). The other paths of that node, its
    -- announcements of a block's transactions, are those of
    -- "Haskoin.Store.MempoolSpec" on that node. A store that takes the
    -- node's mempool into an empty pool, and has what a block taken back
    -- gives back, is 'Haskoin.Store.MempoolSpec.alone' on Bitcoin Cash
    -- Node, and @fromNoChain@ and @atTheTip@ there on Bitcoin Core.
    forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
      let on what = describe ("The mirror of the mempool of " <> name kind <> ", " <> what)
      -- Bitcoin Cash Node says nothing of what expired
      on "when transactions expire" $
        it (expiryText kind) (mirrored kind (expired kind))
      -- the first message of a session and a gap: numbered on
      -- @sequence@, not on @hashtx@
      on "when a message of ZeroMQ is lost" $
        it "has what the lost message said once the next message is heard, the first of a session too" $
          mirrored kind (lost kind)
      on "at a block" $
        it "is in step again without reading the node's whole mempool" $
          mirrored kind (noReadingAtBlock kind)
    let onCore what = describe ("The mirror of the mempool of Bitcoin Core, " <> what)
    onCore "when the store is started again" $
      it "has what the node took and what its block left while the store was away" (mirrored BitcoinCore restarted)
    onCore "through rounds of many transactions" $
      inProcessOfItsOwn [] "keeps a flat live heap, and holds no id once it has them" (mirrored BitcoinCore flatHeap)
    -- Bitcoin Cash Node replaces nothing by fee
    describe "The mirror of the mempool of Bitcoin Core, through replacements" $
      it "has the replacements, and nothing of what they replaced" (mirrored BitcoinCore outbid)
    describe "The mirror of the mempool of Bitcoin Core, when the node evicts for room" $
      it "lets go of what the node evicted, at once" $
        withNodeBedOf False small BitcoinCore evicted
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
    mirrored :: NodeKind -> (forall n. (KnownNetwork n) => Bed n -> IO ()) -> IO ()
    mirrored kind test = withNodeBed kind test
    -- a mempool of 5 MB, the least that Bitcoin Core takes
    small = ["-maxmempool=5"]

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

-- | A block of more transactions than the node's socket of ZeroMQ keeps
-- for a subscriber (a thousand messages, @-zmqpub…hwm@ of Bitcoin Core)
-- on Bitcoin Core, and of fewer on Bitcoin Cash Node, takes them out of
-- the pool, and the keeper's mirror makes no whole reading of the node's
-- mempool for it: what the block confirmed leaves at the move of the
-- fleet tip, and nothing else is owed. Bitcoin Cash Node, which says
-- nothing of what leaves its mempool, sweeps the pool after the move,
-- which is not a whole reading.
--
-- A whole reading costs a call of the node and a read of every id of the
-- pool, and holds back what the node takes meanwhile
-- (@docs\/mempool-mirror.md@, "The time of the pool after a block").
-- 'neededTopics' is checked in "Haskoin.Store.Node.TopicsSpec". So the
-- test counts the readings, rather than timing them.
--
-- A store that reads its socket too slowly, on a busy machine, loses
-- messages that the node could not keep for it, and each such loss owes a
-- reading. The mirror counts the losses that it is told of, so the test
-- allows a reading for each of those, and none for the block. A keeper
-- that lets its lease run out reads the mempool too, which the lease of
-- the tests rules out ('Haskoin.Store.IntegrationSpec.testClocks').
--
-- Bitcoin Cash Node publishes the block's transactions on @hashtx@, the
-- topic that its mirror hears, and has no setting of the limit: a block
-- of more than a thousand loses some of them, and is read whole, so its
-- block here is smaller.
noReadingAtBlock :: (KnownNetwork n) => NodeKind -> Bed n -> IO ()
noReadingAtBlock kind bed = do
  let chains = case kind of
        BitcoinCore -> 60
        BitcoinCashNode -> 24
  roots <- fund bed chains
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 25) roots)
    converges bed server 120
    atRest bed server 60
    ahead <- readings
    void (generateTo bed.node 1 bed.miner)
    converges bed server 60
    rawMempool bed.node `shouldReturn` []
    -- the sweep of Bitcoin Cash Node is over too
    atRest bed server 60
    behind <- readings
    -- each loss owes one reading at most: a whole reading of the block's
    -- own is one more
    let (read0, lost0) = ahead
        (read1, lost1) = behind
    unless (read1 - read0 <= lost1 - lost0) $ do
      said <- bed.logTail
      expectationFailure . unlines $
        unwords
          [ "The keeper read the node's whole mempool",
            show (read1 - read0),
            "times after the block, and lost",
            show (lost1 - lost0),
            "messages: each loss owes one reading, and the block none.",
            "The end of its log says why:"
          ]
          : said
  where
    readings = do
      rests <- readIORef bed.mirrors >>= atomically . mapM (runnerRest . snd)
      let keepers = [x | x <- rests, x.keeps]
      return (sum [x.readings | x <- keepers], sum [x.losses | x <- keepers])

-- | The node's clock moves past the expiry of its mempool, and a new
-- transaction makes it let go of all that came before (@-mempoolexpiry@,
-- 336 hours). Bitcoin Core says so on @sequence@; Bitcoin Cash Node says
-- nothing, and the store has them until its next block.
expired :: (KnownNetwork n) => NodeKind -> Bed n -> IO ()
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
      BitcoinCore -> converges bed server 60
      BitcoinCashNode -> do
        -- the store has the new one, and is at rest: nothing on its way
        -- will take the old ones out before the next block
        let newest = [txHashToHex (txHash tx) | tx <- concatMap (chainOf 1) new]
        Paying.waitUntil 30 "the new transaction in the store" $
          (\ours -> all (`Set.member` ours) newest) <$> storeMempool server
        atRest bed server 30
        ours <- storeMempool server
        Set.size ours `shouldBe` 13
        void (generateTo bed.node 1 bed.miner)
        converges bed server 60

-- | Messages of the node's mempool are lost on their way, by a proxy of
-- ZeroMQ between the node and the store; the store does not have their
-- transactions until the next message is heard, and has them then.
--
-- The first lost is the first message of the topic in the session, which
-- no counter can show: the counter of the first message heard can be any
-- number. The mirror reads the node's mempool once more after the first
-- message heard (@docs\/mempool-mirror.md@, A1); on Bitcoin Core that
-- message is numbered above the first reading, since the lost one
-- came between. The second is lost later in the session, and the counter
-- of the next message shows the gap.
lost :: (KnownNetwork n) => NodeKind -> Bed n -> IO ()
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
            -- subscription is made, and after the first reading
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
            converges bed server 60
            Set.size <$> storeMempool server `shouldReturn` 2
            atomically (writeTVar dropping True)
            submit bed [chainOf 1 c]
            atomically (readTVar dropping >>= check . not)
            atRest bed server 30
            Set.size <$> storeMempool server `shouldReturn` 2
            submit bed [chainOf 1 d]
            converges bed server 60
            length <$> rawMempool bed.node `shouldReturn` 4
          _ -> expectationFailure "Not four roots"
  where
    topic = case kind of
      BitcoinCore -> "sequence"
      BitcoinCashNode -> "hashtx"

-- | The store stops; the node takes transactions, a block and more
-- transactions; the store starts again on the same database.
restarted :: (KnownNetwork n) => Bed n -> IO ()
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

-- | Four rounds of 500 transactions and a block each. What the mirror
-- holds, as @\/health@ says (@held@), is nothing once the store has them:
-- each of its lists is emptied by an event of its own. The live heap of
-- the whole store after the last two rounds is that after the first two,
-- within a bound that is wider than the variation between quiet samples,
-- and still shows a leak of some kilobytes a transaction at this scale.
-- The store logs nothing: the log of the tests keeps its last lines,
-- which a second round would fill.
flatHeap :: (KnownNetwork n) => Bed n -> IO ()
flatHeap bed = do
  requireHeapStats
  roots <- fund bed 200
  let rounds = chunksOf 50 roots
      chunksOf n xs = if null xs then [] else take n xs : chunksOf n (drop n xs)
  withRamDir $ \dir ->
    withMemberIn (silenced bed) dir $ \_ server -> do
      let round' chains = do
            submit bed (map (chainOf 10) chains)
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

-- | A node that takes chains of transactions, and then, for the first of
-- each chain, another that spends the same output and pays more: it
-- replaces the first and drops what spent from it (replace-by-fee, which
-- a node of Bitcoin does for any unconfirmed transaction). The store has
-- to follow: a node is the judge of what is in its mempool, and a store
-- that kept what its node dropped, or turned away what its node took,
-- would answer what no node would. The replacements pay ten times the
-- fees of what they replace.
outbid :: (KnownNetwork n) => Bed n -> IO ()
outbid bed = do
  roots <- fund bed 8
  withMember bed $ \_ server -> do
    submit bed (map (chainOf 3) roots)
    converges bed server 60
    forM_ roots $ \(op, value) -> send bed (spend op [TxOut (Satoshi 0) note, TxOut (Satoshi (value - 30 * fee)) lock])
    converges bed server 60

-- | A mempool of 5 MB filled with transactions of 90 kB, each paying more
-- than the one before: the node evicts the cheapest, and says so.
evicted :: (KnownNetwork n) => Bed n -> IO ()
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
    heavy op change = spend op [TxOut (Satoshi 0) blob, TxOut (Satoshi 0) blob, TxOut (Satoshi change) lock]
    blob = B.concat [B.pack [0x6a, 0x4d, 0xc8, 0xaf], B.replicate 45000 0x2a]

-- | A chain whose first five transactions a block confirmed, and whose
-- rest in the mempool is as long as the node lets it be. The node takes
-- the block back: the five are in the mempool again, the chain is past
-- the node's limit, and the node drops descendants, which it says on
-- @sequence@.
overLimit :: (KnownNetwork n) => Bed n -> IO ()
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
proven :: (KnownNetwork n) => Bed n -> IO ()
proven bed = do
  ([c], _) <- Paying.fund bed 1
  let a = Paying.spending bed.net [(c, Paying.coin)] [Paying.coin - 10000]
      b = Paying.spending bed.net [(c, Paying.coin)] [Paying.coin - 50000]
      txid = txHashToHex (txHash a)
  up <- newEmptyMVar
  stop <- newEmptyMVar
  -- the keeper: the first store of the fleet, in a thread of its own, so
  -- that it can stop while the other runs
  let serving = withMember bed $ \store server -> putMVar up (store, server) >> takeMVar stop
  (i, shown) <- withAsync serving $ \keeper -> do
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
  case checkData "mempool" "held" health of
    Just (Number n) -> return (wholeOf n)
    other -> fail ("No held in the health of the mempool: " <> show other)

-- | The ids of the pool, as the store answers @\/mempool@.
storeMempool :: Server -> IO (Set.Set Text)
storeMempool server = do
  (_, m) <- getJSON server "/mempool?limit=1000000"
  return (Set.fromList [t | String t <- arr m])

-- | The bed with a log that keeps nothing: neither the store nor its web
-- server.
silenced :: Bed n -> Bed n
silenced Bed {control = inControl, ..} = Bed {control = inControl, logger = nothing, ..}
  where
    nothing = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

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
        zmqConnect @'BtcRegTest address [HashTx, HashBlock, Sequence, HashDs] $ \case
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
