{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Fold
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files of a fold: the oldest blocks of the tip layer written into
-- the settled files, as the next generation of them
-- (@docs\/tip-layer.md@, "The fold").
--
-- Adapted from @Haskoin.Indexer.Follow.Fold@ of haskoin-indexer (MIT, the
-- same authors). What differs: the facts of the blocks come as lists from
-- the database of the store, and not from a tip layer in memory; and the
-- manifest is not the point where a fold takes effect.
--
-- == The problem
--
-- The settled files must take the blocks of a fold without a moment
-- when a reader, or the next start after a stop of the program or of the
-- machine, sees part of them. The flat files grow at their end, the file
-- of spenders also changes in place, for the outputs of older blocks that
-- the fold spends, and the recent sorted files are written again.
--
-- == The design
--
-- A generation of the files is what one manifest names: the counts of
-- the flat files and the sorted files. __The database says which
-- generation is the current one__ ('Haskoin.Store.Database.Types.SettledKey'),
-- so each generation has a manifest of its own name ('manifestOf'), and a
-- fold writes the files of the next generation beside those of the
-- current one, which no reader of the current one sees:
--
-- 1. The journal: the next generation, and the outputs of older blocks
--    whose spender the fold writes in place, on the drive first.
-- 2. @txs.dat@, @spenders.dat@ and @blocks.dat@ grow by the records of
--    the fold, after the counts of the current manifest, where its
--    readers read nothing.
-- 3. The spenders of the older outputs, in place. A reader of the
--    current generation reads each as no spender: its number is not
--    below the count of transactions of that generation.
-- 4. The new recent files, under names that hold the next generation.
-- 5. The manifest of the next generation, with the keys of the exact
--    path of before and those that the blocks of the fold add
--    ("Haskoin.Store.Settled.Files.Manifest", "The keys of the exact
--    path"), which the caller finds ('Haskoin.Store.Settled.Read.sharedBy').
--
-- Then the caller names the next generation in the database, in the
-- batch that takes the blocks out of it
-- ('Haskoin.Store.TipLayer.Fold.foldDatabase'), and calls 'foldDone'.
--
-- A start ('settleStart') is given the generation that the database
-- names. A journal of a later generation is of a fold that stopped
-- before its batch: the spenders that it wrote in place go back to none
-- and the flat files are cut to the counts of the manifest. Writing the
-- same values again in the next fold is not enough: it can take other
-- blocks, after a reorganisation, and a spender that it does not write
-- would stay, and become a spender when the count of transactions passes
-- it. Then every manifest and every sorted file that the manifest of
-- that generation does not name is deleted: no view is left at a start.
module Haskoin.Store.Settled.Fold
  ( FoldStep (..),
    FoldedBlock (..),
    Facts (..),
    manifestOf,
    journalPath,
    foldFiles,
    foldDone,
    settleStart,
    removeGeneration,
    generationsOnDrive,
    removeUnnamed,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word64BE)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (isPrefixOf, partition, sort)
import Data.Set qualified as Set
import Data.Serialize (runGet)
import Data.Serialize.Get (getWord64be, remaining)
import Data.Word (Word32, Word64)
import Foreign.Ptr (castPtr)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Store.Attempt (Attempt, attempt, failWith, io, orFail, runAttempt)
import Haskoin.Store.Settled.Build.Drive
  ( readDecoded,
    removeDurably,
    removeIfThere,
    syncFolder,
    withFd,
    writeAt,
    writeDurably,
    writeDurablyWith,
  )
import Haskoin.Store.Settled.Files.Address.Fold (Changes (..), foldRecords)
import Haskoin.Store.Settled.Files.Address.Record (Output (..), recordSizeAt)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), encodeEntry, entrySize)
import Haskoin.Store.Settled.Files.Manifest
  ( FileName,
    Manifest (..),
    SortedFile (..),
    SortedFiles (..),
    decodeManifest,
    encodeManifest,
    fileName,
    fileNameText,
    manifestPath,
  )
import Haskoin.Store.Settled.Files.Sorted
  ( FirstKeys,
    Stream (..),
    checkedStream,
    chunkRecords,
    keysEnd,
    mergeRecords,
    storedKeys,
  )
import Haskoin.Store.Settled.Files.Spenders (encodeSpender, spenderSize)
import Haskoin.Store.Settled.Files.Txids (txidKeySize, txidSize)
import Haskoin.Store.Settled.Files.Txs (encodeTxPlace, txPlaceSize)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Store.Settled.Scan.BuildRecord (TxPlace (..))
import System.Directory (listDirectory)
import System.FilePath (takeFileName, (</>))
import System.IO (Handle)
import System.Posix.Files (setFdSize)
import System.Posix.IO (OpenMode (WriteOnly))
import System.Posix.Unistd (fileSynchronise)

-- | The steps of a fold, in their order: the fold tells each when it is
-- done. A test stops a fold after each.
data FoldStep
  = Journaled
  | Appended
  | SpentInPlace
  | TxidsWritten
  | AddressesWritten
  | ManifestWritten
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | A block that a fold settles.
data FoldedBlock = FoldedBlock
  { -- | its record of the table of blocks
    entry :: !BlockEntry,
    hash :: !BlockHash,
    -- | the place of each of its transactions, in their order
    places :: ![TxPlace]
  }

-- | What the blocks of a fold say, with the numbers that the settled
-- files give transactions and outputs.
data Facts = Facts
  { -- | the blocks, lowest first
    blocks :: ![FoldedBlock],
    -- | a record of the file of ids for each of their transactions
    -- ('Haskoin.Store.Settled.Files.Txids.encodeTxid'), in any order
    txids :: ![ByteString],
    -- | each output that they spend, by its number, with the number of
    -- the transaction that spends it, in any order
    spenders :: ![(Word64, Word32)],
    -- | each output of theirs that has an address, in any order
    funded :: ![(AddressKey, Output)],
    -- | The address keys of their outputs, each with the whole SHA-256 of
    -- the script of the address ('Haskoin.Store.Settled.Scan.AddressKey.addressDigest'),
    -- each pair once, in any order: two scripts of one key make it a key
    -- of the exact path.
    digests :: ![(AddressKey, ByteString)],
    -- | each output with an address that they spend, with the number of
    -- its spender, in any order
    spent :: ![(AddressKey, (Output, Word32))]
  }

-- | The manifest of a generation in the folder of the settled files:
-- @manifest@ for the files that a bootstrap wrote, generation 0, and a
-- name with its number for each generation after.
manifestOf :: FilePath -> Word64 -> FilePath
manifestOf folder 0 = manifestPath folder
manifestOf folder generation = folder </> ("manifest-" <> show generation)

-- | The journal of a fold, in the folder of the settled files.
journalPath :: FilePath -> FilePath
journalPath folder = folder </> "fold-journal"

-- | Writes the files of the generation after the one of a manifest, with
-- the blocks of a fold on top: see the head of the module. Gives its
-- manifest, which is on the drive, as all its files are. The keys given
-- are those that the blocks add to the keys of the exact path. The action
-- is told each step when it is done. A fold whose records cannot be
-- written ends with the reason; the next fold, or the next start, undoes
-- what it wrote.
foldFiles ::
  FilePath -> Word64 -> Manifest -> Facts -> [AddressKey] -> (FoldStep -> IO ()) -> IO (Either String Manifest)
foldFiles folder current before facts added tell = runAttempt $ do
  top <- case reverse facts.blocks of
    block : _ -> pure block
    [] -> failWith "a fold of no block"
  let next = current + 1
      height = before.height + fromIntegral (length facts.blocks)
      txCount = top.entry.firstTx + top.entry.txCount
      outputCount = top.entry.firstOutput + fromIntegral top.entry.outputCount
      (older, newer) = partition ((< before.outputCount) . fst) (sort facts.spenders)
  entries <- orFail (traverse (\block -> encodeEntry block.entry) facts.blocks)
  -- What a fold before this one that failed left: its blocks can differ
  attempt (undoStoppedFold folder current before)
  -- 1
  io (writeDurably (journalPath folder) (encodeJournal next (map fst older)))
  io (tell Journaled)
  -- 2
  io $ do
    replaceEnd
      (path before.txs)
      (txPlaceSize * fromIntegral before.txCount)
      (BS.concat [encodeTxPlace place | block <- facts.blocks, place <- block.places])
    replaceEnd
      (path before.spenders)
      (spenderSize * fromIntegral before.outputCount)
      (newSpenders before.outputCount outputCount newer)
    replaceEnd (path before.blocks) (entrySize * (fromIntegral before.height + 1)) (BS.concat entries)
    tell Appended
  -- 3
  io (writeInPlace (path before.spenders) [(output, Just spender) | (output, spender) <- older] >> tell SpentInPlace)
  -- 4
  txidFiles <- writeSorted "txids" next $ do
    old <- recentChunks before.txids
    pure (checkedStream txidKeySize (mergeRecords (chunkRecords (const txidSize) old) (sort facts.txids)))
  io (tell TxidsWritten)
  addressFiles <- writeSorted "addresses" next $ do
    old <- recentChunks before.addresses
    pure (checkedStream addressKeySize (foldRecords before.txCount changes (chunkRecords addressRecordSize old)))
  io (tell AddressesWritten)
  -- 5
  let after =
        Manifest
          { height,
            hash = top.hash,
            txCount,
            outputCount,
            blocks = before.blocks,
            txs = before.txs,
            spenders = before.spenders,
            txids = SortedFiles {base = before.txids.base, recent = Just txidFiles},
            addresses = SortedFiles {base = before.addresses.base, recent = Just addressFiles},
            exactKeys = Set.toAscList (Set.fromList (before.exactKeys <> added))
          }
  io (writeDurably (manifestOf folder next) (encodeManifest after) >> syncFolder folder >> tell ManifestWritten)
  pure after
  where
    path :: FileName -> FilePath
    path name = folder </> fileNameText name
    changes = changesOf (sort facts.funded) (sort facts.spent)
    -- The recent file of a kind and its table, from the records that an
    -- action reads and joins: the stream is made inside the write, so
    -- that nothing holds the records that were written
    writeSorted :: String -> Word64 -> IO Stream -> Attempt String SortedFile
    writeSorted kind generation stream = do
      let stem = kind <> "-recent-g" <> show generation
          names = (,) <$> fileName stem <*> fileName (stem <> ".keys")
      (records', keys') <- maybe (failWith ("no name for the recent file of " <> kind)) pure names
      written <- io (writeDurablyWith (path records') (\handle -> writeStream handle =<< stream))
      table <- either (\why -> io (removeIfThere (path records')) >> failWith why) pure written
      io (writeDurably (path keys') (storedKeys table))
      pure SortedFile {records = records', keys = keys', size = keysEnd table}
    -- The bytes of the recent file of a kind before the fold, read as
    -- they are used
    recentChunks :: SortedFiles -> IO [ByteString]
    recentChunks files =
      maybe (pure []) (fmap BL.toChunks . BL.readFile . path . (\file -> file.records)) files.recent

-- | The fold of a generation is in the database: its journal goes.
foldDone :: FilePath -> IO ()
foldDone folder = removeDurably (journalPath folder)

-- | The spenders of the outputs of a fold, from the first output of the
-- fold to the count of outputs after it: the spender that the fold gives
-- an output, or none. The pairs are in the order of the outputs.
newSpenders :: Word64 -> Word64 -> [(Word64, Word32)] -> ByteString
newSpenders from to spent = BS.concat (go from spent)
  where
    go output pairs
      | output >= to = []
      | (number, spender) : rest <- pairs, number == output = encodeSpender (Just spender) : go (output + 1) rest
      | otherwise = encodeSpender Nothing : go (output + 1) pairs

-- | The changes of a fold for each address, in the order of the keys,
-- from its funded outputs and its spent outputs, both in the order of
-- their keys.
changesOf :: [(AddressKey, Output)] -> [(AddressKey, (Output, Word32))] -> [Changes]
changesOf [] [] = []
changesOf funded gone = case (funded, gone) of
  ((key, _) : _, (other, _) : _) | key > other -> of' other
  ((key, _) : _, _) -> of' key
  ([], (key, _) : _) -> of' key
  where
    of' key =
      let (mine, otherFunded) = span ((== key) . fst) funded
          (mineGone, otherGone) = span ((== key) . fst) gone
       in Changes {key, funded = map snd mine, spent = map snd mineGone} : changesOf otherFunded otherGone

-- | The size of the address record that starts these bytes, as
-- 'Haskoin.Store.Settled.Files.Sorted.chunkRecords' asks it: 0 when the
-- bytes end before its size, and -1 when they are not the start of a
-- record. The size of a record is a count of at most 7 bytes after its
-- key.
addressRecordSize :: ByteString -> Int
addressRecordSize bytes = case recordSizeAt bytes 0 of
  0 | BS.length bytes >= addressKeySize + 7 -> -1
  size -> size

-- | Writes the records of a sorted file, many at a time, and gives its
-- table of first keys, or the failure that ends its records.
writeStream :: Handle -> Stream -> IO (Either String FirstKeys)
writeStream handle = go [] (0 :: Int)
  where
    go pending count = \case
      Record record rest
        | count >= 4096 -> flush pending >> go [record] 1 rest
        | otherwise -> go (record : pending) (count + 1) rest
      End table -> flush pending >> pure table
    flush pending = BS.hPut handle (BS.concat (reverse pending))

-- | Writes bytes into a file at an offset, cuts the file where they end,
-- and has the system write it to the drive.
replaceEnd :: FilePath -> Int -> ByteString -> IO ()
replaceEnd path at bytes =
  withFd path WriteOnly $ \descriptor -> do
    unsafeUseAsCStringLen bytes $ \(pointer, size) -> writeAt path descriptor at (castPtr pointer) size
    setFdSize descriptor (fromIntegral (at + BS.length bytes))
    fileSynchronise descriptor

-- | Writes the spender of each output in place, or no spender, and has
-- the system write the file to the drive. The outputs are in their
-- order, so that the writes are near each other.
writeInPlace :: FilePath -> [(Word64, Maybe Word32)] -> IO ()
writeInPlace path spent =
  withFd path WriteOnly $ \descriptor -> do
    forM_ spent $ \(output, spender) ->
      unsafeUseAsCStringLen (encodeSpender spender) $ \(pointer, count) ->
        writeAt path descriptor (spenderSize * fromIntegral output) (castPtr pointer) count
    fileSynchronise descriptor

-- | The first line of a journal: the name of the format and its version.
journalLine :: ByteString
journalLine = BC.pack "haskoin-store-fold-journal 1\n"

-- | The bytes of a journal: its first line, the generation that the fold
-- writes, then each output whose spender it writes in place, as 8 bytes,
-- most significant first.
encodeJournal :: Word64 -> [Word64] -> ByteString
encodeJournal generation outputs =
  journalLine <> BL.toStrict (toLazyByteString (word64BE generation <> foldMap word64BE outputs))

-- | A journal from its bytes: the generation of the fold, and the outputs.
decodeJournal :: ByteString -> Either String (Word64, [Word64])
decodeJournal bytes
  | not (journalLine `BS.isPrefixOf` bytes) = Left "the file is not a journal of a fold"
  | otherwise = runGet journal (BS.drop (BS.length journalLine) bytes)
  where
    journal = do
      generation <- getWord64be
      count <- (`div` 8) <$> remaining
      outputs <- mapM (const getWord64be) [1 .. count]
      pure (generation, outputs)

-- | Undoes a fold that stopped before the database named its generation:
-- see the head of the module. The generation and the manifest are the
-- current ones. A journal of the current generation, or of one before,
-- is of a fold that is in the database, and only goes. A journal that
-- does not decode ends with the reason, and the files stay as they are.
undoStoppedFold :: FilePath -> Word64 -> Manifest -> IO (Either String ())
undoStoppedFold folder current manifest = runAttempt $ do
  journal <- io (try (BS.readFile (journalPath folder)) :: IO (Either IOException ByteString))
  case journal of
    Left _ -> pure ()
    Right bytes -> do
      (generation, outputs) <- orFail (decodeJournal bytes)
      when (generation > current) . io $ do
        writeInPlace (path manifest.spenders) [(output, Nothing) | output <- outputs]
        replaceEnd (path manifest.txs) (txPlaceSize * fromIntegral manifest.txCount) BS.empty
        replaceEnd (path manifest.spenders) (spenderSize * fromIntegral manifest.outputCount) BS.empty
        replaceEnd (path manifest.blocks) (entrySize * (fromIntegral manifest.height + 1)) BS.empty
      io (removeDurably (journalPath folder))
  where
    path name = folder </> fileNameText name

-- | The files of a start, given the generation that the database names:
-- its manifest, after a fold that stopped is undone and every file of
-- another generation is deleted. No view is left at a start, so nothing
-- reads the files of a generation before. Ends with the reason when the
-- manifest of the generation is not there or a journal does not decode.
settleStart :: FilePath -> Word64 -> IO (Either String Manifest)
settleStart folder current = runAttempt $ do
  manifest <-
    io (readDecoded decodeManifest (manifestOf folder current))
      >>= maybe (failWith ("no manifest of generation " <> show current <> " of the settled files")) pure
  attempt (undoStoppedFold folder current manifest)
  io $ do
    names <- listDirectory folder
    let kept = takeFileName (manifestOf folder current)
    forM_ [name | name <- names, isManifest name, name /= kept] (removeIfThere . (folder </>))
    removeUnnamed folder [manifest]
  pure manifest
  where
    isManifest name = name == "manifest" || "manifest-" `isPrefixOf` name

-- | Deletes the files of a generation that no view names any more
-- ('Haskoin.Store.Database.Views.retiredGenerations'): its manifest, and
-- the sorted files that the manifests left do not name. The flat files
-- and the base files are shared, and stay.
removeGeneration :: FilePath -> Word64 -> IO ()
removeGeneration folder generation = do
  removeIfThere (manifestOf folder generation)
  names <- listDirectory folder
  left <- mapM (readDecoded decodeManifest . (folder </>)) [name | name <- names, isManifest name]
  -- a manifest that cannot be read may name any file: nothing goes then
  forM_ (sequence left) (removeUnnamed folder)
  where
    isManifest name = name == "manifest" || "manifest-" `isPrefixOf` name

-- | The generations that have a manifest in the folder.
generationsOnDrive :: FilePath -> IO [Word64]
generationsOnDrive folder = do
  names <- listDirectory folder
  pure (sort ([0 | "manifest" `elem` names] <> [n | name <- names, Just n <- [numbered name]]))
  where
    numbered name = case splitAt (length prefix) name of
      (start, digits@(_ : _)) | start == prefix, all (`elem` ['0' .. '9']) digits -> Just (read digits)
      _ -> Nothing
    prefix = "manifest-" :: String

-- | Deletes the sorted files that none of these manifests names: the
-- recent files of generations that are gone, the base files that a join
-- replaced ("Haskoin.Store.Settled.Join"), and what a fold or a join
-- that stopped left. With no manifest, nothing is deleted.
removeUnnamed :: FilePath -> [Manifest] -> IO ()
removeUnnamed folder manifests = unless (null manifests) $ do
  names <- listDirectory folder
  let named = concatMap namesOf manifests
  forM_ [name | name <- names, sortedFile name, name `notElem` named] (removeIfThere . (folder </>))
  syncFolder folder
  where
    namesOf named =
      [ fileNameText name
      | files <- [named.txids, named.addresses],
        file <- files.base : maybe [] pure files.recent,
        name <- [file.records, file.keys]
      ]
    -- The names that a manifest gives a sorted file, base or recent,
    -- with its table, and the temporary names of their writes: a base
    -- that a join replaced goes when no manifest names it
    sortedFile name = any (`isPrefixOf` name) ["txids", "addresses"]
