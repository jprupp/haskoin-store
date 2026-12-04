-- |
-- Module      : Haskoin.Store.Node.Watch
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where a running node wrote a block and its undo record, found in the
-- node's own files, so that the store reads them there and keeps no copy.
--
-- = The problem
--
-- The store shares the block files of the node that it follows. When the
-- node announces a new best block, the store must find that block, and the
-- coins that it spends (its undo record), in the files of the node. No RPC
-- of either node tells where a block is in its files, and the node keeps
-- its block index locked, so the store walks the files itself. The place
-- that it finds is recorded in the store's database, and read again
-- whenever a request needs the block.
--
-- A place is only worth recording if the node will not write other bytes
-- there later. The node never does while it runs. It can after it stops
-- uncleanly: it starts again from the last state of its block index that
-- reached the disk, and writes the next blocks at the end of what that
-- state knew, over what it had written since. A place recorded in between
-- then points at other bytes.
--
-- = Words used here
--
-- * __A record__: a block, or an undo record, framed in a file of the
--   node ("Haskoin.Store.NodeFiles"). __Its place__: file, offset, size.
-- * __A walk__: reading the frames of a file from an offset, about 100
--   bytes a record.
-- * __A flush__: the node writes its block index to disk. It does so about
--   once an hour, when its cache is full, at a clean stop, and when an RPC
--   such as @gettxoutsetinfo@ asks for it. It writes its block and undo
--   files to disk first.
-- * __Durable__: a place that a flush covers. The node never writes over a
--   durable place, even after an unclean stop.
-- * __Left for good__: a block file that the node will never write a block
--   into again. Every block file below 'leftForGood' is.
-- * __An instance__: one run of the node, from its start to its stop.
--
-- = What the nodes do after an unclean stop
--
-- Seen with both nodes in @Haskoin.Store.Node.WatchNodeSpec@ (Bitcoin Core
-- 32.1 and Bitcoin Cash Node 29.2.0, killed with @SIGKILL@), and read in
-- their sources (@FindNextBlockPos@ and @LoadBlockIndexDB@ of
-- @node\/blockstorage.cpp@; @FindBlockPos@ of Bitcoin Cash Node):
--
-- 1. The node starts again at the best block of its last flush. Every
--    block that it accepted after that flush is forgotten, as if it had
--    never come.
-- 2. It writes the next block at the size that the last flush gave its
--    last block file, over the blocks that it wrote after the flush.
-- 3. That last block file is the one of the flush, even when the node had
--    moved on to later files since: those files are written again from
--    their first byte. A file that the node has left is therefore not
--    left for good until a flush has followed.
-- 4. Undo records are written again in the same way, at the size that the
--    flush gave each undo file.
--
-- So the bytes after the last flush, in the last block file of the flush
-- and in every file after it, are __leftovers__ of a past instance: valid
-- records, which the node no longer knows, and which it will write over.
-- Leftovers lie after everything the present instance wrote, since it
-- writes each file in order from the size of the flush, and it cuts a file
-- to its size when it leaves it.
--
-- = The design
--
-- __Which copy.__ A leftover can be a copy of a block that the node wrote
-- again: on a real network the node downloads the same blocks again after
-- a crash. Since leftovers lie after what the present instance wrote, the
-- node's own copy of a block is __the first copy in the order of the
-- files__. 'locate' gives that one, and the first undo record whose
-- checksum fits the block. This holds for a block that the node has, which
-- is why 'locate' is meant for blocks that the node announced.
--
-- __Which walks.__ Above the durable places, bytes can change. So each
-- 'updateWatch' walks again, from the end of the durable records, every
-- block file from the last that holds a durable record, and the undo files
-- of the same numbers and of the blocks whose places are not durable yet.
-- At the tip of the chain this is the records of the last hour or so: a
-- few. 'startWatch' walks every file once from that last file of the
-- settled blocks, and checks the places of the settled blocks that it is
-- given.
--
-- __Seeing a flush.__ The node writes its block index, a LevelDB folder
-- (@blocks\/index@ of its data directory), only at a flush, once it runs.
-- LevelDB appends each write to its log (@*.log@), and makes a new
-- manifest (@MANIFEST-*@) only when the database is opened, so at each
-- start of the node. A t'IndexStamp' is the names of the manifests and
-- the names and sizes of the logs:
--
-- * the same manifest and other logs: a flush happened in between;
-- * another manifest: the node started again, perhaps after a crash.
--
-- Seek compaction, the only change that LevelDB makes without a write,
-- touches neither the logs nor the manifest's name.
--
-- __Becoming durable.__ Each update re-reads every answer that is not yet
-- durable, and then reads the stamp. An answer that the update confirmed
-- becomes durable when the next update sees a flush with the same
-- manifest: its bytes were on disk before the node wrote its index. The
-- ends of the durable records are the floors of the next walks, and the
-- last block file of a durable record is 'leftForGood'. An answer given
-- before another manifest appeared never becomes durable: the caller asks
-- for it again ('locate') once the node, started again, announces it.
--
-- __Stale places.__ Each update tells which answers no longer hold, each
-- a t'Stale': another first copy, other bytes, or no block at all. An
-- answer that was durable and no longer holds stops the watch
-- ('DurableMoved'): either the folder was replaced, or the reasoning
-- above is wrong, and the store must not go on silently.
--
-- = What the caller does
--
-- 1. 'startWatch' with the places of some settled blocks: the last one,
--    and any others to check. A folder that was reindexed or replaced
--    fails here ('GenesisDiffers', 'SettledMoved', 'FileShrank').
-- 2. At each event of the node (a block announced, a reconnection):
--    'updateWatch', then 'locate' for each block wanted. A block that is
--    not there yet is 'NotYet', and the next event tries again. Nothing
--    here waits on a clock.
-- 3. Fold into the settled files only answers that are 'durable', and
--    then 'settleWatch' them.
-- 4. At every start and reconnection, check each place that the store
--    recorded and the watch does not hold ('checkBlockAt',
--    'checkUndoAt').
--
-- = What it does not do
--
-- It checks no rule of the chain: a block is the bytes whose header has
-- its hash, and an undo record the bytes whose checksum fits the block's
-- parent. It never writes in the folder and takes no lock. It does not
-- re-place a stale place: the caller decides.
module Haskoin.Store.Node.Watch
  ( -- * The folder
    WatchFolder (..),
    openWatchFolder,

    -- * Flushes of the node
    IndexStamp (..),
    readIndexStamp,
    StampChange (..),
    compareStamps,

    -- * The watch
    Watch (..),
    Copies (..),
    Answer (..),
    Settled (..),
    WatchFailure (..),
    describeWatchFailure,
    startWatch,
    Update (..),
    Stale (..),
    updateWatch,

    -- * Finding a block
    Located (..),
    NotYet (..),
    describeNotYet,
    locate,

    -- * What may be folded
    leftForGood,
    durable,
    settleWatch,

    -- * Checking a recorded place
    PlaceProblem (..),
    describePlaceProblem,
    checkBlockAt,
    checkUndoAt,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytes.Get (getWord32be, getWord32le, runGetS)
import Data.Bytes.Serial (deserialize)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List (isPrefixOf, isSuffixOf, sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (Block (..), BlockHash, BlockHeader (..), blockHashToHex, headerHash)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Network.Data (Network (..))
import Haskoin.Transaction.Common (txHash)
import Haskoin.Store.Attempt (Attempt, attempt, failWith, io, orFail, runAttempt)
import Haskoin.Store.NodeFiles
  ( BlockRecord (..),
    File (..),
    FileError (..),
    Place (..),
    UndoRecord (..),
    Walk (..),
    XorKey,
    blockRecords,
    checkUndo,
    undoRecords,
    unmask,
  )
import Haskoin.Store.NodeFiles qualified as NodeFiles
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    fileName,
    fileNumbers,
    openBlocksFolder,
    withNodeFile,
  )
import System.Directory (getFileSize, listDirectory)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import Text.Printf (printf)

-------------------------------------------------------------------------------
-- The folder
-------------------------------------------------------------------------------

-- | The two folders of a node that the watch reads.
data WatchFolder = WatchFolder
  { -- | the @blocks@ folder, with the key and the magic of its files
    blocks :: !BlocksFolder,
    -- | the block index of the node, @blocks\/index@ of its data directory.
    -- It is not always inside 'blocks': @-blocksdir@ moves the block files
    -- and leaves the index in the data directory.
    index :: !FilePath
  }

-- | The folders of a node of this network: its blocks folder, whose
-- @xor.dat@ is read, and its block index.
openWatchFolder :: Network -> FilePath -> FilePath -> IO (Either WatchFailure WatchFolder)
openWatchFolder network blocksPath indexPath =
  tryIO (openBlocksFolder network blocksPath) >>= \case
    Left e -> pure (Left (NodeUnreadable (show e)))
    Right blocks -> pure (Right WatchFolder {blocks, index = indexPath})

-------------------------------------------------------------------------------
-- Flushes of the node
-------------------------------------------------------------------------------

-- | What the files of the block index of the node are at a moment: see
-- the head of the module.
data IndexStamp = IndexStamp
  { -- | the names of the manifests, sorted: a new one at each start
    manifests :: ![FilePath],
    -- | the names of the logs, sorted, each with its size; 'Nothing' for a
    -- log that went between the listing and the look at its size, which
    -- LevelDB does only after a write
    logs :: ![(FilePath, Maybe Integer)]
  }
  deriving (Eq, Show)

-- | The stamp of the block index in this folder.
readIndexStamp :: FilePath -> IO (Either WatchFailure IndexStamp)
readIndexStamp dir =
  tryIO stamp >>= \case
    Left e -> pure (Left (IndexUnreadable dir (show e)))
    Right found
      | null found.manifests -> pure (Left (IndexUnreadable dir "it has no MANIFEST file"))
      | otherwise -> pure (Right found)
  where
    stamp = do
      names <- sort <$> listDirectory dir
      logs <- forM (filter (".log" `isSuffixOf`) names) $ \name -> (name,) <$> sizeOf (dir </> name)
      pure IndexStamp {manifests = filter ("MANIFEST-" `isPrefixOf`) names, logs}
    sizeOf path =
      try (getFileSize path) >>= \case
        Right size -> pure (Just size)
        Left e
          | isDoesNotExistError e -> pure Nothing
          | otherwise -> ioError e

-- | What happened to the block index between two stamps.
data StampChange
  = -- | nothing was written
    Unchanged
  | -- | the node flushed, at least once, and did not start again
    Flushed
  | -- | the node started again, cleanly or not
    Reopened
  deriving (Eq, Show)

-- | What happened between an earlier stamp and a later one.
compareStamps :: IndexStamp -> IndexStamp -> StampChange
compareStamps before after
  | before.manifests /= after.manifests = Reopened
  | before.logs /= after.logs = Flushed
  | otherwise = Unchanged

-------------------------------------------------------------------------------
-- The watch
-------------------------------------------------------------------------------

-- | The copies of one block that walks found, with what its header gives.
data Copies = Copies
  { header :: !BlockHeader,
    -- | its transactions, the coinbase included
    txCount :: !Int,
    -- | its places, in the order of the files
    places :: ![Place]
  }
  deriving (Eq, Show)

-- | A block that 'locate' found, as the watch keeps it.
data Answer = Answer
  { located :: !Located,
    -- | the manifests of the block index when the answer was given: it
    -- becomes durable only in that instance of the node
    instance_ :: ![FilePath],
    -- | the last update that read its bytes again and found them the
    -- same, if one did
    confirmed :: !(Maybe Word64)
  }
  deriving (Eq, Show)

-- | What the walks of the node's files found: see the head of the module.
-- The fields are open for tests and reports; change a watch only through
-- the functions of this module.
data Watch = Watch
  { -- | the genesis block of the network, which has no undo record
    genesis :: !BlockHash,
    -- | every block file below it is left for good, and is not walked
    low :: !Int,
    -- | where the records that are not durable start, in each block file
    -- from 'low' (0 for a file not named)
    floors :: !(IntMap Int),
    -- | the same in each undo file
    undoFloors :: !(IntMap Int),
    -- | the blocks of the durable records, by hash
    fixed :: !(Map BlockHash Copies),
    -- | the blocks of the last walks above the floors, by hash
    fresh :: !(Map BlockHash Copies),
    -- | the durable undo records of each undo file, in its order
    fixedUndo :: !(IntMap [UndoRecord]),
    -- | the undo records of the last walks above the floors
    freshUndo :: !(IntMap [UndoRecord]),
    -- | the undo files below 'low' that the next update walks, for a
    -- block that 'locate' found without its undo record
    wanted :: !IntSet,
    -- | the answers of 'locate' that the caller has not settled
    answers :: !(Map BlockHash Answer),
    -- | the count of updates, the start included
    generation :: !Word64,
    -- | the stamp of the block index after the last update
    stamp :: !IndexStamp
  }
  deriving (Eq, Show)

-- | A settled block with the places that the store recorded for it.
data Settled = Settled
  { hash :: !BlockHash,
    block :: !Place,
    -- | none for the genesis block
    undo :: !(Maybe Place)
  }
  deriving (Eq, Show)

-- | Why the node's files cannot be followed. Each is for an operator to
-- act on: nothing here is repaired in silence.
data WatchFailure
  = -- | the first block file does not start with the genesis block of the
    -- network: the folder is another node's, of another network, or was
    -- replaced
    GenesisDiffers !FilePath
  | -- | a settled block, or its undo record, is no longer at the place
    -- that the store recorded: the node was reindexed, or its files were
    -- replaced
    SettledMoved !BlockHash !PlaceProblem
  | -- | a durable answer no longer holds: the same, found later
    DurableMoved !BlockHash !PlaceProblem
  | -- | a file is shorter than its records that are durable: its name, its
    -- size, and the end of those records
    FileShrank !FilePath !Int !Int
  | -- | the system refused a read of the node's files, with its error
    NodeUnreadable !String
  | -- | the block index of the node cannot be read: its folder and why
    IndexUnreadable !FilePath !String
  deriving (Eq, Show)

-- | A sentence that says why the node's files cannot be followed, and
-- what to do.
describeWatchFailure :: WatchFailure -> String
describeWatchFailure = \case
  GenesisDiffers path ->
    path
      <> " does not start with the genesis block of the network: the folder is not that of a node of\
         \ this network, or it was replaced. Check the folder, or bootstrap the store again."
  SettledMoved hash problem ->
    unwords
      [ "The settled block",
        hex hash,
        "is no longer where the store recorded it:",
        describePlaceProblem problem <> ".",
        "The node was reindexed or its files were replaced: bootstrap the store again."
      ]
  DurableMoved hash problem ->
    unwords
      [ "The block",
        hex hash,
        "is no longer at a place that the node had flushed:",
        describePlaceProblem problem <> ".",
        "The node's files were replaced while the store followed it: bootstrap the store again."
      ]
  FileShrank path size known ->
    printf
      "%s has %d bytes, and held records up to byte %d: the node's files were replaced or cut.\
      \ Bootstrap the store again."
      path
      size
      known
  NodeUnreadable why -> "The node's files cannot be read: " <> why
  IndexUnreadable dir why -> "The block index of the node in " <> dir <> " cannot be read: " <> why
  where
    hex = T.unpack . blockHashToHex

-- | The first walk: see the head of the module. The settled blocks given
-- are checked at their places; the last block file among them is where
-- the walks start, and the end of their records the first floors. With
-- none, every file is walked from its start, at each update until a
-- flush: right for a test, slow for a node of a real network.
startWatch :: WatchFolder -> [Settled] -> IO (Either WatchFailure Watch)
startWatch folder settled = runAttempt $ do
  stamp0 <- attempt (readIndexStamp folder.index)
  checkGenesis folder genesis
  mapM_ (checkSettled folder) settled
  let low = maximum (0 : [s.block.file | s <- settled])
      floors = IntMap.fromListWith max [(s.block.file, end s.block) | s <- settled]
      undoFloors = IntMap.fromListWith max [(u.file, end u + checksumSize) | s <- settled, Just u <- [s.undo]]
      empty =
        Watch
          { genesis,
            low,
            floors,
            undoFloors,
            fixed = Map.empty,
            fresh = Map.empty,
            fixedUndo = IntMap.empty,
            freshUndo = IntMap.empty,
            wanted = IntSet.empty,
            answers = Map.empty,
            generation = 0,
            stamp = stamp0
          }
  -- every record of the files from the last settled one: those below the
  -- floors are durable, and the walks never read them again
  blockWalks <- walkBlocks (\_ -> 0) floors low folder
  undoWalks <- walkUndo (\_ -> 0) undoFloors (>= low) folder
  stamp1 <- attempt (readIndexStamp folder.index)
  let started = sortRecords empty {stamp = stamp1} blockWalks undoWalks
  -- a node that started again during the walks: nothing that they read
  -- is durable, which the empty answers already say
  pure started
  where
    genesis = headerHash folder.blocks.network.genesisHeader

-- | What an update did.
data Update = Update
  { watch :: !Watch,
    -- | what happened to the block index since the last update
    change :: !StampChange,
    -- | the answers that no longer hold, which the watch has forgotten
    stale :: ![Stale]
  }

-- | An answer that no longer holds.
data Stale = Stale
  { was :: !Located,
    -- | what 'locate' would answer now
    now :: !(Either NotYet Located)
  }
  deriving (Eq, Show)

-- | A walk again of the files where the node may write, a check of every
-- answer, and what became durable: see the head of the module. Call it at
-- each event of the node, before 'locate'.
updateWatch :: WatchFolder -> Watch -> IO (Either WatchFailure Update)
updateWatch folder watch = runAttempt $ do
  stamp0 <- attempt (readIndexStamp folder.index)
  let change = compareStamps watch.stamp stamp0
      promoted = case change of
        Flushed -> promote stamp0 watch
        _ -> watch
      generation = watch.generation + 1
      pending = [a.located | a <- Map.elems promoted.answers, not (durableAnswer promoted a.located)]
      undoWanted number =
        number >= promoted.low
          || IntSet.member number promoted.wanted
          || any (\l -> fmap (.file) l.undo == Just number) pending
  blockWalks <- walkBlocks (floorOf promoted.floors) promoted.floors promoted.low folder
  undoWalks <- walkUndo (floorOf promoted.undoFloors) promoted.undoFloors undoWanted folder
  let cleared = promoted {fresh = Map.empty, freshUndo = IntMap.empty, wanted = IntSet.empty}
      walked = sortRecords cleared blockWalks undoWalks
  (kept, stale) <- recheck folder generation walked
  stamp1 <- attempt (readIndexStamp folder.index)
  pure Update {watch = kept {generation, stamp = stamp1}, change, stale}

-- | The answers that the last update confirmed in this instance of the
-- node made durable by a flush: the floors move to their ends, and the
-- records below the floors become durable.
promote :: IndexStamp -> Watch -> Watch
promote now watch =
  watch
    { low,
      floors,
      undoFloors,
      fixed = Map.unionWith joinCopies watch.fixed lowered,
      fresh = raised,
      fixedUndo = IntMap.unionWith (<>) watch.fixedUndo undoLowered,
      freshUndo = undoRaised
    }
  where
    flushed =
      [ a.located
      | a <- Map.elems watch.answers,
        a.instance_ == now.manifests,
        a.confirmed == Just watch.generation
      ]
    low = maximum (watch.low : [l.block.file | l <- flushed])
    floors = IntMap.unionWith max watch.floors (IntMap.fromListWith max [(l.block.file, end l.block) | l <- flushed])
    undoFloors =
      IntMap.unionWith
        max
        watch.undoFloors
        (IntMap.fromListWith max [(u.file, end u + checksumSize) | l <- flushed, Just u <- [l.undo]])
    below place = place.file < low || end place <= floorOf floors place.file
    (lowered, raised) = splitCopies below watch.fresh
    undoBelow record = end record.place + checksumSize <= floorOf undoFloors record.place.file
    undoLowered = IntMap.map (filter undoBelow) watch.freshUndo
    undoRaised = IntMap.map (filter (not . undoBelow)) watch.freshUndo

-- | The records of walks, sorted into durable ones and the others by the
-- floors of the watch.
sortRecords :: Watch -> [(Int, [BlockRecord])] -> [(Int, [UndoRecord])] -> Watch
sortRecords watch blockWalks undoWalks =
  watch
    { fixed = Map.unionWith joinCopies watch.fixed lowered,
      fresh = Map.unionWith joinCopies watch.fresh raised,
      fixedUndo = IntMap.unionWith (<>) watch.fixedUndo (IntMap.map (filter undoBelow) undoByFile),
      freshUndo = IntMap.unionWith (<>) watch.freshUndo (IntMap.map (filter (not . undoBelow)) undoByFile)
    }
  where
    copies =
      Map.fromListWith
        joinCopies
        [(headerHash r.header, Copies r.header r.txCount [r.place]) | (_, rs) <- blockWalks, r <- rs]
    below place = place.file < watch.low || end place <= floorOf watch.floors place.file
    (lowered, raised) = splitCopies below copies
    undoByFile = IntMap.fromList undoWalks
    undoBelow record = end record.place + checksumSize <= floorOf watch.undoFloors record.place.file

-- | The copies of each block split by a test on their places: those that
-- pass, and the others.
splitCopies :: (Place -> Bool) -> Map BlockHash Copies -> (Map BlockHash Copies, Map BlockHash Copies)
splitCopies test copies = (keep (filter test), keep (filter (not . test)))
  where
    keep f = Map.mapMaybe (\c -> case f c.places of [] -> Nothing; ps -> Just c {places = ps}) copies

-- | Two sets of copies of one block as one.
joinCopies :: Copies -> Copies -> Copies
joinCopies a b = a {places = sort (a.places <> b.places)}

-- | Every answer read again: the durable ones at their places, the others
-- worked out again from the walks. Gives the answers that hold, confirmed
-- by this update, and those that do not.
recheck :: WatchFolder -> Word64 -> Watch -> Attempt WatchFailure (Watch, [Stale])
recheck folder generation watch = do
  checked <- forM (Map.elems watch.answers) $ \answer ->
    if durableAnswer watch answer.located
      then do
        problem <- io (checkLocated folder answer.located)
        maybe (pure ()) (failWith . DurableMoved answer.located.hash) problem
        pure (Right answer {confirmed = Just generation})
      else do
        now <- answerFor folder watch answer.located.hash
        pure $
          if now == Right answer.located
            then Right answer {confirmed = Just generation}
            else Left Stale {was = answer.located, now}
  let kept = [a | Right a <- checked]
  pure
    ( watch {answers = Map.fromList [(a.located.hash, a) | a <- kept]},
      [s | Left s <- checked]
    )

-- | The problem of the places of an answer, if they have one.
checkLocated :: WatchFolder -> Located -> IO (Maybe PlaceProblem)
checkLocated folder located =
  checkBlockAt folder located.hash located.block >>= \case
    Left problem -> pure (Just problem)
    Right _ -> case located.undo of
      Nothing -> pure Nothing
      Just undo -> either Just (const Nothing) <$> checkUndoAt folder located.parent undo

-------------------------------------------------------------------------------
-- Finding a block
-------------------------------------------------------------------------------

-- | Where a block and its undo record are.
data Located = Located
  { hash :: !BlockHash,
    -- | the hash of its parent, which the checksum of its undo record covers
    parent :: !BlockHash,
    block :: !Place,
    -- | none for the genesis block
    undo :: !(Maybe Place),
    -- | its transactions, the coinbase included
    txCount :: !Int
  }
  deriving (Eq, Show)

-- | Why a block is not found yet. Each is for the caller to try again at
-- the next event of the node: none waits.
data NotYet
  = -- | no walk found a block of this hash in the files
    NotWritten
  | -- | the block is at this place and no undo record of its file fits it:
    -- the node has not connected it, or has not written its undo yet
    NoUndoYet !Place
  | -- | the block's header is at this place and the block is not whole
    -- there, or its bytes do not hash to it (a record that the node is
    -- writing, or other bytes since the walk), with what is wrong
    BlockNotWhole !Place !String
  deriving (Eq, Show)

-- | A sentence that says why a block is not found yet.
describeNotYet :: BlockHash -> NotYet -> String
describeNotYet hash = \case
  NotWritten -> "The node's files do not hold block " <> hex <> " yet."
  NoUndoYet place -> printf "Block %s is in block file %d, and its undo record is not written yet." hex place.file
  BlockNotWhole place why -> printf "Block %s at byte %d of block file %d: %s." hex place.offset place.file why
  where
    hex = T.unpack (blockHashToHex hash)

-- | The places of a block that the node has, from the last update, and the
-- watch that keeps the answer to check it at each update. A block that the
-- node has not announced may be a leftover of a past instance: the first
-- copy is the node's only for a block that the node has.
locate :: WatchFolder -> Watch -> BlockHash -> IO (Either WatchFailure (Watch, Either NotYet Located))
locate folder watch hash = runAttempt $ do
  found <- answerFor folder watch hash
  pure $ case found of
    Right located -> (watch {answers = Map.alter (keep located) hash watch.answers}, found)
    Left (NoUndoYet place)
      | place.file < watch.low -> (watch {wanted = IntSet.insert place.file watch.wanted}, found)
    Left _ -> (watch, found)
  where
    keep located = \case
      Just answer
        | answer.located == located && answer.instance_ == watch.stamp.manifests -> Just answer
      _ -> Just Answer {located, instance_ = watch.stamp.manifests, confirmed = Nothing}

-- | What 'locate' answers for a block, from the records of the watch.
answerFor :: WatchFolder -> Watch -> BlockHash -> Attempt WatchFailure (Either NotYet Located)
answerFor folder watch hash = case firstCopy watch hash of
  Nothing -> pure (Left NotWritten)
  Just (copies, place) -> do
    whole <- readWhole folder hash place
    case whole of
      Left why -> pure (Left (BlockNotWhole place why))
      Right ()
        | hash == watch.genesis -> pure (Right (located copies place Nothing))
        | otherwise -> do
            let candidates = undoCandidates watch place.file (copies.txCount - 1)
            fit <- firstFit folder copies.header.prev place.file candidates
            pure (maybe (Left (NoUndoYet place)) (Right . located copies place . Just . (.place)) fit)
  where
    located copies place undo =
      Located {hash, parent = copies.header.prev, block = place, undo, txCount = copies.txCount}

-- | The first copy of a block in the order of the files.
firstCopy :: Watch -> BlockHash -> Maybe (Copies, Place)
firstCopy watch hash = case Map.unionWith joinCopies watch.fixed watch.fresh Map.!? hash of
  Just copies | place : _ <- copies.places -> Just (copies, place)
  _ -> Nothing

-- | The undo records of a file with so many entries, in the order of the
-- file.
undoCandidates :: Watch -> Int -> Int -> [UndoRecord]
undoCandidates watch number entries =
  sortOn (\r -> r.place.offset) [r | r <- inFile watch.fixedUndo <> inFile watch.freshUndo, r.txCount == entries]
  where
    inFile = IntMap.findWithDefault [] number

-- | The first of these undo records of a file whose checksum fits a block
-- of this parent.
firstFit :: WatchFolder -> BlockHash -> Int -> [UndoRecord] -> Attempt WatchFailure (Maybe UndoRecord)
firstFit _ _ _ [] = pure Nothing
firstFit folder parent number candidates =
  readFolder . withNodeFile folder.blocks UndoFile number $ \file ->
    let go = \case
          [] -> pure Nothing
          record : rest ->
            NodeFiles.readUndo folder.blocks.key file record.place parent >>= \case
              Right _ -> pure (Just record)
              Left _ -> go rest
     in go candidates

-- | Whether the block at a place decodes whole, with the hash expected and
-- transactions that hash to the merkle root of its header. The header
-- alone does not tell a block that the node is still writing: the bytes
-- after it can be zeros that decode. The witnesses are not checked: the
-- merkle root does not cover them.
readWhole :: WatchFolder -> BlockHash -> Place -> Attempt WatchFailure (Either String ())
readWhole folder hash place =
  readFolder . withNodeFile folder.blocks BlockFile place.file $ \file ->
    NodeFiles.readBlock folder.blocks.key file place hash >>= \case
      Left why -> pure (Left why)
      Right block
        | buildMerkleRoot (map txHash block.txs) == Right block.header.merkle -> pure (Right ())
        | otherwise -> pure (Left "its transactions do not hash to the merkle root of its header")

-------------------------------------------------------------------------------
-- What may be folded
-------------------------------------------------------------------------------

-- | Every block file numbered below this one is left for good: the node
-- will not write a block in it again, even after an unclean stop.
leftForGood :: Watch -> Int
leftForGood watch = watch.low

-- | Whether the places of an answer are durable: a flush covers them, and
-- the node never writes over them. 'Nothing' for a block that the watch
-- holds no answer for.
durable :: Watch -> BlockHash -> Maybe Bool
durable watch hash = durableAnswer watch . (.located) <$> Map.lookup hash watch.answers

-- | Whether the places of a block are durable.
durableAnswer :: Watch -> Located -> Bool
durableAnswer watch located = blockDurable && undoDurable
  where
    blockDurable = located.block.file < watch.low || end located.block <= floorOf watch.floors located.block.file
    undoDurable = case located.undo of
      Nothing -> True
      Just u -> end u + checksumSize <= floorOf watch.undoFloors u.file

-- | The watch without these blocks, once the settled files hold them: it
-- forgets their answers and their records.
settleWatch :: [BlockHash] -> Watch -> Watch
settleWatch hashes watch =
  watch
    { answers = Map.withoutKeys watch.answers settled,
      fixed = Map.withoutKeys watch.fixed settled,
      fresh = Map.withoutKeys watch.fresh settled,
      fixedUndo = IntMap.map (filter (\r -> notElem r.place undoGone)) watch.fixedUndo
    }
  where
    settled = Set.fromList hashes
    undoGone = [u | h <- hashes, Just a <- [Map.lookup h watch.answers], Just u <- [a.located.undo]]

-------------------------------------------------------------------------------
-- Checking a recorded place
-------------------------------------------------------------------------------

-- | Why a place does not hold the record that it should.
data PlaceProblem
  = -- | the file is not there
    FileMissing !FilePath
  | -- | the record passes the end of the file, which has this size
    PastEnd !FilePath !Int
  | -- | the 8 bytes before the place do not frame a record of its size
    FrameDiffers !FilePath
  | -- | the header at the place is that of another block, or no header
    OtherBlock !(Maybe BlockHash)
  | -- | the checksum of the undo record does not fit the block's parent
    ChecksumWrong
  | -- | the system refused the read, with its error
    Unreadable !String
  deriving (Eq, Show)

-- | A short phrase that says why a place does not hold its record.
describePlaceProblem :: PlaceProblem -> String
describePlaceProblem = \case
  FileMissing path -> path <> " is not there"
  PastEnd path size -> printf "%s ends at byte %d, before the end of the record" path size
  FrameDiffers path -> path <> " has no record of that size at that place"
  OtherBlock (Just other) -> "the place holds block " <> T.unpack (blockHashToHex other)
  OtherBlock Nothing -> "the place holds no block header"
  ChecksumWrong -> "the checksum of the undo record does not fit the block"
  Unreadable why -> "the file cannot be read: " <> why

-- | Whether a block is at a place: the frame before it, and its header,
-- which hashes to it. Gives its header. Reads 88 bytes: cheap enough to
-- check every place of the tip layer at each start and reconnection.
checkBlockAt :: WatchFolder -> BlockHash -> Place -> IO (Either PlaceProblem BlockHeader)
checkBlockAt folder hash place =
  readFramed folder BlockFile place 80 >>= \case
    Left problem -> pure (Left problem)
    Right bytes -> pure $ case runGetS deserialize bytes of
      Left _ -> Left (OtherBlock Nothing)
      Right header
        | headerHash header == hash -> Right header
        | otherwise -> Left (OtherBlock (Just (headerHash header)))

-- | Whether the undo record at a place fits a block of this parent: its
-- frame, and its checksum.
checkUndoAt :: WatchFolder -> BlockHash -> Place -> IO (Either PlaceProblem ())
checkUndoAt folder parent place =
  readFramed folder UndoFile place (place.size + checksumSize) >>= \case
    Left problem -> pure (Left problem)
    Right bytes -> pure (either (const (Left ChecksumWrong)) (const (Right ())) (checkUndo parent bytes))

-- | So many bytes from a place, unmasked, once the frame before it is
-- checked and the record, its checksum included, is found inside the
-- file.
readFramed :: WatchFolder -> Kind -> Place -> Int -> IO (Either PlaceProblem ByteString)
readFramed folder kind place count =
  try (withNodeFile folder.blocks kind place.file framed) >>= \case
    Right result -> pure result
    Left e
      | isDoesNotExistError e -> pure (Left (FileMissing path))
      | otherwise -> pure (Left (Unreadable (show (e :: IOException))))
  where
    path = folder.blocks.path </> fileName kind place.file
    whole = case kind of
      BlockFile -> place.size
      UndoFile -> place.size + checksumSize
    framed file = do
      size <- file.size
      if place.offset < 8 || place.offset + whole > size
        then pure (Left (PastEnd path size))
        else do
          bytes <- unmask folder.blocks.key (place.offset - 8) <$> file.range (place.offset - 8) (8 + count)
          let (frame, content) = B.splitAt 8 bytes
          pure $
            if runGetS ((,) <$> getWord32be <*> getWord32le) frame /= Right (folder.blocks.magic, size32)
              then Left (FrameDiffers path)
              else Right content
    size32 = fromIntegral place.size :: Word32

-------------------------------------------------------------------------------
-- Walks
-------------------------------------------------------------------------------

-- | Whether the first block file starts with the genesis block.
checkGenesis :: WatchFolder -> BlockHash -> Attempt WatchFailure ()
checkGenesis folder genesis = do
  first <- readFolder . withNodeFile folder.blocks BlockFile 0 $ \file ->
    blockRecords folder.blocks.magic folder.blocks.key 0 0 (upTo 300 file)
  case first of
    Right walk | r : _ <- walk.records, headerHash r.header == genesis -> pure ()
    _ -> failWith (GenesisDiffers (folder.blocks.path </> fileName BlockFile 0))

-- | The places of a settled block, checked.
checkSettled :: WatchFolder -> Settled -> Attempt WatchFailure ()
checkSettled folder settled = do
  header <- io (checkBlockAt folder settled.hash settled.block)
  parent <- orFail (either (Left . SettledMoved settled.hash) (Right . (.prev)) header)
  case settled.undo of
    Nothing -> pure ()
    Just undo -> attempt (either (Left . SettledMoved settled.hash) Right <$> checkUndoAt folder parent undo)

-- | The block records of every block file from a number, each file from
-- an offset. A file that has a floor, the end of its durable records, and
-- is gone or shorter, fails.
walkBlocks :: (Int -> Int) -> IntMap Int -> Int -> WatchFolder -> Attempt WatchFailure [(Int, [BlockRecord])]
walkBlocks from floors low folder = do
  numbers <- readFolder (fileNumbers folder.blocks BlockFile)
  gone floors BlockFile numbers folder
  forM (filter (>= low) numbers) $ \number ->
    (number,) <$> walkFile folder BlockFile blockRecords number (from number) (floorOf floors number)

-- | The undo records of the undo files that a test chooses, each from an
-- offset, with the same check of the floors.
walkUndo :: (Int -> Int) -> IntMap Int -> (Int -> Bool) -> WatchFolder -> Attempt WatchFailure [(Int, [UndoRecord])]
walkUndo from floors chosen folder = do
  numbers <- readFolder (fileNumbers folder.blocks UndoFile)
  gone floors UndoFile numbers folder
  forM (filter chosen numbers) $ \number ->
    (number,) <$> walkFile folder UndoFile undoRecords number (from number) (floorOf floors number)

-- | Fails if a file that has durable records is no longer in the folder.
gone :: IntMap Int -> Kind -> [Int] -> WatchFolder -> Attempt WatchFailure ()
gone floors kind numbers folder =
  case [(n, f) | (n, f) <- IntMap.toList floors, f > 0, not (IntSet.member n present)] of
    (n, f) : _ -> failWith (FileShrank (folder.blocks.path </> fileName kind n) 0 f)
    [] -> pure ()
  where
    present = IntSet.fromList numbers

-- | The records of a file from an offset. A file shorter than its floor
-- fails. A walk that meets a record that passes the end of the file, which
-- the node may be writing, stops before it.
walkFile ::
  WatchFolder ->
  Kind ->
  (Word32 -> XorKey -> Int -> Int -> File IO -> IO (Either FileError (Walk record))) ->
  Int ->
  Int ->
  Int ->
  Attempt WatchFailure [record]
walkFile folder kind walk number from floor' = do
  result <- readFolder . withNodeFile folder.blocks kind number $ \file -> do
    size <- file.size
    if size < floor'
      then pure (Left size)
      else Right <$> walkUpTo file
  case result of
    Left size -> failWith (FileShrank (folder.blocks.path </> fileName kind number) size floor')
    Right records -> pure records
  where
    run = walk folder.blocks.magic folder.blocks.key number from
    walkUpTo file =
      run file >>= \case
        Right done -> pure done.records
        Left (TruncatedRecord _ at) -> either (const []) (.records) <$> run (upTo at file)

-- | A file as if it ended at an offset.
upTo :: Int -> File IO -> File IO
upTo stop file =
  File
    { size = min stop <$> file.size,
      range = \offset count -> file.range offset (max 0 (min count (stop - offset)))
    }

-- | A read of the folder, its failure of the system a 'NodeUnreadable'.
readFolder :: IO a -> Attempt WatchFailure a
readFolder action = attempt (either (Left . NodeUnreadable . show) Right <$> tryIO action)

-- | The floor of a file: where its records that are not durable start.
floorOf :: IntMap Int -> Int -> Int
floorOf floors number = IntMap.findWithDefault 0 number floors

-- | The first byte after the bytes of a place.
end :: Place -> Int
end place = place.offset + place.size

-- | Bytes of the checksum after undo data.
checksumSize :: Int
checksumSize = 32

-- | An action, or the error of the system that it threw.
tryIO :: IO a -> IO (Either IOException a)
tryIO = try
