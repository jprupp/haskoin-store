module Haskoin.Store.ConsensusSpec (spec) where

import Control.Exception (Exception (..))
import Data.ByteString qualified as B
import Data.List (isInfixOf)
import Data.Serialize (encode)
import Data.Time.Clock (UTCTime (..), picosecondsToDiffTime)
import Data.Time.Calendar (fromGregorian)
import Database.RocksDB (BatchOp (..))
import Database.RocksDB qualified as R
import Haskoin (Network (..), btcRegTest, headerHash)
import Haskoin.Store.Consensus
import Haskoin.Store.Data (ConsensusHealth (..), RefusalHealth (..))
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Histories (openLayered)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Test.Hspec

-- | The consensus record in the database: what a restart reads of a
-- refusal ("Haskoin.Store.Consensus").
spec :: Spec
spec = describe "the consensus record in the database" $ do
  it "is no refusal in a database without the key" $
    withDb $ \db -> do
      c <- loadConsensus db.db
      (c, sound c) `shouldBe` (noRefusal, True)

  it "keeps an unresolved refusal across a close and a reopen, whole" $
    withSystemTempDirectory "haskoin-store-consensus-" $ \dir -> do
      openLayered net dir $ \db -> recordConsensus db.db unresolved
      openLayered net dir $ \db -> do
        c <- loadConsensus db.db
        c `shouldBe` unresolved
        sound c `shouldBe` False
        (consensusHealth c).sound `shouldBe` False

  it "keeps a cleared refusal cleared across a close and a reopen, with the refusal" $
    withSystemTempDirectory "haskoin-store-consensus-" $ \dir -> do
      openLayered net dir $ \db -> do
        recordConsensus db.db unresolved
        recordConsensus db.db (validated unresolved)
      openLayered net dir $ \db -> do
        c <- loadConsensus db.db
        c `shouldBe` validated unresolved
        (consensusHealth c).sound `shouldBe` True
        fmap (.hash) (consensusHealth c).lastRefusal `shouldBe` Just refusal.hash

  it "writes nothing for no refusal" $
    withDb $ \db -> do
      recordConsensus db.db noRefusal
      R.get db.db (encode ConsensusKey) `shouldReturn` Nothing

  it "is deleted by the write of a bootstrap" $
    withDb $ \db -> do
      recordConsensus db.db unresolved
      R.write db.db [forgetConsensusOp]
      loadConsensus db.db `shouldReturn` noRefusal

  it "fails loudly, naming the key, for a value that cannot be read" $
    withDb $ \db -> do
      recordConsensus db.db unresolved
      Just good <- R.get db.db (encode ConsensusKey)
      let corrupt =
            [ B.empty,
              B.take 10 good,
              good <> "x",
              B.cons 2 (B.drop 1 good)
            ]
      mapM_
        ( \bytes -> do
            R.write db.db [Put (encode ConsensusKey) bytes]
            loadConsensus db.db `shouldThrow` \(e :: CorruptConsensus) ->
              "0x47 (ConsensusKey)" `isInfixOf` displayException e
        )
        corrupt
  where
    net = btcRegTest
    withDb = withSystemTempDirectory "haskoin-store-consensus-" . flip (openLayered net)
    refusal =
      Refusal
        { hash = headerHash net.genesisHeader,
          height = 111,
          reason = "bad-txns-inputs-missingorspent ü",
          time = UTCTime (fromGregorian 2026 12 3) (picosecondsToDiffTime 45296123456789012)
        }
    unresolved = refuse refusal noRefusal
