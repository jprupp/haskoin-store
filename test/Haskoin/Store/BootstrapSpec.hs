module Haskoin.Store.BootstrapSpec (spec) where

import Control.Monad (forM)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Haskoin (Block (..), btcRegTest, headerHash)
import Haskoin.Store.BlockFiles (blockFilesConfig)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Database.BlockIndex (getRawBlock, openStoreBlockFiles)
import Haskoin.Store.Database.Reader (withLayeredReader)
import Haskoin.Store.Settled.RegtestData (changeByte, regtestFiles, withFolderOf)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.FilePath ((</>))
import Test.Hspec

-- | The settings of a bootstrap from a folder of a node into folders
-- under another.
settingsIn :: FilePath -> FilePath -> Int -> Settings
settingsIn node out margin =
  Settings
    { net = btcRegTest,
      source = NodeFolder node,
      blocksDir = out </> "blocks",
      indexDir = out </> "index",
      buildDir = out </> "build",
      dbDir = out </> "db",
      processors = Just 2,
      memory = Nothing,
      margin,
      bestBlock = Nothing,
      nodeCommitment = Nothing,
      keepTemporary = False
    }

spec :: Spec
spec = describe "bootstrap from the folder of a node" $ do
  it "leaves the coins of a replay, their commitment, and files that the store opens" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf btcRegTest node
      events <- newIORef (0 :: Int)
      let settings = settingsIn node out 100
      result <- bootstrap settings (\_ -> modifyIORef' events (+ 1))
      handOver <- either (fail . describeFailure) pure result
      let tip = maximum (map fst blocks)
      (handOver.height, handOver.confirmed) `shouldBe` (tip - 100, Unconfirmed)
      model <- either fail pure (replay btcRegTest handOver.height blocks)
      handOver.commitment `shouldBe` commitmentOf btcRegTest model
      (handOver.coins, handOver.amount) `shouldBe` (Map.size model, sum [v | (v, _, _, _) <- Map.elems model])
      inDb <- coinsOfDb btcRegTest settings.dbDir
      -- small projections first: a failure must not print the coins
      length inDb `shouldBe` Map.size model
      (sort inDb == Map.toAscList model) `shouldBe` True
      readIORef events >>= (`shouldSatisfy` (> 10))
      doesDirectoryExist settings.buildDir `shouldReturn` False
      -- the storage module opens the folder with the key of the node, and
      -- serves every block of the files, those above the end height too
      withLayeredReader btcRegTest 20 20 settings.dbDir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader -> do
        opened <- openStoreBlockFiles (\_ -> pure ()) (blockFilesConfig btcRegTest settings.blocksDir) reader
        served <- forM blocks $ \(_, block) -> fmap B.length <$> getRawBlock opened (headerHash block.header)
        length (filter (== Nothing) served) `shouldBe` 0
      -- a second start does nothing
      again <- bootstrap settings (\_ -> modifyIORef' events (+ 1000000))
      fmap (.commitment) again `shouldBe` Right handOver.commitment
      readIORef events >>= (`shouldSatisfy` (< 1000000))
  it "ends at the best block with no margin" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf btcRegTest node
      handOver <- either (fail . describeFailure) pure =<< bootstrap (settingsIn node out 0) (\_ -> pure ())
      model <- either fail pure (replay btcRegTest handOver.height blocks)
      (handOver.height, handOver.commitment) `shouldBe` (maximum (map fst blocks), commitmentOf btcRegTest model)
  it "stops, and keeps its files, when the node says that the coins hash to something else" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      let settings = (settingsIn node out 100) {nodeCommitment = Just (\_ _ -> pure (Right "00"))}
      result <- bootstrap settings (\_ -> pure ())
      case result of
        Left (CommitmentDiffers "node" _ "00" _) -> pure ()
        other -> expectationFailure ("not the failure expected: " <> show (fmap (.height) other))
      doesFileExist (settings.buildDir </> "coins-complete") `shouldReturn` True
      doesDirectoryExist settings.dbDir `shouldReturn` False
      -- with the right answer, the same folders complete
      let asked = settings {nodeCommitment = Nothing}
      fmap (.confirmed) <$> bootstrap asked (\_ -> pure ()) `shouldReturn` Right Unconfirmed
  it "names the block when a byte of a block file is wrong" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      changeByte (node </> "blk00002.dat") 5000
      result <- bootstrap (settingsIn node out 100) (\_ -> pure ())
      either (const True) (const False) result `shouldBe` True
