{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Join
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The join of the base and recent sorted files of the settled files into
-- a new base (@docs\/tip-layer.md@, "The join").
--
-- Adapted from @Haskoin.Indexer.Follow.Join@ of haskoin-indexer (MIT, the
-- same authors). What differs: the new base files and their manifest are
-- those of the next generation, and the database names it, as after a
-- fold; and the failures are t'Haskoin.Store.Attempt.Attempt' values.
--
-- == The problem
--
-- Each fold writes the recent files again, whole: the file of ids and
-- the address file of all the blocks since the last base. With a fold
-- every few blocks, a fold that writes all the blocks since the
-- bootstrap would take longer each day. A new base that holds both makes
-- the recent files empty again. It must be written beside the requests,
-- which still read the files before: 67 GB of base files on mainnet,
-- read and written in one to two minutes.
--
-- == The design
--
-- The new base is the base that a bootstrap whose settled part ends at
-- the same block writes: the same bytes, with its table of first keys.
-- Only the names differ: @txids-base-gG@ and @addresses-base-gG@, with
-- the generation @G@ that the join makes, so that they never take the
-- name of a file that is open. The flat files (@blocks.dat@, @txs.dat@
-- and @spenders.dat@) are not touched: they have no base and no recent
-- part.
--
-- 1. The room: the join writes nothing when the drive has not the room
--    for the files that it joins, with their tables, and a margin
--    ('roomMargin'). The two files of records are created at their size
--    at once.
-- 2. The file of ids, by the buckets of the build of ids
--    ("Haskoin.Store.Settled.Build.TxidsPlan"): the records of a bucket
--    in the base and in the recent file merge, a few buckets at a time.
-- 3. The address file, by parts of about 64 MiB: a part of the base and
--    the recent records of the same keys join into one part, which
--    copies the base records that the recent file does not touch without
--    decoding them.
-- 4. The manifest of the next generation names the new base files and
--    no recent file.
--
-- Then the caller names the next generation in the database, with the
-- same fold height, in one batch. The generation before goes when no
-- view names it, as after a fold.
--
-- == Stops and failures
--
-- Nothing that the join writes is named by the manifest of the current
-- generation, so a stop before the batch leaves the files as they were
-- for every reader; the next start deletes the files and the manifest
-- that the database does not name
-- ('Haskoin.Store.Settled.Fold.settleStart'). A join that fails deletes
-- what it wrote.
module Haskoin.Store.Settled.Join
  ( JoinStep (..),
    DriveRoom (..),
    joinFiles,
    recentBytes,
    baseBytes,
    roomMargin,
    partBytes,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (Exception, IOException, evaluate, throwIO, try)
import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Foldable (toList)
import Data.List (sortOn)
import Data.Set qualified as Set
import Data.Word (Word64)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Attempt (Attempt, failWith, io, runAttempt)
import Haskoin.Store.Settled.Build.Drive
  ( createFlat,
    freeBytes,
    syncFile,
    withFd,
    writeAt,
    writeDurably,
    writeDurablyWith,
  )
import Haskoin.Store.Settled.Build.Tasks (inThreads)
import Haskoin.Store.Settled.Build.TxidsPlan (bucketStart, txidBuckets)
import Haskoin.Store.Settled.Files.Address.Join (joinPart)
import Haskoin.Store.Settled.Files.Address.Record (recordSizeAt)
import Haskoin.Store.Settled.Files.Manifest
  ( FileName,
    Manifest (..),
    SortedFile (..),
    SortedFiles (..),
    encodeManifest,
    fileName,
    fileNameText,
  )
import Haskoin.Store.Settled.Files.Sorted
  ( FirstKeys,
    Span (..),
    blockOf,
    bytesBelow,
    concatKeys,
    cutsOf,
    fileStart,
    keysEnd,
    mergeFixed,
    partKeys,
    seamEnd,
    storedKeys,
  )
import Haskoin.Store.Settled.Files.Txids (txidKeySize, txidKeys, txidSize)
import Haskoin.Store.Settled.Fold (manifestOf, removeUnnamed)
import Haskoin.Store.Settled.Read.Index (Index (..), Sorted (..), SortedPair (..))
import Haskoin.Store.Settled.Scan.AddressKey (addressKeySize)
import Haskoin.Store.NodeFiles (File (..))
import System.FilePath ((</>))
import System.IO (Handle)
import System.Posix.Files (fileSize, getFileStatus, setFileSize)
import System.Posix.IO (OpenMode (WriteOnly))
import System.Posix.Types (Fd)

-- | The steps of a join, in their order: the join tells each when it is
-- done. A test stops a join after each.
data JoinStep
  = -- | the room is there, and the two files of records are created at
    -- their size
    RoomReserved
  | -- | the file of ids and its table are written
    TxidsJoined
  | -- | the address file and its table are written
    AddressesJoined
  | -- | the manifest of the next generation names the new base files
    JoinWritten
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The room on the drive for a join that did not start: the bytes that
-- it needs, its margin included, and the bytes that are free.
data DriveRoom = DriveRoom
  { needed :: !Int,
    free :: !Int
  }
  deriving (Eq, Show)

-- | The bytes of the recent files of a manifest, both kinds: what makes
-- a join fall due, and what each fold writes again.
recentBytes :: Manifest -> Int
recentBytes manifest = sum [file.size | files <- [manifest.txids, manifest.addresses], Just file <- [files.recent]]

-- | The bytes of the base files of a manifest, both kinds.
baseBytes :: Manifest -> Int
baseBytes manifest = sum [files.base.size | files <- [manifest.txids, manifest.addresses]]

-- | The bytes that a join leaves free on the drive, beyond its files:
-- 1 GiB, as haskoin-indexer.
roomMargin :: Int
roomMargin = 1024 * 1024 * 1024

-- | The bytes of a part of the address file that a thread joins: 64 MiB,
-- as haskoin-indexer.
partBytes :: Int
partBytes = 64 * 1024 * 1024

-- | Joins the base and recent files of the open index of the current
-- generation into the base files of the next one, in the folder of the
-- settled files: see the head of the module. Gives the manifest of the
-- next generation, on the drive, or the room that the drive lacks, when
-- it wrote nothing. The action is told each step when it is done. A join
-- that fails gives the reason, and deletes what it wrote.
joinFiles ::
  FilePath ->
  -- | the current generation
  Word64 ->
  Index ->
  -- | the bytes of a part of the address file
  Int ->
  -- | the bytes to leave free on the drive
  Int ->
  (JoinStep -> IO ()) ->
  IO (Either String (Either DriveRoom Manifest))
joinFiles folder current index partSize margin tell = do
  -- What a join or a fold that stopped left
  removeUnnamed folder [before]
  needed <- (margin +) . sum <$> mapM (fmap (fromIntegral . fileSize) . getFileStatus . path) joined
  free <- fromIntegral <$> freeBytes folder
  if free < needed
    then pure (Right (Left DriveRoom {needed, free}))
    else do
      written <-
        either (Left . show @IOException) (either (\(Defect why) -> Left why) id) <$> try (try (runAttempt write))
      either (\why -> removeUnnamed folder [before] >> pure (Left why)) (pure . Right . Right) written
  where
    next = current + 1
    before = index.manifest
    path :: FileName -> FilePath
    path name = folder </> fileNameText name
    -- The files that the join reads, with their tables
    joined =
      [ name
      | files <- [before.txids, before.addresses],
        file <- files.base : toList files.recent,
        name <- [file.records, file.keys]
      ]
    recentSize files = maybe 0 (\file -> file.size) files.recent
    write :: Attempt String Manifest
    write = do
      (idsName, idsKeys) <- named "txids"
      (addressesName, addressesKeys) <- named "addresses"
      let idsSize = txidSize * fromIntegral before.txCount
      unless (before.txids.base.size + recentSize before.txids == idsSize) $
        failWith "the files of ids do not hold one record for each settled transaction"
      threads <- io (min joinThreads <$> getNumCapabilities)
      io $ do
        createFlat (path idsName) idsSize
        createFlat (path addressesName) (before.addresses.base.size + recentSize before.addresses)
        tell RoomReserved
      idsTable <- io (joinTxids threads (path idsName) (fromIntegral before.txCount) index.txids)
      io (writeDurably (path idsKeys) (storedKeys idsTable) >> tell TxidsJoined)
      addressesEnd <-
        io . writeDurablyWith (path addressesKeys) $
          joinAddresses threads partSize (path addressesName) index.addresses
      io (tell AddressesJoined)
      let idsBase = SortedFile {records = idsName, keys = idsKeys, size = keysEnd idsTable}
          addressesBase = SortedFile {records = addressesName, keys = addressesKeys, size = addressesEnd}
          after =
            Manifest
              { height = before.height,
                hash = before.hash,
                txCount = before.txCount,
                outputCount = before.outputCount,
                blocks = before.blocks,
                txs = before.txs,
                spenders = before.spenders,
                txids = SortedFiles {base = idsBase, recent = Nothing},
                addresses = SortedFiles {base = addressesBase, recent = Nothing},
                -- a join neither makes nor ends the sharing of a key: the
                -- keys of the exact path are those of before
                exactKeys = before.exactKeys
              }
      io (writeDurably (manifestOf folder next) (encodeManifest after) >> tell JoinWritten)
      pure after
    -- The names of the new base file of a kind and of its table
    named kind = do
      let base = kind <> "-base-g" <> show next
      maybe
        (failWith ("no name for the new base file of " <> kind))
        pure
        ((,) <$> fileName base <*> fileName (base <> ".keys"))

-- | The threads of a join, at most: 4. The join waits for the drive more
-- than for the processors, each thread holds about three parts of 64 MiB,
-- and the questions that the server answers meanwhile read the same
-- drive.
joinThreads :: Int
joinThreads = 4

-- | A file of the index that does not hold what a join reads: the
-- reason. Thrown in the threads of a join, and given as its failure.
newtype Defect = Defect String
  deriving (Show)

instance Exception Defect

-- | Writes the joined file of ids, by the buckets of step 5 of the first
-- build, and gives its table: see the head of the module.
joinTxids :: Int -> FilePath -> Int -> SortedPair -> IO FirstKeys
joinTxids threads output transactions pair = do
  let buckets = txidBuckets transactions
      starts =
        [ BL.toStrict (toLazyByteString (word32BE (fromIntegral (bucketStart buckets bucket)))) <> BS.replicate 4 0
        | bucket <- [1 .. buckets - 1]
        ]
      ofIds = placesOf txidKeySize (\_ _ -> txidSize)
  bases <- ofIds (Just pair.base) starts
  recents <- ofIds pair.recent starts
  let jobs = zip3 [0 :: Int ..] (spans bases) (spans recents)
  tables <- inThreads threads jobs (\_ -> pure ()) (withFd output WriteOnly) $ \descriptor (bucket, base, recent) -> do
    merged <- mergeFixed txidSize <$> readSpan (Just pair.base) base <*> readSpan pair.recent recent
    -- Evaluated now: the table of a bucket that is not would hold its
    -- records until the end, 18 GB on mainnet
    table <- evaluate =<< orDefect ("bucket " <> show bucket <> " of the joined file of ids") (txidKeys merged)
    writeBytes output descriptor (base.offset + recent.offset) merged
    pure [(bucket, table)]
  table <- orDefect "the joined file of ids" (concatKeys txidKeySize (map snd (sortOn fst tables)))
  unless (keysEnd table == txidSize * transactions) $
    throwIO (Defect "the joined file of ids does not end after the record of the last transaction")
  syncFile output
  pure table

-- | Writes the joined address file, by parts, adds the entries of its
-- table to a file, and gives its size: see the head of the module.
joinAddresses :: Int -> Int -> FilePath -> SortedPair -> Handle -> IO Int
joinAddresses threads partSize output pair keys = do
  let cutsIn sorted = cutsOf sorted.keys partSize
      cuts = Set.toAscList (Set.fromList (map snd (concatMap cutsIn (pair.base : toList pair.recent))))
      ofAddresses = placesOf addressKeySize recordSizeAt
  bases <- ofAddresses (Just pair.base) cuts
  recents <- ofAddresses pair.recent cuts
  turn <- newTVarIO (0 :: Int, fileStart)
  let jobs = zip3 [0 :: Int ..] (spans bases) (spans recents)
  _ <- inThreads threads jobs (\_ -> pure ()) (withFd output WriteOnly) $ \descriptor (part, base, recent) -> do
    let near key = maybe 0 (\block -> block.offset - base.offset) (blockOf pair.base.keys key)
    let named = "part " <> show part <> " of the joined address file"
    records <- orDefect named =<< (joinPart near <$> readSpan (Just pair.base) base <*> readSpan pair.recent recent)
    -- The turn of the part: the parts before it are in the table
    seam <- atomically $ do
      (next, seam) <- readTVar turn
      check (next == part)
      pure seam
    (entries, after) <- orDefect named (partKeys addressKeySize recordSizeAt seam records)
    BS.hPut keys entries
    -- Evaluated before the next part takes it, so that it holds no record
    _ <- evaluate after
    atomically (writeTVar turn (part + 1, after))
    writeBytes output descriptor (seamEnd seam) records
  end <- seamEnd . snd <$> readTVarIO turn
  setFileSize output (fromIntegral end)
  syncFile output
  pure end

-- | Where the records of keys start in a sorted file of the index, or
-- would start, after 0 and before the end of the file: the bounds of the
-- parts that the keys cut. A kind without a recent file has none.
placesOf :: Int -> (ByteString -> Int -> Int) -> Maybe Sorted -> [ByteString] -> IO [Int]
placesOf keySize sizeAt sorted keys = case sorted of
  Nothing -> pure (replicate (length keys + 2) 0)
  Just file -> do
    places <- mapM (placeOf file) keys
    pure (0 : places <> [keysEnd file.keys])
  where
    placeOf file key = case blockOf file.keys key of
      Nothing -> pure 0
      Just block -> do
        bytes <- readSpan (Just file) block
        (block.offset +) <$> orDefect "a block of a sorted file" (bytesBelow keySize sizeAt key bytes)

-- | The parts between bounds.
spans :: [Int] -> [Span]
spans places = zipWith (\from to -> Span {offset = from, size = to - from}) places (drop 1 places)

-- | The bytes of a part of a sorted file of the index: none for a kind
-- without a recent file.
readSpan :: Maybe Sorted -> Span -> IO ByteString
readSpan Nothing _ = pure BS.empty
readSpan (Just sorted) part = do
  bytes <- sorted.file.range part.offset part.size
  unless (BS.length bytes == part.size) $
    throwIO (Defect ("a sorted file ends before byte " <> show (part.offset + part.size)))
  pure bytes

-- | Writes bytes at a place of a file.
writeBytes :: FilePath -> Fd -> Int -> ByteString -> IO ()
writeBytes output descriptor at bytes =
  unsafeUseAsCStringLen bytes (\(pointer, size) -> writeAt output descriptor at (castPtr pointer) size)

-- | A value, or its failure as a t'Defect' of what is named.
orDefect :: String -> Either String a -> IO a
orDefect what = either (\why -> throwIO (Defect (what <> ": " <> why))) pure
