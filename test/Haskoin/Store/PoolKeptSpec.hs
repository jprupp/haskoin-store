-- |
-- Module      : Haskoin.Store.PoolKeptSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- That the pool of a store survives what Redis does not, against a real
-- Bitcoin Core and a real Bitcoin Cash Node in Podman, whose mempools are
-- two implementations in haskoin-core: a restart, a new empty Redis, Redis emptied
-- under the store, a crash with Redis put back to an older state, and a
-- copy of the database taken while the store runs ("Haskoin.Store.Fleet.Records").
--
-- The store has no source of the mempool once the transactions came, as a
-- store that serves on a server has none: its only peer is a node of
-- Bitcoin Core that does not whitelist it, which announces each
-- transaction once and answers no @mempool@ request, and the store is told
-- so (no permission granted). Bitcoin Cash Node is started without Bloom
-- filters, which it serves by default, so that it answers no @mempool@
-- request either. What the store has after the event can only
-- come from what it kept.
--
-- The pool of each test: a parent and its child, a transaction of its own,
-- and one that a block of the node then confirms in some tests, all four
-- announced by the node while the store runs.
--
-- A crash is a copy of the folder of the database while the store runs:
-- the files as the disk has them at that moment, which is what a store
-- killed with @SIGKILL@ leaves, since the kernel keeps what the process
-- wrote. The store runs in the process of the tests, so it cannot be
-- killed by itself.
--
-- A test is a group with a pod of its own, so that they run at the same
-- time, each in a process (@haskell-dev.toml@).
module Haskoin.Store.PoolKeptSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM, forM_, void)
import Data.Aeson (Value (..), toJSON)
import Data.ByteString (ByteString)
import Data.Maybe (catMaybes)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Database.Redis qualified as Redis
import Haskoin (ChainFamily (..), Network (..), Tx, txHash, txHashToHex)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.IntegrationSpec (Server, arr, getJSON)
import Haskoin.Store.MempoolSpec (Bed (..), bare, chainOf, fund, send, withBedOf, withMemberOf)
import Haskoin.Store.Startup (redisConnectInfo)
import System.Directory (copyFileWithMetadata, createDirectory, doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Test.Podman (ContainerSpec (..))

spec :: Spec
spec = do
  usable <- runIO podmanReady
  case usable of
    Left why -> describe "The pool of a store with no source" $ it "survives a loss of Redis" (pendingWith why)
    Right () -> forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
      let on what = describe ("The pool of a store with no source, " <> what <> ", on " <> name kind)
      on "after a restart with the same Redis" $
        it "is as before" (withKeptBed kind restartSame)
      on "after a restart with a new empty Redis and a block while it was away" $
        it "comes back from the database, without what the block confirmed" (withKeptBed kind restartEmpty)
      on "when Redis is emptied under it" $
        it "comes back without a restart" (withKeptBed kind flushedUnder)
      on "after a crash, with Redis put back to an older state and a block meanwhile" $
        it "comes back, without what the block confirmed" (withKeptBed kind crashedOlder)
      on "in a copy of its database taken while it runs, opened with a new Redis" $
        it "is the pool of the moment of the copy" (withKeptBed kind copiedRunning)
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

-- | A plain restart: the view is still in Redis.
restartSame :: Bed -> IO ()
restartSame bed = withRamDir $ \dir -> do
  pool <- arrive bed dir
  withMemberOf id bed dir $ \_ server -> holds bed server (ids (everything pool))

-- | A restart with a new empty Redis, as a server that upgrades a slot
-- starts a new Valkey, with a block meanwhile that confirms one of the
-- transactions.
restartEmpty :: Bed -> IO ()
restartEmpty bed = withRamDir $ \dir -> do
  pool <- arrive bed dir
  confirm bed pool
  flush bed
  withMemberOf id bed dir $ \_ server -> holds bed server (ids (unmined pool))

-- | Redis emptied while the store runs, as by @FLUSHALL@.
flushedUnder :: Bed -> IO ()
flushedUnder bed = withRamDir $ \dir -> do
  pool <- makePool bed
  withMemberOf id bed dir $ \_ server -> do
    sendAll bed server (everything pool)
    flush bed
    -- nothing is left of the pool at once
    holds bed server (ids (everything pool))

-- | A crash: the database as the disk has it while the store runs, and
-- Redis put back to a state from before half the transactions came, as a
-- Redis that starts from a snapshot of some minutes before. A block
-- confirms one of the transactions before the store starts again: the
-- old view still has it.
crashedOlder :: Bed -> IO ()
crashedOlder bed = withRamDir $ \dir -> withRamDir $ \copy -> do
  pool <- makePool bed
  older <- withMemberOf id bed dir $ \_ server -> do
    sendAll bed server [pool.parent, pool.mined]
    snapshot <- dumpRedis bed
    sendAll bed server [pool.child, pool.other]
    copyTree dir (copy </> "db")
    return snapshot
  confirm bed pool
  restoreRedis bed older
  withMemberOf id bed (copy </> "db") $ \_ server -> holds bed server (ids (unmined pool))

-- | A copy of the database taken while the store runs, as a server takes
-- one to upgrade, opened by a new store with a new empty Redis. A
-- transaction that came after the copy is not in it, and the node, which
-- announced it once, does not give it again.
copiedRunning :: Bed -> IO ()
copiedRunning bed = withRamDir $ \dir -> withRamDir $ \copy -> do
  pool <- makePool bed
  later <- head' . chainOf 1 . head' <$> fund bed 1
  withMemberOf id bed dir $ \_ server -> do
    sendAll bed server (everything pool)
    copyTree dir (copy </> "db")
    sendAll bed server [later]
  flush bed
  withMemberOf id bed (copy </> "db") $ \_ server -> holds bed server (ids (everything pool))
  where
    head' = \case
      x : _ -> x
      [] -> error "copiedRunning: fund and chainOf give what they are asked for"

-------------------------------------------------------------------------------
-- The pool of a test
-------------------------------------------------------------------------------

-- | The four transactions of a test.
data Pool = Pool
  { parent :: !Tx,
    child :: !Tx,
    other :: !Tx,
    -- | the one that a block confirms, in the tests with a block
    mined :: !Tx
  }

everything :: Pool -> [Tx]
everything p = [p.parent, p.child, p.other, p.mined]

unmined :: Pool -> [Tx]
unmined p = [p.parent, p.child, p.other]

-- | Three confirmed outputs, and the transactions of a pool that spend
-- them, which nobody has yet.
makePool :: Bed -> IO Pool
makePool bed =
  fund bed 3 >>= \case
    [a, b, c]
      | [p, ch] <- chainOf 2 a,
        [o] <- chainOf 1 b,
        [m] <- chainOf 1 c ->
          return Pool {parent = p, child = ch, other = o, mined = m}
    _ -> fail "makePool: fund gives what it is asked for"

-- | A store on a folder that has seen the four transactions of a pool come,
-- and stopped.
arrive :: Bed -> FilePath -> IO Pool
arrive bed dir = do
  pool <- makePool bed
  withMemberOf id bed dir $ \_ server -> sendAll bed server (everything pool)
  return pool

-- | Give the node transactions, once the store has the node's best block,
-- and wait until the pool of the store has every transaction given so far.
sendAll :: Bed -> Server -> [Tx] -> IO ()
sendAll bed server txs = do
  atBest bed server 60
  mapM_ (send bed) txs
  has server (ids txs) 60

-- | Have a block of the node confirm the transaction of a pool that a
-- block confirms, and nothing else. Bitcoin Core makes a block of the
-- transactions it is given (@generateblock@). Bitcoin Cash Node has no
-- such call: the others are made to pay less than nothing for the block
-- (@prioritisetransaction@), which leaves them out of it and in the
-- mempool.
confirm :: Bed -> Pool -> IO ()
confirm bed pool = case bed.net.chain of
  Bitcoin -> void (rpc bed.node "generateblock" [String bed.miner, toJSON [hex pool.mined]])
  BitcoinCash -> do
    forM_ (unmined pool) $ \t -> rpc bed.node "prioritisetransaction" [String (hex t), Number 0, Number (-1000000)]
    void (generateTo bed.node 1 bed.miner)
  where
    hex = txHashToHex . txHash

-------------------------------------------------------------------------------
-- What the store says
-------------------------------------------------------------------------------

ids :: [Tx] -> Set Text
ids = Set.fromList . map (txHashToHex . txHash)

-- | The ids of the pool of the store.
poolOf :: Server -> IO (Set Text)
poolOf server = do
  (_, m) <- getJSON server "/mempool?limit=1000000"
  return (Set.fromList [t | String t <- case m of v@(Array _) -> arr v; _ -> []])

-- | Wait until the store has the node's best block.
atBest :: Bed -> Server -> Int -> IO ()
atBest bed server seconds = do
  best <- bestBlockHash bed.node
  (_, b) <- getJSON server "/block/best?notx=true"
  if textField "hash" b == Just best
    then return ()
    else
      if seconds <= 0
        then expectationFailure "The store does not have the best block of the node"
        else threadDelay 1000000 >> atBest bed server (seconds - 1)

-- | Wait until the pool of the store has these transactions, at least.
has :: Server -> Set Text -> Int -> IO ()
has server want seconds = do
  got <- poolOf server
  if want `Set.isSubsetOf` got
    then return ()
    else
      if seconds <= 0
        then expectationFailure ("The store lacks " <> show (Set.toList (want `Set.difference` got)))
        else threadDelay 1000000 >> has server want (seconds - 1)

-- | Wait until the store has the node's best block and its pool is these
-- transactions, exactly, and check that it stays so for a few seconds.
holds :: Bed -> Server -> Set Text -> IO ()
holds bed server want = do
  atBest bed server 60
  go (60 :: Int)
  threadDelay 3000000
  poolOf server `shouldReturn` want
  where
    go seconds = do
      got <- poolOf server
      if got == want
        then return ()
        else
          if seconds <= 0
            then got `shouldBe` want
            else threadDelay 1000000 >> go (seconds - 1)

-------------------------------------------------------------------------------
-- The bed, Redis and the folder
-------------------------------------------------------------------------------

-- | A bed whose node does not whitelist the store and grants it nothing.
-- Bitcoin Cash Node serves Bloom filters by default, and so gives its
-- mempool to any peer: it is started without them, as Bitcoin Core is.
withKeptBed :: NodeKind -> (Bed -> IO ()) -> IO ()
withKeptBed kind go = withBedOf node kind (\bed -> go bed {granted = mempty})
  where
    c = bare kind
    node = case kind of
      BitcoinCore -> c
      BitcoinCashNode -> c {name = c.name <> "-nobloom", command = c.command <> ["-peerbloomfilters=0"]}

-- | A connection to the Valkey of the bed, while an action runs.
withRedis :: Bed -> (Redis.Connection -> IO a) -> IO a
withRedis bed f = do
  conn <- Redis.checkedConnect (either error id (redisConnectInfo bed.redisURL))
  r <- f conn
  Redis.disconnect conn
  return r

-- | Empty the Valkey of the bed.
flush :: Bed -> IO ()
flush bed = withRedis bed (void . flip Redis.runRedis Redis.flushall)

-- | Every key of the Valkey of the bed, with what is left of its time to
-- live in milliseconds (0 for none) and its value as @DUMP@ gives it.
dumpRedis :: Bed -> IO [(ByteString, Integer, ByteString)]
dumpRedis bed = withRedis bed $ \conn -> Redis.runRedis conn $ do
  ks <- either (error . show) id <$> Redis.keys "*"
  fmap catMaybes . forM ks $ \k -> do
    ttl <- either (error . show) id <$> Redis.pttl k
    Redis.dump k >>= \case
      Right v -> return (Just (k, max 0 ttl, v))
      _ -> return Nothing

-- | Put the Valkey of the bed back to what 'dumpRedis' gave.
restoreRedis :: Bed -> [(ByteString, Integer, ByteString)] -> IO ()
restoreRedis bed kept = withRedis bed $ \conn -> Redis.runRedis conn $ do
  void Redis.flushall
  forM_ kept $ \(k, ttl, v) -> Redis.restore k ttl v >>= either (error . show) (const (return ()))

-- | Copy a folder and everything in it.
copyTree :: FilePath -> FilePath -> IO ()
copyTree from to = do
  createDirectory to
  names <- listDirectory from
  forM_ names $ \n -> do
    dir <- doesDirectoryExist (from </> n)
    if dir then copyTree (from </> n) (to </> n) else copyFileWithMetadata (from </> n) (to </> n)
