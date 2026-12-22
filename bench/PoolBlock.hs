-- | How long the shared mempool takes to be in step with its node again
-- after each block, on a pool of real size, against a real node.
--
-- > haskoin-store-bench pool-block core|bchn TXS BLOCKS RATE [BLOCK_TXS]
--
-- A pod of Podman holds a regtest node (Bitcoin Core or Bitcoin Cash Node)
-- and a Valkey; one store follows the node and keeps the pool, as in
-- production, with the clocks of production. The node's mempool is
-- filled with TXS transactions, in chains of 24 that spend outputs that
-- anyone can spend, and the bench waits until the store's pool holds
-- them all. Then a thread gives the node RATE transactions a second,
-- without a pause, and the node mines BLOCKS blocks, one every ten
-- seconds, each of BLOCK_TXS (3,500) transactions at most: the node's
-- limit on the size of a block it makes.
--
-- After each block it waits for the keeper's own measure
-- ('Haskoin.Store.Mirror.Run.blockTimed', the line "The pool was in step")
-- and prints, from the store's log between the end of the import and
-- that line: the time of the import, the time to the move of the fleet
-- tip and to the pool in step, the readings of the node's mempool and
-- what each cost (the node's list, then the pool's ids), the messages of
-- ZeroMQ lost, the sweeps of Bitcoin Cash Node up to three seconds after
-- (a sweep does not hold the pool back), the fetches and their ids, and
-- the puts that the pool refused. The whole log, with the time of each
-- line, is written to @pool-block.log@ in the current folder.
--
-- Two variables of the environment change it: @BENCH_LOAD@, so many
-- requests a second to the store's web API from one client while the
-- blocks come (the best block, a balance, the transactions of an address,
-- an xpub, the pool: what a busy store answers), with the time of each
-- printed after each block; and @BENCH_NODE_ARGS@, options added to the
-- node's command line, such as @-zmqpubsequencehwm=100000@.
--
-- To measure as on a server of four processors, run it under
-- @taskset -c 0-3@ with @+RTS -N4@, and pin the containers of the pod to
-- the same processors once they run (@taskset -apc 0-3@ on each of their
-- processes): rootless Podman may not have the controller that would
-- limit them itself.
--
-- The node is given 6 GiB and a mempool of 2 GB: 100,000 of these
-- transactions take about 60 MB of it. Measure on the release build
-- (@stack build --bench@), never on the build of @haskell-dev@.
module PoolBlock (poolBlockBench) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently_, withAsync)
import Control.Concurrent.STM (atomically)
import Control.Exception (throwIO, try)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (encode)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, sort, transpose)
import Data.Streaming.Network (bindRandomPortTCP)
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin
  ( KnownChain,
    KnownNetwork,
    LockTime (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    SomeNetwork (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    addrToText,
    addressHash,
    deriveXPubKey,
    encodeHex,
    finalSequence,
    hexToTxHash,
    makeXPrvKey,
    scriptToAddressBS,
    txHash,
    xPubExport,
  )
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Fleet.Member (Member (..), memberTip, setHealthy)
import Haskoin.Store.Fleet.Redis (newPin, poolIds)
import Haskoin.Store.Follow (defaultKeep)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Temp (withTempDirectory)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Manager (Store (..), withStore)
import Haskoin.Store.Manager.Config (StoreConfig (..), defaultClocks)
import Haskoin.Store.Web (WebConfig (..), defaultWebLimits, runWebSocket)
import Network.HTTP.Client (defaultManagerSettings, httpLbs, newManager, parseRequest)
import System.Directory (getCurrentDirectory)
import System.Environment (lookupEnv)
import System.IO (BufferMode (..), IOMode (..), hFlush, hSetBuffering, stdout, withFile)
import System.Log.FastLogger (fromLogStr)
import Testbed.Container (ContainerSpec (..), withGroup)
import Text.Printf (hPrintf, printf)

poolBlockBench :: [String] -> IO ()
poolBlockBench args = do
  (kind, size, blocks, rate, blockTxs) <- case args of
    [k, s, b, r] -> (,,,,) <$> kindOf k <*> pure (read s) <*> pure (read b) <*> pure (read r) <*> pure 3500
    [k, s, b, r, x] -> (,,,,) <$> kindOf k <*> pure (read s) <*> pure (read b) <*> pure (read r) <*> pure (read x)
    _ -> fail "usage: haskoin-store-bench pool-block core|bchn TXS BLOCKS RATE [BLOCK_TXS]"
  -- the network of the node, of one type from here on
  SomeNetwork (net :: Network n) <- pure (nodeNetwork kind)
  hSetBuffering stdout LineBuffering
  here <- getCurrentDirectory
  withFile "pool-block.log" WriteMode $ \file -> do
    lines' <- newIORef []
    started <- getMonotonicTimeNSec
    let logger =
          Logger
            { level = LevelDebug,
              source = "",
              priorities = False,
              push = \s -> do
                t <- getMonotonicTimeNSec
                let line = fromLogStr s
                atomicModifyIORef' lines' (\ls -> ((t, line) : ls, ()))
                hPrintf file "%10.3f %s" (seconds (t - started)) (C.unpack line)
            }
    load <- maybe 0 read <$> lookupEnv "BENCH_LOAD"
    extra <- maybe [] words <$> lookupEnv "BENCH_NODE_ARGS"
    withSecret $ \secret -> withSecret $ \redisSecret ->
      withGroup (nodeGroup "poolblock" [bigValkey redisSecret, bigNode secret kind blockTxs extra]) $ \p -> do
        node <- nodeOf kind secret.password p
        waitRpc node
        ensureWallet node
        miner <- getNewAddress node
        void (generateTo node 200 miner)
        let chains = (size + 23) `div` 24
            -- what the trickle sends, with room to spare
            later = (rate * blocks * 20) `div` 24 + 40
        printf "Funding %d chains of 24 for the pool and %d for the trickle\n" chains later
        roots <- fund node miner (chains + later)
        let (first, rest) = splitAt chains roots
        withTempDirectory here "pool-block-db" $ \dir -> do
          let config =
                StoreConfig
                  { db = dir,
                    folder = dir,
                    keep = defaultKeep,
                    net,
                    redis = Just (redisURL redisSecret.password p),
                    gap = 32,
                    maxAddresses = 0,
                    xpubCache = True,
                    follow = Just (followOf node),
                    stats = Nothing,
                    blockCache = Just (64 * 1024 * 1024),
                    clocks = defaultClocks,
                    logger
                  }
          withStore config $ \store -> do
            member <- maybe (fail "The store has no fleet") return store.fleet
            -- no web server says that the store is well: the member takes
            -- no turn until something does
            atomically (setHealthy member True)
            t0 <- getMonotonicTimeNSec
            printf "Sending %d transactions\n" (chains * 24)
            submit node (map (chainOf @n 24) first)
            t1 <- getMonotonicTimeNSec
            printf "Sent in %.1f s; waiting for the pool\n" (seconds (t1 - t0))
            filled member node
            t2 <- getMonotonicTimeNSec
            printf "The pool has the node's mempool %.1f s after the last was sent\n" (seconds (t2 - t1))
            served <- newIORef (0 :: Int, [] :: [Word64])
            withAsync (readers store miner load served) $ \_ -> do
              let gap' = (4 * 1000000) `div` max 1 rate
                  sending = mapM_ (\tx -> send node tx >> threadDelay gap') . concat
                  trickle = forConcurrently_ (lanes 4 (map (chainOf @n 24) rest)) sending
              withAsync trickle $ \_ -> do
                threadDelay 5000000
                forM_ [1 .. blocks] $ \b -> do
                  atomicModifyIORef' lines' (const ([], ()))
                  atomicModifyIORef' served (const ((0, []), ()))
                  before <- mempoolSize node
                  hashes <- generateTo node 1 miner
                  found <- getMonotonicTimeNSec
                  mined <- forM hashes $ \h -> rpc node "getblock" [String h, Number 1]
                  let count = sum [n | Just (Number n) <- map (field "nTx") mined]
                  report lines' b found before (round count :: Int)
                  when (load > 0) $ do
                    (n, ts) <- readIORef served
                    let sorted = sort ts
                        at q
                          | null sorted = 0
                          | otherwise = sorted !! min (length sorted - 1) (q * length sorted `div` 100)
                    printf
                      "  %d requests of the readers, median %.1f ms, 95%% %.1f ms\n"
                      n
                      (millis (at 50))
                      (millis (at 95))
                  threadDelay 10000000
  where
    kindOf = \case
      "core" -> return BitcoinCore
      "bchn" -> return BitcoinCashNode
      k -> fail ("Not a node: " <> k)
    lanes n xs = [[x | (i, x) <- zip [0 :: Int ..] xs, i `mod` n == l] | l <- [0 .. n - 1]]

seconds :: Word64 -> Double
seconds ns = fromIntegral ns / 1e9

millis :: Word64 -> Double
millis ns = fromIntegral ns / 1e6

-- | Readers of the store's web server, so many requests a second, one
-- after the other, as clients of a server read it between blocks: the
-- best block, the balance of an address of the node's wallet, the newest
-- ten transactions of the address that every transaction of the bench
-- pays, an xpub that has no history, and the newest hundred of the pool.
-- Each answer's time is counted. Nothing at 0 a second.
readers :: forall n. (KnownNetwork n) => Store n -> T.Text -> Int -> IORef (Int, [Word64]) -> IO ()
readers store miner load served = when (load > 0) $ do
  (port, sock) <- bindRandomPortTCP "127.0.0.1"
  manager <- newManager defaultManagerSettings
  let hot = either (const "") addrToText (scriptToAddressBS @n lock)
      xpub = xPubExport store.net (deriveXPubKey (either error id (makeXPrvKey "haskoin-store pool-block bench")))
      paths =
        [ "/block/best?notx=true",
          "/address/" <> miner <> "/balance",
          "/address/" <> hot <> "/transactions?limit=10",
          "/xpub/" <> xpub,
          "/mempool?limit=100"
        ]
      web =
        WebConfig
          { host = "127.0.0.1",
            port,
            store,
            maxLaggingBlocks = 1000000,
            limits = defaultWebLimits,
            version = "bench",
            stats = Nothing,
            tickerURL = "",
            priceHistoryURL = "",
            noBlockchainInfo = False,
            accessLog = False,
            tls = Nothing,
            nodeRpc = Nothing,
            idleTimeout = 30,
            logger = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()},
            wrapReads = return
          }
  withAsync (runWebSocket web sock) $ \_ ->
    forM_ (cycle paths) $ \path -> do
      request <- parseRequest ("http://127.0.0.1:" <> show port <> T.unpack path)
      t0 <- getMonotonicTimeNSec
      void (tryAny (httpLbs request manager))
      t1 <- getMonotonicTimeNSec
      atomicModifyIORef' served (\(n, ts) -> ((n + 1, (t1 - t0) : ts), ()))
      threadDelay (max 0 (1000000 `div` load - fromIntegral ((t1 - t0) `div` 1000)))

-- | The node of the bench: a mempool and a memory of production size, and
-- blocks of so many transactions at most, and the options given in
-- @BENCH_NODE_ARGS@ after them.
bigNode :: Secret -> NodeKind -> Int -> [String] -> ContainerSpec
bigNode secret kind blockTxs extra = c {memory = Just "6g", command = map widen c.command <> limit <> extra}
  where
    c = nodeContainer secret kind
    widen = \case
      "-maxmempool=16" -> "-maxmempool=2000"
      "-dbcache=16" -> "-dbcache=300"
      a -> a
    -- a transaction of 'chainOf' is 116 bytes, of weight 464
    limit = case kind of
      BitcoinCore -> ["-blockmaxweight=" <> show (blockTxs * 464 + 4000)]
      BitcoinCashNode -> ["-blockmaxsize=" <> show (blockTxs * 116 + 1000)]

-- | The Valkey of the bench: room for a pool of 100,000 transactions,
-- which the 128 MiB of the tests' do not hold.
bigValkey :: Secret -> ContainerSpec
bigValkey secret = c {memory = Just "3g", command = map widen c.command}
  where
    c = redisContainer secret
    widen = \case
      "128mb" -> "2gb"
      a -> a

-- | Wait until the store's pool holds as many transactions as the node's
-- mempool, twice in a row a second apart.
filled :: Member n -> Node -> IO ()
filled member node = go (0 :: Int) (-1 :: Int)
  where
    go n last' = do
      threadDelay 1000000
      want <- mempoolSize node
      have <- poolSize member
      when (n `mod` 10 == 0) (printf "  node %d, pool %d\n" want have)
      if want == have && have == last' then return () else go (n + 1) have

poolSize :: Member n -> IO Int
poolSize member =
  memberTip member >>= \case
    Nothing -> return 0
    Just tip -> do
      pin <- newPin tip
      r <- try (poolIds member.redis member.keys 32 pin 10000)
      case r of
        Right ids -> return (length ids)
        Left (e :: IOError) -> throwIO e

mempoolSize :: Node -> IO Int
mempoolSize node = do
  info <- rpc node "getmempoolinfo" []
  case field "size" info of
    Just (Number n) -> return (round n)
    _ -> fail "No size in getmempoolinfo"

-- | What the store's log says of a block: wait for the keeper's line that
-- the pool is in step, then sum up the lines before it.
report :: IORef [(Word64, ByteString)] -> Int -> Word64 -> Int -> Int -> IO ()
report ref b found before count = do
  begun <- getMonotonicTimeNSec
  let wait = do
        ls <- readIORef ref
        case [l | l@(_, s) <- ls, "The pool was in step" `B.isInfixOf` s] of
          done : _ -> return (Just (done, reverse ls))
          [] -> do
            now <- getMonotonicTimeNSec
            if now - begun > 120000000000 then return Nothing else threadDelay 50000 >> wait
  wait >>= \case
    Nothing -> printf "Block %d: no measure within 120 s\n" b
    Just ((at, line), ls) -> do
      let ws = words (C.unpack line)
          poolMs = numAfter "node" ws
          tipMs = numAfter "after" ws
          imported = at - fromIntegral poolMs * 1000000
          -- from the node's block on: a reading that a block causes may
          -- be asked before the import ends
          window = [(t, C.unpack s) | (t, s) <- ls, t >= found, t <= at]
          has w = filter ((w `isInfixOf`) . snd) window
          -- a sweep does not hold the pool back, and may end after it is
          -- in step: three seconds after
          later = [(t, C.unpack s) | (t, s) <- ls, t > at, t <= at + 3000000000]
          hasLater w = filter ((w `isInfixOf`) . snd) later
          ms t = (fromIntegral (toInteger t - toInteger imported) / 1e6) :: Double
      printf
        "Block %d: %d transactions of a mempool of %d; import %.0f ms, then tip %d ms, pool %d ms\n"
        b
        count
        before
        (fromIntegral (toInteger imported - toInteger found) / 1e6 :: Double)
        tipMs
        poolMs
      forM_ (has "Fleet tip from") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "read the way") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "The mirror reads the mempool") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "was lost" <> has "were lost") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "sweeps the pool" <> hasLater "sweeps the pool") $ \(t, s) ->
        printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (hasLater "The node lists") $ \(t, s) -> printf "  %7.0f ms  after: %s" (ms t) (dropTag s)
      forM_ (has "listed") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "The node lists") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "looked up") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      forM_ (has "did not take") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (take 100 (dropTag s) <> "\n")
      forM_ (has "fleet tip moved while") $ \(t, s) -> printf "  %7.0f ms  %s" (ms t) (dropTag s)
      let fetches = has "transactions fetched in"
          fetchMs = sum [numAfter "in" (words s) | (_, s) <- fetches]
          given = sum [numAfter "gave" (words s) | (_, s) <- fetches]
      printf "  %d fetches, %d transactions given, %d ms in all\n" (length fetches) given fetchMs
      unless (null fetches) $ do
        let (t, s) = last fetches
        printf "  last fetch answered at %.0f ms: %s" (ms t) (dropTag s)
      hFlush stdout
  where
    numAfter :: String -> [String] -> Int
    numAfter w ws = case [x | (y, x) <- zip ws (drop 1 ws), y == w, all (`elem` ("0123456789" :: String)) x] of
      x : _ -> read x
      [] -> -1
    dropTag s = drop 2 (dropWhile (/= ']') s)

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | The script that anyone can spend: @OP_TRUE@.
redeem :: ByteString
redeem = B.singleton 0x51

-- | An output script that pays to the hash of 'redeem'.
lock :: ByteString
lock = B.concat [B.pack [0xa9, 0x14], encode (addressHash redeem), B.singleton 0x87]

-- | An output that holds twenty bytes of data, of value 0.
note :: ByteString
note = B.pack [0x6a, 0x14] <> B.replicate 20 0x2a

spend :: OutPoint -> [TxOut] -> Tx n
spend op outs = Tx 2 [TxIn op (B.pack [0x01, 0x51]) finalSequence] outs [] (LockTime 0)

-- | A chain of so many transactions: each pays 5,000 satoshi to the node,
-- holds data in one output and pays the rest to the next.
chainOf :: forall n. Int -> (OutPoint, Word64) -> [Tx n]
chainOf 0 _ = []
chainOf n (op, value) =
  let tx = spend op [TxOut (Satoshi 0) note, TxOut (Satoshi (value - 5000)) lock]
   in tx : chainOf (n - 1) (OutPoint (txHash tx) 1, value - 5000)

-- | So many confirmed outputs of 1,000,000 satoshi that 'lock' locks, in
-- transactions of 2,000 outputs at most from the node's wallet.
fund :: Node -> T.Text -> Int -> IO [(OutPoint, Word64)]
fund node miner count = do
  let each = 1000000
      pieces = takeWhile (> 0) [min 2000 (count - i) | i <- [0, 2000 ..]]
  -- the network of the node, of one type from here on
  SomeNetwork (_ :: Network n) <- pure (nodeNetwork node.kind)
  address <- case addrToText <$> scriptToAddressBS @n lock of
    Right a -> return a
    Left e -> fail ("No address for the script: " <> e)
  outs <- forM pieces $ \n -> do
    txid <- sendTo node address (fromIntegral n * each + 100000)
    paid <- getRawTx node txid
    let vouts = case field "vout" paid of
          Just (Array vs) -> foldr (:) [] vs
          _ -> []
        mine =
          [ k
          | o <- vouts,
            (field "scriptPubKey" o >>= textField "hex") == Just (encodeHex lock),
            Just (Number k) <- [field "n" o]
          ]
    index <- case mine of
      [k] -> return (round k)
      _ -> fail "The wallet did not pay the script once"
    hash <- maybe (fail "Not a transaction id") return (hexToTxHash txid)
    let split = spend (OutPoint hash index) (replicate n (TxOut (Satoshi each) lock)) :: Tx n
    send node split
    return [(OutPoint (txHash split) (fromIntegral i), each) | i <- [0 .. n - 1]]
  void (generateTo node 1 miner)
  return (concat outs)

send :: (KnownChain n) => Node -> Tx n -> IO ()
send node tx = void (rpc node "sendrawtransaction" [String (encodeHex (encode tx))])

-- | Chains, each in its order, four at a time.
submit :: (KnownChain n) => Node -> [[Tx n]] -> IO ()
submit node chains = forConcurrently_ (transpose (groups chains)) (mapM_ (mapM_ (send node)))
  where
    groups [] = []
    groups xs = let (a, b) = splitAt 4 xs in a : groups b
