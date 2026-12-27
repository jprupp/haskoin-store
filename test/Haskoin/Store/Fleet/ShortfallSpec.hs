-- | Whether the pool of a fleet is short, as @\/health@ asks it of Redis when
-- the store has no fresh view of the pool.
module Haskoin.Store.Fleet.ShortfallSpec (spec) where

import Control.Concurrent.Async (wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, bracket, try)
import Control.Monad (void)
import Data.List (nub)
import Data.Maybe (isJust)
import Data.Text qualified as T
import Database.Redis qualified as Redis
import Haskoin.Store.Coalesce (coalesced)
import Haskoin.Store.Fleet.CacheSpec (Bed (..), withBed)
import Haskoin.Store.Fleet.Member (Member (..), memberShortfall)
import Haskoin.Store.Fleet.Pool.Decide (Shortfall (..), generationOf)
import Haskoin.Store.Fleet.Pool.Decide qualified as Pool (Shortfall (..))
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
    describe "the generation of the pool" $ do
      it "is another one after a reorganisation, a restart or a loss of the data of Redis" $ \_ -> do
        let steps =
              [ filled,
                filled {reorganisations = Just 1},
                filled {Pool.restarts = Just 1},
                filled {reorganisations = Just 1, Pool.restarts = Just 1},
                filled {reorganisations = Just 11},
                filled {Pool.word = Just "store-a:2"}
              ]
            generations = map generationOf steps
        generations `shouldSatisfy` all isJust
        nub generations `shouldBe` generations
      it "stays when the keeper has made up for what was taken out" $ \_ ->
        generationOf filled {restored = Just 1, refilled = Just 1} `shouldBe` generationOf filled
      it "is 16 digits that do not tell the name of a store, and nothing for a pool never written" $ \_ -> do
        T.length <$> generationOf filled `shouldBe` Just 16
        generationOf filled `shouldSatisfy` maybe False (T.all (`elem` ("0123456789abcdef" :: String)))
        generationOf filled {Pool.word = Nothing} `shouldBe` Nothing
      it "is the same from two stores of a fleet" $ \r ->
        withBed r $ \bed -> do
          void . Redis.runRedis bed.conn $ Redis.set (bed.prefix <> "pool:epoch") "store-a:1"
          a <- generationOf <$> memberShortfall bed.a
          b <- generationOf <$> memberShortfall bed.b
          a `shouldBe` generationOf filled {restored = Nothing, refilled = Nothing}
          b `shouldBe` a

-- | The counts of a pool that a keeper filled, with no move and no restart.
filled :: Shortfall
filled =
  Shortfall
    { reorganisations = Nothing,
      restored = Nothing,
      restarts = Nothing,
      refilled = Just 0,
      word = Just "store-a:1"
    }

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
