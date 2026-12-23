-- |
-- Module      : Haskoin.Store.StartupSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the store refuses of a Redis at its start, by the text of its
-- @INFO memory@ ('Haskoin.Store.Startup.evictionProblem'), how it reads
-- and shows the URL of a Redis ('Haskoin.Store.Startup.redisConnectInfo',
-- 'Haskoin.Store.Startup.shownRedisUrl'), and that SIGTERM stops the
-- program as an interrupt does ('Haskoin.Store.Startup.stopOnTerminate').
module Haskoin.Store.StartupSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (AsyncException (UserInterrupt), bracket, throwIO, try)
import Control.Monad (forM_)
import Data.ByteString.Char8 qualified as C
import Data.Either (isLeft)
import Data.Text qualified as T
import Database.Redis qualified as R
import Haskoin.Store.Database.Folder (FolderFailure (..))
import Haskoin.Store.Prepare (DatabaseRefused (..))
import Haskoin.Store.Services (inProcessOfItsOwn)
import Haskoin.Store.Startup
  ( StartupError (..),
    evictionProblem,
    explainDatabase,
    redisConnectInfo,
    shownRedisUrl,
    stopOnTerminate,
  )
import Sediment (OpenFailure (..))
import System.IO.Error (doesNotExistErrorType, ioeSetErrorString, mkIOError, permissionErrorType)
import System.Posix.Signals (installHandler, raiseSignal, sigTERM)
import Test.Hspec

spec :: Spec
spec = do
  evictionSpec
  urlSpec
  describe "explainDatabase" $ do
    let opening failure = explainDatabase "d" (\_ -> throwIO failure) (\() -> pure ())
    it "stops with DatabaseRefused (exit 78) for a database that it can never open"
      $ forM_
        [FolderNotOpened "d" (OtherVersion 9), FolderNotOpened "d" (BadManifest "why"), OtherStoreVersion "d" "four"]
      $ \failure -> opening failure `shouldThrow` \(DatabaseRefused why) -> "Nothing was changed" `T.isInfixOf` why
    it "stops with StartupError (exit 1) for what can pass by itself"
      $ forM_
        [ FolderNotOpened "d" (LockHeld "l"),
          FolderNotOpened "d" (LockFailed "l" "why"),
          FolderNotOpened "d" (BadFiles "why")
        ]
      $ \failure -> opening failure `shouldThrow` \(StartupError _) -> True
    it "names the file that the system's error is about, which may not be in the database's folder" $ do
      let missing = "/srv/store/a-file"
          failed why = mkIOError why "openFile" Nothing (Just missing)
      opening (failed doesNotExistErrorType)
        `shouldThrow` (== StartupError "Cannot open the database in d: /srv/store/a-file: does not exist.")
      -- as the system makes it: the advice goes by the description
      opening (ioeSetErrorString (failed permissionErrorType) "Permission denied")
        `shouldThrow` ( ==
                          StartupError
                            "Cannot open the database in d: /srv/store/a-file: permission denied. \
                            \Run haskoin-store as the user that owns the directory, or set --dir to another one."
                      )
      opening (mkIOError doesNotExistErrorType "openFile" Nothing Nothing)
        `shouldThrow` (== StartupError "Cannot open the database in d: does not exist.")
  describe "SIGTERM" $
    -- a process of its own: the signal is the process's, and the handler
    -- that was there comes back whatever happens. Nothing is waited for:
    -- the exception ends the delay, whose length only bounds a failure
    inProcessOfItsOwn [] "stops the program as an interrupt does, in the thread that asked for it" $ do
      let terminated = raiseSignal sigTERM >> threadDelay 30000000
      stopped <- try (bracket stopOnTerminate (\old -> installHandler sigTERM old Nothing) (const terminated))
      stopped `shouldBe` Left UserInterrupt

evictionSpec :: Spec
evictionSpec =
  describe "The eviction policy of a Redis" $ do
    it "is taken with a volatile- policy and a maxmemory above 0, whichever the policy" $
      mapM_
        (\p -> evictionProblem (info "128000000" p) `shouldBe` Right ())
        ["volatile-lru", "volatile-lfu", "volatile-random", "volatile-ttl", "volatile-later"]
    it "is refused with an allkeys- policy, with maxmemory set or not, and the refusal names the policy" $
      mapM_
        (refusedWith id)
        [(m, p) | m <- ["0", "128000000"], p <- ["allkeys-lru", "allkeys-lfu", "allkeys-random", "allkeys-later"]]
    it "is refused with noeviction, which would never evict an entry of the cache, and names it" $
      mapM_ (refusedWith id) [(m, "noeviction") | m <- ["0", "128000000"]]
    it "is refused with a volatile- policy and no maxmemory: 0, a text that is no number, or none said" $ do
      mapM_ (refusedWith (const "maxmemory")) [("0", "volatile-lru"), ("lots", "volatile-lru"), ("", "volatile-lfu")]
      evictionProblem "# Memory\r\nmaxmemory_policy:volatile-lru\r\n" `shouldSatisfy` isLeft
    it "is refused with a policy that it does not know, and names it" $
      refusedWith id ("128000000", "sometimes")
    it "is refused when the text does not say the policy" $ do
      evictionProblem "# Memory\r\nused_memory:1000\r\n" `shouldSatisfy` isLeft
      evictionProblem "# Memory\r\nmaxmemory:128000000\r\n" `shouldSatisfy` isLeft
    it "reads maxmemory by its exact name, not maxmemory_human nor maxmemory_policy" $
      evictionProblem "maxmemory_human:128.00M\r\nmaxmemory_policy:volatile-lru\r\n" `shouldSatisfy` isLeft
    it "tells the two lines to set, and how, in each refusal" $
      mapM_
        ( \(m, p) -> case evictionProblem (info m p) of
            Left why -> do
              T.unpack why `shouldContain` "maxmemory-policy volatile-lru"
              T.unpack why `shouldContain` "CONFIG SET"
              T.unpack why `shouldContain` "managed service"
            Right () -> expectationFailure ("Taken: " <> C.unpack p <> " with maxmemory " <> C.unpack m)
        )
        [("0", "volatile-lru"), ("128000000", "noeviction"), ("128000000", "allkeys-lru")]
  where
    refusedWith what (m, p) = case evictionProblem (info m p) of
      Left why -> T.unpack why `shouldContain` what (C.unpack p)
      Right () -> expectationFailure ("Taken: " <> C.unpack p <> " with maxmemory " <> C.unpack m)
    -- the text of INFO memory, with its lines ended as Redis ends them
    info m p =
      C.intercalate "\r\n" ["# Memory", "used_memory:1000", "maxmemory:" <> m, "maxmemory_policy:" <> p, ""]

urlSpec :: Spec
urlSpec =
  describe "The URL of a Redis" $ do
    it "takes a password with no user as the default user's, which hedis would send as user \"\"" $ do
      -- AUTH "" PASSWORD is a wrong password to Valkey (docs/fleet.md)
      let info = either error id (redisConnectInfo "redis://:secret@valkey.example:6380/2")
      (info.connectAuth, info.connectUsername, info.connectDatabase) `shouldBe` (Just "secret", Nothing, 2)
      info.connectAddr `shouldBe` R.ConnectAddrHostPort "valkey.example" 6380
    it "keeps a user that the URL names" $ do
      let info = either error id (redisConnectInfo "redis://store:secret@valkey.example:6379")
      (info.connectAuth, info.connectUsername) `shouldBe` (Just "secret", Just "store")
    it "decodes the percent escapes of a password and a user, and refuses a broken escape" $ do
      let info = either error id (redisConnectInfo "redis://st%3Aore:p%40ss%2Fw%3Ard%25%20x@valkey.example:6379")
      (info.connectAuth, info.connectUsername) `shouldBe` (Just "p@ss/w:rd% x", Just "st:ore")
      let plain = either error id (redisConnectInfo "redis://:abc-._~@valkey.example:6379")
      plain.connectAuth `shouldBe` Just "abc-._~"
      redisConnectInfo "redis://:pw%4@valkey.example:6379" `shouldSatisfy` isLeft
      redisConnectInfo "redis://:pw%zz@valkey.example:6379" `shouldSatisfy` isLeft
    it "takes the password and the user of a URL of a Unix socket" $ do
      let only = either error id (redisConnectInfo "unix://:sock-made-up-pw@/run/valkey/valkey.sock")
      (only.connectAddr, only.connectAuth, only.connectUsername)
        `shouldBe` (R.ConnectAddrUnixSocket "/run/valkey/valkey.sock", Just "sock-made-up-pw", Nothing)
      let named = either error id (redisConnectInfo "unix://store:sock-made-up-pw@/run/valkey/valkey.sock")
      (named.connectAddr, named.connectAuth, named.connectUsername)
        `shouldBe` (R.ConnectAddrUnixSocket "/run/valkey/valkey.sock", Just "sock-made-up-pw", Just "store")
    it "shows no password in a message" $ do
      shownRedisUrl "redis://:secret@10.0.0.1:6379/1" `shouldBe` "redis://:***@10.0.0.1:6379/1"
      shownRedisUrl "redis://store:secret@10.0.0.1:6379" `shouldBe` "redis://store:***@10.0.0.1:6379"
      shownRedisUrl "redis://secret@10.0.0.1:6379" `shouldBe` "redis://***@10.0.0.1:6379"
      shownRedisUrl "redis://10.0.0.1:6379/1" `shouldBe` "redis://10.0.0.1:6379/1"
      shownRedisUrl "unix:/run/valkey/valkey.sock" `shouldBe` "unix:/run/valkey/valkey.sock"
