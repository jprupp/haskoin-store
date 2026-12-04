-- | What it costs the watch of a node's files ("Haskoin.Store.Node.Watch")
-- to follow a chain that grows with no flush of the node: a test of
-- time, in the manner of the working notes of the repository. A block
-- costs the same whatever the blocks before it since the last flush, so
-- the whole costs time linear in their count.
--
-- The node is made up: a folder of block files written as a node writes
-- them ("Haskoin.Store.Integration.BlockWriter"), of blocks with only
-- their coinbase, in files of 64 KiB as with @-fastprune@, and a block
-- index whose files never change, as when the node does not flush. After
-- each block, an update of the watch and the 'locate' of the block, as
-- the store does at each block that its node announces.
--
-- The watch that walked again every record since the last flush at each
-- update, and read again every block that it had given, had not followed
-- the 3,000 blocks here after ten minutes (2026-12-04, the build of
-- @haskell-dev@); this one takes 1.2 s, on that build and on the release
-- build alike, since its time is that of the reads of the files. The
-- limit, 15 s, is more than forty times below the one and more than ten
-- times above the other, five times on a builder twice as slow.
module Haskoin.Store.Node.WatchCostSpec (spec) where

import Control.Monad (foldM)
import Data.ByteString qualified as B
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
import Haskoin.Store.Integration.BlockWriter (newChainWriter, writeRecords)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Watch
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec =
  describe "following the node's files" $
    it "costs time linear in the blocks that no flush covers" $
      withSystemTempDirectory "haskoin-store-watch-cost-" $ \dir -> do
        writer <- newChainWriter btcRegTest dir (64 * 1024)
        _ <- writeRecords writer genesis Nothing
        createDirectory (dir </> "index")
        B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
        B.writeFile (dir </> "index" </> "000003.log") "log"
        folder <- either (fail . describeWatchFailure) pure =<< openWatchFolder btcRegTest dir (dir </> "index")
        watch0 <- either (fail . describeWatchFailure) pure =<< startWatch folder []
        let follow w block = do
              _ <- writeRecords writer block (Just [])
              u <- either (fail . describeWatchFailure) pure =<< updateWatch folder w
              found <-
                either (fail . describeWatchFailure) pure
                  =<< locate folder u.watch HeldByNode (headerHash block.header)
              case found of
                (w', Right _) -> pure w'
                (_, Left notYet) -> fail (describeNotYet (headerHash block.header) notYet)
        done <- timeout limit (foldM follow watch0 chain >> pure ())
        done `shouldBe` Just ()
  where
    genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
    chain = take count (go genesis.header 1)
    go parent height = let b = blockAt parent height in b : go b.header (height + 1)
    blockAt parent height =
      let cb = Tx 1 [TxIn nullOutPoint (encode (height :: Word32)) maxBound] [TxOut 5000000000 "\x51"] [] 0
          merkle = either (error "no merkle root") id (buildMerkleRoot [txHash cb])
       in Block (BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits 0) [cb]
    count = 3000
    -- microseconds
    limit = 15000000
