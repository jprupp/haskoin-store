-- | A fleet whose Redis is full: a Redis with a @volatile-@ policy (the only
-- kind that the store takes) over its @maxmemory@ first evicts the entries
-- of the xpub cache, the only keys with an expiry. With none left, it
-- refuses every command that needs memory, and takes deletions. What each
-- writer of the store does then, what is left in Redis after it, and what
-- a read gets.
--
-- Valkey refuses a whole @MULTI@ that holds one command that needs memory
-- (@EXECABORT@), and carries out one of deletions alone. A script refuses
-- at its first command that needs memory, before anything is written; once
-- it has written anything, a deletion included, it is let go to its end.
-- Tested because the docs leave the script's case open: they cover the @MULTI@ that
-- an out-of-memory command fails to queue, not a script that runs out of memory
-- half way (https://redis.io/docs/latest/develop/using-commands/transactions/).
-- So nothing of the store is half written: a batch of the pool is one
-- @MULTI@, and a decision ("Haskoin.Store.Fleet.Atomic") one script. Each
-- writer throws, with the words of Redis, and the store stops: the threads
-- that write are linked to it.
--
-- A full Redis is made here with @maxmemory@ at one byte, which also evicts
-- every entry of the cache first, and the limit is put back after each
-- step. The last case has room for the pool only after the entries go.
module Haskoin.Store.Fleet.FullSpec (spec) where

import Control.Exception (SomeException, finally, try)
import Control.Monad (forM, forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C8
import Data.List (isInfixOf)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (isJust, listToMaybe)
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
import Haskoin.Store.TestBlocks (script)
import Test.Hspec

spec :: Spec
spec = do
  describe "a fleet whose Redis is full" $
    sequential $
      aroundAll withRedis $ do
        it "refuses a put and a withdrawal whole, and takes them once there is room" (`withBed` poolTest)
        it "refuses a turn and a move of the tip, and moves the tip once there is room" (`withBed` moveTest)
        it "cleans up what left the pool, but for a transaction put again since" (`withBed` cleanUpTest)
        it "answers a read of a key, and caches nothing, until there is room" (`withBed` cacheTest)
        it "fails a read of a busy address whose fold it cannot keep" (`withBed` foldTest)
        it "evicts entries of the cache for the pool, which loses nothing" (`withBed` evictTest)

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

-- | A read of a key is answered as the chain and the pool give it, from a
-- scan, while Redis is full: the cache refuses the layer of the key, and
-- nothing of it is left. Once there is room, the next read leaves it.
cacheTest :: Bed -> IO ()
cacheTest bed = do
  let x = xpub 41
      cached = cachedNow bed x
  payKey bed x [0, 2] True
  whileFull bed.conn (seenBy bed bed.a x) >>= \seen -> expected bed x >>= (seen `shouldBe`)
  cached `shouldReturn` Nothing
  sameAsChain bed bed.a x
  cached >>= (`shouldSatisfy` isJust)

-- | A Valkey over its limit with entries in it evicts them to take the pool:
-- a put, a block and a move of the tip are taken, the pool has what was
-- put, and a key whose entry went is answered as before.
--
-- This is at the edge of testing Redis and not our code, and is kept
-- for it: the docs of Valkey say that a command over the limit triggers
-- eviction, but not what a @MULTI@ or a script does, and the pool is
-- written by both.
evictTest :: Bed -> IO ()
evictTest bed = do
  let xs = map xpub [50 .. 59]
      cached = forM xs (cachedNow bed)
  -- each payment is a block, so the keys are read once all are paid, at one tip
  forM_ xs $ \x -> payKey bed x [0, 2] True
  forM_ xs (sameAsChain bed bed.a)
  cached >>= (`shouldSatisfy` all isJust)
  c <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  let tx = spend [c] []
  used <- usedMemory bed.conn
  (setLimit bed.conn (C8.pack (show (used - 1))) >> offer bed tx >> mineBlock bed [] >> settle bed)
    `finally` setLimit bed.conn "128mb"
  inPool bed tx `shouldReturn` True
  cached >>= (`shouldSatisfy` any (== Nothing))
  forM_ xs (sameAsChain bed bed.a)

-- | The memory that Redis uses, in bytes, as @INFO memory@ says.
usedMemory :: Redis.Connection -> IO Int
usedMemory conn =
  Redis.runRedis conn (Redis.sendRequest ["INFO", "memory"]) >>= \case
    Right text
      | v : _ <- [v | l <- C8.lines text, Just v <- [C8.stripPrefix "used_memory:" l]],
        Just (n, _) <- C8.readInt v ->
          return n
    other -> fail ("INFO memory: " <> show (other :: Either Redis.Reply ByteString))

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

-- | Set the @maxmemory@ of Redis.
setLimit :: Redis.Connection -> ByteString -> IO ()
setLimit conn v = Redis.runRedis conn (Redis.configSet "maxmemory" v) >>= either (fail . show) (const (return ()))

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
