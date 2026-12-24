-- | The reads of the sediment folder, against the answers that the RocksDB
-- reader gave on fixed chains
-- ("Haskoin.Store.Database.GoldenChains"): the answers are in
-- @test\/data\/chains\/@, one file for each chain, and were written from
-- RocksDB, never from the sediment folder. The chains are imported into a
-- folder here, the trunk first, then taken back to the height where the
-- branch starts, and the branch imported: a reorganisation. Each chain is
-- read twice: all of it in the recent layer, and its older blocks folded
-- into the files with the newest in the layer.
--
-- A line of a golden file that begins with @#@ is a comment.
module Haskoin.Store.Database.ChainGoldenSpec (spec, withSediment) where

import Conduit (runConduit, sinkList, (.|))
import Control.Exception (finally, throwIO)
import Control.Monad (forM_)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Haskoin
  ( Block (..),
    KnownNetwork,
    Network,
    Satoshi (..),
    bchRegTest,
    btcRegTest,
    headerHash,
    txHash,
  )
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.Data (Unspent (..))
import Haskoin.Store.Database.BlockIndex qualified as NI
import Haskoin.Store.Database.Chain (Chain)
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder (FolderOptions (..), Held (..), settledStep, storeOptions, withFolder, withHeld)
import Haskoin.Store.Database.GoldenChains
import Haskoin.Store.Database.Logic qualified as L
import Haskoin.Store.Database.Reader qualified as NR
import Haskoin.Store.Database.Types (BlockMode (..))
import Haskoin.Store.Histories (foldAll)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Sediment (StepId (..))
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "The reads of the sediment folder, against the answers of RocksDB on fixed chains" $ do
  it "are those that were written for the chain of Bitcoin, with a reorganisation" $
    matches storeOptions btcRegTest bitcoinGolden
  it "are those that were written for the chain of Bitcoin Cash, with tokens and a reorganisation" $
    matches storeOptions bchRegTest cashGolden
  it "are those for the chain of Bitcoin with its older blocks in the files" $
    matches folding btcRegTest bitcoinGolden
  it "are those for the chain of Bitcoin Cash with its older blocks in the files" $
    matches folding bchRegTest cashGolden
  where
    -- the reorganisation takes back two of the three blocks of the layer; a
    -- block taken back is forgotten this many heights below the best
    folding = FolderOptions {keep = 3, foldEvery = 1, joinAbove = 1024 * 1024}

-- | The answers of the folder after the chain, line by line, are those of
-- the file.
matches :: (KnownNetwork n) => FolderOptions -> Network n -> Golden n -> Expectation
matches opts net g = do
  recorded <- filter (not . ("#" `T.isPrefixOf`)) . T.lines <$> T.readFile (goldenFile g)
  found <- withSediment opts net g $ \chain -> answers net g (readsOf g chain)
  -- the first line that differs, with the lines around it
  let differing = [(i, want, got) | (i, want, got) <- zip3 [1 :: Int ..] recorded found, want /= got]
  take 1 differing `shouldBe` []
  length found `shouldBe` length recorded

-- | The reads of a chain of the folder. A body is the one that the fixed
-- chain has, as the store reads it from the node's files.
readsOf :: (KnownNetwork n) => Golden n -> Chain n -> Reads n
readsOf g chain =
  Reads
    { bestBlock = C.getBestBlock chain,
      blocksAt = C.getBlocksAtHeight chain,
      blockHead = C.getBlockHead chain,
      blockData = C.getBlock chain,
      txRef = C.getTxRef chain,
      spender = C.getChainSpender chain,
      unspent = C.getUnspent chain body,
      balance = C.getBalance chain,
      history = \a start skip -> runConduit (C.historySkipC chain a start skip .| sinkList),
      unspents = \a -> runConduit (C.chainUnspentsC chain Nothing a .| sinkList),
      addressTokens = \a -> runConduit (C.addressTokensC chain a .| sinkList),
      tokenBalance = C.getTokBal chain,
      holders = \c -> C.withCategoryHolders chain c (\src -> runConduit (src .| sinkList)),
      categoryTxs = \c -> runConduit (C.chainCatTxsC chain Nothing c .| sinkList),
      categoryOutputs = \c -> do
        found <- runConduit (C.chainCatUnspentsC chain Nothing c .| sinkList)
        return [(u.block, u.outpoint, u.value.get, u.script) | u <- found]
    }
  where
    txs = Map.fromList [(txHash t, t) | txss <- g.trunk <> g.branch, t <- txss]
    body th _ = maybe (fail ("no body of " <> show th)) return (Map.lookup th txs)

-- | Run an action with the chain of a folder where the blocks of the
-- chain were imported, and the trunk taken back to the height of the
-- branch, which was imported then. The files hold the blocks below the
-- newest @keep@ of the settings, before the trunk is taken back and at the
-- end; the recent layer holds the rest.
withSediment :: forall n a. (KnownNetwork n) => FolderOptions -> Network n -> Golden n -> (Chain n -> IO a) -> IO a
withSediment opts net g action =
  withSystemTempDirectory "haskoin-store-golden-" $ \dir -> do
    let files = dir </> "node"
        (trunkBlocks, branchBlocks) = mined net g
    writer <- newChainWriter net files maxBlockFileSize
    reader <- openNodeReader net files >>= either throwIO return
    (`finally` closeBlockReader reader) $
      withFolder (dir </> "folder") (net.name == bchRegTest.name) opts $ \folder -> do
        r0 <- NR.readerOf net 20 3 Nothing folder
        let r = r0 {NR.blockFiles = Just reader}
            mode = SharedFilesMode "/node/blocks" "/node/blocks/index"
        NI.settleBlockMode (const (return ())) r mode
        NI.setLeftForGood r 3
        L.initBest r >>= either (fail . show) return
        let importOne (b, node) = do
              places <- writeChainBlock writer node.height b
              L.importBlockAt r b node places >>= either (fail . show) (const (return ()))
            -- fold what is due, and see that the files end where they should
            fold best = do
              foldAll r
              settled <- settledStep folder
              (fromIntegral . (.height) <$> settled)
                `shouldBe` (if best > opts.keep then Just (best - opts.keep) else Nothing)
        mapM_ importOne trunkBlocks
        fold (length trunkBlocks)
        forM_ (reverse (drop g.keep trunkBlocks)) $ \(Block header _, _) ->
          L.takeBack r (headerHash header) >>= either (fail . show) (const (return ()))
        mapM_ importOne branchBlocks
        fold (g.keep + length branchBlocks)
        withHeld folder net 3 Nothing $ \held -> action held.chain
