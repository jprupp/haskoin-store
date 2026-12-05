{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Store.Settled.Files.Manifest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The manifest: the one small file that says which files are the index
-- now, and up to which block.
--
-- == The problem
--
-- A fold writes new sorted files and adds records at the end of the flat
-- files. If the indexer stops in the middle, the files on disk are a mix
-- of two states. The index has no log to undo that. It has one commit
-- point instead: the manifest, which is replaced in one rename when all
-- the files of the new state are complete. Before the rename, the old
-- manifest names files that are complete, and holds counts that leave out
-- every record that was added since.
--
-- == The format
--
-- The manifest is text, in ASCII, so that a person can read it and no
-- byte order is in question. Each line is a name, then its values, with
-- one space between them. A number is in decimal. The hash of the block
-- is hex as the node prints it.
--
-- > haskoin-store-manifest 2
-- > height 978060
-- > block 00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6
-- > transactions 1489211034
-- > outputs 4038170522
-- > blocks blocks.dat
-- > txs txs.dat
-- > spenders spenders.dat
-- > txids-base txids.1 txids.1.keys 17870532408
-- > txids-recent txids.2 txids.2.keys 20740512
-- > addresses-base addresses.1 addresses.1.keys 52204117730
-- > addresses-recent addresses.2 addresses.2.keys 80112997
-- > exact-keys 0f4c2a1b9e8d7c6b5a493827
-- > end
--
-- The first line names the format and its version. The lines of the
-- recent files are there when the files are. The line @exact-keys@ is
-- always there, with no key or with some: see "The keys of the exact
-- path" below. The last line is @end@: a
-- manifest that was cut short, which a rename without a sync to disk can
-- leave after a loss of power, is refused, and not read as a shorter
-- one. A line that this version does not know is refused too: a later
-- version changes the number of the first line.
--
-- A sorted file has three values: the name of the file of its records,
-- the name of the file of its table of first keys
-- ("Haskoin.Store.Settled.Files.Sorted"), and the size of its records in bytes.
-- A flat file has its name only: what counts in it is the first
-- @height + 1@ blocks, the transactions and the outputs of the lines
-- above.
--
-- == The keys of the exact path
--
-- An address record is named by 12 bytes of the SHA-256 of a script
-- ("Haskoin.Store.Settled.Scan.AddressKey"). Two scripts can share them,
-- and their record then holds the transactions of both
-- (once in @docs\/settled-api.md@, removed on 2026-12-05). A record can also
-- hold two transactions with one id, which only two coinbases of the
-- days before BIP 34 have ("Haskoin.Store.Settled.Build.Replaced"). The
-- readers answer for such a record only on the exact path, which reads
-- every transaction of the record; for any other record they answer from
-- its numbers alone, and resolve only the transactions of a page.
--
-- So the manifest lists, in hex and in rising order, every key whose
-- record is of one of these two kinds: the keys of the exact path. Each
-- writer of a generation keeps the list whole: the first build finds
-- them, a fold adds those that its blocks make, and a join keeps the
-- list. A key that is not listed has the record of one script, with one
-- transaction for each of its numbers.
--
-- Version 1 had no such list. Its manifests are refused, with a message
-- that says to bootstrap again: read as a manifest with no key of the
-- exact path, they would make the readers answer for a shared record as
-- for any other.
--
-- A name is the name of a file in the folder of the index: it has no
-- folder in it, and no space. t'FileName' holds such names only, so that
-- every manifest that is written can be read.
--
-- This module gives the bytes and reads them, and the name of the file
-- in the folder of the index ('manifestPath'). The rename, and the sync
-- before it, are for whoever writes the file.
module Haskoin.Store.Settled.Files.Manifest
  ( Manifest (..),
    manifestPath,
    SortedFiles (..),
    SortedFile (..),
    FileName,
    fileName,
    fileNameText,
    encodeManifest,
    decodeManifest,
  )
where

import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List (sort)
import Data.Maybe (isJust)
import Data.ByteString.Short (fromShort, toShort)
import Data.Text.Encoding (decodeLatin1, encodeUtf8)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex, hexToBlockHash)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Util (decodeHex, encodeHex)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | What the manifest says: the last settled block, the counts of the
-- flat files, and the name of each file of the index.
data Manifest = Manifest
  { -- | the height of the last settled block: the table of blocks counts
    -- this many records, plus 1
    height :: !BlockHeight,
    -- | The hash of the last settled block. At a start, the indexer
    -- checks that the node still has this block at this height.
    hash :: !BlockHash,
    -- | the count of the settled transactions: the records of the file of
    -- transactions
    txCount :: !Word32,
    -- | the count of the settled outputs: the records of the file of
    -- spenders
    outputCount :: !Word64,
    -- | the table of blocks
    blocks :: !FileName,
    -- | the file of transactions
    txs :: !FileName,
    -- | the file of spenders
    spenders :: !FileName,
    -- | the files of transaction ids
    txids :: !SortedFiles,
    -- | the address files
    addresses :: !SortedFiles,
    -- | The keys of the exact path, in rising order, each once: see the
    -- head of the module.
    exactKeys :: ![AddressKey]
  }
  deriving (Eq, Show)

-- | The manifest of the index in a folder: its file @manifest@.
manifestPath :: FilePath -> FilePath
manifestPath index = index </> "manifest"

-- | The two files of one sorted file: the large base, and the recent
-- file, which holds what changed since the base was written. An index
-- that the first build just wrote has no recent file.
data SortedFiles = SortedFiles
  { base :: !SortedFile,
    recent :: !(Maybe SortedFile)
  }
  deriving (Eq, Show)

-- | One sorted file on disk.
data SortedFile = SortedFile
  { -- | the file of its records
    records :: !FileName,
    -- | the file of its table of first keys
    keys :: !FileName,
    -- | the size of its records, in bytes
    size :: !Int
  }
  deriving (Eq, Show)

-- | The name of a file in the folder of the index: letters and digits of
-- ASCII, @.@, @-@ and @_@, and neither @.@ nor @..@.
newtype FileName = FileName ByteString
  deriving (Eq, Ord, Show)

-- | A name, if it is one that a manifest can hold.
fileName :: String -> Maybe FileName
fileName name
  | null name || name `elem` [".", ".."] || not (all allowed name) = Nothing
  | otherwise = Just (FileName (BC.pack name))
  where
    allowed c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ("._-" :: String)

-- | The name, to open the file with.
fileNameText :: FileName -> String
fileNameText (FileName name) = BC.unpack name

-- | The first line: the name of the format, and its version.
firstLine :: ByteString
firstLine = "haskoin-store-manifest 2"

-- | The first line of a manifest of version 1, which listed no key of the
-- exact path.
firstLineOne :: ByteString
firstLineOne = "haskoin-store-manifest 1"

-- | Why a manifest of version 1 is refused, and what to do.
versionOne :: String
versionOne =
  unwords
    [ "The settled files are of version 1, which this store no longer reads:",
      "their manifest does not list the address keys that two scripts share.",
      "Bootstrap the store again: stop it, delete its database and its settled",
      "files (the folders db and settled of its network), and start it."
    ]

-- | The last line.
lastLine :: ByteString
lastLine = "end"

-- | The bytes of a manifest.
encodeManifest :: Manifest -> ByteString
encodeManifest manifest =
  BC.unlines $
    [firstLine]
      <> map
        BC.unwords
        ( [ ["height", decimal manifest.height],
            ["block", encodeUtf8 (blockHashToHex manifest.hash)],
            ["transactions", decimal manifest.txCount],
            ["outputs", decimal manifest.outputCount],
            ["blocks", name manifest.blocks],
            ["txs", name manifest.txs],
            ["spenders", name manifest.spenders]
          ]
            <> sorted "txids" manifest.txids
            <> sorted "addresses" manifest.addresses
            <> [("exact-keys" : map keyHex manifest.exactKeys)]
        )
      <> [lastLine]
  where
    decimal :: (Show a) => a -> ByteString
    decimal = BC.pack . show
    name (FileName bytes) = bytes
    sorted label files = (label <> "-base") `line` Just files.base <> (label <> "-recent") `line` files.recent
    line label = maybe [] (\file -> [[label, name file.records, name file.keys, decimal file.size]])
    keyHex (AddressKey key) = encodeUtf8 (encodeHex (fromShort key))

-- | A manifest from its bytes. Refused: another first line, a manifest
-- that does not end with its last line, a line that is there twice, that
-- is missing or that this version does not know, and a value that is not
-- what its line holds.
decodeManifest :: ByteString -> Either String Manifest
decodeManifest bytes = do
  body <- case BC.lines bytes of
    first : rest | first == firstLine -> Right rest
    first : _ | first == firstLineOne -> Left versionOne
    _ -> Left "not a manifest of this version"
  values <- case reverse body of
    final : before | final == lastLine && BC.last bytes == '\n' -> Right (map BC.words (reverse before))
    _ -> Left "the manifest is cut short"
  let labels = [label | label : _ <- values]
      known =
        [ "height",
          "block",
          "transactions",
          "outputs",
          "blocks",
          "txs",
          "spenders",
          "txids-base",
          "txids-recent",
          "addresses-base",
          "addresses-recent",
          "exact-keys"
        ]
      duplicates = [a | (a, b) <- zip (sort labels) (drop 1 (sort labels)), a == b]
      the :: ByteString -> Either String [ByteString]
      the label = maybe (Left ("the manifest has no line " <> BC.unpack label)) Right (lookup label [(l, v) | l : v <- values])
      one parse label =
        the label >>= \case
          [value] | Just parsed <- parse value -> Right parsed
          _ -> Left ("the manifest has a wrong line " <> BC.unpack label)
      sorted label = do
        base <- sortedFile (label <> "-base") =<< the (label <> "-base")
        recent <-
          if (label <> "-recent") `elem` labels
            then fmap Just (sortedFile (label <> "-recent") =<< the (label <> "-recent"))
            else pure Nothing
        pure SortedFiles {base, recent}
  unless (length labels == length values) (Left "the manifest has an empty line")
  unless (all (`elem` known) labels) (Left "the manifest has a line that this version does not know")
  mapM_ (\label -> Left ("the manifest has two lines " <> BC.unpack label)) (take 1 duplicates)
  height <- one number "height"
  hash <- one (hexToBlockHash . decodeLatin1) "block"
  txCount <- one number "transactions"
  outputCount <- one number "outputs"
  blocks <- one parseName "blocks"
  txs <- one parseName "txs"
  spenders <- one parseName "spenders"
  txids <- sorted "txids"
  addresses <- sorted "addresses"
  exactKeys <- the "exact-keys" >>= rising . traverse parseKey
  pure Manifest {height, hash, txCount, outputCount, blocks, txs, spenders, txids, addresses, exactKeys}
  where
    parseName = fileName . BC.unpack
    parseKey hex = case decodeHex (decodeLatin1 hex) of
      Just key | BC.length key == addressKeySize -> Right (AddressKey (toShort key))
      _ -> Left "the manifest has a key of the exact path that is not 12 bytes of hex"
    rising = \case
      Left why -> Left why
      Right keys
        | and (zipWith (<) keys (drop 1 keys)) -> Right keys
        | otherwise -> Left "the keys of the exact path of the manifest do not rise"
    sortedFile label = \case
      [records, keys, size]
        | Just recordsName <- parseName records,
          Just keysName <- parseName keys,
          Just bytesCount <- number size ->
            Right SortedFile {records = recordsName, keys = keysName, size = bytesCount}
      _ -> Left ("the manifest has a wrong line " <> BC.unpack label)

-- | A number from its decimal digits, and nothing else: no sign, no
-- space, and no number that its type does not hold.
number :: forall a. (Integral a, Bounded a) => ByteString -> Maybe a
number digits = do
  when (BC.null digits || BC.length digits > 20 || not (BC.all isDigit digits)) Nothing
  value <- readMaybe (BC.unpack digits) :: Maybe Integer
  when (value > toInteger (maxBound :: a)) Nothing
  when (isJust (BC.stripPrefix "0" digits) && BC.length digits > 1) Nothing
  pure (fromInteger value)
