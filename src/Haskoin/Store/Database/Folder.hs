-- |
-- Module      : Haskoin.Store.Database.Folder
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store's folder of flat files: the handle of the library
-- ("Sediment") with the tables of "Haskoin.Store.Database.Schema", and
-- what the store keeps beside it in memory: the records of the blocks of
-- the last view taken, to make those of the next one, and the blocks that
-- this process took back.
--
-- A t'Held' is one view of the folder with its t'Chain': what the reads of
-- "Haskoin.Store.Database.Chain" read. A view does not change. It keeps
-- its files open until it is released ('releaseHeld'), even when a fold
-- has replaced them since.
--
-- = Changes
--
-- 'pushStep' puts the step of one block on top of the recent layer, and
-- 'rollbackTo' drops the steps above a block. Neither writes a file. The
-- fold, which moves the oldest steps to the files, runs in a thread of its
-- own ('withFolder') after each push that may make one due.
--
-- = Blocks taken back
--
-- A block that 'rollbackTo' drops is kept, with the ids of its
-- transactions, as a t'LeftBlock' of every view taken after it, until it
-- is pushed again or is more than 'keepSteps' heights below the newest
-- block. It is lost at a restart, as a bootstrapped database had none.
module Haskoin.Store.Database.Folder
  ( -- * The folder
    Folder (..),
    FolderOptions (..),
    storeOptions,
    keepSteps,
    withFolder,
    FolderFailure (..),

    -- * Views
    Held (..),
    takeHeld,
    releaseHeld,
    withHeld,
    chainViewOf,

    -- * Changes
    pushStep,
    rollbackTo,
    settledStep,

    -- * Beside the steps
    setTag,
    ownTag,
    movePlaces,
    movedPlaces,
  )
where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Concurrent.STM
  ( TMVar,
    TVar,
    atomically,
    modifyTVar',
    newEmptyTMVarIO,
    newTVarIO,
    readTVarIO,
    takeTMVar,
    tryPutTMVar,
  )
import Control.Exception (Exception (..), mask_, throwIO)
import Control.Monad (forM_, forever, void, when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Haskoin (BlockHash, Network)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Codec (encodeSmall)
import Haskoin.Store.Database.Blocks (Blocks)
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Chain (Chain, ChainView (..), LeftBlock (..), chainWith, readBlocks)
import Haskoin.Store.Database.Metrics (DataMetrics)
import Haskoin.Store.Database.Schema (Name, storeVersion, tables, tokensName, versionTag)
import Haskoin.Store.Database.Types (BlockFileVal)
import Haskoin.Store.Exception (bracket, onException)
import Sediment (Options (..), Sediment, Step (..), StepId (..))
import Sediment qualified as S
import Sediment.Handle (Opened (..), View (..))
import Sediment.Manifest.Typed (Manifest (..))
import Sediment.Seeded (keyed128)

-- | The settings of a folder: the steps that a fold leaves in the layer
-- (the deepest reorganisation the store takes without a rebuild), the
-- steps above those that make a fold due, and the bytes of a recent tier
-- above which a join is due.
data FolderOptions = FolderOptions
  { keep :: !Int,
    foldEvery :: !Int,
    joinAbove :: !Int64
  }
  deriving (Eq, Show)

-- | The settings of the store: 'keepSteps' kept, a fold every 16 blocks
-- and a join above 2 GiB. The tests pass smaller ones.
storeOptions :: FolderOptions
storeOptions = FolderOptions {keep = keepSteps, foldEvery = 16, joinAbove = 2 * 1024 * 1024 * 1024}

-- | The blocks that the layer always holds: 100. A reorganisation deeper
-- than this is a rebuild of the folder.
keepSteps :: Int
keepSteps = 100

-- | An open folder of the store.
data Folder = Folder
  { sediment :: !Sediment,
    -- | whether the folder has the table of the tokens (Bitcoin Cash)
    cashTokens :: !Bool,
    -- | the steps that the layer keeps
    keep :: !Int,
    -- | the address key of the folder: SipHash-2-4 with 128 bits, keyed
    -- with the seed of the folder
    keyed :: ByteString -> ByteString,
    -- | the records of the blocks of the last view taken, for the next
    latest :: !(MVar Blocks),
    -- | the blocks that this process took back, newest first
    left :: !(TVar [LeftBlock]),
    -- | set by a push: a fold may be due
    due :: !(TMVar ()),
    -- | the tags that this process set, each with its newest value: every
    -- step carries them ('setTag')
    ownTags :: !(TVar (Map ByteString ByteString)),
    -- | where the node's files hold blocks now, found by this process
    -- after the folder recorded other places for them ('movePlaces')
    moved :: !(TVar (Map BlockHash BlockFileVal))
  }

-- | Why the folder cannot be used.
data FolderFailure
  = -- | the library refused to open it
    FolderNotOpened !FilePath !S.OpenFailure
  | -- | the folder records this version of the database, not the store's
    -- ('storeVersion'; "Haskoin.Store.Database.Version")
    OtherStoreVersion !FilePath !ByteString
  | -- | the records of the blocks of a view do not decode, or are not of
    -- its step
    BrokenBlocks !String
  | -- | a fold or a join failed: the folder is as its manifest says
    FoldFailed !S.FoldFailure
  deriving (Show)

instance Exception FolderFailure where
  displayException = \case
    FolderNotOpened dir e -> "Cannot open the folder " <> dir <> ": " <> show e
    OtherStoreVersion dir v ->
      unwords
        [ "The database in the folder",
          dir,
          "is of version",
          B8.unpack v <> ", and this haskoin-store runs on version",
          show storeVersion <> ". Nothing was changed."
        ]
    BrokenBlocks e -> "The blocks of the folder are broken: " <> e
    FoldFailed (S.FoldFailure e) -> "A fold of the folder failed: " <> e

-- | Open the folder in a directory, made empty if it has none, run an
-- action with it, and close it. The folds run in a thread meanwhile; one
-- that fails stops the action with 'FoldFailed'. The tables of the tokens
-- are there when the network has CashTokens.
--
-- A folder that records another version of the database than the store's
-- is refused ('OtherStoreVersion'). One that records none is new: each
-- step that this process puts carries the store's version.
withFolder :: FilePath -> Bool -> FolderOptions -> (Folder -> IO a) -> IO a
withFolder dir cashTokens opts action =
  bracket open' S.close $ \sediment -> do
    (seed, version) <-
      bracket (S.current sediment) S.release $ \v ->
        return (v.opened.manifest.seed, lookup versionTag v.opened.manifest.tags)
    let ours = B8.pack (show storeVersion)
    forM_ version $ \v -> when (v /= ours) (throwIO (OtherStoreVersion dir v))
    latest <- newMVar Blocks.noBlocks
    left <- newTVarIO []
    due <- newEmptyTMVarIO
    ownTags <- newTVarIO (Map.singleton versionTag ours)
    moved <- newTVarIO Map.empty
    let folder = Folder {sediment, cashTokens, keep = opts.keep, keyed = keyed128 seed, latest, left, due, ownTags, moved}
    withAsync (maintainer folder) $ \a -> link a >> action folder
  where
    open' =
      S.open dir (tables cashTokens) Options {keep = opts.keep, foldEvery = opts.foldEvery, joinAbove = opts.joinAbove}
        >>= either (throwIO . FolderNotOpened dir) return

-- | Fold and join what is due after each push, until nothing is.
maintainer :: Folder -> IO ()
maintainer folder = forever $ do
  atomically (takeTMVar folder.due)
  let go =
        S.maintain folder.sediment >>= \case
          Left e -> throwIO (FoldFailed e)
          Right S.Idle -> return ()
          Right _ -> go
  go

-- | The step of the files: the newest block that a fold wrote, 'Nothing'
-- for a folder that has none.
settledStep :: Folder -> IO (Maybe StepId)
settledStep folder = S.settled folder.sediment

-------------------------------------------------------------------------------
-- Views
-------------------------------------------------------------------------------

-- | One view of the folder and the reads over it.
data Held n = Held
  { view :: !View,
    chain :: !(Chain n),
    -- | the folder of the view, for the places of moved blocks
    -- ('movedPlaces')
    folder :: !Folder
  }

-- | The read functions of a view, by the name of a table. A table that
-- the schema has not is a fault of the caller, except the tokens on a
-- network without CashTokens, which hold nothing there.
chainViewOf :: Folder -> View -> ChainView
chainViewOf folder v =
  ChainView
    { element = \n i k -> S.element v (table "array" arrays n) i k,
      slot = \n i k -> S.slot v (table "slots" slotsT n) i k,
      candidates = \n key -> S.candidates v (table "index" indexes n) key,
      find = \n key ->
        if noTokens n then return Nothing else S.find v (table "run" runs n) key,
      range = \n key ->
        if noTokens n then return (return Nothing) else S.range v (table "run" runs n) key,
      count = \n -> case Map.lookup n arrays of
        Just t -> S.count v t
        Nothing -> S.slotCount v (table "array or slots" slotsT n),
      tag = S.tag v,
      step = S.viewStep v
    }
  where
    s = folder.sediment
    names :: (S.Sediment -> Name -> Maybe t) -> Map Name t
    names f = Map.fromList [(n, t) | n <- allNames, Just t <- [f s n]]
    arrays = names S.arrayTable
    slotsT = names S.slotsTable
    indexes = names S.indexTable
    runs = names S.runTable
    noTokens n = n == tokensName && not folder.cashTokens
    table :: String -> Map Name t -> Name -> t
    table kind m n = case Map.lookup n m of
      Just t -> t
      Nothing -> error ("The folder has no " <> kind <> " table " <> show n)
    sc = tables folder.cashTokens
    allNames = map (.name) sc.arrays <> map (.name) sc.slots <> map (.name) sc.indexes <> map (.name) sc.runs

-- | The newest view of the folder, with its chain, retained: release it
-- with 'releaseHeld'. The records of its blocks are made from those of the
-- last view taken. Records that are broken are thrown as 'BrokenBlocks'.
takeHeld :: Folder -> Network n -> Int -> Maybe DataMetrics -> IO (Held n)
takeHeld folder net spanBits metrics = mask_ $ do
  v <- S.current folder.sediment
  let cv = chainViewOf folder v
  blocks <-
    modifyMVar folder.latest (\before -> readBlocks cv before >>= either (throwIO . BrokenBlocks) (\b -> return (b, b)))
      `onException` S.release v
  left <- readTVarIO folder.left
  return Held {view = v, chain = chainWith net folder.keyed spanBits metrics left cv blocks, folder}

-- | Let a view go. A second release does nothing.
releaseHeld :: Held n -> IO ()
releaseHeld held = S.release held.view

-- | Run an action with the newest view of the folder.
withHeld :: Folder -> Network n -> Int -> Maybe DataMetrics -> (Held n -> IO a) -> IO a
withHeld folder net spanBits metrics = bracket (takeHeld folder net spanBits metrics) releaseHeld

-------------------------------------------------------------------------------
-- Changes
-------------------------------------------------------------------------------

-- | Put the step of a block on top of the layer, with the tags that this
-- process set ('setTag'), but those that the step sets itself. The block
-- is no longer one taken back, if it was; those @keep@ heights below
-- it or more are forgotten. A fold may be due after it.
pushStep :: Folder -> Step -> IO (Either S.PushFailure ())
pushStep folder step = mask_ $ do
  own <- readTVarIO folder.ownTags
  let Step {id = sid, appended, grown, fills, bounds, entries, records} = step
      tags = Map.toList (Map.union (Map.fromList step.tags) own)
      tagged = Step {id = sid, appended, grown, fills, bounds, entries, records, tags}
  S.push folder.sediment tagged >>= \case
    Left e -> return (Left e)
    Right v -> do
      S.release v
      atomically $ do
        modifyTVar' folder.left (filter (\l -> encodeSmall l.hash /= step.id.hash && fresh l))
        void (tryPutTMVar folder.due ())
      return (Right ())
  where
    fresh :: LeftBlock -> Bool
    fresh l = fromIntegral l.head.height + folder.keep > (fromIntegral step.id.height :: Int)

-- | Drop the steps above a block, the parent of the blocks taken back,
-- which are given newest first, as they come in the views from now on.
-- They are there before the steps go, so that no view lacks them both.
-- Memory only: @TooDeep@ when the block is below the files' step.
rollbackTo :: Folder -> StepId -> [LeftBlock] -> IO (Either S.RollbackFailure ())
rollbackTo folder target dropped = mask_ $ do
  before <- readTVarIO folder.left
  atomically (modifyTVar' folder.left (dropped <>))
  S.rollback folder.sediment target >>= \case
    Left e -> do
      atomically (modifyTVar' folder.left (const before))
      return (Left e)
    Right v -> Right () <$ S.release v

-------------------------------------------------------------------------------
-- Beside the steps
-------------------------------------------------------------------------------

-- | Set a tag of the folder that no block makes: the first block file left
-- for good, the mode of the places. Every step that 'pushStep' puts from
-- now on carries its newest value, so the tag stays when a reorganisation
-- drops the step that carried it first. It is lost if the process stops
-- before a fold wrote such a step, as the step itself is; the caller sets
-- it again then.
setTag :: Folder -> ByteString -> ByteString -> IO ()
setTag folder k v = atomically (modifyTVar' folder.ownTags (Map.insert k v))

-- | The newest value of a tag that this process set, if it set it. The
-- views have it from the next step on.
ownTag :: Folder -> ByteString -> IO (Maybe ByteString)
ownTag folder k = Map.lookup k <$> readTVarIO folder.ownTags

-- | Note where the node's files hold a block now, in place of the places
-- that the folder recorded: in memory only (@docs\/shared-files.md@).
movePlaces :: Folder -> BlockHash -> BlockFileVal -> IO ()
movePlaces folder h v = atomically (modifyTVar' folder.moved (Map.insert h v))

-- | Where the node's files hold a block now, if this process found it
-- somewhere else than the folder recorded.
movedPlaces :: Folder -> BlockHash -> IO (Maybe BlockFileVal)
movedPlaces folder h = Map.lookup h <$> readTVarIO folder.moved
