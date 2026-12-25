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
--   bytes a record, and the checksum of an undo record, through a buffer
--   that grows while the records follow each other ('bufferedFile').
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
-- Seen with both nodes in the tests (Bitcoin Core 32.1 and Bitcoin Cash
-- Node 29.2.0, killed with @SIGKILL@; the test is in
-- @Haskoin.Store.SharedNodeSpec@, which crosses files), and read in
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
-- = What the nodes do within one instance
--
-- Read in their sources (@FindNextBlockPos@, @FindUndoPos@,
-- @FlatFileSeq::Allocate@ and @FlatFileSeq::Flush@ of Bitcoin Core;
-- @FindBlockPos@, @FindUndoPos@ and @FlushBlockFile@ of Bitcoin Cash
-- Node): __within one instance a node only appends to its block and undo
-- files and never writes over a record__.
--
-- * A block goes at the used size of the node's last block file, which
--   then grows by the record; a new file takes the next number. A block
--   that the node has already is not written again.
-- * An undo record goes at the used size of the undo file of the block's
--   own number, which can be an older file than the last block file:
--   blocks arrive out of order, and are connected in order.
-- * Room reserved ahead (@AllocateFileRange@) lies after the used size,
--   and a file is cut, when the node leaves it or stops, to its used size
--   only: Bitcoin Cash Node cuts an undo file that later grows again, at
--   its end.
-- * Bitcoin Core with an assumeutxo snapshot appends to two block files
--   at once (@m_blockfile_cursors@): blocks below the snapshot's height to
--   one, above it to the other. Each is still only appended to. The walks
--   here look for new blocks from the last file where 'locate' gave one;
--   a block in the other is found when a look fails ('deepen').
--
-- = The design
--
-- __Which copy.__ A leftover can be a copy of a block that the node wrote
-- again: on a real network the node downloads the same blocks again after
-- a crash. Since leftovers lie after what the present instance wrote, the
-- node's own copy of a block is __the first copy in the order of the
-- files__. 'locate' gives that one, and the first undo record of its file
-- that is the block's: its checksum fits the block's parent, and its coins
-- are the outputs that the block spends, as the store knows them
-- ('Spends'). The checksum names the parent, not the block, so a sibling's
-- record fits it too (@firstFit@). This holds for a block that the node
-- has, and only for one: the caller says which it asks for ('Asked').
-- Where only one record of the file can be such a block's, by its checksum
-- and its count of coins for each transaction, it is the block's, and the
-- store is not asked for the coins (@ownUndo@). A
-- block that the node forgot has only leftovers, and its look changes no
-- cursor.
--
-- __Cursors.__ In each file, the end of the last record that 'locate'
-- gave in this instance for a block that the node has ('HeldByNode') is
-- a __cursor__: everything below it was written
-- by this instance, or is durable, and the node writes nothing there until
-- it starts again. A place below the cursors is 'vouched' for: a check of
-- its frame and header ('checkBlockAt', 'checkUndoAt') is enough to take
-- it again, with no walk, as when the store takes back a block and takes
-- it again. Above the cursors, records may be leftovers.
--
-- __Which walks.__ Each 'updateWatch' walks each file from where the last
-- walk stopped: every record is read once in an instance, whatever the
-- count of blocks since the last flush. Before 'locate' gives a place
-- above the cursors, it walks again from the cursors up to it
-- (@walkGaps@): the node may have written its own copy of the block over
-- a leftover that the earlier walk had read, at a place before the
-- leftover's. The cursors then move past those bytes, which are not walked
-- again. A block that no look finds makes the next update walk again from
-- the cursors ('deepen').
--
-- __Which files.__ A main network has some thousands of files, so an update
-- lists the folder only when it walks again from the cursors or the floors
-- ('deepen', and a start of the node). Any other asks by name for the
-- files from 'current' on, up to the first number that is not there
-- (@filesFrom@): the node gives a new block file the number after its
-- last. An undo file has the number of a block file. Should a number be
-- missing between two files, no look finds the blocks after it, and the
-- next update lists the folder.
--
-- __Forgetting.__ 'locate' forgets the block that it gives, and its undo
-- record: the caller records the places in its database, and the watch
-- keeps only what tells whether the node vouches for them, the cursors and
-- the floors. What it holds is the records that walks found and 'locate'
-- did not give: blocks ahead of the store, and the few that the node
-- wrote and never connected. The memory and the work of a block do not
-- grow with the blocks before it. An undo record is looked up by its count
-- of entries, or, when the store recorded one for the block, by the first
-- 8 bytes of that record's checksum, which each walk reads: on a chain
-- of small blocks nearly every record has the same count, and trying
-- them all for each block would make the check of the store's chain grow
-- with the square of the records of a file.
--
-- __Seeing a flush.__ The node writes its block index, a LevelDB folder
-- (@blocks\/index@ of its data directory), only at a flush, once it runs.
-- LevelDB appends each write to its log (@*.log@), and makes a new
-- manifest (@MANIFEST-*@) each time the database is opened, so at each
-- start of the node: neither node sets @reuse_logs@, without which
-- @VersionSet::ReuseManifest@ declines, and the number of a new manifest
-- is always larger than the last. It then writes the name of the manifest
-- to a new file, which it renames to @CURRENT@, and touches that file no
-- more until it is opened again. The names of the manifests and the time
-- of @CURRENT@ name the instance of the node (@NodeRun@): a node that
-- makes its index anew (@-reindex@) starts the numbers of the manifests
-- again, and the time tells the two apart. A t'IndexStamp' is the instance
-- and the names and sizes of the logs:
--
-- * the same instance and other logs: a flush happened in between;
-- * another instance: the node started again, perhaps after a crash.
--
-- Seek compaction, the only change that LevelDB makes without a write,
-- touches neither the logs, nor the manifest's name, nor @CURRENT@. A start
-- of the node cannot be missed: each update compares its stamp with the
-- stamp after the last one, and an update during which the node started
-- keeps the stamp from before it, so that the next update sees the start.
--
-- __Becoming durable.__ Each update ends with the cursors as they are,
-- its __marks__, and then reads the stamp: the bytes below the marks were
-- in the files before. When the next update sees a flush with the same
-- manifest, the floors move to the marks: those bytes were on disk before
-- the node wrote its index. The last block file of a floor is
-- 'leftForGood'.
--
-- __A start of the store.__ A watch keeps nothing on disk, so a new one
-- vouches for nothing, and each place that the store recorded must be
-- looked for. That is work for nothing when the node still runs the
-- instance in which the store checked them: it only appended to its files
-- since. The store remembers that instance ("Haskoin.Store.Node.Checked"),
-- and 'startWatchKnowing' starts as if 'locate' had given each of those
-- places, without a read of them: the cursors are after the last of each
-- file, and the walks cover the bytes that no such place covers, whether
-- they lie before the last place or after it.
--
-- __A start of the node.__ An update that sees another instance goes back
-- to the floors: the cursors and the marks are the floors again, every
-- record above them is forgotten and walked again, and the node vouches
-- for no place above them. The caller checks again the places that it
-- recorded above the floors ("Haskoin.Store.Node.Shared",
-- @checkRecorded@): a place recorded in the past instance can now hold
-- other bytes, or the same bytes that the node is about to write over.
--
-- = What the caller does
--
-- 1. 'startWatchKnowing', from the first file that the store knows may not
--    be left for good, with the places that it recorded if they were
--    checked in the instance of the node that still runs. A folder of
--    another network or that was replaced fails here ('GenesisDiffers').
-- 2. At each event of the node (a block announced, a reconnection):
--    'updateWatch', then 'locate' for each block wanted, 'HeldByNode' for
--    a block that the node said it has on its best chain after that
--    update. A block that is
--    not there yet is 'NotYet', and the next event tries again. Nothing
--    here waits on a clock.
-- 3. The places that the store recorded become 'durable' at the node's
--    next flush of the same instance.
-- 4. At every start of the node, and at a start of the store that did not
--    know the places, check each place that the store recorded:
--    where the node vouches for it, at its place ('checkBlockAt',
--    'checkUndoAt'); elsewhere, with 'locate', for the blocks that the
--    node has: the others are the store's to take back. 'locate' takes
--    the recorded place of a block in a file left for good, which no
--    walk reads, and walks the undo file of its number for its undo
--    record: the node vouches for that record only once a look gave it.
--
-- = What it does not do
--
-- It checks no rule of the chain: a block is the bytes whose header has
-- its hash, and an undo record the bytes whose checksum fits the block's
-- parent and whose coins are the outputs that its inputs spend, or the only
-- ones that can be the block's. It never
-- writes in the folder and takes no lock. It does not re-place a stale
-- place: the caller decides.
module Haskoin.Store.Node.Watch
  ( -- * The folder
    WatchFolder (..),
    openWatchFolder,
    openWatchFolderWith,

    -- * Flushes of the node
    NodeRun (..),
    IndexStamp (..),
    readIndexStamp,
    StampChange (..),
    compareStamps,

    -- * The watch
    Watch (..),
    HeldUndo (..),
    Held (..),
    WatchFailure (..),
    describeWatchFailure,
    startWatch,
    Known (..),
    startWatchKnowing,
    Update (..),
    updateWatch,
    deepen,

    -- * Finding a block
    Asked (..),
    RecordedPlaces (..),
    Located (..),
    NotYet (..),
    describeNotYet,
    Spent (..),
    Coin (..),
    Spends,
    locate,
    ReadAhead,
    readAhead,
    locateAhead,
    sameUndo,

    -- * What is durable
    leftForGood,
    durable,
    vouched,

    -- * Checking a recorded place
    PlaceProblem (..),
    checkBlockAt,
    checkUndoAt,
    checkPlaces,
  )
where

import Control.Applicative ((<|>))
import Control.Exception (IOException, displayException, evaluate, try)
import Control.Monad (filterM, forM, forM_, join, mfilter, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode, getBE, getLE, runGet)
import Data.Foldable (toList)
import Data.Functor ((<&>))
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List (isPrefixOf, isSuffixOf, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust, isNothing, listToMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.Word (Word32, Word64)
import GHC.Records (HasField)
import Haskoin.Block.Common (Block (..), BlockHash, BlockHeader (..), blockHashToHex, headerHash)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Network.Kind (KnownChain)
import Haskoin.Store.Attempt (Attempt, attempt, failWith, runAttempt)
import Haskoin.Store.BlockFiles
  ( BlockReader (..),
    Kind (..),
    fileName,
    fileNumbers,
    openNodeReader,
    withListedFile,
    withNodeFile,
  )
import Haskoin.Store.NodeFiles
  ( BlockRecord (..),
    File (..),
    FileError (..),
    GenesisMismatch (..),
    Place (..),
    UndoRecord (..),
    Utxo (..),
    Walk (..),
    XorKey,
    blockRecords,
    bufferedFile,
    checkFirstRecord,
    checkUndo,
    checksumHead,
    decodeUndo,
    describeGenesisMismatch,
    recordsUpTo,
    undoRecordsSummed,
    unmask,
  )
import Haskoin.Store.NodeFiles qualified as NodeFiles
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut, txHash, txHashToHex)
import System.Directory (doesFileExist, getFileSize, getModificationTime, listDirectory)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import Text.Printf (printf)

-------------------------------------------------------------------------------
-- The folder
-------------------------------------------------------------------------------

-- | The two folders of a node that the watch reads.
data WatchFolder (n :: Net) = WatchFolder
  { -- | the @blocks@ folder, with the key and the magic of its files
    blocks :: !(BlockReader n),
    -- | the block index of the node, @blocks\/index@ of its data directory.
    -- It is not always inside 'blocks': @-blocksdir@ moves the block files
    -- and leaves the index in the data directory.
    index :: !FilePath,
    -- | the header of the block that the first block file must start with:
    -- the genesis block of the network
    genesisHeader :: !BlockHeader
  }

-- | The folders of a node of this network: its blocks folder, whose
-- @xor.dat@ is read, and its block index. A folder that
-- 'openNodeReader' refuses is 'NodeUnreadable'.
openWatchFolder :: Network n -> FilePath -> FilePath -> IO (Either WatchFailure (WatchFolder n))
openWatchFolder network = openWatchFolderWith network.genesisHeader network

-- | 'openWatchFolder' with the header of the genesis block given: it exists for the tests only.
openWatchFolderWith ::
  BlockHeader -> Network n -> FilePath -> FilePath -> IO (Either WatchFailure (WatchFolder n))
openWatchFolderWith genesisHeader network blocksPath indexPath =
  tryIO (openNodeReader network blocksPath) >>= \case
    Left e -> pure (Left (NodeUnreadable (show e)))
    Right (Left e) -> pure (Left (NodeUnreadable (displayException e)))
    Right (Right blocks) -> pure (Right WatchFolder {blocks, index = indexPath, genesisHeader})

-------------------------------------------------------------------------------
-- Flushes of the node
-------------------------------------------------------------------------------

-- | One instance of the node, as its block index names it: see the head of
-- the module. Two that are equal are the same, across starts of the store
-- too, if they have the time.
data NodeRun = NodeRun
  { -- | the names of the manifests, sorted: a new one at each start
    manifests :: ![FilePath],
    -- | when the file @CURRENT@ was written, which each start of the node
    -- does once; 'Nothing' if there is none, as LevelDB never leaves it
    opened :: !(Maybe UTCTime)
  }
  deriving (Eq, Show, Read)

-- | What the files of the block index of the node are at a moment: see
-- the head of the module.
data IndexStamp = IndexStamp
  { run :: !NodeRun,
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
      | null found.run.manifests -> pure (Left (IndexUnreadable dir "it has no MANIFEST file"))
      | otherwise -> pure (Right found)
  where
    stamp = do
      names <- sort <$> listDirectory dir
      opened <- ifThere (getModificationTime (dir </> "CURRENT"))
      logs <- forM (filter (".log" `isSuffixOf`) names) $ \name -> (name,) <$> ifThere (getFileSize (dir </> name))
      pure IndexStamp {run = NodeRun {manifests = filter ("MANIFEST-" `isPrefixOf`) names, opened}, logs}
    ifThere look =
      try look >>= \case
        Right found -> pure (Just found)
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
  | before.run /= after.run = Reopened
  | before.logs /= after.logs = Flushed
  | otherwise = Unchanged

-------------------------------------------------------------------------------
-- The watch
-------------------------------------------------------------------------------

-- | An undo record that the watch holds: its place, its count of entries
-- (the transactions of its block but the coinbase), and the first 8 bytes
-- of its checksum ('checksumHead'), which tell its copies from the other
-- records with no read.
data Held = Held
  { place :: {-# UNPACK #-} !Place,
    txCount :: !Int,
    checksum :: !Word64
  }
  deriving (Eq, Show)

-- | The undo records of one file that the watch holds, found three ways:
-- by where they end, by their count of entries in the order of the file
-- (@heldOfCount@), and by the first 8 bytes of their checksum
-- (@heldCopies@).
--
-- The last is what keeps the check of the store's chain linear. A block
-- is tried against the records of its count of entries in the order of the
-- file, until one has a checksum that fits its parent, and each try reads
-- the record. On a chain of small blocks most blocks have a coinbase only,
-- so a file holds very many records of the same count, and trying them all
-- for each block would grow with the square of the records of a file. A
-- block whose database recorded its undo record is found by the checksum of
-- that record, among the copies that the watch holds, with no other read
-- ('locate').
--
-- The first keeps the walk before each block linear too: the records that
-- it replaces are found by where it started and stopped, with no look at
-- the others. No two records held end at the same byte: a walk finds one
-- record at most that ends there, and takes the place of those held in the
-- bytes that it read.
data HeldUndo = HeldUndo
  { -- | by the first byte after the record and its checksum
    byEnd :: !(IntMap Held),
    -- | the ends of the records of each count of entries
    byCount :: !(IntMap IntSet),
    -- | the ends of the records of each checksum, by its first 8 bytes as
    -- an 'Int'
    byChecksum :: !(IntMap IntSet)
  }
  deriving (Eq, Show)

-- | The first byte after an undo record and its checksum.
undoEnd :: Place -> Int
undoEnd place = end place + checksumSize

-- | No record.
heldEmpty :: HeldUndo
heldEmpty = HeldUndo IntMap.empty IntMap.empty IntMap.empty

-- | A record added, in the place of one that ends where it does.
heldInsert :: HeldUndo -> Held -> HeldUndo
heldInsert held r =
  HeldUndo
    { byEnd = IntMap.insert at r others.byEnd,
      byCount = add r.txCount others.byCount,
      byChecksum = add (sumKey r.checksum) others.byChecksum
    }
  where
    at = undoEnd r.place
    others = heldDelete held at
    add key = IntMap.insertWith IntSet.union key (IntSet.singleton at)

-- | The records whose place passes a test.
heldFilter :: (Place -> Bool) -> HeldUndo -> HeldUndo
heldFilter test held = foldl' heldDelete held (IntMap.keys (IntMap.filter (not . test . (.place)) held.byEnd))

-- | The records held but the one that ends at this byte.
heldDelete :: HeldUndo -> Int -> HeldUndo
heldDelete held at = case IntMap.lookup at held.byEnd of
  Nothing -> held
  Just r ->
    HeldUndo
      { byEnd = IntMap.delete at held.byEnd,
        byCount = remove r.txCount held.byCount,
        byChecksum = remove (sumKey r.checksum) held.byChecksum
      }
  where
    remove = IntMap.update (nonEmpty . IntSet.delete at)
    nonEmpty set = if IntSet.null set then Nothing else Just set

-- | The records with so many entries, in the order of the file.
heldOfCount :: Int -> HeldUndo -> [Held]
heldOfCount entries held = heldAt held (IntMap.lookup entries held.byCount)

-- | The records with so many entries whose checksum starts with these 8
-- bytes, in the order of the file: the copies of a record of that
-- checksum, and once in 2^64 another record.
heldCopies :: Int -> Word64 -> HeldUndo -> [Held]
heldCopies entries checksum held =
  filter ((== entries) . (.txCount)) (heldAt held (IntMap.lookup (sumKey checksum) held.byChecksum))

-- | The records that end at these bytes, in the order of the file.
heldAt :: HeldUndo -> Maybe IntSet -> [Held]
heldAt held ends = [r | at <- maybe [] IntSet.toAscList ends, Just r <- [IntMap.lookup at held.byEnd]]

-- | The first 8 bytes of a checksum as the key of an 'IntMap'.
sumKey :: Word64 -> Int
sumKey = fromIntegral

-- | What the walks of the node's files found, and how far this instance
-- of the node vouches for them: see the head of the module. Its size does
-- not grow with the blocks that the store takes in: what 'locate' gave is
-- forgotten, and the store's database keeps it. The fields are open for
-- tests and reports; change a watch only through the functions of this
-- module.
data Watch = Watch
  { -- | the genesis block of the network, which has no undo record
    genesis :: !BlockHash,
    -- | every block file below it is left for good
    low :: !Int,
    -- | the block file from which updates walk: the last one where
    -- 'locate' gave a block that the node has in this instance of the
    -- node, or 'low'. The
    -- node writes blocks only in its last file until it starts again, and
    -- undo records in older files only for blocks of those files, which
    -- 'locate' asks for ('wanted').
    current :: !Int,
    -- | where the records that are not durable start, in each block file
    -- from 'low' (0 for a file not named)
    floors :: !(IntMap Int),
    -- | the same in each undo file
    undoFloors :: !(IntMap Int),
    -- | in each block file, the end of the records that this instance of
    -- the node wrote or that are durable: the floor, or the end of the last
    -- block that the node has which 'locate' gave there, if further. The
    -- node writes nothing below it until it starts again.
    cursors :: !(IntMap Int),
    -- | the same in each undo file
    undoCursors :: !(IntMap Int),
    -- | the cursors at the end of the last update: what the next update
    -- makes durable if it sees a flush
    marks :: !(IntMap Int),
    -- | the same in each undo file
    undoMarks :: !(IntMap Int),
    -- | in each block file, where the last walk stopped: the next one
    -- starts there. Records between a cursor and this end may be leftovers
    -- of a past instance, which 'locate' walks again before it gives one.
    walked :: !(IntMap Int),
    -- | the same in each undo file
    undoWalked :: !(IntMap Int),
    -- | the places of the blocks that walks found and 'locate' has not
    -- given, by hash: more than one for a block that the files hold twice
    seen :: !(Map BlockHash (Set Place)),
    -- | the same blocks, by file and by the first byte after the block: a
    -- walk before a block finds with it the ones that it replaces, with no
    -- look at the others. No two end at the same byte (@HeldUndo@)
    seenEnds :: !(IntMap (IntMap BlockHash)),
    -- | the undo records that walks found and 'locate' has not given, by
    -- file: never one below the floor of its file ('startWatch')
    seenUndo :: !(IntMap HeldUndo),
    -- | the undo files below 'low' that the next update walks, for a
    -- block that 'locate' found without its undo record
    wanted :: !IntSet,
    -- | the stamp of the block index after the last update
    stamp :: !IndexStamp
  }
  deriving (Eq, Show)

-- | Why the node's files cannot be followed. Each is for an operator to
-- act on: nothing here is repaired in silence.
data WatchFailure
  = -- | the first block file does not start with the genesis block of the
    -- network: the folder is another node's, of another network, or was
    -- replaced
    GenesisDiffers !FilePath !GenesisMismatch
  | -- | a block, or its undo record, is no longer at a place that the
    -- node had flushed: the node was reindexed, or its files were replaced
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
  GenesisDiffers path mismatch ->
    path
      <> " does not start with the genesis block of the network: "
      <> describeGenesisMismatch mismatch
      <> ". The folder is not that of a node of this network, or it was replaced.\
         \ Check the folder, or bootstrap the store again."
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

-- | The first walk, from the first block file that may not be left for
-- good: see the head of the module. Every file from it is walked from its
-- start once, and every record is held until 'locate' gives it. The files
-- below it are taken as left for good: the caller knows it from an
-- earlier watch ('low') or from the flush of a bootstrap
-- ('Haskoin.Store.Database.Schema.leftForGoodTag'), and 0 walks every
-- file. Its memory and its time are those of the files from it, not of
-- the chain: on a main network, a few files.
startWatch :: WatchFolder n -> Int -> IO (Either WatchFailure Watch)
startWatch folder low = fmap fst <$> startWatchKnowing folder low Nothing

-- | The places of the blocks that a store recorded in files from the first
-- not left for good, and of others if it likes, checked in this instance
-- of the node: each is the node's own copy, which 'locate' gave, or which
-- the node vouched for ('vouched').
data Known = Known
  { run :: !NodeRun,
    places :: [RecordedPlaces]
  }

-- | 'startWatch' with places that the store knows, and whether they were
-- taken: only if the node still runs the instance in which they were
-- checked, and its files hold as many bytes. The watch is then the one that
-- 'startWatch' gives, once 'locate' gave it each of those blocks: it
-- vouches for their places, and holds the other records of the files. No
-- byte of those places is read. The walks read what lies between them too:
-- a node writes blocks in the order in which they come, so one that the
-- store does not have yet can lie before one that it has.
startWatchKnowing :: WatchFolder n -> Int -> Maybe Known -> IO (Either WatchFailure (Watch, Bool))
startWatchKnowing folder low known =
  readIndexStamp folder.index >>= \case
    Left failure -> pure (Left failure)
    Right stamp
      | Just k <- known,
        k.run == stamp.run,
        isJust stamp.run.opened ->
          firstWalk folder low stamp k.places >>= \case
            -- a file that holds less than the places: they are not known
            Left (FileShrank {}) -> unknown stamp
            walked -> pure ((,True) <$> walked)
      | otherwise -> unknown stamp
  where
    unknown stamp = fmap (,False) <$> firstWalk folder low stamp []

-- | The first walk, from a file, after this stamp, of the bytes that these
-- places do not cover ('startWatchKnowing').
firstWalk :: WatchFolder n -> Int -> IndexStamp -> [RecordedPlaces] -> IO (Either WatchFailure Watch)
firstWalk folder low stamp0 places = runAttempt $ do
  checkGenesis folder genesis
  let listed kind = filter (>= low) <$> readFolder (fileNumbers folder.blocks kind)
  blockWalks <- listed BlockFile >>= \numbers -> walkBlocks (partsOf blocks) cursors numbers folder
  undoWalks <- listed UndoFile >>= \numbers -> walkUndo (partsOf undos) undoCursors numbers folder
  stamp1 <- attempt (readIndexStamp folder.index)
  -- a node that started again during the walks: the next update goes back
  -- to the floors
  pure (absorb started blockWalks undoWalks) {stamp = laterStamp stamp0 stamp1}
  where
    genesis = headerHash folder.genesisHeader
    started =
      Watch
        { genesis,
          low,
          current = maybe low (max low . fst) (IntMap.lookupMax blocks),
          floors = IntMap.empty,
          undoFloors = IntMap.empty,
          cursors,
          undoCursors,
          marks = IntMap.empty,
          undoMarks = IntMap.empty,
          walked = IntMap.empty,
          undoWalked = IntMap.empty,
          seen = Map.empty,
          seenEnds = IntMap.empty,
          seenUndo = IntMap.empty,
          wanted = IntSet.empty,
          stamp = stamp0
        }
    blocks = covered [(p.block, end p.block) | p <- places]
    undos = covered [(u, undoEnd u) | p <- places, Just u <- [p.undo]]
    cursors = IntMap.map maximum blocks
    undoCursors = IntMap.map maximum undos
    partsOf known number = maybe toTheEnd (uncovered 0 . IntMap.toAscList) (IntMap.lookup number known)
    toTheEnd = [(0, Nothing)]
    -- in each file, where each record starts, its frame included, and
    -- where it ends
    covered records =
      IntMap.fromListWith IntMap.union [(p.file, IntMap.singleton (p.offset - 8) stop) | (p, stop) <- records]

-- | The parts of a file, each from an offset up to another or to the end of
-- the file, that records do not cover: from the first offset, with where
-- each record starts and ends, in the order of the file.
uncovered :: Int -> [(Int, Int)] -> [(Int, Maybe Int)]
uncovered from = \case
  [] -> [(from, Nothing)]
  (start, stop) : rest -> [(from, Just start) | start > from] <> uncovered (max from stop) rest

-- | The stamp to keep after reads made between two stamps: the later one,
-- unless the node started again in between, when the earlier one makes
-- the next update see the start, and go back to the floors.
laterStamp :: IndexStamp -> IndexStamp -> IndexStamp
laterStamp before after
  | before.run == after.run = after
  | otherwise = before

-- | What an update did.
data Update = Update
  { watch :: !Watch,
    -- | what happened to the block index since the last update
    change :: !StampChange
  }

-- | A walk of the files where the node may have written since the last
-- walk, and what became durable: see the head of the module. Call it at
-- each event of the node, before 'locate'. It reads each record once in
-- an instance of the node: what it costs does not grow with the blocks
-- that the node wrote before.
updateWatch :: WatchFolder n -> Watch -> IO (Either WatchFailure Update)
updateWatch folder watch = runAttempt $ do
  stamp0 <- attempt (readIndexStamp folder.index)
  let change = compareStamps watch.stamp stamp0
      w = case change of
        Flushed -> promote watch
        Reopened -> backToFloors watch
        Unchanged -> watch
  blockNumbers <-
    if IntMap.null w.walked
      then filter (>= w.current) <$> readFolder (fileNumbers folder.blocks BlockFile)
      else filesFrom folder w.current
  undoNumbers <-
    filterM (isThere folder UndoFile) (IntSet.toAscList (IntSet.union w.wanted (IntSet.fromList blockNumbers)))
  blockWalks <- walkBlocks (\n -> [(walkedFrom w n, Nothing)]) w.floors blockNumbers folder
  undoWalks <- walkUndo (\n -> [(undoWalkedFrom w n, Nothing)]) w.undoFloors undoNumbers folder
  stamp1 <- attempt (readIndexStamp folder.index)
  let done = absorb w {wanted = IntSet.empty} blockWalks undoWalks
  pure
    Update
      { watch = done {marks = done.cursors, undoMarks = done.undoCursors, stamp = laterStamp stamp0 stamp1},
        change
      }

-- | The watch for the walks again from the cursors: every record at or
-- above them is forgotten, and walked again by the next update. For a
-- block that the node has and the walks did not find: the node can have
-- written it over a leftover that a walk had read.
deepen :: Watch -> Watch
deepen watch =
  (seenFilter (vouchedBlock watch) watch)
    { current = watch.low,
      walked = IntMap.empty,
      undoWalked = IntMap.empty,
      seenUndo = IntMap.map (heldFilter (vouchedUndo watch)) watch.seenUndo
    }

-- | The marks of the last update made durable by a flush: the floors move
-- to them. The bytes below a mark were in the files before that update
-- read the stamp, so before the node wrote its index.
promote :: Watch -> Watch
promote watch =
  watch
    { low,
      current = max low watch.current,
      floors,
      undoFloors,
      cursors = IntMap.unionWith max watch.cursors floors,
      undoCursors = IntMap.unionWith max watch.undoCursors undoFloors
    }
  where
    low = maximum (watch.low : [n | (n, e) <- IntMap.toList floors, e > 0])
    floors = IntMap.unionWith max watch.floors watch.marks
    undoFloors = IntMap.unionWith max watch.undoFloors watch.undoMarks

-- | The watch after a start of the node: it vouches for nothing above the
-- floors, and walks again from them.
backToFloors :: Watch -> Watch
backToFloors watch =
  (seenFilter (durableBlock watch) watch)
    { current = watch.low,
      cursors = watch.floors,
      undoCursors = watch.undoFloors,
      marks = watch.floors,
      undoMarks = watch.undoFloors,
      walked = IntMap.empty,
      undoWalked = IntMap.empty,
      seenUndo = IntMap.map (heldFilter (durableUndo watch)) watch.seenUndo
    }

-- | The records of walks added to the watch, each walk with its file, the
-- offset where it started, and the offset where it was to end if it was
-- not to go to the end of the file. The records that the watch held in
-- the bytes of a walk go first: the walk read those bytes again. A walk to
-- the end of a file is where the next one starts.
absorb ::
  Watch -> [(Int, Int, Maybe Int, [BlockRecord])] -> [(Int, Int, Maybe Int, [(UndoRecord, Word64)])] -> Watch
absorb watch blockWalks undoWalks = foldl' undoWalk (foldl' blockWalk watch blockWalks) undoWalks
  where
    blockWalk w (n, from, upto, rs) =
      let (replaced, ends) = endingIn from upto (IntMap.findWithDefault IntMap.empty n w.seenEnds)
          found = [(headerHash r.header, r.place) | r <- rs]
          others = IntMap.foldlWithKey' (\seen at hash -> forgetPlace hash n at seen) w.seen replaced
       in w
            { seen =
                foldl' (\seen (hash, place) -> Map.insertWith Set.union hash (Set.singleton place) seen) others found,
              seenEnds =
                IntMap.insert n (foldl' (\m (hash, place) -> IntMap.insert (end place) hash m) ends found) w.seenEnds,
              walked = walkedTo (stopOf from 0 rs) upto n w.walked
            }
    undoWalk w (n, from, upto, rs) =
      let held = IntMap.findWithDefault heldEmpty n w.seenUndo
          (replaced, _) = endingIn from upto held.byEnd
          found = [Held {place = r.place, txCount = r.txCount, checksum} | (r, checksum) <- rs]
       in w
            { seenUndo =
                IntMap.insert n (foldl' heldInsert (foldl' heldDelete held (IntMap.keys replaced)) found) w.seenUndo,
              undoWalked = walkedTo (stopOf from checksumSize (map fst rs)) upto n w.undoWalked
            }
    walkedTo stop upto n = if isNothing upto then IntMap.insert n stop else id

-- | What ends in the bytes that a walk read, from an offset and up to
-- another if one is given, and what does not, by where each ends.
endingIn :: Int -> Maybe Int -> IntMap a -> (IntMap a, IntMap a)
endingIn from upto byEnd = (inside, IntMap.union before after)
  where
    (before, rest) = IntMap.spanAntitone (<= from) byEnd
    (inside, after) = maybe (rest, IntMap.empty) (\stop -> IntMap.spanAntitone (<= stop) rest) upto

-- | The blocks that walks found but the copy of this one that ends at a
-- byte of a file.
forgetPlace :: BlockHash -> Int -> Int -> Map BlockHash (Set Place) -> Map BlockHash (Set Place)
forgetPlace hash number at = Map.update (nonEmpty . Set.filter (\p -> p.file /= number || end p /= at)) hash
  where
    nonEmpty places = if Set.null places then Nothing else Just places

-- | The watch with only the blocks that walks found at places that pass a
-- test.
seenFilter :: (Place -> Bool) -> Watch -> Watch
seenFilter test watch =
  watch
    { seen,
      seenEnds =
        IntMap.fromListWith
          IntMap.union
          [(p.file, IntMap.singleton (end p) hash) | (hash, places) <- Map.toList seen, p <- Set.toList places]
    }
  where
    seen = Map.filter (not . Set.null) (Map.map (Set.filter test) watch.seen)

-- | Where the next walk of a block file starts.
walkedFrom :: Watch -> Int -> Int
walkedFrom watch number = max (cursorOf watch number) (IntMap.findWithDefault 0 number watch.walked)

-- | Where the next walk of an undo file starts.
undoWalkedFrom :: Watch -> Int -> Int
undoWalkedFrom watch number = max (undoCursorOf watch number) (IntMap.findWithDefault 0 number watch.undoWalked)

-- | The cursor of a block file.
cursorOf :: Watch -> Int -> Int
cursorOf watch number = max (floorOf watch.floors number) (IntMap.findWithDefault 0 number watch.cursors)

-- | The cursor of an undo file.
undoCursorOf :: Watch -> Int -> Int
undoCursorOf watch number = max (floorOf watch.undoFloors number) (IntMap.findWithDefault 0 number watch.undoCursors)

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
  | -- | the block is at this place, an undo record of its file has a
    -- checksum that fits its parent, and the store does not know the
    -- output that this input spends, as of the parent, so nothing tells
    -- whether the record is the block's or a sibling's ('Spends')
    SpendsUnknown !Place !OutPoint
  deriving (Eq, Show)

-- | A sentence that says why a block is not found yet.
describeNotYet :: BlockHash -> NotYet -> String
describeNotYet hash = \case
  NotWritten -> "The node's files do not hold block " <> hex <> " yet."
  NoUndoYet place -> printf "Block %s is in block file %d, and its undo record is not written yet." hex place.file
  BlockNotWhole place why -> printf "Block %s at byte %d of block file %d: %s." hex place.offset place.file why
  SpendsUnknown place op ->
    printf
      "Block %s is in block file %d, and the store does not know output %d of transaction %s, \
      \which it spends, so it cannot tell its undo record from that of another block of its parent."
      hex
      place.file
      op.index
      (T.unpack (txHashToHex op.hash))
  where
    hex = T.unpack (blockHashToHex hash)

-- | What the caller of 'locate' knows of the block that it asks for.
data Asked
  = -- | the node has it on its best chain, in the instance of the node
    -- that the watch follows: the caller asked the node after an update
    -- that had seen the node's last start
    HeldByNode
  | -- | it may be a block that the node forgot: one that a past instance
    -- accepted after the last flush, which a reader still asks for, or one
    -- that the node said it had before a start of the node that the watch
    -- has seen since
    MaybeForgotten
  deriving (Eq, Show)

-- | The places that the store's database recorded for a block: its own,
-- and its undo record's (none for the genesis block).
data RecordedPlaces = RecordedPlaces
  { block :: !Place,
    undo :: !(Maybe Place)
  }
  deriving (Eq, Show)

-- | The places of a block, and the watch after the look.
--
-- For a block that the node has ('HeldByNode'), the first copy is the
-- node's own: the watch forgets the block, its cursors move past its
-- places, and it vouches for them from then on. A block that the node
-- forgot ('MaybeForgotten') can have only a leftover of a past instance,
-- which the node is about to write over: its first copy is given, and the
-- watch changes nothing but what the walks read. A cursor moved past a
-- leftover would hide from every later walk the blocks that the node
-- writes below it, since walks start at the cursors, and would make
-- durable at the next flush bytes that the node writes over: a reader's
-- request for a forgotten block, or the check of the store's chain after a
-- start of the node, would do that.
--
-- A place above the cursors is walked again first, from the cursors: the
-- node may have written its own copy of the block over a leftover that a
-- walk had read, at a place before the leftover's. That walk covers each
-- byte once, since the cursors then move past it.
--
-- The caller gives the places that its database recorded for the block,
-- if any. The block's counts only in a block file left for good, which no
-- walk reads: there it is the block's first copy (@leftForGoodCopy@), and
-- the look finds its undo record by a walk of the undo file of that
-- number. A store that bootstrapped checks the blocks of its chain in such
-- files at its start ("Haskoin.Store.Follower", @checkChain@). Without
-- the place, the watch would never find those blocks ('NotWritten'), and
-- the store would stop at its first check.
--
-- The recorded undo record, if it still fits the block's parent, is
-- looked for by its checksum among the records that the watch holds
-- (@copyOfRecorded@): the first copy of it is the answer, with no read of
-- the other records and no question to the store's database. Otherwise
-- the records of the block's count of entries are tried: the only one that
-- can be the block's is taken (@ownUndo@), once the undo file has been
-- walked again from the cursor to its end, and the store is asked for the
-- coins that the block spends if more than one can (@firstFit@).
--
-- The answer has the block that the look read at the place that it
-- gives, decoded and checked: its hash is the one asked for, and its
-- transactions hash to the Merkle root of its header (@readWhole@). The
-- follower imports that block ("Haskoin.Store.Node.Shared", @fetchBlock@),
-- and does not read and decode it again.
--
-- A look that walks the gaps answers twice: once to find the places, and
-- once more after the walk, which may have found an earlier copy. The
-- second answer does not read again what the first one read (@Memo@): a
-- block at the same place, the coins that the block spends, and whether
-- an undo record at the same place fits.
locate ::
  (KnownChain n) =>
  WatchFolder n ->
  Spends ->
  Watch ->
  Asked ->
  Maybe RecordedPlaces ->
  BlockHash ->
  IO (Either WatchFailure (Watch, Either NotYet (Located, Block n)))
locate = locateAhead Nothing

-- | 'locate', with what 'readAhead' read of the places recorded for the
-- block, if anything: the look does not read that again. It answers as a
-- look that reads them itself: the places are still found, and vouched for,
-- by the walks of the watch, and one that is not the place that was read is
-- read by the look.
locateAhead ::
  (KnownChain n) =>
  Maybe (ReadAhead n) ->
  WatchFolder n ->
  Spends ->
  Watch ->
  Asked ->
  Maybe RecordedPlaces ->
  BlockHash ->
  IO (Either WatchFailure (Watch, Either NotYet (Located, Block n)))
locateAhead early folder spends watch asked recorded hash = do
  memo <- newMemo (mfilter (\e -> Just e.places == recorded) early)
  runAttempt $ do
    first <- answerFor folder spends memo watch rule recorded hash
    case first of
      Right a
        | a.alone -> alone memo a
        | not (vouched watch a.located.block a.located.undo) ->
            again memo ByCoins a $ case a.located.undo of
              Just u | not (vouchedUndo watch u) -> Just (undoCursorOf watch u.file, Just (undoEnd u))
              _ -> Nothing
      _ -> pure (settle watch first)
  where
    rule = if asked == HeldByNode then ByShape else ByCoins
    again memo by a undoPart = do
      checked <- walkGaps folder watch a.located.block undoPart
      settle checked <$> answerFor folder spends memo checked by recorded hash
    -- the only record that can be the block's is the block's if the undo
    -- file was walked to its end, by the instance of the node that has the
    -- block, and is still the one of the block's file. Otherwise the coins
    -- tell
    alone memo a = do
      checked <- walkGaps folder watch a.located.block (Just (undoCursorOf watch a.located.block.file, Nothing))
      stamp <- attempt (readIndexStamp folder.index)
      let byCoins = settle checked <$> answerFor folder spends memo checked ByCoins recorded hash
      if compareStamps watch.stamp stamp == Reopened
        then byCoins
        else
          answerFor folder spends memo checked ByShape recorded hash >>= \case
            Right b | b.alone && b.located.block.file /= a.located.block.file -> byCoins
            answer -> pure (settle checked answer)
    settle w = \case
      Right a
        | asked == HeldByNode -> (gave a.located w, Right (a.located, a.block))
        | otherwise -> (w, Right (a.located, a.block))
      Left (NoUndoYet place)
        | place.file < w.current -> (w {wanted = IntSet.insert place.file w.wanted}, Left (NoUndoYet place))
      Left notYet -> (w, Left notYet)

-- | What one look has read, for the second answer of a look that walked
-- the gaps ('locate'): the blocks that it read whole at their places,
-- the recorded undo record if it fits the block (@copyOfRecorded@), the
-- coins that the block spends as the store knows them ('spentBy'),
-- whether each undo record that it read holds these coins, and the bytes of
-- each that has the block's shape (@undoFitting@). Only what was
-- read whole is kept: a block or a record that the node had not finished
-- writing is read again.
--
-- The bytes at a place could change between the two answers only if the
-- node wrote over them in the milliseconds between, and then they could
-- as well change right after the look: what the look found is true when
-- it was read. A node writes over a record only after it started again,
-- and then the check of the store's chain reads the places again
-- ("Haskoin.Store.Follower").
data Memo (n :: Net) = Memo
  { wholes :: !(IORef (Map Place (Block n))),
    recorded :: !(IORef (Maybe ByteString)),
    spent :: !(IORef (Maybe (Either OutPoint [[Coin]]))),
    fits :: !(IORef (Map Place Bool)),
    shaped :: !(IORef (Map Place ByteString))
  }

-- | What a look has read at its start: nothing, or what was read ahead of
-- it.
newMemo :: Maybe (ReadAhead n) -> IO (Memo n)
newMemo early =
  Memo
    <$> newIORef (maybe Map.empty (\e -> Map.singleton e.places.block e.whole) early)
    <*> newIORef (early >>= (.fitting))
    <*> newIORef Nothing
    <*> newIORef Map.empty
    <*> newIORef Map.empty

-- | A block and its undo record, read at the places that the database
-- recorded for them, before the look for the block ('locateAhead').
data ReadAhead (n :: Net) = ReadAhead
  { places :: !RecordedPlaces,
    -- | the block, with the checks of a look (@readWhole@)
    whole :: !(Block n),
    -- | the bytes of the undo record, if it fits the block
    fitting :: !(Maybe ByteString)
  }

-- | Read a block and its undo record at the places recorded for them, with
-- the checks that a look makes of them, which are nearly all of its work: a
-- block of a main network takes tens of milliseconds to decode and hash. It
-- needs nothing of the watch, so several can run at once, where the looks
-- themselves go one after the other. 'Nothing' if the block is not whole
-- there or cannot be read: the look then finds out why.
--
-- The bytes are those of a moment before the look. The node writes over a
-- record only after it started again, which makes a check of the store's
-- chain due anew, as it does for the blocks that the check had passed.
readAhead ::
  (KnownChain n) =>
  WatchFolder n ->
  BlockHash ->
  RecordedPlaces ->
  IO (Maybe (ReadAhead n))
readAhead folder hash places =
  runAttempt go >>= \case
    -- here, and not in the look, which would do the check of the undo record
    -- on its one thread
    Right (Right early) -> Just <$> evaluate early
    _ -> pure Nothing
  where
    go =
      readWhole folder hash places.block >>= \case
        Left why -> pure (Left why)
        Right whole -> do
          fitting <- join <$> mapM (undoFitting folder whole) places.undo
          pure (Right ReadAhead {places, whole, fitting})

-- | An action of the system, in the monad of a look, that cannot fail as
-- a look does.
inLook :: IO a -> Attempt WatchFailure a
inLook action = attempt (Right <$> action)

-- | The watch once 'locate' gave a block: it forgets the block and its
-- undo record, and its cursors move past them.
gave :: Located -> Watch -> Watch
gave located watch =
  watch
    { current = max watch.current located.block.file,
      seen = Map.delete located.hash watch.seen,
      seenEnds = foldl' forgetEnd watch.seenEnds (Map.findWithDefault Set.empty located.hash watch.seen),
      seenUndo = maybe id (\u -> IntMap.adjust (`heldDelete` undoEnd u) u.file) located.undo watch.seenUndo,
      cursors = IntMap.insertWith max located.block.file (end located.block) watch.cursors,
      undoCursors = maybe id (\u -> IntMap.insertWith max u.file (undoEnd u)) located.undo watch.undoCursors
    }
  where
    forgetEnd ends place = IntMap.adjust (IntMap.delete (end place)) place.file ends

-- | The records between the cursors and the place of a block walked
-- again: the block files from the current one to the block's, the last
-- one up to the block; and the undo file of its number, if asked, from an
-- offset and up to another, or to its end.
walkGaps :: WatchFolder n -> Watch -> Place -> Maybe (Int, Maybe Int) -> Attempt WatchFailure Watch
walkGaps folder watch place undoPart = do
  blockWalks <-
    if vouchedBlock watch place
      then pure []
      else do
        -- a file before the current one was cut to its records when the
        -- node left it, in this instance: no leftover lies there
        blockFiles <- filterM isThereOrRead [watch.current .. place.file]
        forM blockFiles $ \n -> do
          let from = cursorOf watch n
              upto = if n == place.file then Just (end place) else Nothing
          rs <- walkFile folder BlockFile blockRecords n from (floorOf watch.floors n) upto
          pure (n, from, upto, rs)
  undoWalks <- forM (toList undoPart) $ \(from, upto) -> do
    rs <- walkFile folder UndoFile undoRecordsSummed place.file from (floorOf watch.undoFloors place.file) upto
    pure (place.file, from, upto, rs)
  pure (absorb watch blockWalks undoWalks)
  where
    -- the look has read the block in its own file
    isThereOrRead n
      | n == place.file = pure True
      | otherwise = isThere folder BlockFile n

-- | How an answer tells the undo record of a block from the others of its
-- file ('answerFor').
data Rule
  = -- | by the coins that the store holds for the block (@firstFit@)
    ByCoins
  | -- | by its shape, if only one does (@ownUndo@): for a block that the
    -- node has
    ByShape
  deriving (Eq)

-- | An answer of 'answerFor'.
data Answer (n :: Net) = Answer
  { located :: !Located,
    block :: !(Block n),
    -- | the undo record was taken because no other record that the watch
    -- holds could be the block's: true only if the watch holds the
    -- block's own
    alone :: !Bool
  }

-- | What 'locate' answers for a block, from the records of the watch, or
-- from the place recorded for it in a block file left for good.
answerFor ::
  (KnownChain n) =>
  WatchFolder n ->
  Spends ->
  Memo n ->
  Watch ->
  Rule ->
  Maybe RecordedPlaces ->
  BlockHash ->
  Attempt WatchFailure (Either NotYet (Answer n))
answerFor folder spends memo watch rule recorded hash = case blockPlace of
  Nothing -> pure (Left NotWritten)
  Just place -> do
    whole <- wholeAt place
    case whole of
      Left why -> pure (Left (BlockNotWhole place why))
      Right block
        | hash == watch.genesis -> pure (Right (answer block place Nothing False))
        | otherwise -> do
            let entries = length block.txs - 1
            copy <- copyOfRecorded folder memo watch block place.file (recorded >>= (.undo))
            case copy of
              Just u -> pure (Right (answer block place (Just u) False))
              Nothing ->
                let candidates = undoCandidates watch place.file entries
                 in ownUndo folder spends memo watch rule block place.file candidates <&> \case
                      Left op -> Left (SpendsUnknown place op)
                      Right Nothing -> Left (NoUndoYet place)
                      Right (Just (u, alone)) -> Right (answer block place (Just u.place) alone)
  where
    blockPlace = leftForGoodCopy watch ((.block) <$> recorded) <|> firstCopy watch hash
    answer block place undo alone =
      Answer
        { located = Located {hash, parent = block.header.prev, block = place, undo, txCount = length block.txs},
          block,
          alone
        }
    -- the block at a place, read whole once in a look
    wholeAt place =
      Map.lookup place <$> inLook (readIORef memo.wholes) >>= \case
        Just block -> pure (Right block)
        Nothing -> do
          whole <- readWhole folder hash place
          case whole of
            Right block -> inLook (modifyIORef' memo.wholes (Map.insert place block))
            Left _ -> pure ()
          pure whole

-- | The first copy, among the undo records that the watch holds, of the
-- undo record that the store's database recorded for a block, if that
-- record still fits the block's parent: the first record of the same
-- bytes in the order of the file, the recorded one or a twin before it
-- ("Haskoin.Store.Node.Shared", @Twin@). 'Nothing' if the recorded record
-- does not fit, or if the watch holds no copy of it: the file is not
-- walked yet, or the record lies where no walk reached.
--
-- It is what a check of the store's chain asks for each block, and it
-- reads two records at most, mostly one: the recorded one, and a copy
-- before it if there is one. The records of the file whose checksum does
-- not start as the recorded one's are not read: their bytes differ. Nor
-- is the store's database asked for the coins that the block spends
-- ('Spends'), which on a main network cost thousands of reads of the
-- database for each block. Those coins add nothing here: in a check, the
-- coins that the database gives for a block are read in its recorded undo
-- record itself (@storeSpends@), so that the records that @firstFit@
-- takes are those with the coins of the recorded record. The one way the
-- two differ is a sibling's record with other bytes that spends outputs
-- of the same amounts and scripts, before the block's own: @firstFit@
-- takes it, and this keeps the record that the store took in with the
-- heights of its coins checked, which serves the same outputs.
--
-- What the database does not give is checked from the block itself: the
-- record has as many coins for each transaction as it has inputs, and
-- the coin of an output that the block makes itself is that output
-- (@shapeFits@). A sibling's record that a node started again wrote at the
-- recorded place, after a crash, fails that unless the sibling has the
-- same shape; @firstFit@ takes such a record too, since the coins that it
-- compares are read at the same place.
--
-- Only the check of the store's chain gives the recorded undo record: a
-- block taken in, even one taken back and taken again, is told by the
-- coins that the store holds unspent ('Spends'), with their heights.
copyOfRecorded ::
  WatchFolder n ->
  Memo n ->
  Watch ->
  Block n ->
  Int ->
  Maybe Place ->
  Attempt WatchFailure (Maybe Place)
copyOfRecorded folder memo watch block number = \case
  Just recorded
    | recorded.file == number,
      Just held <- IntMap.lookup number watch.seenUndo ->
        fitting recorded >>= \case
          Just bytes -> firstSame recorded bytes (heldCopies entries (checksumHead (B.drop recorded.size bytes)) held)
          Nothing -> pure Nothing
  _ -> pure Nothing
  where
    entries = length block.txs - 1
    -- the bytes of the recorded record, if it fits the block: read once in
    -- a look
    fitting recorded =
      inLook (readIORef memo.recorded) >>= \case
        Just bytes -> pure (Just bytes)
        Nothing -> do
          read' <- undoFitting folder block recorded
          forM_ read' (inLook . writeIORef memo.recorded . Just)
          pure read'
    firstSame _ _ [] = pure Nothing
    firstSame recorded bytes (r : rest)
      | r.place == recorded = pure (Just recorded)
      | r.place.size /= recorded.size = firstSame recorded bytes rest
      | otherwise =
          readFolder (readFramed folder UndoFile r.place (r.place.size + checksumSize)) >>= \case
            Right other | other == bytes -> pure (Just r.place)
            _ -> firstSame recorded bytes rest

-- | The bytes of the undo record at a place, its checksum included, if it
-- fits the parent of a block and has the block's shape ('shapeFits').
undoFitting :: WatchFolder n -> Block n -> Place -> Attempt WatchFailure (Maybe ByteString)
undoFitting folder block place =
  readFolder (readFramed folder UndoFile place (place.size + checksumSize)) <&> \case
    Right bytes
      | Right undo <- checkUndo block.header.prev bytes,
        shapeFits folder.blocks.network block undo ->
          Just bytes
    _ -> Nothing

-- | Whether undo data, its checksum taken off, has the shape of a block's:
-- as many coins for each transaction but the coinbase as it has inputs,
-- and for an input that spends an output of the block itself, that
-- output. What can be told of a record with no coin from the store.
shapeFits :: Network n -> Block n -> ByteString -> Bool
shapeFits net block undo = case decodeUndo net undo of
  Left _ -> False
  Right coins -> length coins == length spending && and (zipWith fits coins spending)
  where
    spending = drop 1 block.txs
    inBlock = Map.fromList [(txHash tx, tx) | tx <- block.txs]
    fits cs tx = length cs == length tx.inputs && and (zipWith same cs tx.inputs)
    same coin input = case Map.lookup input.outpoint.hash inBlock of
      Just tx -> listToMaybe (drop (fromIntegral input.outpoint.index) tx.outputs) == Just coin.output
      Nothing -> True

-- | The place recorded for a block, if it is in a block file left for good.
-- No walk reads those files, so the watch holds none of their blocks; the
-- place is durable, and the node's own copy: it never writes a block that
-- it has twice, nor over a durable place. Its undo record is in the undo
-- file of the same number, which is not left for good: the node appends to
-- it as long as it connects blocks of that file. The look asks for that
-- undo file to be walked ('wanted') when it holds no record of the block.
leftForGoodCopy :: Watch -> Maybe Place -> Maybe Place
leftForGoodCopy watch = mfilter (\place -> place.file < watch.low)

-- | The first copy of a block in the order of the files, among those that
-- walks found.
firstCopy :: Watch -> BlockHash -> Maybe Place
firstCopy watch hash = Set.lookupMin =<< watch.seen Map.!? hash

-- | The undo records of a file with so many entries, in the order of the
-- file.
undoCandidates :: Watch -> Int -> Int -> [Held]
undoCandidates watch number entries = maybe [] (heldOfCount entries) (IntMap.lookup number watch.seenUndo)

-- | What the store knows of the outputs that a block spends, as of the
-- block's parent: the parent's height, and for each output asked, in
-- order, the coin, or 'Nothing' if the store does not have it on the
-- parent's chain. 'Nothing' for a parent that the store does not have.
--
-- The store's database answers it ("Haskoin.Store.Node.Spends"). It must
-- not answer with an output made on another branch: a block's undo record
-- is told from a sibling's by these coins.
type Spends = BlockHash -> [OutPoint] -> IO (Maybe Spent)

-- | The parent's height, and the coins of the outputs asked ('Spends').
data Spent = Spent
  { height :: !Word32,
    coins :: ![Maybe Coin]
  }

-- | An output that a block spends, as the store holds it: the output, and
-- the height of the block that made it and whether a coinbase did, where
-- the store holds them. The coins that a block spent are kept in its
-- transactions with their amounts and scripts only (@Prev@).
data Coin = Coin
  { output :: !TxOut,
    made :: !(Maybe (Word32, Bool))
  }
  deriving (Eq, Show)

-- | The undo record of a block among these of its file, and whether it was
-- taken for being the only one that can be the block's.
--
-- Nothing in an undo record names its block: the node leaves the coinbase
-- out of it, and its checksum names the parent. But the node writes a
-- block's undo record before it puts the block on its chain. So for a block
-- that the node has, a watch that walked the undo file after the node said
-- so, from the cursor to the end, holds the block's own record, and that
-- record is one of those whose checksum fits the parent and which have the
-- block's shape (@undoFitting@). If all of those are the same bytes, they
-- are the block's, and the store's database is not asked. If they differ,
-- the node connected another block of the same parent and shape, and the
-- coins tell the two (@firstFit@).
--
-- Before that walk the only one held can be such a sibling's: the caller
-- walks, and asks again ('locateAhead').
--
-- The walk reads each record of the file above the cursor for each block,
-- and the coins cost reads of the database for each input. A block with
-- fewer inputs than the watch holds records in its file is told by its
-- coins, so that a file of very many small blocks is not walked for each
-- of them.
ownUndo ::
  WatchFolder n ->
  Spends ->
  Memo n ->
  Watch ->
  Rule ->
  Block n ->
  Int ->
  [Held] ->
  Attempt WatchFailure (Either OutPoint (Maybe (Held, Bool)))
ownUndo folder spends memo watch rule block number candidates
  | rule == ByCoins || records > inputs = byCoins
  | otherwise =
      catMaybes <$> mapM shaped candidates >>= \case
        [] -> pure (Right Nothing)
        (record, bytes) : others
          | all ((== bytes) . snd) others -> pure (Right (Just (record, True)))
          | otherwise -> byCoins
  where
    byCoins = fmap (fmap (,False)) <$> firstFit folder spends memo block number candidates
    records = maybe 0 (IntMap.size . (.byEnd)) (IntMap.lookup number watch.seenUndo)
    inputs = sum [length tx.inputs | tx <- drop 1 block.txs]
    -- the bytes of a record, if it has the block's shape: read once in a
    -- look
    shaped record =
      Map.lookup record.place <$> inLook (readIORef memo.shaped) >>= \case
        Just bytes -> pure (Just (record, bytes))
        Nothing -> do
          fitting <- undoFitting folder block record.place
          forM_ fitting (inLook . modifyIORef' memo.shaped . Map.insert record.place)
          pure ((record,) <$> fitting)

-- | The first of these undo records of a file that is the block's: its
-- checksum fits the block's parent, and each of its coins is the output
-- that the input it stands for spends, with its height and whether a
-- coinbase made it where the store holds them (@Coin@). 'Left' with an
-- output that the store does not know,
-- once a record fits the checksum: no record can then be told.
--
-- The checksum alone does not tell. Bitcoin Core and Bitcoin Cash Node
-- hash the parent's hash and the undo data (@WriteBlockUndo@), so every
-- block of one parent has a record whose checksum fits: after a
-- reorganisation between two such blocks, the stale one's record, written
-- first, comes first in the file, and would give a block with as many
-- transactions its sibling's coins. Records that are the same bytes are the
-- same coins, and the first of them is taken: the first copy, which the
-- node writes before any leftover of a past instance.
--
-- The outputs are asked for once in a look, when the first record fits
-- the checksum, and only those that the block does not make itself: a
-- look that answers twice asks once (@Memo@), and a record read in its
-- first answer is not read again in its second.
firstFit ::
  WatchFolder n ->
  Spends ->
  Memo n ->
  Block n ->
  Int ->
  [Held] ->
  Attempt WatchFailure (Either OutPoint (Maybe Held))
firstFit _ _ _ _ _ [] = pure (Right Nothing)
firstFit folder spends memo block number candidates =
  readFolder . withNodeFile folder.blocks UndoFile number $ \file ->
    let go [] = pure (Right Nothing)
        go (record : rest) =
          Map.lookup record.place <$> readIORef memo.fits >>= \case
            Just True -> pure (Right (Just record))
            Just False -> go rest
            Nothing ->
              NodeFiles.readUndo folder.blocks.key file record.place block.header.prev >>= \case
                Left _ -> go rest
                Right bytes ->
                  coins >>= \case
                    Left op -> pure (Left op)
                    Right expected -> do
                      let fit = undoMatches folder.blocks.network expected bytes
                      modifyIORef' memo.fits (Map.insert record.place fit)
                      if fit then pure (Right (Just record)) else go rest
        -- the coins of the block, asked once in a look, and only when a
        -- record is to be matched
        coins =
          readIORef memo.spent >>= \case
            Just known -> pure known
            Nothing -> do
              known <- spentBy spends block
              writeIORef memo.spent (Just known)
              pure known
     in go candidates

-- | The coins that the inputs of a block spend, one list for each
-- transaction but the coinbase, as its undo record holds them: those of
-- the outputs that the block makes, then those that the store knows as of
-- the parent ('Spends'). 'Left' with an output that the store does not
-- know: nothing stands in for it.
spentBy :: Spends -> Block n -> IO (Either OutPoint [[Coin]])
spentBy spends block = case drop 1 block.txs of
  [] -> pure (Right [])
  spending ->
    let inputs = [[i.outpoint | i <- tx.inputs] | tx <- spending]
        inBlock = Map.fromList [(txHash tx, (n, tx)) | (n, tx) <- zip [0 :: Int ..] block.txs]
        outside = Set.toList (Set.fromList [op | op <- concat inputs, not (Map.member op.hash inBlock)])
     in spends block.header.prev outside <&> \case
          Nothing -> case outside <> concat inputs of
            op : _ -> Left op
            [] -> Right (map (const []) spending)
          Just spent ->
            let known = Map.fromList (zip outside spent.coins)
                coin op = case Map.lookup op.hash inBlock of
                  Just (n, tx) -> do
                    output <- listToMaybe (drop (fromIntegral op.index) tx.outputs)
                    Just Coin {output, made = Just (spent.height + 1, n == 0)}
                  Nothing -> join (Map.lookup op known)
                need op = maybe (Left op) Right (coin op)
             in mapM (mapM need) inputs

-- | Whether undo data, its checksum taken off, holds these coins, one list
-- for each transaction but the coinbase. The height and the coinbase flag
-- are compared where both the store and the record hold them: a record
-- written by a node before 0.15 kept the height only with the last output
-- of a transaction, and has 0 for the others.
undoMatches :: Network n -> [[Coin]] -> ByteString -> Bool
undoMatches net expected bytes = case decodeUndo net bytes of
  Left _ -> False
  Right coins -> sameLength coins expected && and (zipWith sameTx coins expected)
  where
    sameTx got want = sameLength got want && and (zipWith sameCoin got want)
    sameCoin got want =
      got.output == want.output && case want.made of
        Just (height, coinbase) -> got.height == 0 || (got.height == height && got.coinbase == coinbase)
        Nothing -> True
    sameLength a b = length a == length b

-- | Whether two undo records are the same bytes, both whole with a checksum
-- that fits a block of this parent. Two blocks of one parent that spend
-- the same coins have such records (twins): either is the undo data of
-- both.
sameUndo :: WatchFolder n -> BlockHash -> Place -> Place -> IO Bool
sameUndo folder parent a b = do
  ra <- readFramed folder UndoFile a (a.size + checksumSize)
  rb <- readFramed folder UndoFile b (b.size + checksumSize)
  pure $ case (ra, rb) of
    (Right x, Right y) -> x == y && either (const False) (const True) (checkUndo parent x)
    _ -> False

-- | Whether the block at a place decodes whole, with the hash expected and
-- transactions that hash to the merkle root of its header. The header
-- alone does not tell a block that the node is still writing: the bytes
-- after it can be zeros that decode. The witnesses are not checked: the
-- merkle root does not cover them.
readWhole :: (KnownChain n) => WatchFolder n -> BlockHash -> Place -> Attempt WatchFailure (Either String (Block n))
readWhole folder hash place =
  readFolder . withNodeFile folder.blocks BlockFile place.file $ \file ->
    NodeFiles.readBlock folder.blocks.key file place hash >>= \case
      Left why -> pure (Left why)
      Right block
        | buildMerkleRoot (map txHash block.txs) == Right block.header.merkle -> pure (Right block)
        | otherwise -> pure (Left "its transactions do not hash to the merkle root of its header")

-------------------------------------------------------------------------------
-- What is durable
-------------------------------------------------------------------------------

-- | Every block file numbered below this one is left for good: the node
-- will not write a block in it again, even after an unclean stop.
leftForGood :: Watch -> Int
leftForGood watch = watch.low

-- | Whether the places that the store recorded for a block are durable:
-- a flush covers them, and the node never writes over them, even after an
-- unclean stop.
durable :: Watch -> Place -> Maybe Place -> Bool
durable watch block undo = durableBlock watch block && maybe True (durableUndo watch) undo

-- | Whether the node vouches for the places of a block: they are durable,
-- or below the cursors, where only this instance of the node wrote, and
-- it writes nothing over them until it starts again. A block that holds
-- its places there is the node's own copy: 'checkBlockAt' and
-- 'checkUndoAt' tell, with no walk.
vouched :: Watch -> Place -> Maybe Place -> Bool
vouched watch block undo = vouchedBlock watch block && maybe True (vouchedUndo watch) undo

durableBlock :: Watch -> Place -> Bool
durableBlock watch place = place.file < watch.low || end place <= floorOf watch.floors place.file

durableUndo :: Watch -> Place -> Bool
durableUndo watch place = undoEnd place <= floorOf watch.undoFloors place.file

vouchedBlock :: Watch -> Place -> Bool
vouchedBlock watch place = place.file < watch.low || end place <= cursorOf watch place.file

vouchedUndo :: Watch -> Place -> Bool
vouchedUndo watch place = undoEnd place <= undoCursorOf watch place.file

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
-- check every place of the store's chain at each reconnection.
checkBlockAt :: WatchFolder n -> BlockHash -> Place -> IO (Either PlaceProblem BlockHeader)
checkBlockAt folder hash place =
  readFramed folder BlockFile place 80 >>= \case
    Left problem -> pure (Left problem)
    Right bytes -> pure $ case decode bytes of
      Left _ -> Left (OtherBlock Nothing)
      Right header
        | headerHash header == hash -> Right header
        | otherwise -> Left (OtherBlock (Just (headerHash header)))

-- | Whether the undo record at a place fits a block of this parent: its
-- frame, and its checksum.
checkUndoAt :: WatchFolder n -> BlockHash -> Place -> IO (Either PlaceProblem ())
checkUndoAt folder parent place =
  readFramed folder UndoFile place (place.size + checksumSize) >>= \case
    Left problem -> pure (Left problem)
    Right bytes -> pure (either (const (Left ChecksumWrong)) (const (Right ())) (checkUndo parent bytes))

-- | Whether a block and its undo record are at their places: the header
-- of the block, then the undo record against its parent.
checkPlaces :: WatchFolder n -> BlockHash -> Place -> Maybe Place -> IO (Either PlaceProblem BlockHeader)
checkPlaces folder hash block undo =
  checkBlockAt folder hash block >>= \case
    Left problem -> pure (Left problem)
    Right header -> case undo of
      Nothing -> pure (Right header)
      Just u -> fmap (const header) <$> checkUndoAt folder header.prev u

-- | So many bytes from a place, unmasked, once the frame before it is
-- checked and the record, its checksum included, is found inside the
-- file.
readFramed :: WatchFolder n -> Kind -> Place -> Int -> IO (Either PlaceProblem ByteString)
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
            if runGet ((,) <$> getBE @Word32 <*> getLE @Word32) frame /= Right (folder.blocks.magic, size32)
              then Left (FrameDiffers path)
              else Right content
    size32 = fromIntegral place.size :: Word32

-------------------------------------------------------------------------------
-- Walks
-------------------------------------------------------------------------------

-- | Whether the first block file starts with the genesis block.
checkGenesis :: WatchFolder n -> BlockHash -> Attempt WatchFailure ()
checkGenesis folder genesis = do
  first <-
    readFolder . withNodeFile folder.blocks BlockFile 0 $
      checkFirstRecord folder.blocks.magic folder.blocks.key genesis
  case first of
    Right () -> pure ()
    Left mismatch -> failWith (GenesisDiffers (folder.blocks.path </> fileName BlockFile 0) mismatch)

-- | Whether a file of the node is there, asked by its name: a listing
-- would name every file of the node.
isThere :: WatchFolder n -> Kind -> Int -> Attempt WatchFailure Bool
isThere folder kind number = readFolder (doesFileExist (folder.blocks.path </> fileName kind number))

-- | The numbers of the block files from one on, up to the first that is
-- not there.
filesFrom :: WatchFolder n -> Int -> Attempt WatchFailure [Int]
filesFrom folder number = do
  there <- isThere folder BlockFile number
  if there then (number :) <$> filesFrom folder (number + 1) else pure []

-- | The block records of the block files of these numbers, in the parts
-- given of each file, with where each walk started and was to stop. A file
-- that has a floor, the end of its records that must be there, and is gone
-- or shorter, fails, whether it is walked or not.
walkBlocks ::
  (Int -> [(Int, Maybe Int)]) ->
  IntMap Int ->
  [Int] ->
  WatchFolder n ->
  Attempt WatchFailure [(Int, Int, Maybe Int, [BlockRecord])]
walkBlocks partsOf floors numbers folder = do
  gone floors BlockFile numbers folder
  forM [(number, part) | number <- numbers, part <- partsOf number] $ \(number, (from, upto)) -> do
    rs <- walkFile folder BlockFile blockRecords number from (floorOf floors number) upto
    pure (number, from, upto, rs)

-- | The undo records of the undo files of these numbers, in the parts
-- given of each, with the same check of the floors.
walkUndo ::
  (Int -> [(Int, Maybe Int)]) ->
  IntMap Int ->
  [Int] ->
  WatchFolder n ->
  Attempt WatchFailure [(Int, Int, Maybe Int, [(UndoRecord, Word64)])]
walkUndo partsOf floors numbers folder = do
  gone floors UndoFile numbers folder
  forM [(number, part) | number <- numbers, part <- partsOf number] $ \(number, (from, upto)) -> do
    rs <- walkFile folder UndoFile undoRecordsSummed number from (floorOf floors number) upto
    pure (number, from, upto, rs)

-- | Where a walk from an offset stopped: after its last record, and so
-- many bytes after each record.
stopOf :: (HasField "place" r Place) => Int -> Int -> [r] -> Int
stopOf from after records = case reverse records of
  r : _ -> end r.place + after
  [] -> from

-- | Fails if a file that has durable records is no longer in the folder.
-- The files of the numbers given are known to be there. The others are
-- few: files get a floor only as the watch follows them.
gone :: IntMap Int -> Kind -> [Int] -> WatchFolder n -> Attempt WatchFailure ()
gone floors kind numbers folder =
  forM_ [(n, f) | (n, f) <- IntMap.toList floors, f > 0, not (IntSet.member n present)] $ \(n, f) -> do
    there <- isThere folder kind n
    unless there (failWith (FileShrank (folder.blocks.path </> fileName kind n) 0 f))
  where
    present = IntSet.fromList numbers

-- | The records of a file from an offset, up to another if one is given.
-- A file shorter than its floor fails, and one that went since it
-- was looked for counts as empty. A walk that meets a record that passes the
-- end of the file, which the node may be writing, stops before it.
walkFile ::
  WatchFolder n ->
  Kind ->
  (Word32 -> XorKey -> Int -> Int -> File IO -> IO (Either FileError (Walk record))) ->
  Int ->
  Int ->
  Int ->
  Maybe Int ->
  Attempt WatchFailure [record]
walkFile folder kind walk number from floor' upto = do
  result <- readFolder . withListedFile folder.blocks kind number $ \unbuffered -> do
    size <- unbuffered.size
    file <- bufferedFile upto unbuffered
    if size < floor'
      then pure (Left size)
      else Right <$> walkUpTo (min from size) file
  case result of
    Just (Right records) -> pure records
    Just (Left size) -> shrank size
    Nothing
      | floor' > 0 -> shrank 0
      | otherwise -> pure []
  where
    shrank size = failWith (FileShrank (folder.blocks.path </> fileName kind number) size floor')
    walkUpTo start = recordsUpTo (walk folder.blocks.magic folder.blocks.key number start)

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
