{-# OPTIONS_GHC -fno-full-laziness -fno-cse #-}

-- | What it costs to read the depth of a wallet (its transactions and
-- unspent outputs) from the database, given its addresses.
--
-- > haskoin-store-bench xpub-depth [--OPTION VALUE ...] +RTS -N8 -A64m
--
-- The web server answers a request about a wallet from the database alone:
-- the balances of the wallet's addresses come from its chain layer in the
-- cache of xpubs ("Haskoin.Store.XPub.Layer") or are scanned, and the
-- transactions and unspent outputs of each address are read from RocksDB
-- at each request. This measures that on a made-up chain with a store as
-- the load test builds it ("XPubLoad", "BenchStore"):
--
-- A. __Depth from the database, breadth given.__ With the used addresses
--    of a wallet and their balance records in hand (read once, untimed),
--    how long RocksDB alone takes, with no Redis and an empty pool, for the
--    newest 100 transaction ids of the wallet ('getAddressesTxs' with a
--    limit of 100, over the addresses that have transactions) and for its
--    unspent outputs (over the addresses that have some, with a limit of
--    100 and with none). For comparison, the scan of the addresses
--    ('xPubBals') is timed too, the first time (which derives the
--    addresses) and again with them derived.
--
--    The merged read of 'getAddressesTxs' reads each address's own index
--    lazily, and only as far as the newest 100 distinct transactions need:
--    "the newest 100 of each address, then merged" is what it already does,
--    so there is no separate row for it.
--
-- Also timed, for the same sets of addresses: the scan split in two (deriving
-- the addresses alone, with no database, and the balance reads alone), and
-- one multi-get of the balances ('getBalances') against one 'getBalance' for
-- each address, which shows what opening and seeking N iterators costs by
-- itself.
--
-- = The chain
--
-- The chain has a background of wallets of the load test (a Pareto draw
-- of used addresses, so that the database is not tiny) and the wallets that
-- are measured, of exact sizes: 10, 100, 1,000 and 10,000 used addresses,
-- each paid one to three times, and a deep and narrow wallet of 100
-- addresses paid 50 times each, and a bucket of small wallets as the Pareto
-- draw of the load test gives them (2 to 8 used addresses, 4 at the
-- median). A transaction of the measured wallets pays
-- one address of each of the wallets of its set, so the transactions of a
-- wallet are not shared between its addresses, as they are in a real
-- wallet. Each size has a set of wallets (@--wallets@ of them).
--
--
-- = The caveat
--
-- The made-up database is small and fits in memory: these are best cases, the
-- CPU cost of the seeks with everything cached. A database of hundreds of
-- gigabytes on a disk has cache misses that this does not show.
--
-- = Settings
--
-- @--wallets N@ (5) wallets in each set, @--reps N@ (20) timed repeats
-- of each read of A for each wallet, @--background N@ (3000) wallets
-- of the load test's kind, @--seed N@ (1), @--valkey-mb N@ (1024).
module XPubDepth (xpubDepthBench) where

import BenchStore (benchStore, quiet, scriptOf, storeConfig)
import Conduit (concatMapC, runConduit, sinkList, (.|))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently)
import Control.Concurrent.STM (atomically)
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Default (def)
import Data.List (mapAccumL, sort, transpose)
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Set qualified as Set
import Data.Word (Word32)
import Database.RocksDB (iterSeek, iterValid)
import GHC.Conc (getNumCapabilities, getNumProcessors)
import GHC.RTS.Flags (GCFlags (..), getGCFlags)
import Haskoin
import Haskoin.Store
import Haskoin.Store.Common (childKey, deriveAddresses, deriveFunction, xPubTxCount)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (emptyPool, pooledRead)
import Haskoin.Store.Fleet.Member (memberTip, setHealthy)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisURL)
import System.Environment (getArgs, getProgName)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hFlush, hSetBuffering, stdout)
import System.Timeout (timeout)
import Testbed.Container (withContainer)
import Text.Printf (printf)
import XPubLoad (Wallet (..), blocksOfBy, chunksOf, mix64, nanos, perBlock, perTx, valkey, walletOf)

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

data Config = Config
  { wallets :: !Int,
    reps :: !Int,
    background :: !Int,
    seed :: !Int,
    valkeyMB :: !Int
  }

configOf :: [String] -> IO Config
configOf = go Config {wallets = 5, reps = 20, background = 3000, seed = 1, valkeyMB = 1024}
  where
    go c = \case
      [] -> return c
      "--wallets" : v : rest -> number v >>= \n -> go c {wallets = n} rest
      "--reps" : v : rest -> number v >>= \n -> go c {reps = n} rest
      "--background" : v : rest -> number v >>= \n -> go c {background = n} rest
      "--seed" : v : rest -> number v >>= \n -> go c {seed = n} rest
      "--valkey-mb" : v : rest -> number v >>= \n -> go c {valkeyMB = n} rest
      a : _ -> fail ("xpub-depth: no such option or no value: " <> a)
    number v = case reads v of
      [(n, "")] | n > 0 -> return n
      _ -> fail ("xpub-depth: a positive number wanted, not " <> show v)

-------------------------------------------------------------------------------
-- The chain
-------------------------------------------------------------------------------

-- | A kind of wallet that is measured: its name, how many used addresses the
-- wallet of each place in a set has, how many wallets a set has for the
-- setting of wallets, and how often each address is paid ('Nothing' for one
-- to three times, by a draw).
data Kind = Kind
  { label :: String,
    usedOf :: Int -> Int,
    countOf :: Int -> Int,
    paidTimes :: !(Maybe Int),
    -- | each payment of a set in a block of its own
    spread :: !Bool
  }

kinds :: [Kind]
kinds =
  [ Kind "2 to 8 addresses (median 4)" (\j -> [2, 2, 3, 3, 4, 4, 4, 5, 6, 8] !! (j `mod` 10)) (* 4) Nothing False,
    Kind "10 addresses" (const 10) id Nothing False,
    Kind "100 addresses" (const 100) id Nothing False,
    Kind "1,000 addresses" (const 1000) id Nothing False,
    Kind "10,000 addresses" (const 10000) id Nothing False,
    Kind "100 addresses, 50 payments each" (const 100) id (Just 50) False,
    Kind "100 addresses, 1 payment, a block each" (const 100) id (Just 1) True,
    Kind "1,000 addresses, 1 payment, a block each" (const 1000) id (Just 1) True
  ]

-- | A set of wallets of one kind, for one of the measurements.
data Set = Set
  { kind :: Kind,
    members :: [Wallet]
  }

-- | The wallet of a number, of an exact number of used addresses, a third of
-- them in the change chain.
exactWallet :: Int -> Int -> Int -> Wallet
exactWallet seed i n =
  Wallet
    { index = i,
      key =
        deriveXPubKey
          (either error id (makeXPrvKey (C.pack ("haskoin-store xpub-depth " <> show seed <> "/" <> show i)))),
      receiving = n - changing,
      change = changing
    }
  where
    changing = max 1 (n `div` 3)

-- | The most that an address of a kind is paid.
mostPaid :: Kind -> Int
mostPaid k = case k.paidTimes of
  Just t -> t
  Nothing -> 3

-- | The scripts of the used addresses of a wallet, in the order of its two
-- chains, each with how many times it is paid.
scriptsOf :: Int -> Kind -> Wallet -> [(ByteString, Int)]
scriptsOf seed k w =
  [ (scriptOf (addressOf m j), copies m j)
  | (m, n) <- [(0, w.receiving), (1, w.change)],
    j <- [0 .. n - 1]
  ]
  where
    branch :: Word32 -> XPubKey
    branch m = fromMaybe (error "No child key") (childKey w.key m)
    addressOf m j = xPubAddr (fromMaybe (error "No child key") (childKey (branch m) (fromIntegral (j :: Int))))
    copies m j = case k.paidTimes of
      Just t -> t
      Nothing ->
        let mixed =
              fromIntegral seed
                + 7919 * fromIntegral m
                + 104729 * fromIntegral j
                + 15485863 * fromIntegral w.index
         in 1 + fromIntegral (mix64 mixed `mod` 3) :: Int

-- | The transactions of a set of wallets: for each round of payments, a
-- transaction pays one address of each wallet of the set, the same position
-- in each, so that each wallet has an output of its own in it.
setGroups :: Int -> Set -> IO [[ByteString]]
setGroups seed s = do
  perWallet <- forConcurrently s.members (evaluate . force . scriptsOf seed s.kind)
  let positions = transpose perWallet
  return
    ( concat
        [ chunksOf (length s.members) [x | pos <- positions, (x, k) <- pos, k > r]
        | r <- [0 .. mostPaid s.kind - 1]
        ]
    )

-- | The chain: the background wallets, then the sets that are measured, so
-- that their transactions are the newest.
makeChain :: Network -> Config -> IO ([Block], [Set], Int)
makeChain net cfg = do
  let background = map (walletOf cfg.seed) [0 .. cfg.background - 1]
      (_, sets) = mapAccumL place cfg.background kinds
      place start k =
        let n = k.countOf cfg.wallets
         in ( start + n,
              Set
                { kind = k,
                  members = [exactWallet cfg.seed i (k.usedOf j) | (j, i) <- zip [0 ..] [start .. start + n - 1]]
                }
            )
  paying <-
    concat
      <$> forConcurrently
        (chunksOf 128 background)
        (evaluate . force . concatMap (backgroundPayments cfg.seed))
  let rounds = [[s | (k, s) <- paying, k > r] | r <- [0 .. 2 :: Int]]
      plain = concatMap (chunksOf perTx) rounds
  grouped <- forM sets $ \s -> (,) s.kind.spread <$> setGroups cfg.seed s
  let together = concat [g | (False, g) <- grouped]
      -- the payments of a set that is spread, a transaction in each block
      alone = [[g] | (True, gs) <- grouped, g <- gs]
  blocks <- blocksOfBy net (chunksOf perBlock (plain <> together) <> alone)
  return (blocks, sets, length plain + length together + length alone)

-- | What a background wallet is paid: for each used address, how many
-- times and the script ("XPubLoad").
backgroundPayments :: Int -> Wallet -> [(Int, ByteString)]
backgroundPayments seed w =
  [ (copies, scriptOf (addressOf m j))
  | (m, n) <- [(0, w.receiving), (1, w.change)],
    j <- [0 .. n - 1],
    let mixed = fromIntegral seed + 7919 * fromIntegral m + 104729 * fromIntegral j + 15485863 * fromIntegral w.index
        copies = 1 + fromIntegral (mix64 mixed `mod` 3) :: Int
  ]
  where
    branch :: Word32 -> XPubKey
    branch m = fromMaybe (error "No child key") (childKey w.key m)
    addressOf m j = xPubAddr (fromMaybe (error "No child key") (childKey (branch m) (fromIntegral (j :: Int))))

-------------------------------------------------------------------------------
-- Timing
-------------------------------------------------------------------------------

-- | Run an action and say how long it took, in milliseconds.
timed :: IO a -> IO (a, Double)
timed act = do
  t0 <- nanos
  x <- act
  t1 <- nanos
  return (x, fromIntegral (t1 - t0) / 1e6)

median :: [Double] -> Double
median xs = case sort xs of
  [] -> 0
  ys -> ys !! (length ys `div` 2)

worst :: [Double] -> Double
worst = foldl' max 0

-- | The addresses that a scan of a wallet derives: the used addresses of
-- each chain and a gap after them. Derived with a list of its own, forced,
-- and no database.
deriveScanned :: Network -> Int -> Wallet -> IO [Address]
deriveScanned net gap w = do
  chains <- forM [(0, w.receiving), (1, w.change)] $ \(c, n) -> do
    let child = fromMaybe (error "No child key") (childKey w.key c)
    evaluate (force (map snd (take (n + gap) (deriveAddresses (deriveFunction net DeriveNormal) child 0))))
  return (concat chains)

-- | The places in the chain of the history of an address, newest first, as
-- the scan of its rows of the index gives them (no ids): what the build's
-- read of the history does before it asks for the ids.
positionsOf :: DatabaseReader -> Address -> IO [BlockRef]
positionsOf db a =
  Q.withManyIters db (addrTxCF db.db) [AddrTxKeyA a] $ \case
    [it] -> do
      refs <- runConduit (Q.scan it (AddrTxKeyA a) .| concatMapC place .| sinkList)
      evaluate (foldl' (\n b -> b `seq` n + 1) (0 :: Int) refs) >> return refs
    its -> fail ("xpub-depth: one iterator wanted, not " <> show (length its))
  where
    place :: (AddrTxKey, ()) -> Maybe BlockRef
    place (AddrTxKey _ b, ()) = Just b
    place _ = Nothing

-- | One read, as it is repeated: its name and what it runs, which gives
-- how many rows it returned.
data Probe = Probe
  { name :: String,
    run :: IO Int
  }

-------------------------------------------------------------------------------
-- A: depth from the database
-------------------------------------------------------------------------------

-- | What is known of a wallet of A after its first scan.
data Known = Known
  { used :: !Int,
    txCount :: !Int,
    utxos :: !Int,
    scanned :: !Int,
    -- | the rows of the history of its addresses, the places that they are
    -- (one transaction may be in the rows of several addresses), and the
    -- blocks that these are in
    historyRows :: !Int,
    historyPlaces :: !Int,
    historyBlocks :: !Int,
    first :: !Double,
    samples :: [(String, ([Double], [Int]))]
  }

measureA :: Config -> Network -> Int -> DatabaseReader -> StoreRead -> Wallet -> IO Known
measureA cfg net gap db chain w = do
  let spec = XPubSpec {key = w.key, deriv = DeriveNormal}
  (bals, firstScan) <- timed (chain.xPubBals spec >>= \b -> evaluate (length b) >> return b)
  scanAddrs <- deriveScanned net gap w
  -- the places of the history of each address, read apart (not timed)
  let withTxs' = [b.balance.address | b <- bals, b.balance.txs > 0]
  places <- mapM (positionsOf db) withTxs'
  let allPlaces = concat places
      heights = Set.fromList [b.height | b@BlockRef {} <- allPlaces]
  let usedAs = Q.usedAddresses bals
      withTxs = [b.balance.address | b <- bals, b.balance.txs > 0]
      withOuts = [b.balance.address | b <- bals, b.balance.utxo > 0]
      newest = Limits {limit = 100, offset = 0, start = Nothing}
      probes =
        [ Probe "newest 100 transaction ids" (length <$> chain.getAddressesTxs withTxs newest),
          Probe "100 unspent outputs" (length <$> chain.getAddressesUnspents withOuts newest),
          Probe "all unspent outputs" (length <$> chain.getAddressesUnspents withOuts def),
          Probe "scan, xPubBals (derived)" (length <$> chain.xPubBals spec),
          Probe "  derive the scanned addresses" (length <$> deriveScanned net gap w),
          Probe "  getBalances, one multi-get" (length <$> chain.getBalances scanAddrs),
          Probe "  getBalance, one per address" (length <$> mapM chain.getBalance scanAddrs),
          Probe "history, positions only (scan, per address)" (sum <$> mapM (fmap length . positionsOf db) withTxs),
          Probe "  ids, getTxIdsAt once per address" (sum <$> mapM (\ps -> length <$> Q.getTxIdsAt db ps) places),
          Probe "  ids, getTxIdsAt once for all places" (length <$> Q.getTxIdsAt db allPlaces)
        ]
  rows <- forM probes $ \p -> do
    _ <- p.run
    rs <- forM [1 .. cfg.reps] (const (timed p.run))
    return (p.name, (map snd rs, map fst rs))
  let count = fromIntegral (xPubTxCount bals)
  outs <- length <$> chain.getAddressesUnspents withOuts def
  return
    Known
      { used = length usedAs,
        txCount = count,
        utxos = outs,
        scanned = length scanAddrs,
        historyRows = length allPlaces,
        historyPlaces = Set.size (Set.fromList [(b.height, b.position) | b@BlockRef {} <- allPlaces]),
        historyBlocks = Set.size heights,
        first = firstScan,
        samples = rows
      }

reportA :: Config -> Set -> [Known] -> IO ()
reportA cfg s ks = do
  printf "\n%s: %d wallets, %d reads of each, in ms\n" s.kind.label (length ks) cfg.reps
  printf
    "  per wallet: used addresses %s, transactions %s, unspent outputs %s, addresses scanned (used + gap) %s\n"
    (range (map (.used) ks))
    (range (map (.txCount) ks))
    (range (map (.utxos) ks))
    (range (map (.scanned) ks))
  printf
    "  history of the addresses with transactions: rows %s, distinct places (transactions) %s, distinct blocks %s\n"
    (range (map (.historyRows) ks))
    (range (map (.historyPlaces) ks))
    (range (map (.historyBlocks) ks))
  printf
    "  %-34s %10s %10s %12s\n"
    ("read" :: String)
    ("median" :: String)
    ("worst" :: String)
    ("rows (med)" :: String)
  forM_ (map fst (head' ks).samples) $ \name -> do
    let per = [maybe ([], []) id (lookup name k.samples) | k <- ks]
        ts = concatMap fst per
        ns = map fromIntegral (concatMap snd per) :: [Double]
    printf "  %-34s %10.3f %10.3f %12.0f\n" name (median ts) (worst ts) (median ns)
  let firsts = map (.first) ks
  printf
    "  %-34s %10.3f %10.3f %12s\n"
    ("scan, first (derives the addresses)" :: String)
    (median firsts)
    (worst firsts)
    ("" :: String)
  hFlush stdout
  where
    head' xs = case xs of
      x : _ -> x
      [] -> error "xpub-depth: nothing was measured"
    range xs = let ys = sort xs in printf "%d to %d" (head' ys) (last ys) :: String

-------------------------------------------------------------------------------
-- C: what an iterator costs
-------------------------------------------------------------------------------

-- | Time opening N iterators on the transaction index with 'Q.withManyIters',
-- and opening and seeking each (no row read), for the addresses given.
iteratorCosts :: Config -> DatabaseReader -> [Address] -> IO ()
iteratorCosts cfg r addrs = do
  putStrLn "\nC. What N iterators cost by themselves (the transaction index of the addresses of one wallet, ms)"
  printf
    "  %-8s %-44s %10s %10s %14s\n"
    ("N" :: String)
    ("" :: String)
    ("median" :: String)
    ("worst" :: String)
    ("us per iterator" :: String)
  forM_ [10, 100, 1000, 10000] $ \n -> do
    let as = take n addrs
        keys = map AddrTxKeyA as
        open = Q.withManyIters r (addrTxCF r.db) keys (\its -> evaluate (length its))
        seek =
          Q.withManyIters r (addrTxCF r.db) keys $ \its ->
            fmap length . forM (zip as its) $ \(a, it) -> iterSeek it (encode (AddrTxKeyA a)) >> iterValid it
    if length as < n
      then printf "  %-8d the wallet has only %d addresses\n" n (length as)
      else forM_
        [("open (withManyIters)", open), ("open and seek each (iterSeek, iterValid)", seek)]
        $ \(label :: String, act) -> do
          _ <- act
          ts <- forM [1 .. cfg.reps] (const (snd <$> timed act))
          printf
            "  %-8d %-44s %10.3f %10.3f %14.2f\n"
            n
            label
            (median ts)
            (worst ts)
            (1000 * median ts / fromIntegral n)
  hFlush stdout

-------------------------------------------------------------------------------
-- The run
-------------------------------------------------------------------------------

xpubDepthBench :: [String] -> IO ()
xpubDepthBench args = do
  hSetBuffering stdout LineBuffering
  cfg <- configOf args
  let net = bchRegTest
  cores <- getNumProcessors
  caps <- getNumCapabilities
  gc <- getGCFlags
  full <- getArgs
  prog <- getProgName
  load <- C.unpack . C.takeWhile (/= '\n') <$> C.readFile "/proc/loadavg"
  printf
    "xpub-depth: %d processors, %d capabilities, allocation area %d MiB per capability\n"
    cores
    caps
    (fromIntegral gc.minAllocAreaSize * 4096 `div` (1048576 :: Integer))
  printf "  command line: %s %s\n  load average before the run: %s\n" prog (unwords full) load
  printf
    "  %d wallets in each set, %d reads of each, %d background wallets, seed %d\n"
    cfg.wallets
    cfg.reps
    cfg.background
    cfg.seed
  putStrLn "  CAVEAT: the made-up database is small and fits in memory, so every number is a best case:"
  putStrLn "  the CPU cost of seeks with everything cached, not what a database on a disk costs."
  t0 <- nanos
  (blocks, sets, ntx) <- makeChain net cfg
  t1 <- nanos
  printf
    "chain: %d blocks, %d transactions, made in %.1f s\n"
    (length blocks)
    ntx
    (fromIntegral (t1 - t0) / 1e9 :: Double)
  withSystemTempDirectory "haskoin-store-xpub-depth-" $ \dir ->
    withSecret $ \secret -> withContainer (valkey secret cfg.valkeyMB) $ \pod -> do
      let scfg = storeConfig net (dir </> "db") (Just (redisURL secret.password pod)) quiet 1024
      benchStore (dir </> "blocks") scfg $ \store add -> do
        m <- maybe (fail "xpub-depth: the store has no fleet member") return store.fleet
        -- no web server says that the store is well: the member takes no turn
        -- until something does
        atomically (setHealthy m True)
        ti <- nanos
        mapM_ add blocks
        tj <- nanos
        printf "imported in %.1f s; gap %d\n" (fromIntegral (tj - ti) / 1e9 :: Double) store.db.maxGap
        let best = encode (headerHash (last blocks).header)
            waitTip = do
              ok <- (== Just best) <$> memberTip m
              if ok then return () else threadDelay 100000 >> waitTip
        timeout 120000000 waitTip >>= maybe (fail "xpub-depth: the fleet did not reach the best block in 120 s") return
        let chain = pooledRead store.db emptyPool
            gap = fromIntegral store.db.maxGap
        putStrLn "\nA. Depth from the database with the addresses known (RocksDB alone, no Redis, empty pool)"
        known <- forM sets $ \s -> do
          ks <- forM s.members (measureA cfg net gap store.db chain)
          reportA cfg s ks
          return (s, ks)
        case [w | (s, _) <- known, s.kind.label == "10,000 addresses", w <- take 1 s.members] of
          w : _ -> do
            bals <- chain.xPubBals XPubSpec {key = w.key, deriv = DeriveNormal}
            iteratorCosts cfg store.db (Q.usedAddresses bals)
          [] -> putStrLn "no wallet of 10,000 addresses for C"
