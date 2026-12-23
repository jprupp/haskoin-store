-- |
-- Module      : Haskoin.Store.Database.Layer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The recent layer of the store's folder, kept from an orderly stop to the
-- next start.
--
-- = The problem
--
-- The newest blocks of the chain, 100 to 116, are in memory only
-- ("Haskoin.Store.Database.Folder"). A store that starts reads each of them
-- again from the node's files, finds the outputs that it spends, and
-- imports it, before it is ready.
--
-- = The file
--
-- 'keepingLayer' writes the steps of these blocks to the file @layer@ of
-- the folder when the store stops as it was asked to, and puts them back
-- when it starts. No import writes anything, and the manifest stays the
-- only commit. A store that crashed left no file, and one that ended with
-- an error writes none, as what is in memory may be what was wrong: the
-- next start imports the blocks again.
--
-- What is put back is what the folder had in memory: the steps, the tags
-- that the process set, and the mended places. A step says what a block
-- adds to its parent's chain, so it is put back only on that parent: a
-- fold that ended as the store stopped makes the first steps of the file
-- needless, and the others are still right.
--
-- A block whose new place only a read found (@moved@ of t'Folder') is known by
-- the old one in its step, and what the last check of the chain said of it
-- would hold for the old one: a layer with such a block is not kept, and
-- the import finds the block where it is.
--
-- The file serves one start. Its name is gone, also after a power loss,
-- before anything in it is used. Were it there after a crash, its places
-- would be those of before the last check of the chain
-- ("Haskoin.Store.Node.Checked"), which nothing would check again.
module Haskoin.Store.Database.Layer
  ( keepingLayer,
    layerFile,
  )
where

import Control.Concurrent.STM (atomically, modifyTVar', readTVar, writeTVar)
import Control.Exception (AsyncException (UserInterrupt), catch, throwIO)
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Serial (..), decode, encode, getBytes, getLE)
import Data.Coerce (coerce)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Store.Database.Folder (Folder (..))
import Haskoin.Store.Database.Mended (Mended, maxMended, mendedText, readMended)
import Haskoin.Store.Database.Schema (Name, mendedTag, storeVersion)
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Sediment (Step (..), StepId (..))
import Sediment qualified as S
import Sediment.Checksum (Checksum (..), checksumBytes)
import Sediment.Drive (removeDurably, writeDurablyWith)
import Sediment.Handle (View (..))
import Sediment.Recent (Floor (..), Recent, Taken (..))
import Sediment.Recent qualified as Recent
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO (Handle, IOMode (ReadMode), hFileSize, hTell, withBinaryFile)

-- | The file of the layer in a folder.
layerFile :: FilePath -> FilePath
layerFile dir = dir </> "layer"

-- | Run an action with an open folder, given with its directory: the layer
-- that the last orderly stop wrote is put back first, and written again
-- after an action that returns, or that ends with 'UserInterrupt'
-- ('Haskoin.Store.Startup.stopOnTerminate'). Nothing else may push a step
-- before the action or after it. A file that cannot be written or read
-- costs the next start an import of the blocks, and is logged.
keepingLayer :: Logger -> FilePath -> Folder -> IO a -> IO a
keepingLayer logger dir folder action = do
  attempt "read" (putLayerBack folder file) "Put back"
  result <- action `catch` \e -> when (e == UserInterrupt) save >> throwIO e
  result <$ save
  where
    file = layerFile dir
    save = attempt "write" (writeLayer folder file) "Kept"
    attempt :: Text -> IO Int -> Text -> IO ()
    attempt verb work past =
      tryAny work >>= \case
        Left e ->
          logAt LevelWarn logger . T.unwords $
            [ "Could not",
              verb,
              T.pack file <> ",",
              "so the newest blocks are imported again at a start:",
              T.pack (show e)
            ]
        Right count ->
          unless (count == 0) . logAt LevelInfo logger $
            T.unwords [past, T.pack (show count), "blocks that only the memory of the store has"]

-------------------------------------------------------------------------------
-- At a stop
-------------------------------------------------------------------------------

-- | Write the layer of the folder, if it holds a step and can be kept, and
-- give the count of its steps. The steps are written one at a time.
writeLayer :: Folder -> FilePath -> IO Int
writeLayer folder file = S.withView folder.sediment $ \view -> do
  (mended, moved) <- atomically ((,) <$> readTVar folder.mended <*> readTVar folder.moved)
  let ids = Recent.stepIds view.layer
      steps = stepsOf view.layer
      parents = (Recent.floorOf view.layer).step : map Just ids
      found = map encode (Map.keys moved)
  if null ids || any ((`elem` found) . (.hash)) ids
    then return 0
    else do
      writeDurablyWith file $ \h -> do
        putPiece h (encode (headOf folder, mendedText mended))
        forM_ (zip parents steps) $ \(parent, step) -> putPiece h (encodeStep parent step)
      return (length ids)

-- | The steps of a layer, oldest first, without the tag of the mended
-- places. The layer is halved, so that each record is read about as many
-- times as the count of steps has digits in base two.
stepsOf :: Recent -> [Step]
stepsOf layer = case Recent.stepIds layer of
  [] -> []
  [only] -> [stepOf only (fst (oldest 1))]
  ids ->
    let half = length ids `div` 2
        older = either (broken . show) id (Recent.rollback (ids !! (half - 1)) layer)
     in stepsOf older <> stepsOf (snd (oldest half))
  where
    oldest count = fromMaybe (broken "too few steps") (Recent.takeOldest count layer)
    broken :: String -> a
    broken why = error ("A layer does not give its own steps: " <> why)

-- | The step of a layer of one step, from what a fold of it writes.
stepOf :: StepId -> Taken -> Step
stepOf stepId taken =
  Step
    { id = stepId,
      appended = Map.toList taken.appended,
      grown = Map.toList (Map.unionWith (-) taken.to.slotCounts taken.from.slotCounts),
      fills = Map.toList taken.fills,
      bounds = Map.toList taken.to.bounds,
      entries = Map.toList taken.entries,
      records = Map.toList taken.records,
      tags = Map.toList (Map.delete mendedTag taken.tags)
    }

-------------------------------------------------------------------------------
-- At a start
-------------------------------------------------------------------------------

-- | Put the steps of the file on the folder, which has none in memory, and
-- give their count: those from the one that the folder's newest step is
-- the parent of. No file, or one of another folder or another version of
-- the store, puts none. The name of the file is removed first.
putLayerBack :: Folder -> FilePath -> IO Int
putLayerBack folder file =
  doesFileExist file >>= \case
    False -> return 0
    True -> withBinaryFile file ReadMode $ \h -> do
      removeDurably file
      size <- hFileSize h
      takePiece h size >>= mapM (orBroken . decode) >>= \case
        Just (from, places) | from == headOf folder -> do
          mended <- orBroken (readMended maxMended places)
          let go :: Int -> IO Int
              go count =
                takePiece h size >>= \case
                  Nothing -> return count
                  Just piece -> do
                    (parent, step) <- orBroken (decodeStep (mendedText mended) piece)
                    newest <- S.withView folder.sediment (return . S.viewStep)
                    if newest == parent then putBack mended step >> go (count + 1) else go count
          go 0
        _ -> return 0
  where
    putBack :: Mended -> Step -> IO ()
    putBack mended step = do
      S.push folder.sediment step >>= either (throwIO . userError . show) S.release
      atomically $ do
        modifyTVar' folder.ownTags (Map.union (Map.delete mendedTag (Map.fromList step.tags)))
        writeTVar folder.mended mended

-------------------------------------------------------------------------------
-- The bytes of the file
-------------------------------------------------------------------------------

-- | What the file starts with, before the mended places: its format, the
-- version of the database, and a name that only this folder makes, of its
-- seed.
headOf :: Folder -> (Word32, Word32, ByteString)
headOf folder = (1, storeVersion, folder.keyed "the layer of the database")

-- | Write bytes with their count and their checksum before them.
putPiece :: Handle -> ByteString -> IO ()
putPiece h bytes = do
  let Checksum found = checksumBytes bytes
  B.hPut h (encode (B.length bytes, found))
  B.hPut h bytes

-- | The next bytes that 'putPiece' wrote to a file of this size: 'Nothing'
-- at its end.
takePiece :: Handle -> Integer -> IO (Maybe ByteString)
takePiece h size = do
  before <- B.hGet h 16
  if B.null before
    then return Nothing
    else do
      (count, found) <- orBroken (decode before)
      at <- hTell h
      when (count < 0 || fromIntegral count > size - at) $ throwIO (userError "it is cut short")
      bytes <- B.hGet h count
      when (checksumBytes bytes /= Checksum found) $ throwIO (userError "it is damaged")
      return (Just bytes)

orBroken :: Either String a -> IO a
orBroken = either (throwIO . userError) return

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

-- | A step that 'encodeStep' wrote, with the id of its parent, and with
-- the tag of the mended places given.
decodeStep :: ByteString -> ByteString -> Either String (Maybe StepId, Step)
decodeStep mended bytes = do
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
          tags = (mendedTag, mended) : tags
        }
    )
