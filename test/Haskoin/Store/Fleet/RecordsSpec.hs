-- |
-- Module      : Haskoin.Store.Fleet.RecordsSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The records of the mempool in the database ("Haskoin.Store.Fleet.Records"):
-- that a record reads back as it was written, across a close of the
-- database, that one that cannot be read stops the load with the key named,
-- that the records follow the mempool step by step and are made equal to it,
-- and what a load judges of the view and the records.
module Haskoin.Store.Fleet.RecordsSpec (spec) where

import Control.Exception (Exception (..))
import Control.Monad (forM_)
import Data.ByteString qualified as B
import Data.List (isInfixOf, sort)
import Data.Serialize (encode)
import Database.RocksDB (BatchOp (..))
import Database.RocksDB qualified as R
import Haskoin (Tx (..), TxHash, btc, btcRegTest, encodeHex, txHash)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Fleet.Records
import Haskoin.Store.Histories (openLayered)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Util.Arbitrary (arbitraryTx)
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "the records of the mempool in the database" $ do
  it "are none in a database that has never had any" $
    withDb $ \db -> readRecords db.db `shouldReturn` []

  it "read back as they were written, every field" $
    property . forAll (listOf1 (arbitraryTx btc)) $ \txs -> forAll (vectorOf (length txs) arbitrary) $ \times ->
      let rs = zipWith Record times txs
       in mapM_ (\r -> decodeRecord (encode (RecordKey (txHash r.tx))) (encodeRecord r) `shouldBe` Right r) rs

  it "are kept across a close and a reopen of the database" $
    withSystemTempDirectory "haskoin-store-records-" $ \dir -> do
      txs <- generate (vectorOf 20 (arbitraryTx btc))
      let entered = zip txs [1000 ..]
      openLayered net dir $ \db -> R.write db.db (changeOps entered [])
      openLayered net dir $ \db -> do
        rs <- readRecords db.db
        sort (ids [r.tx | r <- rs]) `shouldBe` sort (ids txs)
        sort [(txHash r.tx, r.time) | r <- rs] `shouldBe` sort [(txHash t, time) | (t, time) <- entered]

  it "follow the steps of the mempool: what entered, then what left, in that order" $
    withDb $ \db -> do
      [a, b, c] <- generate (vectorOf 3 (arbitraryTx btc))
      R.write db.db (changeOps [(a, 1), (b, 2)] [])
      -- c enters and is evicted for itself, and a leaves
      R.write db.db (changeOps [(c, 3)] [txHash c, txHash a])
      held <- readRecords db.db
      ids [r.tx | r <- held] `shouldBe` ids [b]

  it "fail loudly, naming the key, for a record that cannot be read" $
    withDb $ \db -> do
      [a, b] <- generate (vectorOf 2 (arbitraryTx btc))
      let k = encode (RecordKey (txHash a))
          good = encodeRecord (Record 9 a)
          bad =
            [ (k, B.empty),
              (k, B.take 10 good),
              (k, good <> "x"),
              (k, B.cons 2 (B.drop 1 good)),
              -- the transaction of another key
              (k, encodeRecord (Record 9 b)),
              -- a key that is not 0x48 and an id
              (B.take 20 k, good),
              (k <> "x", good)
            ]
      forM_ bad $ \(key, bytes) -> do
        R.write db.db [Put key bytes]
        readRecords db.db `shouldThrow` \(e :: CorruptRecord) ->
          e.key == key
            && "(RecordKey, 0x48)" `isInfixOf` displayException e
            && show (encodeHex key) `isInfixOf` displayException e
        R.write db.db [Del key]
      readRecords db.db `shouldReturn` []

  where
    net = btcRegTest
    withDb :: (DatabaseReader -> IO a) -> IO a
    withDb = withSystemTempDirectory "haskoin-store-records-" . flip (openLayered net)
    ids :: [Tx] -> [TxHash]
    ids = map txHash
