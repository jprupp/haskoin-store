-- | What the shared mempool of a fleet costs to fill and to read, laid out
-- as "Haskoin.Store.Fleet.Pool.Layout" says.
--
-- > haskoin-store-bench pool-reads [ROUNDS [BATCH]]
--
-- This fills a Valkey of the tests, in a container of Podman, with a pool
-- of 100,000 made-up transactions, with the writes of the keeper
-- ("Haskoin.Store.Fleet.Pool.Write"), in batches of
-- BATCH ('Haskoin.Store.Fleet.Pool.Write.batchSize'), each published. Each
-- transaction spends one to four outputs and pays one to four, at
-- addresses of which a quarter were seen before; one in ten also pays a
-- "hot" address, as an exchange's. Then a block confirms 4,000 of them, as
-- a move of the tip takes them out: written ahead of the readers,
-- published, and removed for good by the clean-up, at once rather than
-- three blocks later.
-- 3,000 more leave after it, so that the reads skip what died as they
-- would before a clean-up.
--
-- It prints the time of the import and of each part of the move, the
-- longest time that one write held Redis (from its slow log, which counts
-- the time of the command in Redis alone), and the median and the worst
-- time of ROUNDS (200) of each read, as a store sees them: the round trip
-- to Redis, the script, and the decoding and the fold in Haskell. The
-- reads are the summary of an ordinary address and of the hot one, the
-- newest 100 transactions of the hot address, and which addresses of a
-- wallet of 100 and of 10,000 the pool touches, as a read of a cached key
-- finds them: one intersection of two sets. Then 5,000 transactions move
-- tokens of one category (CashTokens) among 500 holders, and it times the
-- summary of the category, its holders, its newest 100 transactions, and
-- the tokens of one holder.
module PoolReads (poolReadsBench) where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM, forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Either (fromRight)
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin.Store.Fleet.Pool.Layout
import Haskoin.Store.Fleet.Pool.Types (PoolEntry (..), PoolTokenOut (..), PoolTx (..), Tenure (..))
import Haskoin.Store.Fleet.Pool.Write
  ( Change (..),
    Fence (..),
    Wrote (..),
    batchSize,
    cleanUp,
    noChange,
    write,
    writeAll,
  )
import Haskoin.Store.Fleet.Redis (fleetKeys, newPin, poolFolds, poolRead)
import Haskoin.Store.Integration.Secret (Secret (..), withSecret)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import Haskoin.Store.Startup (redisConnectInfo)
import System.Random (mkStdGen, uniformByteString, uniformR)
import Test.Podman (ContainerSpec (..), withContainer)
import Text.Printf (printf)

poolReadsBench :: [String] -> IO ()
poolReadsBench args = do
  let (rounds, size) = case map read args of
        [] -> (200, batchSize)
        [r] -> (r, batchSize)
        r : b : _ -> (r, b)
  -- the container of the tests may hold 256 MiB, and the pool takes more;
  -- within that limit the kernel takes the rest from swap, and kills the
  -- server when swap is full
  withSecret $ \secret -> withContainer (redisContainer secret) {memory = Just "2g"} $ \p -> do
    conn <- R.checkedConnect (either error id (redisConnectInfo (redisURL secret.password p)))
    let prefix = "bench:"
        n = poolNames prefix
        keys = fleetKeys prefix 32
        tenure = Tenure "keeper"
        (txs, ordinary) = made 100000
    -- the Valkey of the tests holds 128 MB of data at most; every command of a
    -- millisecond or more goes to the slow log, for the longest that one
    -- held Redis
    redis conn ["CONFIG", "SET", "maxmemory", "4gb"]
    redis conn ["CONFIG", "SET", "slowlog-log-slower-than", "1000"]
    redis conn ["CONFIG", "SET", "slowlog-max-len", "10000"]
    redis conn ["MSET", prefix <> "fleet:tenure", tenure.word, prefix <> "fleet:tip", "tip"]
    -- made before the clock starts
    _ <- evaluate (sum (map (B.length . record) txs) + sum (map B.length ordinary))
    redis conn ["CONFIG", "RESETSTAT"]
    before <- allocated
    start <- getMonotonicTimeNSec
    -- the batches that 'writeAll' would write, one at a time, to time each
    worst <- fmap maximum . forM (pieces size txs) $ \batch -> do
      a <- getMonotonicTimeNSec
      written =<< write conn n 32 tenure noChange {put = batch, at = AtTip (Just "tip")}
      b <- getMonotonicTimeNSec
      return (b - a)
    done <- getMonotonicTimeNSec
    after <- allocated
    server <- serverTime conn
    calls <- execCalls conn
    printf
      "Import of %d transactions in batches of %d: %.2f s, of which Redis ran %.2f s\n"
      (length txs)
      size
      (seconds start done)
      (sum (map snd server) / 1e6)
    forM_ server $ \(name, usec) -> printf "  %s: %.0f ms\n" (C.unpack name) (usec / 1000)
    printf
      "  a batch held Redis %.2f ms on average (its EXEC); the longest batch took %.1f ms from first to last command\n"
      (sum [u | (c, u) <- server, c == "exec"] / 1000 / fromIntegral (max 1 calls))
      (fromIntegral worst / 1e6 :: Double)
    forM_ ((-) <$> after <*> before) $ \bytes ->
      printf
        "  the import allocated %.1f GB, %.0f kB for each transaction\n"
        (fromIntegral bytes / 1e9 :: Double)
        (fromIntegral bytes / 1e3 / fromIntegral (length txs) :: Double)
    longest conn "import"
    -- a block that confirms 4,000: written ahead, published, and cleaned
    -- up once the floor passed it
    let (block, rest) = splitAt 4000 (everyOther txs)
    t0 <- getMonotonicTimeNSec
    ahead <- writeAll conn n 32 tenure noChange {confirm = map (.txid) block, publish = False}
    t1 <- getMonotonicTimeNSec
    v <- maybe (fail "The tenure was lost") (return . (.version)) ahead
    redis conn ["MSET", n.published, num v, n.floor, num v]
    t2 <- getMonotonicTimeNSec
    removed <- cleanUp conn n tenure
    t3 <- getMonotonicTimeNSec
    printf
      "A block of %d: written ahead in %.0f ms, published in %.1f ms, %d removed by the clean-up in %.0f ms\n"
      (length block)
      (seconds t0 t1 * 1000)
      (seconds t1 t2 * 1000)
      removed
      (seconds t2 t3 * 1000)
    longest conn "move"
    written =<< writeAll conn n 32 tenure noChange {confirm = map (.txid) (take 3000 rest)}
    R.runRedis conn (R.sendRequest ["INFO", "memory"]) >>= \case
      Right info -> printf "Redis memory: %s\n" (C.unpack (C.unwords (memory info)))
      Left (e :: R.Reply) -> fail ("Redis error: " <> show e)
    let read' what as = newPin "tip" >>= \pin -> poolRead conn keys 32 pin what as
        postings rows = map (fromRight (error "posting") . readAddressPosting 32) rows
        summary a = do
          rows <- read' "sums" ["a", "", a]
          evaluate (force (summarise (postings (drop 3 rows))))
    timed conn rounds "summary of an ordinary address" $ \i -> void (summary (ordinary !! (i `mod` length ordinary)))
    timed conn (max 10 (rounds `div` 10)) "summary of the hot address" $ \_ -> void (summary hot)
    -- the summary as a store reads it ('poolFolds'): folded by the first
    -- reader after a change, which keeps it, and read as kept by the others
    let keptSummary = newPin "tip" >>= \pin -> poolFolds conn keys 32 pin memoAbove "a" "s" summarise [hot]
    timed conn (max 10 (rounds `div` 10)) "summary of the hot address, folded and kept (after a change)" $ \_ -> do
      -- what a change of the address leaves: no fold kept for its version
      redis conn ["HDEL", n.memo, "sa" <> hot]
      void (evaluate . force =<< keptSummary)
    timed conn rounds "summary of the hot address, as kept" $ \_ -> void (evaluate . force =<< keptSummary)
    timed conn rounds "newest 100 of the hot address" $ \_ -> do
      rows <- read' "range" ["a", hot, "", "100"]
      void (evaluate (force (map (.time) (postings rows))))
    forM_ [100, 10000 :: Int] $ \count -> do
      let wallet = prefix <> "bench:wallet" <> C.pack (show count)
          others = [B.cons 0 (fst (uniformByteString 20 (mkStdGen i))) | i <- [1 .. count - 3]]
      redis conn ["DEL", wallet]
      forM_ (pieces 1000 (take 3 ordinary <> others)) $ \part ->
        redis conn ("SADD" : wallet : part)
      -- what a read of a cached key asks first (@xpub.lua@): which of its
      -- addresses the pool touches, one intersection with the set of the
      -- addresses of the entry; the postings of those are the reads above
      timed conn rounds (printf "addresses of a wallet of %d that the pool touches (3)" count) $ \_ -> do
        rows <- R.runRedis conn (R.sinter (wallet :| [n.addrs]))
        void (evaluate (force (either (error . show) length rows)))
    -- CashTokens: a category moved by 5,000 transactions among 500 holders
    written =<< writeAll conn n 32 tenure noChange {put = tokenTxs, at = AtTip (Just "tip")}
    let catPostings rows = map (fromRight (error "posting") . readCategoryPosting 32) rows
        holder0 = holderOf 0
    timed conn rounds "summary of the category of 5,000 transactions" $ \_ -> do
      rows <- read' "sums" ["c", "", category]
      void (evaluate (force (show (categoryTotals (catPostings (drop 3 rows))))))
    let keptCategory = newPin "tip" >>= \pin -> poolFolds conn keys 32 pin memoAbove "c" "c" categoryTotals [category]
    timed conn rounds "summary of that category, as kept" $ \_ -> void (evaluate . force . show =<< keptCategory)
    timed conn rounds "holders of that category (500)" $ \_ -> do
      rows <- read' "sums" ["c", "", category]
      void (evaluate (force (map fst (tokenTotals (.address) (catPostings (drop 3 rows))))))
    timed conn rounds "newest 100 of that category" $ \_ -> do
      rows <- read' "range" ["c", category, "", "100"]
      void (evaluate (force (map (.time) (catPostings rows))))
    timed conn rounds "tokens of one of its holders" $ \_ -> do
      rows <- read' "sums" ["a", "", holder0]
      void (evaluate (force (map fst (tokenTotals (Just . (.category)) (postings (drop 3 rows))))))
  where
    written = \case
      Just _ -> return ()
      Nothing -> fail "The tenure was lost"
    num = C.pack . show

-- | The bytes allocated so far, if the program runs with @+RTS -T@.
allocated :: IO (Maybe Word64)
allocated = do
  on <- getRTSStatsEnabled
  if on then Just . (.allocated_bytes) <$> getRTSStats else return Nothing

-- | How many times Redis ran EXEC since the last reset of its figures.
execCalls :: R.Connection -> IO Int
execCalls conn =
  R.runRedis conn (R.sendRequest ["INFO", "commandstats"]) >>= \case
    Left (e :: R.Reply) -> fail ("Redis error: " <> show e)
    Right info ->
      return . sum $
        [ maybe 0 fst (C.readInt (B.drop 6 rest))
        | line <- C.lines info,
          Just stat <- [B.stripPrefix "cmdstat_exec:" line],
          let (_, rest) = B.breakSubstring "calls=" stat,
          not (B.null rest)
        ]

-- | Say the longest time that one command held Redis since the last call,
-- from its slow log, which logs every command of a millisecond or more
-- ('Haskoin.Store.Fleet.Pool.Write.batchSize' is sized by it).
longest :: R.Connection -> String -> IO ()
longest conn what = do
  R.runRedis conn (R.sendRequest ["SLOWLOG", "GET", "-1"]) >>= \case
    Right (R.MultiBulk (Just entries)) -> do
      let durations =
            [ (d, name)
            | R.MultiBulk (Just (_ : _ : R.Integer d : R.MultiBulk (Just (R.Bulk (Just name) : _)) : _)) <- entries
            ]
      case reverse (sort durations) of
        (d, name) : _ ->
          printf
            "  the longest command of the %s: %s, %.1f ms\n"
            what
            (C.unpack name)
            (fromIntegral d / 1000 :: Double)
        [] -> printf "  no command logged for the %s\n" what
    Right other -> fail ("Unexpected slow log: " <> show other)
    Left (e :: R.Reply) -> fail ("Redis error: " <> show e)
  redis conn ["SLOWLOG", "RESET"]

-- | The category of tokens of the bench.
category :: ByteString
category = B.replicate 32 0xca

-- | The address of a holder of the tokens, by its number.
holderOf :: Int -> ByteString
holderOf i = B.cons 0 (C.pack (take 20 ("HOLDER-" <> show i <> replicate 20 '_')))

-- | Transactions that move tokens of the category: each makes an output of
-- 100 tokens for one of 500 holders, and every other one also uses up the
-- output that the one before made.
tokenTxs :: [PoolTx]
tokenTxs = [one i | i <- [0 .. 4999]]
  where
    txidOf i = B.replicate 28 0xee <> encode (fromIntegral i :: Word32)
    outOf i = txidOf i <> encode (0 :: Word32)
    script = B.replicate 25 0x76
    tokenOut i =
      PoolTokenOut
        { address = Just (holderOf (i `mod` 500)),
          output = outOf i,
          category,
          amount = 100,
          nft = False,
          coins = Just (1000, script)
        }
    one i =
      let t = txidOf i
          h = holderOf (i `mod` 500)
          uses = [(i - 1) | odd i]
       in PoolTx
            { txid = t,
              time = 1800000000 + fromIntegral i,
              inputs = map outOf uses,
              body = B.replicate 300 1,
              entries =
                [PoolTouches h, PoolPays h (outOf i) 1000 script, PoolMakes (tokenOut i)]
                  <> concat
                    [ [ PoolSpends (holderOf (u `mod` 500)) (outOf u) 1000,
                        PoolUses (tokenOut u) {coins = Nothing}
                      ]
                    | u <- uses
                    ]
            }

-- | The hot address.
hot :: ByteString
hot = B.cons 0 (C.pack "HOTADDRESS-EXCHANGE_")

-- | Made-up transactions, and some addresses that only they touch.
made :: Int -> ([PoolTx], [ByteString])
made total = go (mkStdGen 12345) (0 :: Int) 0 []
  where
    go g seen i acc
      | i == total = (reverse acc, map slot [0 .. 999])
      | otherwise =
          let (txid, g1) = uniformByteString 32 g
              (body, g2) = uniformByteString 400 g1
              (nin, g3) = uniformR (1, 4 :: Int) g2
              (ins, g4, seen1) = inputs g3 seen nin
              (nout, g5) = uniformR (1, 4 :: Int) g4
              (outs, g6, seen2) = addresses g5 seen1 nout
              (pick, g7) = uniformR (0, 9 :: Int) g6
              outs' = if pick == 0 then outs <> [(hot, 500000)] else outs
              entries =
                [PoolSpends a o v | (o, a, v) <- ins]
                  <> [ PoolPays a (txid <> encode (fromIntegral k :: Word32)) v script
                     | (k, (a, v)) <- zip [0 :: Int ..] outs'
                     ]
              tx =
                PoolTx
                  { txid,
                    time = 1700000000 + fromIntegral i,
                    inputs = [o | (o, _, _) <- ins],
                    body,
                    entries
                  }
           in go g7 seen2 (i + 1) (tx : acc)
    script = B.replicate 25 0x76
    inputs g seen k =
      let (as, g1, seen1) = addresses g seen k
          (os, g2) = outpoints g1 k
       in ([(o, a, v) | (o, (a, v)) <- zip os as], g2, seen1)
    outpoints g k = foldr (\_ (os, h) -> let (o, h') = uniformByteString 36 h in (o : os, h')) ([], g) [1 .. k]
    -- a quarter of the addresses were seen before, the others are new
    addresses g seen k = foldr one ([], g, seen) [1 .. k]
      where
        one _ (as, h, s) =
          let (old, h1) = uniformR (0, 3 :: Int) h
              (v, h2) = uniformR (1000, 1000000000 :: Word64) h1
              (j, h3) = uniformR (0, max 0 (s - 1)) h2
           in if old == 0 && s > 0
                then ((slot j, v) : as, h3, s)
                else ((slot s, v) : as, h3, s + 1)
    slot j = B.cons 0 (fst (uniformByteString 20 (mkStdGen (1000000 + j))))

everyOther :: [a] -> [a]
everyOther (x : _ : xs) = x : everyOther xs
everyOther xs = xs

-- | A command whose answer does not matter, unless it is an error.
redis :: R.Connection -> [ByteString] -> IO ()
redis conn args =
  R.runRedis conn (R.sendRequest args) >>= \case
    Left e -> fail ("Redis error: " <> show (e :: R.Reply))
    Right (_ :: R.Reply) -> return ()

-- | The median and the worst time of some rounds of a read.
timed :: R.Connection -> Int -> String -> (Int -> IO ()) -> IO ()
timed conn rounds name f = do
  redis conn ["CONFIG", "RESETSTAT"]
  times <- forM [0 .. rounds - 1] $ \i -> do
    a <- getMonotonicTimeNSec
    f i
    b <- getMonotonicTimeNSec
    return (b - a)
  let sorted = sort times
      ms t = fromIntegral t / 1e6 :: Double
  server <- serverTime conn
  printf
    "%s: median %.3f ms, worst %.3f ms; Redis %.3f ms a read\n"
    name
    (ms (sorted !! (rounds `div` 2)))
    (ms (last sorted))
    (sum (scripts server) / 1000 / fromIntegral rounds)
  forM_ server $ \(c, u) -> printf "  %s %.1f us a read\n" (C.unpack c) (u / fromIntegral rounds)
  where
    -- a script counts the commands that it runs, which are also counted
    -- alone; a read with no script is its commands
    scripts server = case [u | (c, u) <- server, c == "evalsha"] of
      [] -> map snd server
      us -> us

-- | The microseconds that Redis spent on each command since the last
-- reset of its figures, the commands that a script runs included in the
-- script's, which are also counted alone.
serverTime :: R.Connection -> IO [(ByteString, Double)]
serverTime conn =
  R.runRedis conn (R.sendRequest ["INFO", "commandstats"]) >>= \case
    Left (e :: R.Reply) -> fail ("Redis error: " <> show e)
    Right info ->
      return
        [ (name, read (C.unpack (C.takeWhile (/= ',') (B.drop 5 rest))))
        | line <- C.lines info,
          Just stat <- [B.stripPrefix "cmdstat_" line],
          let (name, fields) = C.break (== ':') stat,
          let (_, rest) = B.breakSubstring "usec=" fields,
          not (B.null rest)
        ]

memory :: ByteString -> [ByteString]
memory = map (C.filter (/= '\r')) . filter ("used_memory_human" `B.isPrefixOf`) . C.lines

seconds :: Word64 -> Word64 -> Double
seconds a b = fromIntegral (b - a) / 1e9

pieces :: Int -> [a] -> [[a]]
pieces _ [] = []
pieces k xs = let (a, b) = splitAt k xs in a : pieces k b
