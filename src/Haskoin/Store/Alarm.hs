{-# LANGUAGE InterruptibleFFI #-}

-- |
-- Module      : Haskoin.Store.Alarm
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A sleep until a time, in the system, that another thread can cut short:
-- for a thread that has to wake at a deadline that may move earlier, such
-- as the sweeper of the indexer of xpubs ("Haskoin.Store.XPub.Indexer").
--
-- = The problem
--
-- A thread that refuses requests whose wait is up knows when the first is
-- due, and should sleep until then, and not at all while nobody waits. A
-- request that comes meanwhile with an earlier deadline has to wake it.
-- An STM wait does the second, and a timer does the first; GHC's timers
-- (@threadDelay@, @registerDelay@, @timeout@) all go through one thread of
-- its own, the timer manager, which was seen stuck for seconds under load
-- ("Haskoin.Store.Web.Admission" says how), and the threads that refuse
-- requests in time must not depend on it. Sleeping ten times a second in
-- the system did not depend on it, and woke an idle store for nothing.
--
-- = What it is
--
-- An eventfd of Linux (@cbits\/haskoin_store_alarm.c@). 'ring' writes to
-- it. 'sleepFor' polls it with a time limit, in a foreign call that gives
-- its capability back while it sleeps, and returns when the time is up or
-- at the first ring. The ring is a counter that the sleep reads and
-- clears, so a ring that comes before the sleep ends the sleep at once:
-- no ring is lost between a thread's look at its deadline and its sleep.
-- A thread that sleeps receives an exception at once: the call is
-- interruptible, and GHC interrupts it with a signal.
--
-- One thread sleeps on an alarm: a ring wakes one sleep, and two that
-- sleep on one alarm would take each other's rings.
module Haskoin.Store.Alarm
  ( Alarm,
    newAlarm,
    ring,
    sleepFor,
  )
where

import Control.Monad (when)
import Data.Int (Int64)
import Foreign.C.Error (throwErrno)
import Foreign.C.Types (CInt (..))
import Foreign.ForeignPtr (ForeignPtr, newForeignPtr, withForeignPtr)
import Foreign.Ptr (FunPtr, Ptr, nullPtr)

-- | The alarm of C.
data CAlarm

-- | A sleep that a ring cuts short. Its eventfd is closed when the alarm
-- is garbage.
newtype Alarm = Alarm (ForeignPtr CAlarm)

foreign import ccall unsafe "haskoin_alarm_new"
  c_new :: IO (Ptr CAlarm)

foreign import ccall unsafe "&haskoin_alarm_free"
  c_free :: FunPtr (Ptr CAlarm -> IO ())

foreign import ccall unsafe "haskoin_alarm_ring"
  c_ring :: Ptr CAlarm -> IO ()

foreign import ccall interruptible "haskoin_alarm_sleep"
  c_sleep :: Ptr CAlarm -> Int64 -> IO CInt

-- | A new alarm, not rung. It throws if the system gives no eventfd.
newAlarm :: IO Alarm
newAlarm = do
  p <- c_new
  when (p == nullPtr) (throwErrno "Haskoin.Store.Alarm.newAlarm")
  Alarm <$> newForeignPtr c_free p

-- | End the sleep on the alarm, or the next one at once if none is under
-- way. Rings that come before a sleep are one.
ring :: Alarm -> IO ()
ring (Alarm fp) = withForeignPtr fp c_ring

-- | Sleep so many microseconds, rounded up to a millisecond, or until the
-- alarm rings: whether it ended before its time. A signal ends it early
-- too, so a caller that has to sleep until a time looks at its clock
-- after it, and sleeps again if the time has not come.
sleepFor :: Alarm -> Int -> IO Bool
sleepFor (Alarm fp) us =
  withForeignPtr fp $ \p ->
    c_sleep p (fromIntegral (max 0 us)) >>= \case
      0 -> return False
      r | r == 1 || r == -1 -> return True
      _ -> throwErrno "Haskoin.Store.Alarm.sleepFor"
