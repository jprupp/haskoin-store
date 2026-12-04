module Haskoin.Store.BootstrapSpec (spec) where

import Control.Exception (Exception, throwIO, try)
import Control.Monad (forM, forM_, when)
import Data.Maybe (isJust)
import Database.RocksDB.Query (retrieve)
import Haskoin.Store.BlockFiles (StoreBlocks (..), closeBlockReader, openNodeReader)
import Haskoin.Store.Database.Types (BlockMode (..), BlockModeKey (..))
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Bits (xor)
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Haskoin (Block (..), TxOut (..), btcRegTest, headerHash)
import Haskoin.Store.Bootstrap.Spent (Mismatch (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.BlockFiles (blockFilesConfig)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Database.BlockIndex (getRawBlock, openStoreBlockFiles)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Settled.RegtestData (changeByte, regtestFiles, withFolderOf)
import Haskoin.Store.Settled.Build.Step (Step (..))
import System.Directory
  ( createDirectory,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
    removePathForcibly,
    renameFile,
  )
import System.FilePath ((</>))
import Test.Hspec

-- | The settings of a bootstrap that reads a folder of a node in place,
-- into folders under another. The node is a copy of the regtest folder
-- with a block index made here ('withNodeFolder'), and its flush makes
-- the log of that index grow, as the flush of a node does
-- ("Haskoin.Store.Node.Watch").
settingsIn :: FilePath -> FilePath -> Int -> Settings
settingsIn node out margin =
  Settings
    { net = btcRegTest,
      source = NodeFolder SharedFolder {blocks = node, index = node </> "index"} (flushOf node),
      blocksDir = out </> "blocks",
      indexDir = out </> "index",
      buildDir = out </> "build",
      dbDir = out </> "db",
      processors = Just 2,
      memory = Nothing,
      margin,
      bestBlock = Nothing,
      nodeCoins = Nothing,
      keepTemporary = False
    }

-- | What the flush of a node does to its block index: its log grows.
flushOf :: FilePath -> IO (Either String ())
flushOf node = Right <$> B.appendFile (node </> "index" </> "000003.log") "+"

-- | What a start of a node does to its block index: a new manifest.
restart :: FilePath -> IO ()
restart node = renameFile (node </> "index" </> "MANIFEST-000002") (node </> "index" </> "MANIFEST-000004")

-- | A copy of the regtest folder with a block index, as a node keeps it.
withNodeFolder :: (FilePath -> IO a) -> IO a
withNodeFolder action =
  withFolderOf regtestFiles $ \node -> do
    createDirectory (node </> "index")
    B.writeFile (node </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (node </> "index" </> "000003.log") "log"
    action node

-- | The names and the bytes of the block and undo files of a folder.
filesOf :: FilePath -> IO [(FilePath, B.ByteString)]
filesOf dir = do
  names <- sort . filter (/= "index") <$> listDirectory dir
  forM names (\name -> (name,) <$> B.readFile (dir </> name))

spec :: Spec
spec = describe "bootstrap from the folder of a node" $ do
  it "leaves the same coins with the coins beside the address file, at 8 GiB, as after it, at 2 GiB" $
    -- The coins run beside step 4 of the settled files when the budget
    -- is three times what they hold (coinsBeside): 2.5 GiB on 2 cores
    withNodeFolder $ \node -> do
      let run gibibytes = withFolderOf [] $ \out -> do
            let settings = (settingsIn node out 100) {memory = Just (gibibytes * 1024 * 1024 * 1024)}
            result <- bootstrap settings (\_ -> pure ())
            handOver <- either (fail . describeFailure) pure result
            inDb <- coinsOfDb btcRegTest settings.dbDir
            pure (handOver.height, handOver.amount, handOver.coins, sort inDb)
      withEight <- run 8
      withTwo <- run 2
      (withEight == withTwo) `shouldBe` True
  it "leaves the coins of a replay, their count and amount, and files that the store opens" $
    withNodeFolder $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf btcRegTest node
      events <- newIORef (0 :: Int)
      let settings = settingsIn node out 100
      result <- bootstrap settings (\_ -> modifyIORef' events (+ 1))
      handOver <- either (fail . describeFailure) pure result
      let tip = maximum (map fst blocks)
      (handOver.height, handOver.confirmed) `shouldBe` (tip - 100, Unconfirmed)
      model <- either fail pure (replay btcRegTest handOver.height blocks)
      (handOver.coins, handOver.amount) `shouldBe` countOf model
      inDb <- coinsOfDb btcRegTest settings.dbDir
      -- small projections first: a failure must not print the coins
      length inDb `shouldBe` Map.size model
      (sort inDb == Map.toAscList model) `shouldBe` True
      readIORef events >>= (`shouldSatisfy` (> 10))
      doesDirectoryExist settings.buildDir `shouldReturn` False
      -- the database reads the blocks in the node's folder, up to the end
      -- height: those above come from the node to the tip layer. No
      -- folder of the store's own was made
      opened settings.dbDir $ \reader -> do
        retrieve reader.db BlockModeKey `shouldReturn` Just (SharedFilesMode node (node </> "index"))
        files <- either (fail . show) pure =<< openNodeReader btcRegTest node
        let inPlace = reader {blockFiles = Just (NodeBlocks files)}
        served <- forM blocks $ \(h, block) -> (h,) . isJust <$> getRawBlock inPlace (headerHash block.header)
        closeBlockReader files
        [h | (h, False) <- served] `shouldBe` [h | (h, _) <- blocks, h > handOver.height]
      doesDirectoryExist settings.blocksDir `shouldReturn` False
      -- a second start does nothing
      again <- bootstrap settings (\_ -> modifyIORef' events (+ 1000000))
      fmap (\h -> (h.height, h.coins, h.amount)) again `shouldBe` Right (handOver.height, handOver.coins, handOver.amount)
      readIORef events >>= (`shouldSatisfy` (< 1000000))
  it "reads the node's block and undo files in place, and changes nothing in them" $
    withNodeFolder $ \node -> withFolderOf [] $ \out -> do
      before' <- filesOf node
      _ <- either (fail . describeFailure) pure =<< bootstrap (settingsIn node out 10) (\_ -> pure ())
      filesOf node `shouldReturn` before'
  it "with files of the store's own, serves every block of the files, those above the end height too" $
    withNodeFolder $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf btcRegTest node
      let settings = settingsIn node out 100
      handOver <- either (fail . describeFailure) pure =<< fromCopy node settings (\_ -> pure ())
      model <- either fail pure (replay btcRegTest handOver.height blocks)
      (handOver.coins, handOver.amount) `shouldBe` countOf model
      -- the storage module opens the folder with the key of the node
      opened settings.dbDir $ \reader -> do
        retrieve reader.db BlockModeKey `shouldReturn` Just OwnFilesMode
        storeFiles <- openStoreBlockFiles (\_ -> pure ()) (blockFilesConfig btcRegTest settings.blocksDir) reader
        served <- forM blocks $ \(_, block) -> fmap B.length <$> getRawBlock storeFiles (headerHash block.header)
        length (filter (== Nothing) served) `shouldBe` 0
  describe "of a node's folder read in place" $ do
    it "stops, before the database, when the node started again since its first start" $
      withNodeFolder $ \node -> withFolderOf [] $ \out -> do
        let settings = settingsIn node out 100
            -- the node starts again once the settled files are built
            restartAt = \case
              EndHeight _ _ -> restart node
              _ -> pure ()
        bootstrap settings restartAt >>= \case
          Left failure@(NodeFilesChanged _ folders) -> do
            folders `shouldBe` [settings.buildDir, settings.indexDir]
            describeFailure failure `shouldSatisfy` isInfixOf settings.indexDir
          other -> expectationFailure ("not the failure expected: " <> show (fmap (.height) other))
        doesDirectoryExist settings.dbDir `shouldReturn` False
        -- the folders of the steps removed, as the failure says, a
        -- bootstrap of the new instance completes
        mapM_ removePathForcibly [settings.buildDir, settings.indexDir]
        fmap (.height) <$> bootstrap settings (\_ -> pure ()) >>= (`shouldSatisfy` either (const False) (const True))
    it "stops, before the database, when no flush of the node is seen, or the node refuses to flush" $
      withNodeFolder $ \node -> do
        let stopsWith flush expected = withFolderOf [] $ \out -> do
              let folder = SharedFolder node (node </> "index")
                  settings = (settingsIn node out 100) {source = NodeFolder folder flush}
              result <- bootstrap settings (\_ -> pure ())
              either expected (const False) result `shouldBe` True
              doesDirectoryExist settings.dbDir `shouldReturn` False
        stopsWith (pure (Right ())) $ \case
          NodeFilesChanged _ _ -> True
          _ -> False
        stopsWith (pure (Left "refused")) $ \case
          NodeFailed e -> "refused" `isInfixOf` e
          _ -> False
        stopsWith (restart node >> pure (Right ())) $ \case
          NodeFilesChanged _ _ -> True
          _ -> False
  it "ends at the best block with no margin" $
    withNodeFolder $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf btcRegTest node
      handOver <- either (fail . describeFailure) pure =<< bootstrap (settingsIn node out 0) (\_ -> pure ())
      model <- either fail pure (replay btcRegTest handOver.height blocks)
      (handOver.height, (handOver.coins, handOver.amount)) `shouldBe` (maximum (map fst blocks), countOf model)
  it "stops, and keeps its files, when the node counts other coins, and completes when it agrees" $
    withNodeFolder $ \node -> withFolderOf [] $ \out -> do
      blocks <- chainOf btcRegTest node
      let settings = (settingsIn node out 100) {nodeCoins = Just (\_ _ -> pure (Right (1, 1)))}
      result <- bootstrap settings (\_ -> pure ())
      height <- case result of
        Left (CoinsDiffer h (1, 1) _) -> pure h
        other -> fail ("not the failure expected: " <> show (fmap (.height) other))
      doesFileExist (settings.buildDir </> "coins-complete") `shouldReturn` True
      doesDirectoryExist settings.dbDir `shouldReturn` False
      -- with the right answer, for the block of the end height, the same
      -- folders complete, confirmed by the node
      model <- either fail pure (replay btcRegTest height blocks)
      let agreeing h hash
            | h == height, Just b <- lookup h blocks, hash == headerHash b.header = pure (Right (countOf model))
            | otherwise = pure (Left "asked of another block")
          asked = settings {nodeCoins = Just agreeing}
      fmap (.confirmed) <$> bootstrap asked (\_ -> pure ()) `shouldReturn` Right ByNode
  it "names the block when a byte of a block file is wrong" $
    withNodeFolder $ \node -> withFolderOf [] $ \out -> do
      changeByte (node </> "blk00002.dat") 5000
      result <- bootstrap (settingsIn node out 100) (\_ -> pure ())
      either (const True) (const False) result `shouldBe` True
  describe "a false undo record with a right checksum" $
    -- with the coins after the settled files (2 GiB), and beside the
    -- address file (8 GiB), where the coins look for the spend when the
    -- settled files fail
    forM_ [(lie, gibibytes) | lie <- lies, gibibytes <- [2, 8 :: Int]] $ \((name, lie, digests), gibibytes) ->
      it ("is caught and named when it gives " <> name <> ", at " <> show gibibytes <> " GiB") $
        withNodeFolder $ \node -> withFolderOf [] $ \out -> do
          (height, spender) <- plantUndo btcRegTest node 140 lie
          let settings = (settingsIn node out 100) {memory = Just (gibibytes * 1024 * 1024 * 1024)}
          result <- bootstrap settings (\_ -> pure ())
          case result of
            Right _ -> expectationFailure "the false record was taken"
            Left failure@(SpentDiffers _ found) -> do
              digests `shouldBe` True
              map (\m -> (m.height, m.tx, m.input)) found `shouldBe` [(height, spender, 0)]
              describeFailure failure `shouldSatisfy` isInfixOf (show spender)
            -- a wrong height is refused earlier, by the join
            Left failure -> (digests, describeFailure failure) `shouldBe` (False, describeFailure failure)
          doesDirectoryExist (out </> "db") `shouldReturn` False
  it "gives the same coins and the same files when it is stopped at any step and started again" $
    withNodeFolder $ \node -> do
      blocks <- chainOf btcRegTest node
      whole <- withFolderOf [] $ \out -> do
        handOver <- either (fail . describeFailure) pure =<< bootstrap (settingsIn node out 100) (\_ -> pure ())
        files <- settledBytes (out </> "index")
        pure (handOver, files)
      model <- either fail pure (replay btcRegTest (fst whole).height blocks)
      forM_ stops $ \(name, isStop) ->
        withFolderOf [] $ \out -> do
          let settings = settingsIn node out 100
          -- the first start stops at the event, as a process that is killed
          stopped <- try (bootstrap settings (\event -> when (isStop event) (throwIO Stopped)))
          case stopped :: Either Stopped (Either Failure HandOver) of
            Right (Right _) -> expectationFailure ("the bootstrap did not stop at " <> name)
            _ -> pure ()
          doesFileExist (handOverPath settings.indexDir) `shouldReturn` False
          again <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
          (name, again) `shouldBe` (name, fst whole)
          files <- settledBytes settings.indexDir
          (name, files == snd whole) `shouldBe` (name, True)
          inDb <- coinsOfDb btcRegTest settings.dbDir
          (name, length inDb, sort inDb == Map.toAscList model) `shouldBe` (name, Map.size model, True)
  where
    opened dir = withLayeredReader btcRegTest 20 20 dir True Nothing Nothing Nothing Nothing Nothing Nothing
    -- The files of an index, by name: small here
    settledBytes dir = do
      names <- sort <$> listDirectory dir
      forM names (\name -> (,) name <$> B.readFile (dir </> name))
    lies :: [(String, Utxo -> Utxo, Bool)]
    lies =
      [ ("another amount", \(Utxo (TxOut v s) h c) -> Utxo (TxOut (v + 1) s) h c, True),
        ("another script", \(Utxo (TxOut v s) h c) -> Utxo (TxOut v (flipped s)) h c, True),
        ("the other coinbase flag", \(Utxo o h c) -> Utxo o h (not c), True),
        ("another height", \(Utxo o h c) -> Utxo o (h - 1) c, False)
      ]
    -- the same kind of script, with one bit of its hash changed
    flipped script = case B.splitAt 5 script of
      (start, rest) | Just (byte, end) <- B.uncons rest -> start <> B.cons (byte `xor` 1) end
      _ -> script
    stops :: [(String, Event -> Bool)]
    stops =
      [ ("the end of the scan", \case StepDone (BuildStep ScanStep) _ -> True; _ -> False),
        ("the end of the join", \case StepDone (BuildStep SpendersStep) _ -> True; _ -> False),
        ("the end of the settled files", \case EndHeight _ _ -> True; _ -> False),
        ("inside the coins", \case Progress CoinsStep _ _ -> True; _ -> False),
        ("the end of the coins", \case Counted _ _ -> True; _ -> False),
        ("the end of the flush", \case StepDone FlushStep _ -> True; _ -> False),
        ("the check", \case Checked _ -> True; _ -> False),
        ("inside the load", \case Progress LoadStep _ _ -> True; _ -> False),
        ("the end of the load", \case StepDone LoadStep _ -> True; _ -> False),
        ("the end of the block index", \case StepDone IndexStep _ -> True; _ -> False)
      ]

-- | What a test throws to stop a bootstrap where it is.
data Stopped = Stopped
  deriving (Show)

instance Exception Stopped
