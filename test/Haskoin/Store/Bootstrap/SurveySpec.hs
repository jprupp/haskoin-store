-- | The survey of a folder ("Haskoin.Store.Bootstrap.Survey") from which
-- the node removes a file while it is surveyed: made with a link to
-- nothing, which is listed, and is not there when it is opened.
module Haskoin.Store.Bootstrap.SurveySpec (spec) where

import Control.Monad (forM_)
import Data.Either (isLeft)
import Haskoin.Store.Bootstrap.Survey (Survey (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), chainBlocks, chainTip, chainTo)
import Haskoin.Store.Settled.RegtestData (regtestFiles, withFolderOf)
import Haskoin.Store.Settled.RegtestReads (chainOf, surveyOf)
import System.Directory (createFileLink, removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "A survey while the node removes a file" $ do
  it "gives the chain when no block of it was in the file" $
    withFolderOf regtestFiles $ \dir -> do
      listed <- chainOf dir
      forM_ ["blk00005.dat", "rev00005.dat"] $ \added -> createFileLink "removed" (dir </> added)
      without <- chainOf dir
      chainBlocks without `shouldBe` chainBlocks listed
  forM_ ["blk00002.dat", "rev00002.dat"] $ \name ->
    it ("gives no chain up to the node's best block without " <> name) $
      withFolderOf regtestFiles $ \dir -> do
        Just tip <- chainTip <$> chainOf dir
        removeFile (dir </> name)
        createFileLink "removed" (dir </> name)
        survey <- surveyOf dir
        chainTo tip.block.hash survey.tree survey.pairing `shouldSatisfy` isLeft
