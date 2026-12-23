-- | The changes of the store's folder: the tags that the store sets beside
-- the blocks, and the taking back of a block. The folds are run here, not
-- waited for.
module Haskoin.Store.Database.FolderSpec (spec) where

import Control.Monad (foldM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as B8
import Data.Word (Word32)
import Haskoin (BlockHash, Net (BtcRegTest), btcRegTest, headerHash)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Database.BlockIndex (ModeChanged (..), getLeftForGood, setLeftForGood, settleBlockMode)
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder (Folder (..), FolderOptions (..), Held (..), pushStep, setTag, settledStep, withFolder, withHeld)
import Haskoin.Store.Database.Logic (TakeBackFailure (..), importBlock, initBest, takeBack, writerFolder)
import Haskoin.Store.Database.Reader (DatabaseReader (..), readerOf)
import Haskoin.Store.Database.Types (BlockMode (..))
import Haskoin.Store.Exception (bracket)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Prepared (ImportException (..))
import Haskoin.Store.TestBlocks (nextBlock)
import Sediment (Step (..), StepId (..))
import Sediment qualified as S
import System.FilePath ((</>))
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
  it "keep the mode of the places and the files left for good when the block that carried them first is taken back, also after a restart" $
    withDir $ \dir -> do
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
  where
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
best r = withHeld (writerFolder r) r.net r.spanBits r.metrics (C.getBestBlock . (.chain)) >>= maybe (fail "no best block") return

-- | Take a block back, without what it gives.
back :: DatabaseReader 'BtcRegTest -> BlockHash -> IO (Either TakeBackFailure ())
back r h = fmap (const ()) <$> takeBack r h
