-- | How long a full block takes to import, in stages with its reads made
-- ahead.
--
-- > haskoin-store-bench import [OUTPUTS [TXS [BLOCKS [CACHE_MIB [DIR]]]]] +RTS -N4
--
-- It builds a regtest database with OUTPUTS unspent outputs (a million by
-- default) over half as many addresses, with the rules of the store,
-- closes it so that RocksDB writes it all to table files. It then imports
-- blocks of TXS transactions (3,500) into it with 'importBlock' as the
-- store runs it.
--
-- BLOCKS blocks (5) of two kinds are imported, in this order: blocks whose
-- inputs spend outputs spread over the set, and blocks of chains
-- ('Chained'), where three inputs in four spend an output that a
-- transaction of the same block makes, as on Bitcoin mainnet today.
--
-- = What a block is made of
--
-- A transaction of the first kind spends two outputs spread
-- over the set, or one of them and an output of the transaction before it
-- in the block for one in ten, and pays an address that has outputs and a
-- new one. So a block of 3,500 spends about 6,650 unspent outputs, adds a
-- spender to the groups of as many transactions and changes 14,000
-- balances, about what a block of mainnet does. The import in stages reads
-- the outputs, and writes the balances as merge records, without reading
-- them ("Haskoin.Store.Database.Rocks.Merge"), and the spenders as keys of their
-- own. The
-- outputs of the set come from transactions of 50 outputs each, and a
-- block spends outputs of thousands of them.
--
-- A block of the second kind has as many transactions, inputs
-- and outputs, in chains of a hundred ('chainLength'), and spends about
-- 1,850 outputs of the set.
--
-- The database is built by the import in stages, so the balances and the
-- spenders that it starts with are merge records in table files, as on a
-- store.
--
-- The block cache is CACHE_MIB (32), a fraction of the database, so that
-- most reads fetch and decompress a block of a table file, as on a store
-- of mainnet. DIR is where the databases go: a temporary directory unless
-- given.
module Import (importBench) where

import BenchStore (quiet)
import Control.Concurrent (getNumCapabilities)
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM_, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.HashSet qualified as HashSet
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Word (Word64)
import Haskoin
import Haskoin.Store.BlockNode qualified as Store
import Haskoin.Store.Cores (stopwatch)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Rocks.Logic (importBlock, initBest)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader
  ( DatabaseReader (..),
    withLayeredReader,
  )
import Haskoin.Store.Database.Rocks.Writer
  ( BatchReport (..),
    BlockTimes (..),
    Writer,
    runWriterReport,
  )
import Haskoin.Store.Integration.Temp (withSystemTempDirectory, withTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.IO (hFlush, stdout)
import Text.Printf (printf)

net :: Network 'BtcRegTest
net = btcRegTest

-- | What to measure.
data Plan = Plan
  { -- | unspent outputs to start with
    outputs :: !Int,
    -- | transactions in a measured block
    txs :: !Int,
    -- | measured blocks of each kind
    blocks :: !Int,
    -- | block cache of RocksDB, in bytes
    cache :: !Int
  }

importBench :: [String] -> IO ()
importBench args = do
  let number i d = maybe d read (lookup i (zip [0 :: Int ..] args))
      plan =
        Plan
          { outputs = number 0 1000000,
            txs = number 1 3500,
            blocks = number 2 5,
            cache = number 3 32 * 1024 * 1024
          }
      inDir = case drop 4 args of
        dir : _ -> withTempDirectory dir "haskoin-store-import-"
        [] -> withSystemTempDirectory "haskoin-store-import-"
  inDir (run plan)

run :: Plan -> FilePath -> IO ()
run plan dir = do
  cores <- getNumCapabilities
  printf "cores used: %d\n" cores
  printf "building a database with %d unspent outputs at %d addresses\n" plan.outputs (addresses plan)
  hFlush stdout
  let base = dir </> "base"
  createDirectory base
  (tip, took) <- stopwatch (build plan base)
  printf "built in %.1f s\n" took
  -- the blocks to measure, each kind with outputs of the set of its own
  let n = plan.blocks
      (tip1, empty) = measured plan Spread tip 0 n
      (tip2, emptyChained) = measured plan Chained tip1 n n
  _ <- evaluate (force (map fst (empty <> emptyChained)))
  forM_ [("spread" :: String, empty), ("chained", emptyChained)] $ \(shape, blocks) ->
    printf
      "%s blocks of %d transactions, %d inputs and %d outputs: %d inputs spend an output of the block\n"
      shape
      (plan.txs + 1)
      (inputsOf blocks)
      (outputsOf blocks)
      (insideOf blocks)
  putStrLn ""
  hFlush stdout
  ((spread, chained), best) <- open plan base $ \db -> do
    a <- mapM (measure db importBlock) empty
    b <- mapM (measure db importBlock) emptyChained
    ((a, b),) <$> Q.getBestBlock db
  when (best /= Just (headerHash (fst tip2))) $
    fail "the database did not end at the last block"
  report "outputs spread over the set" spread
  report "a block of chains: three inputs in four spend an output of the block" chained
  where
    inputsOf bs = sum [length tx.inputs | (b, _) <- take 1 bs, tx <- b.txs]
    outputsOf bs = sum [length tx.outputs | (b, _) <- take 1 bs, tx <- b.txs]
    -- inputs of the first block that spend an output of the block itself
    insideOf bs =
      length
        [ ()
        | (b, _) <- take 1 bs,
          let made = HashSet.fromList (map txHash b.txs),
          tx <- b.txs,
          i <- tx.inputs,
          i.outpoint.hash `HashSet.member` made
        ]

-- | Print the mean time of a block, and of its stages.
report :: String -> [(BlockTimes, BatchReport)] -> IO ()
report title results = do
  let batches = map snd results
      average f = sum (map f batches) `div` max 1 (length batches)
  printf "%s (milliseconds a block, mean of %d)\n" title (length times)
  printf "  one batch a block: %d keys set or deleted, %d bytes\n" (average (.operations)) (average (.bytes))
  line "prepare" (.prepare)
  line "read ahead" (.prefetch)
  line "  unspent outputs" (.unspentReads)
  line "apply the rules" (.apply)
  line "write the batch" (.write)
  line "whole block" total
  putStrLn ""
  hFlush stdout
  where
    times = map fst results
    total t = t.prepare + t.prefetch + t.apply + t.write
    mean f = 1000 * sum (map f times) / fromIntegral (max 1 (length times))
    line :: String -> (BlockTimes -> Double) -> IO ()
    line name f = printf "  %-40s %10.1f\n" name (mean f)

-- | Open a database as the store does, with a block cache of the size of
-- the plan and Bloom filters.
open :: Plan -> FilePath -> (DatabaseReader 'BtcRegTest -> IO a) -> IO a
open plan dir = withLayeredReader net 32 dir (Just plan.cache) Nothing

-- | Import a block and say how long each stage took.
measure ::
  DatabaseReader 'BtcRegTest ->
  (Writer 'BtcRegTest -> Block 'BtcRegTest -> Store.BlockNode -> IO (BlockData 'BtcRegTest, [a])) ->
  (Block 'BtcRegTest, Store.BlockNode) ->
  IO (BlockTimes, BatchReport)
measure db rules (block, node) = do
  inside <- newIORef 0
  ((_, batch), whole) <- stopwatch . runWriterReport net db quiet $ \w -> do
    (_, took) <- stopwatch (rules w block node)
    modifyIORef' inside (+ took)
  applied <- readIORef inside
  return . (,batch) $ case batch.block of
    Just t -> t
    Nothing ->
      BlockTimes
        { prepare = 0,
          prefetch = 0,
          unspentReads = 0,
          apply = applied,
          write = whole - applied
        }

chunks :: Int -> [a] -> [[a]]
chunks _ [] = []
chunks n xs = let (a, b) = splitAt n xs in a : chunks n b

-------------------------------------------------------------------------------
-- The database to start from
-------------------------------------------------------------------------------

-- | Outputs of a funding transaction, after its change.
fanout :: Int
fanout = 50

-- | Funding transactions in a block.
perBlock :: Int
perBlock = 400

-- | Satoshi of each output of the set.
coin :: Word64
coin = 2000

-- | Addresses that the outputs of the set are spread over: each has two.
addresses :: Plan -> Int
addresses plan = max 1 (plan.outputs `div` 2)

-- | A script that pays one of many addresses: to a public key hash for
-- even numbers, to a witness public key hash for odd ones.
payTo :: Int -> ByteString
payTo n
  | even n = "\x76\xa9\x14" <> h <> "\x88\xac"
  | otherwise = "\x00\x14" <> h
  where
    h = B.take 20 (encode (sha256 (runPut (putBE (fromIntegral n :: Word64)))))

coinbase :: BlockHeight -> Tx 'BtcRegTest
coinbase h =
  Tx 1 [TxIn nullOutPoint (runPut (putBE h)) finalSequence] [TxOut (Satoshi 5000000000) (payTo 0)] [] (LockTime 0)

-- | The funding transactions: a chain, each spending the change of the one
-- before and paying 'fanout' outputs of the set. The first spends the
-- coinbase of the first block.
funding :: Plan -> [Tx 'BtcRegTest]
funding plan = go (0 :: Int) (OutPoint (txHash (coinbase 1)) 0) 5000000000
  where
    count = (plan.outputs + fanout - 1) `div` fanout
    go k from value
      | k >= count = []
      | otherwise =
          let left = value - fromIntegral fanout * coin
              paid =
                [TxOut (Satoshi coin) (payTo (1 + (k * fanout + i) `mod` addresses plan)) | i <- [0 .. fanout - 1]]
              tx = Tx 2 [TxIn from "" finalSequence] (TxOut (Satoshi left) (payTo 0) : paid) [] (LockTime 0)
           in tx : go (k + 1) (OutPoint (txHash tx) 0) left

-- | The outputs of the set, in the order in which the measured blocks
-- spend them: one of each funding transaction in turn, so that the inputs
-- of a block are spread over all of them.
spendable :: Plan -> [OutPoint]
spendable plan =
  [ OutPoint h (fromIntegral i)
  | i <- [1 .. fanout],
    h <- hashes
  ]
  where
    hashes = map txHash (funding plan)

-- | Build the database: the genesis block, a block with the coin, and the
-- blocks of the funding transactions. Gives the header and height of the
-- last block.
build :: Plan -> FilePath -> IO (BlockHeader, BlockHeight)
build plan dir = open plan dir $ \db -> do
  void (runWriterReport net db quiet initBest)
  let first = mine net.genesisHeader 1 []
      go parent [] = return parent
      go (header, height) (txs : more) = do
        let next = mine header (height + 1) txs
        add db next
        go (tipOf next) more
  add db first
  go (tipOf first) (chunks perBlock (funding plan))
  where
    add db (block, node) = void (runWriterReport net db quiet (\w -> importBlock w block node))

tipOf :: (Block 'BtcRegTest, Store.BlockNode) -> (BlockHeader, BlockHeight)
tipOf (block, node) = (block.header, node.height)

-- | A block on a parent, with a coinbase in front of the transactions.
mine :: BlockHeader -> BlockHeight -> [Tx 'BtcRegTest] -> (Block 'BtcRegTest, Store.BlockNode)
mine parent height txs = (Block header all', Store.BlockNode header height 0)
  where
    prev = headerHash parent
    all' = coinbase height : txs
    merkle = either error id (buildMerkleRoot (map txHash all'))
    candidate = BlockHeader 0x20000000 prev merkle (parent.timestamp + 600) parent.bits
    header = mineHeader candidate

-------------------------------------------------------------------------------
-- The blocks to measure
-------------------------------------------------------------------------------

-- | How the transactions of a measured block are tied to each other.
data Shape
  = -- | nearly every input spends an output of the set: one in ten
    -- spends an output of the transaction before it in the block
    Spread
  | -- | chains of 'chainLength' transactions, each spending outputs of the
    -- ones before it in its chain: three inputs in four spend an output of
    -- the block
    Chained

-- | Transactions in a chain of a block of chains.
chainLength :: Int
chainLength = 100

-- | Blocks to measure on a tip, given their shape and how many were made
-- before them, which says which outputs of the set are left to spend.
-- Gives the new tip too.
measured ::
  Plan ->
  Shape ->
  (BlockHeader, BlockHeight) ->
  Int ->
  Int ->
  ((BlockHeader, BlockHeight), [(Block 'BtcRegTest, Store.BlockNode)])
measured plan shape tip done count = foldl' step (tip, []) [done .. done + count - 1]
  where
    coins = spendable plan
    step ((header, height), acc) k =
      let block = mine header (height + 1) (payments plan shape k (drop (k * 2 * plan.txs) coins))
       in (tipOf block, acc <> [block])

-- | The transactions of the measured block of a number, given the outputs
-- of the set that are left. Each spends two outputs and makes two, to an
-- address of the set and to a new one. Each input has a witness of the
-- size of a signature and a public key.
--
-- Which outputs a transaction spends depends on the shape of the block:
--
-- * 'Spread': two outputs of the set, but for one transaction in ten,
--   which spends an output of the transaction before it instead of the
--   second.
--
-- * 'Chained': the first transaction of a chain spends two outputs of the
--   set. Each of the others spends the first output of the transaction
--   before it, and with it the second output of the transaction two
--   before, for every other one, or an output of the set. No output is
--   spent twice, and of a chain of a hundred, 148 inputs of 200 spend an
--   output of the block.
payments :: Plan -> Shape -> Int -> [OutPoint] -> [Tx 'BtcRegTest]
payments plan shape k = go (0 :: Int) []
  where
    witness = [B.replicate 72 0x30, B.replicate 33 0x02]
    -- the outputs of the block that a transaction spends, given its number
    -- and the hashes of those before it, the last one first
    inside Spread i (h : _) | i `mod` 10 == 9 = [OutPoint h 0]
    inside Spread _ _ = []
    inside Chained i before = case (i `mod` chainLength, before) of
      (0, _) -> []
      (j, h : h' : _) | j >= 2 && even j -> [OutPoint h 0, OutPoint h' 1]
      (_, h : _) -> [OutPoint h 0]
      (_, []) -> []
    go i before coins
      | i >= plan.txs = []
      | otherwise =
          let made = inside shape i before
              (fresh, rest) = splitAt (2 - length made) coins
              mine' = made <> fresh
              n = k * plan.txs + i
              old = payTo (1 + (n * 7919) `mod` addresses plan)
              new = payTo (addresses plan + 1 + n)
              tx =
                Tx
                  2
                  [TxIn p "" finalSequence | p <- mine']
                  [TxOut (Satoshi 1900) old, TxOut (Satoshi 1900) new]
                  (map (const witness) mine')
                  (LockTime 0)
           in if length mine' < 2
                then error "not enough outputs: fewer blocks or transactions, or more outputs"
                else tx : go (i + 1) (txHash tx : before) rest
