-- | What validation costs the import of a full block, and where the time
-- goes.
--
-- > haskoin-store-bench validate [TXS [CHAIN [DIR]]] +RTS -N4
--
-- It makes a regtest chain of 102 blocks: block 1, whose coinbase pays TXS
-- outputs (7,000) to one key; a hundred blocks with a coinbase alone, so
-- that those outputs can be spent; and block 102, with TXS transactions
-- that each spend one of them with a real signature and pay two outputs.
-- On Bitcoin the coins are locked to the hash of a key in a witness
-- program (P2WPKH), and the block is about 1.56 MB and 3.9 million units
-- of weight, a full block; on Bitcoin Cash to the hash of a key (P2PKH),
-- and the block is the 1.58 MB of @haskoin-store-bench rawblock@ with
-- signatures that verify. CHAIN is @btc@ (the default) or @bch@.
--
-- The first 101 blocks are imported without validation. Block 102 is then
-- imported into a database of its own for each of these, with the block
-- files as a store has them:
--
-- * __not validated__: the import as it was before the store validated;
-- * __validated__, with the script checks on threads bound to the cores,
--   as sparks, and in one thread
--   ('Haskoin.Store.Validate.ScriptThreads');
-- * __validated, from the mempool__: every transaction of the block is
--   in the script cache, as when the store saw them all before the block;
-- * __buried__: the tip of the headers is 101 blocks above the block, so
--   that the rule of hybrid validation runs no script.
--
-- For each it prints the time of the import and of its stages. What no
-- stage counts is the block files: the two records and the two syncs.
--
-- The network is the regtest with one change: BIP 30 is not checked, as
-- it is not on the main networks above their anchors. On a regtest the
-- node checks it for every block, and the import then looks up every
-- output that the block makes.
--
-- DIR is where the databases go: a temporary directory unless given. Give
-- a directory on the disk of a store to time the syncs on that disk.
module Validate (validateBench) where

import Control.Monad (forM_, void)
import Data.ByteString qualified as B
import Data.List (find, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import GHC.Clock (getMonotonicTime)
import Haskoin
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.BlockFiles (blockFilesConfig, closeStoreBlocks)
import Haskoin.Store.Database.BlockIndex (openStoreBlockFiles)
import Haskoin.Store.Database.Migrate (upgradeDatabase)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Writer (BatchReport (..), BlockTimes (..), ReadTimes (..), runWriter, runWriterReport)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory, withTempDirectory)
import Haskoin.Store.Logic (acceptBlock, importBlock, initBest)
import Haskoin.Store.Validate
import Haskoin.Store.Validate.ScriptCache (remember)
import Haskoin.Validation (ChainContext (..))
import Haskoin.Validation.BitcoinCashNode.Transaction (txIdKey)
import Haskoin.Validation.BitcoinCore.Block (blockWitnessMerkleRoot, coinbaseHeightPrefix)
import System.FilePath ((</>))
import Text.Printf (printf)

quiet :: Logger
quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}

-- | The regtest of a chain, without the check of BIP 30 on Bitcoin: the
-- block of BIP 34 is taken to be in the chain, as on the main network.
network :: String -> Network
network = \case
  "bch" -> bchRegTest
  _ -> btcRegTest {bip34Hash = Just (headerHash btcRegTest.genesisHeader)}

-- | How block 102 is imported.
data How
  = NotValidated
  | Validated !ScriptThreads
  | FromMempool
  | Buried
  deriving (Eq, Show)

validateBench :: [String] -> IO ()
validateBench args = do
  let txs = maybe 7000 read (lookup 0 (zip [0 :: Int ..] args))
      net = network (fromMaybe "btc" (lookup 1 (zip [0 :: Int ..] args)))
      inDir = case drop 2 args of
        dir : _ -> withTempDirectory dir "haskoin-store-validate-"
        [] -> withSystemTempDirectory "haskoin-store-validate-"
  start <- getMonotonicTime
  let chain = blocks net txs
      (full, _) = last chain
  signed <- subtract start <$> (B.length (encode full) `seq` getMonotonicTime)
  printf "network %s; block: %d transactions, %d inputs, %d bytes" net.name txs txs (B.length (encode full))
  printf " (made and signed in %.1f s)\n" signed
  putStrLn . concat $
    printf "%-34s" ("milliseconds" :: String)
      : [printf " %8s" c | c <- ["total", "prepare", "read", "rules", "scripts", "apply", "write", "files" :: String]]
  inDir $ \dir ->
    forM_ (zip [0 :: Int ..] hows) $ \(i, how) -> do
      (total, times, work) <- measure net (dir </> show i) chain how
      let ms x = x * 1000 :: Double
          rules = maybe 0 (.rulesTime) work
          scripts = maybe 0 (.scriptsTime) work
          counted = times.prepare + times.prefetch + rules + scripts + times.apply + times.write
      printf
        "%-34s %8.1f %8.1f %8.1f %8.1f %8.1f %8.1f %8.1f %8.1f"
        (name how)
        (ms total)
        (ms times.prepare)
        (ms times.reads.unspentReads)
        (ms rules)
        (ms scripts)
        (ms times.apply)
        (ms times.write)
        (ms (total - counted))
      forM_ work $ \w -> printf "  %d scripts run, %d from the cache" w.scripts w.cached
      printf "\n"
  where
    hows = [NotValidated, Validated BoundThreads, Validated Sparks, Validated OneThread, FromMempool, Buried]
    name :: How -> String
    name = \case
      NotValidated -> "not validated"
      Validated BoundThreads -> "validated, threads on the cores"
      Validated Sparks -> "validated, sparks"
      Validated OneThread -> "validated, one thread"
      FromMempool -> "validated, all from the mempool"
      Buried -> "buried: no script"

-- | Import the chain into a new database, the last block as said, and say
-- how long that block took, the times of its stages, and the work of its
-- validation if it was validated.
measure :: Network -> FilePath -> [(Block, BlockNode)] -> How -> IO (Double, BlockTimes, Maybe Work)
measure net dir chain how =
  withLayeredReader net 20 32 (dir </> "db") True Nothing Nothing Nothing Nothing Nothing Nothing $ \db0 -> do
    upgradeDatabase (\_ -> return ()) db0
    db <- openStoreBlockFiles (\_ -> return ()) (blockFilesConfig net (dir </> "blocks")) db0
    void (runWriter net db quiet initBest)
    forM_ (init chain) $ \(b, n) -> runWriter net db quiet (\w -> importBlock w b n)
    let (full, node) = last chain
        -- the tip of the headers: the last block, or a node 101 blocks above
        -- it, so that the hybrid rule takes the block as buried
        tip = case how of
          Buried -> BlockNode {header = node.header, height = node.height + 101, work = node.work, skip = node.skip}
          _ -> node
        threads = case how of
          Validated t -> t
          _ -> BoundThreads
    v <- newValidation net defaultValidationConfig {threads} (headersOf chain tip)
    case how of
      FromMempool -> forM_ (drop 1 full.txs) (\t -> remember v.cache t 1)
      _ -> return ()
    start <- getMonotonicTime
    (_, report) <- runWriterReport net db quiet $ \w -> case how of
      NotValidated -> importBlock w full node
      _ -> acceptBlock v FromNetwork w full node
    total <- subtract start <$> getMonotonicTime
    totals <- readTotals v
    mapM_ closeStoreBlocks db.blockFiles
    times <- maybe (fail "the batch has no times") return report.block
    return (total, times, if how == NotValidated then Nothing else totals.lastBlock)

-- | The headers of the benchmark: where its chain stands for a child of
-- each of its blocks, and a tip node.
headersOf :: [(Block, BlockNode)] -> BlockNode -> ChainFacts
headersOf chain tip =
  ChainFacts
    { contextAfter = \prev _ -> return $ case Map.lookup prev table of
        Nothing -> Left "not a block of the benchmark"
        Just n ->
          Right
            ChainContext
              { height = n.height + 1,
                medianTimePast = n.header.timestamp,
                medianTimeAt = const Nothing
              },
      tipNode = return tip
    }
  where
    table = Map.fromList [(headerHash n.header, n) | (_, n) <- chain]

-- | The chain: block 1 that pays an output for each transaction to come, a
-- hundred blocks of a coinbase alone, and the full block.
blocks :: Network -> Int -> [(Block, BlockNode)]
blocks net n = funding : (empties <> [full])
  where
    key = fromMaybe (error "no key") (decodeSecKey (B.replicate 32 7))
    hash = pubKeyHash (derivePublicKey (wrapSecKey True key))
    segwit = net.chain == Bitcoin
    paid = if segwit then PayWitnessPKHash hash else PayPKHash hash
    script
      | segwit = "\x00\x14" <> encode hash
      | otherwise = "\x76\xa9\x14" <> encode hash <> "\x88\xac"
    fundingTx = coinbaseOf 1 [TxOut 5000 script | _ <- [1 .. max 1 n]]
    funding = mine net net.genesisHeader 1 fundingTx []
    empties = drop 1 (scanl next funding [2 .. 101])
    next (b, _) h = mine net b.header h (coinbaseOf h [TxOut 5000 script]) []
    spender i =
      let coin = OutPoint (txHash fundingTx) (fromIntegral i)
          unsigned = Tx 1 [TxIn coin "" maxBound] [TxOut 1000 script, TxOut 2000 script] [] 0
       in either error id (signTx net unsigned [SigInput paid 5000 coin sigHashAll Nothing] [key])
    spenders = map spender [0 .. n - 1]
    -- Bitcoin Cash wants the transactions of a block in the order of
    -- their ids
    ordered
      | net.chain == BitcoinCash = sortOn (txIdKey . txHash) spenders
      | otherwise = spenders
    lastCoinbase
      | segwit = committing (coinbaseOf 102 [TxOut 5000 script]) ordered
      | otherwise = coinbaseOf 102 [TxOut 5000 script]
    full = mine net (fst (last empties)).header 102 lastCoinbase ordered

-- | A coinbase with the commitment to the witnesses of these transactions
-- as its last output, and the 32 bytes that go with it as its witness
-- (BIP 141).
committing :: Tx -> [Tx] -> Tx
committing cb txs = Tx cb.version cb.inputs (cb.outputs <> [TxOut 0 commitment]) [[reserved]] cb.locktime
  where
    reserved = B.replicate 32 0
    -- the root counts the coinbase as zeros, whatever it holds
    root = blockWitnessMerkleRoot (Block btcRegTest.genesisHeader (cb : txs))
    commitment = B.pack [0x6a, 0x24, 0xaa, 0x21, 0xa9, 0xed] <> encode (doubleSHA256 (encode root <> reserved))

-- | A coinbase at a height with these outputs: its input script starts
-- with the height, as BIP 34 asks.
coinbaseOf :: BlockHeight -> [TxOut] -> Tx
coinbaseOf height outs = Tx 1 [TxIn nullOutPoint (coinbaseHeightPrefix height <> "bench") maxBound] outs [] 0

-- | A block on a parent, with a coinbase in front of the transactions.
mine :: Network -> BlockHeader -> BlockHeight -> Tx -> [Tx] -> (Block, BlockNode)
mine net parent height cb txs = (Block header all', BlockNode header height 0 prev)
  where
    prev = headerHash parent
    all' = cb : txs
    merkle = either error id (buildMerkleRoot (map txHash all'))
    candidate = BlockHeader 0x20000000 prev merkle (parent.timestamp + 600) parent.bits
    header = fromMaybe (error "no nonce") (find (isValidPOW net) (map candidate [0 ..]))
