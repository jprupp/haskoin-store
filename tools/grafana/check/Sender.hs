{-# LANGUAGE OverloadedRecordDot #-}

-- A known load, sent to StatsD as a store sends it, for check.py to hold
-- the dashboard's figures to:
--
--   Sender PORT SECONDS PREFIX SAMPLES AGGREGATES
--
-- PREFIX, SAMPLES and AGGREGATES are statsdPrefix, statsdSamples and
-- statsdAggregates of app/Main.hs, which run.sh reads there: the
-- StatConfig is the store's. The metrics of the web server and of the
-- database reads are made by the store's own code (createMetrics,
-- createDataMetrics), with its names and sampling rates, and those of the
-- garbage collector are this program's own, sent by the store's
-- runtimeMetrics. The rest the store makes in code that it does not
-- export: they are made here with the names and rates of the store
-- (Haskoin.Store.BlockStore.Import, Fleet.Member, Web, Database.Stalls).
-- A change of the load here is a change of EXPECTED in check.py.
import Control.Concurrent (forkIO, threadDelay)
import Control.Monad (forM, forM_, void, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import GHC.Clock (getMonotonicTime)
import Haskoin.Store.Database.Reader (DataMetrics (..), createDataMetrics)
import Haskoin.Store.Log (LogLevel (LevelInfo), withLogger)
import Haskoin.Store.Runtime (runtimeMetrics)
import Haskoin.Store.Web.State (WebMetrics (..), createMetrics)
import System.Environment (getArgs)
import System.Mem (performMajorGC)
import System.Metrics.StatsD

-- | Ticks a second. A figure sent @every n@ is sent n times a second: n
-- divides it.
ticks :: Int
ticks = 100

main :: IO ()
main = do
  [port, duration, prefix, samples, aggregates] <- getArgs
  let seconds = read duration :: Int
  withLogger LevelInfo $ \logger ->
    withStats
      defStatConfig
        { statsdServer = "127.0.0.1",
          statsdPort = read port,
          namespace = prefix <> ".btc",
          reportSamples = read samples,
          reportStats = read aggregates
        }
      $ \s -> do
        web <- createMetrics s
        db <- createDataMetrics s
        void (forkIO (runtimeMetrics logger s))
        -- Haskoin.Store.BlockStore.Import: every sample sent
        blockTimings <-
          forM
            [ ("block", 900),
              ("block_prepare", 100),
              ("block_prefetch", 300),
              ("block_read_unspents", 250),
              ("block_apply", 200),
              ("block_write", 250)
            ]
            $ \(k, v) -> (,) v <$> newStatTiming s ("store." <> k) 1
        -- Haskoin.Store.Mirror.Run: the keeper's, every sample sent
        poolTimings <-
          forM [("block_pool", 4000), ("block_tip", 1500)] $ \(k, v) ->
            (,) v <$> newStatTiming s ("store." <> k) 1
        storeGauges <-
          forM
            [ ("last_block_ms", 900),
              ("last_block_prepare_ms", 100),
              ("last_block_prefetch_ms", 300),
              ("last_block_apply_ms", 200),
              ("last_block_write_ms", 250),
              ("last_block_pool_ms", 4000),
              ("last_block_tip_ms", 1500)
            ]
            $ \(k, v) -> (,) v <$> newStatGauge s ("store." <> k) 0
        height <- newStatGauge s "store.blocks" 0
        -- Haskoin.Store.Fleet.Member: counters and the timing one in ten
        let cache k = newStatCounter s ("fleet.cache." <> k) 10
        hits <- cache "hits"
        misses <- cache "misses"
        others <- mapM cache ["builds", "abandoned", "evictions", "emptied"]
        build <- newStatTiming s "fleet.cache.build" 10
        cacheGauges <-
          forM [("xpubs", 1000), ("addresses", 50000)] $ \(k, v) ->
            (,) v <$> newStatGauge s ("fleet.cache." <> k) 0
        -- Haskoin.Store.Web, createCapStats: every sample sent
        routes <- forM ["xpub_balances", "blockchain_multiaddr"] $ \r -> do
          let key k = "web.cap." <> r <> "." <> k
          (,,,)
            <$> newStatCounter s (key "refused") 1
            <*> newStatTiming s (key "waited") 1
            <*> newStatTiming s (key "held") 1
            <*> newStatGauge s (key "running") 0
        -- Haskoin.Store.Database.Stalls
        compaction <- newStatGauge s "db.pending_compaction_bytes" 0
        delayed <- newStatGauge s "db.write_delayed" 0
        -- the gauges that the store moves up and down
        incrementGauge web.events 3
        incrementGauge db.dataIters 7
        readings <- newIORef (0 :: Int)
        sojourns <- newIORef (0 :: Int)
        start <- getMonotonicTime
        forM_ [0 .. seconds * ticks - 1] $ \tick -> do
          let second = tick `div` ticks
              within = tick `mod` ticks
              every n = within `mod` (ticks `div` n) == 0
          -- web.address_balance: a hundred a second, sampled one in ten
          -- by the store. The timings come ten alike in a row, so that
          -- those sent go 1, 2, ... 100 ms, again and again: an interval
          -- of Telegraf has each of them once, counted ten times
          n <- next readings
          addTiming web.addressBalance ((n `div` 10) `mod` 100 + 1)
          -- five a second of 50 ms of a few other kinds
          when (every 5) . forM_ [web.xpubBalance, web.tx, web.block, web.mempool] $ \t ->
            addTiming t 50
          when (every 2) (incrementCounter web.serverErrors 1)
          when (every 4) (incrementCounter web.clientErrors 1)
          when (every 1) (incrementCounter web.reruns 1)
          when (every 4) (incrementCounter web.refused 1)
          -- web.cap.sojourn: ten a second, every one sent, going 1 to 100
          when (every 10) $ do
            k <- next sojourns
            addTiming web.capSojourn (k `mod` 100 + 1)
          when (every 1) . mapM_ (`incrementCounter` 1) $
            [web.refusedFull, web.refusedWaited, web.refusedCodel]
          forM_ routes $ \(refused, waited, held, _) -> do
            when (every 10) (addTiming waited 5 >> addTiming held 30)
            when (every 1) (incrementCounter refused 1)
          -- three items of each kind a tick, read from the database
          mapM_
            (`incrementCounter` 3)
            [ db.dataBestCount,
              db.dataBlockCount,
              db.dataTxCount,
              db.dataBalanceCount,
              db.dataUnspentCount
            ]
          -- twenty hits and five misses a second: four in five are hits
          when (every 20) (incrementCounter hits 1)
          when (every 5) (incrementCounter misses 1)
          when (every 2) (mapM_ (`incrementCounter` 1) others)
          when (every 10) (addTiming build 20)
          -- a collection of the whole heap every ten seconds: this
          -- program's heap is too small to need one, and rts.major_gcs
          -- and rts.live_bytes would say nothing
          when (within == 0 && second `mod` 10 == 5) performMajorGC
          -- a block every two seconds
          when (within == 0 && even second) $
            forM_ (blockTimings <> poolTimings) (\(v, t) -> addTiming t v)
          -- the gauges, once a second
          when (within == 0) $ do
            setGauge height (978000 + second `div` 60)
            forM_ storeGauges (uncurry (flip setGauge))
            forM_ cacheGauges (uncurry (flip setGauge))
            forM_ routes $ \(_, _, _, running) -> setGauge running 2
            setGauge web.capLimit 48
            setGauge web.running 5
            setGauge web.waiting 2
            setGauge web.capDelay 2000
            setGauge web.capLateness 3000
            setGauge web.capUsed 150
            setGauge web.capRoundTrip 40000
            setGauge web.capOverloaded (if even (second `div` 30) then 0 else 1)
            setGauge compaction 1000000000
            setGauge delayed 0
            -- an iterator opened and closed: back to seven
            incrementGauge db.dataIters 1
            decrementGauge db.dataIters 1
          -- each tick at its own time, so that a slow one slows no rate
          now <- getMonotonicTime
          let due = start + fromIntegral (tick + 1) / fromIntegral ticks
          when (due > now) (threadDelay (round ((due - now) * 1000000)))
  where
    next :: IORef Int -> IO Int
    next r = atomicModifyIORef' r (\n -> (n + 1, n))
