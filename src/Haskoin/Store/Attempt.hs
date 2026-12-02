-- |
-- Module      : Haskoin.Store.Attempt
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A sequence of steps in 'IO', each of which may fail with a value of one
-- type, the first failure ending the sequence. The bootstrap and the first
-- build are such sequences: each step reads or writes files, and a failure
-- is a report for the operator, not an exception.
--
-- It is a plain @IO (Either e a)@ with its own instances, and not a stack
-- of monad transformers: the store uses no transformer but conduit's. It is
-- not a general tool. It does not catch exceptions of 'IO'; a step that
-- must turn one into a failure does so itself ('attempt').
module Haskoin.Store.Attempt
  ( Attempt,
    runAttempt,
    attempt,
    io,
    failWith,
    orFail,
    mapFailure,
  )
where

-- | Steps in 'IO' that may fail with an @e@.
newtype Attempt e a = Attempt (IO (Either e a))

instance Functor (Attempt e) where
  fmap f (Attempt a) = Attempt (fmap (fmap f) a)

instance Applicative (Attempt e) where
  pure = Attempt . pure . Right
  Attempt f <*> Attempt a =
    Attempt $
      f >>= \case
        Left e -> pure (Left e)
        Right g -> fmap (fmap g) a

instance Monad (Attempt e) where
  Attempt a >>= k =
    Attempt $
      a >>= \case
        Left e -> pure (Left e)
        Right x -> let Attempt b = k x in b

-- | Run the steps: what they did, or the first failure.
runAttempt :: Attempt e a -> IO (Either e a)
runAttempt (Attempt a) = a

-- | A step that gives its own result or failure.
attempt :: IO (Either e a) -> Attempt e a
attempt = Attempt

-- | A step that cannot fail.
io :: IO a -> Attempt e a
io = Attempt . fmap Right

-- | Fail, which ends the steps.
failWith :: e -> Attempt e a
failWith = Attempt . pure . Left

-- | A value that is known, or the failure that it is.
orFail :: Either e a -> Attempt e a
orFail = Attempt . pure

-- | Give another type to the failure of steps.
mapFailure :: (e -> f) -> Attempt e a -> Attempt f a
mapFailure f (Attempt a) = Attempt (fmap (either (Left . f) Right) a)
