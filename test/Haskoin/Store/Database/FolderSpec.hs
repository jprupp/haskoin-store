-- | The changes of the store's folder: the tags that the store sets beside
-- the blocks, the places of the blocks that moved in the node's files, and
-- the taking back of a block. The folds are run here, not waited for. A
-- crash is the folder closed and opened again: closing writes nothing, so
-- the steps that were not folded are lost. And the wait of a push while the
-- layer is full, with the folds held back by the lock that they run under.
module Haskoin.Store.Database.FolderSpec
  ( spec,

    -- * Blocks of coinbases alone
    grow,
    growAt,
    placeIn,
    hashOf,
    fold,
    best,
    back,
  )
where

import Control.Concurrent.Async (Async, ExceptionInLinkedThread (..), asyncThreadId, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, withMVar)
import Control.Concurrent.STM (atomically, check, readTVar, readTVarIO)
import Control.Exception (fromException)
import Control.Monad (foldM, forM, forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.List (isPrefixOf, isSuffixOf)
import Data.Map.Strict qualified as Map
import Data.Word (Word32)
import GHC.Conc (BlockReason (BlockedOnSTM), ThreadStatus (ThreadBlocked))
import Haskoin (BlockHash, Net (BtcRegTest), btcRegTest, headerHash)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Database.BlockIndex
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder
import Haskoin.Store.Database.Logic
  ( TakeBackFailure (..),
    importBlock,
    importBlockAt,
    initBest,
    takeBack,
    writerFolder,
  )
import Haskoin.Store.Database.Mended (isOver, maxMended, mendedCount)
import Haskoin.Store.Database.PlainChain (chainFrom)
import Haskoin.Store.Database.Reader (DatabaseReader (..), readerOf)
import Haskoin.Store.Database.Schema (mendedTag)
import Haskoin.Store.Database.Types (BlockFileVal (..), BlockMode (..))
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Integration.Backoff (blockedWithin)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.Prepared (ImportException (..))
import Haskoin.Store.TestBlocks (coinbaseTx, nextBlock)
import Sediment (Step (..), StepId (..))
import Sediment qualified as S
import Sediment.Handle (Published (..), Sediment (..))
import Sediment.Recent qualified as Recent
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadWriteMode), withBinaryFile)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "The changes of the folder" $ do
  it "keep the newest of two values of a tag set before a block, in every later block" $
    withDir $ \dir -> withFolder dir False small $ \folder -> do
      setTag folder "t" "old"
      setTag folder "t" "new"
      pushStep folder (bare 0 []) `shouldReturn` Right ()
      tagNow folder "t" `shouldReturn` Just "new"
      pushStep folder (bare 1 []) `shouldReturn` Right ()
      tagNow folder "t" `shouldReturn` Just "new"
  it "keep the value that a block gives a tag over the one set beside it" $
    withDir $ \dir -> withFolder dir False small $ \folder -> do
      setTag folder "t" "beside"
      pushStep folder (bare 0 [("t", "own")]) `shouldReturn` Right ()
      tagNow folder "t" `shouldReturn` Just "own"
  it
    "keep the mode of the places and the files left for good when the block that carried them first is \
    \taken back, also after a restart"
    $ withDir
    $ \dir -> do
      withReader dir $ \folder r -> do
        parent <- grow r 1 (genesisNode btcRegTest)
        settleBlockMode (const (return ())) r mode
        setLeftForGood r 3
        carrier <- grow r 1 parent
        takeBack r (hashOf carrier) >>= either (fail . show) (const (return ()))
        getLeftForGood r `shouldReturn` Just 3
        _ <- grow r 6 parent
        settled <- fold folder
        settled `shouldSatisfy` (> parent.height)
      withReader dir $ \_ r -> do
        getLeftForGood r `shouldReturn` Just 3
        settleBlockMode (const (return ())) r other
          `shouldThrow` (\ModeChanged {} -> True)
  it "refuse a block that is not the best, and one that the files hold as too deep" $
    withDir $ \dir -> withReader dir $ \folder r -> do
      low <- grow r 1 (genesisNode btcRegTest)
      tip <- grow r 6 low
      settled <- fold folder
      settled `shouldSatisfy` (\h -> h > low.height && h < tip.height)
      back r (hashOf low) `shouldReturn` Left (NotToTakeBack BlockNotBest)
      -- the blocks of the layer go, down to the step of the files
      forM_ [settled + 1 .. tip.height] . const $
        best r >>= back r >>= (`shouldBe` Right ())
      last' <- best r
      back r last' >>= \case
        Left (StepsNotDropped S.TooDeep {}) -> return ()
        given -> expectationFailure ("not refused as too deep: " <> show given)
      best r `shouldReturn` last'
  describe "of a block that moved in the node's files" $ do
    it "keep its new place on disk with the files left for good that pass the old one" $
      withDir $ \dir -> do
        moved <- withReader dir $ \folder r -> do
          b <- growAt r (placeIn 1) (genesisNode btcRegTest)
          noteMended r (hashOf b) (placeIn 4)
          raiseLeftForGood r 3
          _ <- grow r 6 b
          fold folder >>= (`shouldSatisfy` (> b.height))
          return (hashOf b)
        withReader dir $ \_ r -> do
          getLeftForGood r `shouldReturn` Just 3
          getBlockFileVal r moved `shouldReturn` Just (placeIn 4)
    it "are lost together in a crash before the fold of the steps that carry them" $
      withDir $ \dir -> do
        moved <- withReader dir $ \folder r -> do
          b <- growAt r (placeIn 1) (genesisNode btcRegTest)
          raiseLeftForGood r 1
          tip <- grow r 6 b
          _ <- fold folder
          -- set between two steps, then carried by a step that no fold takes
          noteMended r (hashOf b) (placeIn 4)
          raiseLeftForGood r 3
          _ <- grow r 1 tip
          getLeftForGood r `shouldReturn` Just 3
          getBlockFileVal r (hashOf b) `shouldReturn` Just (placeIn 4)
          return (hashOf b)
        withReader dir $ \_ r -> do
          getLeftForGood r `shouldReturn` Just 1
          getBlockFileVal r moved `shouldReturn` Just (placeIn 1)
    it "never have the files left for good on disk past a block without its new place, wherever the crash is" $
      forM_ [0 .. 8] $ \more -> withDir $ \dir -> do
        -- the block mended before some step, the files raised one step later
        moved <- withReader dir $ \folder r -> do
          b <- growAt r (placeIn 1) (genesisNode btcRegTest)
          raiseLeftForGood r 1
          low <- grow r 3 b
          noteMended r (hashOf b) (placeIn 4)
          mid <- grow r 1 low
          raiseLeftForGood r 3
          _ <- grow r more mid
          _ <- fold folder
          return (hashOf b)
        withReader dir $ \_ r -> do
          left <- getLeftForGood r
          place <- getBlockFileVal r moved
          let old = Just (placeIn 1)
              new = Just (placeIn 4)
          (left, place) `shouldSatisfy` (`elem` [(Just 1, old), (Just 1, new), (Just 3, new)])
    it "keep a place that a read found only once a check found the block there" $
      withDir $ \dir -> do
        (noted, checked) <- withReader dir $ \folder r -> do
          a <- growAt r (placeIn 1) (genesisNode btcRegTest)
          b <- growAt r (placeIn 1) a
          noteMoved r (hashOf a) (placeIn 4)
          noteMoved r (hashOf b) (placeIn 5)
          noteChecked r (hashOf b) (placeIn 5)
          getBlockFileVal r (hashOf a) `shouldReturn` Just (placeIn 4)
          _ <- grow r 6 b
          _ <- fold folder
          return (hashOf a, hashOf b)
        withReader dir $ \_ r -> do
          getBlockFileVal r noted `shouldReturn` Just (placeIn 1)
          getBlockFileVal r checked `shouldReturn` Just (placeIn 5)
    it "forget its new place when it is imported again at a third, and keep it for reads while it is taken back" $
      withDir $ \dir -> do
        moved <- withReader dir $ \folder r -> do
          parent <- grow r 1 (genesisNode btcRegTest)
          b <- growAt r (placeIn 1) parent
          noteMended r (hashOf b) (placeIn 2)
          back r (hashOf b) `shouldReturn` Right ()
          getBlockFileVal r (hashOf b) `shouldReturn` Just (placeIn 2)
          mendedCount <$> readTVarIO folder.mended `shouldReturn` 0
          -- noted once more while it is off the chain
          noteMended r (hashOf b) (placeIn 2)
          again <- growAt r (placeIn 3) parent
          hashOf again `shouldBe` hashOf b
          getBlockFileVal r (hashOf b) `shouldReturn` Just (placeIn 3)
          Map.size <$> readTVarIO folder.moved `shouldReturn` 0
          _ <- grow r 6 again
          _ <- fold folder
          return (hashOf b)
        withReader dir $ \_ r -> getBlockFileVal r moved `shouldReturn` Just (placeIn 3)
    it "keep so many places and no more, and hold the files left for good when there are more" $
      withDir $ \dir -> do
        (kept, left) <- withReader dir $ \folder r -> do
          tip <- grow r 1 (genesisNode btcRegTest)
          raiseLeftForGood r 1
          -- as many blocks as a node that wrote all its files again moves
          let hashes = take (maxMended + 2000) (drop 10 (madeUp tip))
          forM_ hashes $ \h -> noteMended r h (placeIn 4)
          movesKept r `shouldReturn` False
          raiseLeftForGood r 3
          -- all are found by this process
          mapM (getBlockFileVal r) hashes >>= (`shouldSatisfy` all (== Just (placeIn 4)))
          _ <- grow r 6 tip
          _ <- fold folder
          tag <- tagNow folder mendedTag
          fmap B8.length tag `shouldSatisfy` maybe False (< 2 * 1024 * 1024)
          return (take maxMended hashes, drop maxMended hashes)
        withReader dir $ \folder r -> do
          getLeftForGood r `shouldReturn` Just 1
          mended <- readTVarIO folder.mended
          (mendedCount mended, isOver mended) `shouldBe` (maxMended, False)
          mapM (getBlockFileVal r) kept >>= (`shouldSatisfy` all (== Just (placeIn 4)))
          mapM (getBlockFileVal r) left >>= (`shouldSatisfy` all (== Nothing))
  describe "with a reorganisation between the two reads of a view" $ do
    it "list a block once, in a view from before it was taken back" $
      withDir $ \dir -> withReader dir $ \folder r -> do
        parent <- grow r 1 (genesisNode btcRegTest)
        b <- grow r 1 parent
        bracket (S.current folder.sediment) S.release $ \older -> do
          back r (hashOf b) `shouldReturn` Right ()
          held <- heldFrom folder r.net r.spanBits r.metrics older
          C.getBlocksAtHeight held.chain b.height `shouldReturn` [hashOf b]
    it "know a block that was taken back and in again, in a view from between the two" $
      withDir $ \dir -> withReader dir $ \folder r -> do
        parent <- grow r 1 (genesisNode btcRegTest)
        b <- grow r 1 parent
        back r (hashOf b) `shouldReturn` Right ()
        bracket (S.current folder.sediment) S.release $ \between -> do
          again <- grow r 1 parent
          hashOf again `shouldBe` hashOf b
          held <- heldFrom folder r.net r.spanBits r.metrics between
          C.getBlocksAtHeight held.chain b.height `shouldReturn` [hashOf b]
        withHeld folder r.net r.spanBits r.metrics $ \now ->
          C.getBlocksAtHeight now.chain b.height `shouldReturn` [hashOf b]
    it "give the head of each block of its own chain, in the files or in memory, when others have its place" $
      withDir $ \dir -> withReader dir $ \folder r -> do
        low <- grow r 4 (genesisNode btcRegTest)
        old <- branch r 600 low
        withHeld folder r.net r.spanBits r.metrics $ \older -> do
          forM_ (reverse old) $ \b -> back r (hashOf b) `shouldReturn` Right ()
          new <- branch r 1200 low
          _ <- grow r 6 (last new)
          settled <- fold folder
          settled `shouldSatisfy` (> (last new).height)
          withHeld folder r.net r.spanBits r.metrics $ \now -> do
            let headers chain = mapM (fmap (fmap (.header)) . C.getBlockHead chain . hashOf)
            headers older.chain (low : old) `shouldReturn` map (Just . (.header)) (low : old)
            headers now.chain (low : new) `shouldReturn` map (Just . (.header)) (low : new)
            headers older.chain new `shouldReturn` [Nothing, Nothing]
  describe "with a layer that is full" $ do
    it "wait before the next step, and go on after a fold" $
      withDir $ \dir -> withFolder dir False small $ \folder -> do
        let pushes = forM_ [0 .. 19] $ \n -> pushStep folder (bare n []) `shouldReturn` Right ()
        importing folder pushes $ \importer -> do
          timeout ending (wait importer) `shouldReturn` Just ()
          bracket (S.current folder.sediment) S.release (return . S.viewStep) `shouldReturn` Just (bare 19 []).id
    it "take a block back, and put another, while no fold can run" $
      withDir $ \dir -> withReader dir $ \folder r ->
        withMVar folder.sediment.upkeep $ \() -> do
          -- the genesis block is a step too
          parent <- grow r (full - 2) (genesisNode btcRegTest)
          tip <- grow r 1 parent
          timeout ending (back r (hashOf tip)) `shouldReturn` Just (Right ())
          again <- timeout ending (grow r 1 parent)
          fmap hashOf again `shouldBe` Just (hashOf tip)
    it "stop, with the damaged file, when the fold that they wait for finds one" $
      withDir $ \dir -> do
        let imports = withReader dir $ \folder r -> do
              tip <- grow r 6 (genesisNode btcRegTest)
              _ <- fold folder
              withMVar folder.sediment.upkeep $ \() -> damage dir
              importing folder (void (grow r 20 tip)) wait
            damaged (ExceptionInLinkedThread _ e) = case fromException e of
              Just (FoldFailed (S.FileDamaged _)) -> True
              _ -> False
        timeout ending imports `shouldThrow` damaged
  where
    -- Sixty seconds: a wait that never ends fails the test, on a slow
    -- machine too.
    ending = 60000000
    withDir f = withSystemTempDirectory "haskoin-store-changes-" (f . (</> "folder"))
    -- two blocks kept, and a fold due at each block above them
    small = FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024}
    withReader :: FilePath -> (Folder -> DatabaseReader 'BtcRegTest -> IO a) -> IO a
    withReader dir f = withFolder dir False small $ \folder ->
      readerOf btcRegTest 20 3 Nothing folder >>= \r -> (initBest r >>= either (fail . show) return) >> f folder r
    mode = SharedFilesMode "/node/blocks" "/node/blocks/index"
    other = SharedFilesMode "/other" "/other/index"

-- | A step that adds nothing to the tables, with these tags.
bare :: Word32 -> [(ByteString, ByteString)] -> Step
bare height tags =
  Step
    { id = StepId {height, hash = B8.pack (show height)},
      appended = [],
      grown = [],
      fills = [],
      bounds = [],
      entries = [],
      records = [],
      tags
    }

-- | The most steps that the layer holds with two kept and a fold at each
-- one above them.
full :: Int
full = 6

-- | Import in a thread of its own while no fold can run, until it waits
-- with a full layer. Then let the folds run, and run an action with it.
importing :: Folder -> IO () -> (Async () -> IO a) -> IO a
importing folder imports action = do
  start <- newEmptyMVar
  withAsync (takeMVar start >> imports) $ \importer -> do
    withMVar folder.sediment.upkeep $ \() -> do
      putMVar start ()
      -- The layer first: before it is full the thread can wait in STM for
      -- something else, for a moment.
      let filled = readTVar folder.sediment.published >>= check . (== Just full) . fmap (Recent.held . (.layer))
      timeout 60000000 (atomically filled) `shouldReturn` Just ()
      blockedWithin 60 [BlockedOnSTM] (asyncThreadId importer) `shouldReturn` Just (ThreadBlocked BlockedOnSTM)
      fmap (Recent.held . (.layer)) <$> readTVarIO folder.sediment.published `shouldReturn` Just full
    action importer

-- | Write over the start of the files of the addresses.
damage :: FilePath -> IO ()
damage dir = do
  files <- filter (\f -> "addresses" `isPrefixOf` f && ".run" `isSuffixOf` f) <$> listDirectory dir
  files `shouldSatisfy` (not . null)
  forM_ files $ \f -> withBinaryFile (dir </> f) ReadWriteMode (`B8.hPut` "damaged")

-- | A tag of the newest view of the folder.
tagNow :: Folder -> ByteString -> IO (Maybe ByteString)
tagNow folder key = bracket (S.current folder.sediment) S.release (\view -> return (S.tag view key))

-- | So many blocks with only a coinbase, on a block; the last of them.
grow :: DatabaseReader 'BtcRegTest -> Int -> BlockNode -> IO BlockNode
grow r n parent = foldM (\on _ -> put on) parent [1 .. n]
  where
    put on = do
      let (block, node) = nextBlock on.height on.header []
      importBlock r block node >>= either (fail . show) (const (return node))

-- | Two blocks with only a coinbase, on a block, with so many seconds
-- between them.
branch :: DatabaseReader 'BtcRegTest -> Word32 -> BlockNode -> IO [BlockNode]
branch r apart parent =
  forM (chainFrom apart parent [[coinbaseTx (parent.height + n)] | n <- [1, 2]]) $ \(block, node) ->
    importBlock r block node >>= either (fail . show) (const (return node))

-- | One block with only a coinbase, on a block, with its places.
growAt :: DatabaseReader 'BtcRegTest -> BlockFileVal -> BlockNode -> IO BlockNode
growAt r val on = do
  let (block, node) = nextBlock on.height on.header []
  importBlockAt r block node val >>= either (fail . show) (const (return node))

-- | A made-up place in a block file, of a block that spends nothing.
placeIn :: Int -> BlockFileVal
placeIn file = BlockFileVal {block = Place {file, offset = 8, size = 200}, undo = Nothing}

-- | The hashes of the chain on a block, without end.
madeUp :: BlockNode -> [BlockHash]
madeUp = map hashOf . drop 1 . iterate (\on -> snd (nextBlock @'BtcRegTest on.height on.header []))

hashOf :: BlockNode -> BlockHash
hashOf node = headerHash node.header

-- | Fold until nothing is due: the height of the step of the files.
fold :: Folder -> IO Word32
fold folder =
  S.maintain folder.sediment >>= \case
    Left e -> fail (show e)
    Right S.Idle -> settledStep folder >>= maybe (fail "nothing was folded") (\step -> return step.height)
    Right _ -> fold folder

-- | The best block of the newest view.
best :: DatabaseReader 'BtcRegTest -> IO BlockHash
best r =
  withHeld (writerFolder r) r.net r.spanBits r.metrics (C.getBestBlock . (.chain))
    >>= maybe (fail "no best block") return

-- | Take a block back, without what it gives.
back :: DatabaseReader 'BtcRegTest -> BlockHash -> IO (Either TakeBackFailure ())
back r h = fmap (const ()) <$> takeBack r h
