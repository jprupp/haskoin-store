-- | What it costs the watch of a node's files ("Haskoin.Store.Node.Watch")
-- to follow a chain: tests of time, and of what the watch holds.
--
-- The node is made up: a folder of block files written as a node writes
-- them ("Haskoin.Store.Integration.BlockWriter"), of blocks with only
-- their coinbase, and a block index whose files never change, as when the
-- node does not flush. After each block, an update of the watch and the
-- 'locate' of the block, as the store does at each block that its node
-- announces.
--
-- __With no flush.__ In files of 64 KiB as with @-fastprune@, a block
-- costs the same whatever the blocks before it since the last flush, so
-- the whole costs time linear in their count: at each update the watch
-- walks only the records that are new, and reads each block once, so that
-- it follows the blocks here within the time limit.
--
-- __From the first file not left for good.__ A watch started from a file
-- walks and holds the records of the files from it only, however many
-- blocks the files below hold: what a store that bootstrapped keeps of a
-- main network.
module Haskoin.Store.Node.WatchCostSpec (spec) where

import Control.Monad (foldM)
import Data.ByteString qualified as B
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Persist (putBE, runPut)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    LockTime (..),
    Net (..),
    Satoshi (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    buildMerkleRoot,
    finalSequence,
    headerHash,
    nullOutPoint,
    txHash,
  )
import Haskoin.Store.BlockFiles (Kind (..), fileNumbers)
import Haskoin.Store.Integration.BlockWriter (ChainWriter, newChainWriter, writeRecords)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Watch
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec =
  describe "following the node's files" $ do
    it "costs time linear in the blocks that no flush covers" $
      withMadeFolder (64 * 1024) $ \writer folder -> do
        watch0 <- orFail =<< startWatch folder 0
        let blocks = take count (chainFrom genesis.header 1)
        done <- timeout limit (foldM (follow writer folder) watch0 blocks >> pure ())
        done `shouldBe` Just ()
    it "holds only the records of the files from the one it starts from" $
      withMadeFolder (64 * 1024) $ \writer folder -> do
        mapM_ (\b -> writeRecords writer b (Just [])) (take count (chainFrom genesis.header 1))
        numbers <- fileNumbers folder.blocks BlockFile
        whole <- orFail =<< startWatch folder 0
        lastOnly <- orFail =<< startWatch folder (last numbers)
        length numbers `shouldSatisfy` (> 5)
        Map.size whole.seen `shouldBe` count + 1
        Map.size lastOnly.seen `shouldSatisfy` (\n -> n > 0 && n < count `div` 4)
        IntMap.keys lastOnly.seenUndo `shouldSatisfy` all (>= last numbers)
  where
    genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
    count = 3000
    -- microseconds
    limit = 15000000

-- | A folder of made-up block files of this size, with the genesis block
-- and a block index that never changes, and the watch's view of it.
withMadeFolder :: Int -> (ChainWriter -> WatchFolder 'BtcRegTest -> IO a) -> IO a
withMadeFolder size action =
  withSystemTempDirectory "haskoin-store-watch-cost-" $ \dir -> do
    writer <- newChainWriter btcRegTest dir size
    _ <- writeRecords writer (Block btcRegTest.genesisHeader [btcRegTest.genesisTx]) Nothing
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    folder <- orFail =<< openWatchFolder btcRegTest dir (dir </> "index")
    action writer folder

-- | Writes a block, updates the watch, and locates the block in it, as
-- the store does when its node announces a block.
follow :: ChainWriter -> WatchFolder 'BtcRegTest -> Watch -> Block 'BtcRegTest -> IO Watch
follow writer folder w block = do
  _ <- writeRecords writer block (Just [])
  u <- orFail =<< updateWatch folder w
  -- a block of a coinbase only spends no coin, and nothing is asked
  let spends _ _ = fail "a block of a coinbase only asked for the coins it spends"
  found <-
    orFail
      =<< (fmap (fmap (fmap fst)) <$> locate folder spends u.watch HeldByNode Nothing (headerHash block.header))
  case found of
    (w', Right _) -> pure w'
    (_, Left notYet) -> fail (describeNotYet (headerHash block.header) notYet)

-- | Blocks with only their coinbase, from a parent at a height.
chainFrom :: BlockHeader -> Word32 -> [Block 'BtcRegTest]
chainFrom parent height = b : chainFrom b.header (height + 1)
  where
    b = Block (BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits 0) [cb]
    cb =
      Tx
        1
        [TxIn nullOutPoint (runPut (putBE height)) finalSequence]
        [TxOut (Satoshi 5000000000) "\x51"]
        []
        (LockTime 0)
    merkle = either (error "no merkle root") id (buildMerkleRoot [txHash cb])

orFail :: Either WatchFailure a -> IO a
orFail = either (fail . describeWatchFailure) pure
