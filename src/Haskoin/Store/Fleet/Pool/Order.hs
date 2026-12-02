-- | Taking transactions out of the pool, the same in any order: the heart
-- of the pool as a pure value ("Haskoin.Store.Fleet.Pool"), in a module of
-- its own so that its property can be stated alone.
--
-- = Why
--
-- A move of the tip marks the transactions that leave the pool, and they
-- are taken out afterwards, a few at a time, by whoever gets to them: the
-- store that moved the tip, another store, a request that has to read one
-- (@docs\/tip-first.md@). That is right only if the order does not
-- matter. For the pool in Redis, small worlds are gone through and random
-- histories are tried (@scripts\/check-pool.sh@,
-- @Haskoin.Store.Fleet.DecideSpec@). Here it is a property of the pool
-- as a pure value, which is what the pool in Redis is held to.
--
-- = What is tested
--
-- The pool is three maps: what each transaction spends, which
-- transaction spends each output, and which transactions spend from each
-- transaction. 'removeCore' takes one transaction out of the three. A
-- QuickCheck property of "Haskoin.Store.Fleet.Pool.OrderSpec" says that
-- taking out one and then another leaves the same three maps as taking
-- them out the other way round, over pools and transactions drawn at
-- random; another, that any order of a whole list leaves the same.
--
-- = What is not tested here
--
-- That the pool in Redis does what this value does: that is sampled
-- (@Haskoin.Store.Fleet.RedisSpec@) and checked in small worlds. And
-- nothing of what the pool keeps for addresses and tokens: in the pure
-- pool those are worked out from the transactions that it has
-- (@addresses@, @totals@), so they follow the three maps.
module Haskoin.Store.Fleet.Pool.Order
  ( Core (..),
    removeCore,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set

-- | The three maps of the pool: what each transaction spends, the
-- transaction that spends each output, and the transactions that spend
-- from each transaction.
data Core t o = Core
  { spends :: !(Map t [o]),
    spender :: !(Map o t),
    kids :: !(Map t (Set t))
  }
  deriving (Eq, Show)

-- | Take one transaction out of the three maps, leaving what spends it:
-- it spends nothing any more, nothing is spent by it, and it spends from
-- no transaction. A transaction from which nothing spends any more has no
-- set left.
removeCore :: (Ord t, Ord o) => t -> Core t o -> Core t o
removeCore x c =
  Core
    { spends = Map.delete x c.spends,
      spender = Map.withoutKeys c.spender (maybe Set.empty Set.fromList (Map.lookup x c.spends)),
      kids = Map.filter (not . Set.null) (Map.map (Set.delete x) c.kids)
    }
