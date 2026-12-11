-- | What one page of the history or of the unspent outputs of a cached
-- extended public key costs Redis, for keys of many used addresses.
--
-- > haskoin-store-bench xpub-page [ROUNDS [SIZES]]
--
-- A request for a page of an xpub that the fleet's cache has
-- (@docs\/xpub-indexing.md@) asks Redis twice: first what the page needs
-- of the entry of the key, then the page itself. This writes an entry of
-- each size into a Valkey of the tests, in a container of Podman, with the
-- decisions that write the cache ("Haskoin.Store.Fleet.XPub.Decide"), and
-- reads pages from it as a request does ("Haskoin.Store.Fleet.XPub"):
-- a page of 100 transactions and one of 100 unspent outputs, each at
-- offset 0 and at the deepest offset that still has a whole page.
--
-- A key of SIZE used addresses (100, 1,000 and 5,000 by default) has two
-- thirds of them in its receiving chain and the rest in its change chain,
-- each with two transactions and one unspent output, and the gap and the
-- lookahead of a store with the default settings after them. Each is read
-- twice: quiet, with nothing in the pool, and with one transaction in the
-- pool that pays one of its addresses, which has the reads look at what
-- the pool keeps for each address.
--
-- For each read it prints the median time of ROUNDS (20) as the store
-- sees it, the bytes that Redis sent for one page, and what Redis ran for
-- one page, from @INFO commandstats@ (the commands that a script runs are
-- counted there too, and its microseconds include theirs). The full read
-- of the balances, which @\/xpub\/:xpub@ and @\/xpub\/:xpub\/balances@ need,
-- is timed alone too.
module XPubPage (xpubPageBench) where

import Control.Monad (forM, forM_, unless, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Default (def)
import Data.List (sort, sortOn)
import Data.Maybe (mapMaybe)
import Data.Serialize (encode)
import Data.Word (Word32)
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin (Address (..), addressHash, deriveXPubKey, makeXPrvKey)
import Haskoin.Store.Common (Limits (..))
import Haskoin.Store.Data (Balance (..), BlockRef (..), DeriveType (..), XPubSpec (..))
import Haskoin.Store.Database.Query.Pooled (From (..))
import Haskoin.Store.Fleet.Atomic.Redis (insist, transact)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Types (Lease (..), PoolEntry (..), PoolTx (..))
import Haskoin.Store.Fleet.Redis (Cleared, FleetKeys (..), fleetKeys, fleetTip, newCleared, newPin, poolPut)
import Haskoin.Store.Fleet.XPub
  ( Cached (..),
    Outline (..),
    cachedEntry,
    cachedOutline,
    cachedTxs,
    cachedUnspents,
    score,
    xpubId,
  )
import Haskoin.Store.Fleet.XPub.Decide qualified as X
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import Haskoin.Store.Startup (redisConnectInfo)
import Test.Podman (withContainer)
import Text.Printf (printf)

xpubPageBench :: [String] -> IO ()
xpubPageBench args = do
  let (rounds, sizes) = case map read args of
        [] -> (20, [100, 1000, 5000])
        [r] -> (r, [100, 1000, 5000])
        r : ss -> (r, ss)
  withContainer redisContainer $ \p -> do
    conn <- R.checkedConnect (either error id (redisConnectInfo (redisURL p)))
    cleared <- newCleared
    forM_ sizes $ \n -> do
      let keys = fleetKeys (C.pack ("bench" <> show n <> ":")) 32
          wallet = walletOf n
      built wallet conn keys
      printf "A key of %d used addresses, %d in the entry with the gap and the lookahead\n" n (entrySize wallet)
      memory conn keys wallet
      measured conn keys cleared rounds wallet "quiet"
      paidInPool wallet conn keys
      measured conn keys cleared rounds wallet "with a payment in the pool"
      putStrLn ""

-- | Say what the entry of a key holds in Redis, for each address of the
-- entry: its hash of addresses, its set of the same addresses, its lists
-- and what it keeps for its outputs, and the set of the entries that have
-- an address (@fx:of:@), from @MEMORY USAGE@ of each key.
memory :: R.Connection -> FleetKeys -> Wallet -> IO ()
memory conn keys w = do
  let e = keys.prefix <> "fx:e:" <> xpubId w.spec <> ":"
      usage k =
        R.runRedis conn (R.sendRequest ["MEMORY", "USAGE", k]) >>= \case
          Right (Just n) -> return (n :: Integer)
          Right Nothing -> return 0
          Left (r :: R.Reply) -> fail ("Redis error: " <> show r)
      per n = fromIntegral n / fromIntegral (entrySize w) :: Double
  parts <- forM ["addrs", "aset", "txs", "outs", "oval", "meta"] $ \k -> (k,) <$> usage (e <> k)
  watcher <- usage (keys.prefix <> "fx:of:" <> encode (addressAt 0 0))
  printf "  memory for each address of the entry, in bytes:"
  forM_ parts $ \(k, n) -> printf " %s %.0f," (C.unpack k) (per n)
  printf " and its set of entries (fx:of:) %d\n" watcher

-- | A key of the benchmark: how many used addresses it has in each of its
-- two chains, and what a store reads it with.
data Wallet = Wallet {spec :: !XPubSpec, used :: !(Int, Int)}

walletOf :: Int -> Wallet
walletOf n =
  Wallet
    { spec = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 7))), deriv = DeriveNormal},
      used = (n - n `div` 3, n `div` 3)
    }

-- | The gap and the initial gap of a store with the default settings.
gap, initGap :: Word32
gap = 32
initGap = 20

-- | The fleet tip of the benchmark.
tip :: ByteString
tip = "the tip of the benchmark"

-- | How many addresses the entry of a key has in each chain: the used
-- ones, the gap, and a lookahead of a gap.
held :: Wallet -> (Int, Int)
held w = (fst w.used + 2 * fromIntegral gap, snd w.used + 2 * fromIntegral gap)

entrySize :: Wallet -> Int
entrySize w = let (a, b) = held w in a + b

-- | An address of the benchmark, by its chain and its number there.
addressAt :: Word32 -> Word32 -> Address
addressAt m n = PubKeyAddress (addressHash (encode (m, n)))

-- | A score of the chain's layer, by a place in a block.
at :: Word32 -> Word32 -> Integer
at h p = fromIntegral (score BlockRef {height = h, position = p})

-- | Write the entry of a key, as the indexer writes it: its addresses in
-- order, a few thousand rows at a time.
built :: Wallet -> R.Connection -> FleetKeys -> IO ()
built w conn keys = do
  void (R.runRedis conn (R.set keys.tip tip))
  let (u0, u1) = w.used
      (h0, h1) = held w
      one m n usedHere =
        let a = addressAt m n
            i = m * 1000000 + n
            v = 1000 + fromIntegral n
         in X.Addition
              { address = encode a,
                path = B.singleton (fromIntegral m) <> encode n,
                balance = if usedHere then encode (balanceOf a v) else "",
                txs = concat [[(encode (txid i 0), place i 1), (encode (txid i 1), place i 2)] | usedHere],
                outs = [(encode (txid i 1) <> encode (0 :: Word32), place i 2, C.pack (show v), "script") | usedHere]
              }
      balanceOf a v = Balance {address = a, confirmed = v, unconfirmed = 0, utxo = 1, txs = 2, received = 2 * v}
      place i k = fromInteger (at (100 + i) k)
      txid :: Word32 -> Word32 -> ByteString
      txid i k = B.replicate 24 0 <> encode i <> encode k
      additions =
        [one 0 (fromIntegral n) (n < u0) | n <- [0 .. h0 - 1]]
          <> [one 1 (fromIntegral n) (n < u1) | n <- [0 .. h1 - 1]]
      go _ [] = return ()
      go (n0, n1) as = do
        let (now, later) = splitAt 2000 as
            count m = toInteger (length [() | a <- now, B.take 1 a.path == B.singleton m])
        ok <- transact conn 5 (X.build (X.cacheKeys keys.prefix) tip (xpubId w.spec) (n0, n1) 1 (2 ^ (62 :: Int)) (X.changeStamp (fromIntegral (n0 + n1))) now)
        unless (ok == Just X.StepAdded) (fail ("The build was not written: " <> show ok))
        go (n0 + count 0, n1 + count 1) later
  go (0, 0) additions

-- | A transaction in the pool that pays the first address of the key.
paidInPool :: Wallet -> R.Connection -> FleetKeys -> IO ()
paidInPool _ conn keys = do
  let a = encode (addressAt 0 0)
      t = B.replicate 32 9
      paid = PoolPays a (t <> encode (0 :: Word32)) 5000 "script"
      tx = PoolTx {txid = t, time = 1000, inputs = [], body = "body", entries = [PoolTouches a, paid]}
  -- every write of the pool names the keeper's tenure
  keeping <-
    insist conn (D.hold (D.poolKeys keys.prefix) "bench" Nothing "bench" 3600000 Nothing keys.size Nothing) >>= \case
      TakenAnew tenure -> return tenure
      other -> fail ("The keeping was not taken: " <> show other)
  kept <- fleetTip conn keys >>= \planned -> poolPut conn keys 32 keeping planned [tx]
  unless kept (fail "The payment was not put: the bench does not keep")

-- | Time and count the reads of pages of a key.
measured :: R.Connection -> FleetKeys -> Cleared -> Int -> Wallet -> String -> IO ()
measured conn keys cleared rounds w state = do
  let (u0, u1) = w.used
      txCount = 2 * (u0 + u1)
      outCount = u0 + u1
      -- each a request of its own, which reads one state of the pool
      entry = newPin tip >>= \pin -> cachedEntry conn keys cleared pin initGap gap True w.spec >>= hit
      -- what a page reads first
      outline pin = cachedOutline conn keys cleared pin initGap gap True w.spec >>= hit
      page o = def {offset = fromIntegral o, limit = 100} :: Limits
      txsAt o = do
        pin <- newPin tip
        e <- outline pin
        void (cachedTxs conn keys cleared pin w.spec e.sizes Top (page o) >>= hit)
      outsAt o = do
        pin <- newPin tip
        e <- outline pin
        void (cachedUnspents conn keys cleared pin w.spec e.sizes Top (page o) >>= hit)
  printf "  %s:\n" state
  printf "    %-40s %11s %10s  %s\n" ("read" :: String) ("median" :: String) ("bytes" :: String) ("ran" :: String)
  timed conn rounds "the balances alone" (void entry)
  timed conn rounds "what a page reads first, alone" (newPin tip >>= void . outline)
  timed conn rounds "transactions, offset 0" (txsAt (0 :: Int))
  timed conn rounds ("transactions, offset " <> show (txCount - 100)) (txsAt (txCount - 100))
  timed conn rounds "unspent outputs, offset 0" (outsAt (0 :: Int))
  timed conn rounds ("unspent outputs, offset " <> show (outCount - 100)) (outsAt (outCount - 100))

hit :: Cached a -> IO a
hit = \case
  Hit a -> return a
  other -> fail ("The cache did not answer: " <> show (() <$ other))

-- | Run a read so many times, after Redis forgot its counts, and print the
-- median time, the bytes that Redis sent for each, and the commands that
-- it ran for each, with their microseconds.
timed :: R.Connection -> Int -> String -> IO () -> IO ()
timed conn rounds name action = do
  action
  void (R.runRedis conn R.configResetstat)
  times <- forM [1 .. rounds] $ \_ -> do
    t0 <- getMonotonicTimeNSec
    action
    t1 <- getMonotonicTimeNSec
    return (t1 - t0)
  Right stats <- R.runRedis conn (R.infoSection "stats")
  Right commands <- R.runRedis conn (R.infoSection "commandstats")
  -- the reply of the reset, five bytes, is counted; that of the first
  -- INFO is counted only after its own figures
  let sent = maybe 0 (subtract 5) (field "total_net_output_bytes" stats) :: Integer
      ran =
        [ (name', calls, usec)
        | line <- C.lines commands,
          Just rest <- [B.stripPrefix "cmdstat_" line],
          let (name', figures) = C.break (== ':') rest,
          not ("config" `B.isPrefixOf` name' || "info" `B.isPrefixOf` name'),
          Just calls <- [number "calls=" figures],
          Just usec <- [number "usec=" figures]
        ]
      per x = fromIntegral x / fromIntegral rounds :: Double
      shown =
        unwords
          [ C.unpack n <> " " <> showRound (per c) <> if n == "evalsha" then " (" <> showRound (per u) <> "us)" else ""
          | (n, c, u) <- sortOn (\(n, _, _) -> n /= "evalsha") ran
          ]
      median = sort times !! (rounds `div` 2)
  printf "    %-40s %8.0f us %10.0f  %s\n" name (fromIntegral median / 1000 :: Double) (per sent) shown
  where
    field f text = case mapMaybe (B.stripPrefix (f <> ":")) (C.lines text) of
      v : _ -> fst <$> C.readInteger (C.filter (/= '\r') v)
      [] -> Nothing
    number f figures = case B.breakSubstring f figures of
      (_, rest) | not (B.null rest) -> fst <$> C.readInteger (B.drop (B.length f) rest)
      _ -> Nothing :: Maybe Integer
    showRound x = if x == fromIntegral (round x :: Integer) then show (round x :: Integer) else printf "%.1f" x
