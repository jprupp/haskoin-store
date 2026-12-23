-- | A store that reads the block files of the node that it follows
-- (@docs\/shared-files.md@), against real nodes in Podman, whose data
-- directory is in the folder of the pod ("Haskoin.Store.Integration.Node",
-- 'sharedNode'):
--
-- * a store that shares the folder of the running node follows its
--   blocks and a reorganisation from the genesis block, and serves the
--   spent outputs of its transactions, which come from the undo records of
--   the node's files. Started again, it gives the same answers, and
--   checks the places of its blocks only if the node started too, and a
--   reorganisation deeper than it keeps stops it, with the marker that has
--   it built again: on both nodes, whose files differ;
-- * on Bitcoin Core, a store that follows the node from the genesis block, when the node is
--   killed with @SIGKILL@ and forgets its newest blocks, waits while the
--   node is behind and takes nothing back, follows on once the node has
--   the blocks again, and takes them back once the node makes other blocks
--   over the places of those that it forgot again and leaves them: it
--   needs nothing of the node's files for that. A watch of
--   the node's files ("Haskoin.Store.Node.Watch") follows the same node
--   beside the store, as the store's own does: the node's flush, its
--   crossing into a new file, and its start after the kill, as a real
--   node writes them, and every place of a new block found, with every
--   place that the node wrote over reported. The same node checks
--   "Haskoin.Store.Node.Locate": the log path that it gives, and its
--   folder found from it;
-- * the program decides where it reads its blocks from its command line:
--   it reads the folder given, refuses with no folder and says what to
--   do, and refuses another folder on its database;
-- * the follower of a new database does what was put off to after the start
--   once: not while its node refuses its calls, and at the end of its first
--   walk, before the store is said to be in sync;
-- * a whole store collects its heap three times once it has caught up with
--   its node ("Haskoin.Store.Heap").
module Haskoin.Store.SharedNodeSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (ExceptionInLinkedThread (..), link, race, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO)
import Control.Exception (SomeException, fromException, onException, throwIO, try)
import Control.Monad (forM, forM_, replicateM, replicateM_, unless, void, when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (decode)
import Data.Bytewise.Json (Value (..), object, toJSON, (.=))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.Functor ((<&>))
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe, isJust, isNothing, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import GHC.Stats (RTSStats (..), getRTSStats)
import Haskoin
  ( BlockHash,
    BlockHeader,
    BlockHeight,
    KnownChain,
    KnownNetwork,
    Network,
    SomeNetwork (..),
    Tx,
    TxHash,
    blockHashToHex,
    decodeHex,
    headerHash,
    hexToBlockHash,
    hexToTxHash,
    txHash,
    txHashToHex,
  )
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..))
import Haskoin.Store (Store (..), StoreClocks (..), StoreConfig (..), defaultClocks, withStore)
import Haskoin.Store.BlockStore.Import (ImporterConfig (..))
import Haskoin.Store.CommandLineSpec (programPath)
import Haskoin.Store.Data (NodeHealth (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Follower (FollowerConfig (..), followerWakeSTM, withFollower)
import Haskoin.Store.Integration.Backoff (holdsWithin)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Spends (folderSpends)
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.IntegrationSpec (Server, getJSON, listening, storeConfig, webConfig)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Manager.Files (startShared)
import Haskoin.Store.Manager.Fleet (connectDB)
import Haskoin.Store.Node.Checked (checkedFile)
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink)
import Haskoin.Store.Node.Locate (Ask (..), Decision (..), SharedFolder (..), locateFiles)
import Haskoin.Store.Node.Watch
  ( Located (..),
    NotYet,
    Update (..),
    Watch,
    WatchFailure,
    WatchFolder (..),
    checkBlockAt,
    deepen,
    describeNotYet,
    describeWatchFailure,
    durable,
    leftForGood,
    locate,
    openWatchFolder,
    startWatch,
    updateWatch,
    vouched,
  )
import Haskoin.Store.Node.Watch qualified as Watch
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeHealth (HealthReads (..))
import Haskoin.Store.Prepare (RebuildNeeded (..), rebuildMarker)
import Haskoin.Store.Services
  ( Backend (..),
    Secret (..),
    Valkey (..),
    backend,
    inProcessOfItsOwn,
    nodeOfRunning,
    requireHeapStats,
    withNodeProcess,
    withSecret,
    withValkey,
  )
import Haskoin.Store.Web (runWebSocket)
import NQE (withPublisher)
import System.Directory (canonicalizePath, doesDirectoryExist, doesFileExist, listDirectory)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (Handle, hGetLine, hIsEOF, hPutStrLn, stderr)
import System.Log.FastLogger (fromLogStr)
import System.Process
  ( CreateProcess (..),
    StdStream (..),
    callProcess,
    createProcess,
    proc,
    terminateProcess,
    waitForProcess,
  )
import System.Timeout (timeout)
import Test.Hspec
import Testbed.Container
import Testbed.Process (killProcess)
import Text.Read (readMaybe)

spec :: Spec
spec = do
  -- the files of the two nodes differ: Bitcoin Core's are masked with a
  -- key, and only Bitcoin Cash Node's undo records hold tokens
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    describe ("A store that shares the folder of a running node, on " <> name kind)
      $ it
        "follows blocks and a reorganisation, serves spent outputs of its undo files, and starts again \
        \on its own files"
      $ inPlace kind
  -- what a node writes after a crash, and what the store does with it, is
  -- the same on both
  describe "A store that shares the files of a node killed with SIGKILL, on Bitcoin Core" $
    it "waits while the node is behind, follows it on, and takes back blocks that the node wrote over" $
      killed BitcoinCore
  -- the rules of the folder are the same for both nodes, and the check of
  -- a folder of Bitcoin Cash Node's is that of "Haskoin.Store.StartSpec",
  -- which finds that node's folder by its log
  describe "Where the program reads its blocks, on Bitcoin Core" $
    it "reads the folder given, refuses without one and says what to do, refuses another folder on its database" $
      commandLine BitcoinCore
  describe "What the follower puts off to after the start, on Bitcoin Core" $
    it "is done once, after the first walk that the node lets end, and before the store is in sync" $
      settles BitcoinCore
  describe "The heap of a store that has started, on Bitcoin Core" $
    -- a process of its own, for its count of collections, in which only
    -- those asked for are major: none when idle (-I0), and an allocation
    -- area larger than what the start allocates
    inProcessOfItsOwn [("GHCRTS", "-I0 -A64m")] "is collected three times once the store has its node's best block" $
      collects BitcoinCore
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-------------------------------------------------------------------------------
-- The folder of a running node
-------------------------------------------------------------------------------

inPlace :: NodeKind -> IO ()
inPlace kind = withChain "shared-boot" kind [] $ \chain dir blocks -> do
  let node = chain.node
  ensureWallet node
  SomeNetwork net <- pure (nodeNetwork kind)
  void (varied kind node)
  miner <- getNewAddress node
  void (generateTo node 8 miner)
  (logger, logged) <- keeping
  let cfg =
        (storeConfig net logger dir chain.redisUrl node)
          { follow = Just (followReading blocks node),
            -- fewer blocks than the chain has, so that most of it goes to
            -- the files of the store
            keep = 4
          }
  (top, paths, first) <- showingLog logged $ served logger cfg $ \store server -> do
    waitBest store =<< bestOf node
    -- a payment, and a branch of two blocks that the node leaves for four
    to <- getNewAddress node
    void (sendTo node to 350000)
    left <- generateTo node 2 miner
    waitBest store =<< hashOf (last left)
    forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
    void (sendTo node to 450000)
    right <- generateTo node 4 =<< getNewAddress node
    waitBest store =<< hashOf (last right)
    -- every transaction of the chain, with the outputs that it spends
    top <- heightOf node =<< bestOf node
    spentServed node server top
    -- both payments, each once, whichever branch had them
    (_, balance) <- getJSON server ("/address/" <> T.unpack to <> "/balance")
    field "confirmed" balance `shouldBe` Just (Number 800000)
    (_, stats) <- getJSON server "/dbstats"
    (field "settled" stats >>= field "height") `shouldSatisfy` (> Just (Number 100))
    txids <- fmap concat . forM [0 .. top] $ \h ->
      rpc node "getblockhash" [Number (fromIntegral h)] >>= \case
        String t -> blockTxids node t
        other -> fail ("getblockhash: " <> show other)
    let paths =
          ["/block/height/" <> show h | h <- [0 .. top]]
            <> ["/transaction/" <> T.unpack t | t <- txids]
            <> [ "/address/" <> T.unpack a <> what
               | a <- [to, miner],
                 what <-
                   ["/balance", "/transactions?limit=200", "/unspent?limit=200"]
               ]
    first <- mapM (answer server) paths
    [path | (path, (status, _)) <- zip paths first, status /= 200] `shouldBe` []
    waitChecked cfg store
    return (top, paths, first)
  -- started again, the store reads its files, the newest blocks from the one
  -- that it left when it stopped, and gives the same answers. The node then
  -- leaves more blocks than the store keeps: it stops, to be built again
  let marker = rebuildMarker cfg.folder
      ofThePlaces = ["Checking where the node's files hold the", "the node has not started again since"]
      -- what the log says of the places of the store's blocks at a start
      startsAgain = do
        earlier <- length <$> logged
        showingLog logged . served logger cfg $ \store server -> do
          waitBest store =<< bestOf node
          waitChecked cfg store
          again <- mapM (answer server) paths
          [path | (path, a, b) <- zip3 paths first again, a /= b] `shouldBe` []
        later <- drop earlier <$> logged
        -- no block is imported again
        filter ("Best block: " `C.isInfixOf`) later `shouldBe` []
        return [said | said <- ofThePlaces, any (said `C.isInfixOf`) later]
  -- it checks the places of its blocks only if the node started since
  startsAgain `shouldReturn` drop 1 ofThePlaces
  void (rpc node "gettxoutsetinfo" [String "none"])
  crash chain
  startsAgain `shouldReturn` take 1 ofThePlaces
  startsAgain `shouldReturn` drop 1 ofThePlaces
  ended <- try . showingLog logged $ served logger cfg $ \store server -> do
    waitBest store =<< bestOf node
    again <- mapM (answer server) paths
    [path | (path, a, b) <- zip3 paths first again, a /= b] `shouldBe` []
    doesFileExist marker `shouldReturn` False
    rpc node "getblockhash" [Number (fromIntegral (top - 5))] >>= \h -> void (rpc node "invalidateblock" [h])
    -- to another address: a block to the same one, of the same second, would
    -- be the block that the node was just told to refuse
    void (generateTo node 8 =<< getNewAddress node)
    threadDelay 120000000
  case ended of
    Left e | Just (RebuildNeeded _) <- rebuildOf e -> doesFileExist marker `shouldReturn` True
    Left e -> throwIO e
    Right () -> expectationFailure "The store did not stop for a reorganisation deeper than it keeps"
  where
    -- the blocks taken back are kept for the life of the process only:
    -- those of a height are compared without them
    answer server path =
      fmap (\case Array v -> toJSON (filter ((/= Just (Bool False)) . field "mainchain") (toList v)); other -> other)
        <$> getJSON server path
    rebuildOf :: SomeException -> Maybe RebuildNeeded
    rebuildOf e
      | Just (ExceptionInLinkedThread _ inner) <- fromException e = rebuildOf inner
      | otherwise = fromException e

-- | Every transaction of the blocks up to a height but the coinbases is
-- served with the amount and the script of each output that it spends,
-- as the node has them.
spentServed :: Node -> Server -> BlockHeight -> IO ()
spentServed node server upTo = do
  results <- fmap concat . forM [1 .. upTo] $ \h -> do
    hash <- rpc node "getblockhash" [Number (fromIntegral h)]
    txids <- case hash of
      String t -> blockTxids node t
      other -> fail ("getblockhash: " <> show other)
    forM (drop 1 txids) $ \txid -> do
      theirs <- spentByNode node txid
      (status, answer) <- getJSON server ("/transaction/" <> T.unpack txid)
      let ours = spentInAnswer answer
          alike = maybe False (\o -> length o == length theirs && and (zipWith sameOutput theirs o)) ours
      return (txid, status == 200 && alike, (h, status, theirs, ours))
  -- a short list: never the answers whole
  [take 600 (show (txid, what)) | (txid, False, what) <- results] `shouldBe` []
  length results `shouldSatisfy` (> 2)

-- | An output that a transaction spends, as the node gives it and as the
-- store does. On Bitcoin Cash the node gives the tokens of an output apart
-- (@tokenData@), and the store gives them in front of the script, as the
-- output holds them: a prefix that starts with the byte @0xef@.
sameOutput :: (Word64, Text, Bool) -> (Word64, Text) -> Bool
sameOutput (value, script, tokens) (value', script')
  | tokens = value == value' && "ef" `T.isPrefixOf` script' && script `T.isSuffixOf` script'
  | otherwise = (value, script) == (value', script')

-- | The amount and the script of each output that a transaction spends,
-- and whether it holds tokens, from the node.
spentByNode :: Node -> Text -> IO [(Word64, Text, Bool)]
spentByNode node txid = do
  tx <- getRawTx node txid
  forM (arrayOf "vin" tx) $ \input -> do
    prev <- maybe (fail "an input names no transaction") pure (textField "txid" input)
    n <- case field "vout" input of
      Just (Number x) -> pure (wholeOf x)
      _ -> fail "an input names no output"
    spent <- getRawTx node prev
    case drop n (arrayOf "vout" spent) of
      output : _ ->
        pure
          ( sats (fromMaybe Null (field "value" output)),
            fromMaybe "" (field "scriptPubKey" output >>= textField "hex"),
            isJust (field "tokenData" output)
          )
      [] -> fail ("no output " <> show n <> " of " <> T.unpack prev)

-- | The same, from the answer of the store.
spentInAnswer :: Value -> Maybe [(Word64, Text)]
spentInAnswer answer = forM (arrayOf "inputs" answer) $ \input ->
  case (field "value" input, textField "pkscript" input) of
    (Just (Number x), Just script) -> Just (wholeOf x, script)
    _ -> Nothing

-------------------------------------------------------------------------------
-- A crash of the node
-------------------------------------------------------------------------------

killed :: NodeKind -> IO ()
killed kind = withChain "shared-kill" kind [] $ \chain dir blocks -> do
  let node = chain.node
  ensureWallet node
  SomeNetwork net <- pure (nodeNetwork kind)
  let -- Bitcoin Core leaves a file of 64 KiB (-fastprune) after about 255
      -- blocks of a coinbase alone: the blocks that it forgets, more than
      -- that, cross into the next file, and so do those that it makes over
      -- their places after the crash
      (early, late) = (151, 300)
  -- a watch of the node's files beside the store's, from the start
  folder <- orFailWith =<< openWatchFolder net blocks (blocks </> "index")
  watch0 <- orFailWith =<< startWatch folder 0
  miner <- getNewAddress node
  void (generateTo node 101 miner)
  -- the node says where its log is, and the store finds its blocks
  -- beside it: inside a container the data directory is in the folder
  -- of the pod, which this machine sees elsewhere
  info <- rpc node "getrpcinfo" []
  textField "logpath" info `shouldBe` Just (T.pack chain.logPath)
  let ask = Ask net (Just (takeDirectory node.blocks </> "debug.log")) Nothing
  atFirst <- bestOf node
  locateFiles ask atFirst `shouldReturn` Share SharedFolder {blocks = node.blocks, index = node.blocks </> "index"}
  (logger, logged) <- keeping
  let shared =
        (storeConfig net logger dir chain.redisUrl node)
          { follow = Just (followReading blocks node),
            -- more blocks than the node forgets below
            keep = 1000
          }
  showingLog logged $ served logger shared $ \store server -> do
    to <- getNewAddress node
    forM_ [1 .. 3 :: Int] $ \_ -> sendTo node to 1000000
    void (generateTo node early miner)
    -- the watch finds every block so far, none of them durable yet
    (watch1, answered) <- locatedTo node folder watch0
    u2 <- updated folder watch1
    u2.change `shouldBe` Watch.Unchanged
    -- the node flushes: these blocks stay
    void (rpc node "gettxoutsetinfo" [String "none"])
    flushed <- bestOf node
    waitBest store flushed
    u3 <- updated folder u2.watch
    u3.change `shouldBe` Watch.Flushed
    [h | (h, l) <- answered, not (durable u3.watch l.block l.undo)] `shouldBe` []
    let lastFile = maximum [l.block.file | (_, l) <- answered]
    leftForGood u3.watch `shouldBe` lastFile
    -- blocks that no flush covers, coinbases alone, to an address of
    -- their own; the store takes them in from the node's files
    gone <- getNewAddress node
    lost <- generateTo node late gone
    top <- hashOf (last lost)
    waitBest store top
    -- the watch finds them, vouched for by this instance of the node and
    -- not durable; they cross into the next file, which the node left
    -- the file of the flush for, not for good
    lostHashes <- mapM hashOf lost
    u4 <- updated folder u3.watch
    (watch5, lostAt) <- locatedAll folder u4.watch lostHashes
    [h | (h, l) <- lostAt, durable watch5 l.block l.undo] `shouldBe` []
    [h | (h, l) <- lostAt, not (vouched watch5 l.block l.undo)] `shouldBe` []
    files <- blockFiles blocks
    maximum files `shouldSatisfy` (> lastFile)
    leftForGood watch5 `shouldBe` lastFile
    lostBlocks <- forM lost $ \h -> (h,) <$> blockTxids node h
    raws <- forM lost $ \h ->
      rpc node "getblock" [String h, Number 0] >>= \case
        String raw -> return raw
        other -> fail ("getblock: " <> show other)
    -- killed, and started again at its flush: it forgot the blocks
    crash chain
    bestOf node `shouldReturn` flushed
    -- the new instance vouches for none of the places that the flush did
    -- not cover, and for every one that it did
    u6 <- updated folder watch5
    u6.change `shouldBe` Watch.Reopened
    [h | (h, l) <- lostAt, vouched u6.watch l.block l.undo] `shouldBe` []
    [h | (h, l) <- answered, not (durable u6.watch l.block l.undo)] `shouldBe` []
    -- the node is behind the store, which waits and takes nothing back
    waitStop store "the node is behind the store"
    Q.getBestBlock store.db `shouldReturn` Just top
    fst <$> getJSON server "/health" `shouldReturn` 503
    -- the node is given the blocks again, as its peers would give them:
    -- the store follows it on, with nothing taken back
    forM_ raws $ \raw -> rpc node "submitblock" [String raw]
    bestOf node `shouldReturn` top
    waitFollowing store
    Q.getBestBlock store.db `shouldReturn` Just top
    tookBack <- filter ("Taking back block" `C.isInfixOf`) <$> logged
    tookBack `shouldBe` []
    -- killed again, at the same flush, and then a chain of its own over
    -- the places of the blocks that it forgot again
    crash chain
    bestOf node `shouldReturn` flushed
    other <- getNewAddress node
    newHashes <- generateTo node (late + 5) other >>= mapM hashOf
    -- every place of the new chain holds its block; every place that went
    -- stale holds another; every durable place still holds its own
    u7 <- updated folder u6.watch
    (watch8, new) <- locatedAll folder u7.watch newHashes
    forM_ new $ \(h, l) -> checkBlockAt folder h l.block >>= (`shouldSatisfy` isRight')
    forM_ lostAt $ \(h, l) -> checkBlockAt folder h l.block >>= (`shouldSatisfy` (not . isRight'))
    forM_ answered $ \(h, l) -> checkBlockAt folder h l.block >>= (`shouldSatisfy` isRight')
    -- the new blocks are where the forgotten ones were: a forgotten block
    -- asked for is the block or an error, never other bytes
    neverOther net server lostBlocks
    -- the node left the store's best block, and its files no longer hold
    -- it: the store takes it back all the same, from what it keeps of it
    -- in memory, and follows the new chain
    let newTop = last newHashes
    waitBest store newTop
    neverOther net server lostBlocks
    -- a block taken back is gone, or said to be off the main chain
    left <- forM lostBlocks $ \(h, _) -> getJSON server ("/block/" <> T.unpack h <> "?notx=true")
    left `shouldSatisfy` all (\(code, b) -> code == 404 || field "mainchain" b == Just (Bool False))
    (balanceStatus, balance) <- getJSON server ("/address/" <> T.unpack gone <> "/balance")
    (balanceStatus, field "confirmed" balance, field "received" balance)
      `shouldBe` (200, Just (Number 0), Just (Number 0))
    (status, best) <- getJSON server "/block/best?notx=true"
    (status, textField "hash" best) `shouldBe` (200, Just (blockHashToHex newTop))
    -- the new blocks become durable at the node's next flush, given
    -- before an update that came before it
    u9 <- updated folder watch8
    void (rpc node "gettxoutsetinfo" [String "none"])
    u10 <- updated folder u9.watch
    u10.change `shouldBe` Watch.Flushed
    [h | (h, l) <- new, not (durable u10.watch l.block l.undo)] `shouldBe` []
  where
    isRight' = either (const False) (const True)

-- | Kill the node with @SIGKILL@ and start it again, with its wallet.
crash :: Chain -> IO ()
crash chain = do
  let node = chain.node
  chain.kill
  waitRpc node
  -- the wallet of 'ensureWallet', which a node does not load at its
  -- start unless told to
  rpc node "listwallets" [] >>= \case
    Array ws | not (null ws) -> return ()
    _ -> void (rpc node "loadwallet" [String "test"])

-------------------------------------------------------------------------------
-- The watch of the node's files
-------------------------------------------------------------------------------

-- | A node whose block files are small, so that a few hundred blocks
-- cross several files: @-fastprune@ of Bitcoin Core, which makes files of
-- 64 KiB. Its data directory is in the folder of its pod, as every node of
-- the tests ('Haskoin.Store.Integration.Node.blocks'). Bitcoin Cash Node
-- has no such option and starts a new file at 128 MiB, which a test does
-- not reach.
sharedNode :: Secret -> NodeKind -> ContainerSpec
sharedNode secret kind = c {command = c.command <> fastprune kind}
  where
    c = nodeContainer secret kind

-- | The option that makes the block files of a node small.
fastprune :: NodeKind -> [String]
fastprune = \case
  BitcoinCore -> ["-fastprune"]
  BitcoinCashNode -> []

-- | Every block of the node's chain, from block 1 to its best block,
-- located by the watch after an update. Every block must be found.
locatedTo :: (KnownChain n) => Node -> WatchFolder n -> Watch -> IO (Watch, [(BlockHash, Located)])
locatedTo node folder watch = do
  top <- heightOf node =<< bestOf node
  hashes <- forM [1 .. top] $ \h ->
    rpc node "getblockhash" [Number (fromIntegral h)] >>= \case
      String t -> hashOf t
      other -> fail ("getblockhash: " <> show other)
  u <- updated folder watch
  locatedAll folder u.watch hashes

-- | Blocks located, as by 'locateAll'; every one must be found.
locatedAll :: (KnownChain n) => WatchFolder n -> Watch -> [BlockHash] -> IO (Watch, [(BlockHash, Located)])
locatedAll folder watch hashes = do
  (w, answers) <- locateAll folder watch hashes
  located <- forM (zip hashes answers) $ \(h, answer) -> case answer of
    Right l -> pure (h, l)
    Left why -> fail (describeNotYet h why)
  pure (w, located)

-- | Each block located, as the store does ('Haskoin.Store.Node.Shared.placeOf'):
-- once more after an update if it is not found, and once more after a
-- walk again from the cursors, which a block written over a leftover that
-- a walk had read needs.
locateAll :: (KnownChain n) => WatchFolder n -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAll folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <-
        look w h >>= \case
          (w1, Left _) ->
            (.watch) <$> updated folder w1 >>= (`look` h) >>= \case
              (w2, Left _) -> (.watch) <$> updated folder (deepen w2) >>= (`look` h)
              found -> pure found
          found -> pure found
      go w' hs (answer : done)
    look w h =
      orFailWith
        =<< (fmap (fmap (fmap fst)) <$> locate folder (folderSpends folder.blocks) w Watch.HeldByNode Nothing h)

-- | The watch after an update.
updated :: WatchFolder n -> Watch -> IO Update
updated folder watch = orFailWith =<< updateWatch folder watch

-- | A value, or the test fails with the failure.
orFailWith :: Either WatchFailure a -> IO a
orFailWith = either (fail . describeWatchFailure) pure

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

-- | Wait until the follower of a store has stopped with words that say
-- this, by the variable that @\/health@ reads.
waitStop :: Store n -> Text -> IO ()
waitStop store words' = do
  let stopped = atomically $ store.nodeHealth.node >>= \n -> check (maybe False (T.isInfixOf words') n.stop)
  timeout 120000000 stopped >>= maybe (expectationFailure ("The store did not stop: " <> T.unpack words')) return

-- | Wait until the follower of a store follows its node again.
waitFollowing :: Store n -> IO ()
waitFollowing store = do
  let following = atomically $ store.nodeHealth.node >>= \n -> check (isNothing n.stop)
  timeout 120000000 following >>= maybe (expectationFailure "The store does not follow its node again") return

-- | Wait until a store has checked the places of its blocks, or knows that
-- it need not, and the folder of the network says so.
waitChecked :: StoreConfig n -> Store n -> IO ()
waitChecked cfg store = do
  let looked = atomically $ store.nodeHealth.node >>= \n -> check (isNothing n.checking)
  timeout 120000000 looked >>= maybe (expectationFailure "The store did not end its check") return
  holdsWithin 60 (doesFileExist (checkedFile cfg.folder)) `shouldReturn` True

-------------------------------------------------------------------------------
-- The command line
-------------------------------------------------------------------------------

commandLine :: NodeKind -> IO ()
commandLine kind = do
  program <- programPath
  built <- doesFileExist program
  if not built
    then expectationFailure ("The program is not built at " <> program)
    else withRamDir $ \logDir -> do
      -- the refusals rest on a log path with no blocks folder beside it,
      -- where the store's guess finds nothing: a node in a container gives
      -- a path inside it, and a plain process is given a log of its own
      moved <-
        backend <&> \case
          Processes -> ["-coinstatsindex=1", "-debuglogfile=" <> logDir </> "debug.log"]
          Containers -> ["-coinstatsindex=1"]
      withChain "shared-locate" kind moved $ \chain dir blocks -> do
        let node = chain.node
            net = nodeNetwork kind
            args folder =
              [ "--net",
                net.name,
                "--dir",
                dir </> folder,
                "--node-rpc",
                node.url,
                "--redis-url",
                chain.redisUrl,
                "--noweb"
              ]
            says text (_, out) = unwords (words (unlines out)) `shouldSatisfy` (text `isInfixOf`)
            refused text result@(code, _) = (code `shouldBe` Just (ExitFailure 1)) >> says text result
        -- more blocks than the store keeps in memory, so that it builds its
        -- files at its first start ("Haskoin.Store.Prepare"): they record
        -- the folder of the node
        ensureWallet node
        void (generateTo node 130 =<< getNewAddress node)
        -- the node is on this machine, and its log path is
        -- inside its container: no folder of this machine is at it
        refusal <- runUntil program (args "refused") (const False)
        refused "Give the folder with --node-blocks DIR" refusal
        says "and keeps none of its own" refusal
        doesDirectoryExist (dir </> "refused" </> net.name </> "db") `shouldReturn` False
        -- the folder given
        sharing <-
          runUntil program (args "shared" <> ["--node-blocks", blocks]) ("The bootstrap ended at block" `isInfixOf`)
        says ("The store reads the node's block files in " <> blocks) sharing
        -- a copy of the node's folder, which passes every check of a
        -- node's folder, is not the folder of the database
        let copy = dir </> "copy"
        callProcess "cp" ["-r", blocks, copy]
        refused ("Name " <> blocks <> " with --node-blocks")
          =<< runUntil program (args "shared" <> ["--node-blocks", copy]) (const False)

-- | Runs the program until a line of what it writes satisfies a test, and
-- then stops it, or until it ends by itself, for two minutes at most:
-- how it ended, if it did by itself, and every line that it wrote.
runUntil :: FilePath -> [String] -> (String -> Bool) -> IO (Maybe ExitCode, [String])
runUntil program args done = do
  outer <- filter ((`notElem` ["NODE_BLOCKS"]) . fst) <$> getEnvironment
  (_, Just out, Just err, process) <-
    createProcess (proc program args) {std_out = CreatePipe, std_err = CreatePipe, env = Just outer}
  seen <- newIORef []
  found <- newEmptyMVar
  let reading :: Handle -> IO ()
      reading h =
        hIsEOF h >>= \case
          True -> return ()
          False -> do
            line <- hGetLine h
            atomicModifyIORef' seen (\ls -> (line : ls, ()))
            when (done line) (void (tryPutMVar found ()))
            reading h
  withAsync (reading out) $ \a -> withAsync (reading err) $ \b -> do
    ended <- timeout (120 * 1000000) (race (takeMVar found) (waitForProcess process))
    code <- case ended of
      Just (Right code) -> return (Just code)
      _ -> terminateProcess process >> void (waitForProcess process) >> return Nothing
    wait a >> wait b
    (code,) . reverse <$> readIORef seen

-------------------------------------------------------------------------------
-- After the start
-------------------------------------------------------------------------------

-- | What a follower tells of its walks.
data Told = AfterStart | InSync
  deriving (Eq, Show)

settles :: NodeKind -> IO ()
settles kind = withChain "shared-settles" kind [] $ \chain dir blocks -> do
  let node = chain.node
  ensureWallet node
  SomeNetwork net <- pure (nodeNetwork kind)
  void (generateTo node 3 =<< getNewAddress node)
  (logger, logged) <- keeping
  told <- newTVarIO []
  nodeBest <- newTVarIO Nothing
  let files = SharedFolder {blocks, index = blocks </> "index"}
      -- the node refuses the calls of the follower until this file is there
      cookie = dir </> "cookie"
      linkConfig =
        LinkConfig
          { net,
            rpc = node.rpcConfig {credentials = CookieFile cookie},
            zmq = zmqOf node,
            rpcWait = defaultClocks.rpcWait,
            rpcServerTimeout = defaultClocks.rpcServerTimeout,
            logger
          }
      tell t = modifyTVar' told (t :)
      heard = reverse <$> readTVarIO told
      -- the walk that a wake asks for ends in sync
      walked follower n = do
        atomically (followerWakeSTM follower)
        timeout 60000000 (atomically (readTVar told >>= check . (>= n) . length . filter (== InSync)))
          `shouldReturn` Just ()
  showingLog logged $
    connectDB (storeConfig net logger dir chain.redisUrl node) files $ \db -> withPublisher $ \pub -> do
      shared <- startShared net dir files db
      nodeLink <- newNodeLink linkConfig
      let config =
            FollowerConfig
              { importer = ImporterConfig {pub, db, net, onBest = \_ -> return (), stats = Nothing, logger},
                link = nodeLink,
                shared,
                batch = 100,
                keep = 100,
                folder = dir,
                afterStart = atomically (tell AfterStart),
                onSynced = tell InSync,
                logger,
                nodeBest
              }
      withFollower config $ \follower -> do
        atomically (followerWakeSTM follower)
        holdsWithin 60 (any ("Could not follow the node" `C.isInfixOf`) <$> logged) `shouldReturn` True
        heard `shouldReturn` []
        writeFile cookie ("test:" <> node.rpcSecret)
        walked follower (1 :: Int)
        heard `shouldReturn` [AfterStart, InSync]
        void (generateTo node 1 =<< getNewAddress node)
        walked follower 2
        heard `shouldReturn` [AfterStart, InSync, InSync]
        best <- bestOf node
        Q.getBestBlock db `shouldReturn` Just best

-- | A whole store, as its program runs it, but for the web server.
collects :: NodeKind -> IO ()
collects kind = withChain "shared-collects" kind [] $ \chain dir blocks -> do
  requireHeapStats
  let node = chain.node
      majors = (.major_gcs) <$> getRTSStats
  ensureWallet node
  SomeNetwork net <- pure (nodeNetwork kind)
  void (generateTo node 3 =<< getNewAddress node)
  (logger, logged) <- keeping
  let cfg = (storeConfig net logger dir chain.redisUrl node) {follow = Just (followReading blocks node)}
  atFirst <- majors
  showingLog logged $ withStore cfg $ \store -> do
    waitBest store =<< bestOf node
    -- the collections come after the best block is written, and nothing
    -- but the count tells of them
    void (holdsWithin 60 ((>= atFirst + 3) <$> majors))
    atLast <- majors
    atLast - atFirst `shouldBe` 3

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | A node of small block files ('sharedNode') with options more, and a
-- Valkey, on the services of the suite in whichever way they run
-- ("Haskoin.Store.Services"); the action is given a folder for the test
-- and the node's blocks folder as an absolute path, as the program
-- records it.
withChain :: String -> NodeKind -> [String] -> (Chain -> FilePath -> FilePath -> IO a) -> IO a
withChain named kind extra go = withRamDir $ \dir -> withValkey $ \redis -> withSecret $ \secret -> do
  let enter chain = do
        waitRpc chain.node
        blocks <- canonicalizePath chain.node.blocks
        go chain dir blocks
  backend >>= \case
    Containers -> do
      let c = sharedNode secret kind
      withGroup (nodeGroup named [c {command = c.command <> extra}]) $ \p -> do
        node <- nodeOf kind secret.password p
        let containerId = containerName p c.name
        enter
          Chain
            { node,
              redisUrl = redis.url,
              logPath = socketFolder </> "chain" </> "regtest" </> "debug.log",
              kill = void (engine ["kill", "--signal", "KILL", containerId]) >> void (engine ["start", containerId])
            }
    Processes -> withNodeProcess kind secret (fastprune kind <> extra) $ \running -> do
      let node = nodeOfRunning kind secret.password running
      enter
        Chain
          { node,
            redisUrl = redis.url,
            logPath = takeDirectory node.blocks </> "debug.log",
            kill = killProcess running
          }

-- | What a test of the node's files is given: the node, the Valkey, where
-- the node says its log is, and how to kill the node with @SIGKILL@ and
-- start it again with its data.
data Chain = Chain
  { node :: Node,
    redisUrl :: String,
    logPath :: FilePath,
    kill :: IO ()
  }

-- | A store with its web server, while an action runs.
served :: (KnownNetwork n) => Logger -> StoreConfig n -> (Store n -> Server -> IO a) -> IO a
served logger cfg go =
  withStore cfg $ \store -> listening $ \(sock, server) ->
    withAsync (runWebSocket (webConfig logger store) sock) $ \a -> link a >> go store server

-- | A logger that keeps every line from the level of information up, and
-- the lines kept, oldest first.
keeping :: IO (Logger, IO [C.ByteString])
keeping = do
  ref <- newIORef []
  let push l = atomicModifyIORef' ref (\ls -> (fromLogStr l : ls, ()))
  return (Logger {level = LevelInfo, source = "", priorities = False, push}, reverse <$> readIORef ref)

-- | An action that prints the last lines of the log if it fails.
showingLog :: IO [C.ByteString] -> IO a -> IO a
showingLog logged action =
  action `onException` do
    ls <- logged
    -- the lines of the blocks taken in are most of the log
    let others = filter (not . ("Best block: " `C.isInfixOf`)) ls
    hPutStrLn stderr "The log of the stores, but the blocks taken in, and its last lines:"
    forM_ (drop (length others - 150) others <> drop (length ls - 10) ls) (C.hPutStrLn stderr . C.take 400)

-- | What the store answers for blocks and their transactions, by the raw
-- routes and the decoded ones: each answer that is not an error holds the
-- block asked for, or transactions of it, and nothing else. The network
-- says how the bytes of a transaction read.
neverOther :: forall n. (KnownChain n) => Network n -> Server -> [(Text, [Text])] -> IO ()
neverOther _ server blocks = do
  wrong <- fmap concat . forM blocks $ \(h, txids) -> do
    let raw = "/block/" <> T.unpack h <> "/raw"
        txsRaw = "/transactions/block/" <> T.unpack h <> "/raw"
        txs = "/transactions/block/" <> T.unpack h
    (s1, a1) <- getJSON server raw
    (s2, a2) <- getJSON server txsRaw
    (s3, a3) <- getJSON server txs
    let rawRight = case textField "result" a1 of
          Just hex -> (blockHashToHex . headerHash <$> (decodeHeader =<< decodeHex hex)) == Just h
          Nothing -> False
        txsRawRight = all (\t -> fmap (txHashToHex . txHash) (decodeTx t) `elem` map Just txids) (strings a2)
        txsRight = all (`elem` txids) (mapMaybe (textField "txid") (arrayList a3))
    return $
      [raw | s1 == 200, not rawRight]
        <> [txsRaw | s2 == 200, not txsRawRight]
        <> [txs | s3 == 200, not txsRight]
  wrong `shouldBe` []
  where
    decodeHeader bytes = either (const Nothing) Just (decode (B.take 80 bytes)) :: Maybe BlockHeader
    decodeTx t = decodeHex t >>= either (const Nothing) Just . decode :: Maybe (Tx n)
    strings = \case
      String t -> [t]
      Array xs -> concatMap strings (toList xs)
      Object o -> concatMap strings (KeyMap.elems o)
      _ -> []

-- | Waits until the store has a block as its best.
waitBest :: Store n -> BlockHash -> IO ()
waitBest store h = do
  reached <- holdsWithin 240 ((== Just h) <$> Q.getBestBlock store.db)
  unless reached $ expectationFailure ("The store did not reach block " <> T.unpack (blockHashToHex h))

bestOf :: Node -> IO BlockHash
bestOf node = hashOf =<< bestBlockHash node

hashOf :: Text -> IO BlockHash
hashOf t = maybe (fail ("Not a block hash: " <> T.unpack t)) return (hexToBlockHash t)

heightOf :: Node -> BlockHash -> IO BlockHeight
heightOf node h =
  rpc node "getblockheader" [String (blockHashToHex h)] >>= \v -> case field "height" v of
    Just (Number n) -> return (wholeOf n)
    _ -> fail "no height"

-- | The ids of the transactions of a block, from the node.
blockTxids :: Node -> Text -> IO [Text]
blockTxids node hash = do
  block <- rpc node "getblock" [String hash]
  return [t | String t <- arrayOf "tx" block]

-- | The elements of an array, none if it is not one.
arrayList :: Value -> [Value]
arrayList = \case
  Array xs -> toList xs
  _ -> []

-- | The elements of an array of an object, none if it has none.
arrayOf :: Text -> Value -> [Value]
arrayOf key v = case field key v of
  Just (Array xs) -> toList xs
  _ -> []

-- | A chain with coinbases that mature, payments within a block and
-- across blocks, a branch that the node leaves, and tokens on Bitcoin
-- Cash.
varied :: NodeKind -> Node -> IO (Maybe TxHash)
varied kind node = do
  miner <- getNewAddress node
  void (generateTo node 120 miner)
  replicateM_ 4 $ do
    addresses <- replicateM 3 (getNewAddress node)
    forM_ addresses (\a -> sendTo node a 150000)
    void (sendMany node [(a, 70000) | a <- addresses])
    void (generateTo node 1 miner)
  -- a branch of two blocks that the node leaves for a longer one
  left <- generateTo node 2 miner
  forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
  other <- getNewAddress node
  void (sendTo node other 990000)
  void (generateTo node 4 other)
  category <-
    if kind == BitcoinCashNode
      then Just <$> madeTokens node <* generateTo node 1 miner
      else pure Nothing
  void (generateTo node 6 miner)
  pure category

-- | Tokens made and moved once, both in one block. Gives their category.
madeTokens :: Node -> IO TxHash
madeTokens node = do
  coins <- rpc node "listunspent" []
  to <- getNewAddress node
  let large c = case field "amount" c of
        Just (Number n) -> n >= 1
        _ -> False
  coin <- case [c | Array cs <- [coins], c <- foldr (:) [] cs, field "vout" c == Just (Number 0), large c] of
    c : _ -> pure c
    [] -> fail "the wallet has no first output"
  let amount less = case field "amount" coin of
        Just (Number n) -> Number (n - less)
        _ -> Null
      holding less =
        object
          [ to
              .= object
                [ "amount" .= amount less,
                  "tokenData" .= object ["category" .= field "txid" coin, "amount" .= ("1000" :: Text)]
                ]
          ]
      spending txid = toJSON [object ["txid" .= txid, "vout" .= (0 :: Int)]]
      publish raw = do
        signed <- rpc node "signrawtransactionwithwallet" [raw]
        hex <- maybe (fail "no signed transaction") pure (textField "hex" signed)
        rpc node "sendrawtransaction" [String hex]
  genesis <- rpc node "createrawtransaction" [spending (field "txid" coin), toJSON [holding 0.001]] >>= publish
  void (rpc node "createrawtransaction" [spending genesis, toJSON [holding 0.002]] >>= publish)
  case field "txid" coin of
    Just (String t) | Just c <- hexToTxHash t -> pure c
    _ -> fail "no id of the first output"
