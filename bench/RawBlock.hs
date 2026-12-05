-- | What the block files of the node change for a raw block: how long the
-- import of a full block takes with the places of its records and without
-- them, and how long the route of a raw block takes to answer from the
-- files and from the database.
--
-- > haskoin-store-bench rawblock [TXS [READS [DIR]]] +RTS -N4
--
-- It builds a regtest database with a block whose coinbase has TXS outputs
-- (7,000), then imports a block of TXS transactions, each spending one of
-- them with an input script of 107 bytes, as a signature and a key take,
-- and paying two outputs: about 1.6 MB, a full block of Bitcoin by its
-- bytes. It does so twice, in two databases: one that reads block files,
-- which the writer of the tests writes first, as a node would
-- ("Haskoin.Store.Integration.BlockWriter"), and whose import records the
-- places of the records ('Haskoin.Store.Logic.importBlockAt'), and one
-- without them, whose import records none ('Haskoin.Store.Logic.importBlock').
--
-- Then it answers the raw block of that block READS times (100) as the
-- route @\/block\/:hash\/raw@ does ('Haskoin.Store.Web.rawBlock'): from
-- the files in the first database, and from the transactions in the
-- second. Each answer is made whole, and the two must be the same bytes.
-- The files and the database are in the page cache after the first
-- answer, so this measures the work of the store, not of the disk.
--
-- DIR is where the databases go: a temporary directory unless given. Give
-- a directory on the disk of a store to time the import on that disk.
module RawBlock (rawBlockBench) where

import Control.Monad (forM, unless, void)
import Data.ByteString qualified as B
import Data.ByteString.Builder (lazyByteString, toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Serialize (encode)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Haskoin
import Haskoin.Store.BlockNode qualified as Store
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Data (BlockData)
import Haskoin.Store.Database.Version (checkVersion)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (emptyPool, pooledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Writer (runWriter)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory, withTempDirectory)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Logic (importBlock, importBlockAt, initBest)
import Haskoin.Store.Web (rawBlock)
import Haskoin.Store.Web.Pieces (toPieces)
import System.FilePath ((</>))
import Warpy.Server.Pieces qualified as W
import Text.Printf (printf)

net :: Network
net = btcRegTest

quiet :: Logger
quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}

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
    (withFiles, fromFiles) <- measure reads' (dir </> "files") True funding full
    (without, fromDb) <- measure reads' (dir </> "plain") False funding full
    printf "import of the block, with its places in the files: %8.1f ms\n" (withFiles * 1000)
    printf "import of the block, without them:                 %8.1f ms\n" (without * 1000)
    report "raw block from the block files" fromFiles
    report "raw block from the database   " fromDb
    unless (fst fromFiles == fst fromDb) (fail "the files and the database answer differently")
  where
    report :: String -> (L.ByteString, [Double]) -> IO ()
    report what (_, times) = do
      let sorted = sort times
          n = length sorted
          at q = sorted !! min (n - 1) (floor (q * fromIntegral n :: Double))
      printf "%s: median %7.2f ms, 90%% %7.2f ms, %d answers\n" what (at 0.5 * 1000) (at 0.9 * 1000) n

-- | Import the two blocks into a new database, which reads block files or
-- not, timing the second; then answer its raw block a number of times.
measure ::
  Int -> FilePath -> Bool -> (Block, Store.BlockNode) -> (Block, Store.BlockNode) -> IO (Double, (L.ByteString, [Double]))
measure reads' dir files funding full =
  withLayeredReader net 20 32 (dir </> "db") True Nothing Nothing Nothing Nothing Nothing Nothing $ \db0 -> do
    checkVersion (\_ -> return ()) db0
    -- the blocks written first, as a node writes them, untimed: the
    -- import only records their places
    (reader, places) <-
      if files
        then do
          writer <- newChainWriter net (dir </> "blocks") maxBlockFileSize
          [atFunding, atFull] <- mapM (\(b, n) -> writeChainBlock writer n.height b) [funding, full]
          r <- openNodeReader net (dir </> "blocks") >>= either (fail . show) return
          return (Just r, (Just atFunding, Just atFull))
        else return (Nothing, (Nothing, Nothing))
    let import' at w (b, n) = void (maybe (importBlock w b n) (importBlockAt w b n) at)
    let db = db0 {blockFiles = reader}
    void (runWriter net db quiet initBest)
    void (runWriter net db quiet (\w -> import' (fst places) w funding))
    start <- getMonotonicTime
    void (runWriter net db quiet (\w -> import' (snd places) w full))
    imported <- subtract start <$> getMonotonicTime
    Just bd <- Q.getBlock db (headerHash (fst full).header)
    answers <- forM [1 .. reads'] $ \_ -> answer db bd
    mapM_ closeBlockReader reader
    case answers of
      (bytes, _) : _
        | all ((== bytes) . fst) answers -> return (imported, (bytes, map snd answers))
      _ -> fail "two answers differ"

-- | The raw block as the route makes it, whole, and how long it took.
answer :: DatabaseReader -> BlockData -> IO (L.ByteString, Double)
answer db bd = do
  start <- getMonotonicTime
  pieces <- rawBlock (pooledRead db emptyPool) bd
  out <- newIORef mempty
  -- read as warpy-server reads the pieces of an answer, four ahead
  (pull, _) <- W.openPieces =<< toPieces 4 pieces
  let drain = pull >>= maybe (return ()) (\b -> modifyIORef' out (<> lazyByteString b) >> drain)
  drain
  bytes <- toLazyByteString <$> readIORef out
  _ <- return $! L.length bytes
  took <- subtract start <$> getMonotonicTime
  return (bytes, took)

-- | A block whose coinbase has an output for each transaction of the next,
-- and the next.
blocks :: Int -> ((Block, Store.BlockNode), (Block, Store.BlockNode))
blocks n = (funding, full)
  where
    funding = mine net.genesisHeader 1 (coinbaseOf 1 n) []
    fundingTx = coinbaseOf 1 n
    spender i =
      Tx
        1
        [TxIn (OutPoint (txHash fundingTx) (fromIntegral i)) (B.replicate 107 0x51) maxBound]
        [TxOut 1000 (p2pkh i), TxOut 2000 (p2pkh (i + n))]
        []
        0
    full = mine (fst funding).header 2 (coinbaseOf 2 1) (map spender [0 .. n - 1])

-- | A script that pays a hash made of a number.
p2pkh :: Int -> B.ByteString
p2pkh i = "\x76\xa9\x14" <> B.take 20 (encode (sha256 (encode (fromIntegral i :: Word64)))) <> "\x88\xac"

-- | A coinbase at a height with a number of outputs.
coinbaseOf :: BlockHeight -> Int -> Tx
coinbaseOf height outs =
  Tx
    1
    [TxIn nullOutPoint (encode height <> "bench") maxBound]
    [TxOut 5000 (p2pkh (1000000 + i)) | i <- [0 .. max 1 outs - 1]]
    []
    0

-- | A block on a parent, with a coinbase in front of the transactions.
mine :: BlockHeader -> BlockHeight -> Tx -> [Tx] -> (Block, Store.BlockNode)
mine parent height cb txs = (Block header all', Store.BlockNode header height 0)
  where
    prev = headerHash parent
    all' = cb : txs
    merkle = either error id (buildMerkleRoot (map txHash all'))
    candidate = BlockHeader 0x20000000 prev merkle (parent.timestamp + 600) parent.bits
    header = mineHeader candidate
