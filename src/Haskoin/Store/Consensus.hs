-- |
-- Module      : Haskoin.Store.Consensus
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Whether the store has refused a block that miners made, and has not yet
-- connected a valid block since: the @consensus@ section of @\/health@
-- ('consensusHealth').
--
-- = Why a refused block is a failure of the health
--
-- Miners spend real work on a block. A block whose header has that work,
-- and whose body breaks a rule of the chain, costs its miner the reward,
-- so miners make valid blocks. When the store refuses one, something went
-- badly wrong: a miner whose software is broken, a split of the network,
-- or a fault in Haskoin itself, which then disagrees with the nodes. In
-- each case the store may no longer follow the chain that the network
-- follows, and its answers may be wrong. So the health check fails, and a
-- load balancer stops sending it requests, until a later block passes
-- every check and is connected: the store and the network agree again.
--
-- A header that fails its proof of work is none of this. Anybody can send
-- one for free, and the node turns it away before it is a block that the
-- store could fetch. Nor is a block that is not what its header commits to
-- (@BLOCK_MUTATED@): those bytes may be a peer's forgery, and the block of
-- that header may come whole from another peer. Nor is a block that is
-- slow, or missing.
--
-- = What clears it
--
-- A block that is connected after the refusal, and that got every check:
-- the scripts too, from a peer of the network. A block that the hybrid
-- rule spares its scripts, or one of the node of @--node-rpc@, which the
-- store takes on its word, does not show that the store and the network
-- agree on every rule, and does not clear it.
--
-- = Where it is kept
--
-- In the database of the store, under one key of the default column
-- family, t'ConsensusKey' (@0x47@): the last refusal, with its hash,
-- height, reason and time, and whether a block cleared it. It is written
-- twice at most for each refusal: when a block is refused
-- ('recordConsensus'), and when a later block clears it. A store reads it
-- when it starts ('loadConsensus'), so a refusal that was not cleared
-- fails @\/health@ from the first answer after a restart, as it did
-- before. A state held by the process alone would let a restart pass the
-- health with nothing resolved.
--
-- A database without the key has no refusal recorded: a new database, an
-- older one, or one that a bootstrap filled, which never refused a block.
-- That is a real absence, and the reason that the key needed no new
-- version of the format of the database: an older store passes over the
-- key, and a newer one reads its absence rightly. A key that is there and
-- cannot be read is a damaged database: the start stops with
-- t'CorruptConsensus', which names the key, rather than take it for no
-- refusal and pass a health check that should fail.
--
-- The key is a record of the store about itself, like its best block: a
-- fold of the tip layer and the settling of its files write and delete
-- the records of blocks, transactions and coins, by their own keys, and
-- never this one.
module Haskoin.Store.Consensus
  ( Consensus (..),
    Refusal (..),
    sound,
    refuse,
    validated,
    consensusHealth,

    -- * In the database
    ConsensusKey (..),
    CorruptConsensus (..),
    noRefusal,
    loadConsensus,
    recordConsensus,
    forgetConsensusOp,
  )
where

import Control.Exception (Exception (..), throwIO)
import Control.Monad (guard, unless)
import Data.Fixed (Fixed (..), Pico)
import Data.Int (Int64)
import Data.Serialize
  ( Get,
    Put,
    Serialize (..),
    encode,
    getWord32be,
    getWord64be,
    getWord8,
    putWord32be,
    putWord64be,
    putWord8,
    remaining,
    runGet,
    runPut,
  )
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Data.Time.Clock (UTCTime, nominalDiffTimeToSeconds, secondsToNominalDiffTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import Database.RocksDB (BatchOp (..), DB)
import Database.RocksDB qualified as R
import Haskoin (BlockHash, BlockHeight)
import Haskoin.Store.Data (ConsensusHealth (..), RefusalHealth (..))

-- | A block that the store refused for breaking a rule of the chain.
data Refusal = Refusal
  { hash :: !BlockHash,
    height :: !BlockHeight,
    -- | the reject string of the node, such as @bad-cb-amount@
    reason :: !Text,
    -- | when the store refused it
    time :: !UTCTime
  }
  deriving (Eq, Show)

-- | What the store knows of its agreement with the network.
data Consensus = Consensus
  { -- | the last block refused for breaking a rule, if any since the
    -- store started, kept after a valid block cleared it
    refused :: !(Maybe Refusal),
    -- | whether a block that got every check was connected since that
    -- refusal
    cleared :: !Bool
  }
  deriving (Eq, Show)

-- | No unresolved refusal: none recorded, or a block that
-- got every check was connected since the last one.
sound :: Consensus -> Bool
sound c = case c.refused of
  Nothing -> True
  Just _ -> c.cleared

-- | A block was refused for breaking a rule: the store is not sound
-- until a block that gets every check is connected.
refuse :: Refusal -> Consensus -> Consensus
refuse r _ = Consensus {refused = Just r, cleared = False}

-- | A block that got every check was connected: the last refusal, if any,
-- is resolved, and kept for the operator to read.
validated :: Consensus -> Consensus
validated c = c {cleared = True}

-- | The @consensus@ section of @\/health@, as the t'ConsensusHealth' that
-- haskoin-store-data defines, so that a client reads it: @sound@, and the
-- last refusal, if any.
consensusHealth :: Consensus -> ConsensusHealth
consensusHealth c =
  ConsensusHealth
    { sound = sound c,
      lastRefusal =
        fmap
          ( \r ->
              RefusalHealth
                { hash = r.hash,
                  height = r.height,
                  reason = r.reason,
                  time = r.time
                }
          )
          c.refused
    }

-- | Of a database that has recorded no refusal: sound.
noRefusal :: Consensus
noRefusal = Consensus {refused = Nothing, cleared = False}

-- | The key of the consensus record in the default column family of the
-- database of the store (see the head of the module).
data ConsensusKey = ConsensusKey
  deriving (Eq, Show)

instance Serialize ConsensusKey where
  -- 0x47
  put ConsensusKey = putWord8 0x47
  get = do
    guard . (== 0x47) =<< getWord8
    return ConsensusKey

-- | The consensus record of a database cannot be read: the database is
-- damaged, and the store does not start. The text names the key and says
-- what is wrong with its value.
newtype CorruptConsensus = CorruptConsensus String
  deriving (Eq, Show)

instance Exception CorruptConsensus where
  displayException (CorruptConsensus why) =
    unwords
      [ "The consensus record of the database, key 0x47 (ConsensusKey) of the",
        "default column family, cannot be read:",
        why <> ".",
        "The database is damaged: restore it from a backup or sync again."
      ]

-- | What the database of the store says of its agreement with the network:
-- 'noRefusal' if it has no consensus record. Throws t'CorruptConsensus' if
-- the record is there and cannot be read.
loadConsensus :: DB -> IO Consensus
loadConsensus db =
  R.get db (encode ConsensusKey) >>= \case
    Nothing -> return noRefusal
    Just bytes -> case runGet getRecord bytes of
      Left why -> throwIO (CorruptConsensus why)
      Right (r, c) -> return Consensus {refused = Just r, cleared = c}

-- | Write what the store knows of its agreement with the network, if it
-- has a refusal to say: nothing is written for 'noRefusal', which the
-- absence of the key already says.
recordConsensus :: DB -> Consensus -> IO ()
recordConsensus db c =
  case c.refused of
    Nothing -> return ()
    Just r -> R.write db [Put (encode ConsensusKey) (runPut (putRecord r c.cleared))]

-- | The write that deletes the consensus record: of a database that a
-- bootstrap fills, which starts with no refusal.
forgetConsensusOp :: BatchOp
forgetConsensusOp = Del (encode ConsensusKey)

-- | The value: whether a block cleared the refusal (one byte, 0 or 1),
-- the hash of the refused block, its height (four bytes), the time of
-- the refusal in seconds since 1970 (eight bytes, signed) and the
-- picoseconds within that second (eight bytes), and the reason in UTF-8
-- with its length first. The time is kept whole, so that the record reads
-- back as it was written.
putRecord :: Refusal -> Bool -> Put
putRecord r c = do
  putWord8 (if c then 1 else 0)
  put r.hash
  putWord32be r.height
  let MkFixed picos = nominalDiffTimeToSeconds (utcTimeToPOSIXSeconds r.time)
      (secs, frac) = picos `divMod` picosPerSecond
  putWord64be (fromIntegral (fromIntegral secs :: Int64))
  putWord64be (fromIntegral frac)
  put (encodeUtf8 r.reason)

-- | The value as 'putRecord' writes it, every byte of it.
getRecord :: Get (Refusal, Bool)
getRecord = do
  c <-
    getWord8 >>= \case
      0 -> return False
      1 -> return True
      b -> fail ("the byte of whether it is cleared is " <> show b)
  hash <- get
  height <- getWord32be
  secs <- fromIntegral <$> getWord64be
  frac <- toInteger <$> getWord64be
  unless (frac < picosPerSecond) $ fail "the picoseconds of the time are a second or more"
  let time =
        posixSecondsToUTCTime
          (secondsToNominalDiffTime (MkFixed (toInteger (secs :: Int64) * picosPerSecond + frac) :: Pico))
  reason <- either (fail . ("the reason is not UTF-8: " <>) . show) return . decodeUtf8' =<< get
  left <- remaining
  unless (left == 0) $ fail (show left <> " bytes are left after the record")
  return (Refusal {hash, height, reason, time}, c)

-- | Picoseconds in a second.
picosPerSecond :: Integer
picosPerSecond = 1000000000000
