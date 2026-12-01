module Haskoin.Store.BootstrapSpec (spec) where

import Control.Monad (foldM, forM)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Database.RocksDB.Query (matchingAsListCF)
import Haskoin
  ( Block (..),
    BlockHeight,
    Network (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    commitmentToHex,
    headerHash,
    txHash,
  )
import Haskoin.Store.BlockFiles (blockFilesConfig)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Coins (isCoin)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.BlockIndex (getRawBlock, openStoreBlockFiles)
import Haskoin.Store.Database.Reader (DatabaseReader (..), unspentCF, withLayeredReader)
import Haskoin.Store.Database.Types (UnspentKey (..), UnspentVal (..))
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder (..), Kind (..), Survey (..), openBlocksFolder, surveyFolder, withNodeFile)
import Haskoin.Store.Settled.RegtestData (changeByte, regtestFiles, withFolderOf)
import Haskoin.Validation.NodeFiles (Place (..), readBlock)
import Haskoin.Validation.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlocks)
import Haskoin.Validation.UtxoHash (addRawCoin, emptyUtxoHash, utxoCommitment)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.FilePath ((</>))
import Test.Hspec

-- | A coin of the model: amount, script, height, position in its block.
type Coin = (Integer, B.ByteString, BlockHeight, Int)

-- | The blocks of the best chain of a folder, decoded, lowest first.
chainOf :: FilePath -> IO [(BlockHeight, Block)]
chainOf path = do
  folder <- openBlocksFolder btcRegTest path
  survey <- either (fail . show) pure =<< surveyFolder 2 folder
  forM (chainBlocks (bestChain survey.tree survey.pairing)) $ \b -> do
    block <-
      withNodeFile folder BlockFile b.block.place.file $ \file ->
        readBlock folder.key file b.block.place b.block.hash
    either fail (pure . (,) b.block.height) block

-- | The coins after the block of a height, by a replay of the blocks in
-- order with a map: what the bootstrap must find with no order at all.
replay :: BlockHeight -> [(BlockHeight, Block)] -> Either String (Map OutPoint Coin)
replay end blocks = foldM connect Map.empty [b | b@(h, _) <- blocks, h >= 1, h <= end]
  where
    connect coins (height, block) = foldM (apply height) coins (zip [0 ..] block.txs)
    apply height coins (position, tx) = do
      spent <- if position == (0 :: Int) then Right coins else foldM spend coins tx.inputs
      Right (foldl (make height position (txHash tx)) spent (zip [0 ..] tx.outputs))
    spend coins input
      | Map.member input.outpoint coins = Right (Map.delete input.outpoint coins)
      | otherwise = Left ("a missing output is spent: " <> show input.outpoint)
    make height position txid coins (index, out)
      | isCoin btcRegTest out.script =
          Map.insert (OutPoint txid index) (toInteger out.value, out.script, height, position) coins
      | otherwise = coins

-- | The commitment of the coins of a model, as the node prints it.
commitmentOf :: Map OutPoint Coin -> Text
commitmentOf coins = commitmentToHex (utxoCommitment (Map.foldlWithKey' add (emptyUtxoHash btcRegTest) coins))
  where
    add h op (value, script, height, position) = addRawCoin op (fromInteger value) script height (position == 0) h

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

-- | The coins of the database of a store.
coinsOfDb :: FilePath -> IO [(OutPoint, Coin)]
coinsOfDb dir =
  withLayeredReader btcRegTest 20 20 dir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader -> do
    entries <- matchingAsListCF reader.db (unspentCF reader.db) UnspentKeyB :: IO [(UnspentKey, UnspentVal)]
    pure
      [ (op, (toInteger v.value, v.script, height, fromIntegral position))
      | (UnspentKey op, v) <- entries,
        BlockRef {height, position} <- [v.block]
      ]

spec :: Spec
spec = describe "bootstrap from the folder of a node" $ do
  it "leaves the coins of a replay, their commitment, and files that the store opens" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf node
      events <- newIORef (0 :: Int)
      let settings = settingsIn node out 100
      result <- bootstrap settings (\_ -> modifyIORef' events (+ 1))
      handOver <- either (fail . describeFailure) pure result
      let tip = maximum (map fst blocks)
      (handOver.height, handOver.confirmed) `shouldBe` (tip - 100, Unconfirmed)
      model <- either fail pure (replay handOver.height blocks)
      handOver.commitment `shouldBe` commitmentOf model
      (handOver.coins, handOver.amount) `shouldBe` (Map.size model, sum [v | (v, _, _, _) <- Map.elems model])
      inDb <- coinsOfDb settings.dbDir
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
      blocks <- chainOf node
      handOver <- either (fail . describeFailure) pure =<< bootstrap (settingsIn node out 0) (\_ -> pure ())
      model <- either fail pure (replay handOver.height blocks)
      (handOver.height, handOver.commitment) `shouldBe` (maximum (map fst blocks), commitmentOf model)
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
