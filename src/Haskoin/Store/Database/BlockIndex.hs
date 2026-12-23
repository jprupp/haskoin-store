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
-- finds it there, with @relocate@ of t'DatabaseReader', and keeps the new places in
-- memory only ('movePlaces'): the folder's own record stays as it was. A
-- block that this process took back keeps its places in memory too, so that
-- its bytes are still served.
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
    getRawBlock,
    holdsBlock,
    noteMoved,

    -- * The folder of the node's files
    ModeChanged (..),
    settleBlockMode,

    -- * Files left for good
    getLeftForGood,
    setLeftForGood,

    -- * The folder of a reader
    readerFolder,
  )
where

import Control.Applicative ((<|>))
import Control.Exception (Exception (..), throwIO)
import Control.Monad (mfilter)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Bytewise (decode, encode)
import Data.Char (isHexDigit)
import Data.IORef (readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHash, headerHash)
import Haskoin.Store.BlockFiles (readBlockBytes)
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Chain (Chain (..), ChainView (..), LeftBlock (..), leftBlock, recordAt)
import Haskoin.Store.Database.Folder (Folder, Held (..), movePlaces, movedPlaces, ownTag, setTag)
import Haskoin.Store.Database.Reader (DatabaseReader (..), Source (..), withChain)
import Haskoin.Store.Database.Records (BlockRecord (..))
import Haskoin.Store.Database.Schema (blockModeTag, leftForGoodTag)
import Haskoin.Store.Database.Types (BlockFileVal (..), BlockMode (..))
import Numeric (readHex)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | The folder that a reader reads.
readerFolder :: DatabaseReader n -> Folder
readerFolder r = case r.db of
  Live folder -> folder
  Fixed held -> held.folder

-- | Where the node's files hold a block of the main chain, or one that
-- this process took back: where the process found it last if it moved
-- ('noteMoved'), else where the folder recorded it. 'Nothing' for any
-- other block.
getBlockFileVal :: DatabaseReader n -> BlockHash -> IO (Maybe BlockFileVal)
getBlockFileVal r h =
  movedPlaces (readerFolder r) h >>= \case
    Just v -> return (Just v)
    Nothing -> withChain r $ \c -> return (recordedPlaces c h)

-- | The places that the folder recorded for a block, kept with one taken
-- back.
recordedPlaces :: Chain n -> BlockHash -> Maybe BlockFileVal
recordedPlaces c h = ofMain <|> ((.places) <$> leftBlock c h)
  where
    ofMain = do
      b <- recordAt c =<< Blocks.heightOf c.blocks h
      if b.hash == h then Just BlockFileVal {block = b.block, undo = b.undo} else Nothing

-- | Note where the node's files hold a block now, after the store found it
-- there: kept in memory only, for the life of the process.
noteMoved :: DatabaseReader n -> BlockHash -> BlockFileVal -> IO ()
noteMoved r = movePlaces (readerFolder r)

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
