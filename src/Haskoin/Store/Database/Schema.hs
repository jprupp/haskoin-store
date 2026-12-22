-- |
-- Module      : Haskoin.Store.Database.Schema
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The tables of the sediment folder of the store: their names, kinds and
-- sizes, as plain values. The store gives them to the library as its
-- schema when it opens or builds a folder. The bytes of each record are
-- in "Haskoin.Store.Database.Records".
--
-- +------------+------------+---------------------------------+-------------------------+
-- | Table      | Kind       | Key or index                    | Record                  |
-- +============+============+=================================+=========================+
-- | @blocks@   | array      | height                          | 'blockRecordSize' bytes |
-- +------------+------------+---------------------------------+-------------------------+
-- | @txs@      | array      | tx number                       | 'txRecordSize' bytes    |
-- +------------+------------+---------------------------------+-------------------------+
-- | @ids@      | array      | tx number                       | the txid, 32 bytes      |
-- +------------+------------+---------------------------------+-------------------------+
-- | @spenders@ | slots      | output number                   | spender, 8 bytes; the   |
-- |            |            |                                 | stamp is its tx number  |
-- +------------+------------+---------------------------------+-------------------------+
-- | @txids@    | hash index | txid (32 bytes), seeded         | a tx number, 4 bytes    |
-- +------------+------------+---------------------------------+-------------------------+
-- | @addresses@| sorted run | address key · sub (16 bytes)    | balance or history row  |
-- +------------+------------+---------------------------------+-------------------------+
-- | @coins@    | sorted run | address key · ~tx number ·      | unspent output of an    |
-- |            |            | output index (20 bytes)         | address                 |
-- +------------+------------+---------------------------------+-------------------------+
-- | @tokens@   | sorted run | kind · 44 bytes (45 bytes)      | CashTokens tables, on   |
-- |            |            |                                 | Bitcoin Cash only       |
-- +------------+------------+---------------------------------+-------------------------+
--
-- The manifest of the folder also holds tags: 'versionTag', 'blockModeTag'
-- and 'leftForGoodTag', which were keys of the RocksDB database.
module Haskoin.Store.Database.Schema
  ( -- * Tables
    Name,
    Tables (..),
    ArrayTable (..),
    SlotsTable (..),
    IndexTable (..),
    RunTable (..),
    tables,

    -- * Names
    blocksName,
    txsName,
    idsName,
    spendersName,
    txidsName,
    addressesName,
    coinsName,
    tokensName,

    -- * Sizes
    spenderStampSize,
    txidKeySize,
    txidFingerprintSize,
    txNumberSize,
    addressesKeySize,
    coinsKeySize,
    tokensKeySize,

    -- * Tags of the manifest
    versionTag,
    blockModeTag,
    leftForGoodTag,
  )
where

import Data.ByteString (ByteString)
import Haskoin.Store.Database.Records
  ( blockRecordSize,
    combineAddresses,
    combineCoins,
    combineTokens,
    txRecordSize,
  )
import Haskoin.Store.Settled.Files.Spenders (spenderSize)

-- | The name of a table: the first part of the names of its files.
type Name = ByteString

-- | The tables of a folder, by kind, as the library's @Schema@ has them.
data Tables = Tables
  { arrays :: [ArrayTable],
    slots :: [SlotsTable],
    indexes :: [IndexTable],
    runs :: [RunTable]
  }

-- | Records of one size, appended, read by their position.
data ArrayTable = ArrayTable
  { name :: !Name,
    recordSize :: !Int
  }
  deriving stock (Show, Eq)

-- | Records of one size, appended empty and filled once. The stamp is
-- the first bytes of a record, least significant first, all @ff@ for an
-- empty slot.
data SlotsTable = SlotsTable
  { name :: !Name,
    recordSize :: !Int,
    stampSize :: !Int
  }
  deriving stock (Show, Eq)

-- | A hash index: candidates for a key, which the caller confirms.
data IndexTable = IndexTable
  { name :: !Name,
    keySize :: !Int,
    fingerprint :: !Int,
    payload :: !Int,
    -- | whether the key is hashed with the folder's seed first
    seeded :: !Bool
  }
  deriving stock (Show, Eq)

-- | A sorted run: the records of one key combine, older then newer.
data RunTable = RunTable
  { name :: !Name,
    keySize :: !Int,
    -- | key, older, newer; an empty result means the key is gone;
    -- associative
    combine :: ByteString -> ByteString -> ByteString -> ByteString
  }

-- | The tables of a folder: those of every network, and @tokens@ where
-- the network has CashTokens (the argument).
tables :: Bool -> Tables
tables cashTokens =
  Tables
    { arrays =
        [ ArrayTable {name = blocksName, recordSize = blockRecordSize},
          ArrayTable {name = txsName, recordSize = txRecordSize},
          ArrayTable {name = idsName, recordSize = 32}
        ],
      slots = [SlotsTable {name = spendersName, recordSize = spenderSize, stampSize = spenderStampSize}],
      indexes =
        [ IndexTable
            { name = txidsName,
              keySize = txidKeySize,
              fingerprint = txidFingerprintSize,
              payload = txNumberSize,
              seeded = True
            }
        ],
      runs =
        [ RunTable {name = addressesName, keySize = addressesKeySize, combine = combineAddresses},
          RunTable {name = coinsName, keySize = coinsKeySize, combine = combineCoins}
        ]
          <> [RunTable {name = tokensName, keySize = tokensKeySize, combine = combineTokens} | cashTokens]
    }

-- | The blocks of the main chain, by height.
blocksName :: Name
blocksName = "blocks"

-- | Where each transaction is in its block, by tx number.
txsName :: Name
txsName = "txs"

-- | The txid of each transaction, by tx number.
idsName :: Name
idsName = "ids"

-- | The spender of each output, by output number.
spendersName :: Name
spendersName = "spenders"

-- | The tx number of a txid.
txidsName :: Name
txidsName = "txids"

-- | Balances and history rows of the addresses.
addressesName :: Name
addressesName = "addresses"

-- | Unspent outputs of the addresses.
coinsName :: Name
coinsName = "coins"

-- | Token balances, holders, and the transactions and unspent outputs of
-- each category.
tokensName :: Name
tokensName = "tokens"

-- | Bytes of the stamp of a spender: its tx number, the first 4 bytes.
spenderStampSize :: Int
spenderStampSize = 4

-- | Bytes of a key of @txids@: a txid.
txidKeySize :: Int
txidKeySize = 32

-- | Bytes of the fingerprint that @txids@ keeps of a key.
txidFingerprintSize :: Int
txidFingerprintSize = 2

-- | Bytes of a tx number, the payload of @txids@.
txNumberSize :: Int
txNumberSize = 4

-- | Bytes of a key of @addresses@: address key (12) and sub (4).
addressesKeySize :: Int
addressesKeySize = 16

-- | Bytes of a key of @coins@: address key (12), ~tx number (4), output
-- index (4).
coinsKeySize :: Int
coinsKeySize = 20

-- | Bytes of a key of @tokens@: kind (1) and 44 bytes.
tokensKeySize :: Int
tokensKeySize = 45

-- | The tag of the version of the store's data: was @VersionKey@.
versionTag :: ByteString
versionTag = "store-version"

-- | The tag of where the store reads the node's files: was
-- @BlockModeKey@. Set at the build.
blockModeTag :: ByteString
blockModeTag = "block-mode"

-- | The tag of the first block file of the node that is not left for
-- good: was @LeftForGoodKey@. Written at each fold.
leftForGoodTag :: ByteString
leftForGoodTag = "left-for-good"
