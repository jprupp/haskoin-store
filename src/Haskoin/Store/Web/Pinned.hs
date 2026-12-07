-- |
-- Module      : Haskoin.Store.Web.Pinned
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The one state that a request answers from, as one value: t'Pinned'.
--
-- = Why one value
--
-- A store answers a request from the fleet tip: its view of its database
-- at that block, the shared pool in Redis at the version published with
-- that tip, and the cache of extended keys at the same version
-- (@docs\/one-fleet.md@, "One state for a request"). An answer that read
-- one thing of that state and another of the store as it is now would mix
-- two moments, and differ from store to store: heights from the node,
-- searches by time over the live database, or double-spend proofs as the
-- keeper wrote them last would all do that.
--
-- So a handler gets the state as one value, made in one place
-- (@withPinned@ of "Haskoin.Store.Web"), and has no other way to read:
-- the state of the web server that it gets besides
-- ('Haskoin.Store.Web.State.WebState') holds settings, metrics and the
-- send to the node, and no database, no Redis, no fleet. The
-- modules of the handlers import none of the modules that could read one,
-- which a test checks (@Haskoin.Store.Web.PinnedSpec@). A new handler
-- reads the pinned state because nothing else is in reach.
--
-- A type class over a monad of the request would do the same with more
-- machinery, and a reader monad would hide what a handler reads; a record
-- passed as an argument says it in the type of every handler.
module Haskoin.Store.Web.Pinned
  ( Pinned (..),
    ProofReads (..),
    requestBlock,
    Once,
    newOnce,
    once,
  )
where

import Control.Exception (throwIO)
import Data.Aeson qualified as A
import Data.Dynamic (Dynamic, fromDynamic, toDyn)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Typeable (Typeable)
import Haskoin (BlockHash, blockHashToHex)
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Data (BlockData)
import Haskoin.Store.Web.Admission (Aside)
import Haskoin.Store.XPub.Service (XPubs)
import Haskoin.Store.XPub.Service qualified as Door

-- | The state that one request answers from, and the ways it has to do
-- what it does once.
data Pinned = Pinned
  { -- | the block of the fleet tip that the request took: its view of the
    -- database is at this block
    block :: !BlockHash,
    -- | the queries of the request: its view of the database, with the
    -- pool at the version of its pin on top, and the cache of extended
    -- keys in front ('Haskoin.Store.Web.State.xpubQuery')
    query :: !StoreRead,
    -- | the same queries without the cache of extended keys
    direct :: !StoreRead,
    -- | the reads of the cache of extended keys at the pin, each key of one
    -- version of its entry, and the check that ends them
    reading :: !Door.Session,
    -- | the indexer of extended keys, to ask for a key that the cache does
    -- not have, or to delete one: what it builds is read through
    -- 'reading', at the pin. 'Nothing' for a store without a fleet
    door :: !(Maybe XPubs),
    -- | how the request steps aside from its slot while it waits for the
    -- indexer ("Haskoin.Store.Web.Admission")
    aside :: !Aside,
    -- | the double-spend proofs of the pool
    proofs :: !ProofReads,
    -- | the effect of a write, done once in the request however many times
    -- it is answered ('once')
    effect :: !Once
  }

-- | The double-spend proofs of Bitcoin Cash Node that the keeper keeps in
-- Redis. They are read as the keeper wrote them last, not at the version
-- of the pin (@docs\/fleet-mempool.md@, "Weak points"): no answer combines
-- them with what the pool has, so no answer mixes two moments of the pool.
data ProofReads = ProofReads
  { -- | the ids of the proofs
    ids :: !(IO [Text]),
    -- | a proof as JSON, by its id or by that of a transaction it names
    proof :: !(Text -> IO (Maybe A.Value))
  }

-- | The block that a request answers from: the block of its pin, the
-- fleet tip that it took, read in its view. A height or a newest block
-- that an answer gives is this one, never the newest block of the store
-- or of its node, which may be ahead of the fleet: the answer would then
-- mix two blocks, and differ from store to store. A view is taken of a
-- block that the store imported, so it always has it; one that does not
-- is a fault of the store, and the request fails with it.
requestBlock :: Pinned -> IO BlockData
requestBlock p =
  p.query.getBlock p.block >>= \case
    Just b -> return b
    Nothing ->
      throwIO . userError $
        "The view of the database that the request reads lacks its block " <> show (blockHashToHex p.block)

-- | The side effect of a write, done at most once in a request, however
-- many times the request is answered.
--
-- A request whose read found the fleet tip moved, or an entry of the
-- cache of xpubs changed, is answered again from the start
-- (@sharedW@ of "Haskoin.Store.Web"). That is right for a read, which
-- reads the same state again, and wrong for a write, whose effect is not
-- in any state: a transaction given to the node twice. So a route that
-- writes (@POST \/transactions@, @DELETE \/xpub@) does its effect through
-- the t'Once' of its request, which the web server makes before the
-- first answer and keeps for the others ('once'). The second answer of a
-- request has the result of the first effect, and does nothing.
--
-- It holds by construction, wherever the replay comes from: the effect
-- is behind the t'Once', not behind the order of two lines of a handler.
newtype Once = Once (IORef OnceState)

-- | Where the effect of a t'Once' is.
data OnceState
  = -- | not begun
    NotBegun
  | -- | begun, and not ended: it threw, or runs
    Begun
  | -- | ended, with its result
    Ended !Dynamic

-- | A t'Once' whose effect has not begun, for a new request.
newOnce :: IO Once
newOnce = Once <$> newIORef NotBegun

-- | Do an effect once in a request, through its t'Once': the first time,
-- run it and keep its result; after that, give the result kept. An effect
-- that began and did not end, because it threw, is not begun again, and
-- the request fails: whether it was done is not known, and doing it twice
-- is what this is there to prevent.
once :: (Typeable a) => Once -> IO a -> IO a
once (Once ref) action =
  readIORef ref >>= \case
    NotBegun -> do
      writeIORef ref Begun
      x <- action
      writeIORef ref (Ended (toDyn x))
      return x
    Ended d -> case fromDynamic d of
      Just x -> return x
      Nothing -> throwIO (userError "A write of a request gave a result of another type when answered again")
    Begun -> throwIO (userError "A write of a request began and did not end: it is not done again")
