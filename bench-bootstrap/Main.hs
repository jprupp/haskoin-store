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
-- @busy@ writes a chain as the first command does, but for the outputs of
-- its transactions. The third output of every transaction pays one
-- address, so that address has a transaction for each of the chain; the
-- first two pay two of ten other addresses, which then share most of their
-- transactions. @bootstrap@ bootstraps a store folder from such a folder
-- without a node, as a test does, and prints its seconds.
module Main (main) where

import Control.Monad (foldM, forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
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
    sha256,
    txHash,
  )
import GHC.Clock (getMonotonicTime)
import Haskoin.Store.Bootstrap qualified as Bootstrap
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.NodeFiles (blockRecordBytes, undoRecordBytes)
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
    _ ->
      die . unlines $
        [ "usage: bootstrap-chain FOLDER BLOCKS TRANSACTIONS-A-BLOCK",
          "       bootstrap-chain busy FOLDER BLOCKS TRANSACTIONS-A-BLOCK",
          "       bootstrap-chain bootstrap STORE-FOLDER NODE-BLOCKS-FOLDER MARGIN"
        ]

-- | Bootstraps a store in a folder (@db@ and @settled@)
-- from a folder of block files, without a node: the coins are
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
