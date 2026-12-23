-- | The writer of the golden files of
-- "Haskoin.Store.Database.ChainGoldenSpec": it imports the fixed chains
-- ("Haskoin.Store.Database.GoldenChains") into a RocksDB database, takes the
-- trunk back and imports the branch, asks the RocksDB reader every
-- question and writes its answers to @test\/data\/chains\/@.
--
-- It runs only with HASKOIN_GOLDEN_RECORD set; without it the case is
-- pending, and no golden file is touched. The goldens are written from
-- RocksDB alone: the reader of the sediment folder has no part here. This
-- file is deleted with RocksDB; the golden files stay.
module Haskoin.Store.Database.ChainGoldenRecordSpec (spec) where

import Conduit (ConduitT, concatMapC, runConduit, sinkList, (.|))
import Control.Monad (replicateM_)
import Data.Bytewise (Serial)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Database.RocksDB (ColumnFamily, DB, Iterator)
import Haskoin (Address, KnownNetwork, Network, Satoshi (..), bchRegTest, btcRegTest)
import Haskoin.Store.Data (Unspent (..))
import Haskoin.Store.Database.GoldenChains
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader
  ( DatabaseReader (..),
    addrOutCF,
    addrTxCF,
    catOutCF,
    catTxCF,
  )
import Haskoin.Store.Database.Types
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.RocksHistories (importWritten, openLayered, revert, startChain)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec =
  describe "The golden files of the chains, written from RocksDB" $
    it "are written again when HASKOIN_GOLDEN_RECORD is set" $
      lookupEnv "HASKOIN_GOLDEN_RECORD" >>= \case
        Nothing -> pendingWith "set HASKOIN_GOLDEN_RECORD to write the golden files from RocksDB"
        Just _ -> do
          record btcRegTest bitcoinGolden
          record bchRegTest cashGolden

record :: (KnownNetwork n) => Network n -> Golden n -> IO ()
record net g = do
  found <- withRocks net g $ \db -> answers net g (readsOf db)
  T.writeFile (goldenFile g) . T.unlines $
    [ "# The answers of the RocksDB reader on a fixed chain (" <> T.pack g.name <> "),",
      "# written by ChainGoldenRecordSpec, never from the sediment folder.",
      "# Do not edit by hand: a difference from the sediment folder is a finding."
    ]
      <> found

-- | A RocksDB database where the trunk of the chain was imported, then taken
-- back to the height of the branch, and the branch imported.
withRocks :: (KnownNetwork n) => Network n -> Golden n -> (DatabaseReader n -> IO a) -> IO a
withRocks net g action =
  withSystemTempDirectory "haskoin-store-golden-" $ \dir ->
    openLayered net (dir </> "db") $ \db0 -> do
      let db = db0 {spanBits = 3}
          (trunkBlocks, branchBlocks) = mined net g
          importOne (b, node) = importWritten net db b node >>= either (fail . show) return
      startChain db
      mapM_ importOne trunkBlocks
      replicateM_ (length trunkBlocks - g.keep) (revert db)
      mapM_ importOne branchBlocks
      action db

-- | The reads of the RocksDB database.
readsOf :: forall n. (KnownNetwork n) => DatabaseReader n -> Reads n
readsOf db =
  Reads
    { bestBlock = Q.getBestBlock db,
      blocksAt = Q.getBlocksAtHeight db,
      blockHead = Q.getBlockHead db,
      blockData = Q.getBlock db,
      txRef = Q.getTxRef db,
      spender = Q.getChainSpender db,
      unspent = Q.getUnspent db,
      balance = Q.getBalance db,
      history = \a start skip -> oldIt addrTxCF (AddrTxKeyA a) $ \iter -> runConduit (Q.historySkipC db iter a start skip .| sinkList),
      unspents = \a -> oldIt addrOutCF (AddrOutKeyA a) $ \iter -> runConduit (oldUnspents iter a .| sinkList),
      addressTokens = Q.getAddressTokens db,
      tokenBalance = Q.getTokBal db,
      holders = \c -> Q.withCategoryHolders db c (\src -> runConduit (src .| sinkList)),
      categoryTxs = \c -> oldIt catTxCF (CatTxKeyC c) $ \iter ->
        runConduit $
          Q.scan iter (CatTxKeyC c)
            .| concatMapC (\case (CatTxKey _ t, ()) -> Just t; _ -> Nothing)
            .| sinkList,
      categoryOutputs = \c -> oldIt catOutCF (CatOutKeyC c) $ \iter ->
        runConduit $
          Q.scan iter (CatOutKeyC c)
            .| concatMapC (\case (CatOutKey _ block outpoint, OutVal value script) -> Just (block, outpoint, value, script); _ -> Nothing)
            .| sinkList
    }
  where
    oldIt :: forall k a. (Serial k) => (DB -> ColumnFamily) -> k -> (Iterator -> IO a) -> IO a
    oldIt cf prefix f = Q.withManyIters db (cf db.db) [prefix] $ \case
      [iter] -> f iter
      _ -> fail "one iterator"
    -- the stream of @Query.Pooled.chainUnspentsPastC@
    oldUnspents :: Iterator -> Address n -> ConduitT () (Unspent n) IO ()
    oldUnspents iter a =
      Q.scanPast iter (AddrOutKeyA a) (AddrOutKeyA a) 0
        .| concatMapC (\case (AddrOutKey _ block outpoint, OutVal value script) -> Just Unspent {block, outpoint, value = Satoshi value, script, address = Just a}; _ -> Nothing)
