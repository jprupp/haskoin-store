-- | A store that shares the block files of the node that it follows
-- (@docs\/shared-files.md@), against the real nodes of both chains in
-- Podman, whose data directory is a folder of this machine
-- ("Haskoin.Store.Node.WatchNodeSpec.sharedNode"):
--
-- * a store bootstrapped in place from the folder of the running node
--   follows blocks and a reorganisation, folds only after the node's
--   flush, and serves the spent outputs of settled transactions, which
--   come from the undo records of the node's files: the store has no
--   block files of its own;
-- * a store that follows the node from the genesis block, when the node is
--   killed with @SIGKILL@ and makes other blocks over those that it
--   forgot, ends as a store that never saw them;
-- * the program decides where it reads its blocks from its command line:
--   it shares the folder given, refuses with no folder and names both
--   options, keeps its own with @--own-blocks@, and refuses a change of
--   either on its database.
module Haskoin.Store.SharedNodeSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, race, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Exception (onException)
import Control.Monad (forM, forM_, unless, void, when, (<=<))
import Data.Aeson (Value (..))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Foldable (toList)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, partition)
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Serialize (decode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Word (Word64)
import Haskoin
  ( BlockHash,
    BlockHeader,
    BlockHeight,
    Network (..),
    Tx,
    blockHashToHex,
    decodeHex,
    headerHash,
    hexToBlockHash,
    txHash,
    txHashToHex,
  )
import Haskoin.Store (SettledConfig (..), Store (..), StoreConfig (..), settledConfig, withStore)
import Haskoin.Store.Bootstrap (HandOver (..), Settings (..), Source (..), bootstrap, describeFailure)
import Haskoin.Store.Bootstrap qualified as Bootstrap
import Haskoin.Store.Bootstrap.Node (nodeFlush)
import Haskoin.Store.Bootstrap.NodeSpec (asked, settingsIn, varied)
import Haskoin.Store.CommandLineSpec (programPath)
import Haskoin.Store.Database.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.EndToEndSpec (valkey, valkeyURL)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.IntegrationSpec (Server, difference, getJSON, grantedBy, listening, storeConfig, webConfig)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Node.WatchNodeSpec (sharedNode)
import Haskoin.Store.NodeRpc (nodeSession)
import Haskoin.Store.Web (runWebSocket)
import System.Directory (canonicalizePath, createDirectory, doesDirectoryExist, doesFileExist)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (Handle, hGetLine, hIsEOF, hPutStrLn, stderr)
import System.Log.FastLogger (fromLogStr)
import System.Process
  ( CreateProcess (..),
    StdStream (..),
    createProcess,
    proc,
    terminateProcess,
    waitForProcess,
  )
import System.Timeout (timeout)
import Test.Hspec
import Test.Podman

spec :: Spec
spec = do
  usable <- runIO podmanReady
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
    let on what = describe (what <> ", on " <> name kind)
        run test = either pendingWith (const (test kind)) usable
    on "A store bootstrapped in place from the folder of a running node" $
      it "follows blocks and a reorganisation, folds after the node's flush, serves spent outputs of its undo files" $
        run inPlace
    on "A store that shares the files of a node killed with SIGKILL" $
      it "ends as a store that never saw the blocks that the node forgot" $
        run killed
    on "Where the program reads its blocks" $
      it "shares the folder given, refuses without one naming both options, keeps its own with --own-blocks" $
        run commandLine
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | The fold depth and the interval of the folds of the stores of these
-- tests: the least depth, so that a hundred blocks make a fold.
depth, every :: BlockHeight
depth = 100
every = 10

-------------------------------------------------------------------------------
-- A bootstrap in place, then the tip
-------------------------------------------------------------------------------

inPlace :: NodeKind -> IO ()
inPlace kind = withChain "shared-boot" kind ["-coinstatsindex=1"] [valkey "redis"] $ \p node dir blocks -> do
  ensureWallet node
  let net = nodeNetwork kind
  void (varied kind node)
  miner <- getNewAddress node
  void (generateTo node 8 miner)
  session <- nodeSession (Just node.rpcSocket)
  let flush = nodeFlush session node.url
      folder = SharedFolder {blocks, index = blocks </> "index"}
      out = dir </> "store"
      settings = (settingsIn net out (asked net node)) {Bootstrap.source = NodeFolder folder flush}
  handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
  (logger, logged) <- keeping
  let cfg =
        (following node (storeConfig net logger out (valkeyURL p "redis") node.peer (grantedBy True kind)))
          { db = settings.dbDir,
            blocks = settings.blocksDir,
            settled = Just (settledConfig settings.indexDir) {depth, every},
            followBlocks = Just blocks
          }
  showingLog logged $ served logger cfg $ \store server -> do
    waitBest store =<< bestOf node
    fmap (.height) <$> Q.getSettled store.db `shouldReturn` Just handOver.height
    -- a payment, and a branch of two blocks that the node leaves for four
    to <- getNewAddress node
    void (sendTo node to 350000)
    left <- generateTo node 2 miner
    waitBest store =<< hashOf (last left)
    forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
    void (sendTo node to 450000)
    right <- generateTo node 4 miner
    waitBest store =<< hashOf (last right)
    -- the blocks of a fold: it waits for the node to flush the places of
    -- the blocks that it would take. A fold is weighed after each block
    -- against the tip of the fleet too, which can be a block behind: one
    -- block at a time, until the store says so
    top <- heightOf node =<< bestOf node
    more <- generateTo node (fromIntegral (handOver.height + depth + every - top)) miner
    waitBest store =<< hashOf (last more)
    let waiting = any ("the fold goes on after the node's next flush" `C.isInfixOf`) <$> logged
    blocksUntil node store miner waiting
    fmap (.height) <$> Q.getSettled store.db `shouldReturn` Just handOver.height
    -- the node flushes; at its next block the fold goes on
    flush `shouldReturn` Right ()
    blocksUntil node store miner (maybe False ((> handOver.height) . (.height)) <$> Q.getSettled store.db)
    settled <- waitSettledAbove store handOver.height
    -- every transaction of the settled blocks, those of the bootstrap and
    -- those of the fold, with the outputs that it spends
    spentServed node server settled.height
    -- the store never made block files of its own
    doesDirectoryExist settings.blocksDir `shouldReturn` False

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
      Just (Number x) -> pure (round x)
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
    (Just (Number x), Just script) -> Just (round x, script)
    _ -> Nothing

-------------------------------------------------------------------------------
-- A crash of the node
-------------------------------------------------------------------------------

killed :: NodeKind -> IO ()
killed kind = withChain "shared-kill" kind [] [valkey "redis-shared", valkey "redis-own"] $ \p node dir blocks -> do
  ensureWallet node
  let net = nodeNetwork kind
      -- Bitcoin Core leaves a file of 64 KiB (-fastprune) after about 255
      -- blocks: the blocks that it forgets cross into the next file
      (early, late) = (150, 60)
  miner <- getNewAddress node
  void (generateTo node 101 miner)
  (logger, logged) <- keeping
  let base folder fleet =
        following node (storeConfig net logger (dir </> folder) (valkeyURL p fleet) node.peer (grantedBy True kind))
      shared = (base "shared" "redis-shared") {followBlocks = Just blocks}
      own = (base "own" "redis-own") {ownBlocks = True}
  showingLog logged $ served logger shared $ \store server -> do
    to <- getNewAddress node
    forM_ [1 .. 3 :: Int] $ \_ -> sendTo node to 1000000
    void (generateTo node early miner)
    -- the node flushes: these blocks stay
    void (rpc node "gettxoutsetinfo" [String "none"])
    flushed <- bestOf node
    waitBest store flushed
    -- blocks that no flush covers, coinbases alone, to an address of
    -- their own; the store takes them in from the node's files
    gone <- getNewAddress node
    lost <- generateTo node late gone
    waitBest store =<< hashOf (last lost)
    lostBlocks <- forM lost $ \h -> (h,) <$> blockTxids node h
    let lostTxs = concatMap snd lostBlocks
    -- killed, and started again at its flush
    let named = containerName p (nodeContainer kind).name
    void (podman ["kill", "--signal", "KILL", named])
    void (podman ["start", named])
    waitRpc node
    -- the wallet of 'ensureWallet', which a node does not load at its
    -- start unless told to
    rpc node "listwallets" [] >>= \case
      Array ws | not (null ws) -> return ()
      _ -> void (rpc node "loadwallet" [String "test"])
    bestOf node `shouldReturn` flushed
    -- more blocks than it forgot, written over their places
    other <- getNewAddress node
    new <- generateTo node (late + 5) other
    top <- hashOf (last new)
    -- the new blocks are where the forgotten ones were, the same size: a
    -- forgotten block asked for at once, maybe before the store has
    -- checked its tip layer, and after, when it is off the chain and no
    -- check looks at it, is the block or an error, never other bytes
    neverOther server lostBlocks
    waitBest store top
    -- the store kept the places of the forgotten blocks, which hold new
    -- blocks now: a read there finds other bytes
    let placesOf = fmap (map (fmap (.block)) . filter isJust) . mapM (getBlockFileVal store.db <=< hashOf)
    lostPlaces <- placesOf lost
    newPlaces <- placesOf new
    filter (`elem` newPlaces) lostPlaces `shouldSatisfy` (not . null)
    neverOther server lostBlocks
    -- the forgotten blocks are off the store's chain, as after any
    -- reorganisation, and their coinbases are gone
    forM_ lost $ \h -> do
      (status, answer) <- getJSON server ("/block/" <> T.unpack h <> "?notx=true")
      (status == 404 || field "mainchain" answer == Just (Bool False)) `shouldBe` True
    -- a store that never saw them answers alike
    served logger own $ \reference fromOwn -> do
      waitBest reference top
      topHeight <- heightOf node top
      newTxs <- concat <$> mapM (blockTxids node) new
      let addresses = map T.unpack [miner, to, gone, other]
          paths =
            ["/block/best?notx=true"]
              <> [ "/block/heights?notx=true&heights=" <> T.unpack (T.intercalate "," (map (T.pack . show) hs))
                 | hs <- chunksOf 50 [0 .. topHeight]
                 ]
              <> ["/transaction/" <> T.unpack t | t <- newTxs <> lostTxs]
              <> concat [["/address/" <> a <> "/balance", "/address/" <> a <> "/transactions"] | a <- addresses]
      -- the blocks at a height are those of the chain and those taken
      -- back, which the store that followed the crash keeps as any store
      -- keeps the blocks of a reorganisation: off its chain
      kept <- newIORef []
      results <- forM paths $ \path -> do
        (status, a) <- getJSON server path
        (status', b) <- getJSON fromOwn path
        a' <-
          if "/block/heights" `isInfixOf` path
            then do
              let (main', off) = partition ((== Just (Bool True)) . field "mainchain") (arrayList a)
              atomicModifyIORef' kept (\ks -> (mapMaybe (textField "hash") off <> ks, ()))
              return (Array (V.fromList main'))
            else return a
        return (path, status, (status, a') == (status', b), take 300 (difference "" a' b))
      -- a short list: never the answers whole
      [(path, what) | (path, _, False, what) <- results] `shouldBe` []
      [path | (path, status, _, _) <- results, status /= 200, not (any (`isInfixOf` path) (map T.unpack lostTxs))]
        `shouldBe` []
      [status | (path, status, _, _) <- results, any (`isInfixOf` path) (map T.unpack lostTxs)]
        `shouldSatisfy` all (== 404)
      -- and the blocks off its chain are those that the node forgot
      readIORef kept >>= (`shouldBe` []) . filter (`notElem` lost)

-------------------------------------------------------------------------------
-- The command line
-------------------------------------------------------------------------------

commandLine :: NodeKind -> IO ()
commandLine kind = do
  program <- programPath
  built <- doesFileExist program
  if not built
    then pendingWith ("The program is not built at " <> program)
    else withChain "shared-locate" kind [] [valkey "redis"] $ \p node dir blocks -> do
      let net = nodeNetwork kind
          args folder =
            [ "--net",
              net.name,
              "--dir",
              dir </> folder,
              "--node-rpc",
              node.url,
              "--node-rpc-socket",
              node.rpcSocket,
              "--node-zmq",
              node.zmq,
              "--redis-url",
              valkeyURL p "redis",
              "--noweb",
              "--no-listen"
            ]
          ownFolder folder = dir </> folder </> net.name </> "blocks"
          says text (_, out) = unwords (words (unlines out)) `shouldSatisfy` (text `isInfixOf`)
          refused text result@(code, _) = (code `shouldBe` Just (ExitFailure 1)) >> says text result
      -- the node is on this machine (a Unix socket), and its log path is
      -- inside its container: no folder of this machine is at it
      refusal <- runUntil program (args "refused") (const False)
      refused "Give the folder with --node-blocks DIR" refusal
      says "or pass --own-blocks to keep a second copy of the blocks" refusal
      doesDirectoryExist (dir </> "refused" </> net.name </> "db") `shouldReturn` False
      -- the folder given: shared, and the store makes no folder of its own
      sharing <- runUntil program (args "shared" <> ["--node-blocks", blocks]) (reads' "in the node's block files in")
      says ("The store reads the node's block files in " <> blocks) sharing
      doesDirectoryExist (ownFolder "shared") `shouldReturn` False
      -- overridden
      owning <- runUntil program (args "own" <> ["--own-blocks"]) (reads' "in block files of the store's own")
      says "The store keeps block files of its own, as --own-blocks asks." owning
      -- and neither database starts with the other choice
      refused "start it with --own-blocks" =<< runUntil program (args "own" <> ["--node-blocks", blocks]) (const False)
      refused ("Let the store read " <> blocks <> " again")
        =<< runUntil program (args "shared" <> ["--own-blocks"]) (const False)
      doesDirectoryExist (ownFolder "shared") `shouldReturn` False
  where
    -- the line of the database that writes the mode
    reads' text line = "The database " `isInfixOf` line && text `isInfixOf` line

-- | Runs the program until a line of what it writes satisfies a test, and
-- then stops it, or until it ends by itself, for two minutes at most:
-- how it ended, if it did by itself, and every line that it wrote.
runUntil :: FilePath -> [String] -> (String -> Bool) -> IO (Maybe ExitCode, [String])
runUntil program args done = do
  outer <- filter ((`notElem` ["MEMPOOL_WAIT", "NODE_BLOCKS", "OWN_BLOCKS"]) . fst) <$> getEnvironment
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
-- Helpers
-------------------------------------------------------------------------------

-- | A pod of a node whose data directory is a folder of this machine, with
-- an option more, and other containers; the action is given the folder of
-- the test and the node's blocks folder as an absolute path.
withChain ::
  String -> NodeKind -> [String] -> [ContainerSpec] -> (Pod -> Node -> FilePath -> FilePath -> IO a) -> IO a
withChain named kind extra others go = withRamDir $ \dir -> do
  let chain = dir </> "chain"
      c = sharedNode kind chain
  createDirectory chain
  withPod (pod named (c {command = c.command <> extra} : others)) {readyWithin = 120} $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    blocks <- canonicalizePath (chain </> "regtest" </> "blocks")
    go p node dir blocks

-- | A configuration that follows the node: its RPC and its ZeroMQ socket,
-- and no peer.
following :: Node -> StoreConfig -> StoreConfig
following node c =
  c
    { followRpc = Just node.url,
      followRpcSocket = Just node.rpcSocket,
      followZmq = Just node.zmq,
      initPeers = []
    }

-- | A store with its web server, while an action runs.
served :: Logger -> StoreConfig -> (Store -> Server -> IO a) -> IO a
served logger cfg go =
  withStore cfg $ \store -> listening $ \(sock, server) ->
    withAsync (runWebSocket (webConfig logger store) sock) $ \a -> link a >> go store server

-- | A logger that keeps every line from the level of information up, and
-- the lines kept, oldest first.
keeping :: IO (Logger, IO [C.ByteString])
keeping = do
  ref <- newIORef []
  let push l = atomicModifyIORef' ref (\ls -> (fromLogStr l : ls, ()))
  return (Logger {level = LevelInfo, source = "", push}, reverse <$> readIORef ref)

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
-- block asked for, or transactions of it, and nothing else.
neverOther :: Server -> [(Text, [Text])] -> IO ()
neverOther server blocks = do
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
    decodeTx t = decodeHex t >>= either (const Nothing) Just . decode :: Maybe Tx
    strings = \case
      String t -> [t]
      Array xs -> concatMap strings (toList xs)
      Object o -> concatMap strings (toList o)
      _ -> []

-- | Makes blocks one at a time, each taken in by the store, until a test
-- holds a second after one: ten blocks at most.
blocksUntil :: Node -> Store -> Text -> IO Bool -> IO ()
blocksUntil node store to holds = go (10 :: Int)
  where
    go n = do
      threadDelay 1000000
      done <- holds
      unless done $ do
        when (n <= 0) $ expectationFailure "Ten blocks did not make the store do what the test waits for"
        mapM_ (waitBest store <=< hashOf) . take 1 . reverse =<< generateTo node 1 to
        go (n - 1)

-- | Waits until the store has a block as its best.
waitBest :: Store -> BlockHash -> IO ()
waitBest store h = go (960 :: Int)
  where
    go n = do
      ok <- (== Just h) <$> Q.getBestBlock store.db
      unless ok $ do
        when (n <= 0) $ expectationFailure ("The store did not reach block " <> T.unpack (blockHashToHex h))
        threadDelay 250000
        go (n - 1)

-- | Waits until the store has folded above a height, and gives its
-- settled block.
waitSettledAbove :: Store -> BlockHeight -> IO SettledVal
waitSettledAbove store height = go (480 :: Int)
  where
    go n =
      Q.getSettled store.db >>= \case
        Just s | s.height > height -> return s
        _ -> do
          when (n <= 0) $ expectationFailure ("The store did not fold above height " <> show height)
          threadDelay 250000
          go (n - 1)

bestOf :: Node -> IO BlockHash
bestOf node = hashOf =<< bestBlockHash node

hashOf :: Text -> IO BlockHash
hashOf t = maybe (fail ("Not a block hash: " <> T.unpack t)) return (hexToBlockHash t)

heightOf :: Node -> BlockHash -> IO BlockHeight
heightOf node h =
  rpc node "getblockheader" [String (blockHashToHex h)] >>= \v -> case field "height" v of
    Just (Number n) -> return (round n)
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

chunksOf :: Int -> [a] -> [[a]]
chunksOf n = \case
  [] -> []
  xs -> take n xs : chunksOf n (drop n xs)
