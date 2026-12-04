-- |
-- Module      : Haskoin.Store.Fleet.Records
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The mempool of the keeper, kept in the store's own database: one record
-- for each transaction, with the time it entered, so that the pool of the
-- fleet survives what Redis does not. @docs\/mempool.md@ ("When Redis
-- loses its data") says why, in plain words.
--
-- = The problem
--
-- The pool of the fleet lives in Redis, and the keeper holds the mempool
-- of the node in memory ("Haskoin.Store.Fleet.Keeper"). When Redis loses
-- its data (a new Valkey for an upgrade, a deleted dump, a crash with a
-- snapshot of some minutes before), the pool could only come back from
-- the sources of the stores. A store that serves has often none: a peer
-- of Bitcoin Core refuses @mempool@ without Bloom filters, and a peer
-- announces a transaction once. So the pool stayed short until its
-- transactions were mined, for hours or days.
--
-- = What this is
--
-- Bitcoin Core keeps its mempool in the file @mempool.dat@ and judges it
-- again when it starts. The keeper does the same with these records:
--
-- 1. __Written through.__ Each step of the mempool that changes it (a
--    transaction judged, a block, a reorganisation, a load) writes what
--    entered and what left in one batch of RocksDB, right after the
--    mempool decided and before the pool in Redis is told. So the records
--    never lack what the view was told by this store.
-- 2. __Read back__ whenever the keeper starts from the pool: when it takes
--    the keeping, when Redis lost its data, when the pool was started
--    again ('toJudge'). Nothing is taken at its word: every record is
--    judged again, as a transaction of the view is, so that a record that
--    a block confirmed since, or that conflicts with the chain, or that
--    is too old, leaves.
-- 3. __Made equal to the mempool__ after each load ('reconcileOps').
--
-- = The invariant
--
-- While a store keeps the pool, its records are its mempool as of the
-- last step that the mempool took. A step that fails after it wrote (the
-- tip moved under it) leaves the records a step ahead of a mempool that
-- will take the same step again; the next load makes them equal anyway.
-- A store that does not keep the pool has the records of the mempool it
-- held when it last let the keeping go, or none: it writes nothing then,
-- and its records do not drift, they wait. Only the keeper writes,
-- because only the keeper sees every change of the mempool: the other
-- stores read the pool in Redis when they answer and are told of no
-- change.
--
-- = Where they are kept
--
-- Under the key t'RecordKey' (@0x48@ and the id of the transaction) of the
-- default column family. No version of the format of the database: a
-- database without the key has no records, which is what an older store
-- left, and an older store passes over the key. The keys @0x07@ and
-- @0x08@ of the mempool of versions before 1.16 are not reused: their
-- meaning was a mempool that the store took at its word, and a database
-- of those versions may still have them ("Haskoin.Store.Database.Types").
--
-- A record that cannot be read is a damaged database: the load stops
-- with t'CorruptRecord', which names the key, and the store stops with
-- it, rather than skip the record and lose a transaction without a word.
--
-- = What a crash can lose
--
-- The batches are written with the write-ahead log of RocksDB and no
-- @fsync@, as every write of the store is. A store killed with @SIGKILL@
-- loses nothing: the kernel has what it wrote. A crash of the machine can
-- lose what the kernel had not yet written to the disk, the last half a
-- minute or so of writes with the settings of Linux, as Bitcoin Core
-- loses whatever came since it last wrote @mempool.dat@. A @fsync@ for
-- each transaction would cost a write to the disk for each of the ten
-- that come in a second, for transactions that the network still has.
--
-- = Alternatives that were rejected
--
-- * __The persistence of Redis alone.__ Its snapshots lag by minutes, and
--   a new Valkey, or a deleted dump, has none. The data that must survive
--   a loss of Redis cannot live only in Redis.
-- * __A file written at shutdown__, as @mempool.dat@. A store killed, or a
--   machine that crashes, writes nothing, and a copy of the database taken
--   while the store runs, as a server takes for an upgrade, would have an
--   old file or none.
-- * __Every store records the pool.__ A store that does not keep the pool
--   sees no change of it, only answers read from Redis; it would have to
--   read the whole pool again and again to follow it.
module Haskoin.Store.Fleet.Records
  ( -- * The records
    Record (..),
    RecordKey (..),
    CorruptRecord (..),
    readRecords,
    readRecord,

    -- * Following the mempool
    changeOps,
    reconcileOps,
    toJudge,

    -- * Pieces
    encodeRecord,
    decodeRecord,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (guard, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.Int (Int64)
import Data.List (sortOn)
import Data.Serialize
  ( Get,
    Serialize (..),
    encode,
    getWord64be,
    getWord8,
    putWord64be,
    putWord8,
    remaining,
    runGet,
    runPut,
  )
import Database.RocksDB
  ( BatchOp (..),
    ChunkConfig (..),
    DB,
    IterConfig (..),
    iterChunk,
    iterSeek,
    prefixUpperBound,
    withIterConfig,
  )
import Database.RocksDB qualified as RocksDB
import Haskoin (Tx, TxHash, encodeHex, txHash, txHashToHex)

-- | A transaction of the mempool, with the time in seconds that it
-- entered, as the keeper's mempool has it.
data Record = Record
  { time :: !Int64,
    tx :: !Tx
  }
  deriving (Eq, Show)

-- | The key of a record in the default column family: @0x48@ and the id of
-- its transaction, or @0x48@ alone, the prefix of them all.
data RecordKey
  = RecordKey !TxHash
  | RecordKeyS
  deriving (Eq, Show)

instance Serialize RecordKey where
  -- 0x48 · TxHash
  put (RecordKey h) = putWord8 0x48 >> put h
  -- 0x48
  put RecordKeyS = putWord8 0x48
  get = do
    guard . (== 0x48) =<< getWord8
    RecordKey <$> get

-- | A record of the database cannot be read: the database is damaged. It
-- names the key, in hexadecimal, and says what is wrong with it.
data CorruptRecord = CorruptRecord
  { key :: !ByteString,
    why :: !String
  }
  deriving (Eq, Show)

instance Exception CorruptRecord where
  displayException e =
    unwords
      [ "A record of the mempool in the database, key",
        show (encodeHex e.key),
        "(RecordKey, 0x48) of the default column family, cannot be read:",
        e.why <> ".",
        "The database is damaged: restore it from a backup or sync again."
      ]

-- | The value of a record: a byte of the format (1), the time it entered
-- in seconds (eight bytes, signed), and the transaction as the network
-- sends it.
encodeRecord :: Record -> ByteString
encodeRecord r = runPut $ do
  putWord8 1
  putWord64be (fromIntegral r.time)
  put r.tx

-- | A record from its key and its value, every byte of both: the key must
-- be the id of the transaction of the value.
decodeRecord :: ByteString -> ByteString -> Either CorruptRecord Record
decodeRecord k v = do
  h <- case runGet get k of
    Right (RecordKey h) -> Right h
    Right RecordKeyS -> corrupt "the key has no transaction id"
    Left e -> corrupt ("the key is not 0x48 and a transaction id: " <> e)
  unless (B.length k == 33) $ corrupt "the key is longer than 0x48 and a transaction id"
  r <- either (corrupt . ("the value: " <>)) Right (runGet value v)
  unless (txHash r.tx == h) $
    corrupt ("the value is the transaction " <> show (txHashToHex (txHash r.tx)) <> ", not that of the key")
  Right r
  where
    corrupt :: String -> Either CorruptRecord a
    corrupt why = Left CorruptRecord {key = k, why}
    value :: Get Record
    value = do
      getWord8 >>= \case
        1 -> return ()
        b -> fail ("the byte of the format is " <> show b <> ", not 1")
      time <- fromIntegral <$> getWord64be
      tx <- get
      left <- remaining
      unless (left == 0) $ fail (show left <> " bytes after the transaction")
      return Record {time, tx}

-- | Every record of the database, in the order of their keys. Throws
-- t'CorruptRecord' at the first that cannot be read.
--
-- They are all in memory at once, for the load that judges them: a
-- mempool of 300,000 transactions takes about 100 MB of records for the
-- length of a load, as its view in Redis does when the keeper reads it.
readRecords :: DB -> IO [Record]
readRecords db =
  withIterConfig db Nothing def {upperBound = prefixUpperBound prefix} $ \it -> do
    iterSeek it prefix
    go it []
  where
    prefix = encode RecordKeyS
    go it acc = do
      (entries, more) <- iterChunk it def {chunkPrefix = prefix, chunkEntries = 4096, chunkBytes = 4_194_304}
      rs <- either throwIO return (mapM (uncurry decodeRecord) entries)
      let acc' = reverse rs <> acc
      if more then go it acc' else return (reverse acc')

-- | The record of one transaction, if the database has it. Throws
-- t'CorruptRecord' if it cannot be read.
readRecord :: DB -> TxHash -> IO (Maybe Record)
readRecord db h =
  RocksDB.get db key >>= \case
    Nothing -> return Nothing
    Just v -> either throwIO (return . Just) (decodeRecord key v)
  where
    key = encode (RecordKey h)

-- | The writes of one step of the mempool: what entered, with the time it
-- entered, then what left. A transaction that entered and left in the same
-- step, as one evicted to make room for itself, is not recorded: the
-- writes of a batch are done in order.
changeOps :: [(Tx, Int64)] -> [TxHash] -> [BatchOp]
changeOps entered left =
  [Put (encode (RecordKey (txHash t))) (encodeRecord (Record time t)) | (t, time) <- entered]
    <> [Del (encode (RecordKey h)) | h <- left]

-- | The writes that make the records equal to a mempool, given the ids that
-- they hold: the transactions that they lack are written, and those that
-- the mempool does not have are deleted. A transaction that both have is
-- left as it is: a load judges a record at the time that it holds, so the
-- mempool has the same.
reconcileOps :: HashSet TxHash -> [(Tx, Int64)] -> [BatchOp]
reconcileOps recorded mempool =
  changeOps
    [(t, time) | (t, time) <- mempool, not (HashSet.member (txHash t) recorded)]
    [h | h <- HashSet.toList recorded, not (HashSet.member h held)]
  where
    held = HashSet.fromList (map (txHash . fst) mempool)

-- | What a load judges: the transactions of the view, each with the time
-- that it entered, and the records, each once, the oldest first. A
-- transaction that both have is taken from the records, which are the
-- keeper's own; the view may have it from another keeper, at another
-- time. Of two at the same time, the view's come first, in their order.
--
-- A child can still come before its parent, at the same second: the load
-- judges such a child again after the others.
toJudge :: [(Tx, Int64)] -> [Record] -> [(Int64, Tx)]
toJudge view records = sortOn fst (fromView <> map (\r -> (r.time, r.tx)) records)
  where
    recorded = HashSet.fromList [txHash r.tx | r <- records]
    fromView = [(time, t) | (t, time) <- view, not (HashSet.member (txHash t) recorded)]
