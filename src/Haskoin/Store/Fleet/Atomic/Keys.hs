-- |
-- Module      : Haskoin.Store.Fleet.Atomic.Keys
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The questions and writes of "Haskoin.Store.Fleet.Atomic" with the kind
-- of each key in its type: what the decisions of the fleet are written
-- with.
--
-- = The problem
--
-- The script that carries out a decision compares every answer before it
-- writes, and then runs plain commands, so it cannot fail half way: unless
-- Redis refuses one of the commands. Redis refuses a command to a key of
-- another kind, an @HSET@ to a set, and an addition to what is no number.
-- That no decision makes such a write was a convention, kept by reading
-- eight hundred lines.
--
-- = What is done instead
--
-- A key has its kind in its type, t'K', given once, where the key is
-- named: in the record of the keys of the pool or of the cache. Each
-- question and each write here takes keys of one kind, so that a write of
-- another kind to a key does not compile. A key that holds a number, or a
-- hash that holds numbers, is a kind of its own ('Number', 'Counts'): it
-- can be added to, and it is only ever given a number.
--
-- A decision that imports this module, and not the writes of
-- "Haskoin.Store.Fleet.Atomic" itself, cannot write a command that Redis
-- refuses for the kind of its key. The two modules of decisions do.
--
-- = Areas
--
-- A key may be in an area ('inArea', 'cacheArea'): a set of
-- keys that 'wipe' deletes all at once, without a walk over the keys of
-- the server ("Haskoin.Store.Fleet.Atomic", t'Area'). The area of a key is
-- said where the key is named, and
-- every write of this module to the key carries it, so that a decision
-- cannot write a key of an area without its area. 'wipe' takes an area and
-- nothing else, and there is one, so a decision cannot wipe what is not
-- one. The pool has no area: its keys are a few, of fixed names, which an
-- emptying deletes one by one
-- ('Haskoin.Store.Fleet.Pool.Decide.advance'). The name of a key of an area is made from the start of its area, so
-- that it cannot be outside it.
--
-- = What it does not do
--
-- It does not know what a key holds in Redis: two records that name the
-- same key with two kinds would compile. So a key is named once. The pool
-- and the cache write some of the same keys, the version of the entries
-- and the lists of an entry among them, and the cache takes those from
-- the record of the pool.
module Haskoin.Store.Fleet.Atomic.Keys
  ( -- * Keys
    Kind (..),
    K,
    Family,
    named,
    under,
    Area,
    cacheArea,
    inArea,
    inAreaFamily,
    keyName,

    -- * Decisions
    Atomic,
    clock,
    Query,
    Score,

    -- * Any key
    del,
    exists,
    wipe,

    -- * Bytes
    get,
    set,

    -- * A number
    getNumber,
    setNumber,
    incrBy,

    -- * A hash
    hget,
    hgetall,
    hkeys,
    hset,
    hdel,

    -- * A hash of numbers
    hgetNumber,
    hsetNumber,
    hincrBy,
    hfieldsAbove,
    hcountFields,
    hdelCount,

    -- * A set
    smembers,
    sadd,
    srem,

    -- * A sorted set
    zcard,
    zrangeByScore,
    zadd,
    zrem,

    -- * A stream
    xadd,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Map.Strict (Map)
import Data.Set (Set)
import Haskoin.Store.Fleet.Atomic
  ( Area,
    Atomic,
    Op (..),
    Query (..),
    Score,
    area,
    areaPrefix,
    clock,
    write,
    writeIn,
  )
import Haskoin.Store.Fleet.Atomic qualified as A

-- | What a key of Redis holds, as far as the fleet tells them apart.
data Kind
  = -- | bytes
    Text
  | -- | a whole number, which can be added to
    Number
  | -- | fields with bytes
    Hash
  | -- | fields with whole numbers, which can be added to
    Counts
  | -- | members
    Group
  | -- | members with scores
    Sorted
  | -- | entries, oldest first
    Stream

-- | A key that holds something of one kind, and its area, if it has one.
data K (kind :: Kind) = K !ByteString !(Maybe Area)
  deriving (Eq, Show)

-- | The start of the keys of one kind that there are for each of
-- something: for each address, each transaction, each entry.
data Family (kind :: Kind) = Family !ByteString !(Maybe Area)

-- | A key by its name. Its kind is that of the place that it is put in:
-- the field of a record of keys.
named :: ByteString -> K kind
named k = K k Nothing

-- | The keys of the cache of extended public keys, under a prefix: its
-- entries, its move and what it keeps beside them. The area of 'wipe' for
-- the cache.
cacheArea :: ByteString -> Area
cacheArea p = area (p <> "fx:") (p <> "areas:fx:")

-- | A key of an area, by what follows the start of the area in its name.
-- Its kind is that of the place that it is put in, as for 'named'.
inArea :: Area -> ByteString -> K kind
inArea a rest = K (areaPrefix a <> rest) (Just a)

-- | A family of keys of an area, by what follows the start of the area in
-- what they all start with.
inAreaFamily :: Area -> ByteString -> Family kind
inAreaFamily a rest = Family (areaPrefix a <> rest) (Just a)

-- | The key of a family for one thing.
under :: Family kind -> ByteString -> K kind
under (Family p a) x = K (p <> x) a

-- | The name of a key. The checker of the keeping reads the state of the
-- model of Redis by it (@Haskoin.Store.Fleet.KeepingSpec@).
keyName :: K kind -> ByteString
keyName (K k _) = k

-- | A write to a key, with the area of the key, if it has one.
putTo :: (Monad m) => K kind -> Op -> Atomic m ()
putTo (K _ a) op = writeIn a op

num :: Integer -> ByteString
num = C.pack . show

-- | The whole number that bytes say, all of them.
whole :: ByteString -> Maybe Integer
whole v = case C.readInteger v of
  Just (n, rest) | B.null rest -> Just n
  _ -> Nothing

-- | @DEL@.
del :: (Monad m) => K kind -> Atomic m ()
del key@(K k _) = putTo key (Del k)

-- | @EXISTS@.
exists :: (Monad m) => K kind -> Atomic m Bool
exists (K k _) = A.exists k

-- | Delete every key of an area, of whatever kind. The script that carries
-- it out reads the index of the area, and not the keys of Redis
-- ("Haskoin.Store.Fleet.Atomic.Redis", @lua\/atomic.lua@).
wipe :: (Monad m) => Area -> Atomic m ()
wipe = write . Wipe

-- | @GET@.
get :: (Monad m) => K 'Text -> Atomic m (Maybe ByteString)
get (K k _) = A.get k

-- | @SET@.
set :: (Monad m) => K 'Text -> ByteString -> Atomic m ()
set key@(K k _) v = putTo key (Set k v)

-- | The number that a key holds, or 0 for a key that is not there.
getNumber :: (Monad m) => K 'Number -> Atomic m Integer
getNumber (K k _) = maybe 0 (maybe 0 id . whole) <$> A.get k

-- | Give a key a number.
setNumber :: (Monad m) => K 'Number -> Integer -> Atomic m ()
setNumber key@(K k _) n = putTo key (Set k (num n))

-- | @INCRBY@.
incrBy :: (Monad m) => K 'Number -> Integer -> Atomic m ()
incrBy key@(K k _) n = putTo key (IncrBy k n)

-- | @HGET@.
hget :: (Monad m) => K 'Hash -> ByteString -> Atomic m (Maybe ByteString)
hget (K k _) = A.hget k

-- | @HGETALL@.
hgetall :: (Monad m) => K 'Hash -> Atomic m (Map ByteString ByteString)
hgetall (K k _) = A.hgetall k

-- | @HKEYS@.
hkeys :: (Monad m) => K 'Hash -> Atomic m (Set ByteString)
hkeys (K k _) = A.hkeys k

-- | @HSET@.
hset :: (Monad m) => K 'Hash -> ByteString -> ByteString -> Atomic m ()
hset key@(K k _) f v = putTo key (HSet k f v)

-- | @HDEL@.
hdel :: (Monad m) => K 'Hash -> ByteString -> Atomic m ()
hdel key@(K k _) f = putTo key (HDel k f)

-- | The number of a field, or nothing for a field that is not there.
hgetNumber :: (Monad m) => K 'Counts -> ByteString -> Atomic m (Maybe Integer)
hgetNumber (K k _) f = (>>= whole) <$> A.hget k f

-- | Give a field a number.
hsetNumber :: (Monad m) => K 'Counts -> ByteString -> Integer -> Atomic m ()
hsetNumber key@(K k _) f n = putTo key (HSet k f (num n))

-- | @HINCRBY@.
hincrBy :: (Monad m) => K 'Counts -> ByteString -> Integer -> Atomic m ()
hincrBy key@(K k _) f n = putTo key (HIncrBy k f n)

-- | The fields whose number is above a bound: for a decision that needs
-- to know which leases still run and not when each runs out, so that a
-- lease that is renewed meanwhile changes nothing for it.
hfieldsAbove :: (Monad m) => K 'Counts -> Integer -> Atomic m (Set ByteString)
hfieldsAbove (K k _) = A.habove k

-- | The fields of a hash of numbers, whatever their numbers.
hcountFields :: (Monad m) => K 'Counts -> Atomic m (Set ByteString)
hcountFields (K k _) = A.hkeys k

-- | @HDEL@ of a field of a hash of numbers.
hdelCount :: (Monad m) => K 'Counts -> ByteString -> Atomic m ()
hdelCount key@(K k _) f = putTo key (HDel k f)

-- | @SMEMBERS@.
smembers :: (Monad m) => K 'Group -> Atomic m (Set ByteString)
smembers (K k _) = A.smembers k

-- | @SADD@.
sadd :: (Monad m) => K 'Group -> ByteString -> Atomic m ()
sadd key@(K k _) x = putTo key (SAdd k x)

-- | @SREM@.
srem :: (Monad m) => K 'Group -> ByteString -> Atomic m ()
srem key@(K k _) x = putTo key (SRem k x)

-- | @ZCARD@.
zcard :: (Monad m) => K 'Sorted -> Atomic m Integer
zcard (K k _) = A.zcard k

-- | @ZRANGEBYSCORE@ from @-inf@ to @+inf@, with the scores.
zrangeByScore :: (Monad m) => K 'Sorted -> Maybe Int -> Atomic m [(ByteString, Score)]
zrangeByScore (K k _) = A.zrangeByScore k

-- | @ZADD@.
zadd :: (Monad m) => K 'Sorted -> Score -> ByteString -> Atomic m ()
zadd key@(K k _) s x = putTo key (ZAdd k s x)

-- | @ZREM@.
zrem :: (Monad m) => K 'Sorted -> ByteString -> Atomic m ()
zrem key@(K k _) x = putTo key (ZRem k x)

-- | @XADD@ to a stream that keeps about so many entries.
xadd :: (Monad m) => K 'Stream -> Int -> [(ByteString, ByteString)] -> Atomic m ()
xadd key@(K k _) keep fields = putTo key (XAdd k keep fields)
