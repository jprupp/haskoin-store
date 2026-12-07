-- | The watch of a node's files ("Haskoin.Store.Node.Watch") against the
-- real nodes of both chains in Podman, whose data directory is a folder
-- of this machine that the tests read while the node writes it.
--
-- Each node makes blocks while the watch follows it, leaves a branch for
-- another, flushes its block index when @gettxoutsetinfo@ asks it, makes
-- more blocks, and is killed with @SIGKILL@. Started again, it makes other
-- blocks over the ones that it forgot. The watch must find every block of
-- the new chain, report every place that it gave and that the node wrote
-- over, and never lose a durable place.
--
-- Bitcoin Core runs with @-fastprune@, which starts a new block file at
-- 64 KiB, about 255 regtest blocks: the node then leaves a file before the
-- crash and writes it again after it. Bitcoin Cash Node has no such option
-- and starts a new file at 128 MiB, which these tests do not reach.
--
-- The same pod checks "Haskoin.Store.Node.Locate" on a real node: the log
-- path that it gives, and its folder found from it.
module Haskoin.Store.Node.WatchNodeSpec (spec, sharedNode) where

import Control.Monad (forM, forM_, unless, void)
import Data.Aeson (Value (..))
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, hexToBlockHash)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Spends (folderSpends)
import Haskoin.Store.Node.Locate (Ask (..), Decision (..), SharedFolder (..), locateFiles)
import Haskoin.Store.Node.Watch
import Haskoin.Store.NodeFiles (Place (..))
import System.Directory (listDirectory)
import System.FilePath (takeDirectory, (</>))
import Test.Hspec
import Test.Podman
import Text.Read (readMaybe)

spec :: Spec
spec = do
  usable <- runIO podmanReady
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    describe (name kind) $
      it "follows the node's files, and after a SIGKILL vouches only for what it flushed and finds the new chain" $
        case usable of
          Left why -> pendingWith why
          Right () -> crashTest kind
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | How many blocks each step makes: before the flush, after it, and after
-- the crash. Bitcoin Core crosses a file before the flush, another after
-- it, and a third after the crash.
counts :: NodeKind -> (Int, Int, Int)
counts BitcoinCore = (300, 300, 350)
counts BitcoinCashNode = (100, 40, 60)

-- | A node whose block files are small, so that a few hundred blocks
-- cross several files: @-fastprune@ of Bitcoin Core, which makes files of
-- 64 KiB. Its data directory is in the folder of its pod, as every node of
-- the tests ('Haskoin.Store.Integration.Node.blocks').
sharedNode :: NodeKind -> ContainerSpec
sharedNode kind =
  c {command = c.command <> fastprune}
  where
    c = nodeContainer kind
    fastprune = case kind of
      BitcoinCore -> ["-fastprune"]
      BitcoinCashNode -> []

crashTest :: NodeKind -> IO ()
crashTest kind =
  withPod (nodePod "watch" [sharedNode kind]) $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    ensureWallet node
    addressA <- getNewAddress node
    addressB <- getNewAddress node
    let net = nodeNetwork kind
        blocks = node.blocks
        (early, late, again) = counts kind
    folder <- orFailWith =<< openWatchFolder net blocks (blocks </> "index")
    watch0 <- orFailWith =<< startWatch folder 0
    -- blocks that come while the watch follows: an update and a locate
    -- after each batch, as after each announcement
    (watch1, first) <- mine node folder watch0 addressA early
    -- the node says where its log is, and the store finds its blocks
    -- beside it: inside the container the data directory is in the
    -- folder of the pod, which this machine sees elsewhere
    info <- rpc node "getrpcinfo" []
    textField "logpath" info `shouldBe` Just (T.pack (socketFolder </> "chain" </> "regtest" </> "debug.log"))
    best <- maybe (fail "no best block") pure . hexToBlockHash =<< bestBlockHash node
    let ask = Ask net (Just (takeDirectory blocks </> "debug.log")) Nothing
    locateFiles ask best `shouldReturn` Share SharedFolder {blocks, index = blocks </> "index"}
    -- a branch that the node leaves for a longer one
    tipBefore <- bestBlockHash node
    _ <- rpc node "invalidateblock" [String tipBefore]
    (watch2, branch) <- mine node folder watch1 addressB 3
    let answered = first <> branch
    leftForGood watch2 `shouldBe` 0
    -- a flush: what the last update confirmed becomes durable
    u3 <- updated folder watch2
    u3.change `shouldBe` Unchanged
    void (rpc node "gettxoutsetinfo" [])
    flushedHeight <- blockCount node
    u4 <- updated folder u3.watch
    u4.change `shouldBe` Flushed
    [h | (h, l) <- answered, not (durable u4.watch l.block l.undo)] `shouldBe` []
    let lastFile = maximum [l.block.file | (_, l) <- answered]
    leftForGood u4.watch `shouldBe` lastFile
    -- more blocks, which no flush covers
    (watch5, lost) <- mine node folder u4.watch addressA late
    u6 <- updated folder watch5
    u6.change `shouldBe` Unchanged
    [h | (h, l) <- lost, durable u6.watch l.block l.undo] `shouldBe` []
    -- and this instance of the node vouches for them
    [h | (h, l) <- lost, not (vouched u6.watch l.block l.undo)] `shouldBe` []
    files <- blockFiles blocks
    -- On Bitcoin Core the node left the file of the flush for the next:
    -- left, and not left for good
    leftForGood u6.watch `shouldBe` lastFile
    unless (kind == BitcoinCashNode) $ maximum files `shouldSatisfy` (> lastFile)
    -- killed, and started again
    void $ podman ["kill", "--signal", "KILL", containerName p (nodeContainer kind).name]
    void $ podman ["start", containerName p (nodeContainer kind).name]
    waitRpc node
    -- the node is back at the best block of its flush: every block after
    -- it is forgotten
    blockCount node `shouldReturn` flushedHeight
    u7 <- updated folder u6.watch
    u7.change `shouldBe` Reopened
    -- the new instance vouches for none of the places that the flush did
    -- not cover, and for every one that it did
    [h | (h, l) <- lost, vouched u7.watch l.block l.undo] `shouldBe` []
    [h | (h, l) <- answered, not (durable u7.watch l.block l.undo)] `shouldBe` []
    -- other blocks over the forgotten ones
    (watch8, new) <- mine node folder u7.watch addressB again
    u9 <- updated folder watch8
    -- every place given after the crash holds its block; every place that
    -- went stale holds another
    forM_ new $ \(h, l) -> checkBlockAt folder h l.block >>= (`shouldSatisfy` isRight')
    forM_ lost $ \(h, l) -> checkBlockAt folder h l.block >>= (`shouldSatisfy` (not . isRight'))
    -- and every durable place still holds: no update failed on one
    forM_ answered $ \(h, l) -> checkBlockAt folder h l.block >>= (`shouldSatisfy` isRight')
    -- the new blocks become durable at the next flush
    void (rpc node "gettxoutsetinfo" [])
    u10 <- updated folder u9.watch
    u10.change `shouldBe` Flushed
    [h | (h, l) <- new, not (durable u10.watch l.block l.undo)] `shouldBe` []
  where
    isRight' = either (const False) (const True)

-- | Makes blocks in batches of 50 at most, with an update and a locate of
-- each block after each batch. Every block must be found.
mine :: Node -> WatchFolder -> Watch -> Text -> Int -> IO (Watch, [(BlockHash, Located)])
mine node folder watch0 to count = go watch0 count []
  where
    go w left found
      | left <= 0 = pure (w, found)
      | otherwise = do
          let n = min 50 left
          hashes <- mapMaybe hexToBlockHash <$> generateTo node n to
          u <- updated folder w
          (w', answers) <- locateAll folder u.watch hashes
          located <- forM (zip hashes answers) $ \(h, answer) -> case answer of
            Right l -> pure (h, l)
            Left why -> fail (describeNotYet h why)
          go w' (left - n) (found <> located)

-- | Each block located, as the store does ('Haskoin.Store.Node.Shared.placeOf'):
-- once more after an update if it is not found, and once more after a
-- walk again from the cursors, which a block written over a leftover that
-- a walk had read needs.
locateAll :: WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAll folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <- look w h >>= \case
        (w1, Left _) -> (.watch) <$> updated folder w1 >>= (`look` h) >>= \case
          (w2, Left _) -> (.watch) <$> updated folder (deepen w2) >>= (`look` h)
          found -> pure found
        found -> pure found
      go w' hs (answer : done)
    look w h =
      orFailWith =<< (fmap (fmap (fmap fst)) <$> locate folder (folderSpends folder.blocks) w HeldByNode Nothing h)

-- | The watch after an update.
updated :: WatchFolder -> Watch -> IO Update
updated folder watch = orFailWith =<< updateWatch folder watch

-- | A value, or the test fails with the failure.
orFailWith :: Either WatchFailure a -> IO a
orFailWith = either (fail . describeWatchFailure) pure

-- | The height of the node's best block.
blockCount :: Node -> IO Int
blockCount node =
  rpc node "getblockcount" [] >>= \case
    Number n -> pure (round n)
    other -> fail ("getblockcount: " <> show other)

-- | The numbers of the block files of a folder.
blockFiles :: FilePath -> IO [Int]
blockFiles path = do
  names <- listDirectory path
  pure
    [ number
    | n <- names,
      Just rest <- [T.stripPrefix "blk" (T.pack n)],
      Just digits <- [T.stripSuffix ".dat" rest],
      Just number <- [readMaybe (T.unpack digits)]
    ]
