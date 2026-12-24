-- | What it costs the watch of a node's files ("Haskoin.Store.Node.Watch")
-- to follow a chain: tests of its work, and of what the watch holds.
--
-- The node is made up: a folder of block files written as a node writes
-- them ("Haskoin.Store.Integration.BlockWriter"), of blocks with only
-- their coinbase, and a block index whose files never change, as when the
-- node does not flush. After each block, an update of the watch and the
-- 'locate' of the block, as the store does at each block that its node
-- announces.
--
-- __With no flush.__ A block costs the same whatever the blocks before it
-- since the last flush, so the whole costs work linear in their count: at
-- each update the watch walks only the records that are new, and reads
-- each block once. The test counts that work (reads of files, bytes read,
-- bytes allocated), not time, which a loaded machine stretches, in files
-- of 64 KiB, as with @-fastprune@, and in one file for the whole chain.
--
-- __Whatever the files of the folder.__ A main network has some thousands
-- of files, and an update asks by name for those that it needs. The test
-- follows the same chain in a folder with ten thousand other files.
--
-- __At a check of the store's chain.__ Each block of a chain that the watch
-- walked at its start is looked for once. A look reads the block, its undo
-- record and the frames before them, and nothing that grows with the
-- records that the watch holds, with the size of the file or with the
-- files of the folder.
--
-- __From the first file not left for good.__ A watch started from a file
-- walks and holds the records of the files from it only, however many
-- blocks the files below hold: what a store that bootstrapped keeps of a
-- main network.
module Haskoin.Store.Node.WatchCostSpec (spec) where

import Control.Concurrent (runInBoundThread)
import Control.Monad (foldM, forM_)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as B8
import Data.Bytewise (putBE, runPut)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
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
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), fileName, fileNumbers)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (ChainWriter, newChainWriter, writeRecords)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Watch
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.Mem (getAllocationCounter)
import Test.Hspec

spec :: Spec
spec =
  describe "following the node's files" $ do
    forM_ [64 * 1024, 16 * 1024 * 1024] $ \size ->
      it (linearIn size) . withMadeFolder size $ \writer folder -> do
        watch0 <- orFail =<< startWatch folder 0
        let half = count `div` 2
            (first, second) = splitAt half (take count (chainFrom genesis.header 1))
        (one, watch1) <- runInBoundThread (followAll writer folder watch0 first)
        (two, _) <- runInBoundThread (followAll writer folder watch1 second)
        -- a few reads for each block, and as much work for the second half
        -- as for the first: a watch that walked again the records it had
        -- walked would read and allocate nearly three times as much in the second
        let atMost a b = 4 * a <= 5 * b
        (one.calls, two.calls) `shouldSatisfy` \(a, b) -> max a b <= readsPerBlock * half
        (two.bytes, one.bytes) `shouldSatisfy` uncurry atMost
        (two.allocated, one.allocated) `shouldSatisfy` uncurry atMost
    it "does the same work in a folder of ten thousand other files" $ do
      let followed others = withMadeFolder (16 * 1024 * 1024) $ \writer folder -> do
            -- undo files of blocks that the node does not have: names only
            mapM_ (\n -> B.writeFile (folder.blocks.path </> fileName UndoFile n) B.empty) [1 .. others]
            watch0 <- orFail =<< startWatch folder 0
            fst <$> runInBoundThread (followAll writer folder watch0 (take 200 (chainFrom genesis.header 1)))
      few <- followed 0
      many <- followed 10000
      (many.allocated, few.allocated) `shouldSatisfy` \(a, b) -> 4 * a <= 5 * b
      (many.bytes, few.bytes) `shouldSatisfy` \(a, b) -> 4 * a <= 5 * b
    it "looks for each block of a chain with work that does not grow with the chain or with the files" $
      withMadeFolder (16 * 1024 * 1024) $ \writer folder -> do
        let blocks = take count (chainFrom genesis.header 1)
        places <- mapM (\b -> writeRecords writer b (Just [])) blocks
        mapM_ (\n -> B.writeFile (folder.blocks.path </> fileName UndoFile n) B.empty) [1 .. count]
        watch0 <- orFail =<< startWatch folder 0
        let (first, second) = splitAt (count `div` 2) (zip blocks places)
        (one, watch1) <- runInBoundThread (lookAll folder watch0 first)
        (two, watch2) <- runInBoundThread (lookAll folder watch1 second)
        Map.keys watch2.seen `shouldBe` [headerHash genesis.header]
        -- the first half is looked for while the watch holds three times
        -- the records of the second
        (one.allocated, two.allocated) `shouldSatisfy` \(a, b) -> 4 * a <= 5 * b
        (one, two) `shouldSatisfy` \(a, b) -> max a.calls b.calls <= readsPerLook * (count `div` 2)
        (one, two) `shouldSatisfy` \(a, b) -> max a.bytes b.bytes <= bytesPerLook * (count `div` 2)
        (one, two) `shouldSatisfy` \(a, b) -> max a.allocated b.allocated <= allocatedPerLook * (count `div` 2)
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
    linearIn :: Int -> String
    linearIn size =
      "does work linear in the blocks that no flush covers, in files of "
        <> show (size `div` 1024)
        <> " KiB"
    -- about fourteen: the new records, the block located, the index
    readsPerBlock = 20
    -- the header and the whole of the block, and as much of its undo record
    readsPerLook = 6
    bytesPerLook = 4096
    allocatedPerLook = 400 * 1024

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

-- | The work of the watch in following blocks one by one ('follow'):
-- the reads of files it makes, the bytes they read and the bytes it
-- allocates, summed over the updates and locates alone, not the writes.
followAll :: ChainWriter -> WatchFolder 'BtcRegTest -> Watch -> [Block 'BtcRegTest] -> IO (Work, Watch)
followAll writer folder w0 = foldM step (Work 0 0 0, w0)
  where
    step (total, w) block = do
      _ <- writeRecords writer block (Just [])
      w0work <- workSoFar
      w' <- follow folder w block
      w1work <- workSoFar
      pure (total <> (w1work `minus` w0work), w')

-- | Work done by this thread, as Linux and the runtime count it.
data Work = Work {calls :: !Int, bytes :: !Int, allocated :: !Int}
  deriving (Eq, Show)

instance Semigroup Work where
  Work a b c <> Work x y z = Work (a + x) (b + y) (c + z)

minus :: Work -> Work -> Work
minus (Work a b c) (Work x y z) = Work (a - x) (b - y) (c - z)

-- | The work that this thread has done so far: its reads of files and the
-- bytes they read (@syscr@ and @rchar@ of @\/proc\/thread-self\/io@,
-- that file's own reads included), and the bytes it allocated. A Haskell
-- thread counts only its own reads if it is bound ('runInBoundThread'):
-- its safe calls run on its own thread of the system.
workSoFar :: IO Work
workSoFar = do
  io <- B.readFile "/proc/thread-self/io"
  allocated <- negate . fromIntegral <$> getAllocationCounter
  let field name = [n | l <- B8.lines io, Just v <- [B8.stripPrefix name l], Just (n, _) <- [B8.readInt v]]
  case (field "syscr: ", field "rchar: ") of
    ([r], [b]) -> pure (Work r b allocated)
    _ -> fail ("no count of reads in /proc/thread-self/io: " <> show io)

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

-- | The work of the watch in looking for blocks at the places recorded for
-- them, one by one, as a check of the store's chain does.
lookAll :: WatchFolder 'BtcRegTest -> Watch -> [(Block 'BtcRegTest, BlockFileVal)] -> IO (Work, Watch)
lookAll folder w0 blocks = do
  w0work <- workSoFar
  w <- foldM (\w (block, v) -> look folder w (Just RecordedPlaces {block = v.block, undo = v.undo}) block) w0 blocks
  w1work <- workSoFar
  pure (w1work `minus` w0work, w)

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
