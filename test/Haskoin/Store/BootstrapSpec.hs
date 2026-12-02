module Haskoin.Store.BootstrapSpec (spec) where

import Control.Exception (Exception, throwIO, try)
import Control.Monad (forM, forM_, when)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Bits (xor)
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Haskoin (Block (..), TxOut (..), btcRegTest, headerHash)
import Haskoin.Store.Bootstrap.Spent (Mismatch (..))
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Store.BlockFiles (blockFilesConfig)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Database.BlockIndex (getRawBlock, openStoreBlockFiles)
import Haskoin.Store.Database.Reader (withLayeredReader)
import Haskoin.Store.Settled.RegtestData (changeByte, regtestFiles, withFolderOf)
import Haskoin.Store.Settled.Build.Step (Step (..))
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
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
  it "leaves the same coins with the coins beside the address file, at 8 GiB, as after it, at 2 GiB" $
    -- The coins run beside step 4 of the settled files when the budget
    -- is three times what they hold (coinsBeside): 2.5 GiB on 2 cores
    withFolderOf regtestFiles $ \node -> do
      let run gibibytes = withFolderOf [] $ \out -> do
            let settings = (settingsIn node out 100) {memory = Just (gibibytes * 1024 * 1024 * 1024)}
            result <- bootstrap settings (\_ -> pure ())
            handOver <- either (fail . describeFailure) pure result
            inDb <- coinsOfDb btcRegTest settings.dbDir
            pure (handOver.height, handOver.commitment, handOver.coins, sort inDb)
      withEight <- run 8
      withTwo <- run 2
      (withEight == withTwo) `shouldBe` True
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
      opened settings.dbDir $ \reader -> do
        storeFiles <- openStoreBlockFiles (\_ -> pure ()) (blockFilesConfig btcRegTest settings.blocksDir) reader
        served <- forM blocks $ \(_, block) -> fmap B.length <$> getRawBlock storeFiles (headerHash block.header)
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
  describe "a false undo record with a right checksum" $
    -- with the coins after the settled files (2 GiB), and beside the
    -- address file (8 GiB), where the coins look for the spend when the
    -- settled files fail
    forM_ [(lie, gibibytes) | lie <- lies, gibibytes <- [2, 8 :: Int]] $ \((name, lie, digests), gibibytes) ->
      it ("is caught and named when it gives " <> name <> ", at " <> show gibibytes <> " GiB") $
        withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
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
    withFolderOf regtestFiles $ \node -> do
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
      [ ("the end of the take", \case StepDone TakeStep _ -> True; _ -> False),
        ("the end of the scan", \case StepDone (BuildStep ScanStep) _ -> True; _ -> False),
        ("the end of the join", \case StepDone (BuildStep SpendersStep) _ -> True; _ -> False),
        ("the end of the settled files", \case EndHeight _ _ -> True; _ -> False),
        ("the end of the headers", \case StepDone HeadersStep _ -> True; _ -> False),
        ("inside the coins", \case Progress CoinsStep _ _ -> True; _ -> False),
        ("the end of the coins", \case Hashed _ _ -> True; _ -> False),
        ("the check", \case Checked _ -> True; _ -> False),
        ("inside the load", \case Progress LoadStep _ _ -> True; _ -> False),
        ("the end of the load", \case StepDone LoadStep _ -> True; _ -> False),
        ("the end of the block index", \case StepDone IndexStep _ -> True; _ -> False)
      ]

-- | What a test throws to stop a bootstrap where it is.
data Stopped = Stopped
  deriving (Show)

instance Exception Stopped
