-- |
-- Module      : Haskoin.Store.Database.BlockIndex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where the folder says each block is in the block files of the node that
-- the store follows ("Haskoin.Store.BlockFiles"), the read of a raw block,
-- and the two tags of the node's files: the folder they are in and the
-- first block file not left for good.
--
-- = Places
--
-- The record of each block of the main chain holds the places of its
-- block record and of its undo record in the node's files
-- (the type t'Haskoin.Store.Database.Records.BlockRecord'). When the node wrote a
-- block somewhere else after a crash (@docs\/shared-files.md@), the store
-- finds it there. The folder's own record stays as it was, and the new
-- places are kept beside it:
--
-- * The check of the chain keeps them in a tag of the folder ('noteMended',
--   'noteChecked'), so that a restart has them: the next start walks no
--   file left for good, and trusts the places in those.
-- * A read, which asks @relocate@ of t'DatabaseReader', keeps them in
--   memory only ('noteMoved'), and wakes the check, which mends them.
--
-- A block that this process took back keeps its places in memory too, so
-- that its bytes are still served.
--
-- = Tags
--
-- The folder of the node and the first block file not left for good are
-- tags of the folder ('blockModeTag', 'leftForGoodTag'), carried by every
-- step of a block once set ('setTag'), in the bootstrap's formats: the mode
-- as the hex of its bytes, the file as a decimal number. One set and not
-- yet carried by a step is read as the folder's.
module Haskoin.Store.Database.BlockIndex
  ( -- * Places
    getBlockFileVal,
    placesOf,
    MainPlaces (..),
    mainPlaces,
    firstToCheck,
    settledPlaces,
    getRawBlock,
    holdsBlock,
    noteMoved,
    noteMended,
    noteChecked,
    movesKept,

    -- * The folder of the node's files
    ModeChanged (..),
    settleBlockMode,

    -- * Files left for good
    getLeftForGood,
    setLeftForGood,
    raiseLeftForGood,

    -- * The folder of a reader
    readerFolder,
    databaseName,
  )
where

import Control.Applicative ((<|>))
import Control.Exception (Exception (..), throwIO)
import Control.Monad (mfilter, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Bytewise (decode, encode)
import Data.Char (isHexDigit)
import Data.Functor ((<&>))
import Data.IORef (readIORef)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHash, BlockHeight, headerHash)
import Haskoin.Store.BlockFiles (readBlockBytes)
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Chain (Chain (..), ChainView (..), LeftBlock (..), leftBlock, recordAt)
import Haskoin.Store.Database.Folder
  ( Folder (..),
    Held (..),
    mendNoted,
    mendPlaces,
    mendedOver,
    movePlaces,
    movedNow,
    movedPlaces,
    ownTag,
    setTag,
    unsettledMoves,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..), Source (..), withChain)
import Haskoin.Store.Database.Records (BlockRecord (..))
import Haskoin.Store.Database.Schema (blockModeTag, leftForGoodTag)
import Haskoin.Store.Database.Types (BlockFileVal (..), BlockMode (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Util (encodeHex)
import Numeric (readHex)
import Sediment (StepId (..))
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | The folder that a reader reads.
readerFolder :: DatabaseReader n -> Folder
readerFolder r = case r.db of
  Live folder -> folder
  Fixed held -> held.folder

-- | A name of the folder of a reader, which no other has: made of its seed,
-- which it does not tell.
databaseName :: DatabaseReader n -> Text
databaseName r = encodeHex ((readerFolder r).keyed "the name of the database")

-- | Where the node's files hold a block of the main chain, or one that
-- this process took back: where it was found last if it moved
-- ('noteMoved', 'noteMended'), else where the folder recorded it. 'Nothing' for any
-- other block.
getBlockFileVal :: DatabaseReader n -> BlockHash -> IO (Maybe BlockFileVal)
getBlockFileVal r h =
  movedPlaces (readerFolder r) h >>= \case
    Just v -> return (Just v)
    Nothing -> withChain r $ \c -> return (recordedPlaces c h)

-- | 'getBlockFileVal' of a block whose record the caller has: no view is
-- taken, so the places are never missing because the newest view has no
-- such block any more.
placesOf :: DatabaseReader n -> BlockRecord -> IO BlockFileVal
placesOf r b = fromMaybe (placesIn b) <$> movedPlaces (readerFolder r) b.hash

-- | The places of the blocks of the main chain, as one view has them. They
-- are in memory: a look at one costs no view and no read of the folder.
data MainPlaces = MainPlaces
  { -- | the newest block, and its height
    newest :: !BlockHash,
    height :: !BlockHeight,
    -- | the block at a height and its places ('getBlockFileVal')
    placesAt :: BlockHeight -> Maybe (BlockHash, BlockFileVal),
    -- | the number of the node's file that holds the block at a height, at
    -- less cost than its places
    fileAt :: BlockHeight -> Maybe Int
  }

-- | The places of the blocks of the main chain now, or 'Nothing' for a
-- folder with no block.
mainPlaces :: DatabaseReader n -> IO (Maybe MainPlaces)
mainPlaces r = do
  blocks <- withChain r (return . (.blocks))
  moved <- movedNow (readerFolder r)
  let placesAt h = Blocks.at blocks h <&> \b -> (b.hash, fromMaybe (placesIn b) (moved >>= ($ b.hash)))
  return $
    Blocks.newest blocks <&> \b ->
      MainPlaces
        { newest = b.hash,
          height = fromIntegral (Blocks.size blocks - 1),
          placesAt,
          fileAt = case moved of
            Nothing -> Blocks.fileAt blocks
            Just _ -> fmap (\(_, places) -> places.block.file) . placesAt
        }

-- | The lowest height whose places the check of the chain looks at, given
-- the first file that is not left for good: down from the tip, until the
-- places of a whole download window of blocks are below that file. A node
-- writes the blocks of its window in the order they come, not of their
-- heights (@BLOCK_DOWNLOAD_WINDOW@, 1024 in both nodes), so a block lower
-- than one in a file left for good may still be in a later file, but not a
-- window lower. It looks at one number of each block, in memory.
firstToCheck :: MainPlaces -> Int -> BlockHeight
firstToCheck chain low = go 0 chain.height
  where
    go :: Int -> BlockHeight -> BlockHeight
    go below height
      | below >= 1024 || height == 0 = height
      | maybe False (< low) (chain.fileAt height) = go (below + 1) (height - 1)
      | otherwise = go 0 (height - 1)

-- | The newest block that the files of the folder hold, with its height,
-- if they also hold the place now of every block up to it: 'Nothing' while
-- one that moved waits for the next fold, or if they hold no block. A
-- block above it is put back at the next start with the place that it has
-- now ("Haskoin.Store.Database.Layer"), or is imported again.
settledPlaces :: DatabaseReader n -> IO (Maybe (BlockHeight, BlockHash))
settledPlaces r =
  unsettledMoves (readerFolder r) >>= \case
    Nothing -> return Nothing
    Just (step, unsettled) -> do
      blocks <- withChain r (return . (.blocks))
      hash <- either (throwIO . userError . ("The hash of the step of the files does not decode: " <>)) return (decode step.hash)
      let waits h = maybe False (<= step.height) (Blocks.heightOf blocks h)
      return (if any waits unsettled then Nothing else Just (step.height, hash))

-- | The places in the record of a block.
placesIn :: BlockRecord -> BlockFileVal
placesIn b = BlockFileVal {block = b.block, undo = b.undo}

-- | The places that the folder recorded for a block, kept with one taken
-- back.
recordedPlaces :: Chain n -> BlockHash -> Maybe BlockFileVal
recordedPlaces c h = ofMain <|> ((.places) <$> leftBlock c h)
  where
    ofMain = placesIn <$> (recordAt c =<< Blocks.heightOf c.blocks h)

-- | Note where a read found a block in the node's files: kept in memory
-- only. That is enough. The files left for good do not rise after a start
-- of the node until a check of the chain has passed, and the check mends
-- every place that it finds different ('noteMended', 'noteChecked').
noteMoved :: DatabaseReader n -> BlockHash -> BlockFileVal -> IO ()
noteMoved r = movePlaces (readerFolder r)

-- | Note where the check of the chain found a block that moved: kept in
-- the folder, from the next step on.
noteMended :: DatabaseReader n -> BlockHash -> BlockFileVal -> IO ()
noteMended r = mendPlaces (readerFolder r)

-- | Tell that the check of the chain found a block at these places, those
-- of 'getBlockFileVal': if only a read had noted them, they are mended.
noteChecked :: DatabaseReader n -> BlockHash -> BlockFileVal -> IO ()
noteChecked r = mendNoted (readerFolder r)

-- | The bytes of a block ('getBlockFileVal') in the node's block files, read
-- at its places, or where the node's files hold it now if those bytes are
-- not the block. 'Nothing' if the reader has no block files, or the
-- block has no places or is no longer in the files.
getRawBlock :: DatabaseReader n -> BlockHash -> IO (Maybe ByteString)
getRawBlock r h = case r.blockFiles of
  Nothing -> return Nothing
  Just bf -> do
    let readAt v = mfilter (holdsBlock h) <$> readBlockBytes bf v.block
    getBlockFileVal r h >>= \case
      Nothing -> return Nothing
      Just v ->
        readAt v >>= \case
          Just bytes -> return (Just bytes)
          Nothing ->
            readIORef r.relocate >>= ($ h) >>= \case
              Nothing -> return Nothing
              Just moved -> do
                found <- readAt moved
                mapM_ (const (noteMoved r h moved)) found
                return found

-- | Whether bytes start with the header of a block.
holdsBlock :: BlockHash -> ByteString -> Bool
holdsBlock h bytes = B.length bytes >= 80 && (headerHash <$> decode (B.take 80 bytes)) == Right h

-- | Where the folder reads the node's files is not where this start would
-- read them: the places in it are of other files.
data ModeChanged = ModeChanged
  { recorded :: !BlockMode,
    wanted :: !BlockMode
  }
  deriving (Eq, Show)

instance Exception ModeChanged where
  displayException m =
    unwords $
      [ "The database names the places of its blocks",
        place m.recorded <> ",",
        "and this start would read them",
        place m.wanted <> ".",
        "The places are of the first folder, so the store does not start.",
        "Nothing was changed."
      ]
        <> advice m.recorded
    where
      place (SharedFilesMode blocks _) = "in the node's block files in " <> blocks
      advice (SharedFilesMode blocks _) =
        [ "Name " <> blocks <> " with --node-blocks, if it is still the node's;",
          "a folder that moved or was made again needs a new bootstrap: its places are not checked one by one."
        ]

-- | Settle where the folder reads the node's files: set the tag on a
-- folder that has none, which the function given is told
-- of; do nothing if it is the one wanted; throw t'ModeChanged' if it is
-- another. A tag that does not decode is thrown as an error: the folder
-- wrote it.
settleBlockMode :: (Text -> IO ()) -> DatabaseReader n -> BlockMode -> IO ()
settleBlockMode report r wanted = do
  own <- ownTag folder blockModeTag
  tagged <- withChain r $ \c -> return (c.view.tag blockModeTag)
  case maybe tagged Just own of
    Nothing -> do
      report $ case wanted of
        SharedFilesMode blocks _ -> "The database reads its blocks in the node's block files in " <> T.pack blocks
      setTag folder blockModeTag (hexOf (encode wanted))
    Just text -> case decode =<< unhex text of
      Left e -> throwIO (userError ("The tag of the block mode does not decode: " <> e))
      Right recorded
        | recorded == wanted -> return ()
        | otherwise -> throwIO ModeChanged {recorded, wanted}
  where
    folder = readerFolder r

-- | The first block file of the node that may not be left for good, if
-- the store ever set it: in this process, or in the tag of the folder.
getLeftForGood :: DatabaseReader n -> IO (Maybe Int)
getLeftForGood r = do
  own <- ownTag (readerFolder r) leftForGoodTag
  tagged <- withChain r $ \c -> return (c.view.tag leftForGoodTag)
  case maybe tagged Just own of
    Nothing -> return Nothing
    Just text -> case readMaybe (B8.unpack text) of
      Just n | n >= 0 -> return (Just n)
      _ -> throwIO (userError ("The tag of the files left for good is not a number: " <> show text))

-- | Set the first block file of the node that may not be left for good:
-- a tag of every step from now on.
setLeftForGood :: DatabaseReader n -> Int -> IO ()
setLeftForGood r n = setTag (readerFolder r) leftForGoodTag (B8.pack (show n))

-- | Whether the folder had room for every block that the check mended.
movesKept :: DatabaseReader n -> IO Bool
movesKept r = not <$> mendedOver (readerFolder r)

-- | Raise the first block file that may not be left for good to the one
-- given, that of the watch, after a check of the chain. It stays as it is
-- while a mended block found no room in the folder ('movesKept').
raiseLeftForGood :: DatabaseReader n -> Int -> IO ()
raiseLeftForGood r now = do
  recorded <- getLeftForGood r
  kept <- movesKept r
  when (kept && maybe True (< now) recorded) (setLeftForGood r now)

-- | Bytes as hex, two lower-case digits a byte: how the tag of the block
-- mode holds its bytes, as the bootstrap writes it.
hexOf :: ByteString -> ByteString
hexOf = B8.pack . concatMap (printf "%02x") . B.unpack

-- | The bytes of 'hexOf'.
unhex :: ByteString -> Either String ByteString
unhex text
  | odd (B.length text) = Left "hex of an odd length"
  | otherwise = B.pack <$> mapM byte (pairs (B8.unpack text))
  where
    pairs (a : b : rest) = [a, b] : pairs rest
    pairs _ = []
    byte ds = case readHex ds of
      [(w, "")] | all isHexDigit ds -> Right w
      _ -> Left ("not hex: " <> ds)
