-- | A fleet whose Redis is full: a Redis with @maxmemory-policy noeviction@
-- (the only kind that the store takes, besides the @volatile-@ ones, which
-- act alike on keys with no expiry) over its @maxmemory@ refuses every
-- command that needs memory, and takes deletions. What each writer of the
-- store does then, what is left in Redis after it, and what a read gets.
--
-- Valkey refuses a whole @MULTI@ that holds one command that needs memory
-- (@EXECABORT@), and carries out one of deletions alone. A script refuses
-- at its first command that needs memory, before anything is written; once
-- it has written anything, a deletion included, it is let go to its end.
-- So nothing of the store is half written: a batch of the pool is one
-- @MULTI@, and a decision ("Haskoin.Store.Fleet.Atomic") one script. Each
-- writer throws, with the words of Redis, and the store stops: the threads
-- that write are linked to it.
--
-- A full Redis is made here with @maxmemory@ at one byte, and the limit is
-- put back after each step.
module Haskoin.Store.Fleet.FullSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, finally, try)
import Control.Monad (void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.List (isInfixOf)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (listToMaybe)
import Data.Serialize (encode)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Database.Redis qualified as Redis
import Haskoin (OutPoint (..), Tx (..), TxIn (..), TxOut (..), scriptToAddressBS, txHash)
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Fleet.CacheSpec hiding (spec)
import Haskoin.Store.Fleet.Member
import Haskoin.Store.Fleet.Pool.Layout (Names (..), memoAbove, poolNames)
import Haskoin.Store.Fleet.Pool.Write qualified as W
import Haskoin.Store.Fleet.Redis (fleetKeys)
import Haskoin.Store.Fleet.RedisSpec (keeperTenure, withRedis)
import Haskoin.Store.Fleet.XPub (cacheEvict, cacheSize)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.TestBlocks (script)
import Haskoin.Store.XPub.Indexer (Answer (..))
import Haskoin.Store.XPub.Service (xpubAsk)
import Test.Hspec

spec :: Spec
spec = do
  usable <- runIO podmanReady
  describe "a fleet whose Redis is full" $ case usable of
    Left why -> it "refuses every write that needs memory" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      it "refuses a put and a withdrawal whole, and takes them once there is room" (`withBed` poolTest)
      it "refuses a turn and a move of the tip, and moves the tip once there is room" (`withBed` moveTest)
      it "cleans up what left the pool, but for a transaction put again since" (`withBed` cleanUpTest)
      it "fails a read of a cached key and a build, and changes no entry" (`withBed` cacheTest)
      it "evicts an entry, which frees room for a build" (`withBed` evictionTest)
      it "fails a read of a busy address whose fold it cannot keep" (`withBed` foldTest)

-- | A put and a withdrawal throw, with the words of Redis, and leave the
-- counter of versions and the pool as they were.
poolTest :: Bed -> IO ()
poolTest bed = do
  now <- round <$> getPOSIXTime
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  c <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  let tx = spend [c] []
  was <- counters bed
  whileFull bed.conn (try (memberPut bed.a t [(now, tx)])) >>= refused
  counters bed `shouldReturn` was
  inPool bed tx `shouldReturn` False
  offer bed tx
  inPool bed tx `shouldReturn` True
  put <- counters bed
  whileFull bed.conn (try (memberWithdraw bed.a t [txHash tx])) >>= refused
  counters bed `shouldReturn` put
  inPool bed tx `shouldReturn` True
  memberWithdraw bed.a t [txHash tx] `shouldReturn` Just [encode (txHash tx)]
  inPool bed tx `shouldReturn` False

-- | A turn of a store throws, and so does a move of the tip, which
-- writes nothing: the tip and the pool stay where they were. Once Redis
-- has room, the next turns move the tip, and what the block confirmed
-- leaves the pool.
moveTest :: Bed -> IO ()
moveTest bed = do
  c <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  let tx = spend [c] []
  offer bed tx
  tip <- memberTip bed.a
  mineBlock bed [tx]
  whileFull bed.conn (try (memberTick bed.a)) >>= refused
  -- the turn reports the block, and only the move is left
  void (memberTurn bed.a Nothing)
  was <- counters bed
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  whileFull bed.conn (try (memberWriting bed.a (moveTip bed.a t))) >>= refused
  counters bed `shouldReturn` was
  memberTip bed.a `shouldReturn` tip
  inPool bed tx `shouldReturn` True
  settle bed
  inPool bed tx `shouldReturn` False

-- | The clean-up deletes, which a full Redis takes: what left the pool
-- below the lowest readable version goes. A piece that holds a
-- transaction put again since also writes its life anew, and is refused
-- whole; it goes once there is room.
cleanUpTest :: Bed -> IO ()
cleanUpTest bed = do
  let n = poolNames bed.prefix
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  cs <- take 2 <$> coins bed
  case map (\c -> spend [c] []) cs of
    [gone, back] -> do
      offer bed gone
      void (memberWithdraw bed.a t [txHash gone])
      floorAtCounter bed
      whileFull bed.conn (W.cleanUp bed.conn n t) `shouldReturn` 1
      offer bed back
      void (memberWithdraw bed.a t [txHash back])
      offer bed back
      floorAtCounter bed
      whileFull bed.conn (try (W.cleanUp bed.conn n t)) >>= refused
      W.cleanUp bed.conn n t `shouldReturn` 1
      inPool bed back `shouldReturn` True
    _ -> expectationFailure "Not two coins"

-- | A read of a cached key throws, since it notes the use of the entry;
-- so does a request for a key that is not cached, at the lock of its
-- build. The entry answers as before once there is room.
cacheTest :: Bed -> IO ()
cacheTest bed = do
  let x = xpub 41
  payKey bed x [0, 2] True
  xpubAsk bed.a.door x `shouldReturn` Indexed
  whileFull bed.conn (try (cachedSeenBy bed bed.a x)) >>= refused
  whileFull bed.conn (try (xpubAsk bed.a.door (xpub 42))) >>= refused
  sameAsChain bed bed.a x

-- | An eviction deletes before it writes, so a Redis over its limit
-- carries it out: the memory of the entry is freed, and a build that was
-- refused for want of it is then taken, with Redis at the same limit.
--
-- The limit is half the big entry below the memory in use with it. The
-- memory in use moves by itself, by what Valkey frees in a thread of its
-- own and by the buffers of its clients: a limit of one byte below it, as
-- this test had, was under it at the measure and over it a moment later
-- now and then, and the small build was taken before any eviction. Half
-- the entry is far more than that drift, and far more than the small
-- build needs once the entry is gone.
evictionTest :: Bed -> IO ()
evictionTest bed = do
  let keys = fleetKeys bed.prefix 32
      big = xpub 43
      small = xpub 44
  payKey bed big [0 .. 99] True
  mapM_ (\_ -> payKey bed big [0 .. 99] True) [1 .. 9 :: Int]
  without <- usedMemory bed.conn
  xpubAsk bed.a.door big `shouldReturn` Indexed
  with <- usedMemory bed.conn
  -- an entry of a thousand transactions, about 700 kB: a drift does not
  -- approach half of it
  (with - without) `shouldSatisfy` (> entryAtLeast)
  let limit = with - (with - without) `div` 2
  flip finally (setLimit bed.conn "128mb") $ do
    setLimit bed.conn (C.pack (show limit))
    usedMemory bed.conn >>= (`shouldSatisfy` (> limit))
    -- the lock of the build is refused, or it passes and the build is
    -- refused after
    try (xpubAsk bed.a.door small) >>= \case
      Right Failed -> return ()
      other -> refused other
    cacheEvict bed.conn keys 0 (2 ^ (62 :: Int)) `shouldReturn` 1
    cacheSize bed.conn keys `shouldReturn` (0, 0)
    -- Valkey frees a large value in a thread of its own after its deletion
    -- (lazyfree-lazy-user-del): the room comes a moment after the eviction
    freed bed.conn limit
    xpubAsk bed.a.door small `shouldReturn` Indexed
  where
    entryAtLeast = 256 * 1024

-- | A read of an address with more postings in the pool than a fold must
-- read to be kept throws while Redis is full: it keeps the fold after its
-- answer is made, and that write is refused. It answers once there is
-- room.
foldTest :: Bed -> IO ()
foldTest bed = do
  now <- round <$> getPOSIXTime
  hot <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  let fan = spend [hot] (replicate memoAbove (script, 1000))
      onward i = Tx 1 [TxIn (OutPoint (txHash fan) i) "" maxBound] [TxOut 500 script] [] 0
      address = either error id (scriptToAddressBS bed.net script)
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  put <- memberPut bed.a t [(now, tx) | tx <- fan : map onward [0 .. fromIntegral memoAbove - 1]]
  filter (/= Pooled) put `shouldBe` []
  whileFull bed.conn (try (atTip bed (\q -> q.getBalance address))) >>= refused
  atTip bed (\q -> q.getBalance address) >>= (`shouldSatisfy` (/= Nothing))

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | Run with Redis full: every write that needs memory is refused, as when
-- its memory is over its @maxmemory@, and deletions are taken. The limit
-- of the Redis of the tests is put back after.
whileFull :: Redis.Connection -> IO a -> IO a
whileFull conn act = (setLimit conn "1" >> act) `finally` setLimit conn "128mb"

-- | Wait, two seconds at most, until Redis uses less memory than so much.
freed :: Redis.Connection -> Integer -> IO ()
freed conn limit = go (40 :: Int)
  where
    go n = do
      used <- usedMemory conn
      if used < limit
        then return ()
        else
          if n == 0
            then expectationFailure ("Redis still uses " <> show used <> " bytes")
            else threadDelay 50000 >> go (n - 1)

-- | Set the @maxmemory@ of Redis.
setLimit :: Redis.Connection -> ByteString -> IO ()
setLimit conn v = Redis.runRedis conn (Redis.configSet "maxmemory" v) >>= either (fail . show) (const (return ()))

-- | The memory that Redis uses now, as it weighs it against its limit.
usedMemory :: Redis.Connection -> IO Integer
usedMemory conn =
  Redis.runRedis conn (Redis.sendRequest ["INFO", "memory"]) >>= \case
    Right info
      | (v : _) <- [C.takeWhile (/= '\r') rest | l <- C.lines info, Just rest <- [C.stripPrefix "used_memory:" l]],
        Just (n, _) <- C.readInteger v ->
          return n
    other -> fail ("No used_memory in INFO memory: " <> show (other :: Either Redis.Reply ByteString))

-- | That a step threw for a write that a full Redis refused, with the
-- words of Redis.
refused :: (Show a) => Either SomeException a -> Expectation
refused = \case
  Left e | "OOM command not allowed" `isInfixOf` show e -> return ()
  Left e -> expectationFailure ("Another failure than a full Redis: " <> show e)
  Right r -> expectationFailure ("Not refused: " <> show r)

-- | The counter of versions of the pool, the version that readers read,
-- and the lowest readable version.
counters :: Bed -> IO (Either Redis.Reply [Maybe ByteString])
counters bed = Redis.runRedis bed.conn (Redis.mget (n.ver :| [n.published, n.floor]))
  where
    n = poolNames bed.prefix

-- | The lowest readable version raised to the counter, as three moves of
-- the tip raise it, so that the clean-up takes what left before.
floorAtCounter :: Bed -> IO ()
floorAtCounter bed =
  Redis.runRedis bed.conn (Redis.get n.ver) >>= \case
    Right (Just v) -> void (Redis.runRedis bed.conn (Redis.set n.floor v))
    other -> expectationFailure ("No counter of versions: " <> show other)
  where
    n = poolNames bed.prefix
