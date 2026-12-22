-- | Load-test server for the web API.
--
-- Imports a synthetic regtest chain into a fresh database, then serves the
-- web API on it until killed, so that a load generator such as wrk can be
-- pointed at it. See @scripts/bench-web.sh@.
--
-- The chain is made up: its blocks have no work and its transactions no
-- signatures, so no node would take it, and the store, which follows a
-- node, cannot be given it as it runs. The server writes each block to
-- block files as a node writes them, with the writer of the tests
-- ("Haskoin.Store.Integration.BlockWriter": the store itself writes no
-- block file), and imports it with the places of its records, with the
-- import that the follower of a store runs
-- ('Haskoin.Store.Database.Rocks.Logic.importBlockAt'). It serves through a t'Store'
-- that it puts together from the parts that 'Haskoin.Store.withStore'
-- starts: the same database, the same reader of the node's block files,
-- member of the fleet and its events, with a node whose health is always
-- up. A request goes through the same web server and the same
-- readers as in a store that follows a node. The genesis block is not in
-- the files, and its raw block is not served.
--
-- > haskoin-store-bench PORT BLOCKS [REDIS_URL]
--
-- Fourteen other things are measured without a server, each by its own
-- command, @haskoin-store-bench NAME@, and its own module:
--
-- * @micro@: the pure functions that encode a response;
-- * @bootstrap@: the bootstrap of an empty database, step by step
--   ("Bootstrap");
-- * @import@: the import of full blocks ("Import");
-- * @catchup@: the import of a chain of heavy blocks from a node's files, as
--   the follower takes them in ("Catchup");
-- * @merge@: what the merge records of those blocks cost the readers of the
--   database ("Merge");
-- * @admission@: how the limit on long requests behaves under load
--   ("Admission");
-- * @rawblock@: a raw block from the node's block files ("RawBlock");
-- * @pool-reads@: what the shared mempool costs to fill, to move over a block
--   and to read ("PoolReads");
-- * @pool-block@: how long a store's shared mempool takes to be in step with
--   its node again after each block, against a real node ("PoolBlock");
-- * @offsets@: what a request with an offset costs ("Offsets");
-- * @xpub-depth@: what a wallet costs as its chain grows ("XPubDepth");
-- * @xpub-load@: a store driven with requests for many wallets, most of which
--   its cache does not have, in four phases that end in an overload; it
--   drives itself ("XPubLoad");
-- * @xpub-big@: one wallet with a long chain of used addresses ("XPubBig");
-- * @wallet-join@: the join of the addresses of a wallet over HTTP, on a chain
--   of 3.9 million transactions, with the work of Valkey of each request
--   ("WalletJoin").
--
-- Set @BENCH_LOG=1@ to print the log of the store.
--
-- Every block holds a coinbase and ten transactions. The coinbase and one
-- output of each transaction pay the "hot" address, so it gains eleven
-- transactions per block. Nine outputs per block go to the first 100
-- external and change addresses of the benchmark xpub, in turn. Both are
-- printed once the chain is synced. With 400 blocks or more, the last one
-- also holds 3,000 transactions that spend outputs of the hot address.
--
-- While it serves, the server reads commands from its standard input, each
-- of which mines blocks on its chain and imports them, as the store
-- imports what its node announces, to measure how the store keeps up
-- with what comes after the xpub is cached:
--
-- * @idle N@: N blocks with nothing but their coinbase, which touch no
--   address of the xpub;
-- * @pay@: a block as those of the chain, which pays nine addresses of the
--   xpub;
-- * @addr M I@: a block that pays the address of index I of chain M of the
--   xpub, once: one past the gap is not seen until a payment within the gap
--   brings it in.
--
-- It prints @mined H@ with the height of the last block once it has
-- imported them.
module Main (main) where

import Admission (admissionBench)
import BenchStore (benchStore, mine, quiet, scriptOf, storeConfig, webConfig)
import Bootstrap (bootstrapBench)
import Catchup (catchupBench)
import Control.Concurrent.Async (withAsync)
import Control.DeepSeq (NFData, force)
import Control.Exception (bracket, evaluate)
import Control.Monad (unless)
import Data.Aeson (toEncoding)
import Data.Aeson.Encoding (encodingToLazyByteString)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode, encode, putBE, runPut)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Streaming.Network (bindPortTCP)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Vector qualified as V
import Data.Word (Word32)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin
import Haskoin.Store
import Haskoin.Store.Common (childKey)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..), withLogger)
import Import (importBench)
import Merge (mergeBench)
import Network.Socket (close)
import Offsets (offsetsBench)
import PoolBlock (poolBlockBench)
import PoolReads (poolReadsBench)
import RawBlock (rawBlockBench)
import System.Environment (getArgs, lookupEnv)
import System.FilePath ((</>))
import System.IO (hFlush, isEOF, stdout)
import WalletJoin (walletJoinBench)
import XPubBig (xpubBigBench)
import XPubDepth (xpubDepthBench)
import XPubLoad (xpubLoadBench)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["micro"] -> micro
    "import" : more -> importBench more
    "catchup" : more -> catchupBench more
    "bootstrap" : more -> bootstrapBench more
    "merge" : more -> mergeBench more
    "admission" : more -> admissionBench more
    "rawblock" : more -> rawBlockBench more
    "xpub-load" : more -> xpubLoadBench more
    "xpub-depth" : more -> xpubDepthBench more
    "xpub-big" : more -> xpubBigBench more
    "wallet-join" : more -> walletJoinBench more
    "offsets" : more -> offsetsBench more
    "pool-reads" : more -> poolReadsBench more
    "pool-block" : more -> poolBlockBench more
    _ -> server args

server :: [String] -> IO ()
server args = do
  let (port, nblocks, redis) = case args of
        [p, n] -> (read p, read n, Nothing)
        [p, n, r] -> (read p, read n, Just r)
        _ -> error "usage: haskoin-store-bench PORT BLOCKS [REDIS_URL]"
  withSystemTempDirectory "haskoin-store-bench-" $ \dir -> do
    let net = bchRegTest
        blocks = chain net nblocks
    logged <- maybe False (`notElem` ["", "0"]) <$> lookupEnv "BENCH_LOG"
    -- MAX_REQUESTS: the ceiling of the limit on the long requests answered
    -- at once, whose other inputs are the store's; no limit by default
    capped <- maybe 0 read <$> lookupEnv "MAX_REQUESTS"
    -- BLOCK_CACHE_MB: RocksDB's block cache, for a store whose reads go to
    -- the disk; 1024 MB otherwise
    cache <- maybe 1024 read <$> lookupEnv "BLOCK_CACHE_MB"
    let withLog f = if logged then withLogger LevelDebug f else f quiet
    withLog $ \logger ->
      benchStore (dir </> "blocks") (storeConfig net (dir </> "db") redis logger cache) $ \store add -> do
        mapM_ add blocks
        T.putStrLn $ "hot address: " <> addrText net hotAddr
        T.putStrLn $ "xpub: " <> xPubExport net benchXPub
        T.putStrLn $ "xpub address: " <> addrText net (xpubAddr 0 0)
        bh <- Q.getBestBlock store.db
        T.putStrLn $ "best block: " <> maybe "" blockHashToHex bh
        putStrLn $ "serving on port " <> show port
        hFlush stdout
        let limits = defaultWebLimits {maxRequests = capped}
            config :: WebConfig 'BchRegTest
            config = (webConfig store port) {limits = limits, logger = if logged then logger else quiet}
        -- with BENCH_LOG=1 the web server logs each request too
        withAsync (commands blocks add) $ \_ ->
          bracket (bindPortTCP port "127.0.0.1") close $
            runWebSocket config

-- | Mine the blocks that the commands on the standard input ask for, on top
-- of the chain and of those mined before, and import them.
commands :: [Block n] -> (Block n -> IO ()) -> IO ()
commands blocks add = newIORef [] >>= loop
  where
    loop mined =
      isEOF >>= \case
        True -> return ()
        False -> do
          ws <- words <$> getLine
          more <- readIORef mined
          let tip = last (blocks <> more)
              h0 = length blocks + length more
              new = case ws of
                ["idle", n] -> grow tip (h0 + 1) [const [] | _ <- [1 .. read n :: Int]]
                ["pay"] -> grow tip (h0 + 1) [\h -> spends h (txHash (coinbase (h - 1)))]
                ["addr", m, i] -> grow tip (h0 + 1) [\h -> [toAddr (read m) (read i) (txHash (coinbase (h - 1)))]]
                _ -> []
          unless (null new) $ do
            modifyIORef' mined (<> new)
            mapM_ add new
            putStrLn ("mined " <> show (h0 + length new))
            hFlush stdout
          loop mined
    grow _ _ [] = []
    grow parent h (f : fs) =
      let b = mine parent.header (coinbase h : f h)
       in b : grow b (h + 1) fs
    toAddr m i cb =
      Tx
        1
        [TxIn (OutPoint cb 0) "" finalSequence]
        [TxOut (Satoshi 400000000) (scriptOf (xpubAddr m i)), TxOut (Satoshi 4500000000) hotScript]
        []
        (LockTime 0)

-- | The text of an address on the network given, which only names the type.
addrText :: (KnownNetwork n) => Network n -> Address n -> T.Text
addrText _ = addrToText

---------------------
-- Synthetic chain --
---------------------

benchXPub :: XPubKey
benchXPub = deriveXPubKey (either error id (makeXPrvKey "haskoin-store benchmark seed"))

xpubAddr :: Word32 -> Word32 -> Address n
xpubAddr m i = maybe (error "No child key") xPubAddr (childKey benchXPub m >>= (`childKey` i))

hotAddr :: Address n
hotAddr = pubKeyAddr (derivePublicKey (wrapSecKey True key))
  where
    key = fromMaybe (error "key") (secKey (B.replicate 32 0x42))

-- | Blocks at heights 1 to n on top of the regtest genesis. The last block
-- of a chain of 400 blocks or more also spends 3,000 outputs that earlier
-- blocks paid to the hot address, one transaction each, so that there is a
-- large block to answer about.
chain :: Network n -> Int -> [Block n]
chain net n = go 1 net.genesisHeader
  where
    hot = hotScript
    -- the transactions of the block at a height, after its coinbase
    regular h
      | h <= 1 = []
      | otherwise = spends h (txHash (coinbase (h - 1)))
    go h parent
      | h > n = []
      | otherwise =
          let extra = if h == n && n >= 400 then wide else []
              block = mine parent (coinbase h : regular h <> extra)
           in block : go (h + 1) block.header
    -- the outputs to the hot address of the transactions of blocks 2 to
    -- 335, nine a block, each spent by a transaction of its own
    wide =
      [ Tx 1 [TxIn (OutPoint (txHash t) 1) "" finalSequence] [TxOut (Satoshi 98990000) hot] [] (LockTime 0)
      | h <- [2 .. 335],
        t <- drop 1 (regular h)
      ]

-- | The script of the hot address.
hotScript :: ByteString
hotScript = scriptOf hotAddr

-- | The coinbase of the block at a height: it pays the hot address.
coinbase :: Int -> Tx n
coinbase h =
  Tx
    1
    [TxIn nullOutPoint (runPut (putBE (fromIntegral h :: Word32))) finalSequence]
    [TxOut (Satoshi 5000000000) hotScript]
    []
    (LockTime 0)

-- | The transactions of a block at a height but its coinbase, spending a
-- coinbase: one that splits it in nine, and nine that each pay an address of
-- the xpub, in turn, and the hot address.
spends :: Int -> TxHash -> [Tx n]
spends h cb =
  let nine = replicate 9 (TxOut (Satoshi 500000000) hotScript)
      t1 = Tx 1 [TxIn (OutPoint cb 0) "" finalSequence] nine [] (LockTime 0)
      tk k =
        let j = fromIntegral (h * 9 + k) :: Word32
            a = xpubAddr (j `mod` 2) ((j `div` 2) `mod` 50)
         in Tx
              1
              [TxIn (OutPoint (txHash t1) (fromIntegral k)) "" finalSequence]
              [TxOut (Satoshi 400000000) (scriptOf a), TxOut (Satoshi 99000000) hotScript]
              []
              (LockTime 0)
   in t1 : map tk [0 .. 8]

-----------------------
-- Microbenchmarks --
-----------------------

-- | Time per call of the pure functions on the encoding path of a response.
-- Each call gets one of 64 different inputs, so that GHC cannot share the
-- result between calls.
micro :: IO ()
micro = do
  let net = bchRegTest
      blocks = chain net 66
      txs = V.fromList [b.txs !! 2 | b <- drop 2 blocks]
      addrs = V.generate 64 (xpubAddr 0 . fromIntegral) :: V.Vector (Address 'BchRegTest)
      -- the same addresses on a network whose text is Base58
      legacy = V.generate 64 (xpubAddr 0 . fromIntegral) :: V.Vector (Address 'Btc)
      hot = hotScript
      txdata tx =
        TxData
          { block = BlockRef 3 2,
            tx = tx,
            prevs = IntMap.fromList [(0, Prev hot (Satoshi 500000000))],
            deleted = False,
            rbf = False,
            timestamp = 1700000000,
            spenders = IntMap.fromList [(0, Spender (txHash tx) 0)]
          }
      tds = V.map txdata txs
      tdbytes = V.map encode tds
      ts = V.map toTransaction tds
      pick :: V.Vector a -> Int -> a
      pick v i = v V.! (i `mod` 64)
  _ <- evaluate (force (tds, tdbytes, ts, addrs, legacy))
  bench "addrToText cashaddr" (addrToText . pick addrs)
  bench "addrToText base58" (addrToText . pick legacy)
  bench "Address JSON (cashaddr)" (encodingToLazyByteString . toEncoding . pick addrs)
  bench "txHash" (txHash . pick txs)
  bench "TxData decode" (\i -> either error id (decode (pick tdbytes i)) :: TxData 'BchRegTest)
  bench "toTransaction" (toTransaction . pick tds)
  bench "Transaction JSON" (encodingToLazyByteString . toEncoding . pick ts)
  bench "TxHash JSON" (encodingToLazyByteString . toEncoding . txHash . pick txs)
  bench "BlockRef JSON" (\i -> encodingToLazyByteString (toEncoding (BlockRef (fromIntegral i) 1)))
  bench "StoreOutput JSON" (encodingToLazyByteString . toEncoding . firstOf . (.outputs) . pick ts)
  bench "StoreInput JSON" (encodingToLazyByteString . toEncoding . firstOf . (.inputs) . pick ts)
  where
    n = 200000
    firstOf = fromMaybe (error "empty") . listToMaybe
    bench :: (NFData a) => String -> (Int -> a) -> IO ()
    bench name f = do
      _ <- evaluate (force (f 0))
      t0 <- getMonotonicTimeNSec
      let go i
            | i >= n = return ()
            | otherwise = evaluate (force (f i)) >> go (i + 1)
      go 0
      t1 <- getMonotonicTimeNSec
      putStrLn $ name <> ": " <> show (fromIntegral (t1 - t0) / fromIntegral n / 1000 :: Double) <> " us"
