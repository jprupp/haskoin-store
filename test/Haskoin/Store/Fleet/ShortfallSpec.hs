-- | Whether the pool of a fleet is short, as @\/health@ asks it of Redis when
-- the store has no fresh view of the pool.
module Haskoin.Store.Fleet.ShortfallSpec (spec) where

import Control.Exception (IOException, bracket, try)
import Database.Redis qualified as Redis
import Haskoin.Store.Fleet.CacheSpec (Bed (..), withBed)
import Haskoin.Store.Fleet.Member (Member (..), memberShortfall)
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Startup (redisConnectInfo)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Stream), bind, close, listen, socket)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec =
  describe "whether the pool is short" . aroundAll withRedis $
    it "is an error when Redis takes the question and never answers, and no wait without end" $ \r ->
      withBed r $ \bed -> withMute $ \mute ->
        -- a minute, to end a test that would hang
        timeout 60000000 (try (memberShortfall bed.a {redis = mute})) >>= \case
          Just (Left (_ :: IOException)) -> return ()
          Just (Right c) -> expectationFailure ("A mute Redis answered " <> show c)
          Nothing -> expectationFailure "The question waits for a mute Redis"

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
