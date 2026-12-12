-- |
-- Module      : Haskoin.Store.Integration.Secret
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The passwords of the services of the tests. A service that listens on a
-- port of the loopback interface (the RPC of a node) or on a socket that
-- other users can reach is open to every user of the machine, so every
-- service that a test starts is given a password of its own, made at random
-- when the test starts it, and never written in a log or in the output of a
-- test.
module Haskoin.Store.Integration.Secret
  ( newPassword,
  )
where

import Data.ByteString qualified as B
import Data.Text qualified as T
import Haskoin (encodeHex)
import System.IO (IOMode (ReadMode), withBinaryFile)

-- | A new password: 32 hexadecimal digits from the randomness of the
-- system.
newPassword :: IO String
newPassword = withBinaryFile "/dev/urandom" ReadMode $ \h ->
  T.unpack . encodeHex <$> B.hGet h 16
