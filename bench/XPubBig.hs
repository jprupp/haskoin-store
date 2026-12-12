{-# OPTIONS_GHC -fno-full-laziness -fno-cse #-}

-- | What one very large wallet costs: a single xpub whose external chain has
-- tens of thousands of used addresses, asked for over HTTP.
--
-- > haskoin-store-bench xpub-big [--OPTION VALUE ...] +RTS -N8 -A64m
--
-- The store answers a request about an xpub at once: it derives the
-- addresses, reads their balances from RocksDB, and keeps one record for
-- each xpub and block in Valkey ("Haskoin.Store.XPub.Layer", key
-- @xb:\<id\>@). This measures that for one wallet of 'addresses' used
-- addresses (65,536 by default) on a made-up chain ("BenchStore"):
--
-- 1. the first request ever (nothing derived, nothing in Valkey), and
--    then the same request over and over with the record dropped from
--    Valkey and the addresses forgotten by the store, or only the record
--    dropped;
-- 2. the same request again at the same block (the record is in Valkey);
-- 3. the same request after a new block that does not touch the wallet
--    (the record is of the old block);
-- 4. the cache off (a second web server over the same store whose member
--    has a cache of 0 entries, as @REDIS_MAX_XPUBS=0@ makes it);
-- 5. 0, 100 and 1,000 unconfirmed transactions that pay the wallet in the
--    mempool;
-- 6. the newest 50 transactions and the newest 50 unspent outputs.
--
-- Also the size of the record in Valkey and where the time of a request
-- with nothing derived and no record goes: deriving the addresses, reading
-- their balances, and writing the record.
--
-- Options (defaults in parentheses): @--addresses N@ (65,536) used
-- addresses in the external chain; @--txs-per-address K@ (1) payments to
-- each; @--outputs N@ (1,000) outputs of each funding transaction;
-- @--reps N@ (5) of each measurement; @--first balances|multiaddr@
-- (balances) which request is the first ever; @--seed N@ (1);
-- @--valkey-mb N@ (1024).
--
-- A made-up chain is small and in memory, so every number is a best case:
-- the CPU cost with everything cached, not what a database on a disk costs.
module XPubBig (xpubBigBench) where

import BenchStore (benchStore, mine, quiet, scriptOf, storeConfig, webConfig)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently, link, withAsync)
import Control.Concurrent.STM (atomically, readTVarIO)
import Control.DeepSeq (force)
import Control.Exception (evaluate, try)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson qualified as Aeson
import Data.Aeson.Encoding (encodingToLazyByteString, list)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Maybe (fromMaybe)
import Conduit (dropC, runConduit, sinkList, takeC, (.|))
import Data.Serialize (encode)
import Data.Streaming.Network (bindRandomPortTCP)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Conc (getNumCapabilities, getNumProcessors)
import Haskoin
import Haskoin.Store
import Haskoin.Store.Web.Binfo (getBinfoTxs)
import Haskoin.Store.Common (childKey, deriveAddresses, deriveFunction, getTransactions, scanXPubWith, xPubTxCount)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..), getHeldBalances, pooledRead, xPubHeldTxs, xPubHeldUnspents)
import Haskoin.Store.Database.Types (heldBalance)
import Haskoin.Store.Fleet.Member (Member (..), MemberConfig (..), PutResult (..), answeringAt, answeringWith, fleetQuery, forgetXPub, memberPut, memberTip, setHealthy)
import Haskoin.Store.Fleet.Pool.Types (Tenure)
import Haskoin.Store.Fleet.Redis (FleetKeys (..), newPin, poolRead)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisURL)
import Haskoin.Store.Startup (connectRedis)
import Haskoin.Store.XPub.Layer (Layer (..), decodeLayer, encodeLayer, layerGet, layerId, layerOf, layerPut, layered)
import Network.HTTP.Client qualified as H
import Network.HTTP.Types (statusCode)
import System.Environment (getArgs, getProgName)
import System.Exit (exitSuccess)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hSetBuffering, stdout)
import System.Timeout (timeout)
import Test.Podman (withContainer)
import Text.Printf (printf)
import XPubLoad (chunksOf, nanos, valkey)

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

data First = FirstBalances | FirstMultiaddr
  deriving (Eq)

data Config = Config
  { usedExternal :: !Int,
    perAddress :: !Int,
    outputsPerTx :: !Int,
    reps :: !Int,
    first :: !First,
    seed :: !Int,
    valkeyMB :: !Int,
    -- | only the step-by-step timing of a cached page request
    split :: !Bool,
    -- | only the step-by-step timing of the real multiaddr handler
    real :: !Bool,
    -- | with --split: transactions put in the pool first, each paying the wallet
    pooled :: !Int
  }

configOf :: [String] -> IO Config
configOf = go Config {usedExternal = 65536, perAddress = 1, outputsPerTx = 1000, reps = 5, first = FirstBalances, seed = 1, valkeyMB = 1024, split = False, real = False, pooled = 0}
  where
    go c = \case
      [] -> return c
      "--addresses" : v : rest -> number v >>= \n -> go c {usedExternal = n} rest
      "--txs-per-address" : v : rest -> number v >>= \n -> go c {perAddress = n} rest
      "--outputs" : v : rest -> number v >>= \n -> go c {outputsPerTx = n} rest
      "--reps" : v : rest -> number v >>= \n -> go c {reps = n} rest
      "--seed" : v : rest -> number v >>= \n -> go c {seed = n} rest
      "--valkey-mb" : v : rest -> number v >>= \n -> go c {valkeyMB = n} rest
      "--split" : rest -> go c {split = True} rest
      "--real" : rest -> go c {real = True} rest
      "--pooled" : n : rest -> go c {pooled = read n} rest
      "--first" : "balances" : rest -> go c {first = FirstBalances} rest
      "--first" : "multiaddr" : rest -> go c {first = FirstMultiaddr} rest
      a : _ -> fail ("xpub-big: no such option or no value: " <> a)
    number v = case reads v of
      [(n, "")] | n > 0 -> return n
      _ -> fail ("xpub-big: a positive number wanted, not " <> show v)

-------------------------------------------------------------------------------
-- The chain
-------------------------------------------------------------------------------

-- | Addresses of the change chain that are used.
changeUsed :: Int
changeUsed = 16

-- | Transactions in a block.
perBlock :: Int
perBlock = 10

-- | What an output of a funding transaction is worth: mempool transactions
-- spend them.
fundValue :: Word64
fundValue = 100000

-- | The address that pays the coinbases, and receives the funding.
hot :: Address
hot = pubKeyAddr (derivePublicKey (wrapSecKey True (fromMaybe (error "key") (secKey (C.replicate 32 '\x42')))))

-- | The wallet, its blocks, and the transaction whose outputs the mempool
-- transactions spend.
data Chain = Chain
  { key :: !XPubKey,
    blocks :: [Block],
    funding :: !Tx,
    txCount :: !Int,
    outputCount :: !Int
  }

-- | The address of an index of a chain of the wallet.
addressOf :: XPubKey -> Word32 -> Int -> Address
addressOf key m j = xPubAddr (fromMaybe (error "No child key") (childKey branch (fromIntegral j)))
  where
    branch = fromMaybe (error "No child key") (childKey key m)

makeChain :: Network -> Config -> IO Chain
makeChain net cfg = do
  let key = deriveXPubKey (either error id (makeXPrvKey (C.pack ("haskoin-store xpub-big " <> show cfg.seed))))
  external <-
    concat
      <$> forConcurrently
        (chunksOf 1024 [0 .. cfg.usedExternal - 1])
        (\js -> evaluate (force [scriptOf (addressOf key 0 j) | j <- js]))
  let change = [scriptOf (addressOf key 1 j) | j <- [0 .. changeUsed - 1]]
      payments = concat (replicate cfg.perAddress external) <> change
      groups = chunksOf cfg.outputsPerTx payments
      fundGroup = replicate 1000 (scriptOf hot)
      everything = groups <> [fundGroup]
      ntx = length everything
      -- enough for the largest transaction
      coinbaseValue = fromIntegral (max cfg.outputsPerTx 1000) * fundValue + 1000
      coinbase1 = Tx 1 [TxIn nullOutPoint (encode (1 :: Word32)) maxBound] [TxOut coinbaseValue (scriptOf hot) | _ <- everything] [] 0
      cb1 = txHash coinbase1
      value g = if g == fundGroup then fundValue else 1000
      txs =
        [ Tx 1 [TxIn (OutPoint cb1 (fromIntegral j)) "" maxBound] [TxOut (value g) s | s <- g] [] 0
        | (j, g) <- zip [0 :: Int ..] everything
        ]
      coinbase h =
        Tx 1 [TxIn nullOutPoint (encode (fromIntegral h :: Word32)) maxBound] [TxOut 5000000000 (scriptOf hot)] [] 0
      first = mine net.genesisHeader [coinbase1]
      go _ _ [] = []
      go parent h (now : later) =
        let b = mine parent (coinbase h : now)
         in b : go b.header (h + 1 :: Int) later
      blocks = first : go first.header 2 (chunksOf perBlock (init txs) <> [[last txs]])
  _ <- evaluate (sum [headerHash b.header `seq` length b.txs | b <- blocks])
  return Chain {key, blocks, funding = last txs, txCount = ntx, outputCount = length payments}

-------------------------------------------------------------------------------
-- Measuring
-------------------------------------------------------------------------------

-- | The milliseconds that an action takes.
timed :: IO a -> IO (a, Double)
timed act = do
  t0 <- nanos
  x <- act
  t1 <- nanos
  return (x, fromIntegral (t1 - t0) / 1e6)

median :: [Double] -> Double
median xs = case sort xs of
  [] -> error "xpub-big: nothing was measured"
  ys -> ys !! (length ys `div` 2)

worst :: [Double] -> Double
worst = foldl' max 0

-- | What a run needs.
data Env = Env
  { cfg :: Config,
    manager :: H.Manager,
    xpub :: String,
    member :: Member,
    spec :: XPubSpec,
    store :: Store,
    -- | forget the addresses that the store derived
    evict :: IO (),
    -- | a block that no address of the wallet is in
    newBlock :: IO (),
    redis :: R.Connection
  }

-- | A request: how long it took with its answer read, and the size of the
-- answer. Anything but a 200 stops the run.
fetch :: H.Manager -> Int -> String -> IO (Double, L.ByteString)
fetch manager port path = do
  req <- H.parseRequest ("http://127.0.0.1:" <> show port <> path)
  (r, ms) <- timed (try (H.httpLbs req manager))
  case r of
    Right resp
      | statusCode (H.responseStatus resp) == 200 -> return (ms, H.responseBody resp)
      | otherwise ->
          fail ("xpub-big: status " <> show (statusCode (H.responseStatus resp)) <> " for " <> take 80 path <> ": " <> take 200 (C.unpack (L.toStrict (H.responseBody resp))))
    Left (e :: H.HttpException) -> fail ("xpub-big: " <> take 200 (show e))

data Request = Request
  { name :: String,
    path :: String -> String
  }

balancesReq, multiReq, txsReq, unspentReq :: Request
balancesReq = Request "/xpub/X/balances" (\x -> "/xpub/" <> x <> "/balances")
multiReq = Request "/blockchain/multiaddr?active=X&n=50" (\x -> "/blockchain/multiaddr?active=" <> x <> "&n=50")
txsReq = Request "/xpub/X/transactions?limit=50" (\x -> "/xpub/" <> x <> "/transactions?limit=50")
unspentReq = Request "/xpub/X/unspent?limit=50" (\x -> "/xpub/" <> x <> "/unspent?limit=50")

-- | Measure a request on a port: @prep@ runs before each, untimed.
series :: Env -> Int -> String -> Request -> IO () -> IO ()
series env port label req prep = do
  rs <- forM [1 .. env.cfg.reps] $ \_ -> prep >> fetch env.manager port (req.path env.xpub)
  let ts = map fst rs
      bytes = L.length (snd (head' rs))
  printf "  %-60s %-34s %9.1f %9.1f  %d B\n" label req.name (median ts) (worst ts) bytes
  where
    head' = \case
      x : _ -> x
      [] -> error "xpub-big: no reps"

-- | The first request ever, once.
once :: Env -> Int -> String -> Request -> IO L.ByteString
once env port label req = do
  (ms, body) <- fetch env.manager port (req.path env.xpub)
  printf "  %-60s %-34s %9.1f %9s  %d B\n" label req.name ms ("(one)" :: String) (L.length body)
  return body

-- | The number of entries of a JSON array.
entries :: L.ByteString -> IO Int
entries body = case Aeson.decode body of
  Just (Aeson.Array a) -> return (length a)
  _ -> fail "xpub-big: an array of balances wanted"

-- | Wait for the member to take the fleet tip at a block.
awaitTip :: Member -> Block -> IO ()
awaitTip m b = do
  let want = Just (encode (headerHash b.header))
      wait = do
        ok <- (== want) <$> memberTip m
        unless ok (threadDelay 20000 >> wait)
  timeout 120000000 wait >>= maybe (fail "xpub-big: the fleet did not reach the best block in 120 s") return

-- | Forget the addresses of the wallet that the store derived, by pushing
-- more than twice the size of its cache of derived addresses behind them.
evictDerived :: Store -> IO ()
evictDerived store =
  forM_ [1 .. 1100 :: Int] $ \i ->
    void (derivedAddrs store.db (XPubSpec {key = dummy i, deriv = DeriveNormal}))
  where
    dummy i = deriveXPubKey (either error id (makeXPrvKey (C.pack ("haskoin-store xpub-big evict " <> show i))))

-- | The record of the wallet in Valkey: the bytes of its value and the
-- memory that Valkey uses for its key.
recordSize :: Env -> IO ()
recordSize env = do
  let k = name <> layerId env.spec
      name = env.member.config.prefix <> "xb:"
  len <- R.runRedis env.redis (R.strlen k)
  mem <- R.runRedis env.redis (R.sendRequest ["MEMORY", "USAGE", k]) :: IO (Either R.Reply Integer)
  printf "  record %s: %s bytes in the value, MEMORY USAGE %s\n" (C.unpack k) (either show show len) (either show show mem)

-------------------------------------------------------------------------------
-- Where the time of a request with no record goes
-------------------------------------------------------------------------------

components :: Env -> IO ()
components env = do
  let r = env.store.db
      net = r.net
      derive = deriveAddresses (deriveFunction net DeriveNormal)
      chain c = fromMaybe (error "No child key") (childKey env.spec.key c)
      gap = fromIntegral r.maxGap :: Int
      derived =
        ( take (env.cfg.usedExternal + gap) (derive (chain 0) 0),
          take (changeUsed + gap) (derive (chain 1) 0)
        )
  printf "\nWhere the time of the first request goes (no addresses derived, no record), direct calls, ms\n"
  printf "  %-60s %9s %9s\n" ("step" :: String) ("median" :: String) ("worst" :: String)
  d <- forM [1 .. env.cfg.reps] $ \_ -> do
    ((e, c), ms) <- timed (evaluate (force (take (env.cfg.usedExternal + gap) (derive (chain 0) 0), take (changeUsed + gap) (derive (chain 1) 0))))
    _ <- evaluate (length e + length c)
    return ms
  row "derive the addresses (external + gap, change + gap)" d
  (ext, chg) <- evaluate (force derived)
  let scan = timed (scanXPubWith heldBalance (Q.getHeld r) r.initGap r.maxGap ext chg)
  (bals, firstScan) <- scan
  scans <- forM [2 .. env.cfg.reps] (const (snd <$> scan))
  row "read the balances and scan (derived addresses given)" (firstScan : scans)
  tip <- memberTip env.member >>= maybe (fail "xpub-big: the fleet has no tip") return
  layer <- maybe (fail "xpub-big: no layer of the scan") return (layerOf tip r.initGap r.maxGap bals)
  encs <- forM [1 .. env.cfg.reps] $ \_ -> timed (evaluate (C.length (encodeLayer layer)))
  row "encode the record" (map snd encs)
  puts <- forM [1 .. env.cfg.reps] $ \_ -> timed (layerPut env.redis env.member.config.prefix 10000 (layerId env.spec) layer)
  row "offer the record to Valkey (encode and SET, one script)" (map snd puts)
  printf "  (the record is %d bytes)\n" (C.length (encodeLayer layer))
  where
    row :: String -> [Double] -> IO ()
    row label ts = printf "  %-60s %9.1f %9.1f\n" label (median ts) (worst ts)

-------------------------------------------------------------------------------
-- The run
-------------------------------------------------------------------------------

xpubBigBench :: [String] -> IO ()
xpubBigBench args = do
  hSetBuffering stdout LineBuffering
  cfg <- configOf args
  let net = bchRegTest
  cores <- getNumProcessors
  caps <- getNumCapabilities
  full <- getArgs
  prog <- getProgName
  load <- C.unpack . C.takeWhile (/= '\n') <$> C.readFile "/proc/loadavg"
  printf "xpub-big: %d processors, %d capabilities; load average before the run: %s\n" cores caps load
  printf "  command line: %s %s\n" prog (unwords full)
  printf
    "  %d used external addresses, %d payments to each, %d change addresses, %d outputs a transaction, %d reps\n"
    cfg.usedExternal
    cfg.perAddress
    changeUsed
    cfg.outputsPerTx
    cfg.reps
  putStrLn "  CAVEAT: the made-up database is small and fits in memory: every number is a best case."
  t0 <- nanos
  chain <- makeChain net cfg
  t1 <- nanos
  printf
    "chain: %d blocks, %d transactions, %d payments, made in %.1f s\n"
    (length chain.blocks)
    chain.txCount
    chain.outputCount
    (fromIntegral (t1 - t0) / 1e9 :: Double)
  withSystemTempDirectory "haskoin-store-xpub-big-" $ \dir ->
    withContainer (valkey cfg.valkeyMB) $ \pod -> do
      let scfg = storeConfig net (dir </> "db") (Just (redisURL pod)) quiet 1024
      redis <- connectRedis (redisURL pod)
      benchStore (dir </> "blocks") scfg $ \store add -> do
        m <- maybe (fail "xpub-big: the store has no fleet member") return store.fleet
        atomically (setHealthy m True)
        ti <- nanos
        mapM_ add chain.blocks
        tj <- nanos
        printf "imported in %.1f s; gap %d\n" (fromIntegral (tj - ti) / 1e9 :: Double) store.db.maxGap
        awaitTip m (last chain.blocks)
        -- blocks after the chain, with nothing but a coinbase
        tipRef <- newIORef (last chain.blocks)
        heightRef <- newIORef (length chain.blocks + 1)
        let newBlock = do
              parent <- readIORef tipRef
              h <- readIORef heightRef
              let cb = Tx 1 [TxIn nullOutPoint (encode (fromIntegral h :: Word32)) maxBound] [TxOut 5000000000 (scriptOf hot)] [] 0
                  b = mine parent.header [cb]
              add b
              awaitTip m b
              writeIORef tipRef b
              writeIORef heightRef (h + 1)
            spec = XPubSpec {key = chain.key, deriv = DeriveNormal}
        (port, sock) <- bindRandomPortTCP "127.0.0.1"
        (portOff, sockOff) <- bindRandomPortTCP "127.0.0.1"
        let m' = m {config = (m.config) {cacheMax = 0} :: MemberConfig} :: Member
            storeOff = store {fleet = Just m'} :: Store
        manager <- H.newManager H.defaultManagerSettings {H.managerResponseTimeout = H.responseTimeoutMicro (600 * 1000000)}
        withAsync (runWebSocket (webConfig store port) sock) $ \server -> do
          link server
          withAsync (runWebSocket (webConfig storeOff portOff) sockOff) $ \serverOff -> do
            link serverOff
            let env =
                  Env
                    { cfg,
                      manager,
                      xpub = T.unpack (xPubExport net chain.key),
                      member = m,
                      spec,
                      store,
                      evict = evictDerived store,
                      newBlock,
                      redis
                    }
                coldAll = forgetXPub m spec >> evictDerived store
                valkeyOnly = void (forgetXPub m spec)
                both f = forM_ [balancesReq, multiReq] f
            when cfg.real $ realBench env port >> exitSuccess
            when cfg.split $ do
              when (cfg.pooled > 0) $ do
                _ <- fetch manager port (balancesReq.path env.xpub)
                tenure <- awaitKeeping m
                let fundId = txHash chain.funding
                    payTx j =
                      Tx
                        1
                        [TxIn (OutPoint fundId (fromIntegral j)) "" maxBound]
                        [TxOut (fundValue - 10000) (scriptOf (addressOf chain.key 0 ((j * 61) `mod` cfg.usedExternal)))]
                        []
                        0
                rs <- putAll m tenure [(1800000000 + fromIntegral j, payTx j) | j <- [0 .. cfg.pooled - 1]]
                unless (all (== Pooled) rs) $ fail "xpub-big: the pool did not take the transactions"
                printf "  (%d transactions in the pool, each paying the wallet)\n" cfg.pooled
              splitBench env port >> exitSuccess
            printf "\nms of one request, with the answer read (median and worst of %d; the size is the answer's)\n" cfg.reps
            printf "  %-60s %-34s %9s %9s\n" ("case" :: String) ("request" :: String) ("median" :: String) ("worst" :: String)
            -- 1. the first request ever
            let (firstReq, otherReq) = case cfg.first of
                  FirstBalances -> (balancesReq, multiReq)
                  FirstMultiaddr -> (multiReq, balancesReq)
            body <- once env port "1. first request ever (nothing derived, nothing in Valkey)" firstReq
            when (firstReq.name == balancesReq.name) $ do
              n <- entries body
              printf "     (the answer has %d balances: %d used and a gap of %d after each chain)\n" n (cfg.usedExternal + changeUsed) (2 * store.db.maxGap)
            recordSize env
            _ <- once env port "   the first request of the other kind, record in Valkey" otherReq
            both $ \req -> series env port "1a. nothing derived, no record (dropped, addresses forgotten)" req coldAll
            both $ \req -> series env port "1b. addresses derived, no record (dropped)" req valkeyOnly
            -- 2. the same request again
            both $ \req -> series env port "2. record in Valkey, same block" req (void (fetch manager port (req.path env.xpub)))
            -- 3. the record is of an earlier block
            both $ \req ->
              series env port "3. one new block, record of the old block" req $ do
                _ <- fetch manager port (req.path env.xpub)
                newBlock
            -- 4. cache off
            both $ \req -> series env portOff "4a. cache off, nothing derived" req coldAll
            both $ \req -> series env portOff "4b. cache off, addresses derived" req valkeyOnly
            -- 6. depth
            forM_ [txsReq, unspentReq] $ \req -> do
              series env port "6a. record in Valkey, same block" req (void (fetch manager port (req.path env.xpub)))
              series env port "6b. nothing derived, no record" req coldAll
              series env portOff "6c. cache off, addresses derived" req (return ())
            -- where the time goes
            components env
            -- 5. the mempool
            _ <- fetch manager port (balancesReq.path env.xpub)
            tenure <- awaitKeeping m
            printf "\n5. unconfirmed transactions that pay the wallet (record in Valkey, same block)\n"
            printf "  %-60s %-34s %9s %9s\n" ("case" :: String) ("request" :: String) ("median" :: String) ("worst" :: String)
            let fundId = txHash chain.funding
                payTx j =
                  Tx
                    1
                    [TxIn (OutPoint fundId (fromIntegral j)) "" maxBound]
                    [TxOut (fundValue - 10000) (scriptOf (addressOf chain.key 0 ((j * 61) `mod` cfg.usedExternal)))]
                    []
                    0
                put js = do
                  rs <- putAll m tenure [(1800000000 + fromIntegral j, payTx j) | j <- js]
                  let bad = [r | r <- rs, r /= Pooled]
                  unless (null bad) $ fail ("xpub-big: the pool did not take " <> show (length bad) <> " of the transactions")
            forM_ [(0, [] :: [Int]), (100, [0 .. 99]), (1000, [100 .. 999])] $ \(count, js) -> do
              tp0 <- nanos
              put js
              tp1 <- nanos
              unless (null js) $ printf "  (put %d more transactions in the pool in %.1f s)\n" (length js) (fromIntegral (tp1 - tp0) / 1e9 :: Double)
              both $ \req -> series env port (printf "5. %d in the mempool, record in Valkey" (count :: Int)) req (return ())
              both $ \req -> series env portOff (printf "5. %d in the mempool, cache off, addresses derived" (count :: Int)) req (return ())

-------------------------------------------------------------------------------
-- A cached page request, step by step (--split)
-------------------------------------------------------------------------------

-- | What a request asks of the library.
data Kind
  = KTxs Word32 Word32
  | KUnspent Word32
  | KMulti Int

data Case = Case
  { title :: String,
    url :: String -> String,
    kind :: Kind
  }

stepNames :: [(Int, String)]
stepNames =
  [ (1, "1 fetch of the entry from Valkey (GET + use mark)"),
    (2, "2 decode of the entry"),
    (3, "3 scan/derive (scan over the layer, per-address records)"),
    (4, "4 mempool overlay (summaries of every address)"),
    (5, "5 merge across addresses (setup + pulling items)"),
    (6, "6 transaction bodies / outputs for the items"),
    (7, "7 encoding of the answer")
  ]

-- | Milliseconds of each step of one request, run in the process.
oneRep :: Env -> Kind -> IO ([(Int, Double)], Double)
oneRep env kind = do
  ref <- newIORef []
  sumT <- newIORef (0 :: Double)
  beyT <- newIORef (0 :: Double)
  beyN <- newIORef (0 :: Int)
  encT <- newIORef (0 :: Double)
  rawT <- newIORef (0 :: Double)
  let m = env.member
      spec = env.spec
      net = env.store.db.net
      add n ms = modifyIORef' ref ((n, ms) :)
      step :: Int -> IO a -> IO a
      step n act = timed act >>= \(x, ms) -> add n ms >> return x
      timedAdd :: IORef Double -> IO a -> IO a
      timedAdd v act = timed act >>= \(x, ms) -> modifyIORef' v (+ ms) >> return x
  tip <- memberTip m >>= maybe (fail "xpub-big: no tip") return
  ((), wall) <- timed $ do
    entry <- step 1 (layerGet m.redis m.keys.prefix (layerId spec) >>= \e -> evaluate (maybe 0 C.length e) >> return e)
    l <- step 2 $ case maybe (Left "no entry") decodeLayer entry of
      Left e -> fail ("xpub-big: " <> e)
      Right l -> evaluate (force (l.external, l.change)) >> return l
    r <-
      answeringAt m tip $ \db pool _ -> do
        let sums as = do
              -- the parts of the call, each for itself (the call is then made as a whole)
              ks <- timedAdd encT (evaluate (force (map encode as)))
              timedAdd rawT (newPin tip >>= \p -> poolRead m.redis m.keys 32 p "sums" ("a" : "s" : ks) >>= evaluate . length)
              timedAdd sumT (pool.summaries as >>= \x -> evaluate (length x) >> return x)
            beyond as = modifyIORef' beyN (+ 1) >> timedAdd beyT (getHeldBalances db pool as >>= evaluate . force)
            from c known = maybe [] (\k -> deriveAddresses (deriveFunction db.net spec.deriv) k (fromIntegral (length known))) (childKey spec.key c)
        (bs, ms) <- timed (layered sums beyond l (from 0 l.external) (from 1 l.change) >>= evaluate . force)
        s <- readIORef sumT
        add 4 s
        add 3 (ms - s)
        let q = pooledRead db pool
            lim n o = Limits {limit = n, offset = o, start = Nothing}
        case kind of
          KTxs n o -> do
            _ <- timed (xPubHeldTxs db pool bs (lim 1 0) >>= evaluate . force) >>= \(_, t) -> add 51 t
            refs <- step 5 (xPubHeldTxs db pool bs (lim n o) >>= evaluate . force)
            add 6 0
            _ <- step 7 (evaluate (L.length (encodingToLazyByteString (list Aeson.toEncoding refs))))
            return ()
          KUnspent n -> do
            _ <- timed (xPubHeldUnspents db pool bs (lim 1 0) >>= evaluate . force) >>= \(_, t) -> add 51 t
            us <- step 5 (xPubHeldUnspents db pool bs (lim n 0) >>= evaluate . force)
            add 6 0
            _ <- step 7 (evaluate (L.length (encodingToLazyByteString (list (marshalEncoding net) us))))
            return ()
          KMulti n -> do
            -- what handleMultiAddr builds from the balances of the wallet
            let nonNull = filter (not . nullBalance . (.balance)) (map fst bs)
                xbals = HashMap.singleton spec nonNull
                xabals = HashMap.fromList (map (\b -> (b.balance.address, b.balance)) nonNull)
                abook =
                  HashMap.fromList
                    [ (b.balance.address, Just (BinfoXPubPath spec.key (fromMaybe (error "path") (toSoft (listToPath b.path)))))
                    | b <- nonNull
                    ]
                xaddrs = HashSet.fromList (map (.balance.address) nonNull)
            ((), t3) <-
              timed $ do
                _ <- evaluate (HashMap.size xabals)
                _ <- evaluate (HashMap.size (HashMap.fromList (map (\b -> (b.balance.address, b.balance)) nonNull)))
                _ <- evaluate (sum (map (\b -> b.confirmed + b.unconfirmed) (HashMap.elems xabals)))
                _ <- evaluate (HashMap.size abook)
                _ <- evaluate (HashSet.size xaddrs)
                _ <- evaluate (force (toBinfoAddrs HashMap.empty xbals (HashMap.singleton spec (xPubTxCount nonNull))))
                return ()
            add 3 t3
            refs <- step 5 (xPubHeldTxs db pool bs (lim (fromIntegral n) 0) >>= evaluate . force)
            txs <- step 6 (getTransactions q (map (.txid) refs) >>= evaluate . force)
            _ <- step 7 $ do
              let btxs = [toBinfoTx True abook True 0 t | Just t <- txs]
              evaluate (L.length (encodingToLazyByteString (list (marshalEncoding net) btxs)))
            return ()
    maybe (fail "xpub-big: the store was not at the tip") return r
  b <- readIORef beyT
  c <- readIORef beyN
  modifyIORef' ref ((52, b) :)
  readIORef encT >>= \e -> modifyIORef' ref ((41, e) :)
  readIORef rawT >>= \e -> modifyIORef' ref ((42, e) :)
  modifyIORef' ref ((53, fromIntegral c) :)
  rs <- readIORef ref
  return (rs, wall)

splitBench :: Env -> Int -> IO ()
splitBench env port = do
  let cases =
        [ Case "(a) txs limit=50 offset=0" (\x -> "/xpub/" <> x <> "/transactions?limit=50") (KTxs 50 0),
          Case "(a) txs limit=100 offset=0" (\x -> "/xpub/" <> x <> "/transactions?limit=100") (KTxs 100 0),
          Case "(b) txs limit=100 offset=1500" (\x -> "/xpub/" <> x <> "/transactions?limit=100&offset=1500") (KTxs 100 1500),
          Case "(c) unspent limit=50" (\x -> "/xpub/" <> x <> "/unspent?limit=50") (KUnspent 50),
          Case "(d) multiaddr n=50" (\x -> "/blockchain/multiaddr?active=" <> x <> "&n=50") (KMulti 50)
        ]
  -- the record is written by the first request, at the current block
  _ <- fetch env.manager port (balancesReq.path env.xpub)
  recordSize env
  printf "\nsplit: median of %d, ms; step times are of the library called in the process, HTTP is a real request\n" env.cfg.reps
  forM_ cases $ \c -> do
    _ <- oneRep env c.kind
    _ <- fetch env.manager port (c.url env.xpub)
    reps <- forM [1 .. env.cfg.reps] $ \_ -> oneRep env c.kind
    https <- forM [1 .. env.cfg.reps] $ \_ -> fst <$> fetch env.manager port (c.url env.xpub)
    let get n = case [ms | (rs, _) <- reps, (k, ms) <- rs, k == n] of [] -> 0; xs -> median xs
        http = median https
        wall = median (map snd reps)
        stepsSum = sum (map (get . fst) stepNames)
    printf "\n%s\n  %-58s %9s %6s\n" c.title ("step" :: String) ("ms" :: String) ("%" :: String)
    forM_ stepNames $ \(n, nm) -> printf "  %-58s %9.2f %5.1f%%\n" nm (get n) (100 * get n / http)
    printf "  %-58s %9.2f %5.1f%%\n" ("8 anything left (HTTP total - sum of steps)" :: String) (http - stepsSum) (100 * (http - stepsSum) / http)
    printf "  %-58s %9.2f\n" ("total, a real HTTP request" :: String) http
    printf "  %-58s %9.2f\n" ("(in process: all steps with answeringAt, without HTTP)" :: String) wall
    printf "  %-58s %9.2f\n" ("(of step 4: encoding the addresses)" :: String) (get 41)
    printf "  %-58s %9.2f\n" ("(of step 4: the call of the script alone, to the reply as strings)" :: String) (get 42)
    printf "  %-58s %9.2f\n" ("(of step 4: so parsing and folding, the rest)" :: String) (get 4 - get 41 - get 42)
    printf "  %-58s %9.2f\n" ("(of step 3: beyond-layer reads of the database)" :: String) (get 52)
    printf "  %-58s %9.0f\n" ("(calls of the beyond-layer read)" :: String) (get 53)
    printf "  %-58s %9.2f\n" ("(of step 5: the same merge with limit=1, a proxy for its setup)" :: String) (get 51)

-- | Wait for the member to keep the pool, and give its tenure.
awaitKeeping :: Member -> IO Tenure
awaitKeeping m = do
  let wait =
        readTVarIO m.keeping >>= \case
          Just t -> return t
          Nothing -> threadDelay 100000 >> wait
  timeout 60000000 wait >>= maybe (fail "xpub-big: the store did not take the keeping of the pool in 60 s") return

-- | Put transactions in the pool, again if the fleet tip is not known yet.
putAll :: Member -> Tenure -> [(UnixTime, Tx)] -> IO [PutResult]
putAll m t txs = go (50 :: Int)
  where
    go n = do
      rs <- memberPut m t txs
      if all (== Again) rs && n > 0 then threadDelay 200000 >> go (n - 1) else return rs

-------------------------------------------------------------------------------
-- The real multiaddr handler, step by step (--real)
-------------------------------------------------------------------------------

-- | The steps of @binfoMultiAddr@ for one xpub, @n=50@, no filter, with the
-- store's own functions (the real query of the pinned state, @fleetQuery@),
-- each step forced and timed. The steps are in the order of the handler.
realRep :: Env -> IO [(String, Double)]
realRep env = do
  ref <- newIORef []
  let m = env.member
      spec = env.spec
      net = env.store.db.net
      step :: String -> IO a -> IO a
      step n act = timed act >>= \(x, ms) -> modifyIORef' ref ((n, ms) :) >> return x
      n = 50 :: Int
  tip <- memberTip m >>= maybe (fail "xpub-big: no tip") return
  (sizes, wall) <- timed $ answeringWith m tip $ \pin r pool _ -> do
    q <- fleetQuery m pin r pool
    xbals0 <- step "1 balances of every address (xPubBals: Valkey GET, decode, pool overlay)" (q.xPubBals spec >>= evaluate . force)
    xbals <- step "2 drop the empty balances (getXBals)" (evaluate (force (HashMap.fromList [(spec, filter (not . nullBalance . (.balance)) xbals0)])))
    let xb = HashMap.findWithDefault [] spec xbals
    xtxns <- step "3 n_tx of the wallet from the balances" (evaluate (HashMap.fromList [(spec, fromIntegral (xPubTxCount xb) :: Word64)]))
    (xabals, bal, abook, salladdrs) <- step "4 wallet totals: balance map, sum, address book, address set" $ do
      let f b = (b.balance.address, b.balance)
          xabals = HashMap.fromList (map f xb)
          bal = sum (map (\b -> b.confirmed + b.unconfirmed) (HashMap.elems xabals))
          g b = (b.balance.address, Just (BinfoXPubPath spec.key (fromMaybe (error "path") (toSoft (listToPath b.path)))))
          abook = HashMap.fromList (map g xb)
          salladdrs = HashSet.fromList (map (.balance.address) xb)
      _ <- evaluate (HashMap.size xabals + HashMap.size abook + HashSet.size salladdrs)
      _ <- evaluate bal
      return (xabals, bal, abook, salladdrs)
    -- the references, the bodies, and the whole conduit, each apart
    refs <- step "5a the 50 transaction references (merge across addresses)" $ do
      let l = Limits {limit = fromIntegral n, offset = 0, start = Nothing}
      q.xPubTxs spec xb l >>= evaluate . force
    _ <- step "5b the bodies of the 50 transactions (getTransactions)" (getTransactions q (map (.txid) refs) >>= evaluate . force)
    ftxs <- step "5 all of it: getBinfoTxs, drop 0, take 50 (refs + bodies + conversion + balances)" $ do
      xs <-
        runConduit $
          getBinfoTxs q (fromIntegral n) xbals abook (HashSet.singleton spec) HashSet.empty salladdrs BinfoFilterAll True True (fromIntegral bal)
            .| (dropC 0 >> takeC n .| sinkList)
      evaluate (length xs) >> return xs
    -- the encoding of the transactions forces their conversion
    txsEnc <- step "6 JSON of the 50 transactions" (evaluate (L.length (encodingToLazyByteString (list (marshalEncoding net) ftxs))))
    baddrs <- step "7a addresses of the answer: toBinfoAddrs (shown)" (evaluate (force (toBinfoAddrs HashMap.empty xbals xtxns)))
    abaddrs <- step "7b addresses again: toBinfoAddrs (for the totals)" (evaluate (force (toBinfoAddrs HashMap.empty xbals xtxns)))
    (recv, sent') <- step "7c received and sent sums" (let a = sum (map (.received) abaddrs); b = sum (map (.sent) abaddrs) in evaluate (a + b) >> return (a, b))
    best <- step "8 best block (two reads)" $
      q.getBestBlock >>= maybe (fail "xpub-big: no best") (\bh -> q.getBlock bh >>= maybe (fail "xpub-big: no block") return)
    let multi =
          BinfoMultiAddr
            { addresses = baddrs,
              wallet = BinfoWallet {balance = bal, txs = fromIntegral (length ftxs), filtered = fromIntegral (length ftxs), received = recv, sent = sent'},
              txs = ftxs,
              info = BinfoInfo {connected = 0, conversion = 100000000, fiat = BinfoSymbol {code = "USD", symbol = "$", name = "US Dollar", conversion = 1, after = False, local = True}, crypto = BinfoSymbol {code = "BCH", symbol = "BCH", name = "Bitcoin Cash", conversion = 100000000, after = True, local = False}, head = BinfoBlockInfo {hash = headerHash best.header, height = best.height, timestamp = best.header.timestamp, index = best.height}},
              recommendFee = True,
              cashAddr = False
            }
    addrsEnc <- step "9a JSON of the addresses part" (evaluate (L.length (encodingToLazyByteString (list (marshalEncoding net) baddrs))))
    whole <- step "9 JSON of the whole answer (addresses + wallet + txs + info)" (evaluate (L.length (encodingToLazyByteString (marshalEncoding net multi))))
    _ <- evaluate (HashMap.size xabals)
    return (fromIntegral addrsEnc :: Int, fromIntegral txsEnc :: Int, fromIntegral whole :: Int, length baddrs)
  rs <- readIORef ref
  case sizes of
    Just (a, t, w, c) ->
      return (("wall in process (all steps, one pin)", wall) : rs ++ [("size:whole", fromIntegral w), ("size:addresses", fromIntegral a), ("size:txs", fromIntegral t), ("count:addresses", fromIntegral c)])
    Nothing -> fail "xpub-big: the store was not at the tip"

realBench :: Env -> Int -> IO ()
realBench env port = do
  _ <- fetch env.manager port (balancesReq.path env.xpub)
  recordSize env
  let url = multiReq.path env.xpub
  _ <- fetch env.manager port url
  _ <- realRep env
  reps <- forM [1 .. env.cfg.reps] $ \_ -> realRep env
  (https, bodies) <- unzip <$> forM [1 .. env.cfg.reps] (\_ -> fetch env.manager port url)
  let names = map fst (head reps)
      get k = median [v | rs <- reps, (k', v) <- rs, k' == k]
      http = median https
  printf "\nREAL multiaddr n=50, steps of binfoMultiAddr, median of %d, ms (percent of the HTTP total)\n" env.cfg.reps
  forM_ names $ \k -> unless (take 5 k `elem` ["size:", "count"]) $ printf "  %-84s %9.2f %5.1f%%\n" k (get k) (100 * get k / http)
  printf "  %-84s %9.2f\n" ("HTTP total, a real request" :: String) http
  printf "  size of the HTTP answer: %d bytes\n" (L.length (head bodies))
  printf "  size by the encoder: whole %.0f, addresses part %.0f, transactions part %.0f; addresses %.0f\n" (get "size:whole") (get "size:addresses") (get "size:txs") (get "count:addresses")
