-- |
-- Module      : Haskoin.Store.Node.Checked
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- In which instance of the node the store checked the places of its chain,
-- kept across its starts (@docs\/shared-files.md@).
--
-- = The problem
--
-- The database records where the node's files hold each block. While one
-- instance of the node runs, it only appends to its files, so a place that
-- was right stays right. A node that starts again may have written its
-- files anew, or write over blocks that it had not flushed. So each place
-- is checked once in each instance of the node, which costs a read of each
-- block; a store that starts again while its node runs on has nothing to
-- check.
--
-- = The file
--
-- The file @checked@, in the folder of the network, says which instance
-- that was, as a value of the type t'NodeRun', and of which database: its
-- name, and a block of its chain with its height. It is written only after
-- the files of the database hold that block and every place that the check
-- mended, also of a block that is still in memory
-- ('Haskoin.Store.Database.BlockIndex.settledPlaces'), so a crash of the
-- store leaves no old place that it vouches for. A database that lacks the
-- block at that height is another one, or an older copy, and its places are
-- checked.
--
-- The file is removed before a check begins, and written again after it. It
-- is only ever a reason to check less: a file that is missing or that
-- does not read is no error, and the places are checked.
module Haskoin.Store.Node.Checked
  ( Checked (..),
    checkedFile,
    readChecked,
    writeChecked,
    forgetChecked,
  )
where

import Control.Exception (bracket)
import Control.Monad (when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Text (Text)
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Node.Watch (NodeRun)
import System.Directory (doesFileExist, removeFile, renameFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Unistd (fileSynchronise)
import Text.Read (readMaybe)

-- | The places of the chain of a database were checked in an instance of
-- the node.
data Checked = Checked
  { -- | the name of the database
    -- ('Haskoin.Store.Database.BlockIndex.databaseName')
    database :: !Text,
    -- | a block of its chain that its files hold, and its height
    height :: !BlockHeight,
    hash :: !BlockHash,
    run :: !NodeRun
  }
  deriving (Eq, Show, Read)

-- | The file, in the folder of the network.
checkedFile :: FilePath -> FilePath
checkedFile folder = folder </> "checked"

-- | What the file in the folder of the network says: 'Nothing' if there is
-- none, or if it does not read.
readChecked :: FilePath -> IO (Maybe Checked)
readChecked folder =
  doesFileExist (checkedFile folder) >>= \case
    False -> return Nothing
    True -> readMaybe . B8.unpack <$> B.readFile (checkedFile folder)

-- | Write the file in the folder of the network, whole or not at all, and
-- sync it.
writeChecked :: FilePath -> Checked -> IO ()
writeChecked folder checked = do
  B.writeFile new (B8.pack (show checked))
  synced new
  renameFile new (checkedFile folder)
  synced folder
  where
    new = checkedFile folder <> ".new"

-- | Remove the file, if there is one. It does not come back after a power
-- loss: what follows makes it false.
forgetChecked :: FilePath -> IO ()
forgetChecked folder = do
  there <- doesFileExist (checkedFile folder)
  when there $ removeFile (checkedFile folder) >> synced folder

-- | Have the system write a file or a folder to the drive.
synced :: FilePath -> IO ()
synced path = bracket (openFd path ReadOnly defaultFileFlags) closeFd fileSynchronise
