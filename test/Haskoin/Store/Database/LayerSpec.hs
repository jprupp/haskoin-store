-- | The recent layer from one start of the store to the next
-- ("Haskoin.Store.Database.Layer"): what a store had when it ended, however
-- it ended, is what the next start has, and a start with other files has the
-- blocks of the tables, or some of those above them, never others. A crash is an
-- action that ends with an exception. What the reads give after a start is
-- compared in "Haskoin.Store.Database.ChainSpec".
module Haskoin.Store.Database.LayerSpec (spec) where

import Control.Concurrent (yield)
import Control.Concurrent.STM (readTVarIO)
import Control.Exception
  ( AsyncException (UserInterrupt),
    IOException,
    SomeException,
    fromException,
    handleJust,
    throwIO,
  )
import Control.Monad (forM_, guard, replicateM_, void, when, zipWithM_)
import Data.ByteString qualified as B
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Word (Word32)
import Haskoin (Net (BtcRegTest), btcRegTest)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Database.BlockIndex
import Haskoin.Store.Database.Folder
import Haskoin.Store.Database.FolderSpec (back, best, fold, grow, growAt, hashOf, placeIn)
import Haskoin.Store.Database.Layer
import Haskoin.Store.Database.Logic (initBest)
import Haskoin.Store.Database.Mended (mendedCount)
import Haskoin.Store.Database.Reader (DatabaseReader (..), readerOf)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Sediment (StepId (..))
import Sediment qualified as S
import System.Directory (doesFileExist, removeFile)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Log.FastLogger (LogStr)
import Test.Hspec

spec :: Spec
spec = describe "The layer of the folder" $ do
  forM_ ends $ \(name, end) ->
    it ("is there again after " <> name <> ", with the tags and the mended places, and its blocks can be taken back") $
      withDir $ \dir -> do
        given <- newIORef Nothing
        handleJust (guard . expected) return . starts few dir $ \folder r -> do
          low <- grow r 4 (genesisNode btcRegTest)
          b <- growAt r (placeIn 1) low
          noteMended r (hashOf b) (placeIn 4)
          setLeftForGood r 3
          tip <- grow r 3 b
          fold folder `shouldReturn` tip.height - 2
          writeIORef given (Just (hashOf b, hashOf tip))
          () <- end
          return ()
        (moved, tip) <- readIORef given >>= maybe (fail "the first start did not end") return
        starts few dir $ \folder r -> do
          best r `shouldReturn` tip
          getLeftForGood r `shouldReturn` Just 3
          getBlockFileVal r moved `shouldReturn` Just (placeIn 4)
          mendedCount <$> readTVarIO folder.mended `shouldReturn` 1
          replicateM_ 2 (best r >>= back r >>= (`shouldBe` Right ()))
          (best r >>= back r) >>= (`shouldSatisfy` isLeft)
  it "is there again at each start, however the one before ended" $
    withDir $ \dir -> do
      tip <- starts many dir $ \_ r -> grow r 5 (genesisNode btcRegTest)
      crashes dir $ \_ r -> best r `shouldReturn` hashOf tip
      higher <- starts many dir $ \_ r -> grow r 2 tip
      starts many dir $ \_ r -> best r `shouldReturn` hashOf higher
  it "lacks a place mended after its last block, and says that it is not settled" $
    withDir $ \dir -> do
      tip <- starts few dir $ \folder r -> do
        tip <- grow r 6 (genesisNode btcRegTest)
        fold folder `shouldReturn` tip.height - 2
        noteMended r (hashOf tip) (placeIn 4)
        settledPlaces r `shouldReturn` Nothing
        return tip
      starts few dir $ \folder r -> do
        best r `shouldReturn` hashOf tip
        mendedCount <$> readTVarIO folder.mended `shouldReturn` 0
  it "has the blocks of the newest branch after a reorganisation" $
    withDir $ \dir -> do
      tip <- starts many dir $ \_ r -> do
        low <- grow r 3 (genesisNode btcRegTest)
        _ <- grow r 3 low
        replicateM_ 3 (best r >>= back r >>= (`shouldBe` Right ()))
        mapM doesFileExist (files dir [0 .. 6]) `shouldReturn` map (<= 3) [0 .. 6 :: Int]
        -- the first block taken back again, on which those after it fit
        growAt r (placeIn 7) low
      starts many dir $ \_ r -> do
        best r `shouldReturn` hashOf tip
        getBlockFileVal r (hashOf tip) `shouldReturn` Just (placeIn 7)
  it "has no file of a block that the tables hold, and does not put one back" $
    withDir $ \dir -> do
      tip <- starts few {foldEvery = 100} dir $ \_ r -> grow r 8 (genesisNode btcRegTest)
      let all' = files dir [0 .. tip.height]
      kept <- mapM B.readFile all'
      starts few dir $ \folder r -> do
        best r `shouldReturn` hashOf tip
        fold folder `shouldReturn` tip.height - 2
        -- the thread that folds removes them, after the folds
        let untilGone = do
              left <- or <$> mapM doesFileExist (files dir [0 .. tip.height - 2])
              when left (yield >> untilGone)
        untilGone
        mapM doesFileExist (files dir [tip.height - 1, tip.height]) `shouldReturn` [True, True]
      zipWithM_ B.writeFile all' kept
      starts few {foldEvery = 100} dir $ \folder r -> do
        best r `shouldReturn` hashOf tip
        fmap (.height) <$> settledStep folder `shouldReturn` Just (tip.height - 2)
  it "has the blocks below a file that is cut short, changed or missing, and says so" $
    withDir $ \dir -> do
      starts many dir $ \_ r -> void (grow r 8 (genesisNode btcRegTest))
      let file = stepFile dir 5
      kept <- B.readFile file
      let size = B.length kept
          changed at = B.concat [B.take at kept, B.map (+ 1) (B.take 1 (B.drop at kept)), B.drop (at + 1) kept]
          -- not in the first bytes, which say whose the file is
          own = size `div` 2
          cut = [B.take (size * n `div` 10) kept | n <- [0 .. 9]] <> [B.take (size - 1) kept]
      forM_ (cut <> [changed own, changed (size - 1)]) $ \bytes -> do
        B.writeFile file bytes
        heightNow dir `shouldReturn` (4, 1)
      removeFile file
      heightNow dir `shouldReturn` (4, 0)
      B.writeFile file kept
      heightNow dir `shouldReturn` (8, 0)
  it "is not that of another folder" $
    withDir $ \dir -> withDir $ \other -> do
      starts many dir $ \_ r -> void (grow r 3 (genesisNode btcRegTest))
      starts many other $ \_ _ -> return ()
      forM_ [1 .. 3] $ \height ->
        B.readFile (stepFile dir height) >>= B.writeFile (stepFile other height)
      heightNow other `shouldReturn` (0, 0)
  where
    withDir f = withSystemTempDirectory "haskoin-store-layer-" (f . (</> "folder"))
    files dir = map (stepFile dir)
    ends :: [(String, IO ())]
    ends =
      [ ("a stop", return ()),
        ("a signal to stop", throwIO UserInterrupt),
        ("a crash", ioError (userError crash))
      ]
    -- two blocks kept, and a fold due at each block above them
    few = FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024}
    -- more than any test here has
    many = storeOptions
    expected :: SomeException -> Bool
    expected e = fromException e == Just UserInterrupt || maybe False isCrash (fromException e)

-- | A start of a store with this folder, which has the genesis block.
starts :: FolderOptions -> FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO a) -> IO a
starts = startsWith (\_ -> return ())

-- | A start that logs its warnings with this action.
startsWith :: (LogStr -> IO ()) -> FolderOptions -> FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO a) -> IO a
startsWith push opts dir action =
  withFolder dir False opts $ \folder ->
    putLayerBack Logger {level = LevelWarn, source = "", priorities = False, push} folder >> do
      r <- readerOf btcRegTest 20 3 Nothing folder
      initBest r >>= either (fail . show) return
      action folder r

-- | A start that ends with an exception once the action is done.
crashes :: FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO ()) -> IO ()
crashes dir action =
  starts storeOptions dir (\folder r -> action folder r >> ioError (userError crash))
    `shouldThrow` isCrash

crash :: String
crash = "a crash"

isCrash :: IOException -> Bool
isCrash e = isUserError e && ioeGetErrorString e == crash

-- | A start: the height of its best block, and how many warnings it logged.
heightNow :: FilePath -> IO (Word32, Int)
heightNow dir = do
  warnings <- newIORef 0
  height <- startsWith (\_ -> modifyIORef' warnings (+ 1)) storeOptions dir $ \folder _ ->
    S.withView folder.sediment (maybe (fail "no step") (\step -> return step.height) . S.viewStep)
  (height,) <$> readIORef warnings
