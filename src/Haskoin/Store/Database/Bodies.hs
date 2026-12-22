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
-- = Why the database holds no transaction
--
-- The node keeps every block in its block files, and the outputs that each
-- block spends in its undo files ("Haskoin.Store.BlockFiles"). A copy of
-- every transaction in the database would be the largest part of it.
-- So the record of a confirmed transaction says
-- only where it is in the chain, under a key
-- t'Haskoin.Store.Database.Types.TxKey', and its body is read where the node keeps it.
--
-- = How one transaction is read
--
-- 1. Its record gives the height of its block and its position there.
-- 2. The block of the main chain at that height gives the places of its
--    records in the node's files, a t'BlockFileVal', and its first slot in
--    the file of the slots ("Haskoin.Store.Database.TxSlots"), where the
--    import of the block wrote where each of its transactions starts in
--    them ('blockTxPlaces'): one read of the record of the transaction
--    and of the next one, where it ends.
-- 3. The bytes of the transaction are one read of their own size in the
--    block file, and the coins that it spends one more in the undo file.
--
-- That is a few reads of the database and two of the files, of a few
-- hundred bytes each. A block read whole is two reads of the files
-- ('blockTxData').
--
-- = Never other bytes
--
-- The node may write other records over the places of a block after a
-- crash (@docs\/shared-files.md@). So the bytes of a transaction are taken
-- only if they hash to its id, and its coins only if they decode to as
-- many coins as it has inputs. Otherwise the store asks where the block is
-- now, as for a raw block ('Haskoin.Store.Database.BlockIndex.getRawBlock'),
-- and reads there. A transaction that the files no longer hold throws
-- @BodyMissing@: the database says that it is in the chain, and an answer
-- without it would be wrong.
--
-- = The genesis block
--
-- The genesis block is imported without places ('Haskoin.Store.Logic.initBest'):
-- its one transaction comes from the network's constants.
module Haskoin.Store.Database.Bodies
  ( -- * Writing
    blockTxPlaces,

    -- * Reading
    chainTxData,
    chainTxDataHere,
    chainTxBytes,
    blockTxData,
    blockTxDataOrKeys,

    -- * Counting
    bodiesRead,
    bodyBatches,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (forM, guard, unless)
import Data.Bifunctor qualified as Bifunctor
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Functor ((<&>))
import Data.IORef (readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (zip4)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Database.RocksDB (multiGetCF)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    KnownNetwork,
    Net,
    Network,
    Tx (..),
    TxHash,
    TxOut (..),
    blockHashToHex,
    eitherToMaybe,
    genesisBlock,
    headerHash,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.BlockFiles (BlockReader, readBlockBytes, readUndoBytes, readUndoData)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Common (sharesCoinbaseId)
import Haskoin.Store.Counter (Counter, addCounter, newCounter, readCounter)
import Haskoin.Store.Data (BlockData (..), BlockRef (..), Prev (..), TxData (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.BlockTable (Row (..), rowAt)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), blockCF, heightCF)
import Haskoin.Store.Database.Small (decodeSmall)
import Haskoin.Store.Database.TxSlots (readRecords, recordPlace)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockFileVal (..),
    BlockKey (..),
    HeightKey (..),
    HeightVal (..),
    TxPlaces,
    txPlaces,
  )
import Haskoin.Store.NodeFiles (Place (..), UndoError (..), Utxo (..), decodeUndo, decodeUndoCoins, undoListOffsets)
import System.IO.Unsafe (unsafePerformIO)

-------------------------------------------------------------------------------
-- Writing
-------------------------------------------------------------------------------

-- | Where each transaction of a block starts, for its t'TxPlaces': the
-- offset of the first transaction in the block (after the header and the
-- count), the size of each transaction with its witness, in the order of
-- the block, and the undo data of the block without its checksum, which a
-- block of only a coinbase may lack. 'Left' for undo data that does not
-- decode, or that has not one list of coins for each transaction but the
-- coinbase.
blockTxPlaces :: Network n -> Int -> [Int] -> Maybe ByteString -> Either String TxPlaces
blockTxPlaces net first sizes undo = do
  let starts = take (length sizes) (scanl (+) first sizes)
  coins <- case undo of
    Nothing
      | length sizes <= 1 -> return [0]
      | otherwise -> Left "a block that spends coins has no undo data"
    Just bytes -> do
      lists <- Bifunctor.first (\(BadUndoData e) -> e) (undoListOffsets net bytes)
      unless (length lists + 1 == length sizes) $
        Left "the undo data has not one list of coins for each transaction but the coinbase"
      -- the coinbase has none: its list ends where it starts
      return (take 1 (lists <> [B.length bytes]) <> lists)
  return (txPlaces (zip (map fromIntegral starts) (map fromIntegral coins)))

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | A transaction that the database has in the chain and that the node's
-- files do not hold, or not where the database says: its id, and where it
-- is in the chain, with what was wrong.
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

-- | A block of the main chain at a height, with what a read of its
-- transactions needs: its data, and the places of its records and of its
-- transactions in the node's files.
data Held (n :: Net) = Held
  { hash :: !BlockHash,
    -- | the time in its header
    time :: !Word32,
    places :: !(Maybe (BlockReader n, BlockFileVal, Int -> Maybe (Word32, Word32)))
  }

-- | The block of the main chain at a height, as the reader sees it, if
-- any, with the places of the transactions at some of its positions.
held :: DatabaseReader n -> BlockHeight -> [Word32] -> IO (Maybe (Held n))
held r height positions = do
  found <- mainAt =<< Q.getBlocksAtHeight r height
  forM found $ \(hash, block) -> do
    files <- getBlockFileVal r hash
    tx <- slotPlaces r block.slot (fromIntegral block.count) positions
    return Held {hash, time = block.header.timestamp, places = (\bf v -> (bf, v, (`IntMap.lookup` tx))) <$> r.blockFiles <*> files}
  where
    mainAt = \case
      [] -> return Nothing
      h : hs ->
        Q.getBlockHead r h >>= \case
          Just b | b.main -> return (Just (h, b))
          _ -> mainAt hs

-- | The data of confirmed transactions, each given with its id and where
-- its record says that it is, in the same order, with no spenders: their
-- bytes and coins read in the node's files, as the head of the module
-- says. The blocks that they are in are each looked up once.
chainTxData :: (KnownNetwork n) => DatabaseReader n -> [(TxHash, BlockRef)] -> IO [TxData n]
chainTxData r txs = do
  blocks <- batchOf r txs
  forM txs $ \(h, ref) ->
    readTx r blocks True True h ref >>= \case
      Right (_, tx, coins) -> return (txData blocks ref tx coins)
      Left e -> throwIO (BodyMissing h ref e)

-- | 'chainTxData' where the places of the blocks hold the transactions,
-- and 'Nothing' where they do not, without asking where a block is now:
-- for the watch of the node's files ("Haskoin.Store.Node.Spends"), which
-- is what finds that out.
chainTxDataHere :: (KnownNetwork n) => DatabaseReader n -> [(TxHash, BlockRef)] -> IO [Maybe (TxData n)]
chainTxDataHere r txs = do
  blocks <- batchOf r txs
  forM txs $ \(h, ref) ->
    readTx r blocks False True h ref <&> \case
      Right (_, tx, coins) -> Just (txData blocks ref tx coins)
      Left _ -> Nothing

-- | The data of a confirmed transaction, from its place, its bytes and
-- the coins that it spends.
txData :: Map.Map BlockHeight (Held n) -> BlockRef -> Tx n -> [Utxo] -> TxData n
txData blocks ref tx coins = TxData ref tx prevs False False time IntMap.empty
  where
    time = fromIntegral (blockOf blocks ref).time
    prevs = IntMap.fromList (zip [0 ..] [Prev coin.output.script coin.output.value | coin <- coins])

-- | The bytes of confirmed transactions in the format of the network, as
-- 'chainTxData' reads them, without their coins.
chainTxBytes :: (KnownNetwork n) => DatabaseReader n -> [(TxHash, BlockRef)] -> IO [ByteString]
chainTxBytes r txs = do
  blocks <- batchOf r txs
  forM txs $ \(h, ref) ->
    readTx r blocks True False h ref >>= \case
      Right (bytes, _, _) -> return bytes
      Left e -> throwIO (BodyMissing h ref e)

-- | The blocks of the main chain at the places of the transactions of a
-- batch, as 'heldBlocks' gives them, counting the batch ('bodyBatches') if
-- it holds a transaction.
batchOf :: DatabaseReader n -> [(TxHash, BlockRef)] -> IO (Map.Map BlockHeight (Held n))
batchOf r txs = do
  unless (null txs) (addCounter batchCount 1)
  heldBlocks r (map snd txs)

-- | The blocks of the main chain at the heights of some places in the
-- chain, each looked up once. A reader of a view has them in its table
-- ("Haskoin.Store.Database.BlockTable"), and reads only the places of
-- their transactions in the file of the slots ('slotPlaces'). Another
-- reads the blocks at the heights in one multi-get, and the data and places
-- of the first block of each height in another, which is nearly always the
-- block of the main chain ('held' otherwise), and the places of their
-- transactions in the same way.
heldBlocks :: DatabaseReader n -> [BlockRef] -> IO (Map.Map BlockHeight (Held n))
heldBlocks r refs = case r.table of
  Just table -> fromTable table
  Nothing -> fromKeys
  where
    heights = Set.toList (Set.fromList [height | BlockRef {height} <- refs])
    asked = Map.fromListWith (<>) [(height, [position]) | BlockRef {height, position} <- refs]
    positionsAt height = Map.findWithDefault [] height asked
    -- the blocks from the table of the view, and the places of their
    -- transactions in the file of the slots
    fromTable table = do
      let rows = [(height, row) | height <- heights, Just row <- [rowAt table height]]
      fmap Map.fromList . forM rows $ \(height, row) -> do
        places <- case (r.blockFiles, row.files) of
          (Just bf, Just v) -> do
            tx <- slotPlaces r row.slot row.count (positionsAt height)
            return (Just (bf, v, (`IntMap.lookup` tx)))
          _ -> return Nothing
        return (height, Held {hash = row.hash, time = row.time, places})
    fromKeys = do
      lists <- Q.retrieveManyCF r (heightCF r.db) (map HeightKey heights)
      let firsts = [(height, h) | (height, Just (HeightVal (h : _))) <- zip heights lists]
          keys h = [encode (BlockKey h), encode (BlockFileKey h)]
      rows <- case firsts of
        [] -> return []
        _ -> multiGetCF r.db (blockCF r.db) (concatMap (keys . snd) firsts)
      found <- forM (zip firsts (pairs rows)) $ \((height, hash), (row, files)) ->
        case eitherToMaybe . decodeSmall @BlockHead =<< row of
          Just block | block.main -> do
            places <- case (r.blockFiles, eitherToMaybe . decodeSmall =<< files) of
              (Just bf, Just v) -> do
                tx <- slotPlaces r block.slot (fromIntegral block.count) (positionsAt height)
                return (Just (bf, v, (`IntMap.lookup` tx)))
              _ -> return Nothing
            return [(height, Held {hash, time = block.header.timestamp, places})]
          _ -> maybe [] (\b -> [(height, b)]) <$> held r height (positionsAt height)
      return (Map.fromList (concat found))
    pairs (a : b : more) = (a, b) : pairs more
    pairs _ = []

-- | The places of the transactions at some positions of a block, and of
-- the one after each in the block, where it ends: read in the file of the
-- slots, from the first slot of the block and its count of transactions.
-- Positions close together are one read, and those far apart one each. A
-- position that the block does not have has no place, and neither has the
-- one after the last transaction of the block, nor a transaction of a
-- block without places in the node's files ('Haskoin.Store.Database.TxSlots.noPlace').
slotPlaces :: DatabaseReader n -> Word64 -> Word32 -> [Word32] -> IO (IntMap.IntMap (Word32, Word32))
slotPlaces r slot count positions = case [p | p <- positions, p < count] of
  [] -> return IntMap.empty
  ps@(p0 : _)
    | fromIntegral (hi - lo) <= 2 * length ps + 64 -> span' lo hi
    | otherwise -> IntMap.unions <$> mapM (\p -> span' p p) (Set.toList (Set.fromList ps))
    where
      lo = foldr min p0 ps
      hi = foldr max p0 ps
  where
    -- the records from one position to another, with the one after the
    -- second if the block has it
    span' a b = do
      let n = fromIntegral (min (b + 1) (count - 1) - a) + 1
      bytes <- readRecords r.slots (slot + fromIntegral a) n
      return (IntMap.fromList [(fromIntegral a + k, place) | k <- [0 .. n - 1], Just place <- [recordPlace bytes k]])

-- | The block of a place in the chain among those looked up.
blockOf :: Map.Map BlockHeight (Held n) -> BlockRef -> Held n
blockOf blocks ref = case ref of
  BlockRef {height} | Just b <- Map.lookup height blocks -> b
  _ -> error ("No block of the main chain for " <> show ref)

-- | How many bodies of confirmed transactions this process has read from
-- the block files of its node, one by one, since it started:
-- what a benchmark reads before and after a request to count the bodies
-- that the request read. Whole blocks read at once are not counted.
bodiesRead :: IO Word64
bodiesRead = readCounter bodyCount

-- | The count of 'bodiesRead'.
bodyCount :: Counter
bodyCount = unsafePerformIO newCounter
{-# NOINLINE bodyCount #-}

-- | How many batches of bodies this process has read since it started:
-- calls of 'chainTxData', 'chainTxDataHere' and 'chainTxBytes' with at
-- least one transaction. Each reads the records of its blocks in two
-- multi-gets, whatever its size, so a page of an answer, which the web
-- reads with one call, is one batch: what a benchmark reads before and
-- after a request, beside 'bodiesRead', to see that the bodies of a page
-- are not read one by one.
bodyBatches :: IO Word64
bodyBatches = readCounter batchCount

-- | The count of 'bodyBatches'.
batchCount :: Counter
batchCount = unsafePerformIO newCounter
{-# NOINLINE batchCount #-}

-- | The bytes of a confirmed transaction, the transaction, and, if asked
-- (the second flag), the coins that it spends, read at the places of its
-- block, or, if asked (the first flag), where the block is now if those
-- do not hold it. 'Left' with what was wrong otherwise.
readTx ::
  forall n.
  (KnownNetwork n) =>
  DatabaseReader n ->
  Map.Map BlockHeight (Held n) ->
  Bool ->
  Bool ->
  TxHash ->
  BlockRef ->
  IO (Either String (ByteString, Tx n, [Utxo]))
readTx r blocks relocating coins h ref = case ref of
  BlockRef {height = 0, position = 0}
    | [tx] <- (genesisBlock @n).txs,
      txHash tx == h ->
        return (Right (encode tx, tx, []))
  BlockRef {height, position} -> case Map.lookup height blocks of
    Nothing -> missing "no block of the main chain at its height"
    Just b -> case b.places of
      Nothing -> missing ("the database has no places for block " <> show (blockHashToHex b.hash))
      Just (bf, files, places) ->
        readAt bf files places (fromIntegral position) >>= \case
          Right found -> return (Right found)
          Left e
            | not relocating -> missing e
            | otherwise ->
                readIORef r.relocate >>= ($ b.hash) >>= \case
                  Nothing -> missing "the block is not in the node's files"
                  Just moved -> readAt bf moved places (fromIntegral position)
  MemRef {} -> missing "not a place in the chain"
  where
    missing = return . Left
    readAt bf files places i = case places i of
      Nothing -> return (Left "no place for its position")
      Just (start, coinStart) -> do
        let end = maybe files.block.size (fromIntegral . fst) (places (i + 1))
            at = files.block {offset = files.block.offset + fromIntegral start, size = end - fromIntegral start}
        addCounter bodyCount 1
        readBlockBytes bf at >>= \case
          Nothing -> return (Left "the block file does not hold it")
          Just bytes -> case decodeSmall bytes of
            Right tx
              | txHash tx == h ->
                  if not coins || i == 0
                    then return (Right (bytes, tx, []))
                    else fmap (\cs -> (bytes, tx, cs)) <$> readCoins bf files places i (fromIntegral coinStart) tx
            _ -> return (Left "the bytes at its place are not the transaction")
    readCoins bf files places i start tx = case files.undo of
      Nothing -> return (Left "its block has no undo record")
      Just undo -> do
        let end = maybe undo.size (fromIntegral . snd) (places (i + 1))
        readUndoBytes bf undo {offset = undo.offset + start, size = end - start} <&&> \case
          Nothing -> Left "the undo file does not hold its coins"
          Just bytes -> case decodeUndoCoins r.net bytes of
            Right cs | length cs == length tx.inputs -> Right cs
            _ -> Left "the bytes at the place of its coins are not its coins"
    (<&&>) m f = f <$> m

-- | The transactions of a block of the main chain, read whole from the
-- node's files with two reads, of its record and of its undo record, as
-- 'chainTxData' would give them one by one, with their ids, or 'Nothing'
-- if the files do not hold the block. Its ids come from its data, with no
-- hash computed.
--
-- It gives 'Nothing' too for a block that is not of the main chain, whose
-- transactions are not under their keys, and for the blocks
-- whose coinbase has the id of another ('sharesCoinbaseId'): the database
-- keeps the place of the later one, which a read by key gives for both.
--
-- Bytes that are not the block (another header, or an undo record whose
-- checksum over the hash of the parent fails) are never used: the store
-- asks where the block is now, as 'Haskoin.Store.Database.BlockIndex.getRawBlock' does, and reads it
-- there, or gives 'Nothing'.
--
-- It is how a block is read to be taken back ('Haskoin.Store.Logic.revertBlock'):
-- the database keeps no copy of any block, the newest neither.
blockTxData :: (KnownNetwork n) => DatabaseReader n -> BlockData n -> IO (Maybe [(TxHash, TxData n)])
blockTxData r b
  | not b.main || sharesCoinbaseId r.net b.height = return Nothing
  | otherwise = case r.blockFiles of
      Nothing -> return Nothing
      Just bf ->
        filesOf >>= \case
          -- the genesis block has no undo data
          Just v@BlockFileVal {undo = Just _} ->
            readAt bf v >>= \case
              Just txs -> return (Just txs)
              Nothing -> readIORef r.relocate >>= ($ h) >>= maybe (return Nothing) (readAt bf)
          _ -> return Nothing
  where
    -- from the table of the view, if it has the block
    filesOf = case r.table >>= (`rowAt` b.height) of
      Just row | row.hash == h -> return row.files
      _ -> getBlockFileVal r h
    readAt bf v = case v.undo of
      Nothing -> return Nothing
      Just undoPlace -> fromRecords <$> readBlockBytes bf v.block <*> readUndoData bf undoPlace b.header.prev
    fromRecords raw undo = do
      block :: Block n <- eitherToMaybe . decodeSmall =<< raw
      coins <- eitherToMaybe (Bifunctor.first show . decodeUndo r.net =<< undo)
      guard (block.header == b.header && length block.txs == length b.txs)
      guard (length coins + 1 == length block.txs)
      prevs <- sequence (zipWith prevsOf block.txs ([] : coins))
      return
        [ (txid, TxData (BlockRef b.height i) tx ps False False time IntMap.empty)
        | (i, txid, tx, ps) <- zip4 [0 ..] b.txs block.txs prevs
        ]
    h = headerHash b.header
    time = fromIntegral b.header.timestamp
    prevsOf tx coins
      | null coins = Just IntMap.empty
      | length coins == length tx.inputs =
          Just (IntMap.fromList (zip [0 ..] [Prev coin.output.script coin.output.value | coin <- coins]))
      | otherwise = Nothing

-- | The transactions of a block of the main chain, as 'blockTxData' reads
-- them, or else one by one, by their keys ('chainTxData'): for the blocks
-- that 'blockTxData' does not read, and for one whose records cannot be
-- read whole. Throws @BodyMissing@ for a transaction of the block that
-- the database does not have, or that the files do not hold.
blockTxDataOrKeys :: (KnownNetwork n) => DatabaseReader n -> BlockData n -> IO [TxData n]
blockTxDataOrKeys r b =
  blockTxData r b >>= \case
    Just tds -> return (map snd tds)
    Nothing -> do
      refs <- Q.getTxRefs r b.txs
      placed <- forM (zip b.txs refs) $ \case
        (h, Just ref) -> return (h, ref)
        (h, Nothing) -> throwIO (BodyMissing h (BlockRef b.height 0) "the database has no record of it")
      chainTxData r placed
