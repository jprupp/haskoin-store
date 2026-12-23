-- |
-- Module      : Haskoin.Store.CheckSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What @--check-database@ finds and says ("Haskoin.Store.Check"): the
-- database folders it checks, the lines it prints for a sound, a damaged
-- and an unreadable database, and the sizes it shows. The check of the
-- files is the library's ('Sediment.Verify').
module Haskoin.Store.CheckSpec (spec) where

import Data.List (isInfixOf, isPrefixOf)
import Haskoin.Store.Check (databasesOf, reportOf, shownSize)
import Haskoin.Store.CommandLineSpec (programPath)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Sediment.Checksum (Checksum (..))
import Sediment.Verify (Damaged (..), Verified (..), VerifyFailure (..))
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Process (proc, readCreateProcessWithExitCode)
import Test.Hspec

spec :: Spec
spec = do
  describe "The report of a database" $ do
    it "is one line, and sound, when no file is damaged" $
      reportOf "/d/btc/db" (Right (Verified {files = 12, bytes = 3500000000}))
        `shouldBe` (["Database /d/btc/db: 12 files, 3.5 GB checked, all sound."], True)
    it "has a line for each damaged file, then the result and how to build again" $ do
      let damaged =
            [ Damaged {file = "/d/btc/db/a.idx", wanted = Checksum 1, found = Checksum 255},
              Damaged {file = "/d/btc/db/b.run", wanted = Checksum 2, found = Checksum 3}
            ]
          (output, sound) = reportOf "/d/btc/db" (Left (DamagedFiles damaged))
      sound `shouldBe` False
      length output `shouldBe` 3
      take 2 output
        `shouldBe` [ "Damaged: /d/btc/db/a.idx (the manifest says 0000000000000001, the file has 00000000000000ff)",
                     "Damaged: /d/btc/db/b.run (the manifest says 0000000000000002, the file has 0000000000000003)"
                   ]
      last output `shouldSatisfy` ("Database /d/btc/db: 2 damaged files. It must be built again: " `isPrefixOf`)
      last output `shouldSatisfy` ("delete the folder /d/btc/db" `isInfixOf`)
    it "says that it could not check, and does not say to build again, when it cannot read" $
      reportOf "/d/btc/db" (Left (CannotVerify "no manifest"))
        `shouldBe` (["Database /d/btc/db: cannot be checked: no manifest"], False)
  describe "The size shown" $
    it "is in bytes, kB, MB or GB, at each edge" $
      map shownSize [0, 999, 1000, 999999, 1000000, 999999999, 1000000000, 220000000000]
        `shouldBe` ["0 bytes", "999 bytes", "1.0 kB", "1000.0 kB", "1.0 MB", "1000.0 MB", "1.0 GB", "220.0 GB"]
  describe "The folders to check" $ do
    it "is the folder of the network given, if it has a database" $
      withSystemTempDirectory "haskoin-store-check-" $ \dir -> do
        createDirectoryIfMissing True (dir </> "btc" </> "db")
        databasesOf dir (Just "btc") `shouldReturn` Right [dir </> "btc" </> "db"]
        databasesOf dir (Just "bch") `shouldReturn` Left ("there is no database at " <> dir </> "bch" </> "db")
    it "is, without a network, the database of each network folder that has one" $
      withSystemTempDirectory "haskoin-store-check-" $ \dir -> do
        createDirectoryIfMissing True (dir </> "btc" </> "db")
        createDirectoryIfMissing True (dir </> "bch" </> "db")
        createDirectoryIfMissing True (dir </> "other")
        databasesOf dir Nothing `shouldReturn` Right [dir </> "bch" </> "db", dir </> "btc" </> "db"]
    it "is none, with a reason, when the directory holds no database" $
      withSystemTempDirectory "haskoin-store-check-" $ \dir ->
        databasesOf dir Nothing >>= (`shouldSatisfy` either ("there is no database in" `isPrefixOf`) (const False))
  describe "The option of the program" $ do
    it "stops with status 1 and says so when there is no database, and needs no node or Redis" $
      withProgram $ \program ->
        withSystemTempDirectory "haskoin-store-check-" $ \dir -> do
          (code, _, err) <- readCreateProcessWithExitCode (proc program ["--check-database", "--dir", dir]) ""
          code `shouldBe` ExitFailure 1
          err `shouldSatisfy` ("there is no database in " `isInfixOf`)
    it "is in the help" $
      withProgram $ \program -> do
        (code, out, _) <- readCreateProcessWithExitCode (proc program ["--help"]) ""
        code `shouldBe` ExitSuccess
        unwords (words out) `shouldSatisfy` ("--check-database" `isInfixOf`)
  where
    withProgram action = do
      program <- programPath
      built <- doesFileExist program
      if built then action program else expectationFailure ("The program is not built at " <> program)
