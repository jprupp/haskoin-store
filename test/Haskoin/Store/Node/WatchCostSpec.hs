-- | What the watch of a node's files ("Haskoin.Store.Node.Watch") reads to
-- follow a chain, and what it holds: that it goes back to no record that it
-- has read, and needs no record but those of the block that it looks for.
--
-- The node is made up: a folder of block files written as a node writes
-- them ("Haskoin.Store.Integration.BlockWriter"), of blocks with only
-- their coinbase, and a block index whose files never change, as when the
-- node does not flush.
--
-- Two kinds of test, and none is timed. In the first, the records that the
-- watch must not need are written over with zeros, where a walk stops: a
-- watch that walked them again would not find the blocks after them. The
-- second counts the reads that the store's own code asks for
-- ('tellingReads'), so that a read whose result is never used fails it too.
-- It does not count what the system does for them, which differs between a
-- folder on a disk and one in memory.
--
-- __From the first file not left for good.__ A watch started from a file
-- walks and holds the records of the files from it only, however many
-- blocks the files below hold: what a store that bootstrapped keeps of a
-- main network.
module Haskoin.Store.Node.WatchCostSpec (spec) where

import Control.Monad (foldM, foldM_, forM_)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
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
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), fileName, fileNumbers, tellingReads)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (ChainWriter, newChainWriter, writeRecords)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Watch
import Haskoin.Store.NodeFiles (Place (..))
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadWriteMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import Test.Hspec

spec :: Spec
spec =
  describe "following the node's files" $ do
    forM_ [4 * 1024, 16 * 1024 * 1024] $ \size ->
      it ("reads each record once while the node does not flush, in files of " <> show (size `div` 1024) <> " KiB") $
        withMadeFolder size $ \writer folder -> do
          watch0 <- orFail =<< startWatch folder 0
          -- once a block is given, its records are gone
          let step w block = do
                places <- writeRecords writer block (Just [])
                w' <- follow folder w block
                overwrite folder places
                pure w'
          foldM_ step watch0 (take 300 (chainFrom genesis.header 1))
    it "finds each block of a chain at its recorded places with the records before it gone" $
      withMadeFolder (16 * 1024 * 1024) $ \writer folder -> do
        let blocks = take 300 (chainFrom genesis.header 1)
        places <- mapM (\b -> writeRecords writer b (Just [])) blocks
        watch0 <- orFail =<< startWatch folder 0
        let step w (block, v) = do
              w' <- look folder w (Just RecordedPlaces {block = v.block, undo = v.undo}) block
              overwrite folder v
              pure w'
        end <- foldM step watch0 (zip blocks places)
        Map.keys end.seen `shouldBe` [headerHash genesis.header]
    forM_ [64 * 1024, 16 * 1024 * 1024] $ \size ->
      it ("asks for as many reads at each block, in files of " <> show (size `div` 1024) <> " KiB") $ do
        works <- followed size 0
        -- a block asks for its records and the zeros after them; the few
        -- that start a file ask for the end of the one before too
        let more = filter (not . within Work {reads = 8, bytes = 25300}) works
        filter (not . within Work {reads = 11, bytes = 37300}) more `shouldBe` []
        length more `shouldSatisfy` (<= count * 250 `div` size)
    it "asks for the same reads in a folder of many other files" $ do
      few <- followed (16 * 1024 * 1024) 0
      many <- followed (16 * 1024 * 1024) 2000
      many `shouldBe` few
    it "asks for as many reads for each block that it looks for at its recorded places" $
      withMadeFolder (16 * 1024 * 1024) $ \writer made -> do
        (folder, work) <- counted made
        let blocks = take count (chainFrom genesis.header 1)
        places <- mapM (\b -> writeRecords writer b (Just [])) blocks
        watch0 <- orFail =<< startWatch folder 0
        _ <- work
        let step (w, works) (block, v) = do
              w' <- look folder w (Just RecordedPlaces {block = v.block, undo = v.undo}) block
              made' <- work
              pure (w', made' : works)
        (_, works) <- foldM step (watch0, []) (zip blocks places)
        filter (not . within Work {reads = 4, bytes = 700}) works `shouldBe` []
    it "reads nothing twice for a block that was read ahead of its look" $
      withMadeFolder (16 * 1024 * 1024) $ \writer made -> do
        (folder, work) <- counted made
        let blocks = take 300 (chainFrom genesis.header 1)
            spends _ _ = fail "a block of a coinbase only asked for the coins it spends"
        places <- mapM (\b -> writeRecords writer b (Just [])) blocks
        watch0 <- orFail =<< startWatch folder 0
        _ <- work
        let step early (w, works) (block, v) = do
              let recorded = RecordedPlaces {block = v.block, undo = v.undo}
                  hash = headerHash block.header
              read' <- if early then readAhead folder hash recorded else pure Nothing
              isJust read' `shouldBe` early
              ahead <- work
              (w', found) <-
                orFail =<< locateAhead read' folder spends w HeldByNode (Just recorded) hash
              located <- either (fail . describeNotYet hash) (pure . fst) found
              (located.block, located.undo) `shouldBe` (v.block, v.undo)
              look' <- work
              pure (w', (ahead, look') : works)
            run early = snd <$> foldM (step early) (watch0, []) (zip blocks places)
        alone <- run False
        shared <- run True
        [Work (a.reads + b.reads) (a.bytes + b.bytes) | (a, b) <- shared] `shouldBe` map snd alone
        -- the block and its undo record are read before the look
        filter ((< 2) . (.reads) . fst) shared `shouldBe` []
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
    within most work = work.reads <= most.reads && work.bytes <= most.bytes
    -- the work of each block of a chain that the watch follows, in a folder
    -- with so many other files
    followed size others =
      withMadeFolder size $ \writer made -> do
        (folder, work) <- counted made
        -- undo files of blocks that the node does not have: names only
        forM_ [100000 .. 99999 + others :: Int] $ \n ->
          B.writeFile (folder.blocks.path </> fileName UndoFile n) B.empty
        watch0 <- orFail =<< startWatch folder 0
        _ <- work
        let step (w, works) block = do
              _ <- writeRecords writer block (Just [])
              w' <- follow folder w block
              done <- work
              pure (w', done : works)
        reverse . snd <$> foldM step (watch0, []) (take count (chainFrom genesis.header 1))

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

-- | What the store asks of the node's files: how many reads, and how many
-- bytes in all.
data Work = Work {reads :: !Int, bytes :: !Int}
  deriving (Eq, Ord, Show)

-- | The folder, with an action that gives the work asked of its files since
-- the last time that it was run. It is what our code asks for, whatever the
-- system does to serve it.
counted :: WatchFolder n -> IO (WatchFolder n, IO Work)
counted WatchFolder {blocks, index, genesisHeader} = do
  sofar <- newIORef (Work 0 0)
  let tell _ place = modifyIORef' sofar (\w -> Work (w.reads + 1) (w.bytes + place.size))
  pure
    ( WatchFolder {blocks = tellingReads tell blocks, index, genesisHeader},
      readIORef sofar <* writeIORef sofar (Work 0 0)
    )

-- | Writes zeros over the records of a block, their frames included.
overwrite :: WatchFolder 'BtcRegTest -> BlockFileVal -> IO ()
overwrite folder v = do
  zeros BlockFile v.block 0
  -- the checksum of an undo record comes after it
  forM_ v.undo $ \u -> zeros UndoFile u 32
  where
    zeros kind place extra =
      withBinaryFile (folder.blocks.path </> fileName kind place.file) ReadWriteMode $ \h -> do
        hSeek h AbsoluteSeek (fromIntegral (place.offset - 8))
        B.hPut h (B.replicate (8 + place.size + extra) 0)

-- | Updates the watch, and locates in it a block just written, as the
-- store does when its node announces a block.
follow :: WatchFolder 'BtcRegTest -> Watch -> Block 'BtcRegTest -> IO Watch
follow folder w block = do
  u <- orFail =<< updateWatch folder w
  look folder u.watch Nothing block

-- | Locates a block, at the places recorded for it if any.
look :: WatchFolder 'BtcRegTest -> Watch -> Maybe RecordedPlaces -> Block 'BtcRegTest -> IO Watch
look folder w recorded block = do
  -- a block of a coinbase only spends no coin, and nothing is asked
  let spends _ _ = fail "a block of a coinbase only asked for the coins it spends"
  found <-
    orFail
      =<< (fmap (fmap (fmap fst)) <$> locate folder spends w HeldByNode recorded (headerHash block.header))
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
