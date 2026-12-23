{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Store.Database.StallsSpec (spec) where

import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Maybe (isNothing)
import Data.Text qualified as T
import Database.RocksDB (Property (..))
import Haskoin (btcRegTest)
import Haskoin.Store.Data (Check (..), CheckStatus (..), DatabaseHealth (..), DatabaseWrites (..), databaseCheck)
import Haskoin.Store.Database.Rocks.Properties (Properties (..), properties)
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Rocks.Stalls
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..))
import Haskoin.Store.RocksHistories (openLayered)
import Test.Hspec

spec :: Spec
spec = do
  describe "the default number of background jobs" $ do
    it "is one a core between 2 and 16" $
      map defaultBackgroundJobs [1, 2, 4, 12, 16, 24] `shouldBe` [2, 2, 4, 12, 16, 16]
    it "is at least 2 even for a nonsense core count" $
      map defaultBackgroundJobs [-1, 0] `shouldBe` [2, 2]

  describe "the log of write stalls" $ do
    let at w =
          noStall
            { writes = Just w,
              pendingCompaction = Just 70000000000,
              delayedWriteRate = Just (if w == WritesDelayed then 16777216 else 0)
            }
        level earlier now = fst <$> stallNote (Just earlier) (at now)
    it "says nothing while the state stays the same" $
      mapM_ (\w -> stallNote (Just w) (at w) `shouldSatisfy` isNothing) [minBound .. maxBound]
    it "warns when the state can no longer be read, and says nothing at the first reading of a start" $ do
      fst <$> stallNote (Just WritesFlowing) noStall `shouldBe` Just LevelWarn
      stallNote Nothing noStall `shouldSatisfy` isNothing
      stallNote Nothing (at WritesFlowing) `shouldSatisfy` isNothing
      fst <$> stallNote Nothing (at WritesStopped) `shouldBe` Just LevelWarn
    it "warns when writes get worse" $ do
      level WritesFlowing WritesDelayed `shouldBe` Just LevelWarn
      level WritesFlowing WritesStopped `shouldBe` Just LevelWarn
      level WritesDelayed WritesStopped `shouldBe` Just LevelWarn
    it "says so at info when they get better" $ do
      level WritesStopped WritesDelayed `shouldBe` Just LevelInfo
      level WritesStopped WritesFlowing `shouldBe` Just LevelInfo
      level WritesDelayed WritesFlowing `shouldBe` Just LevelInfo
    it "logs once for a run of polls in the same state" $ do
      let states =
            [ WritesFlowing,
              WritesFlowing,
              WritesDelayed,
              WritesDelayed,
              WritesDelayed,
              WritesStopped,
              WritesStopped,
              WritesDelayed,
              WritesFlowing,
              WritesFlowing
            ]
          notes = [l | (b, n) <- zip states (drop 1 states), Just (l, _) <- [stallNote (Just b) (at n)]]
      notes `shouldBe` [LevelWarn, LevelWarn, LevelInfo, LevelInfo]

  describe "reading the state from RocksDB" $ do
    it "finds writes flowing on a new database, with no errors and nothing to compact" $
      withSystemTempDirectory "haskoin-store-stalls-" $ \dir ->
        openLayered btcRegTest dir $ \db -> do
          d <- readStall (properties db.db)
          (d.writes, d.errors, d.pendingCompaction, d.delayedWriteRate)
            `shouldBe` (Just WritesFlowing, Just 0, Just 0, Just 0)
          (d.size, d.liveData, d.compactions, d.flushes, d.memtables)
            `shouldBe` (Just 0, Just 0, Just 0, Just 0, Just 0)
          (databaseCheck d).status `shouldBe` Passing
    it "says what RocksDB does not give as not known, and fails the check without the writes" $ do
      let silent = Properties {number = \_ _ -> return Nothing, families = [Nothing]}
      d <- readStall silent
      d `shouldBe` noStall
      (databaseCheck d).status `shouldBe` Failing
      (databaseCheck d).text `shouldSatisfy` T.isInfixOf "does not say whether it stops or slows down writes"
      (databaseCheck d).text `shouldSatisfy` T.isInfixOf "The size of its files is not known."
    it "does not guess the writes from half of what they need, nor a total from part of it" $ do
      let only given = Properties {number = \_ p -> return (lookup p given), families = [Nothing, Nothing]}
          writesOf given = (.writes) <$> readStall (only given)
          stoppedP = PropertyName "rocksdb.is-write-stopped"
          rateP = PropertyName "rocksdb.actual-delayed-write-rate"
      writesOf [(stoppedP, 0)] `shouldReturn` Nothing
      writesOf [(stoppedP, 1)] `shouldReturn` Just WritesStopped
      writesOf [(rateP, 0)] `shouldReturn` Nothing
      writesOf [(stoppedP, 0), (rateP, 5)] `shouldReturn` Just WritesDelayed
      -- the first column family gives the size and the second does not:
      -- the sum is not known
      asked <- newIORef (0 :: Int)
      let size = PropertyName "rocksdb.live-sst-files-size"
          partly =
            Properties
              { number = \_ p ->
                  if p /= size
                    then return Nothing
                    else atomicModifyIORef' asked (\n -> (n + 1, if n == 0 then Just 7 else Nothing)),
                families = [Nothing, Nothing]
              }
      ((.size) <$> readStall partly) `shouldReturn` Nothing
      readIORef asked `shouldReturn` 2
      -- writes that can be read, and a size that cannot: the size decides
      -- nothing
      d <- readStall (only [(stoppedP, 0), (rateP, 0)])
      (d.writes, d.size, (databaseCheck d).ok) `shouldBe` (Just WritesFlowing, Nothing, True)
