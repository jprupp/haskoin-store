-- | The decision of a store that starts on a database: follow it, wait
-- for the node or its index, bootstrap, or refuse
-- ("Haskoin.Store.Prepare"), and
-- what @\/health@ says meanwhile ("Haskoin.Store.Web.Preparing"). Pure:
-- the runs against a node are in "Haskoin.Store.StartSpec".
module Haskoin.Store.PrepareSpec (spec) where

import Control.Monad (forM_)
import Data.Text qualified as T
import Haskoin (btcRegTest)
import Haskoin.Store.Data
  ( Check (..),
    CheckStatus (..),
    Detail (..),
    Health (..),
    PreparationHealth (..),
    PreparePhase (..),
    checkType,
  )
import Haskoin.Store.Prepare
  ( DatabaseState (..),
    IndexState (..),
    NodeState (..),
    PrepareStep (..),
    clearMarked,
    needsIndex,
    prepareStep,
    bootstrapMarker,
  )
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Web.Preparing (PreparingWeb (..), preparingHealth)
import System.Directory (createDirectory, doesPathExist, listDirectory)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "Haskoin.Store.Prepare" $ do
  describe "prepareStep" $ do
    it "follows a database that has data, whatever its node and its index" $
      forM_ [(r, d, h, x) | r <- [False, True], d <- [False, True], h <- heights, x <- indexes] $ \(r, d, h, x) ->
        prepareStep r HasData (NodeState d h) x `shouldBe` FollowData
    it "waits for a node in its initial download, with an empty database, whatever its height" $
      forM_ [(r, h, x) | r <- [False, True], h <- heights, x <- indexes] $ \(r, h, x) ->
        prepareStep r EmptyDatabase (NodeState True h) x `shouldBe` WaitForNode
    it "follows from the genesis block a node that has the genesis block alone" $
      forM_ [(r, x) | r <- [False, True], x <- indexes] $ \(r, x) ->
        prepareStep r EmptyDatabase (NodeState False 0) x `shouldBe` FollowFromGenesis
    it "bootstraps a chain of one block or more when the node's index of coin statistics has it" $
      forM_ [(r, h) | r <- [False, True], h <- longer] $ \(r, h) ->
        prepareStep r EmptyDatabase (NodeState False h) IndexReady `shouldBe` Bootstrap
    it "waits for an index of coin statistics that is being built" $
      forM_ [(r, h) | r <- [False, True], h <- longer] $ \(r, h) ->
        prepareStep r EmptyDatabase (NodeState False h) (IndexAt 10) `shouldBe` WaitForIndex
    it "follows from the genesis block on regtest a node without the index, and refuses one elsewhere" $
      forM_ longer $ \h -> do
        prepareStep True EmptyDatabase (NodeState False h) NoIndex `shouldBe` FollowFromGenesis
        prepareStep False EmptyDatabase (NodeState False h) NoIndex `shouldBe` NeedsIndex
    it "tells the operator the line to add to the node's configuration" $
      needsIndex `shouldSatisfy` T.isInfixOf "coinstatsindex=1"
  describe "clearMarked" $ do
    it "deletes the database and the files of a bootstrap that did not end, and leaves a folder with no marker" $
      withSystemTempDirectory "haskoin-store-prepare-" $ \folder -> do
        createDirectory (folder </> "db")
        createDirectory (folder </> "bootstrap")
        writeFile (bootstrapMarker folder) ""
        clearMarked quiet folder `shouldReturn` ["A bootstrap started and did not end"]
        listDirectory folder `shouldReturn` []
        createDirectory (folder </> "db")
        clearMarked quiet folder `shouldReturn` []
        doesPathExist (folder </> "db") `shouldReturn` True
  describe "preparingHealth" $
    it "fails, with the service and what the store does and how far its node is" $ do
      let web = PreparingWeb {net = btcRegTest, version = "test", tls = Nothing}
          p =
            PreparationHealth
              { phase = PrepareWaitingForDownload,
                embedded = True,
                rpc = True,
                synced = False,
                headers = Just 812,
                blocks = Just 700,
                index = Nothing,
                step = Nothing,
                problem = Nothing,
                rebuild = Just "A bootstrap started and did not end"
              }
          health = preparingHealth web 2000000000 p
      health.ok `shouldBe` False
      map (\c -> (checkType c.detail, c.status)) health.checks
        `shouldBe` [("service", Passing), ("preparation", Failing)]
      [d | Check {detail = PreparationDetail d} <- health.checks] `shouldBe` [p]
      health.text `shouldSatisfy` T.isInfixOf "initial block download"
      health.text `shouldSatisfy` T.isInfixOf "A bootstrap started and did not end"
  where
    quiet = Logger {level = LevelError, source = "", push = \_ -> pure ()}
    heights = [0, 1, 144, 925301, maxBound]
    longer = [1, 7, 144, 925301, maxBound]
    indexes = [NoIndex, IndexAt 0, IndexAt 500, IndexReady]
