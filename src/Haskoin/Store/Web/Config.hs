-- |
-- Module      : Haskoin.Store.Web.Config
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The configuration of the web server, with the running store that it
-- serves. Only the server ("Haskoin.Store.Web") and the reports of the
-- store's own state (@\/health@, @\/dbstats@: "Haskoin.Store.Web.Health")
-- read it: a handler of a request gets the settings that it needs
-- ('Haskoin.Store.Web.State.WebState') and the state that it answers
-- from ('Haskoin.Store.Web.Pinned.Pinned'), and never the store.
module Haskoin.Store.Web.Config
  ( WebConfig (..),
    laggingBlocks,
    Reads (..),
    Feeds (..),
    Coalesce,
    newCoalesce,
    coalesced,
  )
where

import Control.Concurrent (forkIOWithUnmask)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, readMVar)
import Control.Concurrent.STM (TVar)
import Control.Exception (SomeException, mask_, throwIO, try)
import Control.Monad (void, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.Int (Int64)
import Haskoin.Bitcoind.Rpc (RpcConfig)
import Haskoin.Block (BlockHash, BlockHeight)
import Haskoin.Network (Net)
import Haskoin.Store.Database.Query.Pooled (PoolReads)
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Manager (Store)
import Haskoin.Store.Web.Events (EventLog)
import Haskoin.Store.Web.Pinned (ProofReads)
import Haskoin.Store.Web.State (WebLimits)
import System.Metrics.StatsD (Stats)

-- | Configuration of the web server.
data WebConfig (n :: Net) = WebConfig
  { -- | address to listen on, such as @*@ for all
    host :: !String,
    -- | port to listen on
    port :: !Int,
    -- | running store to serve
    store :: !(Store n),
    -- | blocks that the database may lag behind the headers before the store
    -- is reported unhealthy: 'laggingBlocks' in a store, which has no
    -- setting for it. A field only for the tests, which give most of
    -- their stores 100, and 3 to those that test the lag
    -- (@Haskoin.Store.MempoolSpec@)
    maxLaggingBlocks :: !Int,
    -- | limits of the API
    limits :: !WebLimits,
    -- | version reported by the health check
    version :: !String,
    -- | StatsD client, if metrics are enabled
    stats :: !(Maybe Stats),
    -- | URL of the price ticker service
    tickerURL :: !String,
    -- | URL of the historical price service
    priceHistoryURL :: !String,
    -- | disable the Blockchain.info compatible endpoints
    noBlockchainInfo :: !Bool,
    -- | log every request, at the level of information ('Haskoin.Store.Web.logIt')
    accessLog :: !Bool,
    -- | the JSON-RPC of the node that the store follows, with its
    -- credentials, to publish transactions through (@sendNode@). The store
    -- has it too (a t'Haskoin.Store.Manager.FollowNode'); 'Nothing' only in a test of
    -- the server, which then publishes nothing.
    nodeRpc :: !(Maybe RpcConfig),
    -- | a certificate and its private key, in files in PEM format, to
    -- serve HTTPS instead of HTTP; 'Nothing' for HTTP, which is the
    -- default
    tls :: !(Maybe (FilePath, FilePath)),
    -- | seconds that a connection may send and receive nothing before
    -- Warp closes it (Warp's @setTimeout@): 30 in the program, Warp's own
    -- default, and less in a test of it. A stream of events over a
    -- WebSocket is not held to it (@serveEventsSocket@ of "Haskoin.Store.Web"),
    -- and neither is a request over HTTP\/1.1 while its handler works or
    -- between the pieces of its answer: Warp pauses it then. Over HTTP\/2 it
    -- does not: a request that has no answer for so long is cut off, so none
    -- waits so long for its turn (@hugeWait@ of "Haskoin.Store.Web")
    idleTimeout :: !Int,
    -- | log messages here
    logger :: !Logger,
    -- | what is done to the reads of each request before its pinned state
    -- is made of them (@Reads@ below): 'return' in a store. A test gives a
    -- function that wraps every read, to move the state between two reads
    -- and see that the answer is of one state whole
    -- (@Haskoin.Store.Fleet.CacheSpec@, "answers every route from one
    -- state whole, whatever moves between two of its reads"). It costs a
    -- store one call of 'return' for each request, and nothing for each
    -- read.
    wrapReads :: !(Reads n -> IO (Reads n))
  }

-- | The most blocks that the database of a store may lag behind its node's
-- best block before the check @blocks@ of @\/health@ fails, three
-- (@maxLaggingBlocks@ of t'WebConfig'). A member of a fleet takes no turn
-- while it lags more ("Haskoin.Store.Web.Health").
laggingBlocks :: Int
laggingBlocks = 3

-- | The reads of a request that can see the state move: the pool in Redis
-- at the version of the request's pin, and the double-spend proofs. The pinned state of the
-- request ('Haskoin.Store.Web.Pinned.Pinned') is made of these and of its
-- view of the database, which is fixed at the block of
-- the pin: nothing done to the store after the view was taken is in
-- it, so no read of it can see the state move, and it is not here.
--
-- They are a record of their own only for 'wrapReads', so that a test can
-- wrap them at this boundary, below the queries that combine them.
data Reads (n :: Net) = Reads
  { -- | the pool, at the version of the pin
    pool :: !(PoolReads n),
    -- | the double-spend proofs
    proofs :: !ProofReads
  }

-- | What the server keeps of the store as it runs, for its reports and its
-- stream of events: written as the fleet's events come
-- (@feedEvents@ of "Haskoin.Store.Web"), and read by @\/health@ and
-- @\/events@, which say what the store is now. Apart from
-- 'Haskoin.Store.Web.State.WebState', which every handler gets, so that
-- no handler can read the store as it is now.
data Feeds (n :: Net) = Feeds
  { -- | when the newest transaction entered the pool, in seconds since
    -- 1970, as the events of the fleet tell it, for @age@ of the check
    -- @mempool@ of @\/health@; 'Nothing' until one is told
    newestTx :: !(TVar (Maybe Int64)),
    -- | where the chain up to the store's best block switched to one-minute
    -- blocks, kept with the hash of that block, for the limit of @max-age@
    -- of the check @blocks@ of @\/health@ ('Haskoin.Store.Web.Health.gatherHealth'):
    -- found when the best block changes, since finding it reads some two
    -- hundred headers; 'Nothing' until the first is found. The pair is
    -- right for any chain through that block, so a reorganisation needs
    -- no care: another best block is another hash
    switched :: !(IORef (Maybe (BlockHash, Maybe BlockHeight))),
    -- | the events that the clients of @\/events@ read
    eventLog :: !(EventLog n)
  }

-- | An action whose result the calls of the same moment share
-- ('coalesced'): the turn that it is at.
newtype Coalesce a = Coalesce (IORef (Turn a))

-- | Idle, or a run going, and maybe the run that starts when it ends, for
-- the calls that came during the first.
data Turn a
  = Idle
  | Going !(Maybe (Run a))

-- | A run that waits for its turn: its action, and its result for all the
-- calls that it is for.
data Run a = Run !(IO a) !(MVar (Either SomeException a))

newCoalesce :: IO (Coalesce a)
newCoalesce = Coalesce <$> newIORef Idle

-- | Run the action, or take the result of a run of it that started after
-- this call: a call during a run waits for the next one, which starts when
-- the run ends. So each result is of a moment within the call, and a burst
-- of calls makes one run in place of one each.
--
-- The runs are in a thread of their own, which no caller knows, and the
-- callers only wait for the result. A caller that is killed while it waits,
-- as that of a client that went away, so takes neither the turn nor the
-- result from the others. What the action throws is thrown to every caller
-- of its run.
coalesced :: Coalesce a -> IO a -> IO a
coalesced (Coalesce ref) act = do
  mine <- newEmptyMVar
  -- masked, so that a turn that was taken always has its thread
  result <- mask_ $ do
    (result, first) <- atomicModifyIORef' ref $ \case
      Idle -> (Going Nothing, (mine, True))
      Going Nothing -> (Going (Just (Run act mine)), (mine, False))
      going@(Going (Just (Run _ next))) -> (going, (next, False))
    when first . void $ forkIOWithUnmask (\unmask -> turns unmask (Run act mine))
    return result
  readMVar result >>= either throwIO return
  where
    turns unmask (Run run result) = do
      try (unmask run) >>= putMVar result
      next <- atomicModifyIORef' ref $ \case
        Going (Just waiting) -> (Going Nothing, Just waiting)
        _ -> (Idle, Nothing)
      mapM_ (turns unmask) next
