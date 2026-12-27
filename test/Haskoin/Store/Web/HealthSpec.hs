{-# LANGUAGE RecordWildCards #-}

-- | The answer of @\/health@ is kept while all that it is made of stays the
-- same ("Haskoin.Store.Web.Health"), so an input that the store forgot to
-- compare would leave a report that is false for as long as it does not
-- change. Here each of them changes alone, and the next answer is the one
-- that a store with nothing kept gives, and another than before. The clock
-- stands still but where it is what changes.
module Haskoin.Store.Web.HealthSpec (spec) where

import Control.Concurrent.STM
import Control.Monad (void)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as L
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Word (Word32)
import Database.Redis qualified as Redis
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin (BlockHeader (..), Net (..))
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Codec (encodeSmall)
import Haskoin.Store.Data (NodeHealth (..), PriceHealth (..), PriceService (..))
import Haskoin.Store.Data qualified as Node (NodeHealth (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.CacheSpec (Bed (..), mineBlock, withBed)
import Haskoin.Store.Fleet.Member (Member (..))
import Haskoin.Store.Fleet.Pool.Decide (Shortfall (..))
import Haskoin.Store.Fleet.Pool.Decide qualified as Pool (Shortfall (..))
import Haskoin.Store.Fleet.Pool.Types (Tenure (..))
import Haskoin.Store.Fleet.PoolView (PoolView (..), Viewing (..), noView)
import Haskoin.Store.Fleet.Redis (FleetKeys)
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.Histories (revert)
import Haskoin.Store.IntegrationSpec (webConfig, withTestLog)
import Haskoin.Store.Manager (Store (..))
import Haskoin.Store.NodeHealth (HealthReads (..), MirrorHealth (..))
import Haskoin.Store.NodeHealth qualified as Mirror (MirrorHealth (..))
import Haskoin.Store.Web.Config (Feeds (..), OwnBest (..))
import Haskoin.Store.Web.Config qualified as Own (OwnBest (..))
import Haskoin.Store.Web.Events (newEventLog)
import Haskoin.Store.Web.Health (healthAnswer, newHealthKept)
import NQE (withPublisher)
import Network.HTTP.Types (ResponseHeaders, Status)
import System.Mem.StableName (makeStableName)
import Test.Hspec hiding (after, before, pending)
import Warpy.Response (Outgoing (..), bodyBytes)

spec :: Spec
spec = sequential . aroundAll withRedis $ do
  describe "the kept answer of /health" $ do
    it "is given again, as it is, while nothing of it changes" $ withStand $ \s -> do
      first <- s.kept noon
      again <- s.kept noon
      same <- (==) <$> makeStableName first <*> makeStableName again
      same `shouldBe` True
    it "is of the second of the request" $ withStand $ \s -> do
      before <- s.kept noon
      after <- s.kept (noon + 1)
      s.fresh (noon + 1) >>= (shown after `shouldBe`) . shown
      shown after `shouldNotBe` shown before
    it "follows the store's own best block, up, down, and to another of the same height" $ withStand $ \s -> do
      changes s "a block imported" (mineBlock s.bed [])
      height <- s.ownHeight
      changes s "the block taken back" (revert s.bed.db)
      s.ownHeight `shouldReturn` height - 1
      changes s "another block imported" (mineBlock s.bed [])
      s.ownHeight `shouldReturn` height
      one <- s.best
      -- the same height and time, and so the same answer, of another block
      revert s.bed.db
      mineBlock s.bed []
      s.kept noon >>= \a -> s.fresh noon >>= (shown a `shouldBe`) . shown
      other <- s.best
      other.step `shouldNotBe` one.step
      (fmap encodeSmall <$> Q.getBestBlock s.bed.db) `shouldReturn` Just other.step
    it "reads the best block from the database only when the newest step is another" $ withStand $ \s -> do
      void (s.kept noon)
      real <- s.best
      -- a height that the database would not give
      writeIORef s.feeds.best (Just real {Own.height = 77})
      void (s.kept (noon + 1))
      s.ownHeight `shouldReturn` 77
      mineBlock s.bed []
      void (s.kept (noon + 1))
      s.ownHeight `shouldReturn` real.height + 1
    it "follows the node, the follower and the mirror" $ withStand $ \s -> do
      let node name f = changes s name (atomically (modifyTVar' s.node f))
          mirror name f = changes s name (atomically (modifyTVar' s.mirror f))
      node "the RPC of the node" (\n -> n {rpc = False})
      node "its messages" (\n -> n {zmq = False})
      node "its download" (\n -> n {Node.synced = False})
      node "the first check" (\n -> n {checking = Just (1, 2)})
      node "a stop of the follower" (\n -> n {stop = Just "a reason"})
      node "a reorganisation" (\n -> n {Node.reorganising = True})
      changes s "the height of a walk" (atomically (writeTVar s.walked (Just 50)))
      changes s "the transactions waited for" (atomically (writeTVar s.pending 3))
      mirror "a gap" (\m -> m {dirty = True})
      mirror "transactions known" (\m -> m {known = 1})
      mirror "transactions held" (\m -> m {held = 1})
      mirror "a mirror out of sync" (\m -> m {Mirror.synced = False})
      mirror "a mirror not primed" (\m -> m {primed = False})
      mirror "a pool that fills" (\m -> m {refilling = True})
    it "follows the best block that the node says, and when it was heard" $ withStand $ \s -> do
      let says name height time seen =
            changes s name . atomically . writeTVar s.nodeSays $
              Just
                ( ChainHeader {header = s.bed.net.genesisHeader {timestamp = fromIntegral (noon + time)}, height},
                  noon + seen
                )
      says "the first block heard" 5 (-100) (-10)
      says "its height" 6 (-100) (-10)
      says "its time" 6 (-90) (-10)
      says "when it was heard" 6 (-90) (-95)
    it "follows the newest transaction and the prices" $ withStand $ \s -> do
      let prices name p = changes s name (atomically (writeTVar s.prices p))
      changes s "a transaction" (atomically (writeTVar s.feeds.newestTx (Just (noon - 5))))
      changes s "a newer one" (atomically (writeTVar s.feeds.newestTx (Just (noon - 4))))
      prices "the ticker" PriceHealth {ticker = PriceUp (noon - 10), history = PriceNotAsked}
      prices "the history" PriceHealth {ticker = PriceUp (noon - 10), history = PriceDown Nothing}
    it "follows the turns of the store in its fleet" $ withStand $ \s -> do
      let standing name = changes s name . atomically . writeTVar s.bed.a.standing
      let keeping name = changes s name . atomically . writeTVar s.bed.a.keeping
      keeping "the keeping lost" Nothing
      keeping "the keeping taken" (Just (Tenure "t"))
      standing "a conflict" (Just (F.Conflicts, True))
      standing "a store behind" (Just (F.Agrees, False))
    it "follows whether the pool is short, by Redis and by the news of the pool" $ withStand $ \s -> do
      let count = set s.bed
          view short = writeIORef s.bed.a.viewing.current noView {synced = True, shortfall = short}
          whole =
            Shortfall
              { reorganisations = Nothing,
                restored = Nothing,
                restarts = Nothing,
                refilled = Just 0,
                word = Just "a:1"
              }
      changes s "a reorganisation" (count "fleet:reorganisations" "1")
      changes s "its transactions back" (count "fleet:restored" "1")
      changes s "a restart" (count "fleet:restarts" "1")
      changes s "news that the pool is whole" (view whole)
      changes s "news of a reorganisation" (view whole {reorganisations = Just 1})
      changes s "news of a restart" (view whole {Pool.restarts = Just 1})
      -- a Redis that lost its data, with every count as it was
      changes s "news of another word" (view whole {Pool.word = Just "a:2"})

-- | A store whose every input of @\/health@ the test sets, and its answers
-- at a second.
data Stand = Stand
  { bed :: !(Bed 'BtcRegTest),
    feeds :: !(Feeds 'BtcRegTest),
    node :: !(TVar NodeHealth),
    mirror :: !(TVar MirrorHealth),
    pending :: !(TVar Int),
    nodeSays :: !(TVar (Maybe (ChainHeader, Int64))),
    walked :: !(TVar (Maybe Word32)),
    prices :: !(TVar PriceHealth),
    -- | the answer of the server, which keeps the last
    kept :: !(Int64 -> IO Outgoing),
    -- | the answer of a server that kept nothing
    fresh :: !(Int64 -> IO Outgoing),
    -- | what the server keeps of its own best block
    best :: !(IO OwnBest),
    ownHeight :: !(IO Word32)
  }

withStand :: (Stand -> IO ()) -> (Redis.Connection, IO FleetKeys) -> IO ()
withStand go r = withBed r $ \bed -> withTestLog $ \logger _ -> withPublisher $ \pub -> do
  node <-
    newTVarIO
      NodeHealth
        { rpc = True,
          zmq = True,
          synced = True,
          stop = Nothing,
          checking = Nothing,
          reorganising = False
        }
  mirror <-
    newTVarIO MirrorHealth {dirty = False, known = 0, held = 0, synced = True, primed = True, refilling = False}
  pending <- newTVarIO 0
  nodeSays <- newTVarIO Nothing
  walked <- newTVarIO Nothing
  prices <- newTVarIO PriceHealth {ticker = PriceNotAsked, history = PriceNotAsked}
  newestTx <- newTVarIO Nothing
  eventLog <- newEventLog
  let newFeeds = newIORef Nothing >>= \best -> return Feeds {newestTx, best, eventLog}
      reads_ =
        HealthReads
          { node = readTVar node,
            mempool = readTVar mirror,
            pending = readTVar pending,
            asked = return (),
            nodeBest = readTVar nodeSays,
            reorganising = (.reorganising) <$> readTVar node,
            walkedFrom = readTVar walked
          }
      store =
        Store
          { db = bed.db,
            fleet = Just bed.a,
            events = pub,
            pub,
            net = bed.net,
            nodeHealth = reads_,
            mirror = Nothing
          }
      cfg = webConfig logger store
  feeds <- newFeeds
  keeps <- newHealthKept
  let kept now = hear >> healthAnswer cfg feeds (Just prices) keeps now
      fresh now = do
        none <- newFeeds
        empty <- newHealthKept
        hear >> healthAnswer cfg none (Just prices) empty now
      -- a view of the pool that a test gave is of reads sent now, as the
      -- listener keeps it, and counts for a second
      hear = getMonotonicTimeNSec >>= \t -> modifyIORef' bed.a.viewing.current (\v -> v {heard = t})
      best = readIORef feeds.best >>= maybe (fail "Nothing kept of the best block") return
      ownHeight = (.height) <$> best
  -- the pool was filled once, or it would count as short in every answer
  set bed "fleet:refilled" "0"
  go Stand {..}

-- | The second of the requests, some weeks after the blocks of the bed.
noon :: Int64
noon = 1_300_000_000

-- | A change of one input: the next answer is not the one before, and is
-- what a store with nothing kept answers.
changes :: Stand -> String -> IO () -> Expectation
changes s what change = do
  before <- s.kept noon
  change
  after <- s.kept noon
  now <- s.fresh noon
  (what, shown after) `shouldBe` (what, shown now)
  (what, shown after) `shouldNotBe` (what, shown before)

-- | All that a client gets.
shown :: Outgoing -> (Status, ResponseHeaders, Maybe L.ByteString)
shown out = (out.status, out.headers, bodyBytes out.body)

-- | Set a key of the fleet of the bed in Redis.
set :: Bed n -> ByteString -> ByteString -> IO ()
set bed key v = Redis.runRedis bed.conn (Redis.set (bed.prefix <> key) v) >>= either (fail . show) (void . return)
