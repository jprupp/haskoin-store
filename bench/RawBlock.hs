-- | The raw block of a full block: how long its import takes, which
-- records the places of its records in the node's files, and how long the
-- route of a raw block takes to answer it from those files.
--
-- > haskoin-store-bench rawblock [TXS [READS [DIR]]] +RTS -N4
--
-- It builds a regtest database with a block whose coinbase has TXS outputs
-- (7,000), then imports a block of TXS transactions, each spending one of
-- them with an input script of 107 bytes, as a signature and a key take,
-- and paying two outputs: about 1.6 MB, a full block of Bitcoin by its
-- bytes. The writer of the tests writes the blocks first, as a node would
-- ("Haskoin.Store.Integration.BlockWriter"), and the import records the
-- places of their records ('Haskoin.Store.Database.Rocks.Logic.importBlockAt'). The
-- database holds no transaction, so there is no other way to measure.
--
-- Then it answers the raw block of that block READS times (100) as the
-- route @\/block\/:hash\/raw@ does ('Haskoin.Store.Web.rawBlock'), from
-- the files. Each answer is made whole, every answer must be the same, and
-- it must hold the hexadecimal of the block.
-- The files and the database are in the page cache after the first
-- answer, so this measures the work of the store, not of the disk.
--
-- DIR is where the databases go: a temporary directory unless given. Give
-- a directory on the disk of a store to time the import on that disk.
module RawBlock (rawBlockBench) where

import BenchStore (quiet)
import Control.Monad (forM, unless, void)
import Data.ByteString qualified as B
import Data.ByteString.Builder (lazyByteString, toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (encode, putBE, runPut)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Haskoin
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.BlockHead (BlockHead)
import Haskoin.Store.BlockNode qualified as Store
import Haskoin.Store.Database.Query.Pooled (emptyPool, pooledRead)
import Haskoin.Store.Database.Rocks.Logic (importBlockAt, initBest)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Rocks.Version (checkVersion)
import Haskoin.Store.Database.Rocks.Writer (runWriterReport)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory, withTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Web (rawBlock, rawHex)
import Haskoin.Store.Web.Pieces (rendered)
import System.FilePath ((</>))
import Text.Printf (printf)
import Warpy.Server.Pieces qualified as W

net :: Network 'BtcRegTest
net = btcRegTest

rawBlockBench :: [String] -> IO ()
rawBlockBench args = do
  let number i d = maybe d read (lookup i (zip [0 :: Int ..] args))
      txs = number 0 7000
      reads' = number 1 100
      inDir = case drop 2 args of
        dir : _ -> withTempDirectory dir "haskoin-store-rawblock-"
        [] -> withSystemTempDirectory "haskoin-store-rawblock-"
  inDir $ \dir -> do
    let (funding, full) = blocks txs
    printf "block: %d transactions, %d bytes\n" txs (B.length (encode (fst full)))
    (imported, fromFiles) <- measure reads' (dir </> "files") funding full
    printf "import of the block, with its places in the files: %8.1f ms\n" (imported * 1000)
    report "raw block from the block files" fromFiles
    let hex = encodeUtf8 (encodeHex (encode (fst full)))
    unless (hex `B.isInfixOf` L.toStrict (fst fromFiles)) (fail "the raw block is not the block")
  where
    report :: String -> (L.ByteString, [Double]) -> IO ()
    report what (_, times) = do
      let sorted = sort times
          n = length sorted
          at q = sorted !! min (n - 1) (floor (q * fromIntegral n :: Double))
      printf "%s: median %7.2f ms, 90%% %7.2f ms, %d answers\n" what (at 0.5 * 1000) (at 0.9 * 1000) n

-- | Import the two blocks into a new database that reads their block
-- files, timing the second; then answer its raw block a number of times.
measure ::
  Int ->
  FilePath ->
  (Block 'BtcRegTest, Store.BlockNode) ->
  (Block 'BtcRegTest, Store.BlockNode) ->
  IO (Double, (L.ByteString, [Double]))
measure reads' dir funding full =
  withLayeredReader net 32 (dir </> "db") Nothing Nothing $ \db0 -> do
    checkVersion (\_ -> return ()) db0
    -- the blocks written first, as a node writes them, untimed: the
    -- import only records their places
    writer <- newChainWriter net (dir </> "blocks") maxBlockFileSize
    [atFunding, atFull] <- mapM (\(b, n) -> writeChainBlock writer n.height b) [funding, full]
    reader <- openNodeReader net (dir </> "blocks") >>= either (fail . show) return
    let import' at w (b, n) = void (importBlockAt w b n at)
    let db = db0 {blockFiles = Just reader}
    void (runWriterReport net db quiet initBest)
    void (runWriterReport net db quiet (\w -> import' atFunding w funding))
    start <- getMonotonicTime
    void (runWriterReport net db quiet (\w -> import' atFull w full))
    imported <- subtract start <$> getMonotonicTime
    Just bd <- Q.getBlockHead db (headerHash (fst full).header)
    answers <- forM [1 .. reads'] $ \_ -> answer db bd
    closeBlockReader reader
    case answers of
      (bytes, _) : _
        | all ((== bytes) . fst) answers -> return (imported, (bytes, map snd answers))
      _ -> fail "two answers differ"

-- | The raw block as the route makes it, whole, and how long it took.
answer :: DatabaseReader 'BtcRegTest -> BlockHead -> IO (L.ByteString, Double)
answer db bd = do
  start <- getMonotonicTime
  pages <- rawBlock (pooledRead db emptyPool) bd
  out <- newIORef mempty
  -- read as warpy-server reads the pages of an answer, four ahead, each
  -- written in hexadecimal in the thread that reads it, as warpy does
  (pull, _) <- W.openPieces (W.Pieces mempty mempty mempty 4 (map (>>= fmap Just . rendered . foldMap rawHex) pages))
  let drain = pull >>= maybe (return ()) (\b -> modifyIORef' out (<> lazyByteString b) >> drain)
  drain
  bytes <- toLazyByteString <$> readIORef out
  _ <- return $! L.length bytes
  took <- subtract start <$> getMonotonicTime
  return (bytes, took)

-- | A block whose coinbase has an output for each transaction of the next,
-- and the next.
blocks :: Int -> ((Block 'BtcRegTest, Store.BlockNode), (Block 'BtcRegTest, Store.BlockNode))
blocks n = (funding, full)
  where
    funding = mine net.genesisHeader 1 (coinbaseOf 1 n) []
    fundingTx = coinbaseOf 1 n
    spender i =
      Tx
        1
        [TxIn (OutPoint (txHash fundingTx) (fromIntegral i)) (B.replicate 107 0x51) finalSequence]
        [TxOut (Satoshi 1000) (p2pkh i), TxOut (Satoshi 2000) (p2pkh (i + n))]
        []
        (LockTime 0)
    full = mine (fst funding).header 2 (coinbaseOf 2 1) (map spender [0 .. n - 1])

-- | A script that pays a hash made of a number.
p2pkh :: Int -> B.ByteString
p2pkh i =
  "\x76\xa9\x14" <> B.take 20 (encode (sha256 (runPut (putBE (fromIntegral i :: Word64))))) <> "\x88\xac"

-- | A coinbase at a height with a number of outputs.
coinbaseOf :: BlockHeight -> Int -> Tx 'BtcRegTest
coinbaseOf height outs =
  Tx
    1
    [TxIn nullOutPoint (runPut (putBE height) <> "bench") finalSequence]
    [TxOut (Satoshi 5000) (p2pkh (1000000 + i)) | i <- [0 .. max 1 outs - 1]]
    []
    (LockTime 0)

-- | A block on a parent, with a coinbase in front of the transactions.
mine ::
  BlockHeader ->
  BlockHeight ->
  Tx 'BtcRegTest ->
  [Tx 'BtcRegTest] ->
  (Block 'BtcRegTest, Store.BlockNode)
mine parent height cb txs = (Block header all', Store.BlockNode header height 0)
  where
    prev = headerHash parent
    all' = cb : txs
    merkle = either error id (buildMerkleRoot (map txHash all'))
    candidate = BlockHeader 0x20000000 prev merkle (parent.timestamp + 600) parent.bits
    header = mineHeader candidate
