-- | The spenders of the outputs of many transactions at once
-- ('Haskoin.Store.Database.Chain.chainSpendersOf'), which joins the reads
-- of transactions that follow each other in a block: for lists of
-- transactions in any order, against the inputs of the chain itself.
-- Nothing here needs RocksDB.
module Haskoin.Store.Database.ChainSpendersSpec (spec) where

import Control.Monad (replicateM)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Haskoin
  ( LockTime (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    btcRegTest,
    txHash,
  )
import Haskoin qualified
import Haskoin.Store.Data (BlockRef (..), Spender (..), TxData (..))
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.ChainGoldenSpec (withSediment)
import Haskoin.Store.Database.Folder (FolderOptions (..), storeOptions)
import Haskoin.Store.Database.GoldenChains
import Test.Hspec

spec :: Spec
spec = describe "The spenders of the outputs of many transactions" $ do
  it "are the inputs of the chain, for every list of up to three transactions and for the whole chain" $
    areThoseOfTheChain storeOptions
  it "are the same with the older blocks in the files" $
    areThoseOfTheChain FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024}

-- | Every list of up to three transactions has, among others: those that
-- follow each other from the middle of a block, those with a gap, the same
-- one twice, a transaction of the pool between two of a block, and the
-- last of a block with the first of the next.
areThoseOfTheChain :: FolderOptions -> Expectation
areThoseOfTheChain opts =
  withSediment opts btcRegTest spendersChain $ \chain -> do
    let wrong tds = do
          found <- C.chainSpendersOf chain tds
          let want = map expected tds
          return [(map (.block) tds, want, found) | found /= want]
        lists = concatMap (`replicateM` (pooled : confirmed)) [0 .. 3]
        whole = [confirmed, reverse confirmed, concat [[td, pooled] | td <- confirmed]]
    wrongs <- mapM wrong (lists <> whole)
    -- the first list that is answered wrong
    take 1 (concat wrongs) `shouldBe` []

confirmed :: [TxData Haskoin.BtcRegTest]
confirmed =
  [ dataOf (BlockRef height position) tx
  | (height, txs) <- zip [1 ..] spendersChain.trunk,
    (position, tx) <- zip [0 ..] txs
  ]

-- | A transaction of the pool, which spends nothing of the chain.
pooled :: TxData Haskoin.BtcRegTest
pooled = dataOf (MemRef 1) (Tx 2 [] [pay 1 (pkh 9), pay 2 (pkh 9)] [] (LockTime 0))

dataOf :: BlockRef -> Tx n -> TxData n
dataOf block tx =
  TxData {block, tx, prevs = IntMap.empty, deleted = False, rbf = False, timestamp = 0, spenders = IntMap.empty}

-- | The inputs of the chain that spend the outputs of a transaction.
expected :: TxData Haskoin.BtcRegTest -> IntMap Spender
expected td =
  IntMap.fromList
    [ (i, s)
    | i <- [0 .. length td.tx.outputs - 1],
      Just s <- [Map.lookup (OutPoint (txHash td.tx) (fromIntegral i)) inputs]
    ]
  where
    inputs =
      Map.fromList
        [ (input.outpoint, Spender {txid = txHash tx, index})
        | tx <- concat spendersChain.trunk,
          (index, input) <- zip [0 ..] tx.inputs
        ]

-- | Blocks of up to five transactions, each with another number of outputs:
-- with all, some or none of them spent, in the same block or a later one.
spendersChain :: Golden n
spendersChain = Golden {name = "spenders", trunk, keep = length trunk, branch = [], categories = []}
  where
    outputs n = [pay (fromIntegral i) (pkh n) | i <- [1 .. n]]
    cb h = coinbase 0 h (pkh 1)
    t = spend [(cb 1, 0)] (outputs 3)
    a = spend [(t, 0)] (outputs 5)
    b = spend [(t, 1)] (outputs 2)
    c = spend [(t, 2)] (outputs 4)
    d = spend [(b, 0)] (outputs 1)
    e = spend [(a, 4), (c, 3), (a, 0)] (outputs 2)
    f = spend [(b, 1), (e, 1)] (outputs 3)
    g = spend [(cb 3, 0), (a, 2)] (outputs 1)
    h' = spend [(cb 4, 0), (c, 0), (f, 2)] (outputs 2)
    trunk = [[cb 1], [cb 2, t], [cb 3, a, b, c, d], [cb 4, e, f], [cb 5, g, h']]
