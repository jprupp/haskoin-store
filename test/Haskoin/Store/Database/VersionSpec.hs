module Haskoin.Store.Database.VersionSpec (spec) where

import Control.Exception (Exception (..))
import Control.Monad (forM, forM_, replicateM_)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.Either (isLeft)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, sort)
import Data.Serialize (decode, encode)
import Data.Time.Clock (UTCTime)
import Data.Word (Word32)
import Database.RocksDB
  ( Config (..),
    columnFamilies,
    flush,
    mergeCF,
    put,
    putCF,
    withDBCF,
  )
import Database.RocksDB.Query (insert, retrieve)
import Haskoin (btcRegTest)
import Haskoin.Store.Database.BlockIndex (ModeChanged (..), settleBlockMode)
import Haskoin.Store.Database.Merge (balanceOperator, historyOperator)
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    columnFamilyConfig,
    mergeGuardFamily,
    tokenFamilyConfig,
    withLayeredReader,
    withReader,
  )
import Haskoin.Store.Database.Types (BlockMode (..), BlockModeKey (..), VersionKey (..))
import Haskoin.Store.Database.Version
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.Directory (createDirectory, getFileSize, getModificationTime, listDirectory)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString)
import Test.Hspec
import Test.QuickCheck (Gen, arbitrary, elements, forAll, listOf, oneof)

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
    forM_ [18, 22, 23, 24, 25, 26, 30, currentVersion + 1 :: Word32] $ \v ->
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        stored <- openLayered net dir $ \db -> do
          insert db.db VersionKey v
          contents db
        openLayered net dir $ \db -> do
          checkVersion (\_ -> return ()) db `shouldThrow` (== VersionRefused v)
          contents db `shouldReturn` stored
        displayException (VersionRefused v) `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["Nothing was changed", "remove the database folder", "--dir"]

  it "refuses a database of the version before the current one, and says to resync" $ do
    currentVersion `shouldBe` 33
    versionStep False (Just 32) `shouldBe` RefuseDatabase 32
    versionRefusal False 32 `shouldSatisfy` \said ->
      all (`isInfixOf` said) ["version 32", "full resync", "--replace-old-database", "Nothing was changed"]

  describe "versionStep" $ do
    it "keeps no database, one with no version yet and one of the current version, setting or not" $
      forM_ [False, True] $ \replaceOld -> do
        versionStep replaceOld Nothing `shouldBe` KeepDatabase
        versionStep replaceOld (Just currentVersion) `shouldBe` KeepDatabase
    it "replaces a database of any other version with --replace-old-database, and refuses it without" $
      forM_ (older <> newer) $ \v -> do
        versionStep True (Just v) `shouldBe` ReplaceDatabase v
        versionStep False (Just v) `shouldBe` RefuseDatabase v
    it "says what to do for older and newer databases" $ do
      forM_ older $ \v ->
        versionRefusal False v `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["older", "--replace-old-database", "REPLACE_OLD_DATABASE", "Nothing was changed"]
      forM_ newer $ \v ->
        versionRefusal False v `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["newer", "--replace-old-database", "REPLACE_OLD_DATABASE", "Nothing was changed"]

  describe "storedVersion" $ do
    it "finds none where there is no database, or an empty folder" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        storedVersion (dir </> "db") `shouldReturn` Nothing
        createDirectory (dir </> "db")
        storedVersion (dir </> "db") `shouldReturn` Nothing
    it "reads the version of a database of the store's layout, and leaves its data, in table files too" $
      forM_ [24, currentVersion, currentVersion + 1] $ \v ->
        withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
          stored <- openLayered net dir $ \db -> do
            insert db.db VersionKey v
            startChain db
            replicateM_ 3 (mine db [])
            -- in table files, as the data of a store mostly is, and not
            -- only in the log that RocksDB reads again at each open
            flush db.db Nothing
            forM_ (columnFamilies db.db) (flush db.db . Just)
            contents db
          storedVersion dir `shouldReturn` Just v
          openLayered net dir contents `shouldReturn` stored
    it "reads the version of a database whose log has merge records that a flushed family is past" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        -- as a store leaves its database when it stops: the merge records
        -- of the balances in the write-ahead log alone, and the default
        -- family flushed past them, so that RocksDB has to replay the log
        -- with the merge operators to open it (it stops at the first
        -- merge record without them, and refuses, since the default
        -- family is ahead: "SST file is ahead of WALs")
        written <- openLayered net dir $ \db -> do
          checkVersion (\_ -> return ()) db
          startChain db
          replicateM_ 2 (mine db [])
          flush db.db Nothing
          _ <- mine db []
          contents db
        was <- filesOf dir
        length [() | f <- map fst was, ".log" `isSuffixOf` f] `shouldSatisfy` (> 1)
        storedVersion dir `shouldReturn` Just currentVersion
        now <- filesOf dir
        withoutLog now `shouldBe` withoutLog was
        openLayered net dir contents `shouldReturn` written
    it "reads the version of a database with column families of an older layout, which the store cannot open" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        -- families that this layout has not, with a record in one, and an
        -- older version
        let old = [(n, def) | n <- ["mempool", "mempool-addr", "merge-operators"]]
        withDBCF dir def {createIfMissing = True, createMissingColumnFamilies = True} old $ \db -> do
          put db (encode VersionKey) (encode (24 :: Word32))
          forM_ (take 1 (columnFamilies db)) $ \cf -> putCF db cf "a key" "a value"
        was <- filesOf dir
        storedVersion dir `shouldReturn` Just 24
        -- the read changed no file of the data; RocksDB keeps its own log
        -- of what it did in LOG, which it starts again at each open
        now <- filesOf dir
        withoutLog now `shouldBe` withoutLog was
        withLayeredReader net 32 dir Nothing Nothing (\_ -> return ()) `shouldThrow` \e ->
          "mempool" `isInfixOf` ioeGetErrorString e
    it "reads the version of a v2.3.0 database with unflushed spender merge records in its WAL" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        -- Store 2.0 to 2.3 had a merge operator on CF spender. Flushing
        -- default after writing spender merge records creates an SST
        -- ahead of the WAL: without a merge operator on spender during
        -- read-only open, RocksDB fails WAL replay with Corruption.
        let families23 =
              [ ("spender", def {mergeOperator = Just historyOperator}),
                ("balance", def {mergeOperator = Just balanceOperator}),
                ("mempool", def),
                ("mempool-addr", def),
                ("merge-operators", def)
              ]
        withDBCF dir def {createIfMissing = True, createMissingColumnFamilies = True} families23 $ \db -> do
          put db (encode VersionKey) (encode (24 :: Word32))
          forM_ (take 1 (columnFamilies db)) $ \spenderCf -> do
            mergeCF db spenderCf "outpoint-group-1" "\x01\x00\x00\x00\x00"
            flush db Nothing
            mergeCF db spenderCf "outpoint-group-2" "\x01\x00\x00\x00\x01"
        was <- filesOf dir
        length [() | f <- map fst was, ".log" `isSuffixOf` f] `shouldSatisfy` (> 1)
        storedVersion dir `shouldReturn` Just 24
        now <- filesOf dir
        withoutLog now `shouldBe` withoutLog was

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
      forAll mode $
        \m -> decode (encode m) == Right m

    it "refuses a mode of block files with the tag 0" $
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

  it "cannot be opened by a store of an older layout, which adds back the families of the old mempool" $
    withSystemTempDirectory "haskoin-store-layout-" $ \dir -> do
      written <- openLayered net dir $ \db -> do
        checkVersion (\_ -> return ()) db
        startChain db
        contents db
      openOlderLayout dir `shouldThrow` \e -> mergeGuardFamily `isInfixOf` ioeGetErrorString e
      openLayered net dir contents `shouldReturn` written
  where
    older = [1, 18, 24, 30, currentVersion - 1]
    newer = [currentVersion + 1, currentVersion + 7, maxBound]
    withoutLog = filter (not . ("LOG" `isPrefixOf`) . fst)
    -- the column families of an older layout, with those of the old mempool
    openOlderLayout dir =
      withReader olderLayout (\_ -> return ()) net 32 dir Nothing Nothing $ \_ ->
        return ()
    olderLayout cached =
      columnFamilyConfig cached
        <> [("mempool", def), ("mempool-addr", def), ("merge-operators", def)]
        <> tokenFamilyConfig cached
    net = btcRegTest
    shared = SharedFilesMode "/srv/node/blocks" "/srv/node/blocks/index"
    modes = [shared, SharedFilesMode "/mnt/node/blocks" "/srv/node/blocks/index"]
    mode :: Gen BlockMode
    mode = SharedFilesMode <$> path <*> path
    path = listOf (oneof [elements "/abc é_-", arbitrary])
    contents db = forM (columnFamilies db.db) (dump db)

-- | The files of a folder, not under it, with their sizes and times of
-- change, by name.
filesOf :: FilePath -> IO [(FilePath, (Integer, UTCTime))]
filesOf dir = do
  names <- sort <$> listDirectory dir
  forM names $ \n -> do
    size <- getFileSize (dir </> n)
    time <- getModificationTime (dir </> n)
    return (n, (size, time))
