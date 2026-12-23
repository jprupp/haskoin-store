{-# LANGUAGE LambdaCase #-}

-- |
-- Module      : Haskoin.Store.Check
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The command @--check-database@: read the files of the database and
-- compare each with the checksum that the manifest holds of it
-- ('Sediment.Verify.verify'). It starts nothing else, and it reads only, so
-- it is safe beside a running store.
--
-- It covers the files that are written once and never changed. It does not
-- see a file that was changed in place (the arrays, the slots and the undo
-- list), which have no checksum.
module Haskoin.Store.Check
  ( databasesOf,
    checkDatabase,
    reportOf,
    shownSize,
  )
where

import Control.Monad (filterM)
import Data.ByteString.Char8 qualified as C
import Data.List (sort)
import Data.Word (Word64)
import Numeric (showFFloat)
import Sediment.Checksum (checksumHex)
import Sediment.Verify (Damaged (..), Verified (..), VerifyFailure (..), verify)
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))

-- | The database folders to check: that of the network given, or, with
-- none, that of each network folder of the data directory that has one.
databasesOf :: FilePath -> Maybe String -> IO (Either String [FilePath])
databasesOf dir (Just name) = do
  let folder = dir </> name </> "db"
  found <- doesDirectoryExist folder
  pure $
    if found
      then Right [folder]
      else Left ("there is no database at " <> folder)
databasesOf dir Nothing = do
  present <- doesDirectoryExist dir
  if not present
    then pure (Left ("there is no data directory at " <> dir))
    else do
      names <- sort <$> listDirectory dir
      folders <- filterM doesDirectoryExist [dir </> n </> "db" | n <- names]
      pure $
        if null folders
          then Left ("there is no database in " <> dir <> ": give the network with --net, or the directory with --dir")
          else Right folders

-- | Check each database: the lines to print, and whether all are sound.
checkDatabase :: [FilePath] -> IO ([String], Bool)
checkDatabase folders = do
  reports <- mapM (\f -> reportOf f <$> verify f) folders
  pure (concatMap fst reports, all snd reports)

-- | What to say of one database: a line for each damaged file, then one
-- line for the result, and whether the database is sound.
reportOf :: FilePath -> Either VerifyFailure Verified -> ([String], Bool)
reportOf folder = \case
  Right v ->
    ( [ "Database "
          <> folder
          <> ": "
          <> show v.files
          <> " files, "
          <> shownSize v.bytes
          <> " checked, all sound."
      ],
      True
    )
  Left (CannotVerify why) ->
    (["Database " <> folder <> ": cannot be checked: " <> why], False)
  Left (DamagedFiles damaged) ->
    ( map damagedLine damaged
        <> [ "Database "
               <> folder
               <> ": "
               <> show (length damaged)
               <> (if length damaged == 1 then " damaged file" else " damaged files")
               <> ". It must be built again: stop the store, delete the folder "
               <> folder
               <> ", and start the store, which builds the database again from the node's files."
           ],
      False
    )
  where
    damagedLine d =
      "Damaged: "
        <> d.file
        <> " (the manifest says "
        <> C.unpack (checksumHex d.wanted)
        <> ", the file has "
        <> C.unpack (checksumHex d.found)
        <> ")"

-- | A size in bytes, as bytes, MB or GB (powers of 1000).
shownSize :: Word64 -> String
shownSize n
  | n < 1000 = show n <> " bytes"
  | n < 1000000 = fixed (1e3) <> " kB"
  | n < 1000000000 = fixed (1e6) <> " MB"
  | otherwise = fixed (1e9) <> " GB"
  where
    fixed :: Double -> String
    fixed unit = showFFloat (Just 1) (fromIntegral n / unit) ""
