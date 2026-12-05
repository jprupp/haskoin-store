-- |
-- Module      : Haskoin.Store.Fleet.Lease
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The keeping of the pool of a fleet: which one store of the fleet writes
-- the pool in Redis now, by a lease in Redis.
--
-- = The problem
--
-- The pool of a fleet is one, in Redis, and the stores share it. If two
-- stores wrote it from two mempools, it would hold what neither mempool
-- holds: two transactions that spend the same coin, one from each. So one
-- store writes it, the __keeper__, and the others read it.
--
-- = What this is
--
-- The keeper is the store whose name the key @fleet:keeper@ holds, for as
-- long as the lease lasts ('holdLease'). A store asks at each of its
-- turns: it takes the keeping if nobody has it, renews it if it has it,
-- and hears that another store has it otherwise. A store that stops
-- gives it up ('releaseLease'), and the next store to ask takes it at
-- once. One that dies, hangs, or whose health fails, so that it takes no
-- turn, stops renewing, and the next store to ask after the lease ran
-- out takes the keeping.
--
-- The keeper writes its node's mempool ("Haskoin.Store.Mirror.Run").
--
-- = Why a lease in Redis
--
-- The stores share nothing else that could elect one of them, and a lease
-- is the least that can: one key, one script that takes or renews it in
-- one call. A lease that runs out costs the fleet its keeper for as long as
-- the lease, during which the pool stands still; a shorter one would be
-- lost by a store that is only slow for a moment.
module Haskoin.Store.Fleet.Lease
  ( Lease (..),
    holdLease,
    releaseLease,
    keeperKey,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Functor ((<&>))
import Data.Word (Word64)
import Database.Redis qualified as R
import Haskoin.Store.Exception (handleAny)
import Haskoin.Store.Fleet.Redis (FleetKeys (..))
import Haskoin.Store.Fleet.Script (Script, evalScript, script)

-- | The key of the keeping in Redis.
keeperKey :: FleetKeys -> ByteString
keeperKey keys = keys.prefix <> "fleet:keeper"

-- | Take the keeping, or renew it, in one call: it is taken if nobody has
-- it (2), and renewed if this store has it (1).
leaseScript :: Script
leaseScript =
  script
    "local h = redis.call('GET', KEYS[1]) \
    \if h == false then \
    \redis.call('SET', KEYS[1], ARGV[1], 'PX', ARGV[2]) return 2 end \
    \if h == ARGV[1] then \
    \redis.call('SET', KEYS[1], ARGV[1], 'PX', ARGV[2]) return 1 end \
    \return 0"

-- | Give the keeping up, in one call, if this store has it: the key is
-- deleted only if it holds the caller's name.
releaseScript :: Script
releaseScript =
  script
    "if redis.call('GET', KEYS[1]) == ARGV[1] then \
    \return redis.call('DEL', KEYS[1]) end \
    \return 0"

-- | What a store has of the keeping, having asked for it.
data Lease
  = -- | another store has it, or Redis does not answer
    NotHeld
  | -- | this store had it, and has it for the next lease
    Renewed
  | -- | nobody had it, and this store has it now
    TakenAnew
  deriving (Eq, Show)

-- | Whether the store of this name keeps the pool for the next lease, of
-- so many milliseconds, having asked, and whether it had it before.
-- 'NotHeld' if Redis does not answer.
--
-- A keeper that finds the keeping taken anew lost it since its last turn
-- without seeing it: Redis lost its data (emptied, or started again
-- without it), or the lease ran out and nobody took it. Either way the
-- pool in Redis may no longer be what it wrote, and another keeper may
-- have written meanwhile, so it starts from the pool again.
holdLease :: R.Connection -> FleetKeys -> ByteString -> Word64 -> IO Lease
holdLease redis keys name lease =
  handleAny (\_ -> return NotHeld) $
    R.runRedis redis (evalScript leaseScript [keeperKey keys] [name, C.pack (show lease)]) <&> \case
      Right (2 :: Integer) -> TakenAnew
      Right 1 -> Renewed
      _ -> NotHeld

-- | Give the keeping up, as a store that stops does once its mirror has
-- stopped writing: the next store to ask takes it at once, instead of
-- after the lease that this one last renewed. A pool without a keeper
-- stands still, and a store that is stopped to be upgraded or started
-- again would otherwise leave it so for a whole lease (ten seconds by
-- default).
--
-- It deletes the key only if it holds this store's name, so a store
-- whose lease ran out and was taken by another gives up nothing. Nothing
-- that fails here is an error: the lease then runs out as it would have.
-- A write of the stopped store that was still on its way to Redis lands
-- before the next keeper's first reading of its node's mempool, which
-- puts right whatever it did, as after a lease that ran out.
releaseLease :: R.Connection -> FleetKeys -> ByteString -> IO ()
releaseLease redis keys name =
  handleAny (\_ -> return ()) $ do
    _ <- R.runRedis redis (evalScript releaseScript [keeperKey keys] [name]) :: IO (Either R.Reply Integer)
    return ()
