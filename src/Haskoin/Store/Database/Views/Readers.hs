-- |
-- Module      : Haskoin.Store.Database.Views.Readers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The count of the readers of each view of the database, and when a view
-- is to be released: the pure part of "Haskoin.Store.Database.Views",
-- which keeps the map of views in one transactional variable and calls
-- these functions on it, in one STM transaction each.
--
-- = The problem
--
-- A view is a RocksDB snapshot. Releasing one hands its memory back to
-- RocksDB, so a snapshot released while a request reads through it is a
-- read of freed memory, and one never released keeps every old version
-- of every key it can see, for as long as the store runs. A view can be
-- let go ('letGo') while requests read it, so each view counts its
-- readers, and one that is let go while it is read is /doomed/: the last
-- of its readers releases it.
--
-- = What holds, and how
--
-- * __The count is never below zero__: by type. It is a 'Natural', and it
--   is made one less only where it is known to be above zero, by a match.
-- * __A doomed view always has a reader__: by type. A view is 'Live' or
--   'Doomed', and a doomed view keeps the number of its readers
--   __beyond the first__: it cannot be written with none. So a view that is let go
--   is either released at once or has a reader that will release it, and
--   none is left doomed with nobody to release it, which would keep its
--   snapshot for ever.
-- * __A snapshot is handed back for release only when nobody reads it__:
--   by 'letGo', of a view with no reader, or by 'leave', for the last
--   reader of a doomed view. A property of
--   @Haskoin.Store.Database.Views.ReadersSpec@, over random runs.
-- * __'enter' counts one reader more, and 'leave' one less__, or
--   releases: a property of the same spec, which compares each count with
--   the requests that read.
--
-- A snapshot that is handed back is the one of the block that the same
-- call takes out of the map, or, in 'took', the fresh one that the call
-- does not put in it. So a snapshot is released once: by construction,
-- since each function here gives the map and what to release together,
-- in one transaction.
--
-- 'leave' of a view with no reader leaves it as it is. Through
-- 'Haskoin.Store.Database.Views.withViewAt', which enters before it
-- leaves, that does not happen; the code before this module would have
-- counted minus one reader there, which the type of the count does not
-- allow.
module Haskoin.Store.Database.Views.Readers
  ( View (..),
    snapshotOf,
    readersOf,
    isDoomed,
    Views,
    took,
    letGo,
    enter,
    leave,
    held,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Numeric.Natural (Natural)

-- | A snapshot of any type, with the requests that read through it.
data View s
  = -- | a view that requests may enter, with the number of its readers
    Live !s !Natural
  | -- | a view that was let go while it was read, to be released by its
    -- last reader, with the number of its readers beyond the first: it
    -- has one at least
    Doomed !s !Natural
  deriving (Eq, Show)

-- | The snapshot of a view.
snapshotOf :: View s -> s
snapshotOf (Live s _) = s
snapshotOf (Doomed s _) = s

-- | The number of readers of a view.
readersOf :: View s -> Natural
readersOf (Live _ n) = n
readersOf (Doomed _ others) = others + 1

-- | Whether a view is doomed.
isDoomed :: View s -> Bool
isDoomed (Live _ _) = False
isDoomed (Doomed _ _) = True

-- | The views of a database, by block.
type Views b s = Map b (View s)

-- | A view taken for a block, with a fresh snapshot. A view that the
-- block already has is kept, and is no longer doomed: a block that comes
-- back after a reorganisation is the same block. The fresh snapshot is
-- then given back, to release.
took :: (Ord b) => b -> s -> Views b s -> (Maybe s, Views b s)
took block fresh views = case Map.lookup block views of
  Just old -> (Just fresh, Map.insert block (Live (snapshotOf old) (readersOf old)) views)
  Nothing -> (Nothing, Map.insert block (Live fresh 0) views)

-- | Let go of every view but those of the blocks to keep: the snapshots
-- of those that nobody reads, to release now, and the views left, in
-- which those that are read are doomed.
letGo :: (b -> Bool) -> Views b s -> ([s], Views b s)
letGo stays views = (Map.elems free, kept)
  where
    (free, kept) = Map.mapEitherWithKey one views
    one block view
      | stays block = Right view
      | otherwise = doom view

-- | A view that is let go: its snapshot, to release, if nobody reads it,
-- and otherwise the view, doomed.
doom :: View s -> Either s (View s)
doom (Live s 0) = Left s
doom (Live s n) = Right (Doomed s (n - 1))
doom v@(Doomed _ _) = Right v

-- | One reader more for the view of a block, and its snapshot to read
-- through, if there is a view of the block that is not doomed.
enter :: (Ord b) => b -> Views b s -> Maybe (s, Views b s)
enter block views = case Map.lookup block views of
  Just (Live s n) -> Just (s, Map.insert block (Live s (n + 1)) views)
  Just (Doomed _ _) -> Nothing
  Nothing -> Nothing

-- | One reader less for the view of a block: the snapshot to release, if
-- that was the last reader of a doomed view, which then leaves the map.
leave :: (Ord b) => b -> Views b s -> (Maybe s, Views b s)
leave block views = case Map.lookup block views of
  Just view -> case part view of
    Left s -> (Just s, Map.delete block views)
    Right rest -> (Nothing, Map.insert block rest views)
  Nothing -> (Nothing, views)

-- | A reader leaves a view: the snapshot, if it was the last reader of a
-- doomed view, or else the view with one reader less. A view that has no
-- reader is left as it is.
part :: View s -> Either s (View s)
part v@(Live _ 0) = Right v
part (Live s n) = Right (Live s (n - 1))
part (Doomed s 0) = Left s
part (Doomed s others) = Right (Doomed s (others - 1))

-- | The blocks that there is a view of and that are not doomed.
held :: Views b s -> [b]
held views = Map.keys (Map.filter (not . isDoomed) views)
