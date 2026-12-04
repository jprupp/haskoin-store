-- | The bootstrap on made-up chains against the model: random blocks with
-- spends of earlier blocks and of their own block, outputs that can never
-- be spent, scripts of every form that an undo record stores, in several
-- block files. What the join and the coins step find with no order must be
-- what a replay in order finds.
module Haskoin.Store.Bootstrap.RandomSpec (spec) where

import Control.Monad (foldM, forM, forM_, replicateM)
import Data.ByteString qualified as B
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Serialize qualified as S
import Data.Word (Word32)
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
    txHash,
  )
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Settled.RegtestData (withFolderOf)
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Store.NodeFiles (blockRecordBytes, undoRecordBytes)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck hiding (replay)
import Test.QuickCheck.Monadic (assert, monadicIO, monitor, run)
import Text.Printf (printf)

-- | A block with what it spends, as an undo record lists it.
type Made = (Block, [[Utxo]])

-- | A script of one of the forms that an undo record stores apart, or
-- any bytes, or one that can never be spent.
script :: Gen B.ByteString
script =
  frequency
    [ (4, (\h -> B.pack [0x76, 0xa9, 20] <> h <> B.pack [0x88, 0xac]) <$> bytes 20),
      (2, (\h -> B.pack [0xa9, 20] <> h <> B.singleton 0x87) <$> bytes 20),
      (1, (\x -> B.pack [33, 2] <> x <> B.singleton 0xac) <$> bytes 32),
      (1, (\h -> B.pack [0, 20] <> h) <$> bytes 20),
      (1, B.cons 0x51 <$> (choose (0, 40) >>= bytes)),
      (1, B.cons 0x6a <$> (choose (0, 20) >>= bytes))
    ]
  where
    bytes n = B.pack <$> vectorOf n arbitrary

-- | A chain of so many blocks after the first of regtest. A transaction
-- spends one or two outputs that are free, those of its own block too.
chain :: Int -> Gen [Made]
chain count = reverse . snd <$> foldM block (start, []) [1 .. fromIntegral count]
  where
    start = (headerHash btcRegTest.genesisHeader, [])
    block ((previous, pool), made) height = do
      rewards <- choose (1, 3 :: Int) >>= (`replicateM` (TxOut <$> choose (1000, 5000000) <*> script))
      let coinbase = Tx 2 [TxIn (OutPoint zero maxBound) (S.encode height <> "random") maxBound] rewards [] 0
      count' <- choose (0, 4 :: Int)
      (txs, undo, pool') <- transactions height count' (coinsOf height True coinbase <> pool)
      let all' = coinbase : txs
          header = mined previous height all'
      pure ((headerHash header, pool'), (Block header all', undo) : made)
    zero = "0000000000000000000000000000000000000000000000000000000000000000"
    spendable (_, u) = B.take 1 u.output.script /= B.singleton 0x6a
    coinsOf height isCoinbase tx =
      filter
        spendable
        [(OutPoint (txHash tx) i, Utxo out height isCoinbase) | (i, out) <- zip [0 ..] tx.outputs]
    transactions _ 0 pool = pure ([], [], pool)
    transactions height n pool
      | null pool = pure ([], [], pool)
      | otherwise = do
          picked <- choose (1, min 2 (length pool))
          shuffled <- shuffle pool
          let (spent, rest) = splitAt picked shuffled
          -- no more paid than spent: the scanner refuses a negative fee
          let funds = sum [u.output.value | (_, u) <- spent]
          parts <- choose (1, 3 :: Int)
          outs <- replicateM parts (TxOut <$> choose (0, funds `div` fromIntegral parts) <*> script)
          sig <- B.pack <$> (choose (0, 80) >>= (`vectorOf` arbitrary))
          let tx = Tx 2 [TxIn op sig maxBound | (op, _) <- spent] outs [] 0
          (txs, undo, pool') <- transactions height (n - 1 :: Int) (coinsOf height False tx <> rest)
          pure (tx : txs, map snd spent : undo, pool')

-- | A header for these transactions with the work of regtest.
mined :: BlockHash -> Word32 -> [Tx] -> BlockHeader
mined previous height txs = go 0
  where
    net = btcRegTest
    root = either (const net.genesisHeader.merkle) id (buildMerkleRoot (map txHash txs))
    target = fst (decodeCompact net.genesisHeader.bits)
    go nonce =
      let header =
            BlockHeader
              0x20000000
              previous
              root
              (net.genesisHeader.timestamp + 600 * height)
              net.genesisHeader.bits
              nonce
       in if value (headerHash header) <= target then header else go (nonce + 1)
    value :: BlockHash -> Integer
    value = B.foldr' (\byte n -> n * 256 + fromIntegral byte) 0 . S.encode

-- | The folder of a node that holds a chain, a few blocks to a file.
writeChain :: FilePath -> [Made] -> IO ()
writeChain path made = do
  let net = btcRegTest
      first = blockRecordBytes net.magic (Block net.genesisHeader [net.genesisTx])
      files = zip [0 :: Int ..] (chunks 7 made)
  B.writeFile (path </> "xor.dat") (B.replicate 8 0)
  forM_ files $ \(n, blocks) -> do
    B.writeFile (path </> printf "blk%05d.dat" n) $
      (if n == 0 then first else B.empty) <> B.concat [blockRecordBytes net.magic b | (b, _) <- blocks]
    B.writeFile (path </> printf "rev%05d.dat" n) $
      B.concat [undoRecordBytes net.magic b.header.prev undo | (b, undo) <- blocks]
  where
    chunks n xs = case splitAt n xs of
      ([], _) -> []
      (some, rest) -> some : chunks n rest

spec :: Spec
spec = describe "bootstrap of made-up chains" . modifyMaxSuccess (const 12) $
  it "leaves the coins of a replay in order, whatever the blocks spend" $
    -- blind: a chain that fails is not printed, only what differs
    property . forAllBlind (choose (1, 40) >>= chain) $ \made -> monadicIO $ do
      (expected, found) <- run . withFolderOf [] $ \node -> withFolderOf [] $ \out -> do
        writeChain node made
        let settings =
              Settings
                { net = btcRegTest,
                  -- a folder written here, as files of the store's own
                  source = OwnFiles,
                  blocksDir = out </> "blocks",
                  indexDir = out </> "index",
                  buildDir = out </> "build",
                  dbDir = out </> "db",
                  processors = Just 2,
                  memory = Nothing,
                  margin = 0,
                  bestBlock = Nothing,
                  nodeCommitment = Nothing,
                  keepTemporary = False
                }
        handOver <- either (fail . describeFailure) pure =<< fromCopy node settings (\_ -> pure ())
        blocks <- forM (zip [1 ..] made) (\(h, (b, _)) -> pure (h, b))
        model <- either fail pure (replay btcRegTest handOver.height blocks)
        inDb <- coinsOfDb btcRegTest settings.dbDir
        pure
          ( (fromIntegral (length made), commitmentOf btcRegTest model, Map.size model, True),
            (handOver.height, handOver.commitment, handOver.coins, sort inDb == Map.toAscList model)
          )
      monitor (counterexample (show (found, expected)))
      assert (found == expected)
