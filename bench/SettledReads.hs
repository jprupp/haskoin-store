-- | What the reads of a request cost below the fold height, on a store
-- bootstrapped from a made-up chain (@docs\/settled-api.md@): the
-- searches of a block by time, transactions by their ids, balances and
-- unspent outputs of many addresses, and transactions by the short ids of
-- Blockchain.info.
--
-- > bootstrap-chain NODE 1500 200
-- > haskoin-store-bench settled-reads bootstrap NODE STORE 10
-- > bootstrap-chain fold-prepare STORE NODE
-- > haskoin-store-bench settled-reads measure STORE 5 +RTS -N4
--
-- @bootstrap@ builds the settled files and the database of a store from
-- the block files of NODE, in STORE, the end height so many blocks below
-- the best block (as @haskoin-store-bootstrap --margin@, with no node to
-- ask). @fold-prepare@ of @bootstrap-chain@ then imports the blocks above
-- the end height into the tip layer.
--
-- @measure@ prints, for each read, the median of so many rounds, the read
-- calls of the process in its first round (@syscr@ of
-- @\/proc\/self\/io@), and how many times the first round asked the pool
-- for bodies: each is a round trip to Redis in a store, and the pool here
-- has nothing. The files are in the memory of the system after the first
-- round: this measures the work of the store, not of the drive.
module SettledReads (settledReadsBench) where

import Control.DeepSeq (NFData, force)
import Control.Exception (bracket, evaluate)
import Control.Monad (forM)
import Data.Default (def)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Maybe (catMaybes)
import Database.RocksDB.Query (retrieve)
import GHC.Clock (getMonotonicTime)
import Haskoin (BlockHeader (..), Tx (..), TxOut (..), btcRegTest, scriptToAddressBS)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap (Settings (..), Source (..), bootstrap)
import Haskoin.Store.Bootstrap qualified as Bootstrap
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Data (BinfoTxId (..), BlockData (..), TxData (..), encodeBinfoTxId)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..), emptyPool)
import Haskoin.Store.Database.Query.Settled (layeredRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withGenerations, withLayeredReader)
import Haskoin.Store.Database.Types (BlockMode (..), BlockModeKey (..), SettledVal (..))
import Haskoin.Store.Follower (storeChainView)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..))
import Haskoin.Store.Settled.Generations (closeGenerations, generationAt, newGenerations)
import Haskoin.Store.Settled.Read (Generation (..), TxList (..))
import Haskoin.Store.Settled.Read qualified as S
import Haskoin.Store.Settled.Read.Confirmed (Confirmed (..))
import Haskoin.Util (eitherToMaybe)
import System.Exit (die)
import System.FilePath ((</>))
import Text.Printf (printf)
import Text.Read (readMaybe)

settledReadsBench :: [String] -> IO ()
settledReadsBench = \case
  ["bootstrap", node, store, margin] | Just m <- readMaybe margin -> bootstrapStore node store m
  ["measure", store, rounds] | Just n <- readMaybe rounds -> measureReads store n
  _ ->
    die . unlines $
      [ "usage: haskoin-store-bench settled-reads bootstrap NODE-BLOCKS STORE MARGIN",
        "       haskoin-store-bench settled-reads measure STORE ROUNDS"
      ]

-- | The settled files and the database of a store, from block files that
-- no node writes.
bootstrapStore :: FilePath -> FilePath -> Int -> IO ()
bootstrapStore node store margin = do
  let settings =
        Settings
          { net = btcRegTest,
            source = StillFolder SharedFolder {blocks = node, index = node </> "index"},
            indexDir = store </> "settled",
            buildDir = store </> "build",
            dbDir = store </> "db",
            processors = Nothing,
            memory = Nothing,
            margin,
            bestBlock = Nothing,
            nodeCoins = Nothing,
            keepTemporary = False
          }
  bootstrap settings (\_ -> pure ()) >>= \case
    Left failure -> die (Bootstrap.describeFailure failure)
    Right done -> printf "bootstrapped to height %d\n" done.height

-- | The database of a bootstrapped store, which reads the blocks in the
-- node's folder that it records, and that folder.
withStore :: FilePath -> (DatabaseReader -> FilePath -> IO a) -> IO a
withStore store go =
  withLayeredReader btcRegTest 20 20 (store </> "db") True none none none none none none $ \reader -> do
    blocks <-
      retrieve reader.db BlockModeKey >>= \case
        Just (SharedFilesMode blocks _) -> pure blocks
        Nothing -> die "the database records no folder of block files: no bootstrap made it"
    bracket (openNodeReader btcRegTest blocks >>= either (die . show) pure) closeBlockReader $ \files ->
      go reader {blockFiles = Just files} blocks
  where
    none = Nothing

-- | Times the reads: see the head of the module.
measureReads :: FilePath -> Int -> IO ()
measureReads store rounds = withStore store $ \db blocks -> do
  now <- Q.getSettled db >>= maybe (die "no settled files") pure
  gens <- newGenerations btcRegTest (store </> "settled") blocks
  g <- generationAt gens now.generation
  asked <- newIORef (0 :: Int)
  let r = withGenerations gens db
      pool = emptyPool {bodies = \hs -> atomicModifyIORef' asked (\n -> (n + 1, ())) >> emptyPool.bodies hs}
      view = storeChainView r (pure Nothing)
      fold = now.height
      entry h = maybe (die ("no settled block at " <> show h)) pure (g.chain.entryAt h)
  q <- layeredRead r pool
  -- the searches, for the time of a block a third of the way up
  third <- entry (fold `div` 3)
  best <- view.best
  let t = fromIntegral third.header.timestamp
  printf "%d settled blocks, best block %d; searches for the time of block %d:\n" (fold + 1) best.height
    (fold `div` 3)
  _ <- timed rounds asked "block/time (lastAtOrBefore)" (show <$> view.lastAtOrBefore t)
  _ <- timed rounds asked "firstAtOrAfter" (show <$> view.firstAtOrAfter t)
  _ <- timed rounds asked "block/mtp (firstMtpAtOrAfter)" (show <$> view.firstMtpAtOrAfter t)
  _ <- timed rounds asked "ancestor" (show <$> view.ancestor (fold `div` 3) best)
  -- the second transaction of each of 1,000 settled blocks, spread out
  let heights = [1 + fold * i `div` 1000 | i <- [0 .. 999]]
  datas <- forM heights $ \h ->
    S.blockAtHeight g EveryTx h
      >>= either (die . S.describeFailure) (maybe (die "no settled block") pure)
  let ids = [h | b <- datas, h : _ <- [drop 1 b.txs]]
  printf "%d settled transactions, one for each of as many blocks:\n" (length ids)
  found <- timed rounds asked "by id (getManyTxData)" (q.getManyTxData ids)
  _ <- timed rounds asked "raw (getManyTxBytes)" (q.getManyTxBytes ids)
  let addresses =
        [ a
        | td <- catMaybes found,
          o <- td.tx.outputs,
          Just a <- [eitherToMaybe (scriptToAddressBS btcRegTest o.script)]
        ]
  printf "addresses paid by them:\n"
  _ <- timed rounds asked "1,000 balances (getBalances)" (q.getBalances (take 1000 addresses))
  _ <- timed rounds asked "100, unspent (getAddressesUnspents)" (q.getAddressesUnspents (take 100 addresses) def)
  let shorts = [i | h <- take 100 ids, BinfoTxIdIndex i <- [encodeBinfoTxId True h]]
  answered <- timed rounds asked "100 short ids (getNumTxData)" (mapM q.getNumTxData shorts)
  printf "  %d of %d short ids answered\n" (length (filter (not . null) answered)) (length shorts)
  closeGenerations gens

-- | An action timed: the median of so many rounds, the read calls of its
-- first round and how many times that round asked the pool for bodies.
timed :: (NFData a) => Int -> IORef Int -> String -> IO a -> IO a
timed rounds asked what act = do
  writeIORef asked 0
  before <- readCalls
  first' <- act >>= evaluate . force
  after <- readCalls
  questions <- readIORef asked
  times <- forM [1 .. rounds] $ \_ -> do
    started <- getMonotonicTime
    _ <- act >>= evaluate . force
    done <- getMonotonicTime
    pure ((done - started) * 1000)
  printf "  %-36s %10.2f ms %8d read calls %6d pool questions\n" what (median times) (after - before) questions
  pure first'
  where
    median :: [Double] -> Double
    median xs = case drop (length xs `div` 2) (sort xs) of
      x : _ -> x
      [] -> 0

-- | The read calls of the process so far.
readCalls :: IO Int
readCalls = do
  io <- readFile "/proc/self/io"
  length io `seq` pure (sum [read n | l <- lines io, ["syscr:", n] <- [words l]])
