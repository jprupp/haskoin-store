-- |
-- Module      : Haskoin.Store.Database.BlockIndex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block files of the store ("Haskoin.Store.BlockFiles") and the
-- database that says where everything in them is: opening the files with
-- what the database holds of them, the writes that go into the batch of a
-- block, and the read of a raw block.
--
-- = What the database keeps
--
-- * for each block written, the places of its block record and of its
--   undo record, keys t'BlockFileKey' with values t'BlockFileVal', in the column family
--   of the blocks, beside its t'Haskoin.Store.Data.BlockData';
-- * for each pair of files, its sizes and the heights and times of its
--   blocks, keys t'FileInfoKey', and the number of the last file, key
--   t'LastFileKey', in the default column family.
--
-- They are written in the batch of the import of a block
-- ('Haskoin.Store.Logic.importBlock'), after the files are synced: the
-- database never names a byte that is not on the disk. On a reorganisation
-- nothing changes: the records of a reverted block stay where they are,
-- as in the nodes, and a block imported again finds them there.
--
-- A key of its own in an existing column family, and no new column family:
-- opening a database adds the column families that it lacks, and a store
-- that refuses an older database must leave it as it was.
--
-- = The mode
--
-- A store reads its blocks from files of its own or from its node's
-- (@docs\/shared-files.md@), and every place in the database and in the
-- settled files is in that folder. 'settleBlockMode' writes the mode of a
-- new database, and refuses a start that would read another folder.
module Haskoin.Store.Database.BlockIndex
  ( settleBlockMode,
    ModeChanged (..),
    openStoreBlockFiles,
    readCommitted,
    getBlockFileVal,
    getRawBlock,
    blockFileOps,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (forM, mfilter, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IORef (readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Serialize (decode)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Database.RocksDB (BatchOp, DB)
import Database.RocksDB.Query
  ( deleteOpCF,
    insertOp,
    insertOpCF,
    matchingAsListCF,
    retrieve,
    retrieveCF,
    writeBatch,
  )
import Data.Word (Word32)
import Haskoin (BlockHash, headerHash)
import Haskoin.Store.BlockFiles
import Haskoin.Store.Database.Reader (DatabaseReader (..), blockCF)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockMode (..),
    BlockModeKey (..),
    FileInfoKey (..),
    LastFileKey (..),
  )
import Haskoin.Store.NodeFiles (Place (..))

-- | A start that would read the blocks from another folder than the one
-- that the database names places in: the mode recorded, and the mode of
-- this start. Nothing was changed.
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
        "The places, and those of the settled files, are of the first folder, so the store does not start.",
        "Nothing was changed."
      ]
        <> advice m.recorded m.wanted
    where
      place = \case
        OwnFilesMode -> "in block files of the store's own (--blocks-dir)"
        SharedFilesMode blocks _ -> "in the node's block files in " <> blocks
      advice OwnFilesMode (SharedFilesMode _ _) =
        [ "To go on with the store's own files, start it with --own-blocks;",
          "to share the node's files, bootstrap a new database from them."
        ]
      advice (SharedFilesMode blocks _) OwnFilesMode =
        [ "Let the store read " <> blocks <> " again, or name it with --node-blocks;",
          "to keep files of the store's own, bootstrap a new database (from the node's REST interface)."
        ]
      advice (SharedFilesMode blocks _) (SharedFilesMode _ _) =
        [ "Name " <> blocks <> " with --node-blocks, if it is still the node's;",
          "a folder that moved or was made again needs a new bootstrap: its places are not checked one by one."
        ]
      advice _ _ = []

-- | Write the mode of a database that has none, or check the one that it
-- has: a start that would read the blocks from another folder throws
-- t'ModeChanged', and changes nothing. The function given is told of a
-- mode written. The version of the database must have been checked first
-- ('Haskoin.Store.Database.Version.checkVersion'). Paths are compared
-- as given: the caller makes them absolute.
settleBlockMode :: (Text -> IO ()) -> DatabaseReader -> BlockMode -> IO ()
settleBlockMode report r wanted =
  retrieve r.db BlockModeKey >>= \case
    Nothing -> do
      report $ case wanted of
        OwnFilesMode -> "The database keeps its blocks in block files of the store's own"
        SharedFilesMode blocks _ -> "The database reads its blocks in the node's block files in " <> cs blocks
      writeBatch r.db [insertOp BlockModeKey wanted]
    Just recorded
      | recorded == wanted -> return ()
      | otherwise -> throwIO ModeChanged {recorded, wanted}

-- | What the database holds of the block files: 'Nothing' for a database
-- that has none yet.
readCommitted :: DatabaseReader -> IO (Maybe Committed)
readCommitted r =
  retrieve r.db LastFileKey >>= \case
    Nothing -> return Nothing
    Just lastFile -> do
      infos <- forM [0 .. lastFile] $ \n -> fmap ((,) (fromIntegral n)) <$> retrieve r.db (FileInfoKey n)
      return (Just Committed {lastFile = fromIntegral lastFile, infos = IntMap.fromList (catMaybes infos)})

-- | Open the block files with what the database holds of them, repair what
-- a crash left (see "Haskoin.Store.BlockFiles"), and give the reader with
-- them. A file found shorter than the database says has the entries that
-- point past its new end dropped, in one batch, with its new size: those
-- blocks are then served from the database, as before the files. Throws
-- an 'OpenError' if the folder cannot be the store's. The function given
-- is told of each repair.
--
-- The version of the database must have been checked first
-- ('Haskoin.Store.Database.Version.checkVersion').
openStoreBlockFiles :: (Text -> IO ()) -> BlockFilesConfig -> DatabaseReader -> IO DatabaseReader
openStoreBlockFiles report cfg r = do
  committed <- readCommitted r
  (bf, repairs) <- openBlockFiles cfg committed >>= either throwIO return
  mapM_ (report . describe) repairs
  let shortened = [(kind, n, size) | Shortened kind n size <- repairs]
  unless (null shortened) $ do
    entries <- matchingAsListCF r.db (blockCF r.db) BlockFileKeyS
    let infos = maybe IntMap.empty (.infos) committed
        past (kind, n, size) p = p.file == n && end kind p > size
        end BlockKind p = p.offset + p.size
        end UndoKind p = p.offset + p.size + 32
        fixes (BlockFileKey h, v)
          | any (\s@(k, _, _) -> k == BlockKind && past s v.block) shortened = [Left h]
          | Just u <- v.undo, any (\s@(k, _, _) -> k == UndoKind && past s u) shortened =
              [Right (h, v {undo = Nothing})]
          | otherwise = []
        fixes (BlockFileKeyS, _) = []
        found = concatMap fixes entries
        sized =
          Map.toList . Map.fromListWith (\new old -> new . old) $
            [ (n, if kind == BlockKind then withSize s else withUndoSize s)
            | (kind, n, s) <- shortened
            ]
        infoOps =
          [ insertOp (FileInfoKey (fromIntegral n)) (f (IntMap.findWithDefault emptyFileInfo n infos))
          | (n, f) <- sized
          ]
    report $
      "Block files: "
        <> cs (show (length [() | Left _ <- found]))
        <> " blocks and "
        <> cs (show (length [() | Right _ <- found]))
        <> " undo records lost; those blocks are served from the database"
    writeBatch r.db $
      infoOps
        <> [deleteOpCF (blockCF r.db) (BlockFileKey h) | Left h <- found]
        <> [insertOpCF (blockCF r.db) (BlockFileKey h) v | Right (h, v) <- found]
  return r {blockFiles = Just (OwnBlocks bf)}
  where
    describe = \case
      Truncated kind n from to ->
        "Block files: cut " <> name kind n <> " from " <> num from <> " to " <> num to <> " bytes"
      Removed kind n -> "Block files: removed " <> name kind n <> ", which the database does not know"
      Shortened kind n size ->
        "Block files: " <> name kind n <> " was shorter than the database says; cut at " <> num size <> " bytes"
    name kind n = cs (fileName kind n)
    num :: Int -> Text
    num = cs . show

-- | Where the records of a block are, if the store wrote them.
getBlockFileVal :: DatabaseReader -> BlockHash -> IO (Maybe BlockFileVal)
getBlockFileVal r h = retrieveCF r.db (blockCF r.db) (BlockFileKey h)

-- | A block as the bytes of the network, read from the block files with
-- one read: 'Nothing' if the reader has no block files, or they do not
-- hold the block.
--
-- = Never other bytes
--
-- The bytes leave only if their header hashes to the block asked for. A
-- store that shares its node's files records places that the node may
-- write other blocks over after a crash (@docs\/shared-files.md@): the
-- blocks of the tip layer until the follower checks them, and for ever
-- the blocks that it took back, which no check looks at. Bytes that are
-- not the block make the store ask where the block is now ('relocate'),
-- which starts the check of the tip layer at once, and read it there; a
-- block that the files no longer hold is 'Nothing', as for a store without
-- files. The check costs a double SHA-256 of 80 bytes a read, and is made
-- for every place, durable or not, since the reader does not know which
-- are: a few hundred nanoseconds beside the read of the block.
getRawBlock :: DatabaseReader -> BlockHash -> IO (Maybe ByteString)
getRawBlock r h = case r.blockFiles of
  Nothing -> return Nothing
  Just bf -> do
    let readAt v = mfilter (holdsBlock h) <$> readBlockBytes (storeReader bf) v.block
    getBlockFileVal r h >>= \case
      Nothing -> return Nothing
      Just v ->
        readAt v >>= \case
          Just bytes -> return (Just bytes)
          Nothing -> readIORef r.relocate >>= ($ h) >>= maybe (return Nothing) readAt

-- | Whether bytes start with the header of a block: its hash. The rest of
-- the block is not hashed: a place holds one record, and a record that
-- starts with the header of a block is that block's, unless the disk lies.
holdsBlock :: BlockHash -> ByteString -> Bool
holdsBlock h bytes = B.length bytes >= 80 && (headerHash <$> decode (B.take 80 bytes)) == Right h

-- | The writes of the batch of a block whose records were written: where
-- they are, the new records of the files, and the last file.
blockFileOps :: DB -> BlockHash -> BlockFileVal -> [Written] -> [BatchOp]
blockFileOps db h v written =
  insertOpCF (blockCF db) (BlockFileKey h) v
    : [insertOp (FileInfoKey (fromIntegral n)) i | (n, i) <- Map.toList infos]
      <> [insertOp LastFileKey (fromIntegral (maximum (map (.lastFile) written)) :: Word32) | not (null written)]
  where
    -- the later record of a file is the one after every write
    infos = Map.fromList (concatMap (.changed) written)
