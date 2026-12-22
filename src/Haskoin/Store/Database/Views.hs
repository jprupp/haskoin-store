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
-- = The chain in memory
--
-- Each view holds the main chain of its snapshot as a table
-- ("Haskoin.Store.Database.Rocks.BlockTable"), made from the snapshot itself
-- when the view is taken, so that a request that reads through the view
-- finds its blocks in memory, and finds the same blocks there as in the
-- snapshot. The table of the last view taken is kept to make the next
-- one, which shares all but its newest rows with it
-- ("Haskoin.Store.Database.Rocks.BlockTable.Sync").
--
-- The blocks can be of any type that can be compared, as in
-- "Haskoin.Store.Fleet".
module Haskoin.Store.Database.Views
  ( Views,
    newViews,
    takeView,
    heldViews,
    hasView,
    keepViews,
    withViewAt,
  )
where

import Control.Concurrent.STM (STM, TVar, atomically, newTVarIO, readTVar, readTVarIO, stateTVar)
import Control.Exception (mask_, onException)
import Control.Monad (forM_)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Database.RocksDB (DB, Snapshot, createSnapshot, releaseSnapshot)
import Haskoin.Network.Data (Net)
import Haskoin.Store.Database.Rocks.BlockTable (BlockTable, emptyTable)
import Haskoin.Store.Database.Rocks.BlockTable.Sync (syncTable)
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), snapshotReader)
import Haskoin.Store.Database.Views.Readers qualified as R
import Haskoin.Store.Exception (bracket)

-- | The views of a database, by block.
data Views (n :: Net) b = Views
  { reader :: !(DatabaseReader n),
    held :: !(TVar (R.Views b Held)),
    -- | the table of the last view taken, written only by 'takeView'
    latest :: !(IORef BlockTable)
  }

-- | A snapshot of the database, with its main chain.
data Held = Held
  { snapshot :: !(DB, Snapshot),
    chain :: !BlockTable
  }

-- | No views yet, of a database.
newViews :: DatabaseReader n -> IO (Views n b)
newViews reader = Views reader <$> newTVarIO Map.empty <*> newIORef emptyTable

-- | Take a view of the database as it is now, for a block. The caller must
-- be the one that writes to the database, between the import of that block
-- and its next write, so that the view is of that block and nothing else.
-- A view that the block already has is kept, and is no longer to be
-- released: a block that comes back after a reorganisation is the same
-- block ('Haskoin.Store.Database.Views.Readers.took').
takeView :: (Ord b) => Views n b -> b -> IO ()
takeView views block = mask_ $ do
  snapshot <- createSnapshot views.reader.db
  table <-
    ( do
        r <- snapshotReader views.reader (fst snapshot)
        old <- readIORef views.latest
        syncTable r old
    )
      `onException` releaseSnapshot snapshot
  writeIORef views.latest table
  let fresh = Held {snapshot, chain = table}
  spare <- atomically . stateTVar views.held $ R.took block fresh
  forM_ spare (releaseSnapshot . (.snapshot))

-- | The blocks that there is a view of and that is not on its way out.
heldViews :: Views n b -> IO [b]
heldViews views = R.held <$> readTVarIO views.held

-- | Whether there is a view of a block that is not on its way out, in a
-- transaction: what a request that waits for its store to import the
-- block of the fleet tip waits on
-- ("Haskoin.Store.Fleet.Member", @memberAwaitTip@). A view is taken right
-- after its block is imported ('takeView'), so the import wakes it.
hasView :: (Ord b) => Views n b -> b -> STM Bool
hasView views block = elem block . R.held <$> readTVar views.held

-- | Let go of every view but those of the blocks that a transaction gives.
-- A view that is being read is released when its last reader is done, and
-- counts as gone from now on ('Haskoin.Store.Database.Views.Readers.letGo').
--
-- The blocks to keep are read in the same transaction that lets the others
-- go, so that two threads that prune at once cannot let go of a view on
-- the strength of what one of them read before the other changed it. A
-- list read before the transaction could miss a block
-- whose view another thread took in between, and let it go.
keepViews :: (Ord b) => Views n b -> STM [b] -> IO ()
keepViews views keep = mask_ $ do
  free <- atomically $ do
    blocks <- keep
    stateTVar views.held $ R.letGo (`elem` blocks)
  forM_ free (releaseSnapshot . (.snapshot))

-- | Run an action with the database as it was at a block, if there is a
-- view of it: a reader whose every read goes through the snapshot. The
-- reader must not be used after the action returns. The count of readers
-- is 'Haskoin.Store.Database.Views.Readers.enter' and 'Haskoin.Store.Database.Views.Readers.leave'.
withViewAt :: (Ord b) => Views n b -> b -> (DatabaseReader n -> IO a) -> IO (Maybe a)
withViewAt views block action = bracket enter leave (mapM run)
  where
    enter = atomically . stateTVar views.held $ \m -> case R.enter block m of
      Just (taken, m') -> (Just taken, m')
      Nothing -> (Nothing, m)
    run taken = snapshotReader views.reader (fst taken.snapshot) >>= \r -> action r {table = Just taken.chain}
    leave Nothing = return ()
    leave (Just _) = do
      free <- atomically . stateTVar views.held $ R.leave block
      forM_ free (releaseSnapshot . (.snapshot))
