-- |
-- Module      : Haskoin.Store.Database.Schema
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The tables of the sediment folder of the store: their names, kinds and
-- sizes, as the library's schema ("Sediment.Schema"), which the store
-- gives the library when it opens or builds a folder. The bytes of each record are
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
-- | @tokens@   | sorted run | kind · 65 bytes (66 bytes)      | CashTokens tables, on   |
-- |            |            |                                 | Bitcoin Cash only       |
-- +------------+------------+---------------------------------+-------------------------+
--
-- The manifest of the folder also holds tags: 'versionTag', 'blockModeTag'
-- and 'leftForGoodTag', which were keys of the RocksDB database.
module Haskoin.Store.Database.Schema
  ( -- * Tables
    Name,
    Schema (..),
    ArraySpec (..),
    SlotSpec (..),
    IndexSpec (..),
    RunSpec (..),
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
    storeVersion,
    versionTag,
    blockModeTag,
    leftForGoodTag,
    mendedTag,
  )
where

import Data.ByteString (ByteString)
import Data.Word (Word32)
import Haskoin.Store.Database.Records
  ( blockRecordSize,
    combineAddresses,
    combineCoins,
    combineTokens,
    tokensKeyLength,
    txRecordSize,
  )
import Haskoin.Store.Settled.Files.Spenders (spenderSize)
import Sediment.Schema
  ( ArraySpec (..),
    IndexSpec (..),
    Name,
    RunSpec (..),
    Schema (..),
    SlotSpec (..),
  )

-- | The tables of a folder, as the library's schema: those of every
-- network, and @tokens@ where the network has CashTokens (the argument).
tables :: Bool -> Schema
tables cashTokens =
  Schema
    { arrays =
        [ ArraySpec {name = blocksName, recordSize = blockRecordSize},
          ArraySpec {name = txsName, recordSize = txRecordSize},
          ArraySpec {name = idsName, recordSize = 32}
        ],
      slots = [SlotSpec {name = spendersName, recordSize = spenderSize, stampSize = spenderStampSize}],
      indexes =
        [ IndexSpec
            { name = txidsName,
              keySize = txidKeySize,
              fingerprint = txidFingerprintSize,
              payload = txNumberSize,
              seeded = True
            }
        ],
      runs =
        [ RunSpec {name = addressesName, keySize = addressesKeySize, combine = combineAddresses},
          RunSpec {name = coinsName, keySize = coinsKeySize, combine = combineCoins}
        ]
          <> [RunSpec {name = tokensName, keySize = tokensKeySize, combine = combineTokens} | cashTokens]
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

-- | Bytes of a key of @txids@: the first 53 bits of a txid
-- ('Haskoin.Store.Database.Records.txidKey').
txidKeySize :: Int
txidKeySize = 7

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

-- | Bytes of a key of @tokens@: kind (1) and 65 bytes (see 'Haskoin.Store.Database.Records.tokensKey').
tokensKeySize :: Int
tokensKeySize = tokensKeyLength

-- | The version of the database that this store writes and reads, the one
-- that the bootstrap records too. A RocksDB database of the same number is
-- told apart by its files, not by its number.
-- Raised when a change of the tables makes older folders unreadable, or
-- wrong ("Haskoin.Store.Database.Version").
storeVersion :: Word32
storeVersion = 34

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

-- | The tag of the places of the blocks that the node wrote somewhere else
-- after the folder recorded them ("Haskoin.Store.Database.Mended"). A
-- folder without it has none.
mendedTag :: ByteString
mendedTag = "mended-places"
