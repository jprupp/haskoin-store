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
-- That no decision makes such a write would otherwise be a convention.
--
-- = What is done instead
--
-- A key has its kind in its type, t'K', given once, where the key is
-- named: in the record of the keys of the pool. Each
-- question and each write here takes keys of one kind, so that a write of
-- another kind to a key does not compile. A key that holds a number, or a
-- hash that holds numbers, is a kind of its own ('Number', 'Counts'): it
-- can be added to, and it is only ever given a number.
--
-- A decision that imports this module, and not the writes of
-- "Haskoin.Store.Fleet.Atomic" itself, cannot write a command that Redis
-- refuses for the kind of its key. The two modules of decisions do.
--
-- = What it does not do
--
-- It does not know what a key holds in Redis: two records that name the
-- same key with two kinds would compile. So a key is named once.
module Haskoin.Store.Fleet.Atomic.Keys
  ( -- * Keys
    Kind (..),
    K,
    named,
    keyName,

    -- * Decisions
    Atomic,
    clock,

    -- * Any key
    del,
    exists,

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
    hset,
    hdel,

    -- * A hash of numbers
    hgetNumber,
    hsetNumber,
    hfieldsAbove,
    hcountFields,
    hdelCount,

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
  ( Atomic,
    Op (..),
    clock,
    write,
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
  | -- | members with scores
    Sorted
  | -- | entries, oldest first
    Stream

-- | A key that holds something of one kind.
newtype K (kind :: Kind) = K ByteString
  deriving (Eq, Show)

-- | A key by its name. Its kind is that of the place that it is put in:
-- the field of a record of keys.
named :: ByteString -> K kind
named = K

-- | The name of a key. The checker of the keeping reads the state of the
-- model of Redis by it (@Haskoin.Store.Fleet.KeepingSpec@).
keyName :: K kind -> ByteString
keyName (K k) = k

num :: Integer -> ByteString
num = C.pack . show

-- | The whole number that bytes say, all of them.
whole :: ByteString -> Maybe Integer
whole v = case C.readInteger v of
  Just (n, rest) | B.null rest -> Just n
  _ -> Nothing

-- | @DEL@.
del :: K kind -> Atomic m ()
del (K k) = write (Del k)

-- | @EXISTS@.
exists :: (Monad m) => K kind -> Atomic m Bool
exists (K k) = A.exists k

-- | @GET@.
get :: (Monad m) => K 'Text -> Atomic m (Maybe ByteString)
get (K k) = A.get k

-- | @SET@.
set :: K 'Text -> ByteString -> Atomic m ()
set (K k) v = write (Set k v)

-- | The number that a key holds, or nothing for a key that is not there.
-- A key that holds bytes that are not a whole number is an error of the
-- decision: a counter of the store never holds that.
getNumber :: (Monad m) => K 'Number -> Atomic m (Maybe Integer)
getNumber (K k) = fmap number <$> A.get k
  where
    number v = case whole v of
      Just n -> n
      Nothing -> error ("Redis key " <> C.unpack k <> " holds " <> show v <> ", not a whole number")

-- | Give a key a number.
setNumber :: K 'Number -> Integer -> Atomic m ()
setNumber (K k) n = write (Set k (num n))

-- | @INCRBY@.
incrBy :: K 'Number -> Integer -> Atomic m ()
incrBy (K k) n = write (IncrBy k n)

-- | @HGET@.
hget :: (Monad m) => K 'Hash -> ByteString -> Atomic m (Maybe ByteString)
hget (K k) = A.hget k

-- | @HGETALL@.
hgetall :: (Monad m) => K 'Hash -> Atomic m (Map ByteString ByteString)
hgetall (K k) = A.hgetall k

-- | @HSET@.
hset :: K 'Hash -> ByteString -> ByteString -> Atomic m ()
hset (K k) f v = write (HSet k f v)

-- | @HDEL@.
hdel :: K 'Hash -> ByteString -> Atomic m ()
hdel (K k) f = write (HDel k f)

-- | The number of a field, or nothing for a field that is not there.
hgetNumber :: (Monad m) => K 'Counts -> ByteString -> Atomic m (Maybe Integer)
hgetNumber (K k) f = (>>= whole) <$> A.hget k f

-- | Give a field a number.
hsetNumber :: K 'Counts -> ByteString -> Integer -> Atomic m ()
hsetNumber (K k) f n = write (HSet k f (num n))

-- | The fields whose number is above a bound: for a decision that needs
-- to know which leases still run and not when each runs out, so that a
-- lease that is renewed meanwhile changes nothing for it.
hfieldsAbove :: (Monad m) => K 'Counts -> Integer -> Atomic m (Set ByteString)
hfieldsAbove (K k) = A.habove k

-- | The fields of a hash of numbers, whatever their numbers.
hcountFields :: (Monad m) => K 'Counts -> Atomic m (Set ByteString)
hcountFields (K k) = A.hkeys k

-- | @HDEL@ of a field of a hash of numbers.
hdelCount :: K 'Counts -> ByteString -> Atomic m ()
hdelCount (K k) f = write (HDel k f)

-- | @XADD@ to a stream that keeps about so many entries.
xadd :: K 'Stream -> Int -> [(ByteString, ByteString)] -> Atomic m ()
xadd (K k) keep fields = write (XAdd k keep fields)
