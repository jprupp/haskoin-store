-- | A load test of xpub requests that drives itself: how many wallets that
-- a store has not seen a second it answers, and what happens when it is
-- offered more.
--
-- > haskoin-store-bench xpub-load [--quick] [--OPTION VALUE ...]
-- >   +RTS -N8 -A64m
--
-- The store answers an xpub request at once: the balances of the wallet's
-- addresses come from its tree in the cache of xpubs
-- ("Haskoin.Store.XPub.Tree") or, when the wallet has none, from a scan of
-- its addresses that then writes the tree. This benchmark is the yardstick
-- for that path. It runs in one process, which
--
-- 1. makes up a chain with many wallets of very different sizes, and
--    imports it ("BenchStore": the real web server on a loopback port and a
--    Valkey of the tests in Podman);
-- 2. asks for the wallets over HTTP from the same process, with
--    @\/blockchain\/multiaddr?active=XPUB&n=100@ and
--    @\/xpub\/XPUB\/balances@, in four phases.
--
-- = The chain
--
-- WALLETS are made from one seed by their number: each has a key of its
-- own, so none reads another's entry. The number of used addresses of a
-- wallet is a Pareto draw, fixed by its number: two at the least, a median
-- of four, and a tail that gives a few wallets of thousands (capped at
-- 3,000). A third of them, at least one, are in the change chain, the rest
-- in the receiving chain. Each used address is paid one to three times.
-- To keep the chain cheap, a transaction pays a hundred addresses in a row
-- of the list, so one transaction pays addresses of many small wallets or
-- a part of a large one; a block holds 500 of them, and each spends an
-- output of the first coinbase, which has one for each. The chain is not
-- one that a node would take: no work, no signatures.
--
-- It prints how many addresses and transactions the wallets have (median,
-- 95th percentile, largest, total) and how long it took to make, derive
-- and import.
--
-- = The phases
--
-- Each prints a row: requests made, requests a second, new xpubs served a
-- second, the latency at the 50th, 95th and 99th percentiles and the
-- longest (seconds, errors that time out included), then the answers: 200 and
-- errors (a timeout, a refused connection, any other status). Clients never
-- retry, and give up after 10 seconds, as the default of an HTTP client does.
--
-- 1. __Cold, 20 clients.__ A closed loop: each client asks for its next
--    wallet when it has its answer. Every wallet is one that the cache
--    has not seen.
-- 2. __Cold, 50 clients.__ The same on other wallets. The higher of the
--    requests a second of the two is the ceiling of the store.
-- 3. __Warm.__ The wallets of the first phase again, 20 clients: the
--    price of an answer from the cache, with every wallet in it (those that
--    Valkey kept: see @--valkey-mb@).
-- 4. __Overload.__ An open loop: requests are sent on the clock, at the
--    ceiling of the cold phases times FACTOR (1.25), whatever is still
--    waiting for an answer. 60% ask for the balances, 40% for the
--    multiaddr page. Each draw takes the next wallet of a set that no
--    earlier phase asked for, or, for REPEATS percent of the draws (10),
--    one of the wallets drawn before, at random. It prints a row for every
--    INTERVAL seconds of the run, by when answers came: requests sent, the
--    answers, and the new wallets served a second. A last row counts the
--    answers that came after the end of the run.
--
-- = Settings
--
-- Every setting is an option @--NAME VALUE@, or the environment variable
-- @XPUB_LOAD_NAME@ (@XPUB_LOAD_VALKEY_MB@ for @valkey-mb@); an option wins.
-- @--quick@ takes smaller defaults, for a run of one minute. The settings
-- are printed at the start, with where each came from. 'options' lists
-- them. Those of the store are its xpub gap and whether it uses its cache
-- ("cache", @--no-xpub-cache@), put into its configuration here.
--
-- The made-up chain is small and in memory, so the ceiling is that of the
-- store and the cache, not of a database on a disk: no delay is faked. The
-- overload serves more wallets than Valkey keeps with the defaults, so
-- it evicts entries during it, as under load; set @--valkey-mb@ to a larger
-- number if the warm phase must find every wallet, or @--cache off@ to
-- measure the store with no cache. The run prints how many wallets were
-- served, and how many entries Valkey evicted.
--
-- The CSV file given with @--csv FILE@ has a row for every phase and for
-- every interval of the overload, the same figures.
module XPubLoad
  ( xpubLoadBench,
    Wallet (..),
    walletOf,
    mix64,
    perBlock,
    blocksOfBy,
    chunksOf,
    perTx,
    valkey,
    nanos,
    seconds,
  )
where

import BenchStore (benchStore, mine, quiet, scriptOf, storeConfig, webConfig)
import Control.Concurrent (forkFinally, threadDelay)
import Control.Concurrent.Async (forConcurrently, link, replicateConcurrently_, wait, withAsync)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO)
import Control.DeepSeq (force)
import Control.Exception (evaluate, try)
import Control.Monad (forM_, unless, void, when)
import Data.Bits (shiftR, xor)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (putBE, runPut)
import Data.Char (toUpper)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.List (intercalate, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Streaming.Network (bindRandomPortTCP)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin
import Haskoin.Store
import Haskoin.Store.Common (childKey)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import Haskoin.Store.Startup (redisConnectInfo)
import Network.HTTP.Client
  ( HttpException,
    Manager,
    ManagerSettings (..),
    Response (..),
    httpLbs,
    newManager,
    parseRequest,
    responseTimeoutMicro,
  )
import Network.HTTP.Client qualified as H
import Network.HTTP.Types (statusCode)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.IO (BufferMode (..), Handle, IOMode (..), hFlush, hPutStrLn, hSetBuffering, stdout, withFile)
import System.Random (StdGen, mkStdGen, uniformR)
import System.Timeout (timeout)
import Testbed.Container (ContainerSpec (..), withContainer)
import Text.Printf (printf)

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

-- | A setting: its name, its default, its default under @--quick@, and what
-- it is.
data Option = Option
  { name :: String,
    normal :: String,
    quick :: String,
    what :: String
  }

-- | Every setting, in the order that they are printed.
options :: [Option]
options =
  [ Option "gap" "20" "20" "the store's xpub gap",
    Option
      "cache"
      "on"
      "on"
      "on, or off for a store with no xpub cache (--no-xpub-cache)",
    Option "warmup" "100" "10" "wallets asked for before the phases, not reported",
    Option "cold1" "1500" "200" "wallets, and requests, of phase 1",
    Option "clients1" "20" "20" "clients of phases 1 and 3",
    Option "cold2" "1000" "100" "wallets, and requests, of phase 2",
    Option "clients2" "50" "50" "clients of phase 2",
    Option "fresh" "18000" "5000" "wallets that phase 4 draws from",
    Option "factor" "1.25" "1.25" "the rate of phase 4, times the requests a second of phase 1",
    Option "duration" "60" "20" "seconds of phase 4",
    Option "interval" "10" "5" "seconds of each row of phase 4",
    Option "repeats" "10" "10" "percent of the draws of phase 4 that repeat a wallet already drawn, not a new one",
    Option "balances" "60" "60" "percent of the requests of phase 4 for the balances; the rest for the multiaddr page",
    Option "timeout" "10" "10" "seconds after which a client gives up",
    Option "valkey-mb" "3072" "1024" "megabytes of memory of the Valkey",
    Option "seed" "1" "1" "the seed that the wallets and the draws are made from",
    Option "csv" "" "" "a file for the figures as CSV; none if empty"
  ]

-- | The settings of a run, as text, and where each came from.
type Resolved = Map.Map String (String, String)

-- | Read the options of the command line and the environment.
settingsOf :: [String] -> IO Resolved
settingsOf args = do
  (isQuick, given) <- parse args
  Map.fromList <$> mapM (resolve isQuick given) options
  where
    parse = go False Map.empty
    go q m = \case
      [] -> return (q, m)
      "--quick" : rest -> go True m rest
      ('-' : '-' : n) : v : rest
        | n `elem` map (.name) options -> go q (Map.insert n v m) rest
      a : _ -> fail ("xpub-load: no such option or no value: " <> a)
    resolve isQuick given o = case Map.lookup o.name given of
      Just v -> return (o.name, (v, "option"))
      Nothing ->
        lookupEnv (variable o.name) >>= \case
          Just v -> return (o.name, (v, "environment"))
          Nothing -> return (o.name, if isQuick then (o.quick, "quick") else (o.normal, "default"))
    variable n = "XPUB_LOAD_" <> map (\c -> if c == '-' then '_' else toUpper c) n

-- | What a run does.
data Config = Config
  { gap :: !Int,
    cache :: !Bool,
    warmup :: !Int,
    cold1 :: !Int,
    clients1 :: !Int,
    cold2 :: !Int,
    clients2 :: !Int,
    fresh :: !Int,
    factor :: !Double,
    duration :: !Int,
    interval :: !Int,
    repeats :: !Int,
    balances :: !Int,
    timeout :: !Int,
    valkeyMB :: !Int,
    seed :: !Int,
    csv :: !(Maybe FilePath)
  }

configOf :: Resolved -> Config
configOf m =
  Config
    { gap = num "gap",
      cache = case text "cache" of
        "on" -> True
        "off" -> False
        v -> error ("xpub-load: --cache wants on or off, not " <> show v),
      warmup = num "warmup",
      cold1 = num "cold1",
      clients1 = num "clients1",
      cold2 = num "cold2",
      clients2 = num "clients2",
      fresh = num "fresh",
      factor = num "factor",
      duration = num "duration",
      interval = num "interval",
      repeats = num "repeats",
      balances = num "balances",
      timeout = num "timeout",
      valkeyMB = num "valkey-mb",
      seed = num "seed",
      csv = case text "csv" of
        "" -> Nothing
        f -> Just f
    }
  where
    text n = maybe (error ("xpub-load: no setting " <> n)) fst (Map.lookup n m)
    num :: (Read a) => String -> a
    num n = case reads (text n) of
      [(v, "")] -> v
      _ -> error ("xpub-load: --" <> n <> " wants a number, not " <> show (text n))

-------------------------------------------------------------------------------
-- The chain
-------------------------------------------------------------------------------

-- | A wallet of the benchmark.
data Wallet = Wallet
  { index :: !Int,
    key :: !XPubKey,
    receiving :: !Int,
    change :: !Int
  }

-- | The finishing step of SplitMix: a number that looks random, fixed by its
-- argument.
mix64 :: Word64 -> Word64
mix64 z0 = z2 `xor` (z2 `shiftR` 31)
  where
    z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
    z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb

-- | The wallet of a number: its used addresses by a Pareto draw (shape 1,
-- scale 2, at most 3,000), a third of them, at least one, in the change
-- chain.
walletOf :: Int -> Int -> Wallet
walletOf seed i =
  Wallet
    { index = i,
      key = deriveXPubKey (either error id (makeXPrvKey (C.pack label))),
      receiving = used - changing,
      change = changing
    }
  where
    label = "haskoin-store xpub-load " <> show seed <> "/" <> show i
    draw = mix64 (fromIntegral seed * 1000003 + fromIntegral i) `div` 2048
    -- in (0, 1]: 2^53 values
    u = (fromIntegral draw + 1) / 9007199254740992 :: Double
    used = min 3000 (max 2 (floor (2 / u)))
    changing = max 1 (used `div` 3)

-- | What a wallet is paid: for each of its used addresses, how many times,
-- the wallet's number and the script.
paymentsOf :: Int -> Wallet -> [(Int, Int, ByteString)]
paymentsOf seed w =
  [ (copies, w.index, scriptOf (addressOf m j))
  | (m, n) <- [(0, w.receiving), (1, w.change)],
    j <- [0 .. n - 1],
    let mixed = fromIntegral seed + 7919 * fromIntegral m + 104729 * fromIntegral j + 15485863 * fromIntegral w.index
        copies = 1 + fromIntegral (mix64 mixed `mod` 3) :: Int
  ]
  where
    branch :: Word32 -> XPubKey
    branch m = fromMaybe (error "No child key") (childKey w.key m)
    addressOf m j = xPubAddr (fromMaybe (error "No child key") (childKey (branch m) (fromIntegral (j :: Int))))

-- | The chain of the benchmark and what it is made of.
data Chain (n :: Net) = Chain
  { blocks :: [Block n],
    wallets :: [Wallet],
    -- | the distinct transactions that pay each wallet
    transactions :: IntMap.IntMap Int,
    payments :: !Int,
    txCount :: !Int
  }

-- | Payments in a transaction, and transactions in a block.
perTx, perBlock :: Int
perTx = 100
perBlock = 500

-- | What a transaction pays each address, and what an output of the first
-- coinbase is worth: enough for a transaction.
paid, funding :: Word64
paid = 100000
funding = fromIntegral perTx * paid + 1000

-- | Make up the chain for so many wallets.
makeChain :: Network n -> Int -> Int -> IO (Chain n)
makeChain net seed count = do
  let ws = map (walletOf seed) [0 .. count - 1]
  paying <- concat <$> forConcurrently (chunksOf 128 ws) (evaluate . force . concatMap (paymentsOf seed))
  let rounds = [[(w, s) | (k, w, s) <- paying, k > r] | r <- [0 .. 2]]
      groups = concatMap (chunksOf perTx) rounds
      perWallet =
        IntMap.fromListWith
          (+)
          [(w, 1) | g <- groups, w <- IntSet.toList (IntSet.fromList (map fst g))]
  blocks <- blocksOf net (map (map snd) groups)
  return
    Chain
      { blocks = blocks,
        wallets = ws,
        transactions = perWallet,
        payments = length paying,
        txCount = length groups
      }

-- | The blocks of a chain whose transactions are the groups of scripts that
-- they pay, one output of 'paid' for each: the first block holds a coinbase
-- with an output for each transaction, which the transactions spend, and
-- each later one 'perBlock' of them.
blocksOf :: Network n -> [[ByteString]] -> IO [Block n]
blocksOf net groups = blocksOfBy net (chunksOf perBlock groups)

-- | Like 'blocksOf', with the transactions of each later block given: a
-- list of the groups of each.
blocksOfBy :: Network n -> [[[ByteString]]] -> IO [Block n]
blocksOfBy net perBlocks = do
  let groups = concat perBlocks
      ntx = length groups
      coinbase1 =
        Tx
          1
          [TxIn nullOutPoint (runPut (putBE (1 :: Word32))) finalSequence]
          [TxOut (Satoshi funding) (scriptOf hot) | _ <- [1 .. ntx]]
          []
          (LockTime 0)
      cb1 = txHash coinbase1
      txs =
        [ Tx
            1
            [TxIn (OutPoint cb1 (fromIntegral j)) "" finalSequence]
            [TxOut (Satoshi paid) s | s <- g]
            []
            (LockTime 0)
        | (j, g) <- zip [0 :: Int ..] groups
        ]
      coinbase h =
        Tx
          1
          [TxIn nullOutPoint (runPut (putBE (fromIntegral h :: Word32))) finalSequence]
          [TxOut (Satoshi 5000000000) (scriptOf hot)]
          []
          (LockTime 0)
      first = mine net.genesisHeader [coinbase1]
      go _ _ [] = []
      go parent h (now : later) =
        let b = mine parent (coinbase h : now)
         in b : go b.header (h + 1 :: Int) later
      hot = pubKeyAddr (derivePublicKey (wrapSecKey True (fromMaybe (error "key") (secKey (C.replicate 32 '\x42')))))
      blockTxs _ [] = []
      blockTxs ts (g : gs) = let (now, later) = splitAt (length g) ts in now : blockTxs later gs
  _ <- evaluate (length txs)
  return (first : go first.header 2 (blockTxs txs perBlocks))

chunksOf :: Int -> [a] -> [[a]]
chunksOf n = \case
  [] -> []
  xs -> let (a, b) = splitAt n xs in a : chunksOf n b

-------------------------------------------------------------------------------
-- Measuring
-------------------------------------------------------------------------------

-- | What came of a request.
data Outcome
  = Served
  | Failed
  deriving (Eq)

-- | One request: when it was sent and when it was answered, in nanoseconds
-- from the start of its phase, what came of it, for which wallet, and
-- whether this answer was the first that served the wallet.
data Sample = Sample
  { sent :: !Int,
    done :: !Int,
    outcome :: !Outcome,
    wallet :: !Int,
    first :: !Bool
  }

-- | The kind of request.
data Kind = Multi | Balances

-- | What a phase needs.
data Env = Env
  { cfg :: Config,
    manager :: Manager,
    port :: Int,
    -- | the xpub of each wallet, as the URL says it
    xpubs :: V.Vector String,
    -- | the used addresses of each wallet
    sizes :: V.Vector Int,
    -- | the wallets that some request has been served
    served :: IORef IntSet.IntSet,
    csvOut :: Maybe Handle,
    -- | the first errors that were seen, in words
    oddities :: IORef [String]
  }

nanos :: IO Int
nanos = fromIntegral <$> getMonotonicTimeNSec

-- | Ask for a wallet and say what came of it: the request is sent on the
-- clock of the phase, and a failure of the HTTP client is an outcome.
request :: Env -> Int -> Kind -> Int -> IO Sample
request env t0 kind w = do
  s <- nanos
  o <- fetch env w path
  d <- nanos
  new <- case o of
    Served -> atomicModifyIORef' env.served (\set -> (IntSet.insert w set, not (IntSet.member w set)))
    _ -> return False
  return Sample {sent = s - t0, done = d - t0, outcome = o, wallet = w, first = new}
  where
    x = env.xpubs V.! w
    path = case kind of
      Multi -> "/blockchain/multiaddr?active=" <> x <> "&n=100"
      Balances -> "/xpub/" <> x <> "/balances"

-- | A GET of a path of the store.
fetch :: Env -> Int -> String -> IO Outcome
fetch env w path = do
  req <- parseRequest ("http://127.0.0.1:" <> show env.port <> path)
  try (httpLbs req env.manager) >>= \case
    Right r -> case statusCode (responseStatus r) of
      200 | not (L.null (responseBody r)) -> return Served
      c -> do
        let body = take 200 (C.unpack (L.toStrict (responseBody r)))
        oddity
          ( "status "
              <> show c
              <> " for wallet "
              <> show w
              <> " of "
              <> show (env.sizes V.! w)
              <> " addresses: "
              <> body
          )
        return Failed
    Left (e :: HttpException) -> oddity (take 160 (show e)) >> return Failed
  where
    sameKind a b = takeWhile (/= ' ') a == takeWhile (/= ' ') b
    oddity what = atomicModifyIORef' env.oddities (\l -> (remember what l, ()))
    remember what l
      | what `elem` l || length (filter (sameKind what) l) >= 3 = l
      | otherwise = l <> [what]

-- | What a set of samples says.
data Tally = Tally
  { n :: !Int,
    ok :: !Int,
    failed :: !Int,
    newly :: !Int,
    -- | latencies in nanoseconds, sorted
    latencies :: V.Vector Int
  }

tally :: [Sample] -> Tally
tally ss =
  Tally
    { n = length ss,
      ok = count ((== Served) . (.outcome)),
      failed = count ((== Failed) . (.outcome)),
      newly = count (.first),
      latencies = V.fromList (sort [s.done - s.sent | s <- ss])
    }
  where
    count f = length (filter f ss)

-- | A percentile of the latencies, in seconds.
percentile :: Double -> Tally -> Double
percentile p t
  | V.null t.latencies = 0
  | otherwise = fromIntegral (t.latencies V.! i) / 1e9
  where
    i = max 0 (min (V.length t.latencies - 1) (ceiling (p / 100 * fromIntegral (V.length t.latencies)) - 1))

-- | What a phase did: its samples and how long it ran.
data Phase = Phase
  { name :: String,
    samples :: [Sample],
    elapsed :: !Int
  }

-- | Add a sample to a list that clients share.
push :: IORef [a] -> a -> IO ()
push r x = atomicModifyIORef' r (\xs -> (x : xs, ()))

seconds :: Int -> Double
seconds t = fromIntegral t / 1e9

-- | A closed loop: so many clients, each asking for the next wallet of the
-- list when it has its answer.
closed :: Env -> String -> Int -> [Int] -> IO Phase
closed env label clients ws = do
  next <- newIORef ws
  out <- newIORef []
  t0 <- nanos
  let client = do
        w <- atomicModifyIORef' next (\case [] -> ([], Nothing); x : xs -> (xs, Just x))
        forM_ w $ \x -> request env t0 Multi x >>= push out >> client
  replicateConcurrently_ clients client
  t1 <- nanos
  ss <- readIORef out
  return Phase {name = label, samples = ss, elapsed = t1 - t0}

-- | An open loop: requests sent on the clock at a rate for so many
-- seconds, whatever is still pending, for wallets drawn at random with
-- repeats; the rows of the intervals are printed as they come.
open :: Env -> Double -> [Int] -> IO Phase
open env rate pool = do
  out <- newIORef []
  sentIn <- newIORef (IntMap.empty :: IntMap.IntMap Int)
  pending <- newTVarIO (0 :: Int)
  printf "\n%s\n" openHeader
  hFlush stdout
  t0 <- nanos
  let iv = env.cfg.interval * 1000000000
      total = env.cfg.duration * 1000000000
      intervals = (total + iv - 1) `div` iv
      poolV = V.fromList pool
      launch kind w = do
        atomically (modifyTVar' pending (+ 1))
        t <- nanos
        atomicModifyIORef' sentIn (\m -> (IntMap.insertWith (+) ((t - t0) `div` iv) 1 m, ()))
        void (forkFinally (request env t0 kind w >>= push out) (\_ -> atomically (modifyTVar' pending (subtract 1))))
      -- the wallets are drawn in the order of the pool: a draw either takes
      -- the next one, or repeats one that was drawn before
      generate :: Int -> Int -> StdGen -> IO Int
      generate k d g = do
        t <- nanos
        if t - t0 >= total
          then return d
          else
            if k < floor (seconds (t - t0) * rate)
              then do
                let (p, g1) = uniformR (1, 100 :: Int) g
                    (q, g2) = uniformR (1, 100 :: Int) g1
                    again = d > 0 && (p <= env.cfg.repeats || d >= V.length poolV)
                    (j, g3) = if again then uniformR (0, d - 1) g2 else (d, g2)
                launch (if q <= env.cfg.balances then Balances else Multi) (poolV V.! j)
                generate (k + 1) (if again then d else d + 1) g3
              else threadDelay 1000 >> generate k d g
      report :: Int -> IO ()
      report k
        | k >= intervals = return ()
        | otherwise = do
            now <- nanos
            threadDelay (max 0 ((t0 + (k + 1) * iv - now) `div` 1000))
            ss <- readIORef out
            s <- readIORef sentIn
            let window = [x | x <- ss, x.done `div` iv == k]
            openRow env k (IntMap.findWithDefault 0 k s) (tally window)
            report (k + 1)
  withAsync (report 0) $ \reporter -> do
    link reporter
    drawn <- generate 0 0 (mkStdGen env.cfg.seed)
    when (drawn >= V.length poolV) $
      printf "the %d wallets of the set were all drawn: the rest of the run only repeats them (raise --fresh)\n" drawn
    wait reporter
  t1 <- nanos
  drained <- timeout ((env.cfg.timeout + 15) * 1000000) (atomically (readTVar pending >>= check . (== 0)))
  left <- readTVarIO pending
  when (drained == Nothing) $ printf "%d requests had no answer 15 seconds after the time out\n" left
  ss <- readIORef out
  let late = [x | x <- ss, x.done >= intervals * iv]
  openRow env intervals 0 (tally late)
  return Phase {name = "4 overload", samples = ss, elapsed = t1 - t0}

-------------------------------------------------------------------------------
-- Rows
-------------------------------------------------------------------------------

phaseHeader :: String
phaseHeader =
  printf
    "%-12s %8s %8s %8s %8s %8s %8s %8s %7s %7s"
    ("phase" :: String)
    ("requests" :: String)
    ("req/s" :: String)
    ("new/s" :: String)
    ("p50 s" :: String)
    ("p95 s" :: String)
    ("p99 s" :: String)
    ("max s" :: String)
    ("200" :: String)
    ("errors" :: String)

-- | Print the row of a phase.
phaseRow :: Env -> Phase -> IO ()
phaseRow env p = do
  let t = tally p.samples
      secs = seconds p.elapsed
      per x = if secs == 0 then 0 else fromIntegral x / secs :: Double
  printf
    "%-12s %8d %8.1f %8.1f %8.3f %8.3f %8.3f %8.3f %7d %7d\n"
    p.name
    t.n
    (per t.n)
    (per t.newly)
    (percentile 50 t)
    (percentile 95 t)
    (percentile 99 t)
    (percentile 100 t)
    t.ok
    t.failed
  csvRow
    env
    [ p.name,
      "all",
      "",
      "",
      show t.n,
      printf "%.2f" (per t.n),
      printf "%.2f" (per t.newly),
      printf "%.4f" (percentile 50 t),
      printf "%.4f" (percentile 95 t),
      printf "%.4f" (percentile 99 t),
      printf "%.4f" (percentile 100 t),
      show t.ok,
      show t.failed
    ]
  hFlush stdout

openHeader :: String
openHeader = "from s     sent    200 errors  new/s"

-- | Print the row of an interval of the open loop.
openRow :: Env -> Int -> Int -> Tally -> IO ()
openRow env k sentN t = do
  let from = k * env.cfg.interval
      ivs = fromIntegral env.cfg.interval :: Double
      newRate = fromIntegral t.newly / ivs :: Double
  printf
    "%-6s %6d %6d %6d %6.1f\n"
    (if sentN == 0 && k * env.cfg.interval >= env.cfg.duration then "after" else show from)
    sentN
    t.ok
    t.failed
    newRate
  csvRow
    env
    [ "4 overload",
      if sentN == 0 && k * env.cfg.interval >= env.cfg.duration then "after" else "interval",
      show from,
      show sentN,
      show t.n,
      printf "%.2f" (fromIntegral t.n / ivs :: Double),
      printf "%.2f" newRate,
      printf "%.4f" (percentile 50 t),
      printf "%.4f" (percentile 95 t),
      printf "%.4f" (percentile 99 t),
      printf "%.4f" (percentile 100 t),
      show t.ok,
      show t.failed
    ]
  hFlush stdout

-- | The columns of the CSV file.
csvHeader :: String
csvHeader =
  "phase,window,from_s,sent,answers,per_s,new_per_s,p50_s,p95_s,p99_s,max_s,ok,errors"

-- | Write a row of the CSV file, if there is one.
csvRow :: Env -> [String] -> IO ()
csvRow env cells = forM_ env.csvOut $ \h -> hPutStrLn h (intercalate "," cells)

-------------------------------------------------------------------------------
-- The run
-------------------------------------------------------------------------------

-- | Valkey with the memory that so many wallets want: the container of the
-- tests, with other limits.
valkey :: Secret -> Int -> ContainerSpec
valkey secret mb =
  (redisContainer secret)
    { command = limit (redisContainer secret).command,
      memory = Just (show (mb + 512) <> "m")
    }
  where
    limit = \case
      "--maxmemory" : _ : rest -> "--maxmemory" : (show mb <> "mb") : limit rest
      x : rest -> x : limit rest
      [] -> []

xpubLoadBench :: [String] -> IO ()
xpubLoadBench args = do
  hSetBuffering stdout LineBuffering
  given <- settingsOf args
  let cfg = configOf given
      net = bchRegTest
      total = cfg.warmup + cfg.cold1 + cfg.cold2 + cfg.fresh
  putStrLn "settings:"
  forM_ options $ \o -> do
    let (v, src) = given Map.! o.name
    printf "  %-10s %-8s %-12s %s\n" o.name (if null v then "none" else v) ("(" <> src <> ")") o.what
  when (cfg.interval <= 0 || cfg.duration <= 0) $ fail "xpub-load: --interval and --duration want positive numbers"
  when (cfg.cold1 <= 0) $ fail "xpub-load: --cold1 wants a positive number"
  t0 <- nanos
  chain <- makeChain net cfg.seed total
  t1 <- nanos
  describe chain (t1 - t0)
  withSystemTempDirectory "haskoin-store-xpub-load-" $ \dir ->
    withSecret $ \secret -> withContainer (valkey secret cfg.valkeyMB) $ \pod -> do
      let scfg =
            (storeConfig net (dir </> "db") (Just (redisURL secret.password pod)) quiet 1024)
              { gap = fromIntegral cfg.gap,
                xpubCache = cfg.cache
              } ::
              StoreConfig 'BchRegTest
      benchStore (dir </> "blocks") scfg $ \store add -> do
        ti <- nanos
        mapM_ add chain.blocks
        tj <- nanos
        printf "imported %d blocks in %.1f s\n" (length chain.blocks) (seconds (tj - ti))
        (port, sock) <- bindRandomPortTCP "127.0.0.1"
        let web = webConfig store port :: WebConfig 'BchRegTest
        withAsync (runWebSocket web sock) $ \server -> do
          link server
          manager <-
            newManager
              H.defaultManagerSettings
                { managerConnCount = 100000,
                  managerIdleConnectionCount = 2048,
                  managerResponseTimeout = responseTimeoutMicro (cfg.timeout * 1000000)
                }
          servedRef <- newIORef IntSet.empty
          odd' <- newIORef []
          let urls = V.fromList [xpubText net w | w <- chain.wallets]
          withCsv cfg.csv $ \csvH -> do
            let env =
                  Env
                    { cfg,
                      manager,
                      port,
                      xpubs = urls,
                      sizes = V.fromList [w.receiving + w.change | w <- chain.wallets],
                      served = servedRef,
                      csvOut = csvH,
                      oddities = odd'
                    }
                cold1Ws = [cfg.warmup .. cfg.warmup + cfg.cold1 - 1]
                cold2Ws = [cfg.warmup + cfg.cold1 .. cfg.warmup + cfg.cold1 + cfg.cold2 - 1]
                freshWs = [cfg.warmup + cfg.cold1 + cfg.cold2 .. total - 1]
            forM_ csvH (`hPutStrLn` csvHeader)
            unless (cfg.warmup == 0) $ do
              w0 <- nanos
              _ <- closed env "warm-up" cfg.clients1 [0 .. cfg.warmup - 1]
              w1 <- nanos
              printf "warm-up: %d wallets in %.1f s, not reported\n" cfg.warmup (seconds (w1 - w0))
            putStrLn ""
            putStrLn phaseHeader
            p1 <- closed env "1 cold" cfg.clients1 cold1Ws
            phaseRow env p1
            p2 <- closed env "2 cold" cfg.clients2 cold2Ws
            phaseRow env p2
            p3 <- closed env "3 warm" cfg.clients1 cold1Ws
            phaseRow env p3
            let t1' = tally p1.samples
                t2' = tally p2.samples
                perSecond t p = fromIntegral t.n / seconds p.elapsed :: Double
                ceiling' = max (perSecond t1' p1) (perSecond t2' p2)
                rate = cfg.factor * ceiling'
            printf
              ( "\nthe cold phases made at most %.1f requests a second;"
                  <> " phase 4 offers %.1f a second (%.2f times) for %d s\n"
              )
              ceiling'
              rate
              cfg.factor
              cfg.duration
            p4 <- open env rate freshWs
            putStrLn ""
            putStrLn phaseHeader
            phaseRow env p4
            let firsts p = length [() | s <- p, s.first]
            printf
              "wallets served for the first time: %d in phases 1 and 2, %d in phase 4\n"
              (firsts (p1.samples <> p2.samples))
              (firsts p4.samples)
            evicted <- evictedKeys (redisURL secret.password pod)
            putStrLn ("entries that Valkey evicted: " <> maybe "unknown" C.unpack evicted)
            odds <- readIORef odd'
            unless (null odds) $ putStrLn ("errors seen: " <> show odds)
  where
    withCsv = \case
      Nothing -> ($ Nothing)
      Just f -> \k -> withFile f WriteMode (k . Just)
    xpubText net w = T.unpack (xPubExport net w.key)

-- | How many keys the Valkey at a URL has evicted (@evicted_keys@ of
-- @INFO stats@), as it says it.
evictedKeys :: String -> IO (Maybe ByteString)
evictedKeys url = do
  conn <- R.checkedConnect (either error id (redisConnectInfo url))
  reply <- R.runRedis conn (R.sendRequest ["INFO", "stats"])
  R.disconnect conn
  return $ case reply of
    Right text ->
      listToMaybe [C.takeWhile (/= '\r') v | l <- C.lines text, Just v <- [C.stripPrefix "evicted_keys:" l]]
    Left (_ :: R.Reply) -> Nothing

-- | Print what the chain is made of.
describe :: Chain n -> Int -> IO ()
describe chain took = do
  let used = sort [w.receiving + w.change | w <- chain.wallets]
      txs = sort [IntMap.findWithDefault 0 w.index chain.transactions | w <- chain.wallets]
      nth xs p = xs !! max 0 (min (length xs - 1) (ceiling (p * fromIntegral (length xs) :: Double) - 1))
      line :: String -> [Int] -> IO ()
      line label xs = printf "  %-16s %8d %8d %8d %10d\n" label (nth xs 0.5) (nth xs 0.95) (last xs) (foldl' (+) 0 xs)
  printf
    "\nchain: %d wallets, %d payments in %d transactions, %d blocks, made in %.1f s\n"
    (length chain.wallets)
    chain.payments
    chain.txCount
    (length chain.blocks)
    (seconds took)
  putStrLn "  for each wallet    median      p95      max      total"
  line "used addresses" used
  line "transactions" txs
  putStrLn ""
