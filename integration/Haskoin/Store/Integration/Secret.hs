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
--
-- Nor is it written on a command line, which every user of the machine can
-- read (@ps@, @\/proc\/PID\/cmdline@): a node and a Valkey read it from a
-- file of their configuration (the type t'Secret'), open to the user of the tests
-- alone (mode 0600), in a folder of its own (mode 0700). A plain process
-- reads the file where it is, and a container through a mount of it.
module Haskoin.Store.Integration.Secret
  ( Secret (..),
    withSecret,
    newPassword,
  )
where

import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.Serialize (encode)
import Data.Text qualified as T
import Haskoin (encodeHex, hmac256)
import Haskoin.Store.Exception (finally)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), hClose, hPutStr, withBinaryFile)
import System.Posix.Files (setFileMode)
import System.Posix.IO (OpenFileFlags (..), OpenMode (WriteOnly), defaultFileFlags, fdToHandle, openFd)

-- | A password, and the files of configuration that give it to a node and
-- to a Valkey, for as long as 'withSecret' runs.
data Secret = Secret
  { -- | the password itself, for the clients of the tests
    password :: !String,
    -- | a @bitcoin.conf@ of the RPC users of a node: @test@, as which the
    -- tests call it, with the password, and @store@ and @narrow@, with the
    -- password as a salt and its HMAC-SHA256 (@rpcauth@, as
    -- @share\/rpcauth\/rpcauth.py@ of Bitcoin Core makes it), whose
    -- methods @Haskoin.Store.Integration.Node.storeAccess@ lists. Every
    -- line is one of the top section, which a regtest node reads.
    nodeConf :: !FilePath,
    -- | a @valkey.conf@ with the password (@requirepass@)
    valkeyConf :: !FilePath
  }

-- | A new password and its files, removed when the action ends.
withSecret :: (Secret -> IO a) -> IO a
withSecret act = do
  secret <- newPassword
  withSystemTempDirectory "secret" $ \dir -> do
    let node = dir </> "node.conf"
        valkey = dir </> "valkey.conf"
        auth = salt <> "$" <> T.unpack (encodeHex (encode (hmac256 (C8.pack salt) (C8.pack secret))))
    private node $
      unlines
        [ "rpcuser=test",
          "rpcpassword=" <> secret,
          "rpcauth=store:" <> auth,
          "rpcauth=narrow:" <> auth
        ]
    private valkey ("requirepass " <> secret <> "\n")
    act Secret {password = secret, nodeConf = node, valkeyConf = valkey}
  where
    -- the salt need not be secret
    salt = "5ce1e5a1c0ffee5a1d0ddba11ca5cade"

-- | Write a file that only the user of the tests may read, made so from
-- its creation.
private :: FilePath -> String -> IO ()
private path text = do
  fd <- openFd path WriteOnly defaultFileFlags {creat = Just 0o600, trunc = True}
  h <- fdToHandle fd
  (setFileMode path 0o600 >> hPutStr h text) `finally` hClose h

-- | A new password: 32 hexadecimal digits from the randomness of the
-- system.
newPassword :: IO String
newPassword = withBinaryFile "/dev/urandom" ReadMode $ \h ->
  T.unpack . encodeHex <$> B.hGet h 16
