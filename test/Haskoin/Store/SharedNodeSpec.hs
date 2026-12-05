-- | A store that reads the block files of the node that it follows
-- (@docs\/shared-files.md@), against the real nodes of both chains in
-- Podman, whose data directory is in the folder of the pod
-- ("Haskoin.Store.Integration.Node", "Haskoin.Store.Node.WatchNodeSpec.sharedNode"):
--
-- * a store that shares the folder of the running node follows its
--   blocks and a reorganisation from the genesis block, and serves the
--   spent outputs of its transactions, which come from the undo records of
--   the node's files;
-- * a store that follows the node from the genesis block, when the node is
--   killed with @SIGKILL@ and makes other blocks over those that it
--   forgot, ends as a store that never saw them;
-- * the program decides where it reads its blocks from its command line:
--   it reads the folder given, refuses with no folder and says what to
--   do, and refuses another folder on its database.
module Haskoin.Store.SharedNodeSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, race, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Exception (onException)
import Control.Monad (forM, forM_, replicateM, replicateM_, unless, void, when, (<=<))
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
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
    TxHash,
    blockHashToHex,
    decodeHex,
    headerHash,
    hexToBlockHash,
    hexToTxHash,
    txHash,
    txHashToHex,
  )
import Haskoin.Store (Store (..), StoreConfig (..), withStore)
import Haskoin.Store.CommandLineSpec (programPath)
import Haskoin.Store.Database.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.IntegrationSpec (Server, difference, getJSON, listening, storeConfig, webConfig)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Node.WatchNodeSpec (sharedNode)
import Haskoin.Store.Web (runWebSocket)
import System.Directory (canonicalizePath, doesDirectoryExist, doesFileExist)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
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
import Test.Podman

spec :: Spec
spec = do
  usable <- runIO podmanReady
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind -> do
    let on what = describe (what <> ", on " <> name kind)
        run test = either pendingWith (const (test kind)) usable
    on "A store that shares the folder of a running node" $
      it "follows blocks and a reorganisation, serves spent outputs of its undo files" $
        run inPlace
    on "A store that shares the files of a node killed with SIGKILL" $
      it "ends as a store that never saw the blocks that the node forgot" $
        run killed
    on "Where the program reads its blocks" $
      it "reads the folder given, refuses without one and says what to do, refuses another folder on its database" $
        run commandLine
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-------------------------------------------------------------------------------
-- The folder of a running node
-------------------------------------------------------------------------------

inPlace :: NodeKind -> IO ()
inPlace kind = withChain "shared-boot" kind [] [valkey "redis"] $ \p node dir blocks -> do
  ensureWallet node
  let net = nodeNetwork kind
  void (varied kind node)
  miner <- getNewAddress node
  void (generateTo node 8 miner)
  (logger, logged) <- keeping
  let cfg =
        (storeConfig net logger (dir </> "store") (valkeyURL p "redis") node)
          { follow = Just (followReading blocks node)
          }
  showingLog logged $ served logger cfg $ \store server -> do
    waitBest store =<< bestOf node
    -- a payment, and a branch of two blocks that the node leaves for four
    to <- getNewAddress node
    void (sendTo node to 350000)
    left <- generateTo node 2 miner
    waitBest store =<< hashOf (last left)
    forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
    void (sendTo node to 450000)
    right <- generateTo node 4 miner
    waitBest store =<< hashOf (last right)
    -- every transaction of the chain, with the outputs that it spends
    top <- heightOf node =<< bestOf node
    spentServed node server top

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
killed kind = withChain "shared-kill" kind [] [valkey "redis-shared", valkey "redis-later"] $ \p node dir blocks -> do
  ensureWallet node
  let net = nodeNetwork kind
      -- Bitcoin Core leaves a file of 64 KiB (-fastprune) after about 255
      -- blocks: the blocks that it forgets cross into the next file. It
      -- forgets six, the deepest reorganisation that a store follows
      -- ('Haskoin.Store.Follow.reorgWindow')
      (early, late) = (151, 6)
  miner <- getNewAddress node
  void (generateTo node 101 miner)
  (logger, logged) <- keeping
  let base folder fleet =
        (storeConfig net logger (dir </> folder) (valkeyURL p fleet) node) {follow = Just (followReading blocks node)}
      shared = base "shared" "redis-shared"
      -- a store started after the crash, on the same files
      later = base "later" "redis-later"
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
    -- checked its chain, and after, when it is off the chain and no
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
    -- a store started after the crash, which never saw them, answers
    -- alike
    served logger later $ \reference fromLater -> do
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
        (status', b) <- getJSON fromLater path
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
              "--redis-url",
              valkeyURL p "redis",
              "--noweb"
            ]
          says text (_, out) = unwords (words (unlines out)) `shouldSatisfy` (text `isInfixOf`)
          refused text result@(code, _) = (code `shouldBe` Just (ExitFailure 1)) >> says text result
      -- a block ends the node's initial download, which a store with an
      -- empty database waits for ("Haskoin.Store.Prepare")
      ensureWallet node
      void (generateTo node 1 =<< getNewAddress node)
      -- the node is on this machine (a Unix socket), and its log path is
      -- inside its container: no folder of this machine is at it
      refusal <- runUntil program (args "refused") (const False)
      refused "Give the folder with --node-blocks DIR" refusal
      says "and keeps none of its own" refusal
      doesDirectoryExist (dir </> "refused" </> net.name </> "db") `shouldReturn` False
      -- the folder given
      sharing <- runUntil program (args "shared" <> ["--node-blocks", blocks]) (reads' "in the node's block files in")
      says ("The store reads the node's block files in " <> blocks) sharing
      -- a copy of the node's folder, which passes every check of a
      -- node's folder, is not the folder of the database
      let copy = dir </> "copy"
      callProcess "cp" ["-r", blocks, copy]
      refused ("Name " <> blocks <> " with --node-blocks")
        =<< runUntil program (args "shared" <> ["--node-blocks", copy]) (const False)
  where
    -- the line of the database that writes the mode
    reads' text line = "The database " `isInfixOf` line && text `isInfixOf` line

-- | Runs the program until a line of what it writes satisfies a test, and
-- then stops it, or until it ends by itself, for two minutes at most:
-- how it ended, if it did by itself, and every line that it wrote.
runUntil :: FilePath -> [String] -> (String -> Bool) -> IO (Maybe ExitCode, [String])
runUntil program args done = do
  outer <- filter ((`notElem` ["NODE_BLOCKS", "OWN_BLOCKS", "BLOCKS_DIR"]) . fst) <$> getEnvironment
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

-- | A pod of a node of small block files ('sharedNode'), with options
-- more, and other containers; the action is given a folder for the test
-- and the node's blocks folder as an absolute path, as the program
-- records it.
withChain ::
  String -> NodeKind -> [String] -> [ContainerSpec] -> (Pod -> Node -> FilePath -> FilePath -> IO a) -> IO a
withChain named kind extra others go = withRamDir $ \dir -> do
  let c = sharedNode kind
  withPod (nodePod named (c {command = c.command <> extra} : others)) $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    blocks <- canonicalizePath node.blocks
    go p node dir blocks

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

-- | A Valkey of the pod under a name of its own: 'redisContainer' on
-- another socket.
valkey :: String -> ContainerSpec
valkey name =
  redisContainer
    { name,
      command = [if arg == socketInside "redis" then socketInside name else arg | arg <- redisContainer.command],
      endpoints = [Native name]
    }

-- | The URL of a Valkey of the pod, as the store reads it.
valkeyURL :: Pod -> String -> String
valkeyURL p name = case address p name of
  UnixSocket path -> "unix:" <> path
  TcpPort host port -> "redis://" <> host <> ":" <> show port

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
          [ Key.fromText to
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
