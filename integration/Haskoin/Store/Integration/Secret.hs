-- |
-- Module      : Haskoin.Store.Integration.Secret
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The passwords of the services of the tests. The RPC of a node is on a port
-- of the loopback interface, open to every user of the machine, so every
-- service that a test starts is given a password of its own, made at random
-- when the test starts it, and never written in a log or in the output of a
-- test.
--
-- Nor is it written on a command line, which every user of the machine can
-- read (@ps@, @\/proc\/PID\/cmdline@): a node and a Valkey read it from a
-- file of their configuration, in the folder of their workspace, that only
-- the user of the tests may read ('writePrivate').
module Haskoin.Store.Integration.Secret
  ( newPassword,
    writePrivate,
  )
where

import Data.ByteString qualified as B
import Data.Text qualified as T
import Haskoin (encodeHex)
import Haskoin.Store.Exception (finally)
import System.IO (IOMode (ReadMode), hClose, hPutStr, withBinaryFile)
import System.Posix.Files (setFileMode)
import System.Posix.IO (OpenFileFlags (..), OpenMode (WriteOnly), defaultFileFlags, fdToHandle, openFd)

-- | Write a file that only the user of the tests may read (mode 0600), made
-- so from its creation.
writePrivate :: FilePath -> String -> IO ()
writePrivate path text = do
  fd <- openFd path WriteOnly defaultFileFlags {creat = Just 0o600, trunc = True}
  h <- fdToHandle fd
  (setFileMode path 0o600 >> hPutStr h text) `finally` hClose h

-- | A new password: 32 hexadecimal digits from the randomness of the
-- system.
newPassword :: IO String
newPassword = withBinaryFile "/dev/urandom" ReadMode $ \h ->
  T.unpack . encodeHex <$> B.hGet h 16
