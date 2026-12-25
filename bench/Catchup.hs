-- | How fast the store imports heavy blocks that its node wrote, one on
-- the tip after the other, as its follower does: in the steady state, one
-- block of a few thousand transactions every ten minutes, and when it
-- catches up after a restart.
--
-- > haskoin-store-bench catchup [BLOCKS [TXS [COINS [RUNS [DIR]]]]] +RTS -N4
--
-- It writes a made-up chain of Bitcoin's regtest to block and undo files,
-- as a node writes them ("Haskoin.Store.Integration.BlockWriter"): first
-- blocks that make COINS coins (2,000,000), then BLOCKS blocks (200) of TXS
-- transactions (3,000) each. It imports the blocks that make the coins into
-- a database opened with the options of a store, whose thread writes the
-- older blocks to its files beside the imports, closes it, and then imports the heavy blocks into a copy of
-- it for each run of RUNS, a list of these separated by commas (@f,1@):
--
-- * @f@: as the follower does, one block after the other, each found and read
--   through the watch of the node's files ("Haskoin.Store.Node.Shared"),
--   which asks the database for the coins that the block spends;
-- * a number @n@: @n@ blocks read, then imported, each read at the place where it was
--   written and checked as the follower checks it ('checkBytes'), with no
--   watch.
--
-- = What a block is made of
--
-- Mainnet-like, as far as the store sees it. Each transaction has two or
-- three inputs and two or three outputs, at random, so the set of coins
-- keeps its size. An input spends an output of the same block for three in
-- ten, an output of the ten blocks before for two in ten, and a coin of the
-- whole set, at random, for the rest. An output pays an address used
-- before (one of a million) for three in ten, and a new one otherwise; a
-- third of the scripts are each of P2WPKH, P2PKH and P2TR. An input that
-- spends a SegWit output has a witness of a signature and a key, and the
-- others a script of 107 bytes. A block of 3,000 such transactions is
-- about 1.4 MB with 7,500 inputs.
--
-- It prints, for each run, the time of the whole and of each stage, a
-- block and a transaction a second, and the size of the database.
-- DIR is where the files and the databases go: a temporary directory
-- unless given. Run it on the release build.
module Catchup (catchupBench) where

import Control.Concurrent (getNumCapabilities)
import Control.Monad (foldM, forM_, unless, void, when)
import Data.Bits (shiftR, xor)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Sequence (Seq)
import Data.Sequence qualified as Seq
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Haskoin
import Haskoin.Store.BlockFiles (openNodeReader, readBlockBytes)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Database.BlockIndex (readerFolder)
import Haskoin.Store.Database.Folder (putLayerBack, storeOptions)
import Haskoin.Store.Database.Logic (BlockTimes (..), importBlockAt, importBlockTimed, initBest)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withStoreReader)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter
  ( ChainWriter,
    maxBlockFileSize,
    newChainWriter,
    writeChainBlock,
    writeRecords,
  )
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Manager.Files (startShared)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Node.Shared (Fetched (..), checkBytes, describeFetched, fetchBlock, refresh, startsSeen)
import Haskoin.Store.Node.Watch (Located (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import System.Directory
  ( copyFile,
    createDirectory,
    createDirectoryIfMissing,
    doesDirectoryExist,
    getFileSize,
    listDirectory,
  )
import System.FilePath ((</>))
import System.IO (hFlush, stdout)
import Text.Printf (printf)

net :: Network 'BtcRegTest
net = btcRegTest

-- | What to measure.
data Plan = Plan
  { blocks :: !Int,
    txs :: !Int,
    coins :: !Int,
    runs :: ![String]
  }

catchupBench :: [String] -> IO ()
catchupBench args = do
  let at i = lookup i (zip [0 :: Int ..] args)
      number i d = maybe d read (at i)
      plan =
        Plan
          { blocks = number 0 200,
            txs = number 1 3000,
            coins = number 2 2000000,
            runs = maybe ["f", "1"] (splitOn ',') (at 3)
          }
  case at 4 of
    Just dir -> createDirectoryIfMissing True dir >> run plan dir
    Nothing -> withSystemTempDirectory "haskoin-store-catchup-" (run plan)
  where
    splitOn c s = case break (== c) s of
      (a, []) -> [a]
      (a, _ : rest) -> a : splitOn c rest

-- | A block written to the files, with what its import needs.
data Written = Written
  { node :: !BlockNode,
    places :: !BlockFileVal,
    txCount :: !Int,
    inputs :: !Int,
    outputs :: !Int
  }

run :: Plan -> FilePath -> IO ()
run plan dir = do
  cores <- getNumCapabilities
  printf "cores used: %d\n" cores
  let folder = dir </> "blocks"
      index = dir </> "index"
      funded = dir </> "funded"
  -- the watch of the files looks for the node's index, which the bench
  -- has none of: a manifest is enough
  createDirectoryIfMissing True index
  B.writeFile (index </> "MANIFEST-000002") "manifest"
  writer <- newChainWriter net folder maxBlockFileSize
  _ <- writeChainBlock writer 0 (genesisBlock @'BtcRegTest)
  rng <- newIORef 0x5eed
  t0 <- getMonotonicTime
  (funding, pool, tip) <- fund writer plan
  t1 <- getMonotonicTime
  printf "funding: %d blocks, %d coins, written in %.1f s\n" (length funding) (Seq.length pool) (t1 - t0)
  hFlush stdout
  (_, heavy) <- foldM (heavyStep writer rng plan) ((pool, tip, 0), []) [1 .. plan.blocks]
  let measured = reverse heavy
  t2 <- getMonotonicTime
  printf
    "heavy: %d blocks of about %d transactions, %d inputs and %d outputs on average, written in %.1f s\n"
    (length measured)
    (plan.txs + 1)
    (sum (map (.inputs) measured) `div` max 1 (length measured))
    (sum (map (.outputs) measured) `div` max 1 (length measured))
    (t2 - t1)
  let blockBytes = sum [placeSize w.places | w <- measured] :: Int
  printf "heavy blocks: %.1f MB a block\n" (fromIntegral blockBytes / fromIntegral (length measured) / 1e6 :: Double)
  hFlush stdout
  createDirectory funded
  t3 <- getMonotonicTime
  open funded folder $ \db -> do
    initBest db >>= either (fail . show) return
    forM_ funding $ \w -> importOne db folder w
  t4 <- getMonotonicTime
  size <- directorySize funded
  printf "funded database: %.1f s to import, %.0f MB\n\n" (t4 - t3) (fromIntegral size / 1e6 :: Double)
  hFlush stdout
  forM_ (zip [1 :: Int ..] plan.runs) $ \(k, r) -> do
    let copy = dir </> ("run-" <> show k)
    copyDirectory funded copy
    measure plan copy folder index r measured
  where
    importOne db folder w = do
      blk <- readAt db folder w
      importBlockAt db blk w.node w.places >>= either (fail . show) (void . return)

-- | Open a database as a store does, with the node's files for its reads.
open :: FilePath -> FilePath -> (DatabaseReader 'BtcRegTest -> IO a) -> IO a
open dir folder f =
  withStoreReader net False 32 dir storeOptions Nothing $ \db0 -> do
    reader <- openNodeReader net folder >>= either (fail . show) return
    -- the newest blocks, which are not in the tables yet, as at a start
    void (putLayerBack quiet (readerFolder db0))
    f db0 {blockFiles = Just reader}
  where
    quiet = Logger {level = LevelError, source = "", priorities = False, push = const (return ())}

-- | A block read at the place where it was written, and checked as the
-- follower checks what it reads.
readAt :: DatabaseReader 'BtcRegTest -> FilePath -> Written -> IO (Block 'BtcRegTest)
readAt db _ w = case db.blockFiles of
  Nothing -> fail "no block files"
  Just reader -> do
    bytes <- readBlockBytes reader w.places.block
    either (fail . show) return (checkBytes (headerHash w.node.header) bytes)

-- | What a run took, summed over its blocks.
data Sums = Sums
  { fetch :: !Double,
    prepare :: !Double,
    prefetch :: !Double,
    apply :: !Double,
    write :: !Double,
    batch :: !Double
  }

-- | Import the heavy blocks into a database, as a run says.
measure :: Plan -> FilePath -> FilePath -> FilePath -> String -> [Written] -> IO ()
measure _ dir folder index how measured = open dir folder $ \db -> do
  (group, fetcher) <- case how of
    "f" -> do
      shared <- startShared net dir SharedFolder {blocks = folder, index} db
      void (refresh shared)
      since <- startsSeen shared
      let fetcher w =
            fetchBlock shared since Nothing (headerHash w.node.header) >>= \case
              Fetched blk located -> return (blk, BlockFileVal {block = located.block, undo = located.undo})
              other -> fail (T.unpack (describeFetched (headerHash w.node.header) other))
      return (1, fetcher)
    n -> return (read n, \w -> (,w.places) <$> readAt db folder w)
  sums <- newIORef (Sums 0 0 0 0 0 0)
  start <- getMonotonicTime
  forM_ (chunks group measured) $ \ws -> do
    f0 <- getMonotonicTime
    got <- mapM fetcher ws
    f1 <- getMonotonicTime
    forM_ (zip ws got) $ \(w, (blk, places)) -> do
      (_, t) <- importBlockTimed db blk w.node places >>= either (fail . show) return
      modifyIORef' sums $ \s ->
        Sums
          { fetch = s.fetch,
            prepare = s.prepare + t.prepare,
            prefetch = s.prefetch + t.prefetch,
            apply = s.apply + t.apply,
            write = s.write + t.write,
            batch = s.batch
          }
    f2 <- getMonotonicTime
    modifyIORef' sums (\s -> s {fetch = s.fetch + (f1 - f0), batch = s.batch + (f2 - f1)})
  end <- getMonotonicTime
  s <- readIORef sums
  let n = length measured
      whole = end - start
      txs = sum (map (.txCount) measured)
      ins = sum (map (.inputs) measured)
      ms x = 1000 * x / fromIntegral n :: Double
      other = s.batch - s.prepare - s.prefetch - s.apply - s.write
  printf "run %s (%s): %d blocks in %.2f s\n" how (describe how) n whole
  printf "  %.2f blocks/s, %.0f transactions/s, %.0f inputs/s\n" (rate n whole) (rate txs whole) (rate ins whole)
  printf "  milliseconds a block:\n"
  printf "    %-48s %8.1f\n" (("read, decode and check the block" :: String) <> watchNote how) (ms s.fetch)
  printf "    %-48s %8.1f\n" ("prepare (serialise, hash)" :: String) (ms s.prepare)
  printf "    %-48s %8.1f\n" ("read ahead the spent coins" :: String) (ms s.prefetch)
  printf "    %-48s %8.1f\n" ("make the step of the block" :: String) (ms s.apply)
  printf "    %-48s %8.1f\n" ("the rest" :: String) (ms other)
  printf "    %-48s %8.1f\n" ("put the step on the layer" :: String) (ms s.write)
  printf "    %-48s %8.1f\n" ("whole" :: String) (ms whole)
  size <- directorySize dir
  printf "  database at the end: %.0f MB\n\n" (fromIntegral size / 1e6 :: Double)
  hFlush stdout
  where
    describe "f" = "the follower's path, one block at a time, through the watch" :: String
    describe n = n <> " block(s) read at their places at a time"
    watchNote :: String -> String
    watchNote "f" = " (watch)"
    watchNote _ = ""
    rate :: Int -> Double -> Double
    rate k d = fromIntegral k / d

placeSize :: BlockFileVal -> Int
placeSize v = v.block.size

chunks :: Int -> [a] -> [[a]]
chunks _ [] = []
chunks n xs = let (a, b) = splitAt n xs in a : chunks n b

copyDirectory :: FilePath -> FilePath -> IO ()
copyDirectory from to = do
  createDirectory to
  names <- listDirectory from
  forM_ names $ \name -> do
    folder <- doesDirectoryExist (from </> name)
    (if folder then copyDirectory else copyFile) (from </> name) (to </> name)

directorySize :: FilePath -> IO Integer
directorySize d = listDirectory d >>= fmap sum . mapM (size . (d </>))
  where
    size path = do
      folder <- doesDirectoryExist path
      (if folder then directorySize else getFileSize) path

-------------------------------------------------------------------------------
-- The chain
-------------------------------------------------------------------------------

-- | A coin that a later block may spend.
data Spendable = Spendable !OutPoint !Utxo

-- | splitmix64: the next number of a stream.
next :: IORef Word64 -> IO Word64
next r = do
  s <- (+ 0x9e3779b97f4a7c15) <$> readIORef r
  writeIORef r s
  return (mix s)

mix :: Word64 -> Word64
mix z0 =
  let z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
      z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
   in z2 `xor` (z2 `shiftR` 31)

-- | A number from 0 to one less than the one given.
below :: IORef Word64 -> Int -> IO Int
below r n = (\w -> fromIntegral (w `mod` fromIntegral (max 1 n))) <$> next r

-- | The script of an address of a number: P2WPKH, P2PKH or P2TR, with a
-- hash that spreads the numbers over the keys of the database.
script :: Int -> ByteString
script n = case n `mod` 3 of
  0 -> "\x00\x14" <> bytes 20
  1 -> "\x76\xa9\x14" <> bytes 20 <> "\x88\xac"
  _ -> "\x51\x20" <> bytes 32
  where
    bytes k = B.take k (mconcat [runPut (putBE (mix (fromIntegral n * 4 + j))) | j <- [0 .. 3]])

-- | Addresses that outputs pay again.
reused :: Int
reused = 1000000

-- | The first number of a new address: after those paid again.
firstFresh :: Int
firstFresh = reused

-- | A block on a parent, with its node.
mine :: BlockNode -> [Tx 'BtcRegTest] -> (Block 'BtcRegTest, BlockNode)
mine parent txs = (block, BlockNode {header, height = parent.height + 1, work = parent.work + headerWork header})
  where
    merkle = either error id (buildMerkleRoot (map txHash txs))
    header =
      mineHeader
        (BlockHeader 0x20000000 (headerHash parent.header) merkle (parent.header.timestamp + 600) parent.header.bits)
    block = Block header txs

coinbaseAt :: BlockHeight -> ByteString -> Tx 'BtcRegTest
coinbaseAt h s =
  Tx 1 [TxIn nullOutPoint (runPut (putBE h) <> "\x00") finalSequence] [TxOut (Satoshi 5000000000) s] [] (LockTime 0)

-- | Write a block with its undo data, and say what was written.
writeBlock :: ChainWriter -> (Block 'BtcRegTest, BlockNode) -> [[Utxo]] -> IO Written
writeBlock w (block, node) undo = do
  places <- writeRecords w block (Just undo)
  return
    Written
      { node,
        places,
        txCount = length block.txs,
        inputs = sum [length tx.inputs | tx <- drop 1 block.txs],
        outputs = sum [length tx.outputs | tx <- block.txs]
      }

-- | Blocks of transactions that pay 200 coins each and their change, in a
-- chain from the coinbase of the first. Gives them, the coins, and the tip.
fund :: ChainWriter -> Plan -> IO ([Written], Seq Spendable, BlockNode)
fund w plan = do
  let cb = coinbaseAt 1 (script firstFresh)
      first = mine (genesisNode net) [cb]
  w1 <- writeBlock w first []
  let change0 = (OutPoint (txHash cb) 0, Utxo (TxOut (Satoshi 5000000000) (script firstFresh)) 1 True)
      perTx = 200
      perBlock = 200
      count = (plan.coins + perTx - 1) `div` perTx
      go _ _ _ acc pool k | k >= count = return (reverse acc, pool)
      go parent change fresh acc pool k = do
        let n = min perBlock (count - k)
            step (ch, fr, ts', us', made') _ =
              let (op, u) = ch
                  paid = [TxOut (Satoshi 100000) (script (fr + i)) | i <- [1 .. perTx]]
                  value = u.output.value
                  tx =
                    Tx
                      2
                      [TxIn op (B.replicate 107 0x51) finalSequence]
                      (TxOut value u.output.script : paid)
                      []
                      (LockTime 0)
                  h = txHash tx
                  height = parent.height + 1
                  ch' = (OutPoint h 0, Utxo (TxOut value u.output.script) height False)
                  coins' = [Spendable (OutPoint h i) (Utxo o height False) | (i, o) <- zip [1 ..] paid]
               in (ch', fr + perTx, tx : ts', [u] : us', made' <> Seq.fromList coins')
            (change', fresh', ts, us, made) = foldl' step (change, fresh, [], [], Seq.empty) [1 .. n]
            blk = mine parent (coinbaseAt (parent.height + 1) (script fresh') : reverse ts)
        wr <- writeBlock w blk (reverse us)
        go (snd blk) change' (fresh' + 1) (wr : acc) (pool <> made) (k + n)
  (ws, pool) <- go (snd first) change0 (firstFresh + 1) [] Seq.empty 0
  let tip = case ws of
        [] -> w1.node
        _ -> (last ws).node
  return (w1 : ws, pool, tip)

-- | Write the next heavy block, given the coins, the tip and the count of
-- new addresses so far.
heavyStep ::
  ChainWriter ->
  IORef Word64 ->
  Plan ->
  ((Seq Spendable, BlockNode, Int), [Written]) ->
  Int ->
  IO ((Seq Spendable, BlockNode, Int), [Written])
heavyStep w rng plan ((pool0, parent, fresh0), acc) n = do
  let height = parent.height + 1
      window = 10 * plan.txs * 5 `div` 2
  state <- newIORef (pool0, 0 :: Int, fresh0 + 2)
  let pick = do
        (pool, here, fresh) <- readIORef state
        r <- below rng 100
        let len = Seq.length pool
        i <-
          if r < 30 && here > 0
            then (\j -> len - 1 - j) <$> below rng here
            else
              if r < 50
                then (\j -> len - 1 - j) <$> below rng (min len window)
                else below rng len
        let c = Seq.index pool i
            here' = if i >= len - here then here - 1 else here
        writeIORef state (Seq.deleteAt i pool, here', fresh)
        return c
      payee = do
        r <- below rng 100
        if r < 30
          then below rng reused
          else do
            (pool, here, fresh) <- readIORef state
            writeIORef state (pool, here, fresh + 1)
            return (firstFresh + fresh)
      transaction = do
        nIn <- (+ 2) <$> below rng 2
        nOut <- (+ 2) <$> below rng 2
        spent <- mapM (const pick) [1 .. nIn]
        payees <- mapM (const payee) [1 .. nOut]
        let total = sum [u.output.value.get | Spendable _ u <- spent]
            fee = min 1000 (total `div` 10)
            each = (total - fee) `div` fromIntegral nOut
            segwit s = B.take 1 s == "\x00" || B.take 1 s == "\x51"
            witnessSig u = if segwit u.output.script then "" else B.replicate 107 0x30
            ins = [TxIn op (witnessSig u) finalSequence | Spendable op u <- spent]
            wit =
              [ if segwit u.output.script then [B.replicate 72 0x30, B.replicate 33 0x02] else []
              | Spendable _ u <- spent
              ]
            tx =
              Tx 2 ins [TxOut (Satoshi each) (script p) | p <- payees] (if all null wit then [] else wit) (LockTime 0)
            h = txHash tx
        (pool, here, fresh) <- readIORef state
        let made = Seq.fromList [Spendable (OutPoint h i) (Utxo o height False) | (i, o) <- zip [0 ..] tx.outputs]
        writeIORef state (pool <> made, here + nOut, fresh)
        return (tx, [u | Spendable _ u <- spent])
  -- no two blocks of the same count, as hardly any in a file of the node:
  -- the undo records of one count are all tried for each block
  made <- mapM (const transaction) [1 .. max 1 (plan.txs + n - plan.blocks `div` 2)]
  (pool, _, fresh) <- readIORef state
  let cbScript = script (firstFresh + fresh0 + 1)
      cb = coinbaseAt height cbScript
      blk = mine parent (cb : map fst made)
      pool' = pool Seq.|> Spendable (OutPoint (txHash cb) 0) (Utxo (TxOut (Satoshi 5000000000) cbScript) height True)
  wr <- writeBlock w blk (map snd made)
  when (height `mod` 50 == 0) $ printf "written block %d\n" height >> hFlush stdout
  unless (Seq.length pool' > 0) (fail "no coins left")
  return ((pool', snd blk, fresh), wr : acc)
