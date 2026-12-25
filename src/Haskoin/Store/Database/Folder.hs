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
-- what the store keeps beside it in memory: the blocks of the last view
-- taken, to make those of the next one, and the blocks that this process
-- took back.
--
-- A t'Held' is one view of the folder with its t'Chain': what the reads of
-- "Haskoin.Store.Database.Chain" read. A view does not change. It keeps
-- its files open until it is released ('releaseHeld'), even when a fold
-- has replaced them since.
--
-- = Changes
--
-- 'pushStep' puts the step of one block on top of the recent layer, and
-- 'rollbackTo' drops the steps above a block. Neither writes a table: a
-- push writes one file with its step, which only a start reads
-- ("Haskoin.Store.Database.Layer", 'putLayerBack'). The
-- fold, which moves the oldest steps to the files, runs in a thread of its
-- own ('withFolder') after each push that may make one due.
--
-- The import may push faster than a fold or a join writes. So 'pushStep'
-- waits before a step while the layer holds @mostSteps@, until a fold has
-- taken some. A fold is always due or running then, and waits for no push,
-- so the wait ends. It holds no lock and no view, and an exception ends it:
-- a fold that fails stops the thread that waits too. 'rollbackTo' never
-- waits for a fold.
--
-- = Blocks taken back
--
-- A block that 'rollbackTo' drops is kept, with the ids of its
-- transactions, as a t'LeftBlock' of every view taken after it, until it
-- is pushed again or is more than @keepSteps@ heights below the newest
-- block. It is lost at a restart, as a bootstrapped database had none.
--
-- The list of them and the view are two reads, so a view gives only those
-- that its own main chain lacks. A push leaves the block in the list, for
-- the views from before it; a take-back adds it before its step goes. So
-- in every view a block is on the main chain or taken back, never both,
-- and never neither.
--
-- = Places of moved blocks
--
-- The folder never changes the record of a block. When the node wrote a
-- block somewhere else, its new place is kept beside the record, in one of
-- two ways:
--
-- * Mended ('mendPlaces'), by the check of the chain: every step from then
--   on carries all the mended places in one tag, with the tag of the files
--   left for good. A fold writes the tags of its newest step, all of them
--   in one manifest. So the files left for good never pass, on disk, a
--   block that was mended before they were raised, without its place.
--   Steps lost in a crash lose both. The tag has room for so many blocks;
--   the rest are noted, and then the files left for good stay as they are
--   ('mendedOver').
-- * Noted ('movePlaces'), by a read: in memory only.
--
-- Both are dropped when the block is pushed again, with a record of its
-- own. The step that brings the record is the first without the old place.
module Haskoin.Store.Database.Folder
  ( -- * The folder
    Folder (..),
    FolderOptions (..),
    storeOptions,
    withFolder,
    FolderFailure (..),

    -- * Views
    Held (..),
    takeHeld,
    heldFrom,
    releaseHeld,
    withHeld,

    -- * Changes
    putLayerBack,
    pushStep,
    rollbackTo,
    settledStep,
    newestStep,

    -- * Beside the steps
    setTag,
    ownTag,
    movePlaces,
    mendPlaces,
    mendNoted,
    movedPlaces,
    movedNow,
    mendedOver,
    unsettledMoves,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Concurrent.STM
  ( STM,
    TMVar,
    TVar,
    atomically,
    check,
    modifyTVar',
    newEmptyTMVarIO,
    newTVarIO,
    readTVar,
    readTVarIO,
    takeTMVar,
    tryPutTMVar,
    writeTVar,
  )
import Control.Exception (Exception (..), mask_, throwIO)
import Control.Monad (forM_, forever, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.Functor ((<&>))
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Haskoin (BlockHash, Network)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Codec (decodeSmall)
import Haskoin.Store.Database.Blocks (Blocks)
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Chain (Chain, ChainView (..), LeftBlock (..), chainWith, readBlocks)
import Haskoin.Store.Database.Layer (makeStepFolder, readStep, removeSteps, writeStep)
import Haskoin.Store.Database.Mended (Mended)
import Haskoin.Store.Database.Mended qualified as Mended
import Haskoin.Store.Database.Metrics (DataMetrics)
import Haskoin.Store.Database.Schema (Name, mendedTag, storeVersion, tables, tokensName, versionTag)
import Haskoin.Store.Database.Types (BlockFileVal)
import Haskoin.Store.Exception (bracket, finally, onException, tryAny)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Sediment (Options (..), Step (..), StepId (..))
import Sediment qualified as S
import Sediment.Handle (Opened (..), Published (..), Sediment (..), View (..))
import Sediment.Manifest.Typed (Manifest (..))
import Sediment.Recent qualified as Recent
import Sediment.Seeded (keyed128)

-- | The settings of a folder: the steps that a fold leaves in the layer
-- (the deepest reorganisation the store takes without a rebuild), the
-- steps above those that make a fold due, and the bytes of a recent tier,
-- compressed as in its file, above which a join is due.
data FolderOptions = FolderOptions
  { keep :: !Int,
    foldEvery :: !Int,
    joinAbove :: !Int64
  }
  deriving (Eq, Show)

-- | The settings of the store: @keepSteps@ kept, a fold every 16 blocks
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
    -- | the directory of the folder
    dir :: !FilePath,
    -- | whether the folder has the table of the tokens (Bitcoin Cash)
    cashTokens :: !Bool,
    -- | the steps that the layer keeps
    keep :: !Int,
    -- | the address key of the folder: SipHash-2-4 with 128 bits, keyed
    -- with the seed of the folder
    keyed :: ByteString -> ByteString,
    -- | the blocks of the last view taken, for the next
    latest :: !(MVar Blocks),
    -- | the blocks that this process took back, newest first; one that
    -- was pushed again since may still be here ('takeHeld')
    left :: !(TVar [LeftBlock]),
    -- | set by a push: a fold may be due
    due :: !(TMVar ()),
    -- | the tags that this process set, each with its newest value: every
    -- step carries them ('setTag')
    ownTags :: !(TVar (Map ByteString ByteString)),
    -- | the places of moved blocks that the steps carry ('mendPlaces')
    mended :: !(TVar Mended),
    -- | the places of moved blocks that reads found ('movePlaces')
    moved :: !(TVar (Map BlockHash BlockFileVal))
  }

-- | Why the folder cannot be used.
data FolderFailure
  = -- | the library refused to open it
    FolderNotOpened !FilePath !S.OpenFailure
  | -- | the folder records this version of the database, not the store's
    -- ('storeVersion'; "Haskoin.Store.Database.Version")
    OtherStoreVersion !FilePath !ByteString
  | -- | the records of the blocks of a view are refused, or are not of its
    -- step
    BrokenBlocks !String
  | -- | the tag of the mended places does not decode
    BrokenMended !String
  | -- | a fold or a join failed, or found a damaged file: the folder is as
    -- its manifest says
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
    BrokenMended e -> "The mended places of the folder are broken: " <> e
    FoldFailed (S.FoldFailure e) -> "A fold of the folder failed: " <> e
    FoldFailed (S.FileDamaged why) -> "A file of the database is damaged: " <> why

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
    (seed, version, mendedTagged) <-
      bracket (S.current sediment) S.release $ \v ->
        let tagOf k = lookup k v.opened.manifest.tags
         in return (v.opened.manifest.seed, tagOf versionTag, tagOf mendedTag)
    makeStepFolder dir
    let ours = B8.pack (show storeVersion)
    forM_ version $ \v -> when (v /= ours) (throwIO (OtherStoreVersion dir v))
    latest <- newMVar Blocks.noBlocks
    left <- newTVarIO []
    due <- newEmptyTMVarIO
    ownTags <- newTVarIO (Map.singleton versionTag ours)
    mended <- mendedIn mendedTagged >>= newTVarIO
    moved <- newTVarIO Map.empty
    let folder =
          Folder
            { sediment,
              dir,
              cashTokens,
              keep = opts.keep,
              keyed = keyed128 seed,
              latest,
              left,
              due,
              ownTags,
              mended,
              moved
            }
    withAsync (maintainer folder) $ \a -> link a >> action folder
  where
    open' =
      S.open dir (tables cashTokens) Options {keep = opts.keep, foldEvery = opts.foldEvery, joinAbove = opts.joinAbove}
        >>= either (throwIO . FolderNotOpened dir) return

-- | The mended places that a tag of the folder says, if it has it.
mendedIn :: Maybe ByteString -> IO Mended
mendedIn =
  either (throwIO . BrokenMended) return
    . maybe (Right (Mended.noneMended Mended.maxMended)) (Mended.readMended Mended.maxMended)

-- | Fold and join what is due after each push, until nothing is, and remove
-- the files of the steps that the tables then hold.
maintainer :: Folder -> IO ()
maintainer folder = forever $ do
  atomically (takeTMVar folder.due)
  let go =
        S.maintain folder.sediment >>= \case
          Left e -> throwIO (FoldFailed e)
          Right S.Idle ->
            settledStep folder >>= mapM_ (\step -> removeSteps folder.dir (<= step.height))
          Right _ -> go
  go

-- | The most steps that the layer holds: twice those that make a fold due,
-- 232 for the store, so the layer is at most twice its usual size. A store at
-- the tip waits only if a fold or a join lasts for 116 blocks more: 19 hours at
-- ten minutes a block, two at one minute (Bitcoin Cash from May 2027).
mostSteps :: Folder -> Int
mostSteps folder = 2 * (options.keep + options.foldEvery)
  where
    options = folder.sediment.options

-- | Wait until the layer has room for one more step. A closed folder has
-- no layer to wait for: the push refuses it.
awaitRoom :: Folder -> STM ()
awaitRoom folder =
  readTVar folder.sediment.published >>= mapM_ (\now -> check (Recent.held now.layer < mostSteps folder))

-- | The step of the files: the newest block that a fold wrote, 'Nothing'
-- for a folder that has none.
settledStep :: Folder -> IO (Maybe StepId)
settledStep folder = S.settled folder.sediment

-- | The newest step of the folder: that of the view that 'withHeld' takes
-- now, without taking it. 'Nothing' for a folder that has none, and for a
-- closed one.
newestStep :: Folder -> STM (Maybe StepId)
newestStep folder = (>>= \now -> Recent.top now.layer) <$> readTVar folder.sediment.published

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
-- with 'releaseHeld'. Its blocks in memory are made from those of the
-- last view taken. Records that are broken are thrown as 'BrokenBlocks'.
takeHeld :: Folder -> Network n -> Int -> Maybe DataMetrics -> IO (Held n)
takeHeld folder net spanBits metrics = mask_ $ S.current folder.sediment >>= heldFrom folder net spanBits metrics

-- | 'takeHeld' with a view of the folder already taken, which it releases
-- if it fails. The blocks taken back are read after the view was taken,
-- and are those that the main chain of the view lacks.
heldFrom :: Folder -> Network n -> Int -> Maybe DataMetrics -> View -> IO (Held n)
heldFrom folder net spanBits metrics v = mask_ $ do
  let cv = chainViewOf folder v
  blocks <-
    modifyMVar
      folder.latest
      (\before -> readBlocks cv before >>= either (throwIO . BrokenBlocks) (\b -> return (b, b)))
      `onException` S.release v
  let onMain :: LeftBlock -> Bool
      onMain l = Blocks.hashAt blocks l.head.height == Just l.hash
  left <- filter (not . onMain) <$> readTVarIO folder.left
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

-- | Put the steps of the files of the layer on the folder, which has none in
-- memory ("Haskoin.Store.Database.Layer"), and give their count: those that
-- build on the newest block of the tables, one on the other. Nothing else
-- may push a step before. The tags that the process set and the mended
-- places are those of the newest step put back. A file that cannot be read
-- costs an import of the blocks from there, and is logged.
putLayerBack :: Logger -> Folder -> IO Int
putLayerBack logger folder = do
  count <- go 0 `finally` atomically (void (tryPutTMVar folder.due ()))
  unless (count == 0) . logAt LevelInfo logger $
    "Put back the newest " <> T.pack (show count) <> " blocks, which the tables do not hold yet"
  return count
  where
    go :: Int -> IO Int
    go count = do
      newest <- atomically (newestStep folder)
      tryAny (readStep folder.dir (layerName folder) (maybe 0 ((+ 1) . (.height)) newest)) >>= \case
        Left e -> do
          logAt LevelWarn logger $
            "Could not read a block of the newest, so it is imported again, with those after it: "
              <> T.pack (show e)
          return count
        Right (Just (parent, step)) | parent == newest -> putBack step >> go (count + 1)
        Right _ -> return count
    putBack step = mask_ $ do
      mended <- mendedIn (lookup mendedTag step.tags)
      S.push folder.sediment step >>= either (throwIO . userError . show) S.release
      atomically $ do
        modifyTVar' folder.ownTags (Map.union (Map.delete mendedTag (Map.fromList step.tags)))
        writeTVar folder.mended mended

-- | A name that only this folder makes, of its seed.
layerName :: Folder -> ByteString
layerName folder = folder.keyed "the layer of the database"

-- | Put the step of a block on top of the layer, with the tags that this
-- process set ('setTag'), but those that the step sets itself, and the
-- mended places ('mendPlaces'). The places kept beside the records are
-- dropped for the block, which has its own in this step. The blocks taken
-- back @keep@ heights below it or more are forgotten. A fold may be due
-- after it. While the layer is full, it waits first, until a fold took
-- steps from it (@mostSteps@). The step is then in a file too, for the next
-- start.
pushStep :: Folder -> Step -> IO (Either S.PushFailure ())
pushStep folder step = mask_ $ do
  atomically (awaitRoom folder)
  (own, mended, parent) <-
    atomically $
      (,,)
        <$> readTVar folder.ownTags
        <*> (forgetPushed <$> readTVar folder.mended)
        <*> newestStep folder
  let Step {id = sid, appended, grown, fills, bounds, entries, records} = step
      tags = Map.toList (Map.insert mendedTag (Mended.mendedText mended) (Map.union (Map.fromList step.tags) own))
      tagged = Step {id = sid, appended, grown, fills, bounds, entries, records, tags}
  S.push folder.sediment tagged >>= \case
    Left e -> return (Left e)
    Right v -> do
      S.release v
      atomically $ do
        modifyTVar' folder.mended forgetPushed
        forgotten <- filter (not . fresh) <$> readTVar folder.left
        modifyTVar' folder.left (filter fresh)
        modifyTVar' folder.moved (\m -> foldl' (flip Map.delete) m (pushed <> map (.hash) forgotten))
        void (tryPutTMVar folder.due ())
      Right <$> writeStep folder.dir (layerName folder) parent tagged
  where
    -- an id that is no block hash is of a made-up step, with no places
    pushed = either (const []) (: []) (decodeSmall step.id.hash) :: [BlockHash]
    forgetPushed m = foldl' (flip Mended.forget) m pushed
    fresh :: LeftBlock -> Bool
    fresh l = fromIntegral l.head.height + folder.keep > (fromIntegral step.id.height :: Int)

-- | Drop the steps above a block, the parent of the blocks taken back,
-- which are given newest first, as they come in the views from now on.
-- They are there before the steps go, so that no view lacks them both.
-- Their mended places are kept for reads, and leave the steps to come.
-- No table is written, and the files of the steps go. It is @TooDeep@ when
-- the block is below the step of the tables.
rollbackTo :: Folder -> StepId -> [LeftBlock] -> IO (Either S.RollbackFailure ())
rollbackTo folder target dropped = mask_ $ do
  before <- readTVarIO folder.left
  let gone = map (.hash) dropped
  atomically (modifyTVar' folder.left ((dropped <>) . filter ((`notElem` gone) . (.hash))))
  S.rollback folder.sediment target >>= \case
    Left e -> do
      atomically (writeTVar folder.left before)
      return (Left e)
    Right v -> do
      S.release v
      removeSteps folder.dir (> target.height)
      atomically $ do
        mended <- readTVar folder.mended
        let places = Map.fromList [(h, p) | h <- gone, Just p <- [Mended.mendedPlace h mended]]
        modifyTVar' folder.moved (`Map.union` places)
        writeTVar folder.mended (foldl' (flip Mended.forget) mended gone)
      return (Right ())

-------------------------------------------------------------------------------
-- Beside the steps
-------------------------------------------------------------------------------

-- | Set a tag of the folder that no block makes: the first block file left
-- for good, the mode of the places. Every step that 'pushStep' puts from
-- now on carries its newest value, so the tag stays when a reorganisation
-- drops the step that carried it first. It is lost if the store ends
-- before the next step, or with the newest steps in a power loss; the
-- caller sets it again then.
setTag :: Folder -> ByteString -> ByteString -> IO ()
setTag folder k v = atomically (modifyTVar' folder.ownTags (Map.insert k v))

-- | The newest value of a tag that this process set, if it set it. The
-- views have it from the next step on.
ownTag :: Folder -> ByteString -> IO (Maybe ByteString)
ownTag folder k = Map.lookup k <$> readTVarIO folder.ownTags

-- | Note where a read found a block in the node's files, in place of the
-- places that the folder recorded: in memory only. The check of the chain
-- mends it if it must outlive the process ('mendPlaces').
movePlaces :: Folder -> BlockHash -> BlockFileVal -> IO ()
movePlaces folder h v = atomically (modifyTVar' folder.moved (Map.insert h v))

-- | Set where the node's files hold a block now, in place of the places
-- that the folder recorded: every step from now on carries it, until the
-- block is pushed again or taken back. One for which there is no room is
-- noted only ('mendedOver').
mendPlaces :: Folder -> BlockHash -> BlockFileVal -> IO ()
mendPlaces folder h v = atomically (mendSTM folder h v)

mendSTM :: Folder -> BlockHash -> BlockFileVal -> STM ()
mendSTM folder h v = do
  mended <- Mended.mend h v <$> readTVar folder.mended
  writeTVar folder.mended mended
  modifyTVar' folder.moved $
    if Mended.mendedPlace h mended == Just v then Map.delete h else Map.insert h v

-- | Mend a block whose place a read noted, once the check of the chain
-- found it right: nothing for any other block, or for another place.
mendNoted :: Folder -> BlockHash -> BlockFileVal -> IO ()
mendNoted folder h v = atomically $ do
  noted <- Map.lookup h <$> readTVar folder.moved
  when (noted == Just v) (mendSTM folder h v)

-- | Where the node's files hold a block now, if it was found somewhere
-- else than the folder recorded: by a read, else by a check of the chain.
movedPlaces :: Folder -> BlockHash -> IO (Maybe BlockFileVal)
movedPlaces folder h =
  atomically $ (<|>) <$> (Map.lookup h <$> readTVar folder.moved) <*> (Mended.mendedPlace h <$> readTVar folder.mended)

-- | 'movedPlaces' of every block, as they are now: 'Nothing' if no block
-- has moved.
movedNow :: Folder -> IO (Maybe (BlockHash -> Maybe BlockFileVal))
movedNow folder = atomically $ do
  moved <- readTVar folder.moved
  mended <- readTVar folder.mended
  return $
    if Map.null moved && Mended.mendedCount mended == 0
      then Nothing
      else Just (\h -> Map.lookup h moved <|> Mended.mendedPlace h mended)

-- | Whether a mended block found no room in the steps ('Haskoin.Store.Database.Mended.maxMended'):
-- the files left for good must then stay as they are, until a restart.
mendedOver :: Folder -> IO Bool
mendedOver folder = Mended.isOver <$> readTVarIO folder.mended

-- | The step of the files ('settledStep'), and the blocks that have moved
-- whose place now the files do not hold: one that only a read found, or
-- that was mended after that step.
unsettledMoves :: Folder -> IO (Maybe (StepId, [BlockHash]))
unsettledMoves folder = do
  (step, tagged) <-
    bracket (S.current folder.sediment) S.release $ \v ->
      return (v.opened.manifest.step, lookup mendedTag v.opened.manifest.tags)
  settled <- mendedIn tagged
  (moved, mended) <- atomically $ (,) <$> readTVar folder.moved <*> readTVar folder.mended
  let now = moved `Map.union` Mended.mendedPlaces mended
      unsettled = [h | (h, place) <- Map.toList now, Mended.mendedPlace h settled /= Just place]
  return (step <&> \(height, hash) -> (StepId {height, hash}, unsettled))
