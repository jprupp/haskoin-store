-- | Whether the pool of a fleet is short, as @\/health@ asks it of Redis when
-- the store has no fresh view of the pool.
module Haskoin.Store.Fleet.ShortfallSpec (spec) where

import Control.Concurrent.Async (wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, bracket, try)
import Control.Monad (void)
import Database.Redis qualified as Redis
import Haskoin.Store.Coalesce (coalesced)
import Haskoin.Store.Fleet.CacheSpec (Bed (..), withBed)
import Haskoin.Store.Fleet.Member (Member (..), memberShortfall)
import Haskoin.Store.Fleet.Pool.Decide (Shortfall)
import Haskoin.Store.Fleet.Redis (fleetShortfall)
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Startup (redisConnectInfo)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Stream), bind, close, listen, socket)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec =
  describe "whether the pool is short" . aroundAll withRedis $ do
    it "is an error when Redis takes the question and never answers, and the next question is asked" $ \r ->
      withBed r $ \bed -> withMute $ \mute -> do
        unanswered (memberShortfall bed.a {redis = mute})
        void (memberShortfall bed.a)
    it "is an error for a caller that waits for the end of a question asked before its own" $ \r ->
      withBed r $ \bed -> do
        asked <- newEmptyMVar
        answer <- newEmptyMVar
        withAsync (coalesced bed.a.asking (putMVar asked () >> takeMVar answer)) $ \earlier -> do
          takeMVar asked
          -- the earlier question ends only after this caller has given up
          unanswered (memberShortfall bed.a)
          short <- fleetShortfall bed.a.redis bed.a.keys
          putMVar answer short
          wait earlier `shouldReturn` short

-- | The question ends with an error, and does not wait without end.
unanswered :: IO Shortfall -> Expectation
unanswered ask =
  -- a minute, to end a test that would hang
  timeout 60000000 (try ask) >>= \case
    Just (Left (_ :: IOException)) -> return ()
    Just (Right c) -> expectationFailure ("It was answered: " <> show c)
    Nothing -> expectationFailure "The question waits without end"

-- | A connection to a socket that takes every connection, reads nothing
-- and never answers.
withMute :: (Redis.Connection -> IO a) -> IO a
withMute go =
  withSystemTempDirectory "haskoin-store-mute-" $ \dir ->
    bracket (socket AF_UNIX Stream 0) close $ \s -> do
      let path = dir </> "redis"
      bind s (SockAddrUnix path)
      listen s 8
      Redis.connect (either error id (redisConnectInfo ("unix:" <> path))) >>= go
