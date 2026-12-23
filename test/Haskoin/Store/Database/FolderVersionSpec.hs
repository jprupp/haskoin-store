-- | What a start finds in the folder of the database
-- ("Haskoin.Store.Database.Version"), and the folder of the node's files
-- that it holds the start to ("Haskoin.Store.Database.BlockIndex").
module Haskoin.Store.Database.FolderVersionSpec (spec) where

import Control.Exception (displayException)
import Control.Monad (forM_)
import Data.ByteString qualified as B
import Data.List (isInfixOf)
import Data.Word (Word32)
import Haskoin (btcRegTest)
import Haskoin.Store.Database.BlockIndex (ModeChanged (..), getLeftForGood, setLeftForGood, settleBlockMode)
import Haskoin.Store.Database.Folder (FolderFailure (..))
import Haskoin.Store.Database.Types (BlockMode (..))
import Haskoin.Store.Database.Version
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Sediment (FoldFailure (..), OpenFailure (..))
import Sediment.Manifest (versionOf)
import Sediment.Manifest.Typed (formatName, formatVersion)
import Sediment.Names (manifestName)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "the version of the folder" $ do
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
          all
            (`isInfixOf` said)
            ["older", "--replace-old-database", "REPLACE_OLD_DATABASE", "full resync", "Nothing was changed"]
      forM_ newer $ \v -> do
        versionRefusal False v `shouldSatisfy` \said ->
          "newer" `isInfixOf` said && not ("--replace-old-database" `isInfixOf` said)
        versionRefusal True v `shouldSatisfy` \said ->
          all (`isInfixOf` said) ["newer", "--replace-old-database", "never one that a newer release wrote"]
  describe "folderRefusal" $ do
    it "refuses what only the operator can settle: it can never be opened as it is"
      $ forM_
        [ FolderNotOpened "d" (NoManifest ["a.arr"]),
          FolderNotOpened "d" (OtherVersion 9),
          FolderNotOpened "d" (BadManifest "why"),
          FolderNotOpened "d" (OtherKeep 100 50),
          FolderNotOpened "d" (OtherSchema "why"),
          OtherStoreVersion "d" "four",
          BrokenMended "why",
          FoldFailed (FileDamaged "why")
        ]
      $ \e -> folderRefusal e `shouldSatisfy` maybe False (isInfixOf "Nothing was changed")
    it "leaves to a restart what can pass by itself, or is not about the folder's contents"
      $ forM_
        [ FolderNotOpened "d" (LockHeld "l"),
          FolderNotOpened "d" (LockFailed "l" "why"),
          FolderNotOpened "d" (BadSchema "why"),
          FolderNotOpened "d" (BadFiles "why"),
          BrokenBlocks "why",
          FoldFailed (FoldFailure "why")
        ]
      $ \e -> folderRefusal e `shouldBe` Nothing
    it "calls a manifest of an older format an older database, and says a later release only of a newer one" $ do
      folderRefusal (FolderNotOpened "d" (OtherVersion (formatVersion - 1)))
        `shouldBe` Just (versionRefusal False (OlderFormat (formatVersion - 1)))
      folderRefusal (FolderNotOpened "d" (OtherVersion (formatVersion + 1)))
        `shouldSatisfy` maybe False (isInfixOf "a later release wrote it")
    it "calls a folder of unknown files a database to refuse or replace" $ do
      versionStep False (Just UnknownFolder) `shouldBe` RefuseDatabase UnknownFolder
      versionStep True (Just UnknownFolder) `shouldBe` ReplaceDatabase UnknownFolder
  describe "storedVersion" $ do
    it "finds a folder of files with no manifest, and one that is a file, to be unknown" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        createDirectory (dir </> "db")
        writeFile (dir </> "db" </> "writer.lock") ""
        storedVersion (dir </> "db") `shouldReturn` Just UnknownFolder
        settledData (dir </> "db") `shouldReturn` False
    it "throws a manifest that cannot be read, and a version that is no number" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        settledFolder (dir </> "db")
        stampTag (dir </> "db") "four"
        storedVersion (dir </> "db") `shouldThrow` \case
          OtherStoreVersion _ _ -> True
          _ -> False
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
    it "knows the format of the manifests that sediment writes, and one of an older format for an older database" $
      withSystemTempDirectory "haskoin-store-version-" $ \dir -> do
        settledFolder (dir </> "db")
        versionOf formatName <$> B.readFile (dir </> "db" </> manifestName) `shouldReturn` Just formatVersion
        stampFormat (dir </> "db") 2
        storedVersion (dir </> "db") `shouldReturn` Just (OlderFormat 2)
        stampFormat (dir </> "db") (formatVersion + 1)
        storedVersion (dir </> "db") `shouldThrow` \case
          FolderNotOpened _ (OtherVersion v) -> v == formatVersion + 1
          _ -> False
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
    older = RocksDatabase : OlderFormat 2 : map FolderVersion [0, 24, storeVersion - 1]
    newer = map FolderVersion [storeVersion + 1, maxBound :: Word32]
