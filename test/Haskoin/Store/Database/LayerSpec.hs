-- | The recent layer from one start of the store to the next
-- ("Haskoin.Store.Database.Layer"): what an orderly stop leaves is what
-- the next start has, once, and a start with any other file has the blocks
-- of the files, or some of those above them, never others. A crash is an
-- action that ends with an exception. What the reads give after a start is
-- compared in "Haskoin.Store.Database.ChainSpec".
module Haskoin.Store.Database.LayerSpec (spec) where

import Control.Concurrent.STM (readTVarIO)
import Control.Exception (AsyncException (UserInterrupt), handleJust, throwIO)
import Control.Monad (forM_, guard, replicateM_, void)
import Data.ByteString (ByteString)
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
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Log.FastLogger (LogStr)
import Test.Hspec

spec :: Spec
spec = describe "The layer of the folder" $ do
  forM_ [("a stop", return ()), ("a signal to stop", throwIO UserInterrupt)] $ \(name, end) ->
    it ("is there again after " <> name <> ", with the tags and the mended places, and its blocks can be taken back") $
      withDir $ \dir -> do
        given <- newIORef Nothing
        handleJust (guard . (== UserInterrupt)) return . starts few dir $ \folder r -> do
          low <- grow r 4 (genesisNode btcRegTest)
          b <- growAt r (placeIn 1) low
          noteMended r (hashOf b) (placeIn 4)
          setLeftForGood r 3
          tip <- grow r 3 b
          fold folder `shouldReturn` tip.height - 2
          -- after the last step: the next would carry it
          noteMended r (hashOf tip) (placeIn 5)
          writeIORef given (Just (hashOf b, hashOf tip))
          end
        (moved, tip) <- readIORef given >>= maybe (fail "the first start did not end") return
        starts few dir $ \folder r -> do
          doesFileExist (layerFile dir) `shouldReturn` False
          best r `shouldReturn` tip
          getLeftForGood r `shouldReturn` Just 3
          getBlockFileVal r moved `shouldReturn` Just (placeIn 4)
          getBlockFileVal r tip `shouldReturn` Just (placeIn 5)
          mendedCount <$> readTVarIO folder.mended `shouldReturn` 2
          replicateM_ 2 (best r >>= back r >>= (`shouldBe` Right ()))
          (best r >>= back r) >>= (`shouldSatisfy` isLeft)
  it "is not kept while only a read found where the node has a block of it now" $
    withDir $ \dir -> do
      starts many dir $ \_ r -> do
        tip <- grow r 2 (genesisNode btcRegTest)
        noteMoved r (hashOf tip) (placeIn 4)
      doesFileExist (layerFile dir) `shouldReturn` False
  it "is lost in a crash, also in one after a start that had it" $
    withDir $ \dir -> do
      crashes dir $ \_ r -> void (grow r 5 (genesisNode btcRegTest))
      starts many dir $ \folder r -> do
        settledStep folder `shouldReturn` Nothing
        void (grow r 5 (genesisNode btcRegTest))
      crashes dir $ \_ r -> best r >>= (`shouldNotBe` hashOf (genesisNode btcRegTest))
      starts many dir $ \_ r -> best r `shouldReturn` hashOf (genesisNode btcRegTest)
  it "has only the steps above those of the files, when a fold wrote some after it was kept" $
    withDir $ \dir -> do
      tip <- starts few {foldEvery = 100} dir $ \_ r -> grow r 8 (genesisNode btcRegTest)
      kept <- B.readFile (layerFile dir)
      starts few dir $ \folder r -> do
        best r `shouldReturn` hashOf tip
        fold folder `shouldReturn` tip.height - 2
      B.writeFile (layerFile dir) kept
      starts few {foldEvery = 100} dir $ \folder r -> do
        best r `shouldReturn` hashOf tip
        fmap (.height) <$> settledStep folder `shouldReturn` Just (tip.height - 2)
  it "has the steps before the damage of a file that is cut short or changed, and says so" $
    withDir $ \dir -> do
      starts many dir $ \_ r -> void (grow r 8 (genesisNode btcRegTest))
      kept <- B.readFile (layerFile dir)
      let size = B.length kept
          changed at = B.concat [B.take at kept, B.map (+ 1) (B.take 1 (B.drop at kept)), B.drop (at + 1) kept]
          damaged =
            [B.take (size * n `div` 10) kept | n <- [1 .. 9]]
              <> [changed (size * n `div` 10) | n <- [0 .. 9]]
              <> [B.take (size - 1) kept]
      heights <- mapM (heightWith dir) damaged
      -- of the whole file it is 8
      map fst heights `shouldSatisfy` all (< 8)
      maximum (map fst heights) `shouldBe` 7
      map snd heights `shouldSatisfy` all (== 1)
      heightWith dir kept `shouldReturn` (8, 0)
      heightWith dir "" `shouldReturn` (0, 0)
  it "is not that of another folder" $
    withDir $ \dir -> withDir $ \other -> do
      starts many dir $ \_ r -> void (grow r 3 (genesisNode btcRegTest))
      kept <- B.readFile (layerFile dir)
      starts many other $ \_ _ -> return ()
      heightWith other kept `shouldReturn` (0, 0)
  where
    withDir f = withSystemTempDirectory "haskoin-store-layer-" (f . (</> "folder"))
    -- two blocks kept, and a fold due at each block above them
    few = FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024}
    -- more than any test here has
    many = storeOptions

-- | A start of a store with this folder, which has the genesis block.
starts :: FolderOptions -> FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO a) -> IO a
starts = startsWith (\_ -> return ())

-- | A start that logs its warnings with this action.
startsWith :: (LogStr -> IO ()) -> FolderOptions -> FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO a) -> IO a
startsWith push opts dir action =
  withFolder dir False opts $ \folder ->
    keepingLayer Logger {level = LevelWarn, source = "", priorities = False, push} dir folder $ do
      r <- readerOf btcRegTest 20 3 Nothing folder
      initBest r >>= either (fail . show) return
      action folder r

-- | A start that ends with an exception once the action is done.
crashes :: FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO ()) -> IO ()
crashes dir action =
  starts storeOptions dir (\folder r -> action folder r >> ioError (userError "a crash"))
    `shouldThrow` (\e -> isUserError e && ioeGetErrorString e == "a crash")

-- | A start with these bytes as the file of the layer: the height of its
-- best block, and how many warnings it logged.
heightWith :: FilePath -> ByteString -> IO (Word32, Int)
heightWith dir bytes = do
  B.writeFile (layerFile dir) bytes
  warnings <- newIORef 0
  height <- startsWith (\_ -> modifyIORef' warnings (+ 1)) storeOptions dir $ \folder _ ->
    S.withView folder.sediment (maybe (fail "no step") (\step -> return step.height) . S.viewStep)
  (height,) <$> readIORef warnings
