-- |
-- Module      : Haskoin.Store.Validate.State
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the database keeps for the validation of blocks
-- ("Haskoin.Store.Validate", @docs\/validation.md@), beside the chain: five
-- kinds of keys of the default column family, all of this module, so that
-- nothing else of the schema changes.
--
-- +------+------------------+-----------------------------------------------+
-- | Byte | Key              | Value                                         |
-- +======+==================+===============================================+
-- | 0x40 | t'ChainStateKey' | what the rules carry from a block to its      |
-- |      |                  | child: the state of the size limit (ABLA)     |
-- +------+------------------+-----------------------------------------------+
-- | 0x41 | t'InvalidKey'    | t'InvalidVal': a block that failed, with the  |
-- |      |                  | reject string of the node                     |
-- +------+------------------+-----------------------------------------------+
-- | 0x42 | t'ValidatedKey'  | t'Validated': from which height this database |
-- |      |                  | validated its chain, at each level            |
-- +------+------------------+-----------------------------------------------+
-- | 0x43 | t'FormerTipsKey' | the tips that the store left for a branch     |
-- |      |                  | with more work, to go back to if it fails     |
-- +------+------------------+-----------------------------------------------+
-- | 0x44 | t'CoinHashKey'   | the running hash of the coin set at the best  |
-- |      |                  | block, for a store that carries it            |
-- +------+------------------+-----------------------------------------------+
--
-- = Why a state for each block
--
-- On Bitcoin Cash the size limit of a block comes from the sizes of the
-- blocks before it (the adaptive block size limit), and it cannot be
-- worked out backwards. So the state after each block is kept under the
-- hash of that block, 25 bytes: a store that starts again reads the state
-- of its best block, and a reorganisation that goes back to a block finds
-- the state of that block where it was left. On Bitcoin the rules carry
-- nothing, and the value is one byte.
--
-- A database that has blocks and no state, one written before the store
-- validated, works the state out again from the sizes of its blocks
-- ('recoverChainState'): the size of every block is in the database, and
-- the state at the anchor of each network is a constant of haskoin-core.
--
-- = Why the hash of the coins is kept once
--
-- The running hash of the coin set (MuHash3072 on Bitcoin, 769 bytes) is
-- kept for the best block alone. Undoing a block carries it back
-- ('Haskoin.Validation.undoBlockState'), so no other copy is needed.
module Haskoin.Store.Validate.State
  ( -- * The state of the rules after each block
    ChainStateKey (..),
    ChainStateVal (..),
    getChainStateVal,
    chainStateOp,
    recoverChainState,

    -- * Blocks that failed
    InvalidKey (..),
    InvalidVal (..),
    getInvalid,
    listInvalid,
    invalidOp,
    forgetInvalidOp,

    -- * What this database validated
    ValidatedKey (..),
    Validated (..),
    nothingValidated,
    noteConnected,
    noteReverted,
    getValidated,
    validatedOp,

    -- * Tips left behind
    FormerTipsKey (..),
    getFormerTips,
    formerTipsOp,

    -- * The hash of the coin set
    CoinHashKey (..),
    UtxoHashBytes,
    getCoinHash,
    coinHashOp,
    dropCoinHashOp,
  )
where

import Control.Monad (guard)
import Data.ByteString (ByteString)
import Data.Maybe (fromMaybe)
import Data.Serialize
  ( Serialize (..),
    getWord32be,
    getWord64be,
    getWord8,
    putWord32be,
    putWord64be,
    putWord8,
  )
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Data.Word (Word64)
import Database.RocksDB (BatchOp)
import Database.RocksDB.Query (Key, KeyValue, deleteOp, insertOp, matchingAsList, retrieve)
import Haskoin (BlockHash, BlockHeight, BlockHeader (..), ChainFamily (..), Network (..), headerHash)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Validation
  ( ChainState,
    ValidationLevel (..),
    anchorHeight,
    anchorParentHeight,
    anchorState,
    chainStateAbla,
    chainStateFromAbla,
    genesisState,
  )
import Haskoin.Validation.BitcoinCashNode.Abla (AblaState (..), blockAblaState)

-- | Key of the state of the rules after a block.
newtype ChainStateKey = ChainStateKey BlockHash
  deriving (Eq, Show)

instance Serialize ChainStateKey where
  -- 0x40 · BlockHash
  put (ChainStateKey h) = putWord8 0x40 >> put h
  get = do
    guard . (== 0x40) =<< getWord8
    ChainStateKey <$> get

-- | What the rules carry from a block to its child, without the hash of
-- the coins: on Bitcoin Cash the state of the adaptive block size limit,
-- if the algorithm has started; nothing on Bitcoin.
newtype ChainStateVal = ChainStateVal (Maybe AblaState)
  deriving (Eq, Show)

instance Serialize ChainStateVal where
  put (ChainStateVal Nothing) = putWord8 0
  put (ChainStateVal (Just s)) = do
    putWord8 1
    putWord64be s.blockSize
    putWord64be s.controlBlockSize
    putWord64be s.elasticBufferSize
  get =
    getWord8 >>= \case
      0 -> return (ChainStateVal Nothing)
      1 -> ChainStateVal . Just <$> (AblaState <$> getWord64be <*> getWord64be <*> getWord64be)
      _ -> fail "not the state of a chain"

instance Key ChainStateKey

instance KeyValue ChainStateKey ChainStateVal

-- | The state kept after a block, if the database has it.
getChainStateVal :: DatabaseReader -> BlockHash -> IO (Maybe ChainState)
getChainStateVal r h = fmap (\(ChainStateVal s) -> chainStateFromAbla s) <$> retrieve r.db (ChainStateKey h)

-- | The write of the state after a block, without its hash of the coins.
chainStateOp :: BlockHash -> ChainState -> BatchOp
chainStateOp h st = insertOp (ChainStateKey h) (ChainStateVal (chainStateAbla st))

-- | The state after a block of the database, for a database that does not
-- have it: one that an older store wrote, which kept none.
--
-- It goes down the chain from the block to the first block whose state is
-- known: one that has its state in the database, the parent of the anchor
-- of the network ('anchorState'), or the genesis block ('genesisState').
-- Then it comes back up with the size of each block, which the database
-- has, as the node does when it connects them ('blockAblaState'). On
-- Bitcoin the state holds nothing, and no block is read.
--
-- 'Left' if a block of the way is not in the database, or if the walk
-- reaches the parent of the anchor of a network whose state there
-- haskoin-core does not know: such a database is synced again from the
-- start.
recoverChainState :: DatabaseReader -> BlockData -> IO (Either String ChainState)
recoverChainState r top
  | r.net.chain /= BitcoinCash = return (Right (chainStateFromAbla Nothing))
  | otherwise = down top []
  where
    net = r.net
    down b sizes =
      getChainStateVal r (headerHash b.header) >>= \case
        Just st -> return (Right (up st sizes))
        Nothing
          | b.height == 0 -> return (Right (up (genesisState net) sizes))
          | b.height == anchorParentHeight net && anchorHeight net > 0 -> case anchorState net of
              Just st -> return (Right (up st sizes))
              Nothing -> return (Left "the state of the size limit at the anchor of this network is not known")
          | otherwise ->
              Q.getBlock r b.header.prev >>= \case
                Nothing -> return (Left "a block of the chain is not in the database")
                Just p -> down p ((b.height, fromIntegral b.size) : sizes)
    up st sizes =
      chainStateFromAbla (foldl (\s (h, size) -> blockAblaState net h s size) (chainStateAbla st) sizes)

-- | Key of a block that failed validation.
data InvalidKey
  = InvalidKey !BlockHash
  | -- | short key that matches every such block
    InvalidKeyS
  deriving (Eq, Show)

instance Serialize InvalidKey where
  -- 0x41 · BlockHash
  put (InvalidKey h) = putWord8 0x41 >> put h
  -- 0x41
  put InvalidKeyS = putWord8 0x41
  get = do
    guard . (== 0x41) =<< getWord8
    InvalidKey <$> get

-- | What is kept of a block that failed: its height, the reject string of
-- the node for it, and when it failed, in seconds since 1970.
data InvalidVal = InvalidVal
  { height :: !BlockHeight,
    reason :: !Text,
    time :: !Word64
  }
  deriving (Eq, Show)

instance Serialize InvalidVal where
  put v = do
    putWord32be v.height
    putWord64be v.time
    put (encodeUtf8 v.reason)
  get = do
    height <- getWord32be
    time <- getWord64be
    reason <- decodeUtf8Lenient <$> get
    return InvalidVal {height, reason, time}

instance Key InvalidKey

instance KeyValue InvalidKey InvalidVal

-- | Whether a block failed validation before, and why.
getInvalid :: DatabaseReader -> BlockHash -> IO (Maybe InvalidVal)
getInvalid r h = retrieve r.db (InvalidKey h)

-- | Every block that failed validation.
listInvalid :: DatabaseReader -> IO [(BlockHash, InvalidVal)]
listInvalid r = do
  found <- matchingAsList r.db InvalidKeyS
  return [(h, v) | (InvalidKey h, v) <- found]

-- | The write that marks a block as failed.
invalidOp :: BlockHash -> InvalidVal -> BatchOp
invalidOp h = insertOp (InvalidKey h)

-- | The write that takes the mark off a block.
forgetInvalidOp :: BlockHash -> BatchOp
forgetInvalidOp h = deleteOp (InvalidKey h)

-- | Key of what this database validated.
data ValidatedKey = ValidatedKey
  deriving (Eq, Show)

instance Serialize ValidatedKey where
  -- 0x42
  put ValidatedKey = putWord8 0x42
  get = do
    guard . (== 0x42) =<< getWord8
    return ValidatedKey

-- | From which height this database validated the chain that it holds, at
-- each level of 'ValidationLevel': every block from that height to the
-- best block went through validation by this database at that level or a
-- stronger one. 'Nothing' if the best block did not.
--
-- A block that an older store imported was not validated at all. A block
-- under more than 100 blocks of work when it was imported had every rule
-- applied but its scripts ('AllButScripts'), and one below the anchor of
-- its network its coins alone ('CoinsOnly').
data Validated = Validated
  { -- | the coins: every input spent a coin that was there
    coins :: !(Maybe BlockHeight),
    -- | every rule that runs no script
    rules :: !(Maybe BlockHeight),
    -- | every rule, the scripts too
    scripts :: !(Maybe BlockHeight)
  }
  deriving (Eq, Show)

instance Serialize Validated where
  put v = mapM_ put [v.coins, v.rules, v.scripts]
  get = do
    coins <- get
    rules <- get
    scripts <- get
    return Validated {coins, rules, scripts}

instance Key ValidatedKey

instance KeyValue ValidatedKey Validated

-- | Of a database that validated none of its blocks.
nothingValidated :: Validated
nothingValidated = Validated Nothing Nothing Nothing

-- | A block of this height was connected at this level. Each level that
-- the block reached goes on from where it was, or starts at this block;
-- each level that it did not reach is broken, and has no height.
noteConnected :: ValidationLevel -> BlockHeight -> Validated -> Validated
noteConnected level height v =
  Validated
    { coins = reach CoinsOnly v.coins,
      rules = reach AllButScripts v.rules,
      scripts = reach AllRules v.scripts
    }
  where
    reach need from
      | level >= need = Just (min height (fromMaybe height from))
      | otherwise = Nothing

-- | The block of this height was taken out. A level that started at this
-- block or above it has no block left.
noteReverted :: BlockHeight -> Validated -> Validated
noteReverted height v =
  Validated {coins = keep v.coins, rules = keep v.rules, scripts = keep v.scripts}
  where
    keep from = from >>= \h -> if h >= height then Nothing else Just h

-- | What this database validated.
getValidated :: DatabaseReader -> IO Validated
getValidated r = fromMaybe nothingValidated <$> retrieve r.db ValidatedKey

-- | The write of what this database validated.
validatedOp :: Validated -> BatchOp
validatedOp = insertOp ValidatedKey

-- | Key of the tips that the store left for another branch.
data FormerTipsKey = FormerTipsKey
  deriving (Eq, Show)

instance Serialize FormerTipsKey where
  -- 0x43
  put FormerTipsKey = putWord8 0x43
  get = do
    guard . (== 0x43) =<< getWord8
    return FormerTipsKey

instance Key FormerTipsKey

instance KeyValue FormerTipsKey [BlockHash]

-- | The best blocks that the store had when it left their branch for one
-- with more work, oldest first.
getFormerTips :: DatabaseReader -> IO [BlockHash]
getFormerTips r = fromMaybe [] <$> retrieve r.db FormerTipsKey

-- | The write of the tips left behind.
formerTipsOp :: [BlockHash] -> BatchOp
formerTipsOp = insertOp FormerTipsKey

-- | Key of the running hash of the coin set.
data CoinHashKey = CoinHashKey
  deriving (Eq, Show)

instance Serialize CoinHashKey where
  -- 0x44
  put CoinHashKey = putWord8 0x44
  get = do
    guard . (== 0x44) =<< getWord8
    return CoinHashKey

instance Key CoinHashKey

-- | The block after which the hash is that of the coin set, and the hash,
-- serialised.
instance KeyValue CoinHashKey (BlockHash, UtxoHashBytes)

-- | A 'Haskoin.Validation.UtxoHash' as its bytes.
type UtxoHashBytes = ByteString

-- | The running hash of the coin set and the block that it is the hash
-- after, as the store last wrote them.
getCoinHash :: DatabaseReader -> IO (Maybe (BlockHash, UtxoHashBytes))
getCoinHash r = retrieve r.db CoinHashKey

-- | The write of the hash of the coin set after a block.
coinHashOp :: BlockHash -> UtxoHashBytes -> BatchOp
coinHashOp h bytes = insertOp CoinHashKey (h, bytes)

-- | The write that drops the hash: of a store that no longer carries it.
dropCoinHashOp :: BatchOp
dropCoinHashOp = deleteOp CoinHashKey
