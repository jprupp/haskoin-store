-- | What a start finds in the folder of the database
-- ("Haskoin.Store.Database.Version"), and the folder of the node's files
-- that it holds the start to ("Haskoin.Store.Database.BlockIndex").
module Haskoin.Store.Database.FolderVersionSpec (spec) where

import Control.Exception (displayException)
import Control.Monad (forM_)
import Data.List (isInfixOf)
import Data.Word (Word32)
import Haskoin (btcRegTest)
import Haskoin.Store.Database.BlockIndex (ModeChanged (..), getLeftForGood, setLeftForGood, settleBlockMode)
import Haskoin.Store.Database.Folder (FolderFailure (..))
import Haskoin.Store.Database.Types (BlockMode (..))
import Haskoin.Store.Database.Version
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "Haskoin.Store.Database.Version" $ do
  describe "versionStep" $ do
    it "keeps no database, one with no version yet and one of the current version, setting or not" $
      forM_ [False, True] $ \replaceOld -> do
        versionStep replaceOld Nothing `shouldBe` KeepDatabase
        versionStep replaceOld (Just (FolderVersion storeVersion)) `shouldBe` KeepDatabase
    it "replaces an older database, RocksDB's too, with --replace-old-database, and refuses it without" $
      forM_ older $ \v -> do
        versionStep True (Just v) `shouldBe` ReplaceDatabase v
        versionStep False (Just v) `shouldBe` RefuseDatabase v
    it "refuses a database of a newer version, setting or not" $
      forM_ [(r, v) | r <- [False, True], v <- newer] $ \(replaceOld, v) ->
        versionStep replaceOld (Just v) `shouldBe` RefuseDatabase v
    it "says what to do: the setting for an older database, and that it never deletes a newer one" $ do
      forM_ older $ \v ->
        versionRefusal False v `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["older", "--replace-old-database", "REPLACE_OLD_DATABASE", "full resync", "Nothing was changed"]
      forM_ newer $ \v -> do
        versionRefusal False v `shouldSatisfy` \said ->
          "newer" `isInfixOf` said && not ("--replace-old-database" `isInfixOf` said)
        versionRefusal True v `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["newer", "--replace-old-database", "never one that a newer release wrote"]
  describe "storedVersion" $ do
    it "finds none, and no data, where there is no database, an empty folder, or one with no block" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        let none = do
              storedVersion (dir </> "db") `shouldReturn` Nothing
              settledData (dir </> "db") `shouldReturn` False
        none
        createDirectory (dir </> "db")
        none
        openLayered btcRegTest (dir </> "db") (\_ -> return ())
        none
    it "finds none, and no data, in a folder whose blocks were never folded: they went with the process" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        openLayered btcRegTest (dir </> "db") startChain
        storedVersion (dir </> "db") `shouldReturn` Nothing
        settledData (dir </> "db") `shouldReturn` False
    it "reads the version of a folder that a fold wrote" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        settledFolder (dir </> "db")
        storedVersion (dir </> "db") `shouldReturn` Just (FolderVersion storeVersion)
        settledData (dir </> "db") `shouldReturn` True
        forM_ [storeVersion - 1, storeVersion + 1] $ \v -> do
          stampVersion (dir </> "db") v
          storedVersion (dir </> "db") `shouldReturn` Just (FolderVersion v)
    it "is asked again when the folder is opened, which refuses another" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        settledFolder (dir </> "db")
        stampVersion (dir </> "db") (storeVersion + 1)
        openSettling btcRegTest (dir </> "db") (\_ -> return ()) `shouldThrow` \case
          OtherStoreVersion _ _ -> True
          _ -> False
    it "knows a RocksDB database by its files, without opening it" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        rocksFolder (dir </> "db")
        storedVersion (dir </> "db") `shouldReturn` Just RocksDatabase
        settledData (dir </> "db") `shouldReturn` False
  describe "the folder of the node's files" $
    it "is recorded at the first start, carried through a restart, and a start on another is refused" $
      withSystemTempDirectory "haskoin-store-mode-" $ \dir -> do
        let mode = SharedFilesMode "/home/a user/blocks" "/home/a user/blocks/index"
            other = SharedFilesMode "/elsewhere/blocks" "/elsewhere/blocks/index"
            opened = openSettling btcRegTest (dir </> "db")
            refused = \(e :: ModeChanged) -> e.recorded == mode && e.wanted == other
        opened $ \db -> do
          settleBlockMode (const (return ())) db mode
          -- held to at once, before any block carries it
          settleBlockMode (const (return ())) db other `shouldThrow` refused
          setLeftForGood db 7
          startChain db
          mapM_ (\_ -> mine db []) [1 .. 3 :: Int]
          foldAll db
        opened $ \db -> do
          settleBlockMode (const (fail "nothing to say")) db mode
          settleBlockMode (const (return ())) db other `shouldThrow` refused
          getLeftForGood db `shouldReturn` Just 7
        displayException ModeChanged {recorded = mode, wanted = other}
          `shouldSatisfy` \said -> all (`isInfixOf` said) ["/home/a user/blocks", "/elsewhere/blocks"]
  where
    older = RocksDatabase : map FolderVersion [0, 24, storeVersion - 1]
    newer = map FolderVersion [storeVersion + 1, maxBound :: Word32]
