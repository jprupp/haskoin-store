-- | The file that says in which instance of the node the places of the
-- store's chain were checked ("Haskoin.Store.Node.Checked"): it reads as
-- it was written, and one that was cut, or that does not read, says
-- nothing. What a start of the store makes of it is in
-- "Haskoin.Store.Node.SharedSpec".
module Haskoin.Store.Node.CheckedSpec (spec) where

import Data.ByteString qualified as B
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian, picosecondsToDiffTime)
import Haskoin (genesisBlock, headerHash)
import Haskoin qualified as H
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Checked
import Haskoin.Store.Node.Watch (NodeRun (..))
import System.Directory (listDirectory)
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "The file of the places that were checked" $ do
  it "reads as it was written, to the last digit of the time" $
    forAll written $ \checked -> ioProperty . withSystemTempDirectory "haskoin-store-checked-" $ \dir -> do
      writeChecked dir checked
      back <- readChecked dir
      names <- listDirectory dir
      return ((back, names) === (Just checked, ["checked"]))
  it "is written over, and says nothing once it is forgotten" $
    withSystemTempDirectory "haskoin-store-checked-" $ \dir -> do
      forgetChecked dir
      readChecked dir `shouldReturn` Nothing
      writeChecked dir (at 1)
      writeChecked dir (at 2)
      readChecked dir `shouldReturn` Just (at 2)
      forgetChecked dir
      readChecked dir `shouldReturn` Nothing
  it "says nothing when it was cut, or is not such a file" $
    withSystemTempDirectory "haskoin-store-checked-" $ \dir -> do
      writeChecked dir (at 1)
      whole <- B.readFile (checkedFile dir)
      mapM_
        (\bytes -> B.writeFile (checkedFile dir) bytes >> (readChecked dir `shouldReturn` Nothing))
        [B.take (B.length whole `div` 2) whole, B.take (B.length whole - 1) whole, "", "\xff\xfe\0", "checked"]
  where
    at height =
      Checked
        { database = "00ff",
          height,
          hash = headerHash (genesisBlock @'H.BtcRegTest).header,
          run = NodeRun {manifests = ["MANIFEST-000002"], opened = Nothing}
        }
    written = do
      height <- arbitrary
      name <- T.pack <$> arbitrary
      manifests <- arbitrary
      day <- choose (0, 40000)
      picoseconds <- choose (0, 86399999999999999)
      opened <-
        elements
          [Nothing, Just (UTCTime (toEnum day `max` fromGregorian 1970 1 1) (picosecondsToDiffTime picoseconds))]
      return (at height) {database = name, run = NodeRun {manifests, opened}}
