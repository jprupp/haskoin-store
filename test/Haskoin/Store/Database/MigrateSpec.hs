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
import Data.Serialize (decode, encode)
import Haskoin.Store.Database.BlockIndex (ModeChanged (..), settleBlockMode)
import Haskoin.Store.Database.Types (BlockMode (..), BlockModeKey (..), VersionKey (..))
import Test.QuickCheck (Gen, arbitrary, elements, forAll, listOf, oneof)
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

  it "brings a database of version 25 to 26, with block files of the store's own" $
    withSystemTempDirectory "haskoin-store-migrate-" $ \dir -> do
      openLayered net dir $ \db -> insert db.db VersionKey (25 :: Word32)
      openLayered net dir $ \db -> do
        upgradeDatabase (\_ -> return ()) db
        retrieve db.db VersionKey `shouldReturn` Just currentVersion
        retrieve db.db BlockModeKey `shouldReturn` Just OwnFilesMode

  describe "the mode of the block files" $ do
    it "is written for a new database, and accepted when it is the same" $
      withSystemTempDirectory "haskoin-store-migrate-" $ \dir ->
        openLayered net dir $ \db -> do
          upgradeDatabase (\_ -> return ()) db
          settleBlockMode (\_ -> return ()) db shared
          retrieve db.db BlockModeKey `shouldReturn` Just shared
          settleBlockMode (\_ -> fail "nothing to say") db shared

    it "refuses every change, untouched, and says what to do" $
      forM_ [(a, b) | a <- modes, b <- modes, a /= b] $ \(recorded, wanted) ->
        withSystemTempDirectory "haskoin-store-migrate-" $ \dir ->
          openLayered net dir $ \db -> do
            upgradeDatabase (\_ -> return ()) db
            settleBlockMode (\_ -> return ()) db recorded
            stored <- contents db
            settleBlockMode (\_ -> return ()) db wanted `shouldThrow` (== ModeChanged recorded wanted)
            contents db `shouldReturn` stored
            displayException (ModeChanged recorded wanted) `shouldSatisfy` \said ->
              any (`isInfixOf` said) ["--own-blocks", "--node-blocks"] && "bootstrap" `isInfixOf` said

    it "is read as it was written" $
      forAll mode $ \m -> decode (encode m) == Right m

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
    shared = SharedFilesMode "/srv/node/blocks" "/srv/node/blocks/index"
    modes = [OwnFilesMode, shared, SharedFilesMode "/mnt/node/blocks" "/srv/node/blocks/index"]
    mode :: Gen BlockMode
    mode = oneof [pure OwnFilesMode, SharedFilesMode <$> path <*> path]
    path = listOf (oneof [elements "/abc é_-", arbitrary])
    contents db = forM (columnFamilies db.db) (dump db)
