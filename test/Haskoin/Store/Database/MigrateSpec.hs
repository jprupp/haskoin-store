module Haskoin.Store.Database.MigrateSpec (spec) where

import Control.Exception (Exception (..))
import Control.Monad (forM, forM_, replicateM_)
import Data.List (isInfixOf)
import Data.Word (Word32)
import Database.RocksDB (columnFamilies)
import Database.RocksDB.Query (insert, retrieve)
import Haskoin (btcRegTest)
import Haskoin.Store.Database.Migrate
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (VersionKey (..))
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.IO.Error (ioeGetErrorString)
import Test.Hspec

spec :: Spec
spec = describe "the version of the database" $ do
  it "is the current one for a new database" $
    withSystemTempDirectory "haskoin-store-migrate-" $ \dir ->
      openLayered net dir $ \db -> do
        upgradeDatabase (\_ -> return ()) db
        retrieve db.db VersionKey `shouldReturn` Just currentVersion
        -- a second run finds nothing to do, and says nothing
        upgradeDatabase (\_ -> fail "nothing to say") db

  it "refuses the database of an older store, untouched, and says to start again" $
    forM_ [18, 22, 23, 24 :: Word32] $ \v ->
      withSystemTempDirectory "haskoin-store-migrate-" $ \dir -> do
        stored <- openLayered net dir $ \db -> do
          insert db.db VersionKey v
          contents db
        openLayered net dir $ \db -> do
          upgradeDatabase (\_ -> return ()) db `shouldThrow` (== UnknownVersion v)
          contents db `shouldReturn` stored
        displayException (UnknownVersion v) `shouldSatisfy` ("empty database folder" `isInfixOf`)

  it "refuses the database of a newer store, untouched" $
    withSystemTempDirectory "haskoin-store-migrate-" $ \dir ->
      openLayered net dir $ \db -> do
        insert db.db VersionKey (currentVersion + 1)
        upgradeDatabase (\_ -> return ()) db `shouldThrow` (== UnknownVersion (currentVersion + 1))
        retrieve db.db VersionKey `shouldReturn` Just (currentVersion + 1)
        displayException (UnknownVersion (currentVersion + 1))
          `shouldSatisfy` ("newer haskoin-store" `isInfixOf`)

  it "cannot be opened by a store that does not know the merge operators, which leaves its merge records be" $
    withSystemTempDirectory "haskoin-store-merges-" $ \dir -> do
      -- blocks with merge records, which are in the write-ahead log and
      -- in no table file when the database is closed
      written <- openLayered net dir $ \db -> do
        upgradeDatabase (\_ -> return ()) db
        startChain db
        replicateM_ 5 (mine db [])
        contents db
      length [() | cf <- written, not (null cf)] `shouldSatisfy` (> 5)
      -- RocksDB would open the database without the merge operators,
      -- and drop those merge records: it does not get that far, for
      -- want of the column family that such a store does not know
      openOlder net dir (\_ -> return ()) `shouldThrow` \e ->
        "merge-operators" `isInfixOf` ioeGetErrorString e
      openLayered net dir contents `shouldReturn` written
  where
    net = btcRegTest
    contents db = forM (columnFamilies db.db) (dump db)
