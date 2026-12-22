-- | What the bootstrap of an empty database costs, step by step, on a
-- made-up chain of block files ("Haskoin.Store.Bootstrap").
--
-- > haskoin-store-bench bootstrap [BLOCKS [TXS [PROCESSORS [MEMORY_MIB [DIR]]]]]
--
-- It writes BLOCKS blocks (2,000) of Bitcoin's regtest, each of a coinbase
-- and TXS transactions (500), to block and undo files as a node writes
-- them ("Haskoin.Store.Integration.BlockWriter"). Each transaction spends
-- one output made at least a block before and pays two outputs, each to
-- one of a million addresses, so that addresses are paid and spent many
-- times. Then it runs the bootstrap to the tip, as the store does, with
-- PROCESSORS (4) and MEMORY_MIB (4,096) of memory, as the store runs it,
-- but with no node to check the coins with, and prints the time of each
-- step, then the rows of each column family that it wrote, and the rows
-- that the steps which write table files and the load wrote each second.
-- DIR is where the files and the database go: a temporary directory
-- unless given. Run it on the release build, in a slice of four cores, to
-- compare with the owner's server (@docs\/bootstrap.md@, "Measured").
module Bootstrap (bootstrapBench) where

import Control.Monad (foldM, forM, forM_, when)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.Foldable (toList)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Sequence qualified as Seq
import Data.Text qualified as T
import Database.RocksDB (columnFamilies, iterFirst, iterNext, iterValid, withIterCF)
import GHC.Clock (getMonotonicTime)
import Haskoin
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Bootstrap (Bootstrapped (..), Build (..), build)
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), productionSpanBits, withLayeredReader)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO (hFlush, stdout)
import Text.Printf (printf)

bootstrapBench :: [String] -> IO ()
bootstrapBench args = case args of
  [] -> go 2000 500 4 4096 Nothing
  [b] -> go (read b) 500 4 4096 Nothing
  [b, t] -> go (read b) (read t) 4 4096 Nothing
  [b, t, p] -> go (read b) (read t) (read p) 4096 Nothing
  [b, t, p, m] -> go (read b) (read t) (read p) (read m) Nothing
  [b, t, p, m, d] -> go (read b) (read t) (read p) (read m) (Just d)
  _ -> error "usage: haskoin-store-bench bootstrap [BLOCKS [TXS [PROCESSORS [MEMORY_MIB [DIR]]]]]"
  where
    go blocks txs processors memory = \case
      Just dir -> createDirectoryIfMissing True dir >> run blocks txs processors memory dir
      Nothing -> withSystemTempDirectory "haskoin-store-bench-bootstrap-" (run blocks txs processors memory)

run :: Int -> Int -> Int -> Int -> FilePath -> IO ()
run blocks txs processors memory dir = do
  let net = btcRegTest
      folder = dir </> "blocks"
  writer <- newChainWriter net folder maxBlockFileSize
  _ <- writeChainBlock writer 0 (genesisBlock @'BtcRegTest)
  started <- getMonotonicTime
  -- the outputs that later blocks may spend, oldest first: those of a
  -- block become spendable after it. And the hashes of the blocks, newest
  -- first
  (_, _, hashes) <-
    foldM
      ( \(parent, coins, hashes) n -> do
          let height = parent.height + 1
              (spentSeq, kept) = Seq.splitAt txs coins
              spent = toList spentSeq
              coinbase =
                Tx
                  1
                  [TxIn nullOutPoint (runPut (putBE height) <> "\x00") finalSequence]
                  [TxOut (Satoshi 5000000000) (pay n 0)]
                  []
                  (LockTime 0)
              payment i (OutPoint h o, value) =
                Tx
                  2
                  [TxIn (OutPoint h o) "" finalSequence]
                  [TxOut half (pay n (2 * i + 1)), TxOut half (pay n (2 * i + 2))]
                  []
                  (LockTime 0)
                where
                  half = Satoshi ((value - 1000) `div` 2)
              paid = zipWith payment [0 ..] spent
              block = Block (header parent (coinbase : paid)) (coinbase : paid) :: Block 'BtcRegTest
              node = BlockNode {header = block.header, height, work = parent.work + headerWork block.header}
              made =
                [ (OutPoint (txHash tx) i, o.value.get)
                | tx <- coinbase : paid,
                  (i, o) <- zip [0 ..] tx.outputs,
                  o.value.get > 10000
                ]
          _ <- writeChainBlock writer height block
          when (height `mod` 500 == 0) $ printf "written %d blocks\n" height >> hFlush stdout
          pure (node, kept <> Seq.fromList made, headerHash block.header : hashes)
      )
      (genesisNode net, Seq.empty, [])
      [1 .. blocks]
  written <- getMonotonicTime
  printf "the chain: %d blocks of %d transactions, written in %.1f s\n" blocks (txs + 1) (written - started)
  createDirectoryIfMissing True (dir </> "index")
  B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
  steps <- newIORef []
  let tell step = getMonotonicTime >>= \t -> modifyIORef' steps ((t, step) :) >> printf "%s\n" step >> hFlush stdout
  endHash <- case hashes of
    h : _ -> pure h
    [] -> error "the chain is too short for a bootstrap: it needs a block above the genesis block"
  t0 <- getMonotonicTime
  done <-
    build
      Build
        { net,
          shared = SharedFolder {blocks = folder, index = dir </> "index"},
          end = endHash,
          dbDir = dir </> "db",
          buildDir = dir </> "build",
          cached = False,
          spanBits = productionSpanBits,
          processors,
          memory = memory * 1024 * 1024,
          checkCoins = \_ _ _ -> pure (Right ()),
          tell
        }
  t1 <- getMonotonicTime
  told <- reverse <$> readIORef steps
  let timed = zipWith (\(t, s) next -> (s, next - t)) told (map fst (drop 1 told) <> [t1])
  printf "the bootstrap: %.1f s to block %d, %d coins\n" (t1 - t0) done.height done.coins
  forM_ timed $ \(s, d) -> printf "  %-50s %8.2f s\n" (T.unpack s) d
  rows <- withLayeredReader net 20 (dir </> "db") Nothing Nothing $ \db ->
    forM (zip db.familyNames (columnFamilies db.db)) $ \(name, cf) ->
      (name,) <$> withIterCF db.db cf (\i -> iterFirst i >> count i 0)
  forM_ rows $ \(name, n) -> printf "  rows of %-12s %12d\n" (T.unpack name) n
  let total = sum (map snd rows)
      writing = sum [d | (s, d) <- timed, "writing" `T.isPrefixOf` s]
      loading = sum [d | (s, d) <- timed, "loading" `T.isPrefixOf` s]
  printf
    "%d rows: %.0f a second written to table files, %.0f a second loaded\n"
    total
    (rate total writing)
    (rate total loading)
  where
    pay :: Int -> Int -> B.ByteString
    pay n i =
      "\x76\xa9\x14" <> encode (ripemd160 (runPut (putBE ((n * 7919 + i * 104729) `mod` 1000000)))) <> "\x88\xac"
    header parent ts =
      mineHeader
        ( BlockHeader
            0x20000000
            (headerHash parent.header)
            (merkle ts)
            (parent.header.timestamp + 600)
            parent.header.bits
        )
    merkle ts = either error id (buildMerkleRoot (map txHash ts))
    count i n = iterValid i >>= \v -> if v then iterNext i >> count i (n + 1 :: Int) else pure n
    rate :: Int -> Double -> Double
    rate n d = if d > 0 then fromIntegral n / d else 0
