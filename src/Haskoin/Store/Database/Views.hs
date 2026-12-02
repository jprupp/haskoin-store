-- |
-- Module      : Haskoin.Store.Database.Views
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The database as it was at each of its recent blocks: a RocksDB snapshot
-- for each, kept until it is no longer needed. The member of the fleet
-- keeps them ("Haskoin.Store.Fleet.Member"), and a request is answered from
-- the one at the fleet tip (@docs\/one-fleet.md@).
--
-- = Why
--
-- Stores that share a Redis all answer from one block, the fleet tip
-- ("Haskoin.Store.Fleet"), which is usually not the newest block that a
-- store has: the tip waits for the slowest store. So a store has to be able
-- to answer from a block that it has already built on, and a snapshot is how
-- RocksDB gives the database as it was. A snapshot cannot be taken of the
-- past, only of the present, so the store takes one as each block is
-- imported and keeps it.
--
-- = Letting go
--
-- RocksDB holds on to every version of a key that a snapshot can see, so
-- snapshots are let go as soon as the rules of the fleet allow ('keepViews').
-- A request may be reading through one at that moment. Releasing it then
-- would hand RocksDB freed memory, so each view counts its readers, and one
-- that is let go while it is read is released when the last reader is done.
-- That count is a pure machine of its own, whose types keep it from going
-- below zero or leaving a doomed view with no reader
-- ("Haskoin.Store.Database.Views.Readers").
--
-- = The settled files of a view
--
-- A view names the generation of the settled files that its snapshot
-- holds (@docs\/tip-layer.md@): a request reads that key through its view
-- ('Haskoin.Store.Database.Query.getSettled') and reads the files of that
-- generation. 'takeView' notes it, and 'retiredGenerations' says which
-- generations no view names any more, so that whoever folds deletes
-- their files then and not before.
--
-- The blocks can be of any type that can be compared, as in
-- "Haskoin.Store.Fleet".
module Haskoin.Store.Database.Views
  ( Views,
    newViews,
    closeViews,
    takeView,
    heldViews,
    keepViews,
    withViewAt,
    namedGenerations,
    retiredGenerations,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, newTVarIO, readTVarIO, stateTVar)
import Control.Exception (mask_)
import Control.Monad (forM_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word64)
import Database.RocksDB (DB, Snapshot, createSnapshot, releaseSnapshot)
import Haskoin.Store.Database.Query (getSettled)
import Haskoin.Store.Database.Reader (DatabaseReader (..), snapshotReader)
import Haskoin.Store.Database.Types (SettledVal (..))
import Numeric.Natural (Natural)
import Haskoin.Store.Database.Views.Readers qualified as R
import Haskoin.Store.Exception (bracket)

-- | The views of a database, by block.
data Views b = Views
  { reader :: !DatabaseReader,
    held :: !(TVar (R.Views b Held))
  }

-- | A snapshot of the database, with the generation of the settled files
-- that it names: 'Nothing' for a database that holds the whole chain.
data Held = Held
  { snapshot :: !(DB, Snapshot),
    generation :: !(Maybe Word64)
  }

-- | No views yet, of a database.
newViews :: DatabaseReader -> IO (Views b)
newViews reader = Views reader <$> newTVarIO Map.empty

-- | Take a view of the database as it is now, for a block. The caller must
-- be the one that writes to the database, between the import of that block
-- and its next write, so that the view is of that block and nothing else.
-- A view that the block already has is kept, and is no longer to be
-- released: a block that comes back after a reorganisation is the same
-- block ('Haskoin.Store.Database.Views.Readers.took').
takeView :: (Ord b) => Views b -> b -> IO ()
takeView views block = mask_ $ do
  snapshot <- createSnapshot views.reader.db
  settled <- snapshotReader views.reader (fst snapshot) >>= getSettled
  let fresh = Held {snapshot, generation = (.generation) <$> settled}
  spare <- atomically . stateTVar views.held $ R.took block fresh
  forM_ spare (releaseSnapshot . (.snapshot))

-- | The blocks that there is a view of and that is not on its way out.
heldViews :: Views b -> IO [b]
heldViews views = R.held <$> readTVarIO views.held

-- | Let go of every view but those of the blocks that a transaction gives.
-- A view that is being read is released when its last reader is done, and
-- counts as gone from now on ('Haskoin.Store.Database.Views.Readers.letGo').
--
-- The blocks to keep are read in the same transaction that lets the others
-- go, so that two threads that prune at once cannot let go of a view on
-- the strength of what one of them read before the other changed it. A
-- list read before the transaction, as this once took, could miss a block
-- whose view another thread took in between, and let it go.
keepViews :: (Ord b) => Views b -> STM [b] -> IO ()
keepViews views keep = mask_ $ do
  free <- atomically $ do
    blocks <- keep
    stateTVar views.held $ R.letGo (`elem` blocks)
  forM_ free (releaseSnapshot . (.snapshot))

-- | Run an action with the database as it was at a block, if there is a
-- view of it: a reader whose every read goes through the snapshot. The
-- reader must not be used after the action returns. The count of readers
-- is 'Haskoin.Store.Database.Views.Readers.enter' and 'Haskoin.Store.Database.Views.Readers.leave'.
withViewAt :: (Ord b) => Views b -> b -> (DatabaseReader -> IO a) -> IO (Maybe a)
withViewAt views block action = bracket enter leave (mapM run)
  where
    enter = atomically . stateTVar views.held $ \m -> case R.enter block m of
      Just (taken, m') -> (Just taken, m')
      Nothing -> (Nothing, m)
    run taken = snapshotReader views.reader (fst taken.snapshot) >>= action
    leave Nothing = return ()
    leave (Just _) = do
      free <- atomically . stateTVar views.held $ R.leave block
      forM_ free (releaseSnapshot . (.snapshot))

-- | How many views name each generation of the settled files: the
-- reference count of its files ('Haskoin.Store.Database.Views.Readers.named').
namedGenerations :: Views b -> IO (Map (Maybe Word64) Natural)
namedGenerations views = R.named (.generation) <$> readTVarIO views.held

-- | The generations whose files can be deleted now, of those that have
-- files, given the current one: those that no view names
-- ('Haskoin.Store.Database.Views.Readers.retire'). The caller is the one
-- that writes to the database, as for 'takeView': a view taken after
-- this names the current generation, which is never given.
retiredGenerations :: Views b -> Word64 -> Set Word64 -> IO (Set Word64)
retiredGenerations views current files = do
  held <- readTVarIO views.held
  let (gone, _) = R.retire (.generation) (Just current) (Set.map Just files) held
  return (Set.fromList (catMaybes (Set.toList gone)))

-- | Release every view. None may be in use.
closeViews :: Views b -> IO ()
closeViews views = mask_ $ do
  m <- atomically (stateTVar views.held (,Map.empty))
  forM_ m (releaseSnapshot . (.snapshot) . R.snapshotOf)
