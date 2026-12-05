module Haskoin.Store.Database.VersionSpec (spec) where

import Control.Exception (Exception (..))
import Control.Monad (forM, forM_, replicateM_)
import Data.ByteString qualified as B
import Data.Either (isLeft)
import Data.List (isInfixOf)
import Data.Word (Word32)
import Database.RocksDB (columnFamilies)
import Database.RocksDB.Query (insert, retrieve)
import Haskoin (btcRegTest)
import Haskoin.Store.Database.Version
import Data.Default (def)
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    columnFamilyConfig,
    mergeGuardFamily,
    tokenFamilyConfig,
    withReader,
  )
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
    withSystemTempDirectory "haskoin-store-version-" $ \dir ->
      openLayered net dir $ \db -> do
        checkVersion (\_ -> return ()) db
        retrieve db.db VersionKey `shouldReturn` Just currentVersion
        -- a second run finds nothing to do, and says nothing
        checkVersion (\_ -> fail "nothing to say") db

  it "refuses the database of any other version, older or newer, untouched, and says what to do" $
    forM_ [18, 22, 23, 24, 25, 26, currentVersion + 1 :: Word32] $ \v ->
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        stored <- openLayered net dir $ \db -> do
          insert db.db VersionKey v
          contents db
        openLayered net dir $ \db -> do
          checkVersion (\_ -> return ()) db `shouldThrow` (== VersionRefused v)
          contents db `shouldReturn` stored
        displayException (VersionRefused v) `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["converts no database", "Remove the database folder", "--dir", "sync again"]

  describe "the mode of the block files" $ do
    it "is written for a new database, and accepted when it is the same" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir ->
        openLayered net dir $ \db -> do
          checkVersion (\_ -> return ()) db
          settleBlockMode (\_ -> return ()) db shared
          retrieve db.db BlockModeKey `shouldReturn` Just shared
          settleBlockMode (\_ -> fail "nothing to say") db shared

    it "refuses every change, untouched, and says what to do" $
      forM_ [(a, b) | a <- modes, b <- modes, a /= b] $ \(recorded, wanted) ->
        withSystemTempDirectory "haskoin-store-version-" $ \dir ->
          openLayered net dir $ \db -> do
            checkVersion (\_ -> return ()) db
            settleBlockMode (\_ -> return ()) db recorded
            stored <- contents db
            settleBlockMode (\_ -> return ()) db wanted `shouldThrow` (== ModeChanged recorded wanted)
            contents db `shouldReturn` stored
            displayException (ModeChanged recorded wanted) `shouldSatisfy` \said ->
              "--node-blocks" `isInfixOf` said && "bootstrap" `isInfixOf` said

    it "is read as it was written" $
      forAll mode $ \m -> decode (encode m) == Right m

    it "refuses the mode of block files of the store's own, which the store no longer keeps" $
      (decode (B.singleton 0) :: Either String BlockMode) `shouldSatisfy` isLeft

  it "cannot be opened by a store that does not know the merge operators, which leaves its merge records be" $
    withSystemTempDirectory "haskoin-store-merges-" $ \dir -> do
      -- blocks with merge records, which are in the write-ahead log and
      -- in no table file when the database is closed
      written <- openLayered net dir $ \db -> do
        checkVersion (\_ -> return ()) db
        startChain db
        replicateM_ 5 (mine db [])
        contents db
      length [() | cf <- written, not (null cf)] `shouldSatisfy` (> 5)
      -- RocksDB would open the database without the merge operators,
      -- and drop those merge records: it does not get that far, for
      -- want of the column family that such a store does not know
      openOlder net dir (\_ -> return ()) `shouldThrow` \e ->
        mergeGuardFamily `isInfixOf` ioeGetErrorString e
      openLayered net dir contents `shouldReturn` written

  it "cannot be opened by a store of version 26, which would add back the families of the old mempool" $
    withSystemTempDirectory "haskoin-store-layout-" $ \dir -> do
      written <- openLayered net dir $ \db -> do
        checkVersion (\_ -> return ()) db
        startChain db
        contents db
      openVersion26 dir `shouldThrow` \e -> mergeGuardFamily `isInfixOf` ioeGetErrorString e
      openLayered net dir contents `shouldReturn` written
  where
    -- the column families as a store of version 26 opened them
    openVersion26 dir =
      withReader v26 (\_ -> return ()) net 20 32 dir False Nothing Nothing Nothing Nothing Nothing Nothing $ \_ ->
        return ()
    v26 bloom cached =
      columnFamilyConfig bloom cached
        <> [("mempool", def), ("mempool-addr", def), ("merge-operators", def)]
        <> tokenFamilyConfig bloom cached
    net = btcRegTest
    shared = SharedFilesMode "/srv/node/blocks" "/srv/node/blocks/index"
    modes = [shared, SharedFilesMode "/mnt/node/blocks" "/srv/node/blocks/index"]
    mode :: Gen BlockMode
    mode = SharedFilesMode <$> path <*> path
    path = listOf (oneof [elements "/abc é_-", arbitrary])
    contents db = forM (columnFamilies db.db) (dump db)
