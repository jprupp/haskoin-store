-- |
-- Module      : Haskoin.Store.Database.Bodies
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The bodies of confirmed transactions, read in the node's block and undo
-- files: the bytes of a transaction, and the outputs that it spends.
--
-- The folder holds no transaction. The record of a block of the main
-- chain holds the places of its block record and of its undo record in
-- the node's files, and the record of each transaction in @txs@ its id and
-- where its bytes start in the one and its coins in the other
-- (the type t'Haskoin.Store.Database.Records.TxRecord'). A transaction ends where
-- the next one of its block starts, or at the end of the record. So one
-- transaction is one read of two records of @txs@, the one that confirms
-- its id when it is asked for by its id, and two of the files.
-- Its record says where its outputs are in @spenders@ too.
--
-- = Never other bytes
--
-- The node may write other records over the places of a block after a
-- crash (@docs\/shared-files.md@). So the bytes of a transaction are taken
-- only if they hash to its id, and its coins only if they decode to as
-- many coins as it has inputs. Otherwise the store asks where the block is
-- now (@relocate@ of the reader), reads there, and keeps the new places in
-- memory ('Haskoin.Store.Database.BlockIndex.noteMoved'), until the check
-- of the chain that this wakes keeps them in the folder. A transaction
-- that the files no longer hold throws t'BodyMissing': the folder says
-- that it is in the chain, and an answer without it would be wrong.
--
-- = The genesis block
--
-- The one transaction of the genesis block comes from the network's
-- constants: the node's files are not read for it.
module Haskoin.Store.Database.Bodies
  ( BodyMissing (..),
    chainTxData,
    chainTxDataSpent,
    chainTxsWith,
    chainTx,
    chainTxHere,
    chainTxBytes,
    chainTxBytesWith,
    blockTxData,
    blockTxDataOrKeys,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (forM, guard)
import Data.Bifunctor qualified as Bifunctor
import Data.ByteString (ByteString)
import Data.Bytewise (encode)
import Data.IORef (readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (zip4)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Word (Word64)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    KnownNetwork,
    Tx (..),
    TxHash,
    TxOut (..),
    eitherToMaybe,
    genesisBlock,
    headerHash,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.BlockFiles (BlockReader, readBlockBytes, readUndoBytes, readUndoData)
import Haskoin.Store.Codec (decodeSmall)
import Haskoin.Store.Cores (Grain (..), shared)
import Haskoin.Store.Data (BlockData (..), BlockRef (..), Prev (..), TxData (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, noteMoved, placesOf)
import Haskoin.Store.Database.Chain (Chain, Placed (..), findTxs, placedAt, recordAt, spendersAt)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withChain)
import Haskoin.Store.Database.Records (BlockRecord (..), TxRecord (..))
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..), Utxo (..), decodeUndo, decodeUndoCoins)

-- | A transaction that the folder has in the chain and that the node's
-- files do not hold, or not where the folder says: its id, and where it is
-- in the chain, with what was wrong.
data BodyMissing = BodyMissing !TxHash !BlockRef !String
  deriving (Eq, Show)

instance Exception BodyMissing where
  displayException (BodyMissing h ref e) =
    unwords
      [ "The node's files do not hold transaction",
        show (txHashToHex h),
        "of the chain, at",
        show ref <> ":",
        e
      ]

-- | The data of confirmed transactions, each given with its id and where
-- it is in the chain, in the same order, with no spenders: their bytes
-- and coins read in the node's files, as the head of the module says.
chainTxData :: (KnownNetwork n) => DatabaseReader n -> [(TxHash, BlockRef)] -> IO [TxData n]
chainTxData r txs = withChain r $ \c ->
  forM txs $ \(h, ref) ->
    readTx r c True True h ref (placedAt c ref) >>= \case
      Right (_, tx, coins, time, _) -> return (txData ref tx coins time)
      Left e -> throwIO (BodyMissing h ref e)

-- | The data of those of some transactions that the chain has, by their
-- ids ('chainTxsWith').
chainTxDataSpent :: (KnownNetwork n) => DatabaseReader n -> [TxHash] -> IO (Map TxHash (TxData n))
chainTxDataSpent r hs = Map.fromList <$> chainTxsWith r (\_ td -> return td) hs

-- | What an action makes of the data of each of some transactions, for
-- those that the chain has, by their ids and in their order: as
-- 'chainTxData' reads it, with the spenders that blocks give to the outputs
-- of each ('Haskoin.Store.Database.Chain.spendersAt'). The record that
-- confirms an id gives the place of the body and of the outputs too.
--
-- The cores that are free help with a list of some length, a few
-- transactions at a time ('shared'). The action runs on the thread that
-- read the transaction, so work that it does to the end, such as encoding,
-- is shared too.
chainTxsWith :: (KnownNetwork n) => DatabaseReader n -> (TxHash -> TxData n -> IO b) -> [TxHash] -> IO [(TxHash, b)]
chainTxsWith r finish hs = withChain r $ \c ->
  concat <$> shared r.fan Grain {least = 8, size = 4} (someTxs c) hs
  where
    someTxs c ids = do
      txs <- findTxs c ids
      found <- forM txs $ \(h, t) ->
        readTx r c True True h t.ref (return t) >>= \case
          Right (_, tx, coins, time, firstOutput) -> return (txData t.ref tx coins time, (firstOutput, length tx.outputs))
          Left e -> throwIO (BodyMissing h t.ref e)
      spenders <- spendersAt c (map snd found)
      forM (zip3 txs found spenders) $ \((h, _), (td, _), chain) ->
        (h,) <$> finish h (TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp chain)

-- | A confirmed transaction, given with its id and where it is in the
-- chain, read as 'chainTxData' reads it, without its coins.
chainTx :: (KnownNetwork n) => DatabaseReader n -> TxHash -> BlockRef -> IO (Tx n)
chainTx r h ref = withChain r $ \c ->
  readTx r c True False h ref (placedAt c ref) >>= \case
    Right (_, tx, _, _, _) -> return tx
    Left e -> throwIO (BodyMissing h ref e)

-- | A confirmed transaction, given with its id and where it is in the
-- chain, if the recorded place of its block holds it, without asking where
-- the block is now: for the watch of the node's files
-- ("Haskoin.Store.Node.Spends"), which is what finds that out.
chainTxHere :: (KnownNetwork n) => DatabaseReader n -> TxHash -> BlockRef -> IO (Maybe (Tx n))
chainTxHere r h ref = withChain r $ \c ->
  either (const Nothing) (\(_, tx, _, _, _) -> Just tx) <$> readTx r c False False h ref (placedAt c ref)

-- | The bytes of those of some transactions that the chain has, by their
-- ids ('chainTxBytesWith').
chainTxBytes :: (KnownNetwork n) => DatabaseReader n -> [TxHash] -> IO (Map TxHash ByteString)
chainTxBytes r hs = Map.fromList <$> chainTxBytesWith r return hs

-- | What an action makes of the bytes of each of some transactions, in the
-- format of the network and without their coins, for those that the chain
-- has, found and shared as 'chainTxsWith' does.
chainTxBytesWith :: (KnownNetwork n) => DatabaseReader n -> (ByteString -> IO b) -> [TxHash] -> IO [(TxHash, b)]
chainTxBytesWith r finish hs = withChain r $ \c ->
  concat <$> shared r.fan Grain {least = 24, size = 8} (someBytes c) hs
  where
    someBytes c ids = do
      txs <- findTxs c ids
      forM txs $ \(h, t) ->
        readTx r c True False h t.ref (return t) >>= \case
          Right (bytes, _, _, _, _) -> (h,) <$> finish bytes
          Left e -> throwIO (BodyMissing h t.ref e)

-- | The data of a confirmed transaction, from its place, its bytes, the
-- coins that it spends and the time of its block.
txData :: BlockRef -> Tx n -> [Utxo] -> Word64 -> TxData n
txData ref tx coins time = TxData ref tx prevs False False time IntMap.empty
  where
    prevs = IntMap.fromList (zip [0 ..] [Prev coin.output.script coin.output.value | coin <- coins])

-- | One transaction of the main chain by its place: its bytes, itself, the
-- coins that it spends (none if they are not asked for, or for a
-- coinbase), the time of its block and the output number of its first
-- output; or what was wrong. The first
-- flag says whether to ask where the block is now when its places do
-- not hold it. The action gives the records of the transaction: those that
-- its id was found with, or a read of them by its place.
readTx ::
  forall n.
  (KnownNetwork n) =>
  DatabaseReader n ->
  Chain n ->
  Bool ->
  Bool ->
  TxHash ->
  BlockRef ->
  IO Placed ->
  IO (Either String (ByteString, Tx n, [Utxo], Word64, Word64))
readTx r c relocating coins h ref records = case ref of
  BlockRef {height = 0, position = 0}
    | [tx] <- (genesisBlock @n).txs,
      txHash tx == h ->
        return (Right (encode tx, tx, [], fromIntegral (genesisBlock @n).header.timestamp, 0))
  BlockRef {height, position} -> case recordAt c height of
    Nothing -> missing "no block of the main chain at its height"
    Just b
      | position >= b.count -> missing "its block has fewer transactions"
      | otherwise -> case r.blockFiles of
          Nothing -> missing "the store reads no node's files"
          Just bf -> do
            t <- records
            let time = fromIntegral b.header.timestamp
                firstOutput = b.firstOutput + fromIntegral t.record.firstOutput
                readHere v = fmap (\(bytes, tx, cs) -> (bytes, tx, cs, time, firstOutput)) <$> readAt bf v (position == 0) t.record t.next
            placesOf r b >>= readHere >>= \case
              Right found -> return (Right found)
              Left e
                | not relocating -> missing e
                | otherwise ->
                    readIORef r.relocate >>= ($ b.hash) >>= \case
                      Nothing -> missing "the block is not in the node's files"
                      Just moved ->
                        readHere moved >>= \case
                          Right found -> noteMoved r b.hash moved >> return (Right found)
                          Left e' -> missing e'
  MemRef {} -> missing "not a place in the chain"
  where
    missing = return . Left
    readAt :: BlockReader n -> BlockFileVal -> Bool -> TxRecord -> Maybe TxRecord -> IO (Either String (ByteString, Tx n, [Utxo]))
    readAt bf files coinbase t next = do
      let start = fromIntegral t.offset
          end = maybe files.block.size (fromIntegral . (.offset)) next
          at = files.block {offset = files.block.offset + start, size = end - start}
      readBlockBytes bf at >>= \case
        Nothing -> return (Left "the block file does not hold it")
        Just bytes -> case decodeSmall bytes of
          Right tx
            | txHash tx == h ->
                if not coins || coinbase
                  then return (Right (bytes, tx, []))
                  else fmap (\cs -> (bytes, tx, cs)) <$> readCoins bf files t next tx
          _ -> return (Left "the bytes at its place are not the transaction")
    readCoins bf files t next tx = case files.undo of
      Nothing -> return (Left "its block has no undo record")
      Just undo -> do
        let start = fromIntegral t.coins
            end = maybe undo.size (fromIntegral . (.coins)) next
        readUndoBytes bf undo {offset = undo.offset + start, size = end - start} >>= \case
          Nothing -> return (Left "the undo file does not hold its coins")
          Just bytes -> case decodeUndoCoins r.net bytes of
            Right cs | length cs == length tx.inputs -> return (Right cs)
            _ -> return (Left "the bytes at the place of its coins are not its coins")

-- | The transactions of a block of the main chain, read whole from the
-- node's files with two reads, of its record and of its undo record, as
-- 'chainTxData' would give them one by one, with their ids; or 'Nothing'
-- if the files do not hold the block, or it is not of the main chain, or
-- it is the genesis block, which has no undo record. Bytes that are not
-- the block are never used: the store asks where it is now and reads it
-- there.
blockTxData :: forall n. (KnownNetwork n) => DatabaseReader n -> BlockData n -> IO (Maybe [(TxHash, TxData n)])
blockTxData r b
  | not b.main = return Nothing
  | otherwise = case r.blockFiles of
      Nothing -> return Nothing
      Just bf ->
        getBlockFileVal r h >>= \case
          Just v@BlockFileVal {undo = Just _} ->
            readAt bf v >>= \case
              Just txs -> return (Just txs)
              Nothing ->
                readIORef r.relocate >>= ($ h) >>= \case
                  Nothing -> return Nothing
                  Just moved -> do
                    found <- readAt bf moved
                    mapM_ (const (noteMoved r h moved)) found
                    return found
          _ -> return Nothing
  where
    readAt bf v = case v.undo of
      Nothing -> return Nothing
      Just undoPlace -> fromRecords <$> readBlockBytes bf v.block <*> readUndoData bf undoPlace b.header.prev
    fromRecords raw undo = do
      block :: Block n <- eitherToMaybe . decodeSmall =<< raw
      cs <- eitherToMaybe (Bifunctor.first show . decodeUndo r.net =<< undo)
      guard (block.header == b.header && length block.txs == length b.txs)
      guard (length cs + 1 == length block.txs)
      prevs <- sequence (zipWith prevsOf block.txs ([] : cs))
      return
        [ (txid, TxData (BlockRef b.height i) tx ps False False time IntMap.empty)
        | (i, txid, tx, ps) <- zip4 [0 ..] b.txs block.txs prevs
        ]
    h = headerHash b.header
    time = fromIntegral b.header.timestamp
    prevsOf tx cs
      | null cs = Just IntMap.empty
      | length cs == length tx.inputs =
          Just (IntMap.fromList (zip [0 ..] [Prev coin.output.script coin.output.value | coin <- cs]))
      | otherwise = Nothing

-- | The transactions of a block of the main chain, as 'blockTxData' reads
-- them, or else one by one, by their places in the block ('chainTxData').
-- Throws t'BodyMissing' for one that the files do not hold.
blockTxDataOrKeys :: (KnownNetwork n) => DatabaseReader n -> BlockData n -> IO [TxData n]
blockTxDataOrKeys r b =
  blockTxData r b >>= \case
    Just tds -> return (map snd tds)
    Nothing -> chainTxData r [(h, BlockRef b.height i) | (i, h) <- zip [0 ..] b.txs]
