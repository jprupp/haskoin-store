-- | What a request with an offset costs today, in each kind of list.
--
-- > haskoin-store-bench offsets [--OPTION VALUE ...] +RTS -N8 -A64m
--
-- The lists of the API that take an @offset@ read it by walking: a merge of
-- the rows of the addresses drops the first @offset@ items of the merged
-- stream ('Haskoin.Store.Common.applyLimitsC'), and a cached wallet asks
-- Redis to skip them in a script. This measures what that costs, on a
-- made-up chain, one request at a time (median and worst of @--reps@ runs),
-- with a limit of 100 and the offsets 0, 1,000, 10,000 and 50,000 (the cap
-- of the API); an offset past the end of a list is left out. Nothing is
-- changed or optimised: the functions are those that the web handlers call.
--
-- = The chain
--
-- * @A@: one address paid 100,000 times, one output of each, and every
--   other output spent (5 at a time), so that it has 100,000 payments,
--   50,000 unspent outputs and about 110,000 transactions;
-- * @B@ and @C@: addresses paid 10,000 times, none spent;
-- * a wallet of 1,000 used addresses (the shallow wallet), paid one to
--   three times each, a payment in a transaction of its own;
-- * a wallet of 20 used addresses (the deep wallet), each paid 5,000 times,
--   two addresses in a transaction, so that it has 50,000 transactions.
--
-- The payments of the sets are spread over the chain in step with each
-- other, 500 transactions to a block; the spends are in the last blocks.
-- Sizes can be divided with @--shrink N@.
--
-- = The lists
--
-- 1. one address ('getAddressesTxs' and 'getAddressesUnspents' with one
--    address; it is what @\/address\/:a\/transactions@ and @\/unspent@
--    call), for A and B;
-- 2. several plain addresses merged: A and B, the 20 deep ones, the 1,000
--    shallow ones;
-- 3. the two wallets as xpubs through the cache in Valkey, warm, as the web
--    server reads them (the outline of the entry, then the page:
--    'cachedOutline', 'cachedTxs', 'cachedUnspents'), with the view of the
--    database that the request takes;
-- 4. the same wallets with no cache: the database path of 'xPubTxs' and
--    'xPubUnspents', which the web server does not use (it answers every
--    xpub from the cache) but which says what the cache saves;
-- 5. Blockchain.info: 'getBinfoTxs', which @rawaddr@ and @multiaddr@ call
--    with a page size of @min 1000 (offset + count)@ and then drop the
--    offset ('Haskoin.Store.Web.Binfo'), with a count of 50, for one
--    address, and for the wallets from the database path of 4;
-- 6. list 1 with 1,000 unconfirmed transactions of the pool at A, from a
--    pool kept in memory (not Redis: it shows the walk, not a round trip).
--
-- = The caveat
--
-- The made-up database is small and fits in memory: these are best cases,
-- the CPU cost of the seeks with everything cached, with no disk.
--
-- = Settings
--
-- @--reps N@ (20), @--shrink N@ (1), @--seed N@ (1), @--valkey-mb N@ (1024).
module Offsets (offsetsBench) where

import BenchStore (benchStore, mine, quiet, scriptOf, storeConfig)
import Conduit (dropC, runConduit, sinkList, takeC, (.|))
import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (atomically)
import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.List (sort, sortOn)
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import GHC.Conc (getNumCapabilities, getNumProcessors)
import GHC.RTS.Flags (GCFlags (..), getGCFlags)
import Haskoin
import Haskoin.Store
import Haskoin.Store.Common (childKey)
import Haskoin.Store.Database.Query.Pooled (From (..), PoolReads (..), emptyPool, pooledRead)
import Haskoin.Store.Fleet.Member (Member (..), MemberConfig (..), answeringAt, answeringWith, memberTip, setHealthy)
import Haskoin.Store.Fleet.XPub (Built (..), Cached (..), Outline (..), cacheBuild, cachedOutline, cachedTxs, cachedUnspents)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisURL)
import Haskoin.Store.Web.Binfo (getBinfoTxs)
import System.Environment (getArgs, getProgName)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hFlush, hSetBuffering, stdout)
import System.Timeout (timeout)
import Test.Podman (withContainer)
import Text.Printf (printf)
import XPubLoad (mix64, nanos, valkey)

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

data Config = Config
  { reps :: !Int,
    shrink :: !Int,
    seed :: !Int,
    valkeyMB :: !Int
  }

configOf :: [String] -> IO Config
configOf = go Config {reps = 20, shrink = 1, seed = 1, valkeyMB = 1024}
  where
    go c = \case
      [] -> return c
      "--reps" : v : rest -> number v >>= \n -> go c {reps = n} rest
      "--shrink" : v : rest -> number v >>= \n -> go c {shrink = n} rest
      "--seed" : v : rest -> number v >>= \n -> go c {seed = n} rest
      "--valkey-mb" : v : rest -> number v >>= \n -> go c {valkeyMB = n} rest
      a : _ -> fail ("offsets: no such option or no value: " <> a)
    number v = case reads v of
      [(n, "")] | n > 0 -> return n
      _ -> fail ("offsets: a positive number wanted, not " <> show v)

-------------------------------------------------------------------------------
-- The chain
-------------------------------------------------------------------------------

paid :: Word64
paid = 100000

data Wallet = Wallet
  { key :: !XPubKey,
    receiving :: !Int,
    change :: !Int
  }

walletOf :: String -> Int -> Wallet
walletOf label n =
  Wallet
    { key = deriveXPubKey (either error id (makeXPrvKey (C.pack ("haskoin-store offsets " <> label)))),
      receiving = n - changing,
      change = changing
    }
  where
    changing = max 1 (n `div` 3)

-- | The addresses of a wallet, in order: its receiving chain, then its
-- change.
addressesOf :: Wallet -> [Address]
addressesOf w = [at m j | (m, n) <- [(0, w.receiving), (1, w.change)], j <- [0 .. n - 1]]
  where
    at :: Word32 -> Int -> Address
    at m j = xPubAddr (fromMaybe (error "No child key") (childKey (fromMaybe (error "No child key") (childKey w.key m)) (fromIntegral j)))

-- | A plain address of a name.
plain :: String -> Address
plain name = PubKeyAddress (addressHash (C.pack ("haskoin-store offsets " <> name)))

hotAddress :: Address
hotAddress = pubKeyAddr (derivePublicKey (wrapSecKey True (fromMaybe (error "key") (secKey (C.replicate 32 '\x42')))))

data Sizes = Sizes
  { long :: !Int,
    mid :: !Int,
    deepEach :: !Int
  }

sizesOf :: Config -> Sizes
sizesOf cfg =
  Sizes
    { long = 100000 `div` cfg.shrink,
      mid = 10000 `div` cfg.shrink,
      deepEach = 5000 `div` cfg.shrink
    }

data Made = Made
  { blocks :: [Block],
    ntx :: !Int
  }

-- | The blocks of the chain: the first holds a coinbase with an output for
-- each payment, which the payments spend; then 500 payments to a block, and
-- then the spends of every other output of A, five in a transaction.
makeChain :: Network -> Config -> Wallet -> Wallet -> Made
makeChain _ cfg shallowW deepW =
  Made {blocks = first : go first.header 2 (chunks 500 (map (.tx) payments <> spends)), ntx = length payments + length spends}
  where
    sz = sizesOf cfg
    spread :: Int -> (Int -> a) -> [(Double, a)]
    spread n f = [((fromIntegral i + 0.5) / fromIntegral n, f i) | i <- [0 .. n - 1]]
    a = scriptOf (plain "A")
    b = scriptOf (plain "B")
    c = scriptOf (plain "C")
    shallowAddrs = addressesOf shallowW
    deepAddrs = addressesOf deepW
    -- how many times each shallow address is paid
    copies m j = 1 + fromIntegral (mix64 (fromIntegral cfg.seed + 7919 * fromIntegral m + 104729 * fromIntegral j) `mod` 3) :: Int
    shallowPays =
      [ scriptOf ad
      | (j, ad) <- zip [0 :: Int ..] shallowAddrs,
        _ <- [1 .. copies (0 :: Int) j]
      ]
    nDeep = length deepAddrs
    deepTxs = nDeep * sz.deepEach `div` 2
    deepPay i = [scriptOf (deepAddrs !! ((2 * i) `mod` nDeep)), scriptOf (deepAddrs !! ((2 * i + 1) `mod` nDeep))]
    sets =
      spread sz.long (\i -> ([a], Just i))
        <> spread sz.mid (\_ -> ([b], Nothing))
        <> spread sz.mid (\_ -> ([c], Nothing))
        <> spread (length shallowPays) (\i -> ([shallowPays !! i], Nothing))
        <> spread deepTxs (\i -> (deepPay i, Nothing))
    ordered = map snd (sortOn fst sets)
    cb1 = Tx 1 [TxIn nullOutPoint (encode (1 :: Word32)) maxBound] [TxOut (fromIntegral (length s) * paid + 1000) (scriptOf hotAddress) | (s, _) <- ordered] [] 0
    cb1h = txHash cb1
    payments =
      [ PaidTx {tx = Tx 1 [TxIn (OutPoint cb1h (fromIntegral j)) "" maxBound] [TxOut paid s | s <- ss] [] 0, number = n}
      | (j, (ss, n)) <- zip [0 :: Int ..] ordered
      ]
    -- every other payment to A is spent, five of them in a transaction
    spent = [txHash p.tx | p <- payments, Just i <- [p.number], even i]
    spends =
      [ Tx 1 [TxIn (OutPoint h 0) "" maxBound | h <- hs] [TxOut (fromIntegral (length hs) * paid - 1000) (scriptOf hotAddress)] [] 0
      | hs <- chunks 5 spent
      ]
    coinbase h = Tx 1 [TxIn nullOutPoint (encode (fromIntegral h :: Word32)) maxBound] [TxOut 5000000000 (scriptOf hotAddress)] [] 0
    first = mine (genesisOf cfg) [cb1]
    go _ _ [] = []
    go parent h (now : later) =
      let blk = mine parent (coinbase h : now)
       in blk : go blk.header (h + 1 :: Int) later
    genesisOf _ = bchRegTest.genesisHeader

data PaidTx = PaidTx {tx :: Tx, number :: Maybe Int}

chunks :: Int -> [a] -> [[a]]
chunks n = \case
  [] -> []
  xs -> let (x, y) = splitAt n xs in x : chunks n y

-------------------------------------------------------------------------------
-- Timing
-------------------------------------------------------------------------------

median :: [Double] -> Double
median xs = case sort xs of
  [] -> 0
  ys -> ys !! (length ys `div` 2)

worst :: [Double] -> Double
worst = foldl' max 0

offsets :: [Word32]
offsets = [0, 1000, 10000, 50000]

-- | One list: its name and the request, given limits, that says how many
-- items it returned.
data List = List String (Limits -> IO Int)

-- | The medians and worsts, in ms, of one list at each offset, or 'Nothing'
-- where the list ends before the offset.
data Row = Row String [Maybe (Double, Double, Int)]

measure :: Config -> List -> IO Row
measure cfg (List name run) = do
  cells <- forM offsets $ \o -> do
    let l = Limits {limit = 100, offset = o, start = Nothing}
    n <- run l
    if n == 0 && o > 0
      then return Nothing
      else do
        ts <- forM [1 .. cfg.reps] $ \_ -> do
          t0 <- nanos
          k <- run l
          _ <- evaluate k
          t1 <- nanos
          return (fromIntegral (t1 - t0) / 1e6 :: Double)
        return (Just (median ts, worst ts, n))
  return (Row name cells)

table :: String -> [Row] -> IO ()
table title rows = do
  printf "\n%s (ms, median / worst of the runs; rows returned in brackets)\n" title
  printf "  %-46s" ("" :: String)
  forM_ offsets $ \o -> printf " %24s" ("offset " <> show o)
  printf " %14s\n" ("us/skipped" :: String)
  forM_ rows $ \(Row name cells) -> do
    printf "  %-46s" name
    forM_ cells $ \case
      Nothing -> printf " %24s" ("-" :: String)
      Just (m, w, n) -> printf " %24s" (printf "%.3f / %.3f (%d)" m w n :: String)
    -- the cost of each skipped item: the added time over the offset, at the
    -- largest offset that the list has
    let known = [(o, m) | (o, Just (m, _, _)) <- zip offsets cells]
    case (known, reverse known) of
      ((_, m0) : _, (o, m) : _) | o > 0 -> printf " %14.3f\n" ((m - m0) * 1000 / fromIntegral o)
      _ -> printf " %14s\n" ("-" :: String)
  hFlush stdout

-------------------------------------------------------------------------------
-- The run
-------------------------------------------------------------------------------

-- | A pool, in memory, that has so many transactions of an address.
poolWith :: Address -> [(UnixTime, TxHash)] -> PoolReads
poolWith a items =
  emptyPool
    { addressTxs = \x start size ->
        return $
          if x /= a
            then []
            else take size (maybe id (\s -> dropWhile (> s)) start newestFirst)
    }
  where
    newestFirst = sortOn Down items

offsetsBench :: [String] -> IO ()
offsetsBench args = do
  hSetBuffering stdout LineBuffering
  cfg <- configOf args
  let net = bchRegTest
      sz = sizesOf cfg
      shallowW = walletOf "shallow" 1000
      deepW = walletOf "deep" 20
  cores <- getNumProcessors
  caps <- getNumCapabilities
  gc <- getGCFlags
  full <- getArgs
  prog <- getProgName
  load <- C.unpack . C.takeWhile (/= '\n') <$> C.readFile "/proc/loadavg"
  printf "offsets: %d processors, %d capabilities, allocation area %d MiB per capability\n" cores caps (fromIntegral gc.minAllocAreaSize * 4096 `div` (1048576 :: Integer))
  printf "  command line: %s %s\n  load average before the run: %s\n" prog (unwords full) load
  printf "  %d runs of each request, sizes divided by %d, seed %d\n" cfg.reps cfg.shrink cfg.seed
  putStrLn "  CAVEAT: the made-up database is small and fits in memory, so every number is a best case:"
  putStrLn "  the CPU cost of seeks with everything cached, not what a database on a disk costs."
  t0 <- nanos
  let made = makeChain net cfg shallowW deepW
  _ <- evaluate (length made.blocks)
  t1 <- nanos
  printf "chain: %d blocks, %d transactions, made in %.1f s\n" (length made.blocks) made.ntx (fromIntegral (t1 - t0) / 1e9 :: Double)
  printf "  A %d payments (%d spent), B and C %d each, shallow wallet 1000 addresses, deep wallet 20 addresses x %d\n" sz.long (sz.long `div` 2) sz.mid sz.deepEach
  withSystemTempDirectory "haskoin-store-offsets-" $ \dir ->
    withContainer (valkey cfg.valkeyMB) $ \pod -> do
      let scfg = storeConfig net (dir </> "db") (Just (redisURL pod)) quiet 1024
      benchStore (dir </> "blocks") scfg $ \store add -> do
        m <- maybe (fail "offsets: the store has no fleet member") return store.fleet
        atomically (setHealthy m True)
        ti <- nanos
        mapM_ add made.blocks
        tj <- nanos
        printf "imported in %.1f s; gap %d\n" (fromIntegral (tj - ti) / 1e9 :: Double) store.db.maxGap
        let best = encode (headerHash (last made.blocks).header)
            waitTip = do
              ok <- (== Just best) <$> memberTip m
              unless ok (threadDelay 100000 >> waitTip)
        timeout 120000000 waitTip >>= maybe (fail "offsets: the fleet did not reach the best block in 120 s") return
        let db = store.db
            chain = pooledRead db emptyPool
            aA = plain "A"
            aB = plain "B"
            deepAs = addressesOf deepW
            shallowAs = addressesOf shallowW
            specOf w = XPubSpec {key = w.key, deriv = DeriveNormal}
            txsOf as = List "" (\l -> length <$> chain.getAddressesTxs as l)
            outsOf as = List "" (\l -> length <$> chain.getAddressesUnspents as l)
            named n (List _ f) = List n f
        _ <- evaluate net
        -- counts, for the record
        forM_ [("A", [aA]), ("B", [aB]), ("deep 20", deepAs), ("shallow 1000", shallowAs)] $ \(n :: String, as) -> do
          c <- chain.getAddressesTxCount as
          u <- length <$> chain.getAddressesUnspents as Limits {limit = 0, offset = 0, start = Nothing}
          printf "  %s: %d transactions, %d unspent outputs\n" n c u
        hFlush stdout
        let run title ls = mapM (measure cfg) ls >>= table title
        run
          "1. One address"
          [ named "A (100,000 payments) transactions" (txsOf [aA]),
            named "A unspent outputs" (outsOf [aA]),
            named "B (10,000 payments) transactions" (txsOf [aB]),
            named "B unspent outputs" (outsOf [aB])
          ]
        run
          "2. Several plain addresses merged"
          [ named "A + B transactions" (txsOf [aA, aB]),
            named "A + B unspent outputs" (outsOf [aA, aB]),
            named "deep wallet, 20 addresses, transactions" (txsOf deepAs),
            named "deep wallet, 20 addresses, unspent" (outsOf deepAs),
            named "shallow wallet, 1000 addresses, transactions" (txsOf shallowAs),
            named "shallow wallet, 1000 addresses, unspent" (outsOf shallowAs)
          ]
        -- the cache: build both wallets, then read as a request does
        tip <- memberTip m >>= maybe (fail "offsets: the fleet has no tip") return
        forM_ [deepW, shallowW] $ \w ->
          answeringAt m tip (\r pool _ -> cacheBuild m.redis m.keys m.config.cacheBytes tip r pool (\_ -> return ()) (specOf w))
            >>= \case
              Just (Built _) -> return ()
              other -> fail ("offsets: the build of a wallet did not end in Built: " <> maybe "gone" (const "other") other)
        let igap = db.initGap
            gap = db.maxGap
            cachedPage w page = List "" $ \l ->
              answeringWith
                m
                tip
                ( \pin _ _ _ _ -> do
                    o <- cachedOutline m.redis m.keys m.cleared pin igap gap True (specOf w) >>= hit
                    page pin (specOf w) o.sizes l
                )
                >>= maybe (fail "offsets: the tip moved") return
            hit :: Cached a -> IO a
            hit = \case
              Hit a -> return a
              _ -> fail "offsets: the cache did not answer"
            cTxs w = cachedPage w $ \pin s sizes l -> length <$> (cachedTxs m.redis m.keys m.cleared pin s sizes Top l >>= hit . fmap snd)
            cOuts w = cachedPage w $ \pin s sizes l -> length <$> (cachedUnspents m.redis m.keys m.cleared pin s sizes Top l >>= hit . fmap snd)
        run
          "3. Wallets as xpubs through the cache in Valkey (warm)"
          [ named "deep wallet transactions" (cTxs deepW),
            named "deep wallet unspent outputs" (cOuts deepW),
            named "shallow wallet transactions" (cTxs shallowW),
            named "shallow wallet unspent outputs" (cOuts shallowW)
          ]
        deepBals <- chain.xPubBals (specOf deepW)
        shallowBals <- chain.xPubBals (specOf shallowW)
        let dbTxs w bals = List "" (\l -> length <$> chain.xPubTxs (specOf w) bals l)
            dbOuts w bals = List "" (\l -> length <$> chain.xPubUnspents (specOf w) bals l)
        run
          "4. Wallets as xpubs, database path (no cache; the web server does not use it)"
          [ named "deep wallet transactions" (dbTxs deepW deepBals),
            named "deep wallet unspent outputs" (dbOuts deepW deepBals),
            named "shallow wallet transactions" (dbTxs shallowW shallowBals),
            named "shallow wallet unspent outputs" (dbOuts shallowW shallowBals)
          ]
        -- 5: Blockchain.info, count 50: what the handlers of rawaddr and
        -- multiaddr call, over the database path for wallets
        let count = 50 :: Word32
            binfo as bals specs = List "" $ \l -> do
              let off = fromIntegral l.offset :: Int
                  size = fromIntegral (max 16 (min 1000 (off + fromIntegral count))) :: Word32
                  xb = HashMap.fromList [(s, bals) | s <- specs]
                  addrs = HashSet.fromList as
                  book = HashMap.fromList [(a, Nothing) | a <- as <> map (.balance.address) bals]
              txs <-
                runConduit $
                  getBinfoTxs chain size xb book (HashSet.fromList specs) addrs (HashSet.fromList (as <> map (.balance.address) bals)) BinfoFilterAll True False 0
                    .| (dropC off >> takeC (fromIntegral count) .| sinkList)
              return (length txs)
        run
          "5. Blockchain.info (rawaddr/multiaddr: getBinfoTxs, count 50, database path)"
          [ named "rawaddr A" (binfo [aA] [] []),
            named "rawaddr B" (binfo [aB] [] []),
            named "rawaddr deep wallet (xpub)" (binfo [] deepBals [specOf deepW]),
            named "rawaddr shallow wallet (xpub)" (binfo [] shallowBals [specOf shallowW]),
            named "multiaddr A + B" (binfo [aA, aB] [] [])
          ]
        -- 6: 1,000 unconfirmed transactions of the pool at A
        let pending =
              [ (fromIntegral (4000000000 + i :: Int), txHash (Tx 1 [TxIn nullOutPoint (encode (fromIntegral i :: Word32)) maxBound] [] [] 0))
              | i <- [1 .. 1000 :: Int]
              ]
            withPool = pooledRead db (poolWith aA pending)
        run
          "6. List 1 with 1,000 unconfirmed transactions of the pool at A (pool in memory)"
          [ named "A transactions, empty pool" (txsOf [aA]),
            List "A transactions, 1,000 in the pool" (\l -> length <$> withPool.getAddressesTxs [aA] l)
          ]
        putStrLn "\nend"
