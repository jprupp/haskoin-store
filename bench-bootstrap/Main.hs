-- |
-- Module      : Main
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- @bootstrap-chain@: writes the @blocks@ folder of a made-up regtest node
-- of Bitcoin, sized by its arguments, for the measures of the bootstrap
-- build (@docs\/bootstrap.md@, "Measured").
--
-- Why: the largest chains on a development machine are small, and the
-- bootstrap is built for 900 GB. This writes block and undo files of any
-- size, in the format of Bitcoin Core (through the writers of
-- haskoin-core), from a counter alone: two runs with the same arguments
-- write the same bytes.
--
-- The chain. Every header has the work of regtest, so that the header
-- chain of haskoin-core takes it. A block has a coinbase and a given count
-- of transactions; each spends two outputs, the oldest that are free, and
-- makes three: two that later transactions spend and one that nothing
-- ever spends. So the set of unspent outputs grows by one for each
-- transaction, and each output pays to a hash of its own, as most
-- addresses of a real chain are used once. A coinbase has 200 outputs,
-- which are free 100 blocks later: the blocks are full once enough of
-- them are. The signatures are random bytes of the size of a real one: the
-- bootstrap runs no script. Files roll at 128 MiB, as the node's.
--
-- Two more commands measure a fold of the tip layer (@docs\/tip-layer.md@,
-- "The fold") on such a chain, once it is bootstrapped: @fold-prepare@
-- takes over and imports the blocks above the end height, without
-- validation; @fold@ folds so many of them, in a process of its own, and
-- prints its seconds and the most memory of the process.
--
-- @block-read@ times the transactions of a block, as the routes
-- @\/transactions\/block\/:hash@ and its raw form read them
-- ('Haskoin.Store.Common.getBlockTransactions',
-- 'Haskoin.Store.Common.getBlockTxBytes'), against the reads by key of
-- before, for the largest settled block and the largest block of the tip
-- layer of a store that @fold-prepare@ left: the median of so many rounds,
-- and the read calls of the process for one (@syscr@ of
-- @\/proc\/self\/io@). The JSON and the bytes of both must be the same.
-- It then times @\/transactions?txids=@ ('Haskoin.Store.Common.getTransactions')
-- for 1,000 and for 6,000 transactions of the settled block, whose JSON
-- must be that of the same transactions read once.
--
-- The histories of busy addresses (@docs\/settled-api.md@, "The history of
-- an address"): @busy@ writes a chain as the first command does, but for
-- the outputs of its transactions. The third output of every transaction
-- pays one address, so that address has a transaction for each of the
-- chain; the first two pay two of ten other addresses, which then share
-- most of their transactions. @bootstrap@ bootstraps a store from such a
-- folder without a node, as a test does, and @address-read@ times the
-- history of the busy address and of the ten, at offsets of 0 to 50,000,
-- and the count of their transactions
-- ('Haskoin.Store.Common.getAddressesTxs',
-- 'Haskoin.Store.Common.getAddressesTxCount'), through the queries of a
-- request, with the read calls of the process. It prints a digest of each
-- answer: the answers of two builds of the store are compared by them.
module Main (main) where

import Control.Exception (bracket, evaluate)
import Control.Monad (foldM, foldM_, forM, forM_, unless, when)
import Data.Aeson.Encoding (encodingToLazyByteString, list)
import Data.List (isPrefixOf, sort)
import Data.Maybe (catMaybes)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.ByteString.Builder (toLazyByteString, word64LE)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Sequence (Seq, ViewL (..), (|>))
import Data.Sequence qualified as Seq
import Data.Serialize qualified as S
import Data.Word (Word32, Word64)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    buildMerkleRoot,
    decodeCompact,
    headerHash,
    scriptToAddressBS,
    sha256,
    txHash,
  )
import GHC.Clock (getMonotonicTime)
import Haskoin.Store.BlockNode qualified as Store
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap qualified as Bootstrap
import Haskoin.Store.Common (Limits (..), StoreRead (..), blockBytePieces, blockTxPieces, getTransactions)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Data (BlockData (..))
import Database.RocksDB.Query (retrieve)
import Haskoin.Store.Database.Types (BlockFileVal (..), BlockMode (..), BlockModeKey (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (emptyPool)
import Haskoin.Store.Database.Query.Settled (settledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.Database.Writer (runWriter)
import Haskoin.Store.Logic (importBlockAt)
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    Survey (..),
    openBlocksFolder,
    surveyFolder,
    withNodeFile,
  )
import Haskoin.Store.Settled.Generations (closeGenerations, generationAt, newGenerations)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..))
import Haskoin.Store.Settled.Join (baseBytes, recentBytes)
import Haskoin.Store.Settled.Read (Generation (..))
import Haskoin.Store.Settled.Read.Confirmed (Confirmed (..))
import Haskoin.Store.Settled.Read.Index (Index (..))
import Haskoin.Store.TipLayer.Fold (finishJoin, foldStore, prepareJoin)
import Haskoin.Store.TipLayer.Start (takeOver)
import Haskoin.Util.Marshal (MarshalJSON (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlocks)
import Haskoin.Store.NodeFiles (Place (..), blockRecordBytes, readBlock, undoRecordBytes)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))
import System.IO (Handle, IOMode (WriteMode), hClose, hPutStrLn, openBinaryFile, stderr)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | An output that a later transaction can spend.
data Coin = Coin
  { outpoint :: !OutPoint,
    value :: !Word64,
    script :: !ByteString,
    height :: !Word32,
    coinbase :: !Bool
  }

-- | What the writer keeps from block to block.
data Chain = Chain
  { -- | the outputs that are free to spend, the oldest first
    free :: !(Seq Coin),
    -- | the coinbases, which are free 100 blocks after theirs
    young :: !(Seq Coin),
    previous :: !BlockHash,
    -- | the counter that every made-up value comes from
    counter :: !Word64
  }

-- | The files being written.
data Files = Files
  { folder :: !FilePath,
    number :: !(IORef Int),
    size :: !(IORef Int),
    blocks :: !(IORef Handle),
    undo :: !(IORef Handle)
  }

main :: IO ()
main =
  getArgs >>= \case
    [path, blockCount, perBlock] | Just n <- readMaybe blockCount, Just t <- readMaybe perBlock -> run Spread path n t
    ["busy", path, blockCount, perBlock]
      | Just n <- readMaybe blockCount, Just t <- readMaybe perBlock -> run Busy path n t
    ["bootstrap", store, node, margin] | Just m <- readMaybe margin -> bootstrapStore store node m
    ["address-read", store, rounds] | Just n <- readMaybe rounds -> addressRead store n
    ["fold-prepare", store, node] -> foldPrepare store node
    ["fold", store, blockCount] | Just n <- readMaybe blockCount -> foldMeasure store n
    ["join", store] -> joinMeasure store
    ["block-read", store, rounds] | Just n <- readMaybe rounds -> blockRead store n
    _ ->
      die . unlines $
        [ "usage: bootstrap-chain FOLDER BLOCKS TRANSACTIONS-A-BLOCK",
          "       bootstrap-chain busy FOLDER BLOCKS TRANSACTIONS-A-BLOCK",
          "       bootstrap-chain bootstrap STORE-FOLDER NODE-BLOCKS-FOLDER MARGIN",
          "       bootstrap-chain address-read STORE-FOLDER ROUNDS",
          "       bootstrap-chain fold-prepare STORE-FOLDER NODE-BLOCKS-FOLDER",
          "       bootstrap-chain fold STORE-FOLDER BLOCKS",
          "       bootstrap-chain join STORE-FOLDER",
          "       bootstrap-chain block-read STORE-FOLDER ROUNDS"
        ]

-- | The database of a bootstrapped store (the folder of its network, with
-- @db@ and @settled@), which reads the blocks in the node's folder that
-- it records, and that folder.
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

quiet :: Logger
quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}

-- | Takes over from the bootstrap, and imports the blocks of the node's
-- folder above its end height, without validation, with the places of
-- their records, as the follower of a store imports them.
foldPrepare :: FilePath -> FilePath -> IO ()
foldPrepare store node = do
  folder <- openBlocksFolder btcRegTest node
  survey <- either (die . show) pure =<< surveyFolder 2 folder
  let chain = chainBlocks (bestChain survey.tree survey.pairing)
  withStore store $ \db _ -> do
    taken <-
      runWriter btcRegTest db quiet (`takeOver` (store </> "settled")) >>= maybe (die "nothing to take over") pure
    top <- Q.getBlock db taken.hash >>= maybe (die "no block of the end height") pure
    started <- getMonotonicTime
    let next work b = do
          raw <- withNodeFile folder BlockFile b.block.place.file $ \file ->
            readBlock folder.key file b.block.place b.block.hash
          block <- either die pure raw
          let work' = work + Store.headerWork block.header
              n = Store.BlockNode block.header b.block.height work'
              places = BlockFileVal {block = b.block.place, undo = b.undo}
          _ <- runWriter btcRegTest db quiet (\w -> importBlockAt w block n places)
          pure work'
    foldM_ next top.work [b | b <- chain, b.block.height > taken.height]
    done <- getMonotonicTime
    hPutStrLn stderr (printf "imported the blocks above %d in %.1f s" taken.height (done - started))

-- | Times the transactions of the largest settled block and of the
-- largest block of the tip layer, read once and read by key: see the head
-- of the module.
blockRead :: FilePath -> Int -> IO ()
blockRead store rounds = withStore store $ \db blocks -> do
  now <- Q.getSettled db >>= maybe (die "no settled files") pure
  gens <- newGenerations btcRegTest (store </> "settled") blocks
  generation <- generationAt gens now.generation
  best <- Q.getBestBlock db >>= maybe (die "no best block") pure
  top <- Q.getBlock db best >>= maybe (die "no best block data") pure
  let q = settledRead generation now.height db emptyPool
      count h = maybe 0 (\e -> e.txCount) (generation.chain.entryAt h)
      settledTop = snd (maximum [(count h, h) | h <- [1 .. now.height]])
  settledBlock <- blockAt q settledTop
  tips <- mapM (blockAt q) [now.height + 1 .. top.height]
  let tipBlock = snd (maximum [(length b.txs, b) | b <- tips])
  forM_ [("settled", settledBlock), ("tip layer", tipBlock)] $ \(name, b) -> do
    let byKey = concat <$> mapM snd (blockTxPieces q 100 b)
        once = concat <$> (mapM snd =<< q.getBlockTransactions 100 b)
        rawByKey = concat <$> mapM snd (blockBytePieces q 100 b)
        rawOnce = concat <$> (mapM snd =<< q.getBlockTxBytes 100 b)
    hPutStrLn stderr (printf "%s block at %d: %d transactions" name b.height (length b.txs))
    bOnce <- measure "JSON, read once" (json <$> once)
    dOnce <- measure "raw, read once" (B.concat <$> rawOnce)
    aByKey <- measure "JSON, by key" (json <$> byKey)
    cByKey <- measure "raw, by key" (B.concat <$> rawByKey)
    hPutStrLn stderr (printf "  %d bytes of JSON, %d raw" (B.length aByKey) (B.length cByKey))
    when (aByKey /= bOnce || cByKey /= dOnce) (die ("the reads differ for the " <> name <> " block"))
  -- the route /transactions?txids= on the settled block: one request for
  -- so many of its transactions, read by key; the JSON must be that of
  -- the same transactions read once
  hPutStrLn stderr "settled block, /transactions?txids= (getTransactions):"
  whole <- concat <$> (mapM snd =<< q.getBlockTransactions 100 settledBlock)
  forM_ [1000, 6000] $ \n -> do
    found <- measure (printf "%d txids" n) (json . catMaybes <$> getTransactions q (take n settledBlock.txs))
    when (found /= json (take n whole)) (die (printf "the transactions of %d ids differ" n))
  closeGenerations gens
  where
    json = BL.toStrict . encodingToLazyByteString . list (marshalEncoding btcRegTest)
    line what (reads', times) = printf "  %-22s %10.1f ms %8d read calls" (what :: String) (median times) reads'
    measure what act = do
      (x, reads', times) <- timed rounds act
      hPutStrLn stderr (line what (reads', times))
      pure x
    blockAt q h = do
      hashes <- q.getBlocksAtHeight h
      case hashes of
        hash : _ -> q.getBlock hash >>= maybe (die ("no block at " <> show h)) pure
        [] -> die ("no block at " <> show h)
    -- the result of an action, the read calls of its first run, and the
    -- milliseconds of each run
    timed n act = do
      before <- readCalls
      first' <- act >>= \x -> B.length x `seq` pure x
      after <- readCalls
      times <- forM [1 .. n] $ \_ -> do
        started <- getMonotonicTime
        x <- act
        _ <- evaluate (B.length x)
        done <- getMonotonicTime
        pure ((done - started) * 1000)
      pure (first', after - before, times :: [Double])

-- | The median of times.
median :: [Double] -> Double
median xs = case drop (length xs `div` 2) (sort xs) of
  x : _ -> x
  [] -> 0

-- | The read calls of the process so far (@syscr@ of @\/proc\/self\/io@).
readCalls :: IO Int
readCalls = do
  io <- readFile "/proc/self/io"
  length io `seq` pure (sum [read n | l <- lines io, ["syscr:", n] <- [words l]])

-- | Bootstraps a store in a folder (@db@ and @settled@, as 'withStore'
-- reads them) from a folder of block files, without a node: the coins are
-- not compared with anyone's, as in a test.
bootstrapStore :: FilePath -> FilePath -> Int -> IO ()
bootstrapStore store node margin = do
  -- the block index of a node that does not run: the bootstrap reads only
  -- the names of its files
  let index = node </> "index"
  there <- doesDirectoryExist index
  unless there $ do
    createDirectoryIfMissing True index
    B.writeFile (index </> "MANIFEST-000002") "manifest"
    B.writeFile (index </> "000003.log") "log"
  started <- getMonotonicTime
  result <-
    Bootstrap.bootstrap
      Bootstrap.Settings
        { net = btcRegTest,
          source = Bootstrap.StillFolder SharedFolder {blocks = node, index},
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
      (\_ -> pure ())
  handOver <- either (die . Bootstrap.describeFailure) pure result
  done <- getMonotonicTime
  hPutStrLn stderr (printf "bootstrapped to height %d in %.1f s" handOver.height (done - started))

-- | Times the history and the count of transactions of the busy address
-- and of the ten shared ones of a chain of @busy@, through the queries of
-- a request: see the head of the module. A store that the bootstrap left
-- takes over first, with nothing in its tip layer.
addressRead :: FilePath -> Int -> IO ()
addressRead store rounds = withStore store $ \db blocks -> do
  _ <- runWriter btcRegTest db quiet (`takeOver` (store </> "settled"))
  now <- Q.getSettled db >>= maybe (die "no settled files") pure
  gens <- newGenerations btcRegTest (store </> "settled") blocks
  generation <- generationAt gens now.generation
  busy <- addressOf busyScript
  shared <- mapM (addressOf . sharedScript) [0 .. 9]
  let q = settledRead generation now.height db emptyPool
      page offset = Limits {limit = 100, offset, start = Nothing}
  forM_ [("1 address", [busy]), ("10 addresses", shared)] $ \(name, as) -> do
    hPutStrLn stderr (name <> ":")
    forM_ [0, 1000, 10000, 50000] $ \offset ->
      measure (printf "page at offset %d" offset) (show <$> q.getAddressesTxs as (page offset))
    measure "count of transactions" (show <$> q.getAddressesTxCount as)
  closeGenerations gens
  where
    addressOf script = either (die . ("no address: " <>)) pure (scriptToAddressBS btcRegTest script)
    measure :: String -> IO String -> IO ()
    measure what act = do
      before <- readCalls
      first' <- act >>= \x -> evaluate (length x) >> pure x
      after <- readCalls
      times <- forM [1 .. rounds] $ \_ -> do
        started <- getMonotonicTime
        x <- act
        _ <- evaluate (length x)
        done <- getMonotonicTime
        pure ((done - started) * 1000)
      let digest = B.take 6 (S.encode (sha256 (B8.pack first')))
      hPutStrLn stderr $
        printf "  %-26s %10.1f ms %8d read calls  answer %s" what (median times) (after - before)
          (concatMap (printf "%02x") (B.unpack digest) :: String)

-- | The peak of the resident set of the process, as the system says it.
peakMemory :: IO String
peakMemory = do
  status <- readFile "/proc/self/status"
  pure (unwords [line | line <- lines status, "VmHWM" `isPrefixOf` line])

-- | Joins the recent settled files into a new base, and prints the
-- seconds of the join, the bytes joined and the most memory of the
-- process.
joinMeasure :: FilePath -> IO ()
joinMeasure store = withStore store $ \db blocks -> do
  now <- Q.getSettled db >>= maybe (die "no settled files") pure
  gens <- newGenerations btcRegTest (store </> "settled") blocks
  generation <- generationAt gens now.generation
  let manifest = generation.index.manifest
  started <- getMonotonicTime
  names <- prepareJoin (store </> "settled") now generation.index
  new <- finishJoin btcRegTest db quiet names
  done <- getMonotonicTime
  closeGenerations gens
  peak <- peakMemory
  hPutStrLn stderr $
    printf "joined %d bytes of base and %d of recent (generation %d) in %.1f s; %s"
      (baseBytes manifest) (recentBytes manifest) new.generation (done - started) peak

-- | Folds so many blocks of the tip layer, and prints the seconds of the
-- fold and the most memory of the process (its resident set, which
-- counts RocksDB too).
foldMeasure :: FilePath -> Word32 -> IO ()
foldMeasure store count = withStore store $ \db _ -> do
  now <- Q.getSettled db >>= maybe (die "no settled files") pure
  started <- getMonotonicTime
  new <- foldStore btcRegTest db quiet (store </> "settled") (now.height + count) (\_ -> pure ())
  done <- getMonotonicTime
  peak <- peakMemory
  hPutStrLn stderr $
    printf "folded %d blocks, from %d to %d (generation %d), in %.1f s; %s" count now.height new.height new.generation
      (done - started) peak

-- | Whom the outputs of the transactions pay.
data Payees
  = -- | each output an address of its own
    Spread
  | -- | the third output the busy address, the first two two of the ten
    -- others ('busyScripts')
    Busy

run :: Payees -> FilePath -> Int -> Int -> IO ()
run payees path count perBlock = do
  createDirectoryIfMissing True path
  -- a key of zeros masks nothing: the writers of haskoin-core do not mask
  B.writeFile (path </> "xor.dat") (B.replicate 8 0)
  files <- Files path <$> newIORef 0 <*> newIORef 0 <*> (open "blk" 0 >>= newIORef) <*> (open "rev" 0 >>= newIORef)
  let net = btcRegTest
      first = Block net.genesisHeader [net.genesisTx]
  append files (blockRecordBytes net.magic first) Nothing
  let start = Chain {free = Seq.empty, young = Seq.empty, previous = headerHash net.genesisHeader, counter = 0}
  _ <- foldM (step payees net files perBlock) start [1 .. fromIntegral count]
  readIORef files.blocks >>= hClose
  readIORef files.undo >>= hClose
  where
    open kind n = openBinaryFile (path </> printf "%s%05d.dat" (kind :: String) (n :: Int)) WriteMode

-- | Writes one block and its undo record.
step :: Payees -> Network -> Files -> Int -> Chain -> Word32 -> IO Chain
step payees net files perBlock chain height = do
  let reward = 5000000000
      -- the coinbases of 100 blocks ago become free
      (matured, young) = Seq.spanl (\c -> c.height + 100 <= height) chain.young
      pool = chain.free <> matured
      coinbaseTx =
        Tx
          { version = 2,
            inputs = [TxIn (OutPoint zero maxBound) (S.encode height <> "bootstrap-chain") maxBound],
            outputs = [TxOut (reward `div` 200) (payTo (bytes (chain.counter + i))) | i <- [0 .. 199]],
            witness = [],
            locktime = 0
          }
      made =
        Seq.fromList
          [ Coin (OutPoint (txHash coinbaseTx) i) out.value out.script height True
          | (i, out) <- zip [0 ..] coinbaseTx.outputs
          ]
      (txs, spent, free, counter) = transactions payees perBlock height pool (chain.counter + 200)
      block = Block (mined net chain.previous height (coinbaseTx : txs)) (coinbaseTx : txs)
      undoData = [[Utxo (TxOut c.value c.script) c.height c.coinbase | c <- pair] | pair <- spent]
  append files (blockRecordBytes net.magic block) (Just (undoRecordBytes net.magic chain.previous undoData))
  when (height `mod` 100 == 0) (hPutStrLn stderr ("block " <> show height))
  pure Chain {free, young = young <> made, previous = headerHash block.header, counter}
  where
    zero = "0000000000000000000000000000000000000000000000000000000000000000"

-- | So many transactions of a block: each spends the two oldest free
-- outputs, when there are two, and makes three. Gives them, what each
-- spends, the outputs that are free after them, and the counter.
transactions :: Payees -> Int -> Word32 -> Seq Coin -> Word64 -> ([Tx], [[Coin]], Seq Coin, Word64)
transactions payees perBlock height = go perBlock [] []
  where
    go 0 txs spent pool counter = (reverse txs, reverse spent, pool, counter)
    go n txs spent pool counter = case Seq.viewl pool of
      a :< rest | b :< left <- Seq.viewl rest ->
        let total = a.value + b.value
            -- the third output keeps 546 satoshis for ever, and 1,000 are
            -- the fee
            share = (total - 1546) `div` 2
            scripts = case payees of
              Spread -> [payTo (bytes (counter + i)) | i <- [0, 1, 2]]
              Busy -> busyScripts counter
            tx =
              Tx
                { version = 2,
                  inputs = [TxIn c.outpoint (signature (counter + 3 + i)) maxBound | (i, c) <- zip [0 ..] [a, b]],
                  outputs = [TxOut amount script | (amount, script) <- zip [share, share, 546] scripts],
                  witness = [],
                  locktime = 0
                }
            txid = txHash tx
            coin i script = Coin (OutPoint txid i) share script height False
            -- the third output is never spent
            back = left |> coin 0 (scripts !! 0) |> coin 1 (scripts !! 1)
         in if share < 1000
              then (reverse txs, reverse spent, pool, counter)
              else go (n - 1 :: Int) (tx : txs) ([a, b] : spent) back (counter + 5)
      _ -> (reverse txs, reverse spent, pool, counter)

-- | A header for these transactions that has the work of regtest: the
-- first nonce that does.
mined :: Network -> BlockHash -> Word32 -> [Tx] -> BlockHeader
mined net previous height txs = go 0
  where
    -- a block has a coinbase, so the list is never empty and has a root
    root = either (const net.genesisHeader.merkle) id (buildMerkleRoot (map txHash txs))
    bits = net.genesisHeader.bits
    target = fst (decodeCompact bits)
    go nonce =
      let header = BlockHeader 0x20000000 previous root (net.genesisHeader.timestamp + 600 * height) bits nonce
       in if hashValue (headerHash header) <= target then header else go (nonce + 1)
    hashValue :: BlockHash -> Integer
    hashValue = B.foldr' (\byte n -> n * 256 + fromIntegral byte) 0 . S.encode

-- | The scripts of the three outputs of the transaction of a counter, for
-- a chain of busy addresses: the first two pay two of the ten shared
-- addresses, the third the busy one.
busyScripts :: Word64 -> [ByteString]
busyScripts counter = [sharedScript (n `mod` 10), sharedScript ((n + 3) `mod` 10), busyScript]
  where
    n = counter `div` 5

-- | The script of the busy address.
busyScript :: ByteString
busyScript = payTo (bytes maxBound)

-- | The script of one of the ten shared addresses.
sharedScript :: Word64 -> ByteString
sharedScript i = payTo (bytes (maxBound - 1 - i))

-- | 32 bytes made from a counter.
bytes :: Word64 -> ByteString
bytes = S.encode . sha256 . BL.toStrict . toLazyByteString . word64LE

-- | A script that pays to the hash of a public key, the hash made up.
payTo :: ByteString -> ByteString
payTo seed = B.pack [0x76, 0xa9, 20] <> B.take 20 seed <> B.pack [0x88, 0xac]

-- | Bytes of the size of a signature and a public key, pushed.
signature :: Word64 -> ByteString
signature n =
  mconcat
    [ B.singleton 72,
      B.take 72 (B.concat (replicate 3 (bytes n))),
      B.singleton 33,
      B.take 33 (bytes (n + 1) <> bytes n)
    ]

-- | Appends the record of a block, and its undo record if it has one, and
-- starts the next pair of files before 128 MiB.
append :: Files -> ByteString -> Maybe ByteString -> IO ()
append files record undoRecord = do
  held <- readIORef files.size
  when (held > 0 && held + B.length record > 128 * 1024 * 1024) $ do
    readIORef files.blocks >>= hClose
    readIORef files.undo >>= hClose
    n <- (+ 1) <$> readIORef files.number
    writeIORef files.number n
    writeIORef files.size 0
    openBinaryFile (files.folder </> printf "blk%05d.dat" n) WriteMode >>= writeIORef files.blocks
    openBinaryFile (files.folder </> printf "rev%05d.dat" n) WriteMode >>= writeIORef files.undo
  readIORef files.blocks >>= (`B.hPut` record)
  forM_ undoRecord (\u -> readIORef files.undo >>= (`B.hPut` u))
  readIORef files.size >>= writeIORef files.size . (+ B.length record)
