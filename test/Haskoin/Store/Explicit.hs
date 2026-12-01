-- | A monad with an explicit state, for the tests that count what a
-- monadic function does without a monad transformer: a function from the
-- state before to a value and the state after, with its own instances.
module Haskoin.Store.Explicit
  ( Explicit (..),
    runExplicit,
    evalExplicit,
    execExplicit,
    getExplicit,
    modifyExplicit,
  )
where

-- | A computation that reads and writes a state of type @s@.
newtype Explicit s a = Explicit (s -> (a, s))

instance Functor (Explicit s) where
  fmap f (Explicit g) = Explicit $ \s -> let (a, s') = g s in (f a, s')

instance Applicative (Explicit s) where
  pure a = Explicit $ \s -> (a, s)
  Explicit f <*> Explicit g = Explicit $ \s ->
    let (h, s') = f s
        (a, s'') = g s'
     in (h a, s'')

instance Monad (Explicit s) where
  Explicit g >>= k = Explicit $ \s ->
    let (a, s') = g s
     in runExplicit (k a) s'

-- | Run a computation from a state: its value and the state at its end.
runExplicit :: Explicit s a -> s -> (a, s)
runExplicit (Explicit f) = f

-- | The value of a computation started in a state.
evalExplicit :: Explicit s a -> s -> a
evalExplicit m = fst . runExplicit m

-- | The state at the end of a computation started in a state.
execExplicit :: Explicit s a -> s -> s
execExplicit m = snd . runExplicit m

-- | The state now.
getExplicit :: Explicit s s
getExplicit = Explicit $ \s -> (s, s)

-- | Change the state, evaluating the new one at once.
modifyExplicit :: (s -> s) -> Explicit s ()
modifyExplicit f = Explicit $ \s -> let s' = f s in s' `seq` ((), s')
