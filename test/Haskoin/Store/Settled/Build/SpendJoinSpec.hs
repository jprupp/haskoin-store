{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The join of spend records with the transactions of a range, on a
-- range that is made up here. Each case is asked of the rules in
-- Haskell and of the kernel in C, which must answer the same.
--
-- The range has three blocks, from height 500:
--
-- > block  transaction  start of id        outputs  ranks of its outputs
-- > 500    0            aa00000000000001   2        0, 1
-- > 500    1            bb00000000000002   0
-- > 500    2            cc00000000000003   3        2, 3, 4
-- > 501    3            dd00000000000004   1        5
-- > 502    4            aa00000000000001   2        6, 7
-- > 502    5            ff00000000000006   1        8
--
-- Transactions 0 and 4 have the same start of id, in two blocks. The
-- chain has 1,000 transactions.
module Haskoin.Store.Settled.Build.SpendJoinSpec (spec) where

import Control.Monad (forM_)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Store.Settled.Build.SpendJoin
import Haskoin.Store.Settled.Build.SpendJoinRules
import Haskoin.Store.Settled.Files.Spenders (Spender (..))
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix, SpendRecord (..), TxPlace (..))
import Test.Hspec

-- | A join of a whole range: the rules, or the kernel.
type Join =
  RangeBlocks ->
  Word32 ->
  VS.Vector IdPrefix ->
  VS.Vector TxPlace ->
  VS.Vector SpendRecord ->
  Either RangeError (VS.Vector Spender)

spec :: Spec
spec =
  forM_
    [("rangeSpenders, the rules", rangeSpenders), ("kernelSpenders, the kernel", kernelSpenders)]
    $ \(name, join) ->
      describe name $ do
        placesSpec join
        refusalsSpec join
        twinsSpec join
        layoutSpec join

-- | The blocks of the range of the head of the module.
blocks :: RangeBlocks
blocks = RangeBlocks 500 (VS.fromList [0, 3, 4, 6]) (VS.fromList [0, 5, 6, 9])

ids :: [IdPrefix]
ids =
  [ "aa00000000000001",
    "bb00000000000002",
    "cc00000000000003",
    "dd00000000000004",
    "aa00000000000001",
    "ff00000000000006"
  ]

-- | The position of the first output of each transaction in its block.
-- The offsets of the transactions are not read.
places :: [TxPlace]
places = [TxPlace 81 0, TxPlace 200 2, TxPlace 300 2, TxPlace 81 0, TxPlace 81 0, TxPlace 200 2]

-- | The join of these records with the range of the head of the module:
-- the transaction of the spender of each output.
joined :: Join -> [SpendRecord] -> Either RangeError [Word32]
joined join spends = map (.tx) <$> joinedWhole join spends

-- | The join of these records with the range of the head of the module:
-- the spender of each output, with its input.
joinedWhole :: Join -> [SpendRecord] -> Either RangeError [Spender]
joinedWhole join spends = VS.toList <$> join blocks 1000 (VS.fromList ids) (VS.fromList places) (VS.fromList spends)

-- | A spend record by input 0 of its spender.
spend :: IdPrefix -> Word32 -> Word32 -> Word32 -> SpendRecord
spend txid height output spender = SpendRecord txid height output spender 0

-- | No spender: ffffffff.
none :: Word32
none = 0xffffffff

placesSpec :: Join -> Spec
placesSpec join = describe "the spenders" $ do
  it
    "gives each output the number of the transaction of the record that names it, and ffffffff to an output that no \
    \record names"
    $ joined
      join
      [ spend "aa00000000000001" 500 1 700,
        spend "cc00000000000003" 500 0 701,
        spend "dd00000000000004" 501 0 702,
        spend "ff00000000000006" 502 0 703
      ]
      `shouldBe` Right [none, 700, 701, none, none, 702, none, none, 703]
  it "gives each output the index of the input that spends it, and ffffffff to an output that no record names" $
    joinedWhole join [SpendRecord "aa00000000000001" 500 1 700 3, SpendRecord "dd00000000000004" 501 0 702 0]
      `shouldBe` Right
        [unspent, Spender 700 3, unspent, unspent, unspent, Spender 702 0, unspent, unspent, unspent]
  it "gives every output ffffffff when there is no record" $
    joined join [] `shouldBe` Right [none, none, none, none, none, none, none, none, none]
  it
    "tells two transactions with the same start of id apart by the height of the record: output 1 of the one of block \
    \502 has rank 7, and of the one of block 500 rank 1"
    $ joined join [spend "aa00000000000001" 502 1 800, spend "aa00000000000001" 500 1 801]
      `shouldBe` Right [none, 801, none, none, none, none, none, 800, none]
  it "places 40 records of the 40 outputs of one transaction, whatever their order" $
    -- The record of output N has the spender 100 + N, and the records
    -- come from the last output to the first
    (map (.tx) . VS.toList <$> wideJoin join [byOutput output | output <- [39, 38 .. 0]])
      `shouldBe` Right [100 .. 139]
  it "skips a block of no transaction between two others, and refuses a record that names a height of it" $ do
    -- block 500 of transactions aa (2 outputs) and bb (1), block 501 of
    -- none, block 502 of cc (1): the outputs of ranks 0 to 3
    let gap = RangeBlocks 500 (VS.fromList [0, 2, 2, 3]) (VS.fromList [0, 3, 3, 4])
        starts = VS.fromList ["aa00000000000001", "bb00000000000002", "cc00000000000003"]
        at = VS.fromList [TxPlace 81 0, TxPlace 200 2, TxPlace 81 0]
        gapJoin = fmap (map (.tx) . VS.toList) . join gap 1000 starts at . VS.fromList
    gapJoin [spend "cc00000000000003" 502 0 700, spend "bb00000000000002" 500 0 701]
      `shouldBe` Right [none, none, 701, 700]
    gapJoin [spend "aa00000000000001" 501 0 700] `shouldBe` Left (Stopped 0 (Refused NoTransaction))
  it "gives no spender for a range with no block" $
    (VS.toList <$> join (RangeBlocks 9 (VS.fromList [0]) (VS.fromList [0])) 1000 VS.empty VS.empty VS.empty)
      `shouldBe` Right []

-- | One block, at height 7, with one transaction of 40 outputs.
wide :: RangeBlocks
wide = RangeBlocks 7 (VS.fromList [0, 1]) (VS.fromList [0, 40])

-- | The join of these records with 'wide', whose transaction has the start
-- of id 0102030405060708.
wideJoin :: Join -> [SpendRecord] -> Either RangeError (VS.Vector Spender)
wideJoin join spends =
  join wide 1000 (VS.fromList ["0102030405060708"]) (VS.fromList [TxPlace 81 0]) (VS.fromList spends)

-- | The record of an output of the transaction of 'wide', by the spender
-- 100 more than its index.
byOutput :: Word32 -> SpendRecord
byOutput output = spend "0102030405060708" 7 output (100 + output)

refusalsSpec :: Join -> Spec
refusalsSpec join = describe "a record that is refused" $ do
  it "is one whose height is below the first block of the range" $
    joined join [spend "aa00000000000001" 499 0 700] `shouldBe` Left (Stopped 0 (Refused HeightOutside))
  it "is one whose height is above the last block of the range" $
    joined join [spend "aa00000000000001" 503 0 700] `shouldBe` Left (Stopped 0 (Refused HeightOutside))
  it "is one whose spender is transaction number 1,000 of a chain of 1,000 transactions, which are numbered from 0" $
    joined join [spend "aa00000000000001" 500 0 1000] `shouldBe` Left (Stopped 0 (Refused UnknownSpender))
  it "is one that names, in block 501, a transaction of block 500" $
    joined join [spend "cc00000000000003" 501 0 700] `shouldBe` Left (Stopped 0 (Refused NoTransaction))
  it "is one that names a start of id that no transaction has" $
    joined join [spend "1111111111111111" 500 0 700] `shouldBe` Left (Stopped 0 (Refused NoTransaction))
  it "is one that names a transaction that has no output" $
    joined join [spend "bb00000000000002" 500 0 700] `shouldBe` Left (Stopped 0 (Refused NoTransaction))
  it "is one that names output 2 of a transaction of 2 outputs, which are numbered from 0" $
    joined join [spend "aa00000000000001" 500 2 700] `shouldBe` Left (Stopped 0 (Refused NoOutput))
  it "is the second record of an output, with the spender of the first one" $
    joined join [spend "dd00000000000004" 501 0 700, spend "dd00000000000004" 501 0 701]
      `shouldBe` Left (Stopped 1 (Refused (SpentTwice 700)))
  it "stops the join at its rank, when 20 right records come before it" $
    -- Outputs 0 to 19 by the spenders 100 to 119, then output 5 again
    wideJoin join (map byOutput [0 .. 19] <> [spend "0102030405060708" 7 5 900])
      `shouldBe` Left (Stopped 20 (Refused (SpentTwice 105)))
  it "is refused for its height when its spender is not of the chain either" $
    joined join [spend "aa00000000000001" 499 0 1000] `shouldBe` Left (Stopped 0 (Refused HeightOutside))
  it "is refused for the first wrong record when two are wrong" $
    joined
      join
      [spend "dd00000000000004" 501 0 700, spend "aa00000000000001" 500 2 701, spend "1111111111111111" 500 0 702]
      `shouldBe` Left (Stopped 1 (Refused NoOutput))

-- | Block 500 with a fourth transaction, which has the start of id of
-- the first one and one output, of rank 5 in the range: twins. Block
-- 501 follows with its one transaction.
--
-- > block  transaction  start of id        outputs  ranks of its outputs
-- > 500    0            aa00000000000001   2        0, 1
-- > 500    1            bb00000000000002   0
-- > 500    2            cc00000000000003   3        2, 3, 4
-- > 500    3            aa00000000000001   1        5
-- > 501    4            dd00000000000004   1        6
twinsSpec :: Join -> Spec
twinsSpec join = describe "two transactions of one block with the same start of id" $ do
  it
    "stop the join at the record that names them, and the records before it are not lost to the caller: it stops at \
    \rank 1"
    $ twins withTwins [spend "dd00000000000004" 501 0 700, spend "aa00000000000001" 500 0 701]
      `shouldBe` Left (Stopped 1 Twins)
  it "stop the join also for an output index that only one of them has" $
    twins withTwins [spend "aa00000000000001" 500 1 701]
      `shouldBe` Left (Stopped 0 Twins)
  it "do not stop a record of another transaction of their block" $
    twins withTwins [spend "cc00000000000003" 500 2 701]
      `shouldBe` Right [none, none, none, none, 701, none, none]
  it "are not twins when one of them has no output: the record names the other one" $
    -- Transaction 1, with no output, has the start of id of transaction 2
    twins
      ["aa00000000000001", "cc00000000000003", "cc00000000000003", "ee00000000000005", "dd00000000000004"]
      [spend "cc00000000000003" 500 1 701]
      `shouldBe` Right [none, none, none, 701, none, none, none]
  where
    -- The starts of the ids of the head of the function: transactions 0
    -- and 3 are the twins
    withTwins = ["aa00000000000001", "bb00000000000002", "cc00000000000003", "aa00000000000001", "dd00000000000004"]
    twins starts spends =
      map (.tx) . VS.toList
        <$> join
          (RangeBlocks 500 (VS.fromList [0, 4, 5]) (VS.fromList [0, 6, 7]))
          1000
          (VS.fromList starts)
          (VS.fromList [TxPlace 81 0, TxPlace 200 2, TxPlace 300 2, TxPlace 400 5, TxPlace 81 0])
          (VS.fromList spends)

layoutSpec :: Join -> Spec
layoutSpec join = describe "a range that cannot be joined" $ do
  it "is one with 5 starts of ids for 6 transactions" $
    join blocks 1000 (VS.fromList (take 5 ids)) (VS.fromList places) VS.empty `shouldBe` Left (NotIndexed BadLayout)
  it "is one with 5 places for 6 transactions" $
    join blocks 1000 (VS.fromList ids) (VS.fromList (take 5 places)) VS.empty `shouldBe` Left (NotIndexed BadLayout)
  it "is one whose blocks do not start with transaction 0" $
    join
      (RangeBlocks 500 (VS.fromList [1, 3, 4, 6]) (VS.fromList [0, 5, 6, 9]))
      1000
      (VS.fromList ids)
      (VS.fromList places)
      VS.empty
      `shouldBe` Left (NotIndexed BadLayout)
  it "is one whose blocks have outputs that go down: 5 then 4" $
    join
      (RangeBlocks 500 (VS.fromList [0, 3, 4, 6]) (VS.fromList [0, 5, 4, 9]))
      1000
      (VS.fromList ids)
      (VS.fromList places)
      VS.empty
      `shouldBe` Left (NotIndexed BadLayout)
  it
    "is one where transaction 1 has its first output at position 4 and the next transaction of its block at position \
    \2"
    $ join
      blocks
      1000
      (VS.fromList ids)
      (VS.fromList [TxPlace 81 0, TxPlace 200 4, TxPlace 300 2, TxPlace 81 0, TxPlace 81 0, TxPlace 200 2])
      VS.empty
      `shouldBe` Left (NotIndexed (BadPlace 1))
  it "is one where transaction 3, the last of a block of 1 output, has its first output at position 3" $
    join
      blocks
      1000
      (VS.fromList ids)
      (VS.fromList [TxPlace 81 0, TxPlace 200 2, TxPlace 300 2, TxPlace 81 3, TxPlace 81 0, TxPlace 200 2])
      VS.empty
      `shouldBe` Left (NotIndexed (BadPlace 3))
  it "is one with a transaction of 8,388,608 outputs, one more than the 8,388,607 that the index counts" $
    join
      (RangeBlocks 0 (VS.fromList [0, 1]) (VS.fromList [0, 8388608]))
      1000
      (VS.fromList ["0102030405060708"])
      (VS.fromList [TxPlace 81 0])
      VS.empty
      `shouldBe` Left (NotIndexed (TooLarge 0))
