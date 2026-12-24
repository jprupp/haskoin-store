-- |
-- Module      : Haskoin.Store.Database.Layer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The files of the recent layer: one for each of the newest blocks, so that
-- a store that starts has them without an import.
--
-- = The problem
--
-- The newest blocks of the chain, 100 to 116, are in memory and in no file
-- of a table ("Haskoin.Store.Database.Folder"). A store that starts without
-- them reads each again from the node's files, finds the outputs that it
-- spends, and imports it, before it is ready.
--
-- = The files
--
-- The folder @newest@ of the database has a file for each height of the
-- layer, named by it, with the step of the block there: what the block
-- adds to its parent's chain, and the id of the parent. A push writes the
-- file of its block. A rollback removes those of the blocks taken back,
-- and a fold those of its blocks, which the tables then hold. The manifest
-- stays the only commit: a step is put back at a start only on its own
-- parent, from the step of the manifest up, so a file that is missing or
-- of before a fold is a reason to import more, never a wrong chain. A copy
-- of the database made while the store runs is as good.
--
-- The files are not synced: the system has them once written, so they
-- outlive a crash of the store. A power loss may cut one short, which its
-- checksum tells, and the blocks from there are imported.
--
-- = The places of the blocks
--
-- A step carries the tags of its push, with the mended places. A store
-- that crashed has lost what was mended after its last push, as it has when
-- the layer is lost, and for the same reason that is no harm: that the
-- places were checked is written only once the manifest holds every mended
-- place ("Haskoin.Store.Node.Checked"), and every step above that of the
-- manifest was then pushed after the mending.
module Haskoin.Store.Database.Layer
  ( stepFile,
    makeStepFolder,
    writeStep,
    readStep,
    removeSteps,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM_, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Serial (..), decode, encode, getBytes, getLE)
import Data.Coerce (coerce)
import Data.Word (Word32, Word64)
import Haskoin.Store.Database.Schema (Name, storeVersion)
import Sediment (Step (..), StepId (..))
import Sediment.Checksum (Checksum (..), checksumBytes)
import System.Directory (createDirectoryIfMissing, doesFileExist, listDirectory, removeFile)
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), withBinaryFile)
import Text.Read (readMaybe)

stepFolder :: FilePath -> FilePath
stepFolder dir = dir </> "newest"

-- | The file of the step at a height, in the directory of a database.
stepFile :: FilePath -> Word32 -> FilePath
stepFile dir height = stepFolder dir </> show height

-- | Make the folder of the files, if it is not there.
makeStepFolder :: FilePath -> IO ()
makeStepFolder = createDirectoryIfMissing False . stepFolder

-- | Write the file of a step, given a name that only its database has and
-- the id of the step's parent.
writeStep :: FilePath -> ByteString -> Maybe StepId -> Step -> IO ()
writeStep dir name parent step =
  withBinaryFile (stepFile dir step.id.height) WriteMode $ \h -> do
    B.hPut h (encode (headOf name (checksumBytes bytes)))
    B.hPut h bytes
  where
    bytes = encodeStep parent step

-- | The step of the file at a height, with the id of its parent: 'Nothing'
-- if there is no file, or if it is of another database or version of the
-- store. One that is cut short or changed is thrown as an error.
readStep :: FilePath -> ByteString -> Word32 -> IO (Maybe (Maybe StepId, Step))
readStep dir name height =
  doesFileExist file >>= \case
    False -> return Nothing
    True -> do
      (start, bytes) <- B.splitAt headSize <$> B.readFile file
      found@(_, _, sum', _) <- orBroken (decode start)
      if found /= headOf name (Checksum sum')
        then return Nothing
        else do
          when (checksumBytes bytes /= Checksum sum') $ broken "it is cut short or damaged"
          Just <$> orBroken (decodeStep bytes)
  where
    file = stepFile dir height
    headSize = B.length (encode (headOf name (Checksum 0)))
    broken :: String -> IO a
    broken why = throwIO (userError (file <> ": " <> why))
    orBroken :: Either String a -> IO a
    orBroken = either broken return

-- | Remove the files of the steps at these heights.
removeSteps :: FilePath -> (Word32 -> Bool) -> IO ()
removeSteps dir these = do
  names <- listDirectory (stepFolder dir)
  forM_ [h | Just h <- map readMaybe names, these h] (removeFile . stepFile dir)

-- | What a file starts with: its format, the version of the database, the
-- checksum of the rest, and the name of the database.
headOf :: ByteString -> Checksum -> (Word32, Word32, Word64, ByteString)
headOf name (Checksum found) = (1, storeVersion, found, name)

-- | A step with the id of its parent, as the file has it.
type Written =
  ( (Maybe (Word32, ByteString), (Word32, ByteString)),
    ([(Name, ByteString)], [(Name, Word64)], [(Name, [(Word64, Slice)])], [(Name, Word64)]),
    ([(Name, [(Slice, Slice)])], [(Name, [(Slice, Slice)])], [(ByteString, ByteString)])
  )

-- | Bytes that are read as a part of the bytes read, with no copy: those
-- of the records, which the layer copies to tables of its own. The others
-- stay in the layer as they are read, and would keep all the bytes of
-- their step.
newtype Slice = Slice ByteString

instance Serial Slice where
  put (Slice bytes) = put bytes
  get = Slice <$> (getLE >>= getBytes)
  byteSize (Slice bytes) = byteSize bytes

encodeStep :: Maybe StepId -> Step -> ByteString
encodeStep parent step =
  encode @Written
    ( (idOf <$> parent, idOf step.id),
      (step.appended, step.grown, coerce step.fills, step.bounds),
      (coerce step.entries, coerce step.records, step.tags)
    )
  where
    idOf stepId = (stepId.height, stepId.hash)

-- | A step that 'encodeStep' wrote, with the id of its parent.
decodeStep :: ByteString -> Either String (Maybe StepId, Step)
decodeStep bytes = do
  ((parent, stepId), (appended, grown, fills, bounds), (entries, records, tags)) <- decode @Written bytes
  return
    ( uncurry StepId <$> parent,
      Step
        { id = uncurry StepId stepId,
          appended,
          grown,
          fills = coerce fills,
          bounds,
          entries = coerce entries,
          records = coerce records,
          tags
        }
    )
