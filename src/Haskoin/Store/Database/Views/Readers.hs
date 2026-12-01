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
-- = Proved
--
-- The refinement types in the comments that start with @{-\@@ state the
-- rules, and Liquid Haskell checks them (@scripts\/liquid.sh@,
-- @docs\/coverage.md@), for every view and every order of calls:
--
-- * __The count is never below zero.__
-- * __A doomed view always has a reader.__ So a view that is let go is
--   either released at once or has a reader that will release it: none
--   is left doomed with nobody to release it, which would keep its
--   snapshot for ever.
-- * __A snapshot is handed back for release only when nobody reads it__:
--   by 'letGo', of a view with no reader, or by 'leave', for the last
--   reader of a doomed view.
-- * __'enter' counts one reader more, and 'leave' one less__, or
--   releases.
--
-- A snapshot that is handed back is the one of the block that the same
-- call takes out of the map, or, in 'took', the fresh one that the call
-- does not put in it. So a snapshot is released once: by construction,
-- since each function here gives the map and what to release together,
-- in one transaction. Liquid Haskell does not look into "Data.Map" here:
-- what is proved holds of every view in the map, whatever the map did,
-- because it is a property of the type of a view.
--
-- 'leave' of a view with no reader leaves it as it is. Through
-- 'Haskoin.Store.Database.Views.withViewAt', which enters before it
-- leaves, that does not happen; the code before this module would have
-- counted minus one reader there, and the proof does not allow it.
module Haskoin.Store.Database.Views.Readers
  ( View (..),
    readersOf,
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

-- | A snapshot of any type, the number of requests that read through it,
-- and whether it is doomed: to be released by its last reader.
{-@ data View s = View
      { snapshot :: s,
        readers :: Nat,
        doomed :: {d:Bool | d => readers > 0}
      } @-}
--
-- The count is not unpacked into the constructor (@NOUNPACK@): with
-- optimisation GHC would, and Liquid Haskell 0.9.12 cannot match a
-- constructor whose fields GHC unpacked with its refinement.
data View s = View
  { snapshot :: !s,
    readers :: {-# NOUNPACK #-} !Int,
    doomed :: !Bool
  }
  deriving (Eq, Show)

-- | The number of readers of a view, for the refinement types.
{-@ measure readersOf @-}
readersOf :: View s -> Int
readersOf (View _ n _) = n

-- | The views of a database, by block.
type Views b s = Map b (View s)

-- | A view taken for a block, with a fresh snapshot. A view that the
-- block already has is kept, and is no longer doomed: a block that comes
-- back after a reorganisation is the same block. The fresh snapshot is
-- then given back, to release.
took :: (Ord b) => b -> s -> Views b s -> (Maybe s, Views b s)
took block fresh views = case Map.lookup block views of
  Just old -> (Just fresh, Map.insert block (revived old) views)
  Nothing -> (Nothing, Map.insert block (View fresh 0 False) views)

-- | A view that is not doomed any more.
{-@ revived :: v:View s -> {w:View s | readersOf w == readersOf v} @-}
revived :: View s -> View s
revived (View s n _) = View s n False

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
{-@ doom :: v:View s -> Either ({x:s | readersOf v == 0}) ({w:View s | readersOf w == readersOf v}) @-}
doom :: View s -> Either s (View s)
doom (View s n _)
  | n == 0 = Left s
  | otherwise = Right (View s n True)

-- | One reader more for the view of a block, and its snapshot to read
-- through, if there is a view of the block that is not doomed.
enter :: (Ord b) => b -> Views b s -> Maybe (s, Views b s)
enter block views = case Map.lookup block views >>= join of
  Just (s, view) -> Just (s, Map.insert block view views)
  Nothing -> Nothing

-- | A reader joins a view that is not doomed.
{-@ join :: v:View s -> Maybe (s, {w:View s | readersOf w == readersOf v + 1}) @-}
join :: View s -> Maybe (s, View s)
join (View s n d)
  | d = Nothing
  | otherwise = Just (s, View s (n + 1) False)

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
{-@ part :: v:View s -> Either ({x:s | readersOf v == 1})
                               ({w:View s | (readersOf v > 0 => readersOf w == readersOf v - 1)
                                            && (readersOf v == 0 => readersOf w == 0)}) @-}
part :: View s -> Either s (View s)
part (View s n d)
  | n == 0 = Right (View s 0 d)
  | n == 1 && d = Left s
  | otherwise = Right (View s (n - 1) d)

-- | The blocks that there is a view of and that are not doomed.
held :: Views b s -> [b]
held views = Map.keys (Map.filter (\(View _ _ d) -> not d) views)
