-- | What it costs the watch of a node's files ("Haskoin.Store.Node.Watch")
-- to follow a chain: tests of time, in the manner of the working notes of
-- the repository, and of what the watch holds.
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
-- the whole costs time linear in their count. The watch that walked again
-- every record since the last flush at each update, and read again every
-- block that it had given, had not followed the 3,000 blocks here after
-- ten minutes (2026-12-04, the build of @haskell-dev@); this one takes 1.2
-- s, on that build and on the release build alike, since its time is that
-- of the reads of the files. The limit, 15 s, is more than forty times
-- below the one and more than ten times above the other, five times on a
-- builder twice as slow.
--
-- __Above a settled block in a file of many records.__ A chain of small
-- blocks puts hundreds of thousands of them in one file of 128 MiB: the
-- testnet4 of Bitcoin Cash has 335,000 blocks in three files. The watch
-- that kept every record of the settled block's file, from its first
-- byte, held them for good, tried the undo record of each at every
-- 'locate' of a block of the same count of transactions, and added a
-- lazy layer to each at every update: on a regtest chain of 301,000
-- blocks it took 3 s a block, and its heap grew by 11 MB a block. Here,
-- 20,000 blocks before the settled one: what the watch holds is counted
-- exactly (that watch held 20,051 blocks and 20,050 undo records where
-- 50 of each were written after the settled block), and the start with
-- the 300 blocks after it take less than 0.2 s, where that watch took 38
-- s on the release build: the limit of 8 s is more than four times below
-- the one and forty times above the other.
module Haskoin.Store.Node.WatchCostSpec (spec) where

import Control.Monad (foldM, forM_)
import Data.ByteString qualified as B
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    Network (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    buildMerkleRoot,
    headerHash,
    nullOutPoint,
    txHash,
  )
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (ChainWriter, maxBlockFileSize, newChainWriter, writeRecords)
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
        watch0 <- orFail =<< startWatch folder []
        let blocks = take count (chainFrom genesis.header 1)
        done <- timeout limit (foldM (follow writer folder) watch0 blocks >> pure ())
        done `shouldBe` Just ()
    describe "above a settled block in a file of many records" $ do
      it "holds only the blocks and the undo records written after the settled block" $
        withMadeFolder maxBlockFileSize $ \writer folder -> do
          let (settledPart, rest) = splitAt below (chainFrom genesis.header 1)
          settled <- settleAt writer settledPart
          forM_ (take ahead rest) $ \b -> writeRecords writer b (Just [])
          watch <- orFail =<< startWatch folder [settled]
          held watch `shouldBe` (ahead, ahead)
      it "starts, and follows the blocks after it, in time that does not grow with the records before it" $
        withMadeFolder maxBlockFileSize $ \writer folder -> do
          let (settledPart, rest) = splitAt below (chainFrom genesis.header 1)
          settled <- settleAt writer settledPart
          done <- timeout settledLimit $ do
            watch0 <- orFail =<< startWatch folder [settled]
            end <- foldM (follow writer folder) watch0 (take following rest)
            pure (held end)
          done `shouldBe` Just (0, 0)
  where
    genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
    count = 3000
    -- microseconds
    limit = 15000000
    -- the blocks before the settled one, which is the last of them, and
    -- the blocks after it that the node wrote before the watch started
    below = 20000
    ahead = 50
    -- the blocks followed after the start, and the limit of the start
    -- and of those blocks, in microseconds: see the head of the module
    following = 300
    settledLimit = 8000000

-- | A folder of made-up block files of this size, with the genesis block
-- and a block index that never changes, and the watch's view of it.
withMadeFolder :: Int -> (ChainWriter -> WatchFolder -> IO a) -> IO a
withMadeFolder size action =
  withSystemTempDirectory "haskoin-store-watch-cost-" $ \dir -> do
    writer <- newChainWriter btcRegTest dir size
    _ <- writeRecords writer (Block btcRegTest.genesisHeader [btcRegTest.genesisTx]) Nothing
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    folder <- orFail =<< openWatchFolder btcRegTest dir (dir </> "index")
    action writer folder

-- | Writes the blocks, and gives the last as a settled block with its
-- places.
settleAt :: ChainWriter -> [Block] -> IO Settled
settleAt writer blocks = do
  vals <- mapM (\b -> (,) b <$> writeRecords writer b (Just [])) blocks
  case reverse vals of
    (b, val) : _ -> pure Settled {hash = headerHash b.header, block = val.block, undo = val.undo}
    [] -> fail "no block to settle"

-- | Writes a block, updates the watch, and locates the block in it, as
-- the store does when its node announces a block.
follow :: ChainWriter -> WatchFolder -> Watch -> Block -> IO Watch
follow writer folder w block = do
  _ <- writeRecords writer block (Just [])
  u <- orFail =<< updateWatch folder w
  -- a block of a coinbase only spends no coin, and nothing is asked
  let spends _ _ = fail "a block of a coinbase only asked for the coins it spends"
  found <- orFail =<< locate folder spends u.watch HeldByNode (headerHash block.header)
  case found of
    (w', Right _) -> pure w'
    (_, Left notYet) -> fail (describeNotYet (headerHash block.header) notYet)

-- | How many blocks and how many undo records the watch holds.
held :: Watch -> (Int, Int)
held w = (Map.size w.seen, sum (map Map.size (IntMap.elems w.seenUndo)))

-- | Blocks with only their coinbase, from a parent at a height.
chainFrom :: BlockHeader -> Word32 -> [Block]
chainFrom parent height = b : chainFrom b.header (height + 1)
  where
    b = Block (BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits 0) [cb]
    cb = Tx 1 [TxIn nullOutPoint (encode height) maxBound] [TxOut 5000000000 "\x51"] [] 0
    merkle = either (error "no merkle root") id (buildMerkleRoot [txHash cb])

orFail :: Either WatchFailure a -> IO a
orFail = either (fail . describeWatchFailure) pure
