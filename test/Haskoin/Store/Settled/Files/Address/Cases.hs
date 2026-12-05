{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Address records written out by hand, each as its bytes in hex and as
-- what it holds, and generated ones: for the tests of the record, of
-- its builder, of its lookup and of the join of two records.
--
-- Nothing here comes from the code under test. The numbers of variable
-- length are worked out in the comments: a number is cut in groups of 7
-- bits, most significant group first, and every byte but the last has
-- its high bit set.
module Haskoin.Store.Settled.Files.Address.Cases
  ( -- * An address that was paid once and spent once
    spentOnce,
    spentOnceBytes,

    -- * An address with two unspent outputs
    twoUnspent,
    twoUnspentBytes,

    -- * Its record in a recent file, and the two joined
    recentSpend,
    recentSpendBytes,
    joined,
    joinedBytes,

    -- * Generated records
    addressDatas,
    histories,
    outputLists,

    -- * The records of a bucket of the first build
    fundingRecord,
    withRest,
    restOf,
    markedFunding,
    historyRecord,
    spentOnceFunding,
    spentOnceHistory,
    threeFundings,
    threeFundingsMarked,
    oneHistory,
    BucketAddress (..),
    bucketAddresses,
    isUnspentPlace,
    bucketFundings,
    bucketHistories,
  )
where

import Data.Bits (complement, shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.List (sort, sortOn)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Files.Address.Record (AddressData (..), Kind (..), Output (..))
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..))
import Test.QuickCheck (Gen, arbitrary, choose, chooseInt, elements, frequency, listOf, vectorOf)

-- | An address that transaction 200 paid 150,000 satoshis, and that
-- transaction 300 spent: the most common kind.
spentOnce :: AddressData
spentOnce =
  AddressData
    { key = "aabbccddeeff001122334455",
      received = 150000,
      history = VU.fromList [300, 200],
      unspent = VU.empty,
      spent = VU.empty
    }

-- | The 23 bytes of 'spentOnce' in a base file.
spentOnceBytes :: ByteString
spentOnceBytes =
  foldMap
    hex
    [ "aabbccddeeff001122334455",
      -- 10 bytes follow
      "0a",
      -- 2 transactions, no unspent output
      "02" <> "00",
      -- 150,000 = 9 × 16,384 + 19 × 128 + 112: the groups 09, 13 and 70
      "899370",
      -- no balance, as there is no unspent output. The history: 300 =
      -- 0x12c, then 100 less
      "0000012c" <> "64"
    ]

-- | An address that received 25,000 satoshis in transaction 5, 5,000 in
-- transaction 900, which also spent the first output, and 70,000 in
-- transaction 1,000.
twoUnspent :: AddressData
twoUnspent =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 100000,
      history = VU.fromList [1000, 900, 5],
      unspent = VU.fromList [Output 1000 3 70000, Output 900 0 5000],
      spent = VU.empty
    }

-- | The 60 bytes of 'twoUnspent' in a base file.
twoUnspentBytes :: ByteString
twoUnspentBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      -- 47 bytes follow: 8 of numbers, 32 of outputs, 7 of history
      "2f",
      -- 3 transactions, 2 unspent outputs
      "03" <> "02",
      -- 100,000 = 6 × 16,384 + 13 × 128 + 32: the groups 06, 0d and 20
      "868d20",
      -- the balance, 75,000 = 4 × 16,384 + 73 × 128 + 120: 04, 49 and 78
      "84c978",
      -- output 3 of the block of transaction 1,000 = 0x3e8: 70,000 =
      -- 0x11170
      "000003e8" <> "00000003" <> "0000000000011170",
      -- output 0 of the block of transaction 900 = 0x384: 5,000 = 0x1388
      "00000384" <> "00000000" <> "0000000000001388",
      -- the history: 1,000, then 100 less, then 895 = 6 × 128 + 127 less
      "000003e8" <> "64" <> "867f"
    ]

-- | The record of the address of 'twoUnspent' in a recent file: after the
-- base was written, transaction 2,000 spent its output of transaction
-- 900.
recentSpend :: AddressData
recentSpend =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 0,
      history = VU.fromList [2000],
      unspent = VU.empty,
      spent = VU.fromList [Output 900 0 5000]
    }

-- | The 39 bytes of 'recentSpend' in a recent file.
recentSpendBytes :: ByteString
recentSpendBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      -- 26 bytes follow: 6 of numbers, 16 of one output, 4 of history
      "1a",
      -- 1 transaction, no unspent output, nothing received
      "01" <> "00" <> "00",
      -- 1 output of the base is spent: 5,000 = 39 × 128 + 8
      "01" <> "a708",
      "00000384" <> "00000000" <> "0000000000001388",
      -- the history: 2,000 = 0x7d0
      "000007d0"
    ]

-- | What 'twoUnspent' and 'recentSpend' say together.
joined :: AddressData
joined =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 100000,
      history = VU.fromList [2000, 1000, 900, 5],
      unspent = VU.fromList [Output 1000 3 70000],
      spent = VU.empty
    }

-- | The 46 bytes of 'joined' in a base file.
joinedBytes :: ByteString
joinedBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      -- 33 bytes follow: 8 of numbers, 16 of one output, 9 of history
      "21",
      "04" <> "01",
      "868d20",
      -- the balance, 70,000 = 4 × 16,384 + 34 × 128 + 112: 04, 22 and 70
      "84a270",
      "000003e8" <> "00000003" <> "0000000000011170",
      -- the history: 2,000, then 1,000 = 7 × 128 + 104 less, 100 less and
      -- 895 less
      "000007d0" <> "8768" <> "64" <> "867f"
    ]

-- | Records of a kind of file: a history of a few transactions, or of up
-- to 3,000, which is three blocks, and outputs in their order. A record
-- of the base has no spent output.
addressDatas :: Kind -> Gen AddressData
addressDatas kind = do
  key <- AddressKey . SBS.pack <$> vectorOf 12 arbitrary
  received <- arbitrary
  history <- histories
  unspent <- outputLists
  spent <- if kind == Recent then outputLists else pure VU.empty
  pure AddressData {key, received, history, unspent, spent}

-- | Histories, newest first: a few transactions, or up to 3,000. The
-- numbers are a few apart, or millions.
histories :: Gen (VU.Vector Word32)
histories = do
  count <- frequency [(6, chooseInt (1, 5)), (1, chooseInt (1000, 1100)), (1, chooseInt (1, 3000))]
  steps <- vectorOf count (frequency [(5, choose (1, 200)), (2, choose (1, 30000)), (1, choose (1, 1000000))])
  pure (VU.fromList (reverse (scanl1 (+) steps)))

-- | Lists of outputs in the order of an address record: by falling
-- transaction number, and those of one transaction by rising position.
outputLists :: Gen (VU.Vector Output)
outputLists = do
  places <- Set.toList . Set.fromList <$> listOf ((,) <$> choose (0, 50) <*> choose (0, 5))
  amounts <- vectorOf (length places) (choose (0, 2100000000000000))
  pure (VU.fromList [Output tx position amount | ((tx, position), amount) <- zip (sortOn (\(tx, position) -> (Down tx, position)) places) amounts])

-- | A funding record of a bucket, 48 bytes: the key in hex, the
-- transaction number, the position of the output in its block, and the
-- amount, then the rest of the hash of the script ('withRest').
fundingRecord :: Text -> Word32 -> Word32 -> Word64 -> ByteString
fundingRecord key tx position amount =
  withRest (hex key <> BL.toStrict (toLazyByteString (word32BE tx <> word32BE position <> word64BE amount)))

-- | The first 28 bytes of a funding record with the 20 of the rest of the
-- hash of its script after them: in these cases, the first 20 bytes of
-- the key twice. Each key has one script, as a chain has, unless a case
-- says otherwise.
withRest :: ByteString -> ByteString
withRest record = record <> restOf (BS.take 12 record)

-- | The rest of the hash of the one script of a key, in these cases.
restOf :: ByteString -> ByteString
restOf key = BS.take 20 (key <> key)

-- | The same record with the mark of an unspent output: the most
-- significant bit of its amount, which is bit 63.
markedFunding :: Text -> Word32 -> Word32 -> Word64 -> ByteString
markedFunding key tx position amount = fundingRecord key tx position (amount .|. 1 `shiftL` 63)

-- | A history record of a bucket, 16 bytes: the key in hex, and the
-- transaction number.
historyRecord :: Text -> Word32 -> ByteString
historyRecord key tx = hex key <> BL.toStrict (toLazyByteString (word32BE tx))

-- | The funding record of 'spentOnce': output 1 of the block of
-- transaction 200 = 0xc8 pays 150,000 = 0x249f0.
spentOnceFunding :: ByteString
spentOnceFunding = withRest (hex ("aabbccddeeff001122334455" <> "000000c8" <> "00000001" <> "00000000000249f0"))

-- | A history record of 'spentOnce': an input of transaction 300 = 0x12c.
spentOnceHistory :: ByteString
spentOnceHistory = hex ("aabbccddeeff001122334455" <> "0000012c")

-- | The funding records of 'twoUnspent', sorted: 25,000 = 0x61a8 in
-- transaction 5, 5,000 = 0x1388 in transaction 900 = 0x384, and 70,000 =
-- 0x11170 in transaction 1,000 = 0x3e8.
threeFundings :: ByteString
threeFundings =
  foldMap
    (withRest . hex)
    [ "0102030405060708090a0b0c" <> "00000005" <> "00000009" <> "00000000000061a8",
      "0102030405060708090a0b0c" <> "00000384" <> "00000000" <> "0000000000001388",
      "0102030405060708090a0b0c" <> "000003e8" <> "00000003" <> "0000000000011170"
    ]

-- | The same records with the marks of 'twoUnspent': the outputs of
-- transactions 900 and 1,000 are unspent, so the first byte of their
-- amount is 80.
threeFundingsMarked :: ByteString
threeFundingsMarked =
  foldMap
    (withRest . hex)
    [ "0102030405060708090a0b0c" <> "00000005" <> "00000009" <> "00000000000061a8",
      "0102030405060708090a0b0c" <> "00000384" <> "00000000" <> "8000000000001388",
      "0102030405060708090a0b0c" <> "000003e8" <> "00000003" <> "8000000000011170"
    ]

-- | The history record of 'twoUnspent': an input of transaction 900
-- spends the output of transaction 5.
oneHistory :: ByteString
oneHistory = hex ("0102030405060708090a0b0c" <> "00000384")

-- | An address of a generated bucket: its key, the outputs that pay it,
-- by rising transaction and position, and the transaction of each input
-- that spends from it, rising, some of them several times. With
-- @twoScripts@, every other funding record has another rest of the hash
-- of its script: two scripts share the key.
data BucketAddress = BucketAddress
  { key :: ByteString,
    funded :: [(Word32, Word32, Word64)],
    spending :: [Word32],
    twoScripts :: Bool
  }
  deriving (Eq, Show)

-- | Whether a generated output is unspent: a rule on its transaction
-- and its position, so that a test and the marks of the records say the
-- same with no table.
isUnspentPlace :: Word32 -> Word32 -> Bool
isUnspentPlace tx position = (tx + position) `mod` 3 == 0

-- | The addresses of a bucket, by rising key: up to 6, with keys that
-- often share their first bytes. Most have a few outputs and inputs,
-- and some have up to 1,500, which is more than a block of a history.
-- The transaction numbers are close, so one transaction often pays an
-- address twice, or pays it and spends from it.
bucketAddresses :: Gen [BucketAddress]
bucketAddresses = do
  count <- chooseInt (0, 6)
  keys <- Set.toList . Set.fromList <$> vectorOf count (BS.pack <$> vectorOf 12 (elements [0, 1, 255]))
  mapM address keys
  where
    address key = do
      size <- frequency [(12, chooseInt (1, 4)), (1, chooseInt (1000, 1500))]
      places <- Set.toList . Set.fromList <$> vectorOf size ((,) <$> choose (0, fromIntegral (3 * size)) <*> choose (0, 3))
      amounts <- vectorOf (length places) (frequency [(4, choose (0, 100000)), (1, choose (0, 2100000000000000))])
      spends <- frequency [(1, pure 0), (2, chooseInt (0, 2 * size))]
      spending <- sort <$> vectorOf spends (choose (0, fromIntegral (3 * size)))
      twoScripts <- frequency [(5, pure False), (1, pure True)]
      let funded = [(tx, position, amount) | ((tx, position), amount) <- zip places amounts]
      pure BucketAddress {key, funded, spending, twoScripts}

-- | The funding records of generated addresses, as a sorted bucket has
-- them. With marks, an output that 'isUnspentPlace' accepts has the
-- most significant bit of its amount set.
bucketFundings :: Bool -> [BucketAddress] -> ByteString
bucketFundings marks addresses =
  BS.concat
    [ address.key
        <> BL.toStrict (toLazyByteString (word32BE tx <> word32BE position <> word64BE (marked tx position amount)))
        <> (if address.twoScripts && odd rank then BS.map complement else id) (restOf address.key)
    | address <- addresses,
      (rank, (tx, position, amount)) <- zip [0 :: Int ..] address.funded
    ]
  where
    marked tx position amount = if marks && isUnspentPlace tx position then amount .|. 1 `shiftL` 63 else amount

-- | The history records of generated addresses, as a sorted bucket has
-- them.
bucketHistories :: [BucketAddress] -> ByteString
bucketHistories addresses = BS.concat [address.key <> BL.toStrict (toLazyByteString (word32BE tx)) | address <- addresses, tx <- address.spending]
