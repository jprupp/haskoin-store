{-# OPTIONS_GHC -fno-full-laziness -fno-cse #-}

-- | What one very large wallet costs: a single xpub whose external chain has
-- tens of thousands of used addresses, asked for over HTTP.
--
-- > haskoin-store-bench xpub-big [--OPTION VALUE ...] +RTS -N8 -A64m
--
-- The store answers a request about an xpub at once: it derives the
-- addresses, reads their balances from RocksDB, and keeps one record for
-- each xpub and block in Valkey ("Haskoin.Store.XPub.Layer", key
-- @xl:\<id\>@). This measures that for one wallet of 'addresses' used
-- addresses (65,536 by default) on a made-up chain ("BenchStore"):
--
-- 1. the first request ever (nothing derived, nothing in Valkey), and
--    then the same request over and over with the record dropped from
--    Valkey and the addresses forgotten by the store, or only the record
--    dropped;
-- 2. the same request again at the same block (the record is in Valkey);
-- 3. the same request after a new block that does not touch the wallet
--    (the record is made from that of the old block);
-- 4. the cache off (a second web server over the same store whose member
--    does not use the cache, as @--no-xpub-cache@ makes it);
-- 5. 0, 100 and 1,000 unconfirmed transactions that pay the wallet in the
--    mempool;
-- 6. the newest 50 transactions and the newest 50 unspent outputs, with
--    the record and the heads in Valkey at the block, after one new block
--    (the record and heads are made from those of the old block), with the
--    record dropped, and with the cache off.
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
import Data.ByteString (ByteString)
import Data.List.NonEmpty qualified as NE
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Streaming.Network (bindRandomPortTCP)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Conc (getNumCapabilities, getNumProcessors)
import Haskoin
import Haskoin.Store
import Haskoin.Store.Common (childKey, deriveAddresses, deriveFunction, scanXPubBals)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Fleet.Member
  ( Member (..),
    MemberConfig (..),
    PutResult (..),
    memberPut,
    memberTip,
    setHealthy,
  )
import Haskoin.Store.Fleet.Member qualified as FM
import Haskoin.Store.Fleet.Pool.Types (Tenure)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisURL)
import Haskoin.Store.Startup (connectRedis)
import Haskoin.Store.XPub.Layer (encodeLayer, layerId, layerOf, layerPut)
import Network.HTTP.Client qualified as H
import Network.HTTP.Types (statusCode)
import System.Environment (getArgs, getProgName)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hSetBuffering, stdout)
import System.Timeout (timeout)
import Testbed.Container (withContainer)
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
    valkeyMB :: !Int
  }

configOf :: [String] -> IO Config
configOf =
  go
    Config
      { usedExternal = 65536,
        perAddress = 1,
        outputsPerTx = 1000,
        reps = 5,
        first = FirstBalances,
        seed = 1,
        valkeyMB = 1024
      }
  where
    go c = \case
      [] -> return c
      "--addresses" : v : rest -> number v >>= \n -> go c {usedExternal = n} rest
      "--txs-per-address" : v : rest -> number v >>= \n -> go c {perAddress = n} rest
      "--outputs" : v : rest -> number v >>= \n -> go c {outputsPerTx = n} rest
      "--reps" : v : rest -> number v >>= \n -> go c {reps = n} rest
      "--seed" : v : rest -> number v >>= \n -> go c {seed = n} rest
      "--valkey-mb" : v : rest -> number v >>= \n -> go c {valkeyMB = n} rest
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
      coinbase1 =
        Tx
          1
          [TxIn nullOutPoint (encode (1 :: Word32)) maxBound]
          [TxOut coinbaseValue (scriptOf hot) | _ <- everything]
          []
          0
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
          fail
            ( "xpub-big: status "
                <> show (statusCode (H.responseStatus resp))
                <> " for "
                <> take 80 path
                <> ": "
                <> take 200 (C.unpack (L.toStrict (H.responseBody resp)))
            )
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
-- | Take the layers of a key out of Valkey, so that a run starts cold: the
-- hash of its layers is deleted, whether it was there. The library no
-- longer has this command; the benchmark sends it itself.
layerDrop :: R.Connection -> ByteString -> ByteString -> IO Bool
layerDrop conn prefix name =
  R.runRedis conn (R.del (NE.singleton (prefix <> "xl:" <> name))) >>= \case
    Right n -> return (n == 1)
    Left e -> fail ("Redis error: " <> show e)

-- | 'layerDrop' of the layers of a key, with the gaps of the member's database.
forgetXPub :: R.Connection -> Member -> XPubSpec -> IO Bool
forgetXPub conn m x = layerDrop conn m.config.prefix (layerId m.db.initGap m.db.maxGap x)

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
  let k = name <> layerId env.store.db.initGap env.store.db.maxGap env.spec
      name = env.member.config.prefix <> "xl:"
  len <- R.runRedis env.redis (R.hlen k)
  mem <- R.runRedis env.redis (R.sendRequest ["MEMORY", "USAGE", k]) :: IO (Either R.Reply Integer)
  printf
    "  record %s: %s fields (a layer for each block kept, and their order), MEMORY USAGE %s\n"
    (C.unpack k)
    (either show show len)
    (either show show mem)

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
    ((e, c), ms) <-
      timed
        ( evaluate
            ( force
                ( take (env.cfg.usedExternal + gap) (derive (chain 0) 0),
                  take (changeUsed + gap) (derive (chain 1) 0)
                )
            )
        )
    _ <- evaluate (length e + length c)
    return ms
  row "derive the addresses (external + gap, change + gap)" d
  (ext, chg) <- evaluate (force derived)
  let scan = timed (scanXPubBals (Q.getBalances r) r.initGap r.maxGap ext chg)
  (bals, firstScan) <- scan
  scans <- forM [2 .. env.cfg.reps] (const (snd <$> scan))
  row "read the balances and scan (derived addresses given)" (firstScan : scans)
  tip <- memberTip env.member >>= maybe (fail "xpub-big: the fleet has no tip") return
  layer <- maybe (fail "xpub-big: no layer of the scan") return (layerOf tip r.initGap r.maxGap bals)
  encs <- forM [1 .. env.cfg.reps] $ \_ -> timed (evaluate (C.length (encodeLayer layer)))
  row "encode the record" (map snd encs)
  let name = layerId r.initGap r.maxGap env.spec
  puts <- forM [1 .. env.cfg.reps] $ \_ -> do
    -- a layer is written once, so each run starts without it
    _ <- layerDrop env.redis env.member.config.prefix name
    timed (layerPut env.redis env.member.config.prefix name 0 layer)
  row "offer the record to Valkey (encode and write, one script)" (map snd puts)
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
    withSecret $ \secret -> withContainer (valkey secret cfg.valkeyMB) $ \pod -> do
      let scfg = storeConfig net (dir </> "db") (Just (redisURL secret.password pod)) quiet 1024
      redis <- connectRedis (redisURL secret.password pod)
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
              let cb =
                    Tx
                      1
                      [TxIn nullOutPoint (encode (fromIntegral h :: Word32)) maxBound]
                      [TxOut 5000000000 (scriptOf hot)]
                      []
                      0
                  b = mine parent.header [cb]
              add b
              awaitTip m b
              writeIORef tipRef b
              writeIORef heightRef (h + 1)
            spec = XPubSpec {key = chain.key, deriv = DeriveNormal}
        (port, sock) <- bindRandomPortTCP "127.0.0.1"
        (portOff, sockOff) <- bindRandomPortTCP "127.0.0.1"
        let m' = m {config = m.config {FM.xpubCache = False}}
            storeOff = store {fleet = Just m'} :: Store
        manager <-
          H.newManager
            H.defaultManagerSettings {H.managerResponseTimeout = H.responseTimeoutMicro (600 * 1000000)}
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
                coldAll = forgetXPub redis m spec >> evictDerived store
                valkeyOnly = void (forgetXPub redis m spec)
                both f = forM_ [balancesReq, multiReq] f
            printf
              "\nms of one request, with the answer read (median and worst of %d; the size is the answer's)\n"
              cfg.reps
            printf
              "  %-60s %-34s %9s %9s\n"
              ("case" :: String)
              ("request" :: String)
              ("median" :: String)
              ("worst" :: String)
            -- 1. the first request ever
            let (firstReq, otherReq) = case cfg.first of
                  FirstBalances -> (balancesReq, multiReq)
                  FirstMultiaddr -> (multiReq, balancesReq)
            body <- once env port "1. first request ever (nothing derived, nothing in Valkey)" firstReq
            when (firstReq.name == balancesReq.name) $ do
              n <- entries body
              printf
                "     (the answer has %d balances: %d used and a gap of %d after each chain)\n"
                n
                (cfg.usedExternal + changeUsed)
                (2 * store.db.maxGap)
            recordSize env
            _ <- once env port "   the first request of the other kind, record in Valkey" otherReq
            both $ \req -> series env port "1a. nothing derived, no record (dropped, addresses forgotten)" req coldAll
            both $ \req -> series env port "1b. addresses derived, no record (dropped)" req valkeyOnly
            -- 2. the same request again
            both $ \req ->
              series env port "2. record in Valkey, same block" req (void (fetch manager port (req.path env.xpub)))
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
              series env port "6d. one new block, record and heads of the old block" req $ do
                _ <- fetch manager port (req.path env.xpub)
                newBlock
              series env port "6a. record in Valkey, same block" req (void (fetch manager port (req.path env.xpub)))
              series env port "6b. nothing derived, no record" req coldAll
              series env portOff "6c. cache off, addresses derived" req (return ())
            -- where the time goes
            components env
            -- 5. the mempool
            _ <- fetch manager port (balancesReq.path env.xpub)
            tenure <- awaitKeeping m
            printf "\n5. unconfirmed transactions that pay the wallet (record in Valkey, same block)\n"
            printf
              "  %-60s %-34s %9s %9s\n"
              ("case" :: String)
              ("request" :: String)
              ("median" :: String)
              ("worst" :: String)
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
                  unless (null bad) $
                    fail ("xpub-big: the pool did not take " <> show (length bad) <> " of the transactions")
            forM_ [(0, [] :: [Int]), (100, [0 .. 99]), (1000, [100 .. 999])] $ \(count, js) -> do
              tp0 <- nanos
              put js
              tp1 <- nanos
              unless (null js) $
                printf
                  "  (put %d more transactions in the pool in %.1f s)\n"
                  (length js)
                  (fromIntegral (tp1 - tp0) / 1e9 :: Double)
              both $ \req ->
                series env port (printf "5. %d in the mempool, record in Valkey" (count :: Int)) req (return ())
              both $ \req ->
                series
                  env
                  portOff
                  (printf "5. %d in the mempool, cache off, addresses derived" (count :: Int))
                  req
                  (return ())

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
