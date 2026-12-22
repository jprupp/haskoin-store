{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Database.Writer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Buffered writes to the database.
--
-- A t'Writer' records every change in in-memory hash tables, and its reads look
-- in those tables first and fall back to the database. When the function given
-- to 'runWriterReport' returns, all the changes are written to RocksDB in a single
-- atomic batch. A block is thus either fully imported or not at all.
--
-- The writer is a plain handle passed to plain functions in 'IO' ('getTxRef',
-- 'insertTxRef', ...): the import logic says which writer it uses, and needs
-- nothing but 'IO' to run.
--
-- = Why buffer writes
--
-- Importing a block touches thousands of keys, and many of them several times:
-- an output is created and spent in the same block, a balance changes with every
-- transaction of its address. Buffering collapses those into one final value per
-- key, and a single atomic batch makes the whole import all-or-nothing. A crash
-- or a block that cannot be imported leaves the database exactly as it was.
--
-- = Reading each value once
--
-- A batch also remembers what it read from the database (its __read cache__):
-- a read looks in the changes of the batch, then in what the batch read
-- before, and only then in the database. The database does not change while
-- a batch is open, as the block store is its only writer and writes one
-- batch at a time, so a value read once is good for the rest of the batch.
-- The changes are always looked at first: the cache can never hide one.
--
-- The cache is there so that the reads of a batch can be done ahead of the
-- rules that need them. Importing a block reads an unspent output for every
-- input, thousands of keys, and the rules ask for them one at a time from
-- one thread. The functions under "Reading ahead" read any number of keys
-- with RocksDB's multi-get, split over all cores, and put the answers in
-- the cache, those that say "not there" too. The rules then run as they are
-- and find everything in memory. A key that was not read ahead is read from
-- the database when it is asked for, and cached, so that reading ahead is
-- never needed to be right: it only moves the time of the reads.
--
-- = Merges: changes to values that the batch has not read
--
-- The import of a block changes the balance of every address that it
-- touches. It does not need to know the balance, and reading the balances
-- would be most of the reads of a block. So a batch can hold, for a balance, a
-- change to a value that it has not read: the differences to the five
-- numbers of a balance ('mergeBalance'). They are written as merge
-- records, one for each key, which RocksDB combines with the value when it
-- is read ("Haskoin.Store.Database.Merge"). A spender needs none: each
-- spent output has a key of its own, which the import puts without
-- reading anything ('insertSpender').
--
-- For each of those keys a batch holds /either/ a whole value, which it
-- writes as a put or a delete, /or/ pending merge data, never
-- both:
--
-- * a merge on a key that has a whole value in the batch is applied to
--   that value, in memory;
--
-- * a whole value written for a key that has pending merge data replaces
--   the data. Whoever worked that value out read the key through the
--   batch, and so saw the data applied;
--
-- * a read through the batch gives the value of the database with the
--   pending merge data applied: 'getBalance'. It reads the database for it, like any read of a
--   key that the batch has not read: what the merge saves is the read of
--   a key that nobody asks for.
--
-- Only the import of a block merges
-- ('Haskoin.Store.Logic.importBlock'). Reverting a block reads each value
-- and writes it whole.
module Haskoin.Store.Database.Writer
  ( -- * Batches
    Writer,
    runWriterReport,
    BatchReport (..),
    writerNet,
    writerLogger,
    writerReader,

    -- * Reading ahead
    readAheadUnspents,

    -- * Timing the import of a block
    BlockTimes (..),
    noteBlockTimes,
    stopwatch,

    -- * Work on all cores
    onAllCores,

    -- * Reads, with the changes of the batch applied
    getBestBlock,
    getBlocksAtHeight,
    getBlock,
    getBlockHead,
    getHistory,
    getTxRef,
    getUnspent,
    getBalance,

    -- * Writes
    setBest,
    insertBlock,
    allocSlots,
    setSlotPlaces,
    setBlocksAtHeight,
    insertTxRef,
    addEntry,
    setHistory,
    dropHistoryFrom,
    insertNumber,
    deleteNumber,
    insertAddrUnspent,
    deleteAddrUnspent,
    setBalance,
    mergeBalance,
    insertUnspent,
    deleteUnspent,
    deleteTxRef,
    deleteBalance,

    -- * Tokens of Bitcoin Cash
    insertCatTx,
    deleteCatTx,
    insertCatUnspent,
    deleteCatUnspent,
    mergeTokBal,
    getTokBal,
    setTokBal,

    -- * Other keys
    writeRaw,

    -- * Spenders of the chain
    spentOutputs,
    insertSpender,
    deleteSpender,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (wait, withAsync, withAsyncOn)
import Control.DeepSeq (NFData, force)
import Control.Exception (evaluate, throwIO)
import Control.Monad (filterM, forM, forM_, mfilter)
import Data.ByteString qualified as B
import Data.ByteString.Internal (ByteString (BS))
import Data.Bytewise (Put, Serial, decode, encode, put, putByteString, putInto, runPut)
import Data.Functor ((<&>))
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Word (Word32, Word64, Word8)
import Database.RocksDB
  ( BatchOp (..),
    ColumnFamily,
    DB,
    PackedOp (..),
    multiGetCF,
    packOps,
    packedHeaderSize,
    pokePackedHeader,
    writePacked,
  )
import Database.RocksDB.Query
  ( Key,
    KeyValue,
    deleteOp,
    deleteOpCF,
    insertOp,
    insertOpCF,
    matchingAsListCF,
    writeBatch,
  )
import Foreign.ForeignPtr (ForeignPtr, plusForeignPtr, withForeignPtr)
import Foreign.Ptr (plusPtr)
import GHC.Clock (getMonotonicTime)
import GHC.ForeignPtr (mallocPlainForeignPtrBytes)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeight,
    KnownNetwork,
    Net,
    Network,
    OutPoint (..),
    Satoshi (..),
    TxHash,
    headerHash,
  )
import Haskoin.Store.BlockHead (BlockHead, headOf)
import Haskoin.Store.Data
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Table (Table, TableKey)
import Haskoin.Store.Database.Table qualified as T
import Haskoin.Store.Database.TxSlots (encodeRecords, noPlace, setSlotsEnd, slotsEnd, syncSlots, writeRecords)
import Haskoin.Store.Database.Types
import Haskoin.Store.Log (Logger)
import System.Metrics.StatsD (incrementCounter)

-- | A batch of writes: the database it reads from and writes to, the
-- changes made so far, and where to log. Make one with 'runWriterReport'.
data Writer (n :: Net) = Writer
  { -- | database to read from and write to
    reader :: !(DatabaseReader n),
    -- | changes made so far, and values read
    memory :: !(Memory n),
    -- | log messages here
    logger :: !Logger
  }

-- | Network of the database of a batch.
writerNet :: Writer n -> Network n
writerNet w = w.reader.net

-- | The database of a batch, for reads that do not go through the batch:
-- what the database held when the batch started.
writerReader :: Writer n -> DatabaseReader n
writerReader w = w.reader

-- | Logger passed to 'runWriterReport'.
writerLogger :: Writer n -> Logger
writerLogger w = w.logger

-- | Change to the best block: 'Nothing' if unchanged, @Just Nothing@ if deleted.
type BestRef = IORef (Maybe (Maybe BlockHash))

-- | Changed blocks, each with the number of its first transaction.
type BlockTable n = Table BlockHash (Word64, Word64, BlockData n)

-- | Changed lists of blocks at a height.
type HeightTable = Table BlockHeight [BlockHash]

-- | Changed places of transactions in the chain: 'Nothing' for a
-- deletion.
type TxTable = Table TxHash (Maybe BlockRef)

-- | Changed unspent outputs: 'Nothing' for a deletion.
type UnspentTable n = Table OutPoint (Maybe (Unspent n))

-- | Changed balances: 'Nothing' for a deletion.
type BalanceTable n = Table (Address n) (Maybe (Balance n))

-- | Differences to balances that the batch has not read, each the sum of
-- what the batch does to its address: what a merge record will hold.
type BalanceMergeTable n = Table (Address n) BalVal

-- | Rows of the histories of addresses that the batch changed, by address
-- and span.
type HistoryTable n = Table (Address n, Word32) History

-- | Entries of a row of a history, by number.
type Entries = Map Word64 Entry

-- | What the batch has of a row of a history. The rules are those of the
-- balances ('mergeBalance', 'setBalance'):
--
-- * 'Whole': the row as it is to be, read and changed in the batch, and
--   put whole at its end, or deleted when it has no entry;
-- * 'Pending': entries for a row that the batch did not read, all of them
--   newer than those of the row, written at the end as one merge record,
--   which RocksDB puts in front of the row ("Haskoin.Store.Database.Merge");
-- * 'Cut': the row as it is to be, as the bytes of a row: what the revert
--   of a block left of a row of the database ('dropHistoryFrom'), put
--   whole at the end, or deleted when empty.
--
-- In 'Whole' and 'Pending', entries of the same number are one, their
-- amounts added up.
data History
  = Whole !Entries
  | Pending !Entries
  | Cut !ByteString

-- | Changed blocks of numbers (see t'NumberKey'), by the number of the first
-- transaction of the block: 'Nothing' for a deletion.
type NumberTable = Table Word64 (Maybe NumberVal)

-- | Changed address unspent outputs: 'Nothing' for a deletion.
type AddrOutTable n = Table (Address n, BlockRef, OutPoint) (Maybe OutVal)

-- | Token balances that the batch has as whole values, by address and
-- category: 'Nothing' for one to delete.
type TokBalTable n = Table (Address n, TxHash) (Maybe TokBalVal)

-- | Differences to token balances that are not in a t'TokBalTable'.
type TokBalMergeTable n = Table (Address n, TxHash) TokBalVal

-- | Transactions of each category.
type CatTxTable = Table (TxHash, TxRef) (Maybe ())

-- | Unspent outputs of each category.
type CatOutTable = Table (TxHash, BlockRef, OutPoint) (Maybe OutVal)

-- | Changed spenders of outputs in the chain, by the place of the
-- transaction of the output and its number: 'Nothing' for one taken out.
type SpenderTable = Table (BlockRef, Word32) (Maybe SpenderVal)

-- | Values that a batch read from the database, by key, with 'Nothing' for
-- a key that the database does not have. They are what the database held
-- when the batch started, and holds until the batch is written.
data ReadCache (n :: Net) = ReadCache
  { -- | places of transactions of the chain
    txs :: !TxTable,
    -- | unspent outputs
    unspents :: !(UnspentTable n),
    -- | address balances
    balances :: !(BalanceTable n)
  }

-- | Changes made in a batch, not yet written to the database, and what the
-- batch read.
data Memory (n :: Net) = Memory
  { -- | network constants
    net :: !(Network n),
    -- | best block
    best :: !BestRef,
    -- | blocks
    blockTable :: !(BlockTable n),
    -- | blocks at each height
    heightTable :: !HeightTable,
    -- | places of transactions in the chain
    txTable :: !TxTable,
    -- | unspent outputs
    unspentTable :: !(UnspentTable n),
    -- | address balances that the batch has as whole values
    balanceTable :: !(BalanceTable n),
    -- | differences to the balances of addresses that are not in
    -- 'balanceTable': an address is in one of the two at most
    balanceMerges :: !(BalanceMergeTable n),
    -- | rows of the histories of addresses
    historyTable :: !(HistoryTable n),
    -- | blocks of numbers
    numberTable :: !NumberTable,
    -- | address unspent outputs
    outputTable :: !(AddrOutTable n),
    -- | token balances that the batch has as whole values
    tokBalTable :: !(TokBalTable n),
    -- | differences to the token balances that are not in 'tokBalTable'
    tokBalMerges :: !(TokBalMergeTable n),
    -- | transactions of each category of tokens
    catTxTable :: !CatTxTable,
    -- | unspent outputs of each category of tokens
    catOutTable :: !CatOutTable,
    -- | inputs of blocks that spend outputs, as t'SpenderKey' says
    spenderTable :: !SpenderTable,
    -- | writes of keys that no table has, in the order given ('writeRaw')
    raw :: !(IORef [BatchOp]),
    -- | values read from the database
    cache :: !(ReadCache n),
    -- | how long the stages of the imports of blocks took, if any block was
    -- imported
    times :: !(IORef (Maybe BlockTimes)),
    -- | the next slot free in the file of the slots, once the batch has
    -- given any ('allocSlots')
    nextSlot :: !(IORef (Maybe Word64)),
    -- | the slots given in the batch: the first, and the ids of the
    -- transactions of the block, from the last given
    freshSlots :: !(IORef [(Word64, [TxHash])]),
    -- | where the transactions given slots start in the node's files, by
    -- their first slot ('setSlotPlaces'): 'noPlace' for a block without
    freshPlaces :: !(IORef (Map Word64 TxPlaces))
  }

-- | Set the best block.
setBest :: Writer n -> BlockHash -> IO ()
setBest w h = writeIORef w.memory.best (Just (Just h))

-- | Add or replace the data of a block, with the number of its first
-- transaction and its first slot (see t'Haskoin.Store.BlockHead.BlockHead').
insertBlock :: Writer n -> Word64 -> Word64 -> BlockData n -> IO ()
insertBlock w first slot b = T.insert w.memory.blockTable (headerHash b.header) (first, slot, b)

-- | Give the transactions of a block fresh slots in the file of the slots
-- ("Haskoin.Store.Database.TxSlots"), for their ids, written before the
-- batch: the first. No slot is given twice: a block connected again gets
-- new ones, and those of a block taken back stay what they were, for the
-- views that read it.
allocSlots :: Writer n -> [TxHash] -> IO Word64
allocSlots w ids = do
  slot <- readIORef w.memory.nextSlot >>= maybe (slotsEnd w.reader.slots) return
  writeIORef w.memory.nextSlot (Just (slot + fromIntegral (length ids)))
  modifyIORef' w.memory.freshSlots ((slot, ids) :)
  return slot

-- | Where the transactions of the slots that the batch gave from one start
-- in the node's files, written with their ids.
setSlotPlaces :: Writer n -> Word64 -> TxPlaces -> IO ()
setSlotPlaces w slot places = modifyIORef' w.memory.freshPlaces (Map.insert slot places)

-- | Set the hashes of the blocks at a height.
setBlocksAtHeight :: Writer n -> [BlockHash] -> BlockHeight -> IO ()
setBlocksAtHeight w h g = T.insert w.memory.heightTable g h

-- | Add or replace the record of a confirmed transaction: where it is in
-- the chain. Its body stays in the node's files
-- ("Haskoin.Store.Database.Bodies").
insertTxRef :: Writer n -> TxHash -> BlockRef -> IO ()
insertTxRef w h ref = T.insert w.memory.txTable h (Just ref)

-- | Add an entry to the history of an address: what the transaction of
-- its number pays to the address and spends from it. Into the row of the
-- batch, if it has the row whole; else with the entries that are pending
-- for the row, written at the end of the batch as one merge record, which
-- must then be newer than every entry of the row in the database. Amounts of
-- an entry of the same number are added up.
addEntry :: Writer n -> Address n -> Entry -> IO ()
addEntry w a e = do
  let add = Map.insertWith plusEntry e.number e
  T.alter w.memory.historyTable (a, spanOf w.reader.spanBits e.number) $ \case
    Just (Whole es) -> Whole (add es)
    Just (Pending es) -> Pending (add es)
    Just (Cut bytes) -> Whole (add (cutEntries w.reader.spanBits a (spanOf w.reader.spanBits e.number) bytes))
    Nothing -> Pending (Map.singleton e.number e)

-- | The row of the history of an address in a span, newest first, with the
-- changes of the batch applied: the row of the database with the pending
-- entries in front of it, or the row that the batch has whole.
getHistory :: (KnownNetwork n) => Writer n -> Address n -> Word32 -> IO [Entry]
getHistory w a sp =
  T.lookup w.memory.historyTable (a, sp) >>= \case
    Just (Whole es) -> return (toEntries es)
    Just (Pending es) -> (toEntries es <>) <$> Q.getHistoryRow w.reader a sp
    Just (Cut bytes) -> return (toEntries (cutEntries w.reader.spanBits a sp bytes))
    Nothing -> Q.getHistoryRow w.reader a sp

-- | The entries of what a revert left of a row ('Cut'), which it read from
-- the database and checked the front of. An error if the rest does not
-- decode: the database is not what the store wrote.
cutEntries :: Int -> Address n -> Word32 -> ByteString -> Entries
cutEntries bits a sp bytes = case decodeEntries bits sp bytes of
  Right es -> Map.fromList [(e.number, e) | e <- es]
  Left e -> error ("row of the history of " <> show a <> ", span " <> show sp <> ": " <> e)

-- | Set the row of the history of an address in a span, whole: put at the
-- end of the batch, or deleted if it has no entry. Every entry must be of
-- the span.
setHistory :: Writer n -> Address n -> Word32 -> [Entry] -> IO ()
setHistory w a sp es =
  T.insert w.memory.historyTable (a, sp) . Whole $
    Map.fromListWith plusEntry [(e.number, e) | e <- es]

-- | Take the entries numbered at or after a number out of the rows of the
-- histories of many addresses in spans, while an action runs: the revert
-- of a block, whose entries are the newest of each row. The rows are read
-- from the database with multi-gets, not one key after another, at the
-- same time as the action, which may change anything of the batch: the
-- database does not change while a batch is made. A row is cut at its
-- first older entry without decoding the rest ('newerBytes'), after the
-- action, the changes of the batch applied. An error when a row is cut
-- short.
dropHistoryFrom :: (KnownNetwork n) => Writer n -> Word64 -> [(Address n, Word32)] -> IO a -> IO a
dropHistoryFrom w n keys during =
  withAsync (readMany db (addrTxCF db) (uncurry AddrTxKey) front keys) $ \reading -> do
    x <- during
    found <- wait reading
    forM_ found $ \(k@(_, sp), stored) ->
      T.lookup w.memory.historyTable k >>= \inBatch -> case (inBatch, stored) of
        -- entries of the batch older than the number; the row of the
        -- database under pending entries is older than all of them
        (Just (Whole es), _) -> T.insert w.memory.historyTable k (Whole (older es))
        (Just (Pending es), _) | not (Map.null (older es)) -> T.insert w.memory.historyTable k (Pending (older es))
        (Just (Cut bytes), _) -> either (throwIO . userError . rowError k) (cut k bytes) (newerBytes bits sp n bytes)
        (_, Right Nothing) -> return ()
        (_, Right (Just (bytes, at))) -> cut k bytes at
        (_, Left e) -> throwIO (userError (rowError k e))
    return x
  where
    db = w.reader.db
    bits = w.reader.spanBits
    older = fst . Map.split n
    -- the length of the front to take off a row of the database, if any
    front (_, sp) = \case
      Nothing -> Right Nothing
      Just bytes -> newerBytes bits sp n bytes <&> \at -> if at == 0 then Nothing else Just (bytes, at)
    cut k bytes at = T.insert w.memory.historyTable k (Cut (B.drop at bytes))
    rowError (a, sp) e = "row of the history of " <> show a <> ", span " <> show sp <> ": " <> e

-- | Entries of a row by number, as a list newest first, the order of a
-- row ('encodeEntries').
toEntries :: Entries -> [Entry]
toEntries = map snd . Map.toDescList

-- | Record the block of the main chain whose first transaction has a
-- number (see t'NumberKey').
insertNumber :: Writer n -> Word64 -> NumberVal -> IO ()
insertNumber w n v = T.insert w.memory.numberTable n (Just v)

-- | Take out the record of the block whose first transaction has a number:
-- the block left the main chain.
deleteNumber :: Writer n -> Word64 -> IO ()
deleteNumber w n = T.insert w.memory.numberTable n Nothing

-- | Add an unspent output to the index of an address.
insertAddrUnspent :: Writer n -> Address n -> Unspent n -> IO ()
insertAddrUnspent w a u =
  T.insert w.memory.outputTable (a, u.block, u.outpoint) (Just (OutVal u.value.get u.script))

-- | Remove an unspent output from the index of an address.
deleteAddrUnspent :: Writer n -> Address n -> Unspent n -> IO ()
deleteAddrUnspent w a u =
  T.insert w.memory.outputTable (a, u.block, u.outpoint) Nothing

-- | Set the balance of an address: the whole value, in place of whatever
-- the batch had for it. Differences that the batch held for the address
-- ('mergeBalance') are dropped: a caller that worked the balance out from
-- 'getBalance' has them in it.
setBalance :: Writer n -> Balance n -> IO ()
setBalance w b = do
  T.insert w.memory.balanceTable b.address (Just b)
  T.delete w.memory.balanceMerges b.address

-- | Add differences to the balance of an address without reading it: to
-- each of its five numbers, modulo 2^64, so that a number goes down by the
-- two's complement of what is taken off. A balance that is not there
-- counts from zero.
--
-- If the batch has the balance as a whole value, the differences are
-- applied to it. Otherwise they are added to those that the batch holds
-- for the address, and written as one merge record
-- ("Haskoin.Store.Database.Merge").
--
-- Nothing checks that a number does not go below zero, since that takes
-- the value, and the balance is never deleted, even if every number comes
-- to zero. It is for the import of a block, which only adds to the count
-- of transactions of an address. What takes a block out reads the balance
-- and writes it whole ('getBalance', 'setBalance', 'deleteBalance').
mergeBalance :: Writer n -> Address n -> BalVal -> IO ()
mergeBalance w a d =
  T.lookup w.memory.balanceTable a >>= \case
    Just whole ->
      let sum' = addBalVal (maybe defaultBalVal balanceToVal whole) d
       in T.insert w.memory.balanceTable a (Just (valToBalance a sum'))
    Nothing -> do
      pending <- T.lookup w.memory.balanceMerges a
      T.insert w.memory.balanceMerges a (maybe d (`addBalVal` d) pending)

-- | Add a transaction to the index of a category of tokens.
insertCatTx :: Writer n -> TxHash -> TxRef -> IO ()
insertCatTx w c t = T.insert w.memory.catTxTable (c, t) (Just ())

-- | Remove a transaction from the index of a category of tokens.
deleteCatTx :: Writer n -> TxHash -> TxRef -> IO ()
deleteCatTx w c t = T.insert w.memory.catTxTable (c, t) Nothing

-- | Add an unspent output to the index of a category of tokens.
insertCatUnspent :: Writer n -> TxHash -> Unspent n -> IO ()
insertCatUnspent w c u =
  T.insert w.memory.catOutTable (c, u.block, u.outpoint) (Just (OutVal u.value.get u.script))

-- | Remove an unspent output from the index of a category of tokens.
deleteCatUnspent :: Writer n -> TxHash -> Unspent n -> IO ()
deleteCatUnspent w c u = T.insert w.memory.catOutTable (c, u.block, u.outpoint) Nothing

-- | Add differences to the tokens of a category at an address without
-- reading them, as 'mergeBalance' does for a balance: each of the five
-- numbers modulo 2^64, but the amount received, which stops at 2^64 - 1
-- ('addTokBalVal'). For the import of a block.
mergeTokBal :: Writer n -> Address n -> TxHash -> TokBalVal -> IO ()
mergeTokBal w a c d =
  T.lookup w.memory.tokBalTable (a, c) >>= \case
    Just whole -> T.insert w.memory.tokBalTable (a, c) (Just (addTokBalVal (fromMaybe defaultTokBalVal whole) d))
    Nothing -> do
      pending <- T.lookup w.memory.tokBalMerges (a, c)
      T.insert w.memory.tokBalMerges (a, c) (maybe d (`addTokBalVal` d) pending)

-- | The tokens of a category at an address, with the changes of the batch
-- applied, as 'getBalance' reads a balance.
getTokBal :: (KnownNetwork n) => Writer n -> Address n -> TxHash -> IO (Maybe TokBalVal)
getTokBal w a c =
  T.lookup w.memory.tokBalTable (a, c) >>= \case
    Just whole -> return whole
    Nothing -> do
      stored <- Q.getTokBal w.reader a c
      T.lookup w.memory.tokBalMerges (a, c) <&> \case
        Nothing -> stored
        Just d -> Just (addTokBalVal (fromMaybe defaultTokBalVal stored) d)

-- | Set the tokens of a category at an address, as a whole value, or
-- delete them with 'Nothing' or a value of all zeroes: what takes a block
-- out writes, having read them with 'getTokBal'.
setTokBal :: Writer n -> Address n -> TxHash -> Maybe TokBalVal -> IO ()
setTokBal w a c v = do
  T.insert w.memory.tokBalTable (a, c) (mfilter (/= defaultTokBalVal) v)
  T.delete w.memory.tokBalMerges (a, c)

-- | Write a key that no table of the batch has, with the rest of the batch,
-- in the same atomic write: the places of a block's bytes in the node's
-- files. Each is then never written without the batch that it belongs
-- with, nor the batch without it.
writeRaw :: Writer n -> BatchOp -> IO ()
writeRaw w o = modifyIORef' w.memory.raw (o :)

-- | Add an unspent output.
insertUnspent :: Writer n -> Unspent n -> IO ()
insertUnspent w u = T.insert w.memory.unspentTable (fst (unspentToVal u)) (Just u)

-- | Remove an unspent output.
deleteUnspent :: Writer n -> OutPoint -> IO ()
deleteUnspent w p = T.insert w.memory.unspentTable p Nothing

-- | Remove the record of a transaction: its block is reverted.
deleteTxRef :: Writer n -> TxHash -> IO ()
deleteTxRef w h = T.insert w.memory.txTable h Nothing

-- | Remove the balance of an address, as that of one never used, with any
-- differences that the batch held for it ('mergeBalance').
deleteBalance :: Writer n -> Address n -> IO ()
deleteBalance w a = do
  T.insert w.memory.balanceTable a Nothing
  T.delete w.memory.balanceMerges a

-- | Read a value from the changes of the batch, or from the database if the
-- batch did not change it. For what a batch reads once or twice: the best
-- block, the blocks at a height.
getLayered :: Writer n -> (Memory n -> IO (Maybe a)) -> (DatabaseReader n -> IO a) -> IO a
getLayered w f g =
  f w.memory >>= \case
    Just x -> return x
    Nothing -> g w.reader

-- | Read the value of a key: from the changes of the batch, or else from
-- what the batch read before, or else from the database, which is then
-- remembered. The changes come first, so that nothing read can hide one.
getCached ::
  (TableKey k) =>
  Writer n ->
  (Memory n -> Table k v) ->
  (ReadCache n -> Table k v) ->
  k ->
  (DatabaseReader n -> IO v) ->
  IO v
getCached w changes cache k stored =
  T.lookup (changes w.memory) k >>= \case
    Just x -> return x
    Nothing -> remembered w cache k (stored w.reader)

-- | What the database has for a key: as read before in this batch, or
-- read now and remembered.
remembered :: (TableKey k) => Writer n -> (ReadCache n -> Table k v) -> k -> IO v -> IO v
remembered w cache k stored =
  T.lookup table k >>= \case
    Just x -> return x
    Nothing -> do
      x <- stored
      T.insert table k x
      return x
  where
    table = cache w.memory.cache

-------------------------------------------------------------------------------
-- Reading ahead
-------------------------------------------------------------------------------

-- | Multi-gets run at once for each core: 32 on four cores.
--
-- A multi-get is a call into RocksDB that does not hold a core of the
-- Haskell runtime, and it reads its keys one after another. On a database
-- that is not in memory most of its time is spent waiting for the disk,
-- so how many reads the disk is given at once is how many multi-gets run
-- at once.
--
-- When the files are in memory the reads are work for the cores, and more
-- multi-gets than cores only take turns.
readsPerCore :: Int
readsPerCore = 8

-- | Fewest keys worth a multi-get of their own.
smallestRead :: Int
smallestRead = 32

-- | Read the values of many keys of a column family with RocksDB's
-- multi-get, the keys split over 'readsPerCore' calls a core that run at
-- the same time, and work out something from each value in the thread that
-- read it. One multi-get uses one core and reads one key at a time,
-- however many keys it is given: the time of a block went into such reads,
-- with three cores and the disk idle.
--
-- The results are in no particular order.
readMany ::
  (Serial k, NFData v) =>
  DB ->
  ColumnFamily ->
  (a -> k) ->
  (a -> Maybe ByteString -> v) ->
  [a] ->
  IO [(a, v)]
readMany db cf key value items = concat <$> onAllCores readsPerCore smallestRead chunk items
  where
    chunk xs = do
      found <- multiGetCF db cf (map (encode . key) xs)
      forM (zip xs found) $ \(x, bytes) -> (x,) <$> evaluate (force (value x bytes))

-- | Split a list in pieces, as many for each core as the first number says
-- and none shorter than the second unless it is the only one, and work on
-- the pieces at the same time. The results are in the order of the pieces.
--
-- Each piece is given to a thread that is bound to a core, the pieces in
-- turn. Left to the scheduler, new threads start on the core of the thread
-- that made them and move to idle cores only as it gets to them, which is
-- too late for work of a few milliseconds.
onAllCores :: Int -> Int -> ([a] -> IO b) -> [a] -> IO [b]
onAllCores perCore least work items = do
  cores <- getNumCapabilities
  let pieces = max 1 (cores * perCore)
      size = max least ((length items + pieces - 1) `div` pieces)
  case chunksOf size items of
    [] -> return []
    [one] -> pure <$> work one
    many -> go (zip [0 ..] many)
  where
    -- every thread is stopped if one of them fails
    go [] = return []
    go ((core, piece) : more) =
      withAsyncOn core (work piece) $ \running -> do
        others <- go more
        (: others) <$> wait running

-- | A list in pieces of a length, the last one shorter.
chunksOf :: Int -> [a] -> [[a]]
chunksOf _ [] = []
chunksOf n xs = let (a, b) = splitAt n xs in a : chunksOf n b

-- | A change of a batch that is not serialised yet.
data Change
  = -- | set a key of a column family to a value
    Set !ColumnFamily (Put ()) (Put ())
  | -- | delete a key of a column family
    Drop !ColumnFamily (Put ())
  | -- | add a merge record to a key of a column family, for its merge
    -- operator to combine with the value of the key
    Join !ColumnFamily (Put ()) (Put ())
  | -- | an operation that is serialised already
    Ready !BatchOp

-- | The change that sets a key of a column family, with the types that
-- 'Database.RocksDB.Query.insertOpCF' asks for: the value must be of the
-- type that the key is declared to have ('KeyValue').
setOpCF :: (KeyValue k v, Serial k, Serial v) => ColumnFamily -> k -> v -> Change
setOpCF cf k v = Set cf (put k) (put v)
  where
    -- never looked at: it is what asks for the pair of types to be declared
    _declared = insertOpCF cf k v

-- | The change that deletes a key of a column family.
dropOpCF :: (Key k, Serial k) => ColumnFamily -> k -> Change
dropOpCF cf k = Drop cf (put k)
  where
    _declared = deleteOpCF cf k

-- | The change that adds a merge record to a key of a column family. The
-- record is of the type of the values of the key: both merge operators of
-- the store take records in the format of a value
-- ("Haskoin.Store.Database.Merge").
joinOpCF :: (KeyValue k v, Serial k, Serial v) => ColumnFamily -> k -> v -> Change
joinOpCF cf k v = Join cf (put k) (put v)
  where
    _declared = insertOpCF cf k v

-- | The changes of a batch, serialised for RocksDB in one of two forms.
data Encoded
  = -- | a few operations, each with byte strings of its own
    Plain [BatchOp]
  | -- | chunks of packed records for 'writePacked', in the order of the
    -- changes, with the number of records and the bytes of their keys and
    -- values
    Packed [ByteString] !Int !Int

-- | Serialise the changes of a batch for RocksDB, on all cores, in the
-- order of the changes.
--
-- = Why not 'encode' for each key and value
--
-- A block changes a hundred thousand keys, nearly all of them short.
-- 'encode' takes a buffer of sixty-four kilobytes from @malloc@ for each
-- key and each value, writes into it and shrinks it: gigabytes of buffers
-- for a block. And every byte string that it returns carries a finalizer
-- that frees its buffer, which the collector runs for each one.
--
-- Here each core serialises its share of the changes into a few large
-- buffers, one after another ('arenaSize'). Nothing is taken for a single
-- key, and the cores do not wait for each other.
--
-- = Why packed records, and not an operation for each key
--
-- The buffers could hold just the keys and the values, each a slice of one
-- in a 'BatchOp', for RocksDB to be given the operations one foreign call
-- at a time. A thread gives up its capability for such a call and has to
-- get one back, and the calls for the keys of a block take much of the time
-- to hand RocksDB the batch. Next to busy threads each call waits for a
-- capability (@docs\/block-import.md@).
--
-- So what is written into a buffer is the batch itself, in the form that
-- 'writePacked' of the RocksDB binding takes: for each change a header
-- with its column family, its lengths and what it does, then the key, then
-- the value. A buffer is handed over in one foreign call, a few thousand
-- changes at a time, and a change has no byte string, no 'BatchOp' and no
-- list cell of its own. RocksDB copies the bytes when it is given a
-- buffer, and the buffers go when the batch is written.
--
-- The header of a record comes before its key and holds the lengths of
-- the key and of the value, which are only known once both are
-- serialised. So room is left for it, the key and the value are serialised
-- after that room, and the header is filled in last ('packChange').
--
-- = Small batches
--
-- A batch of a few changes, such as that of the genesis block, is
-- serialised with 'encode' and given to RocksDB one operation at a time.
-- A buffer of this size for each would be the waste that this is
-- meant to remove, and what a few dozen foreign calls cost is not worth a
-- second way to pack. It also keeps that way in use, which the tests
-- compare the packed one against: the same changes must leave the same
-- database whether they are written in one large batch or a few at a time.
encodeChanges :: [Change] -> IO Encoded
encodeChanges changes
  | null (drop 255 changes) = return (Plain (map plain changes))
  | otherwise = do
      pieces <- onAllCores 2 512 inArenas changes
      return $
        Packed
          (concat [chunks | (chunks, _, _) <- pieces])
          (sum [records | (_, records, _) <- pieces])
          (sum [size | (_, _, size) <- pieces])
  where
    inArenas piece = do
      arena <- newIORef =<< newArena
      mapM_ (packChange arena) piece
      Arena buffer start used chunks records size <- readIORef arena
      return (reverse (sealed buffer start used chunks), records, size)

-- | The operation of a change, with byte strings of its own.
plain :: Change -> BatchOp
plain = \case
  Set cf k v -> PutCF cf (runPut k) (runPut v)
  Drop cf k -> DelCF cf (runPut k)
  Join cf k v -> MergeCF cf (runPut k) (runPut v)
  Ready op -> op

-- | Bytes of the key of an operation, and of its value or merge record if
-- it has one.
opBytes :: BatchOp -> Int
opBytes = \case
  Put k v -> B.length k + B.length v
  PutCF _ k v -> B.length k + B.length v
  Del k -> B.length k
  DelCF _ k -> B.length k
  Merge k v -> B.length k + B.length v
  MergeCF _ k v -> B.length k + B.length v

-- | Where one core packs its share of the changes of a batch.
--
-- The fields are: the buffer that records are written into, one after
-- another; where in it the records start that are in no chunk yet; where
-- the next record goes; the chunks so far, the last one first; the
-- number of records in the chunks and in the buffer, with the bytes of
-- their keys and values.
--
-- A chunk is a slice of a buffer, so the buffer lives as long as its
-- chunks, and a buffer can give more than one: see 'packChange'.
data Arena = Arena !(ForeignPtr Word8) !Int !Int [ByteString] !Int !Int

-- | Bytes of the buffer of an t'Arena': room for a few thousand keys and
-- values, and for nearly any transaction. It is also the most that RocksDB
-- is handed in one foreign call, which then takes a fraction of a
-- millisecond.
arenaSize :: Int
arenaSize = 256 * 1024

newArena :: IO Arena
newArena = do
  buffer <- mallocPlainForeignPtrBytes arenaSize
  return (Arena buffer 0 0 [] 0 0)

-- | The chunks of an arena, the last one first, with the records of its
-- buffer that are in no chunk yet as one more.
sealed :: ForeignPtr Word8 -> Int -> Int -> [ByteString] -> [ByteString]
sealed buffer start used chunks
  | used > start = BS (buffer `plusForeignPtr` start) (used - start) : chunks
  | otherwise = chunks

-- | Whether a record could be written at the end of a buffer.
data Fit
  = -- | it is there, with so many bytes of key and so many of value
    Fits !Int !Int
  | -- | the buffer has no room for it
    NoRoom

-- | Pack a change as a record at the end of what an arena holds: room for
-- the header, the key, the value, and then the header, now that the
-- lengths are known.
--
-- A record that does not fit in what is left of the buffer starts a new
-- one. One that does not fit in an empty buffer either is serialised by
-- itself as 'encode' would, and is a chunk of its own. The order of the
-- changes is the order of the records, so the records before it are made
-- a chunk first, and those after it go on in the same buffer.
packChange :: IORef Arena -> Change -> IO ()
packChange ref change = case change of
  Set cf k v -> record (Just cf) PackedPut k (Just v)
  Drop cf k -> record (Just cf) PackedDel k Nothing
  Join cf k v -> record (Just cf) PackedMerge k (Just v)
  Ready (PutCF cf k v) -> record (Just cf) PackedPut (putByteString k) (Just (putByteString v))
  Ready (DelCF cf k) -> record (Just cf) PackedDel (putByteString k) Nothing
  Ready (MergeCF cf k v) -> record (Just cf) PackedMerge (putByteString k) (Just (putByteString v))
  Ready (Put k v) -> record Nothing PackedPut (putByteString k) (Just (putByteString v))
  Ready (Del k) -> record Nothing PackedDel (putByteString k) Nothing
  Ready (Merge k v) -> record Nothing PackedMerge (putByteString k) (Just (putByteString v))
  where
    record cf op key value = do
      Arena buffer start used chunks records size <- readIORef ref
      let body = used + packedHeaderSize
      fit <-
        if body > arenaSize
          then return NoRoom
          else withForeignPtr buffer $ \base -> do
            let header = base `plusPtr` used
                done klen vlen = do
                  pokePackedHeader header cf op klen vlen
                  return (Fits klen vlen)
            putInto key (base `plusPtr` body) (arenaSize - body) >>= \case
              Nothing -> return NoRoom
              Just klen -> case value of
                Nothing -> done klen 0
                Just v ->
                  putInto v (base `plusPtr` (body + klen)) (arenaSize - body - klen) >>= \case
                    Nothing -> return NoRoom
                    Just vlen -> done klen vlen
      case fit of
        Fits klen vlen -> do
          let bytes = klen + vlen
          writeIORef ref (Arena buffer start (body + bytes) chunks (records + 1) (size + bytes))
        NoRoom | used > 0 -> do
          fresh <- mallocPlainForeignPtrBytes arenaSize
          writeIORef ref (Arena fresh 0 0 (sealed buffer start used chunks) records size)
          record cf op key value
        NoRoom -> do
          let whole = plain change
              before = sealed buffer start used chunks
          writeIORef ref $
            Arena buffer used used (packOps [whole] : before) (records + 1) (size + opBytes whole)

-- | Decode a value read from the database.
decoded :: (Serial v) => ByteString -> v
decoded = either error id . decode

-- | Read ahead: put what the database has for some keys in the read cache
-- of the batch, those that it does not have too, given how to read them
-- all. Keys that the batch has read already are not read again.
readAhead ::
  (TableKey k) =>
  Writer n ->
  (ReadCache n -> Table k v) ->
  [k] ->
  ([k] -> IO [(k, v)]) ->
  IO ()
readAhead w cache keys reading = do
  let table = cache w.memory.cache
  asked <- T.new
  -- each key once, and none that was read before
  let fresh k =
        T.lookup table k >>= \case
          Just _ -> return False
          Nothing ->
            T.lookup asked k >>= \case
              Just () -> return False
              Nothing -> T.insert asked k () >> return True
  new <- filterM fresh keys
  reading new >>= mapM_ (uncurry (T.insert table))

-- | Read unspent outputs ahead of the reads of the batch, with multi-gets.
readAheadUnspents :: (KnownNetwork n) => Writer n -> [OutPoint] -> IO ()
readAheadUnspents w ps = readAhead w (.unspents) ps $ \new -> do
  found <- readMany db (unspentCF db) UnspentKey (\p -> fmap (valToUnspent p . decoded)) new
  Q.count w.reader $ \s -> incrementCounter s.dataUnspentCount (length (filter (isJust . snd) found))
  return found
  where
    db = w.reader.db

-------------------------------------------------------------------------------
-- Timing the import of a block
-------------------------------------------------------------------------------

-- | How long each stage of the import of a block took, in seconds. A batch
-- that imported several blocks has the sum for each stage.
data BlockTimes = BlockTimes
  { -- | working out, from the block alone, what the import needs of each
    -- transaction: its hash, the addresses of its outputs, its size
    prepare :: !Double,
    -- | reading ahead what the import reads from the database
    prefetch :: !Double,
    -- | how much of that the unspent outputs took: those that the block
    -- spends, read with multi-gets on all cores
    unspentReads :: !Double,
    -- | the rules: every change of the block, made in memory
    apply :: !Double,
    -- | encoding the changes and writing them to RocksDB in one batch
    write :: !Double
  }
  deriving (Eq, Show)

-- | Note how long the first three stages of the import of a block took,
-- and the unspent outputs of the read ahead. 'runWriterReport' adds how long
-- the batch took to write.
noteBlockTimes :: Writer n -> Double -> Double -> Double -> Double -> IO ()
noteBlockTimes w prepare prefetch unspentReads apply =
  modifyIORef' w.memory.times $ \case
    Nothing -> Just BlockTimes {prepare, prefetch, unspentReads, apply, write = 0}
    Just t ->
      Just
        (t :: BlockTimes)
          { prepare = t.prepare + prepare,
            prefetch = t.prefetch + prefetch,
            unspentReads = t.unspentReads + unspentReads,
            apply = t.apply + apply
          }

-- | Run an action and say how many seconds it took.
stopwatch :: IO a -> IO (a, Double)
stopwatch action = do
  start <- getMonotonicTime
  x <- action
  end <- getMonotonicTime
  return (x, end - start)

-- | What a batch did, besides what its function returned.
data BatchReport = BatchReport
  { -- | how long the stages of the import of a block took, if it imported
    -- one
    block :: !(Maybe BlockTimes),
    -- | keys that it set, deleted or wrote a merge record for
    operations :: !Int,
    -- | bytes of those keys, and of the values and merge records that it
    -- wrote: about what RocksDB appends to its write-ahead log for the
    -- batch
    bytes :: !Int
  }
  deriving (Eq, Show)

-- | Run a batch of writes and commit all its changes to the database in one
-- atomic write. Reads within the batch see its own changes. If the function
-- throws, nothing is written. Says everything about the batch, in a
-- t'BatchReport': for the metrics of the block store, and for the
-- benchmark.
--
-- The changes are still written in one batch, with one write to the
-- write-ahead log, however many there are: that is what makes a block all
-- or nothing, and a disk that is slow to sync is asked to once.
runWriterReport ::
  (KnownNetwork n) =>
  Network n ->
  DatabaseReader n ->
  Logger ->
  (Writer n -> IO a) ->
  IO (a, BatchReport)
runWriterReport net bdb@DatabaseReader {db} logger f = do
  hm <- newMemory net
  let w = Writer {reader = bdb, memory = hm, logger}
  x <- f w
  ((operations, bytes), took) <- stopwatch $ do
    -- the records of the slots first, on the drive before the batch that
    -- names them: a crash between leaves slots that nothing names
    next <- writeSlots bdb hm
    -- the end moves past them before the batch of RocksDB, not after: an
    -- exception (an asynchronous one too) after the batch is in must not
    -- leave the end behind it, or the next batch would be given slots that
    -- committed heads name and write them again. Moved too early, the end
    -- only skips slots that nothing names, which is harmless.
    mapM_ (setSlotsEnd bdb.slots) next
    ops <- hashMapOps db bdb.spanBits hm
    written <-
      encodeChanges ops >>= \case
        Plain batch -> do
          writeBatch db batch
          return (length batch, sum (map opBytes batch))
        Packed chunks records size -> do
          writePacked db chunks
          return (records, size)
    return written
  times <- readIORef hm.times
  let block = (\t -> (t :: BlockTimes) {write = took}) <$> times
  return (x, BatchReport {block, operations, bytes})

-- | Write the records of the slots that a batch gave, and have the system
-- put them on the drive: the end of the slots after them, if the batch gave
-- any. A slot without places has 'noPlace' for each transaction.
writeSlots :: DatabaseReader n -> Memory n -> IO (Maybe Word64)
writeSlots r hm =
  readIORef hm.nextSlot >>= \case
    Nothing -> return Nothing
    Just next -> do
      places <- readIORef hm.freshPlaces
      fresh <- readIORef hm.freshSlots
      forM_ fresh $ \(slot, ids) -> do
        let at i = fromMaybe noPlace (Map.lookup slot places >>= (`txPlace` i))
        writeRecords r.slots slot (encodeRecords [(at i, h) | (i, h) <- zip [0 ..] ids])
      syncSlots r.slots
      return (Just next)

-- | Database operations for all changes of a batch.
hashMapOps :: (KnownNetwork n) => DB -> Int -> Memory n -> IO [Change]
hashMapOps db bits Memory {..} =
  mconcat
    <$> sequence
      [ bestBlockOp best,
        blockHashOps db blockTable,
        blockHeightOps db heightTable,
        txOps db txTable,
        balOps db balanceTable,
        balMergeOps db balanceMerges,
        historyOps db bits historyTable,
        numberOps db numberTable,
        addrOutOps db outputTable,
        tokBalOps db tokBalTable,
        tokBalMergeOps db tokBalMerges,
        catTxOps db catTxTable,
        catOutOps db catOutTable,
        unspentOps db unspentTable,
        spenderOps db spenderTable,
        map Ready . reverse <$> readIORef raw
      ]

-- | Operation for the change of the best block, if any.
bestBlockOp :: BestRef -> IO [Change]
bestBlockOp r =
  readIORef r >>= \case
    Nothing -> return []
    Just Nothing -> return [Ready (deleteOp BestKey)]
    Just (Just b) -> return [Ready (insertOp BestKey b)]

-- | Operations for changed blocks: the head of a block under t'BlockKey',
-- which names its slots, where its ids are. A block that leaves the main
-- chain ('Haskoin.Store.Logic.revertBlock') is written again with @main@
-- false: it keeps its head and its slots, for @\/block\/:block@ answers for
-- a block of a side chain with its ids, and the block may come back. A
-- block is never dropped.
blockHashOps :: DB -> BlockTable n -> IO [Change]
blockHashOps db t = map (uncurry f) <$> T.toList t
  where
    f k (first, slot, d) = setOpCF (blockCF db) (BlockKey k) (headOf first slot d)

-- | Operations for changed block heights.
blockHeightOps :: DB -> HeightTable -> IO [Change]
blockHeightOps db t = map (uncurry f) <$> (T.toList t)
  where
    f k hs = setOpCF (heightCF db) (HeightKey k) (HeightVal hs)

-- | Operations for changed places of transactions.
txOps :: DB -> TxTable -> IO [Change]
txOps db t = map (uncurry f) <$> (T.toList t)
  where
    f k (Just ref) = setOpCF (txCF db) (TxKey k) ref
    f k Nothing = dropOpCF (txCF db) (TxKey k)

-- | Operations for changed balances.
balOps :: (KnownNetwork n) => DB -> BalanceTable n -> IO [Change]
balOps db t = map (uncurry f) <$> (T.toList t)
  where
    f a (Just b) = setOpCF (balanceCF db) (BalKey a) (balanceToVal b)
    f a Nothing = dropOpCF (balanceCF db) (BalKey a)

-- | A merge record for each address whose balance the batch changes
-- without having read it: the sum of the differences.
balMergeOps :: (KnownNetwork n) => DB -> BalanceMergeTable n -> IO [Change]
balMergeOps db t = map (\(a, d) -> joinOpCF (balanceCF db) (BalKey a) d) <$> T.toList t

-- | Operations for changed token balances: each under its address and
-- under its category.
tokBalOps :: (KnownNetwork n) => DB -> TokBalTable n -> IO [Change]
tokBalOps db t = concatMap (uncurry f) <$> T.toList t
  where
    f (a, c) (Just v) = [setOpCF (tokBalCF db) (TokBalKey a c) v, setOpCF (holderCF db) (HolderKey c a) v]
    f (a, c) Nothing = [dropOpCF (tokBalCF db) (TokBalKey a c), dropOpCF (holderCF db) (HolderKey c a)]

-- | Merge records for the token balances that the batch changes without
-- having read them, under their address and under their category.
tokBalMergeOps :: (KnownNetwork n) => DB -> TokBalMergeTable n -> IO [Change]
tokBalMergeOps db t = concatMap f <$> T.toList t
  where
    f ((a, c), d) = [joinOpCF (tokBalCF db) (TokBalKey a c) d, joinOpCF (holderCF db) (HolderKey c a) d]

-- | Operations for changed transactions of categories.
catTxOps :: DB -> CatTxTable -> IO [Change]
catTxOps db t = map (uncurry f) <$> T.toList t
  where
    f (c, t') (Just ()) = setOpCF (catTxCF db) (CatTxKey c t') ()
    f (c, t') Nothing = dropOpCF (catTxCF db) (CatTxKey c t')

-- | Operations for changed unspent outputs of categories.
catOutOps :: DB -> CatOutTable -> IO [Change]
catOutOps db t = map (uncurry f) <$> T.toList t
  where
    f (c, b, p) (Just v) = setOpCF (catOutCF db) (CatOutKey c b p) v
    f (c, b, p) Nothing = dropOpCF (catOutCF db) (CatOutKey c b p)

-- | Operations for the rows of histories that the batch changed: a whole
-- row put, or deleted when empty; pending entries written as one merge
-- record, newest first. The entries are put straight into the bytes of
-- the batch ('putEntries'), for the import of a block writes a row for
-- each of its addresses.
historyOps :: (KnownNetwork n) => DB -> Int -> HistoryTable n -> IO [Change]
historyOps db bits t = concatMap (uncurry f) <$> T.toList t
  where
    f (a, sp) (Whole es)
      | Map.null es = [dropOpCF (addrTxCF db) (AddrTxKey a sp)]
      | otherwise = [Set (addrTxCF db) (put (AddrTxKey a sp)) (row es)]
    f (a, sp) (Pending es)
      | Map.null es = []
      | otherwise = [Join (addrTxCF db) (put (AddrTxKey a sp)) (row es)]
    f (a, sp) (Cut bytes)
      | B.null bytes = [dropOpCF (addrTxCF db) (AddrTxKey a sp)]
      | otherwise = [Set (addrTxCF db) (put (AddrTxKey a sp)) (putByteString bytes)]
    row = putEntries bits . toEntries

-- | Operations for the changed blocks of numbers.
numberOps :: DB -> NumberTable -> IO [Change]
numberOps db t = map (uncurry f) <$> T.toList t
  where
    f n (Just v) = setOpCF (numberCF db) (NumberKey n) v
    f n Nothing = dropOpCF (numberCF db) (NumberKey n)

-- | Operations for changed address unspent outputs.
addrOutOps :: (KnownNetwork n) => DB -> AddrOutTable n -> IO [Change]
addrOutOps db t = map (uncurry f) <$> (T.toList t)
  where
    f (a, b, p) (Just l) =
      setOpCF
        (addrOutCF db)
        (AddrOutKey a b p)
        l
    f (a, b, p) Nothing =
      dropOpCF
        (addrOutCF db)
        (AddrOutKey a b p)

-- | Operations for the changed spenders of the chain.
spenderOps :: DB -> SpenderTable -> IO [Change]
spenderOps db t = map (uncurry f) <$> T.toList t
  where
    f (b, i) (Just v) = setOpCF (spenderCF db) (SpenderKey b i) v
    f (b, i) Nothing = dropOpCF (spenderCF db) (SpenderKey b i)

-- | Operations for changed unspent outputs.
unspentOps :: DB -> UnspentTable n -> IO [Change]
unspentOps db t = map (uncurry f) <$> (T.toList t)
  where
    f p (Just u) =
      setOpCF (unspentCF db) (UnspentKey p) (snd (unspentToVal u))
    f p Nothing =
      dropOpCF (unspentCF db) (UnspentKey p)

-- | Best block, with the changes of the batch applied.
getBestBlock :: Writer n -> IO (Maybe BlockHash)
getBestBlock w = getLayered w getBestBlockH Q.getBestBlock

-- | Blocks at a height, with the changes of the batch applied.
getBlocksAtHeight :: Writer n -> BlockHeight -> IO [BlockHash]
getBlocksAtHeight w bh = getLayered w (getBlocksAtHeightH bh) (`Q.getBlocksAtHeight` bh)

-- | Data of a block, with the changes of the batch applied.
getBlock :: Writer n -> BlockHash -> IO (Maybe (BlockData n))
getBlock w bh =
  getBlockH bh w.memory >>= \case
    Just (_, _, d) -> return (Just d)
    Nothing -> Q.getBlock w.reader bh

-- | The head of a block, with the changes of the batch applied: with the
-- number of its first transaction.
getBlockHead :: Writer n -> BlockHash -> IO (Maybe BlockHead)
getBlockHead w bh =
  getBlockH bh w.memory >>= \case
    Just (first, slot, d) -> return (Just (headOf first slot d))
    Nothing -> Q.getBlockHead w.reader bh

-- | Where a confirmed transaction is in the chain, with the changes of the
-- batch applied.
getTxRef :: Writer n -> TxHash -> IO (Maybe BlockRef)
getTxRef w th = getCached w (.txTable) (.txs) th (`Q.getTxRef` th)

-- | Balance of an address, with the changes of the batch applied: the
-- whole value if the batch has one, and otherwise what the database has
-- with the differences that the batch holds for the address added to it
-- ('mergeBalance').
getBalance :: (KnownNetwork n) => Writer n -> Address n -> IO (Maybe (Balance n))
getBalance w a =
  T.lookup w.memory.balanceTable a >>= \case
    Just whole -> return whole
    Nothing -> do
      stored <- remembered w (.balances) a (Q.getBalance w.reader a)
      T.lookup w.memory.balanceMerges a <&> \case
        Nothing -> stored
        Just d -> Just (valToBalance a (addBalVal (maybe defaultBalVal balanceToVal stored) d))

-- | Unspent output, with the changes of the batch applied.
getUnspent :: (KnownNetwork n) => Writer n -> OutPoint -> IO (Maybe (Unspent n))
getUnspent w op = getCached w (.unspentTable) (.unspents) op (`Q.getUnspent` op)

-- | Note that an input of a block spends an output: the place of the
-- transaction of the output and its number, and the input. Nothing is
-- read: the output has a key of its own.
insertSpender :: Writer n -> BlockRef -> Word32 -> SpenderVal -> IO ()
insertSpender w b i v = T.insert w.memory.spenderTable (b, i) (Just v)

-- | Note that no block spends an output any more.
deleteSpender :: Writer n -> BlockRef -> Word32 -> IO ()
deleteSpender w b i = T.insert w.memory.spenderTable (b, i) Nothing

-- | The outputs of the transaction at a place that inputs of blocks spend,
-- with the changes of the batch applied, given the number of its outputs:
-- what the database has, read with one scan, and what the batch changed.
spentOutputs :: Writer n -> BlockRef -> Int -> IO [Word32]
spentOutputs w b outputs = do
  rows <- matchingAsListCF w.reader.db (spenderCF w.reader.db) (SpenderKeyS b)
  let stored = Set.fromList [i | (SpenderKey _ i, _ :: SpenderVal) <- rows]
  fmap catMaybes . forM (take outputs [0 ..]) $ \i ->
    T.lookup w.memory.spenderTable (b, i) <&> \case
      Just (Just _) -> Just i
      Just Nothing -> Nothing
      Nothing -> if Set.member i stored then Just i else Nothing

-- | Empty set of changes.
newMemory ::
  Network n ->
  IO (Memory n)
newMemory net = do
  best <- newIORef Nothing
  blockTable <- T.new
  heightTable <- T.new
  txTable <- T.new
  unspentTable <- T.new
  balanceTable <- T.new
  balanceMerges <- T.new
  historyTable <- T.new
  numberTable <- T.new
  outputTable <- T.new
  tokBalTable <- T.new
  tokBalMerges <- T.new
  catTxTable <- T.new
  catOutTable <- T.new
  spenderTable <- T.new
  raw <- newIORef []
  cache <- newReadCache
  times <- newIORef Nothing
  nextSlot <- newIORef Nothing
  freshSlots <- newIORef []
  freshPlaces <- newIORef Map.empty
  return Memory {..}

-- | Nothing read yet.
newReadCache :: IO (ReadCache n)
newReadCache = do
  txs <- T.new
  unspents <- T.new
  balances <- T.new
  return ReadCache {..}

-- | Read the best block from the changes of the batch: 'Nothing' if unchanged, @Just Nothing@ if deleted.
getBestBlockH :: Memory n -> IO (Maybe (Maybe BlockHash))
getBestBlockH = readIORef . (.best)

-- | Read the blocks at a height from the changes of the batch: 'Nothing' if unchanged, @Just Nothing@ if deleted.
getBlocksAtHeightH :: BlockHeight -> Memory n -> IO (Maybe [BlockHash])
getBlocksAtHeightH h s = T.lookup s.heightTable h

-- | Read a block from the changes of the batch: 'Nothing' if unchanged.
getBlockH :: BlockHash -> Memory n -> IO (Maybe (Word64, Word64, BlockData n))
getBlockH h s = T.lookup s.blockTable h
