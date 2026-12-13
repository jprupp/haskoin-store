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
-- The keeper is the store whose tenure
-- (@Tenure@ of "Haskoin.Store.Fleet.Pool.Types") the key @fleet:tenure@ holds,
-- until the time that @fleet:tenure-ends@ holds
-- ('Haskoin.Store.Fleet.Pool.Decide.hold'). A store asks at each of its
-- turns: it takes the keeping if no tenure runs and it would not have to
-- give it up at once, renews it if its own runs, and hears that another
-- store has it otherwise. A keeper gives it up when the other stores'
-- ballots say that it must (outnumbered, or outpaced: "When the keeper
-- changes" in @docs\/one-fleet.md@). A store that stops gives it up
-- ('releaseLease'), and the next store to ask takes it at once. One that
-- dies, hangs, or whose health fails, so that it takes no turn, stops
-- renewing, and the next store to ask after the lease ran out takes the
-- keeping.
--
-- The keeper writes its node's mempool ("Haskoin.Store.Mirror.Run"),
-- and every one of its writes names its tenure: the write is carried out
-- only if the tenure is still the keeper's, in the same step
-- ('Haskoin.Store.Fleet.Pool.Decide.fenced'). A lease alone cannot keep
-- two stores from writing at once: a keeper that stalls, in a pause of
-- its collector or of its machine, wakes after its lease ran out and
-- another store took the keeping, and writes before it learns of it. With
-- the tenure in the step of the write, its write is refused.
--
-- = Why a lease in Redis
--
-- The stores share nothing else that could elect one of them, and a lease
-- is the least that can: two keys, one decision that takes or renews it in
-- one step. Redis carries every decision out alone, so it is also where
-- the tenure is checked against each write: no protocol among the stores
-- could check it closer to the write. 
-- A lease that runs out costs the fleet its keeper for as long as
-- the lease, during which the pool stands still; a shorter one would be
-- lost by a store that is only slow for a moment.
module Haskoin.Store.Fleet.Lease
  ( Lease (..),
    Tenure (..),
    releaseLease,
  )
where

import Control.Concurrent.Async (waitCatchSTM, withAsyncWithUnmask)
import Control.Concurrent.STM (atomically, check, orElse, readTVar, registerDelay)
import Control.Monad (void)
import Data.Word (Word64)
import Database.Redis qualified as R
import Haskoin.Store.Exception (handleAny)
import Haskoin.Store.Fleet.Atomic.Redis (insist)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Types (Lease (..), Tenure (..))
import Haskoin.Store.Fleet.Redis (FleetKeys (..))

-- | Give the keeping up, as a store that stops does once its mirror has
-- stopped writing: the next store to ask takes it at once, instead of
-- after the lease that this one last renewed. A pool without a keeper
-- stands still, and a store that is stopped to be upgraded or started
-- again would otherwise leave it so for a whole lease (ten seconds by
-- default).
--
-- It gives the keeping up only if this tenure has it, so a store whose
-- lease ran out and was taken by another gives up nothing. Nothing that
-- fails here is an error: the lease then runs out as it would have. A
-- write of the stopped store that was still on its way to Redis is
-- refused once the next keeper has taken the keeping, by its tenure.
--
-- __It waits for Redis for one lease at most__, of so many milliseconds,
-- and then gives up, so that a store stops in bounded time when its
-- Redis froze. Past one lease the release gains nothing: the lease that
-- this store last renewed has run out by then, and the next store takes
-- the keeping as it would have. hedis bounds the connection and not the
-- answer of a command, so the bound is here: the call runs in a thread of
-- its own, which is cancelled at the bound. That thread can be cancelled
-- however the caller is masked, and the caller is a cleanup, which runs
-- masked: a 'System.Timeout.timeout' around the call would not reach a
-- cleanup masked uninterruptibly, and the stop would wait as long as
-- Redis does.
releaseLease :: R.Connection -> FleetKeys -> Tenure -> Word64 -> IO ()
releaseLease redis keys t lease =
  withAsyncWithUnmask (\unmask -> unmask (handleAny (\_ -> return ()) release)) $ \call -> do
    over <- registerDelay (fromIntegral lease * 1000)
    atomically (void (waitCatchSTM call) `orElse` (readTVar over >>= check))
  where
    release = void (insist redis (D.release (D.poolKeys keys.prefix) t))
