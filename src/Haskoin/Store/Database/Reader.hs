-- |
-- Module      : Haskoin.Store.Database.Reader
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The reader of the store's folder ("Haskoin.Store.Database.Folder"): what
-- the queries of "Haskoin.Store.Database.Query" read, with the settings of
-- the store's answers and the memo of the addresses of xpubs.
--
-- A reader reads either the newest view of the folder at each call
-- ('Live'), or one view that does not change ('Fixed'): that of a request,
-- of the fleet, or of 'withSnapshotReader'. A stream of the queries (a
-- history, the coins of an address) reads one view for as long as it runs,
-- the pages of a query are all of one view, and a tx number means nothing
-- outside of its view. So those are refused on a 'Live' reader, loudly:
-- 'withFixed' gives the reader of one view to run them with.
module Haskoin.Store.Database.Reader
  ( -- * The reader
    DatabaseReader (..),
    Source (..),
    withStoreReader,
    readerOf,
    productionSpanBits,
    xpubGapInit,

    -- * Views
    withChain,
    fixedChain,
    withFixed,
    snapshotReader,
    withSnapshotReader,
    LiveStream (..),

    -- * Xpubs
    Derived (..),
    DerivedCache,
    derivedAddrs,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (Exception (..), throw)
import Data.IORef (IORef, newIORef)
import Data.Word (Word32)
import Haskoin (BlockHash, KnownChain, Net, Network)
import Haskoin.Store.BlockFiles (BlockReader)
import Haskoin.Store.Cores (Fan, newFan)
import Haskoin.Store.Data (XPubSpec)
import Haskoin.Store.Database.Chain (Chain)
import Haskoin.Store.Database.Derived (Derived (..), DerivedCache, derivedIn, newDerivedCache, xpubGapInit)
import Haskoin.Store.Database.Folder (Folder, FolderOptions, Held (..), withFolder, withHeld)
import Haskoin.Store.Database.Metrics (DataMetrics)
import Haskoin.Store.Database.Types (BlockFileVal)

-- | What a reader reads.
data Source (n :: Net)
  = -- | the newest view of the folder, taken at each call
    Live !Folder
  | -- | one view of it
    Fixed !(Held n)

-- | A reader of the store's folder.
data DatabaseReader (n :: Net) = DatabaseReader
  { -- | what it reads
    db :: !(Source n),
    -- | consecutive unused addresses after which xpub derivation stops
    maxGap :: !Word32,
    -- | unused addresses to look at for an xpub with no transactions
    initGap :: !Word32,
    -- | the most addresses of an xpub that a request reads, of both chains,
    -- used and unused; 0 for no limit ('Haskoin.Store.Common.scanXPubBals').
    -- The reader opens with none; the store sets its own
    -- ('Haskoin.Store.Manager.Config.StoreConfig')
    maxAddrs :: !Word32,
    -- | network constants
    net :: !(Network n),
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe DataMetrics),
    -- | addresses derived from recently queried xpubs
    derived :: !(IORef (DerivedCache n)),
    -- | where raw blocks and undo records are read, once opened: the
    -- node's block files, which the store only reads
    -- ("Haskoin.Store.BlockFiles", @docs\/shared-files.md@); 'Nothing'
    -- before, and for the tests that do without them
    blockFiles :: !(Maybe (BlockReader n)),
    -- | where a block is now, asked when the bytes at the places that the
    -- folder recorded for it are not the block: the node's files may have
    -- changed under the store (@docs\/shared-files.md@). The follower
    -- answers it ("Haskoin.Store.Follower.followerRelocate"); until then,
    -- the answer is that the block is not in the files. A place it finds is
    -- kept in memory only
    relocate :: !(IORef (BlockHash -> IO (Maybe BlockFileVal))),
    -- | bits of the number of a transaction that its row of the history
    -- of an address leaves out: a row holds the entries of @2^spanBits@
    -- numbers, its span. 'productionSpanBits' wherever the store opens a
    -- folder; the tests set fewer, so that a few blocks cross spans
    spanBits :: !Int,
    -- | the threads that read lists for requests, on the cores that are
    -- free: one count for all that read the folder, so that the lists of
    -- many clients do not take more threads than there are cores
    fan :: !Fan
  }

-- | The span of a row of the history of an address in the folders that the
-- store makes: @2^16@ numbers.
productionSpanBits :: Int
productionSpanBits = 16

-- | A 'Live' reader of an open folder, with the gap of xpubs, the span
-- bits and the metrics given.
readerOf :: Network n -> Word32 -> Int -> Maybe DataMetrics -> Folder -> IO (DatabaseReader n)
readerOf net gap spanBits metrics folder = do
  derived <- newDerivedCache
  relocate <- newIORef (\_ -> return Nothing)
  fan <- newFan =<< getNumCapabilities
  return
    DatabaseReader
      { db = Live folder,
        maxGap = gap,
        initGap = xpubGapInit,
        maxAddrs = 0,
        net,
        metrics,
        derived,
        blockFiles = Nothing,
        relocate,
        spanBits,
        fan
      }

-- | Open the folder in a directory, made if missing, and run an action
-- with a 'Live' reader of it, with 'productionSpanBits'. Arguments: the
-- network, whether it has CashTokens, the gap of xpubs, the directory, the
-- settings of the folder and the metrics.
withStoreReader ::
  Network n ->
  Bool ->
  Word32 ->
  FilePath ->
  FolderOptions ->
  Maybe DataMetrics ->
  (DatabaseReader n -> IO a) ->
  IO a
withStoreReader net cashTokens gap dir opts metrics action =
  withFolder dir cashTokens opts $ \folder ->
    readerOf net gap productionSpanBits metrics folder >>= action

-- | Run an action with the chain that a reader reads: that of its view, or
-- of the newest view of the folder for this call only.
withChain :: DatabaseReader n -> (Chain n -> IO a) -> IO a
withChain r f = case r.db of
  Fixed held -> f held.chain
  Live folder -> withHeld folder r.net r.spanBits r.metrics (f . (.chain))

-- | The chain of a reader of one view, for a stream that reads it for as
-- long as it runs, pages, or a query of tx numbers. A 'Live' reader throws
-- t'LiveStream', naming what asked.
fixedChain :: String -> DatabaseReader n -> Chain n
fixedChain what r = case r.db of
  Fixed held -> held.chain
  Live _ -> throw (LiveStream what)

-- | A stream, pages or a query of tx numbers asked of a reader of the
-- newest view, which has no one view for them: a fault of the caller, which
-- should have taken one with 'withFixed'.
newtype LiveStream = LiveStream String
  deriving (Show)

instance Exception LiveStream where
  displayException (LiveStream what) =
    "A read of the database (" <> what <> ") was asked of a live reader: it needs one view (withFixed)"

-- | Run an action with a reader of one view: the reader itself if it reads
-- one, or one of the newest view of the folder, released when the action
-- returns. The reader must not be used after that.
withFixed :: DatabaseReader n -> (DatabaseReader n -> IO a) -> IO a
withFixed r action = case r.db of
  Fixed _ -> action r
  Live folder -> withHeld folder r.net r.spanBits r.metrics $ \held -> action r {db = Fixed held}

-- | A reader of one view, with the settings of another reader.
snapshotReader :: DatabaseReader n -> Held n -> DatabaseReader n
snapshotReader r held = r {db = Fixed held}

-- | Run an action with a reader of the folder as it is now, for reads that
-- must see one moment: 'withFixed'.
withSnapshotReader :: DatabaseReader n -> (DatabaseReader n -> IO a) -> IO a
withSnapshotReader = withFixed

-- | Addresses of an xpub, from the memo of the reader or a new lazy
-- derivation.
derivedAddrs :: (KnownChain n) => DatabaseReader n -> XPubSpec -> IO (Derived n)
derivedAddrs r = derivedIn r.net r.derived
