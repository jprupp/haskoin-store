{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Read.Index
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Ported from haskoin-indexer (MIT, the same authors), module
-- @Haskoin.Indexer.Settled.Index@, to the types and the files of the
-- store: see @docs\/settled-api.md@.
--
-- An index opened by its manifest, for the questions of the wallet: the
-- files that it reads, how it reads them, and what a lookup gives when it
-- finds a defect.
--
-- == The problem
--
-- The settled files are the first of the three layers of an answer
-- (@architecture.md@, "The three layers of an answer"). A server asks
-- them thousands of questions at once, and a question about a busy
-- address or a large block reads hundreds of places. The address file
-- has 49 GB and the file of spenders 16 GB on mainnet: no file but the
-- small ones can be held in memory, and the machine can have 8 GB.
--
-- == The design
--
-- 'openIndex' reads the manifest, then holds in memory what is small and
-- is asked at every question: the table of blocks and the two tables of
-- first keys, about 0.5 GB on mainnet. The four large files are open,
-- and each read is one call of @pread@ at a place ('positionedFile'): no
-- descriptor has a place of its own that a read moves, so any count of
-- threads reads the same descriptor at once. The node's files are opened
-- for each read, as "Haskoin.Store.Settled.Node.BlocksFolder" reads them: a
-- node has thousands of them.
--
-- A question runs its reads together, @readsAtOnce@ at a time
-- ('inParallel'), so that the drive has many of them in its queue: a
-- drive of flash answers 32 reads at once in little more time than one.
-- A question about several items, such as the transactions of several
-- ids, runs its items so many at a time, and each item its own reads so
-- many at a time: @readsAtOnce@ squared at most, 1,024 with the default.
-- What serves the questions bounds the count of questions at once, and
-- so the count of reads at once for the whole index.
--
-- No gate bounds the reads of all questions together. A gate was
-- measured on mainnet with 100 questions of 135 reads at once
-- (@architecture.md@, "The cost of each question"): every kind of gate
-- made them slower, from 3 times (a counter with a queue of waiters) to
-- 100 times (a semaphore of STM, whose release wakes every waiter, on
-- reads that wait for the drive). Without a gate, the 13,500 reads took
-- 40 ms from the drive and 20 ms from memory, with 171 threads of the
-- system.
--
-- == Why reads at a place, and not the files mapped in memory
--
-- A file mapped in memory is read with no call of the system. It was
-- measured against @pread@ on the address file of mainnet
-- (@architecture.md@, "The cost of each question"): with nothing in the
-- cache, reads of 4 kB at random places were 3 times as slow with one
-- thread and 10 times as slow with 32, as the system read 64 kB for each
-- page touched; from the cache, both took less than 10 µs. Two reasons
-- that no measure changes come on top:
--
-- * A read of a page that is not in memory stops the thread of the
--   runtime that touches it, as a call that is not @safe@ does. The
--   garbage collector waits for every such thread before it runs, so a
--   slow drive stops every question at each collection. A @safe@ call of
--   @pread@ lets the runtime go on.
-- * A file that is shorter than the index expects, or that a fold
--   replaces, ends a mapped read with the signal @SIGBUS@, which stops
--   the program. A read at a place gives fewer bytes, which the lookup
--   turns into a t'Failure'.
--
-- == Failures
--
-- A lookup that finds what cannot be right ends with a t'Failure', and
-- never with a wrong answer or a stop of the program: a record that does
-- not decode, a file shorter than its manifest, a transaction whose id is
-- not the one that the file of ids gives it, undo data whose checksum is
-- wrong. A read that the system refuses ends the same way. A lookup runs
-- in t'Lookup', and 'runLookup' gives its result.
module Haskoin.Store.Settled.Read.Index
  ( -- * Opening an index
    Settings (..),
    settingsFor,
    settingsAt,
    Index (..),
    Sorted (..),
    SortedPair (..),
    NodeReads (..),
    OpenFailure (..),
    openIndex,
    reopenIndex,
    withIndex,
    describeOpenFailure,

    -- * Lookups and their failures
    Lookup,
    Failure (..),
    IndexFile (..),
    runLookup,
    describeFailure,
    defect,
    orDefect,
    nodeDefect,
    orNodeDefect,
    nodeBlock,
    nodeUndo,
    inParallel,
    together,

    -- * Reads at a place
    positionedFile,
  )
where

import Haskoin.Store.Attempt qualified as Attempt
import Control.Concurrent.Async (concurrently)
import Control.Exception (IOException, bracket, try)
import Control.Monad (unless)
import Haskoin.Store.Attempt (Attempt, attempt, failWith, mapFailure, orFail, runAttempt)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.Serialize (encode)
import Data.Word (Word8)
import Foreign.C.Error (throwErrnoIfMinus1Retry)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, plusPtr)
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Store.Settled.Files.Blocks
  ( BlockEntry (..),
    Blocks,
    blockAt,
    blockCount,
    blocksOnTop,
    blocksTable,
    entrySize,
    heightOfHash,
    settledOutputCount,
    settledTxCount,
    shareLimit,
    sharedCount
  )
import Haskoin.Store.Settled.Files.Manifest
  ( FileName,
    Manifest (..),
    SortedFile (..),
    SortedFiles (..),
    decodeManifest,
    fileNameText,
    manifestPath
  )
import Haskoin.Store.Settled.Files.Sorted (FirstKeys, loadKeys)
import Haskoin.Store.Settled.Files.Spenders (spenderSize)
import Haskoin.Store.Settled.Files.Txids (txidKeySize)
import Haskoin.Store.Settled.Files.Txs (txPlaceSize)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder (..), pooled, readBlock, readUndo)
import Haskoin.Validation.NodeFiles (File (..), Place (..), checkUndo)
import Haskoin.Validation.NodeFiles.BlockTable (headerSize)
import Haskoin.Store.Settled.Scan.AddressKey (addressKeySize)
import Haskoin.Network.Data (Network)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (COff (..), CSsize (..), Fd (..))

-- | How to open an index.
data Settings = Settings
  { -- | the folder of the index, which holds its manifest
    folder :: !FilePath,
    -- | the manifest of the generation that is opened: @manifest@ in the
    -- folder for the files of a bootstrap, another name for each fold
    -- after ('Haskoin.Store.Settled.Fold.manifestOf')
    manifest :: !FilePath,
    -- | The most reads of the disk that one question runs at once: see
    -- the head of the module.
    readsAtOnce :: !Int
  }
  deriving (Eq, Show)

-- | The settings of the index in a folder, with 32 reads at once: the
-- depth of queue at which a drive of flash gives about its most reads a
-- second. A drive with a spinning disk orders the reads of its queue
-- by place, so a deep queue serves it too.
settingsFor :: FilePath -> Settings
settingsFor folder = settingsAt folder (manifestPath folder)

-- | The same, for the generation of another manifest of the folder.
settingsAt :: FilePath -> FilePath -> Settings
settingsAt folder manifest = Settings {folder, manifest, readsAtOnce = 32}

-- | An index, open: see the head of the module. 'withIndex' closes its
-- files when no lookup uses it any more.
data Index = Index
  { -- | the network of the node, for the addresses of the answers
    network :: !Network,
    manifest :: !Manifest,
    -- | the table of blocks, in memory
    blocks :: !Blocks,
    -- | the file of transactions
    txs :: !(File IO),
    -- | the file of spenders
    spenders :: !(File IO),
    -- | the files of transaction ids
    txids :: !SortedPair,
    -- | the address files
    addresses :: !SortedPair,
    -- | the reads of the node's files
    node :: !NodeReads,
    -- | as in t'Settings'
    readsAtOnce :: !Int
  }

-- | A sorted file of the index: its table of first keys, in memory, and
-- its records, on disk.
data Sorted = Sorted
  { keys :: !FirstKeys,
    file :: !(File IO)
  }

-- | The sorted files of one kind: the base file, which the first build
-- writes, and the recent file, which each fold writes again with the
-- blocks of the folds since the first build. A lookup reads both, the
-- recent file first: its blocks are the newer ones.
data SortedPair = SortedPair
  { base :: !Sorted,
    -- | 'Nothing' before the first fold
    recent :: !(Maybe Sorted)
  }

-- | The reads of the node's files. A test can count them.
data NodeReads = NodeReads
  { -- | The bytes at a place of the block files, unmasked: a block, or a
    -- part of one. Throws an 'IOError' when the file has fewer.
    block :: Place -> IO ByteString,
    -- | The undo data at a place of the undo files, then the 32 bytes of
    -- its checksum, unmasked. Throws an 'IOError' when the file has
    -- fewer.
    undo :: Place -> IO ByteString
  }

-- | Why an index does not open.
data OpenFailure
  = -- | the manifest cannot be read, with the reason
    NoManifest !String
  | -- | the manifest is not one that this version reads, with the reason
    ManifestRefused !String
  | -- | a file of the index is not what the manifest says, with the reason
    IndexDiffers !FilePath !String
  | -- | the node's files do not hold the last settled block, or its undo
    -- data, at the place that the table of blocks gives, with the reason
    NodeDiffers !Place !String
  deriving (Eq, Show)

-- | A sentence that says why an index does not open.
describeOpenFailure :: OpenFailure -> String
describeOpenFailure = \case
  NoManifest why -> "The manifest of the index cannot be read: " <> why
  ManifestRefused why -> "The manifest of the index is refused: " <> why
  IndexDiffers path why -> path <> " is not the file that the manifest describes: " <> why
  NodeDiffers place why -> "The node's files do not hold the last settled block at its place, in file " <> show
        place.file <> " at byte " <> show place.offset <> ": " <> why

-- | Opens the index of a folder on the files of a node, runs an action
-- with it, and closes its files. The action must not let a lookup of
-- the index run after it ends.
--
-- Refused, beside a manifest that cannot be read: a file that is missing, a flat file shorter than the counts of
-- the manifest, a sorted file of another size than the manifest gives,
-- and a table that does not load; a table of blocks whose last block is
-- not the block of the manifest, or whose counts are not those of the
-- manifest; and a node whose files do not hold the last settled block,
-- with its undo data, where the table of blocks says.
--
-- The last check reads two places of the node's files. It finds a node
-- that was reindexed when the reindex moved the last settled block. It
-- cannot find every such node: that needs the places of the whole chain,
-- which the follower of the chain checks when it starts
-- (@Haskoin.Indexer.Follow.Watch@ of haskoin-indexer).
withIndex :: Settings -> BlocksFolder -> (Index -> IO a) -> IO (Either OpenFailure a)
withIndex settings node action =
  bracket (openIndex settings node) (either (const (pure ())) snd) $ \case
    Left failure -> pure (Left failure)
    Right (index, _) -> Right <$> action index

-- | Opens the index of a folder, with the action that closes its files:
-- see 'withIndex'.
openIndex :: Settings -> BlocksFolder -> IO (Either OpenFailure (Index, IO ()))
openIndex settings node = openWith settings node Nothing

-- | Opens the index of a folder again after a fold or a join has
-- replaced its manifest, with the action that closes the files of the
-- new value. The tables of first keys of the base files are those of the
-- index before, when the manifest names the same base files: they are
-- most of the memory of an open index, 274 MB on mainnet, and only the
-- first build and a join of base and recent
-- (@Haskoin.Indexer.Follow.Join@ of haskoin-indexer) change them. The index before stays
-- open, and its readers keep reading it: see @Haskoin.Indexer.Follow@ of haskoin-indexer.
reopenIndex :: Settings -> BlocksFolder -> Index -> IO (Either OpenFailure (Index, IO ()))
reopenIndex settings node before = openWith settings node (Just before)

-- | Opens the index of a folder, with the tables of the base files of an
-- index opened before, if any, when the manifest names the same files.
openWith :: Settings -> BlocksFolder -> Maybe Index -> IO (Either OpenFailure (Index, IO ()))
openWith settings node before = runAttempt $ do
  manifest <- mapFailure ManifestRefused . orFail . decodeManifest =<< readWhole NoManifest settings.manifest
  blocks <- loadBlocks (path manifest.blocks) manifest before
  txidKeys <- tables txidKeySize manifest.txids (\index -> (index.manifest.txids, index.txids))
  addressKeys <- tables addressKeySize manifest.addresses (\index -> (index.manifest.addresses, index.addresses))
  let fromNode = NodeReads {block = readBlock node, undo = readUndo node}
  checkNode fromNode blocks
  -- Opened last, so that a failure before leaves no file open
  opened <-
    attempt . openParts $
      [ (path manifest.txs, AtLeast (txPlaceSize * fromIntegral manifest.txCount)),
        (path manifest.spenders, AtLeast (spenderSize * fromIntegral manifest.outputCount))
      ]
        <> concatMap sortedParts [manifest.txids, manifest.addresses]
  case (opened, pair txidKeys (drop 2 opened)) of
    ((txsFd, txs) : (spendersFd, spenders) : _, Just (txids, rest)) | Just (addresses, []) <- pair addressKeys rest ->
      pure
        ( Index
            { network = node.network,
              manifest,
              blocks,
              txs,
              spenders,
              txids,
              addresses,
              node = fromNode,
              readsAtOnce
            },
          mapM_ closeFd (txsFd : spendersFd : map fst (drop 2 opened))
        )
    -- Never: 'openParts' opens each file that it is given, or none
    _ -> Attempt.io (mapM_ (closeFd . fst) opened) >> failWith
          (IndexDiffers settings.folder "the files of the index were not all opened")
  where
    readsAtOnce = max 1 settings.readsAtOnce
    path :: FileName -> FilePath
    path name = settings.folder </> fileNameText name
    sortedParts files = [(path file.records, Exactly file.size) | file <- files.base : maybe [] pure files.recent]
    -- The tables of the base file and of the recent file of a kind
    tables keySize files ofIndex = do
      base <- case ofIndex <$> before of
        Just (named, open) | named.base == files.base -> pure open.base.keys
        _ -> loadTable keySize files.base
      recent <- traverse (loadTable keySize) files.recent
      pure (base, recent)
    loadTable keySize sorted = do
      bytes <- readWhole (IndexDiffers (path sorted.keys)) (path sorted.keys)
      mapFailure (IndexDiffers (path sorted.keys)) (orFail (loadKeys keySize sorted.size bytes))
    -- The files of a kind, from its tables and the files opened for it,
    -- with the files that are left
    pair (base, recent) files = case (files, recent) of
      ((_, baseFile) : rest, Nothing) -> Just (SortedPair (Sorted base baseFile) Nothing, rest)
      ((_, baseFile) : (_, recentFile) : rest, Just keys) -> Just
            (SortedPair (Sorted base baseFile) (Just (Sorted keys recentFile)), rest)
      _ -> Nothing

-- | An action, or the error of the system that it threw.
tryIO :: IO a -> IO (Either IOException a)
tryIO = try

-- | The bytes of a small file of the index, whole, or the failure that
-- its reason makes.
readWhole :: (String -> OpenFailure) -> FilePath -> Attempt OpenFailure ByteString
readWhole failure name = attempt (first (failure . show) <$> tryIO (BS.readFile name))

-- | The table of blocks of a manifest, checked against it: its last
-- block is the block of the manifest, and its counts are those of the
-- manifest.
--
-- With the index of an earlier generation of the same file of blocks, the
-- table is laid on the table of that index ('blocksOnTop'): only the
-- records above the part that it shares are read, and the new generation
-- holds those alone, the blocks of the folds since. Without it, after a
-- join that named another file, or past 'shareLimit' records above the
-- shared part, the table is read whole. Every generation that requests
-- opened read its table whole before: a store held one table of the whole
-- chain, 0.22 GB on mainnet, for each generation open at once.
loadBlocks :: FilePath -> Manifest -> Maybe Index -> Attempt OpenFailure Blocks
loadBlocks name manifest before = do
  let count = fromIntegral manifest.height + 1
  blocks <- case before of
    Just open
      | open.manifest.blocks == manifest.blocks,
        from <- sharedCount open.blocks,
        count >= from,
        count - from <= shareLimit -> do
          bytes <- readPart (IndexDiffers name) name (from * entrySize) ((count - from) * entrySize)
          mapFailure (IndexDiffers name) (orFail (blocksOnTop open.blocks count bytes))
    _ -> do
      bytes <- readWhole (IndexDiffers name) name
      mapFailure (IndexDiffers name) (orFail (blocksTable count bytes))
  unless (heightOfHash blocks manifest.hash == Just manifest.height) $
    failWith (IndexDiffers name "its last block is not the block of the manifest")
  unless (settledTxCount blocks == manifest.txCount && settledOutputCount blocks == manifest.outputCount) $
    failWith (IndexDiffers name "its counts of transactions and outputs are not those of the manifest")
  pure blocks

-- | The bytes of a file from an offset, as many as given or as the file
-- has, or the failure that the reason of the system makes.
readPart :: (String -> OpenFailure) -> FilePath -> Int -> Int -> Attempt OpenFailure ByteString
readPart failure name offset size =
  attempt . fmap (first (failure . show)) . tryIO $
    withBinaryFile name ReadMode $ \h -> do
      hSeek h AbsoluteSeek (fromIntegral offset)
      BS.hGet h size

-- | Checks that the node's files hold the last settled block, and its
-- undo data, at the places that the table of blocks gives: see
-- 'withIndex'.
checkNode :: NodeReads -> Blocks -> Attempt OpenFailure ()
checkNode fromNode blocks = case blockAt blocks (fromIntegral (blockCount blocks - 1)) of
  -- Never: a table of a manifest has a block at least
  Nothing -> pure ()
  Just entry -> do
    let header = Place {file = entry.block.file, offset = entry.block.offset, size = headerSize}
    bytes <- attempt (first (NodeDiffers header . show) <$> tryIO (fromNode.block header))
    unless (bytes == encode entry.header) $
      failWith (NodeDiffers header "another block is at the place of the last settled block")
    case entry.undo of
      Nothing -> pure ()
      Just undo -> do
        record <- attempt (first (NodeDiffers undo . show) <$> tryIO (fromNode.undo undo))
        mapFailure (NodeDiffers undo) (orFail (() <$ checkUndo entry.header.prev record))

-- | How large a file of the index must be.
data Expected
  = -- | A flat file: the counts of the manifest give its records, and a
    -- fold that did not complete can have added more.
    AtLeast !Int
  | -- | a sorted file, which is written whole
    Exactly !Int

-- | Opens files of the index for reads at a place, and checks their
-- sizes: each file with its descriptor, or none, and the reason. A
-- failure closes the files that are open.
openParts :: [(FilePath, Expected)] -> IO (Either OpenFailure [(Fd, File IO)])
openParts = go []
  where
    go opened [] = pure (Right (reverse opened))
    go opened (part : rest) =
      openPart part >>= \case
        Left failure -> mapM_ (closeFd . fst) opened >> pure (Left failure)
        Right file -> go (file : opened) rest

-- | Opens a file of the index for reads at a place, and checks its size.
openPart :: (FilePath, Expected) -> IO (Either OpenFailure (Fd, File IO))
openPart (name, expected) =
  tryIO (openFd name ReadOnly defaultFileFlags) >>= \case
    Left problem -> pure (Left (IndexDiffers name (show problem)))
    Right fd -> do
      size <- fromIntegral . fileSize <$> getFdStatus fd
      case sizeProblem size of
        Just why -> closeFd fd >> pure (Left (IndexDiffers name why))
        Nothing -> pure (Right (fd, positionedFile name size fd))
  where
    sizeProblem :: Int -> Maybe String
    sizeProblem size = case expected of
      AtLeast least | size < least -> Just
            ("it has " <> show size <> " bytes, fewer than the " <> show least <> " of the counts of the manifest")
      Exactly bytes | size /= bytes -> Just ("it has " <> show size <> " bytes, and the manifest says " <> show bytes)
      _ -> Nothing

-- | The call of the C library that reads at a place of a file. @safe@:
-- it waits for the drive, and the runtime goes on meanwhile.
foreign import ccall safe "pread"
  c_pread :: CInt -> Ptr Word8 -> CSize -> COff -> IO CSsize

-- | A file that is read at a place, by any count of threads at once.
--
-- The size of the file is the one that it had when it was opened. A read
-- gives no byte past it: a file of the index does not change while it is
-- open, but for the bytes that a fold adds past the counts of the
-- manifest. So a read that a damaged record makes too long takes no more
-- memory than the file has. A read that the system refuses throws an
-- 'IOError' that names the file.
positionedFile ::
  -- | the name of the file, for the errors
  FilePath ->
  -- | its size in bytes
  Int ->
  Fd ->
  File IO
positionedFile name size (Fd descriptor) = File {size = pure size, range}
  where
    range offset count
      | offset < 0 || wanted <= 0 = pure BS.empty
      | otherwise = createAndTrim wanted (fill 0)
      where
        wanted = min count (size - offset)
        fill got buffer
          | got >= wanted = pure got
          | otherwise = do
              more <- throwErrnoIfMinus1Retry ("pread of " <> name)
                    (c_pread descriptor (buffer `plusPtr` got) (fromIntegral (wanted - got))
                          (fromIntegral (offset + got)))
              if more == 0 then pure got else fill (got + fromIntegral more) buffer

-- | A lookup in an index: reads that can end with a t'Failure'.
type Lookup = Attempt Failure

-- | Why a lookup gives no answer.
data Failure
  = -- | A file of the index holds what cannot be right, with what is
    -- wrong.
    IndexDefect !IndexFile !String
  | -- | The node's files do not give, at a place that the table of blocks
    -- names, what the index says is there, with what is wrong.
    NodeDefect !Place !String
  | -- | the system refused a read of a file of the index, with its error
    Unreadable !String
  deriving (Eq, Show)

-- | The files of the index, as a t'Failure' names them.
data IndexFile
  = TableOfBlocks
  | TxsFile
  | SpendersFile
  | TxidsFile
  | AddressFile
  deriving (Eq, Show, Enum, Bounded)

-- | A sentence that says why a lookup gives no answer.
describeFailure :: Failure -> String
describeFailure = \case
  IndexDefect file why -> "The " <> name file <> " of the index is damaged: " <> why
  NodeDefect place why -> "The node's files do not hold what the index says, in file " <> show place.file <>
        " at byte " <> show place.offset <> ": " <> why
  Unreadable why -> "A file of the index cannot be read: " <> why
  where
    name = \case
      TableOfBlocks -> "table of blocks"
      TxsFile -> "file of transactions"
      SpendersFile -> "file of spenders"
      TxidsFile -> "file of transaction ids"
      AddressFile -> "address file"

-- | The result of a lookup. A read that the system refused is a
-- 'Unreadable' failure.
runLookup :: Lookup a -> IO (Either Failure a)
runLookup action = either (Left . Unreadable . show) id <$> tryIO (runAttempt action)

-- | Ends a lookup with a defect of a file of the index.
defect :: IndexFile -> String -> Lookup a
defect file = failWith . IndexDefect file

-- | The value of a decoder, or a defect of a file of the index with the
-- reason of the decoder.
orDefect :: IndexFile -> Either String a -> Lookup a
orDefect file = either (defect file) pure

-- | Ends a lookup with a defect of the node's files at a place.
nodeDefect :: Place -> String -> Lookup a
nodeDefect place = failWith . NodeDefect place

-- | The value of a decoder of the node's files, or a defect at the
-- place that was read, with the reason of the decoder.
orNodeDefect :: Place -> Either String a -> Lookup a
orNodeDefect place = either (nodeDefect place) pure

-- | The bytes at a place of the node's block files. A file that has
-- fewer, or that cannot be read, is a 'NodeDefect'.
nodeBlock :: Index -> Place -> Lookup ByteString
nodeBlock index place = attempt (first (NodeDefect place . show) <$> tryIO (index.node.block place))

-- | The undo data at a place of the node's undo files, then its
-- checksum. A file that has fewer, or that cannot be read, is a
-- 'NodeDefect'.
nodeUndo :: Index -> Place -> Lookup ByteString
nodeUndo index place = attempt (first (NodeDefect place . show) <$> tryIO (index.node.undo place))

-- | A lookup of each item, @readsAtOnce@ at a time, in the order of the
-- items, or the failure of the first item that has one. The lookup of an
-- item may run its own reads several at once too: see the head of the
-- module.
inParallel :: Index -> (a -> Lookup b) -> [a] -> Lookup [b]
inParallel index action items = attempt
      (sequence <$> pooled (min index.readsAtOnce (length items)) items (runLookup . action))

-- | Two lookups at once, or the failure of the first that has one.
together :: Lookup a -> Lookup b -> Lookup (a, b)
together one other = attempt (both <$> concurrently (runLookup one) (runLookup other))
  where
    both (a, b) = (,) <$> a <*> b
