-- |
-- Module      : Haskoin.Store.Database.BlockIndex
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where the database says each block is in the block files of the node
-- that the store follows ("Haskoin.Store.BlockFiles"): the folder they
-- are in, the places of a block, and the read of a raw block.
--
-- = What the database keeps
--
-- For each block imported, the places of its block record and of its
-- undo record in the node's files, keys t'BlockFileKey' with values
-- t'BlockFileVal', in the column family of the blocks, beside its
-- t'Haskoin.Store.Data.BlockData', and where each of its transactions
-- starts in them, keys t'TxPlacesKey' with values t'TxPlaces'
-- ("Haskoin.Store.Database.Bodies"). They are written in the batch of the
-- import of the block ('Haskoin.Store.Logic.importBlockAt'), as the watch
-- of the node's files found them. On a reorganisation nothing changes:
-- the records of a reverted block stay where they are, as in the nodes,
-- and a block imported again finds them there.
--
-- = The folder
--
-- Every place in the database is in one folder
-- of the node (@docs\/shared-files.md@). 'settleBlockMode' writes it in a
-- new database, and refuses a start that would read another folder.
module Haskoin.Store.Database.BlockIndex
  ( settleBlockMode,
    ModeChanged (..),
    getBlockFileVal,
    getTxPlaces,
    getRawBlock,
    holdsBlock,
    blockFileOps,
    txPlacesOps,
    getLeftForGood,
    leftForGoodOps,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (mfilter)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (BigEndian (..), decode)
import Data.IORef (readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Database.RocksDB (BatchOp, DB)
import Database.RocksDB.Query
  ( insertOp,
    insertOpCF,
    retrieve,
    retrieveCF,
    writeBatch,
  )
import Haskoin (BlockHash, headerHash)
import Haskoin.Store.BlockFiles (readBlockBytes)
import Haskoin.Store.Database.Reader (DatabaseReader (..), blockCF)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockMode (..),
    BlockModeKey (..),
    LeftForGoodKey (..),
    TxPlaces,
    TxPlacesKey (..),
  )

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
        "The places are of the first folder, so the store does not start.",
        "Nothing was changed."
      ]
        <> advice m.recorded m.wanted
    where
      place (SharedFilesMode blocks _) = "in the node's block files in " <> blocks
      advice (SharedFilesMode blocks _) _ =
        [ "Name " <> blocks <> " with --node-blocks, if it is still the node's;",
          "a folder that moved or was made again needs a new bootstrap: its places are not checked one by one."
        ]

-- | Write the mode of a database that has none, or check the one that it
-- has: a start that would read the blocks from another folder throws
-- t'ModeChanged', and changes nothing. The function given is told of a
-- mode written. The version of the database must have been checked first
-- ('Haskoin.Store.Database.Version.checkVersion'). Paths are compared
-- as given: the caller makes them absolute.
settleBlockMode :: (Text -> IO ()) -> DatabaseReader n -> BlockMode -> IO ()
settleBlockMode report r wanted =
  retrieve r.db BlockModeKey >>= \case
    Nothing -> do
      report $ case wanted of
        SharedFilesMode blocks _ -> "The database reads its blocks in the node's block files in " <> T.pack blocks
      writeBatch r.db [insertOp BlockModeKey wanted]
    Just recorded
      | recorded == wanted -> return ()
      | otherwise -> throwIO ModeChanged {recorded, wanted}

-- | The first block file of the node that may not be left for good, under
-- the key t'LeftForGoodKey', if it was written.
getLeftForGood :: DatabaseReader n -> IO (Maybe Int)
getLeftForGood r = fmap (\(BigEndian n) -> fromIntegral (n :: Word32)) <$> retrieve r.db LeftForGoodKey

-- | The write of the first block file that may not be left for good.
leftForGoodOps :: Int -> BatchOp
leftForGoodOps n = insertOp LeftForGoodKey (BigEndian (fromIntegral n :: Word32))

-- | Where the records of a block are in the node's files, if the import
-- recorded them.
getBlockFileVal :: DatabaseReader n -> BlockHash -> IO (Maybe BlockFileVal)
getBlockFileVal r h = retrieveCF r.db (blockCF r.db) (BlockFileKey h)

-- | Where each transaction of a block starts in its records, if the import
-- recorded it ("Haskoin.Store.Database.Bodies").
getTxPlaces :: DatabaseReader n -> BlockHash -> IO (Maybe TxPlaces)
getTxPlaces r h = retrieveCF r.db (blockCF r.db) (TxPlacesKey h)

-- | A block as the bytes of the network, read from the block files with
-- one read: 'Nothing' if the reader has no block files, or they do not
-- hold the block.
--
-- = Never other bytes
--
-- The bytes leave only if their header hashes to the block asked for. The
-- store records places that the node may write other blocks over after a
-- crash (@docs\/shared-files.md@): the blocks of its chain until the
-- follower checks them, and for ever the blocks that it took back, which no
-- check looks at. Bytes that are not the block make the store ask where the
-- block is now ('relocate'),
-- which starts the check of the store's chain at once, and read it there; a
-- block that the files do not hold is 'Nothing', as for a store without
-- files. The check costs a double SHA-256 of 80 bytes a read, and is made
-- for every place, durable or not, since the reader does not know which
-- are: little beside the read of the block.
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
          Nothing -> readIORef r.relocate >>= ($ h) >>= maybe (return Nothing) readAt

-- | Whether bytes start with the header of a block: its hash. The rest of
-- the block is not hashed: a place holds one record, and a record that
-- starts with the header of a block is that block's, unless the disk lies.
holdsBlock :: BlockHash -> ByteString -> Bool
holdsBlock h bytes = B.length bytes >= 80 && (headerHash <$> decode (B.take 80 bytes)) == Right h

-- | The write of the batch of a block that says where its records are in
-- the node's files.
blockFileOps :: DB -> BlockHash -> BlockFileVal -> BatchOp
blockFileOps db h = insertOpCF (blockCF db) (BlockFileKey h)

-- | The write of the batch of a block that says where each of its
-- transactions starts in its records.
txPlacesOps :: DB -> BlockHash -> TxPlaces -> BatchOp
txPlacesOps db h = insertOpCF (blockCF db) (TxPlacesKey h)
