-- | The figures of @\/dbstats@, of a small folder: before its first block,
-- with blocks in memory only, and after a fold.
module Haskoin.Store.Database.StatsSpec (spec) where

import Control.Monad (foldM, forM_)
import Data.Aeson qualified as A
import Data.List (sort)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Haskoin (Net (BtcRegTest), btcRegTest, headerHash)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Database.Folder (Folder (..), FolderOptions (..), withFolder)
import Haskoin.Store.Database.Logic (importBlock, initBest)
import Haskoin.Store.Database.Reader (DatabaseReader (..), readerOf)
import Haskoin.Store.Database.Stats
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.TestBlocks (nextBlock)
import Sediment qualified as S
import System.Directory (getFileSize, listDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Warpy.Json (Json (..))
import Warpy.Schema (validate)

spec :: Spec
spec = describe "The statistics of the database" $ do
  it "say that a new folder has no block, in memory or in its files" $
    withStats $ \_ folder -> do
      s <- folderStats folder
      (s.best, s.settled, s.layerSteps, s.keptSteps) `shouldBe` (Nothing, Nothing, 0, 2)
      roundTrip s
  it "count the blocks in memory, and after a fold those that it left there" $
    withStats $ \dir folder -> do
      r <- readerOf btcRegTest 20 3 Nothing folder
      initBest r >>= either (fail . show) return
      tip <- grow r 9
      -- folds run beside the test too: only what follows the last one is
      -- compared
      settle folder
      s <- folderStats folder
      s.best `shouldBe` Just StatsBlock {height = 9, hash = headerHash tip.header}
      (fromIntegral s.layerSteps + maybe 0 (.height) s.settled) `shouldBe` 9
      s.layerSteps `shouldSatisfy` (>= s.keptSteps)
      s.layerBytes `shouldSatisfy` (> 0)
      s.generation `shouldSatisfy` (> 0)
      -- the files are those of the folder, with their sizes
      forM_ s.files $ \f -> (f.file, toInteger f.bytes) `shouldBeIO` ((f.file,) <$> getFileSize (dir </> T.unpack f.file))
      held <- listDirectory dir
      sort (map (.file) s.files) `shouldSatisfy` all (`elem` map T.pack held)
      -- one record of each settled block
      [f.records | f <- s.files, f.table == "blocks"] `shouldBe` [Just (1 + maybe 0 (fromIntegral . (.height)) s.settled)]
      [f.records | f <- s.files, f.kind == RunTable] `shouldSatisfy` all (== Nothing)
      fileBytes s `shouldBe` sum (map (.bytes) s.files) + directoryBytes s
      roundTrip s
  it "have a sample in docs/monitoring.md that a client reads" $ do
    page <- T.readFile "docs/monitoring.md"
    let (_, section) = T.breakOn "## Database statistics" page
        (_, fenced) = T.breakOn "```json\n" section
        sample = T.encodeUtf8 (fst (T.breakOn "```" (T.drop (T.length "```json\n") fenced)))
    s <- either fail return (A.eitherDecodeStrict sample) :: IO FolderStats
    map (.table) s.files `shouldBe` ["blocks", "coins"]
    -- its text and its sums are what the store writes for its numbers
    A.eitherDecodeStrict sample `shouldBe` Right (A.toJSON s)
    roundTrip s
  where
    withStats action =
      withSystemTempDirectory "haskoin-store-stats-" $ \tmp -> do
        let dir = tmp </> "folder"
        withFolder dir False FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024} (action dir)
    shouldBeIO given wanted = wanted >>= shouldBe given
    -- the JSON is of its schema, and reads back as what was written
    roundTrip :: FolderStats -> Expectation
    roundTrip s = do
      validate folderStatsJson.schema (A.toJSON s) `shouldBe` []
      A.decode (A.encode s) `shouldBe` Just s

-- | So many blocks with only a coinbase, on the genesis block; the last.
grow :: DatabaseReader 'BtcRegTest -> Int -> IO BlockNode
grow r n = foldM (\on _ -> put on) (genesisNode btcRegTest) [1 .. n]
  where
    put on = do
      let (block, node) = nextBlock on.height on.header []
      importBlock r block node >>= either (fail . show) (const (return node))

-- | Fold until nothing is due.
settle :: Folder -> IO ()
settle folder =
  S.maintain folder.sediment >>= \case
    Left e -> fail (show e)
    Right S.Idle -> return ()
    Right _ -> settle folder
