-- |
-- Module      : Haskoin.Store.Integration.Temp
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Temporary directories for the tests and the benchmark:
-- made for an action, and removed with all that is in them when it ends.
--
-- These are the functions of the same name of "System.IO.Temp", with one
-- difference: the directory is removed by the 'bracket' of
-- "Haskoin.Store.Exception", whose cleanup cannot be cut short. A test that
-- is stopped from outside while it removes its database, by a timeout or by
-- a second Ctrl-C, still removes all of it, where the others could leave
-- half of it behind. A database of a test is tens of megabytes, often in
-- memory ('withRamDir'), so what is left
-- behind matters.
module Haskoin.Store.Integration.Temp
  ( withSystemTempDirectory,
    withTempDirectory,
    withRamDir,
    withSocketDirectory,
  )
where

import Control.Exception (IOException, handle)
import Control.Monad (filterM)
import Haskoin.Store.Exception (bracket)
import System.Directory (doesDirectoryExist, getTemporaryDirectory, removeDirectoryRecursive)
import System.Environment (lookupEnv)
import System.IO.Temp (createTempDirectory, getCanonicalTemporaryDirectory)

-- | Run an action with a new directory under the temporary directory of
-- the system, and remove it afterwards, however the action ends. The name
-- of the directory starts with the text given.
withSystemTempDirectory :: String -> (FilePath -> IO a) -> IO a
withSystemTempDirectory template action = do
  tmp <- getCanonicalTemporaryDirectory
  withTempDirectory tmp template action

-- | 'withSystemTempDirectory' for a directory under the one given. A
-- failure to remove the directory is ignored: the result or the error of
-- the action is what matters to the caller.
withTempDirectory :: FilePath -> String -> (FilePath -> IO a) -> IO a
withTempDirectory parent template = bracket (createTempDirectory parent template) remove
  where
    remove = handle (\(_ :: IOException) -> return ()) . removeDirectoryRecursive

-- | A temporary directory in memory: under @/dev/shm@ if there is one, else
-- under @$XDG_RUNTIME_DIR@, else the usual temporary directory. The
-- databases of the integration tests are there, so that their writes cost
-- no disk.
withRamDir :: (FilePath -> IO a) -> IO a
withRamDir f = do
  shm <- doesDirectoryExist "/dev/shm"
  xdg <- lookupEnv "XDG_RUNTIME_DIR"
  tmp <- getTemporaryDirectory
  let base
        | shm = "/dev/shm"
        | Just x <- xdg = x
        | otherwise = tmp
  withTempDirectory base "haskoin-store-test" f

-- | A temporary directory whose path is short enough for the Unix sockets
-- below it: a socket path is at most 107 bytes, and the store's own sockets
-- add some sixty to the directory it is given. The temporary directory of
-- the system is used when its path is short, as on a workstation. On a CI
-- runner @TMPDIR@ can be a long path of the runner's own, so then the
-- directory is made under @$XDG_RUNTIME_DIR@ or else @/tmp@, whichever is
-- there and short. It is removed afterwards like any other.
withSocketDirectory :: String -> (FilePath -> IO a) -> IO a
withSocketDirectory template action = do
  tmp <- getCanonicalTemporaryDirectory
  xdg <- maybe [] pure <$> lookupEnv "XDG_RUNTIME_DIR"
  usable <- filterM usableBase (tmp : xdg <> ["/tmp"])
  case usable of
    base : _ -> withTempDirectory base template action
    [] -> ioError (userError "no temporary directory with a path short enough for Unix sockets")
  where
    usableBase base = (length base <= 30 &&) <$> doesDirectoryExist base
