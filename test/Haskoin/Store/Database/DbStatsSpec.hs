{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- The state of the database that @\/dbstats@ answers ('readDbStats'), read
-- from a real RocksDB database: what RocksDB gives for each property, the
-- totals against their parts, the two kinds of block cache, and the
-- sample of the README, which a client must be able to read.
module Haskoin.Store.Database.DbStatsSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson qualified as A
import Data.ByteString.Char8 qualified as C8
import Data.Maybe (isJust)
import Data.String.Conversions (cs)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Database.RocksDB (flush, putCF)
import Haskoin (btcRegTest)
import Haskoin.Store.Data
import Haskoin.Store.Database.Reader
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Test.Hspec

spec :: Spec
spec = do
  describe "the state of the database" $ do
    it "names every column family, with every number that RocksDB gives" $
      withDb Nothing Nothing $ \r -> do
        s <- readDbStats r
        map (.name) s.families `shouldBe` "default" : r.familyNames
        forM_ s.families $ \f ->
          (f.name, all isJust (numbers f), fmap length f.filesPerLevel) `shouldBe` (f.name, True, Just 7)
        (s.runningCompactions, s.runningFlushes, s.writeStopped, s.backgroundErrors)
          `shouldBe` (Just 0, Just 0, Just False, Just 0)
        s.delayedWriteRate `shouldBe` Just 0
        s.openFilesLimit `shouldBe` OpenFilesUnlimited
    it "counts the table files and keys that a flush writes" $
      withDb Nothing Nothing $ \r -> do
        forM_ [1 .. 100 :: Int] $ \i -> putCF r.db (txCF r.db) (C8.pack ("key" <> show i)) "value"
        flush r.db (Just (txCF r.db))
        s <- readDbStats r
        case filter ((== "tx") . (.name)) s.families of
          [f] -> do
            fmap sum f.filesPerLevel `shouldBe` Just 1
            f.estimatedKeys `shouldBe` Just 100
            f.sstFileBytes `shouldSatisfy` maybe False (> 0)
          _ -> expectationFailure "no column family tx"
        (dbTotals s).tableFiles `shouldBe` Just 1
    it "has totals that are the sums of the column families, and memory of the three parts" $
      withDb (Just 500) (Just (8 * 1024 * 1024)) $ \r -> do
        forM_ [1 .. 100 :: Int] $ \i -> putCF r.db (txCF r.db) (C8.pack ("key" <> show i)) "value"
        s <- readDbStats r
        let t = dbTotals s
            summed f = sum . map toInteger <$> traverse f s.families
        t.memtableBytes `shouldBe` summed (.memtableBytes)
        t.tableReaderBytes `shouldBe` summed (.tableReaderBytes)
        t.memtableBytes `shouldSatisfy` maybe False (> 0)
        let parts = [t.memtableBytes, t.tableReaderBytes, toInteger <$> s.blockCache.usageBytes]
        t.memoryBytes `shouldBe` sum <$> sequence parts
        s.openFilesLimit `shouldBe` OpenFilesAtMost 500
        -- one cache for all: its capacity is the store's, read once
        s.blockCache.capacityBytes `shouldBe` Just (8 * 1024 * 1024)
    it "adds up the caches of the column families when there is none shared" $
      withDb Nothing Nothing $ \r -> do
        s <- readDbStats r
        -- a cache of RocksDB's default size for each column family
        s.blockCache.capacityBytes `shouldSatisfy` maybe False (>= fromIntegral (length s.families))
    it "is written as JSON that a client reads back, texts included" $
      withDb Nothing Nothing $ \r -> do
        s <- readDbStats r
        A.eitherDecode (A.encode s) `shouldBe` Right s
        cs (A.encode s) `shouldSatisfy` T.isInfixOf "\"text\":\"The database keeps up"
  describe "the README" $
    it "has a sample of /dbstats that a client reads" $ do
      readme <- T.readFile "README.md"
      let (_, section) = T.breakOn "### Database statistics" readme
          (_, fenced) = T.breakOn "```json\n" section
          sample = fst (T.breakOn "```" (T.drop (T.length "```json\n") fenced))
      sample `shouldSatisfy` (not . T.null)
      case A.eitherDecodeStrict (cs sample) :: Either String DbStats of
        Left e -> expectationFailure e
        Right s -> do
          map (.name) s.families `shouldBe` ["tx", "addr-tx"]
          -- the texts of the sample are what the store writes for its numbers
          A.eitherDecodeStrict (cs sample) `shouldBe` Right (A.toJSON s)
  where
    numbers f =
      [ f.memtableBytes,
        f.tableReaderBytes,
        f.immutableMemtables,
        f.pendingCompactionBytes,
        f.liveDataBytes,
        f.sstFileBytes,
        f.estimatedKeys
      ]

-- | A new database of the store in a folder of its own, with this limit of
-- open files and this shared block cache.
withDb :: Maybe Int -> Maybe Int -> (DatabaseReader -> IO ()) -> IO ()
withDb files cache f =
  withSystemTempDirectory "haskoin-store-dbstats-" $ \dir ->
    withLayeredReader btcRegTest 20 32 dir False files Nothing Nothing Nothing cache Nothing f
