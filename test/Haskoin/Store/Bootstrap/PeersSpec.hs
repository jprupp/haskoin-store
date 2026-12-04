-- | The bootstrap from the peer-to-peer network: the join that makes the
-- spent outputs, alone; a made-up chain whose blocks are all on the
-- drive, started again with no peer, within its memory; then against three real nodes in Podman, a
-- regtest chain of three thousand blocks taken from the peers, stopped a
-- third of the way and started again while one of the nodes withholds
-- the blocks that it is asked for, which must give what the bootstrap from the files of the
-- first node gives. The download is then timed with one, two and three
-- peers.
module Haskoin.Store.Bootstrap.PeersSpec (spec) where

import Conduit (awaitForever, yield, (.|))
import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Exception (Exception, finally, throwIO)
import Control.Monad (foldM_, forM_, forever, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Foldable (toList)
import Data.Bits (shiftR)
import Data.Serialize qualified as S
import Data.Text (Text)
import Data.Word (Word32, Word64, Word8)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Haskoin qualified as H
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.NodeFiles (diskMagic)
import System.Mem (performMajorGC)
import GHC.Clock (getMonotonicTime)
import Haskoin
  ( Address (..),
    Network (..),
    TxOut (..),
    addrToText,
    btcRegTest,
    headerHash,
    ripemd160,
  )
import Data.Aeson (Value (..))
import Haskoin.Node (Conduits (..), withConnection)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Node.Download (DownloadStats (..))
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model (coinsOfDb, copyFolder)
import Haskoin.Store.Bootstrap.NodeSpec (asked, copyBlocks, settingsIn, varied)
import Haskoin.Store.Bootstrap.Peers
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Validation.Common (Utxo (..))
import System.Directory (copyFile, createDirectoryIfMissing, doesFileExist, listDirectory)
import System.FilePath ((</>))
import Network.Socket (SockAddr)
import System.Log.FastLogger (fromLogStr)
import System.IO (Handle, IOMode (..), hClose, hFlush, openBinaryFile, stdout)
import Test.Hspec
import Test.Podman

spec :: Spec
spec = do
  describe "the join of a bootstrap from peers" joinSpec
  describe "a fetch from peers with every block on the drive" onDriveSpec
  usable <- runIO podmanReady
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    describe ("bootstrap from the peers of " <> name kind) $ case usable of
      Left why -> it "runs three nodes in Podman" (pendingWith why)
      Right () ->
        it "gives what the files of a node give, after a stop and with a peer that stops answering" $
          peersTest kind
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | A key of the join for a transaction named by one byte, and an index.
keyOf :: Word32 -> Word32 -> B.ByteString
keyOf tx index = B.replicate 11 0 <> B.singleton (fromIntegral tx) <> B.pack (bytes index)
  where
    bytes n = [fromIntegral (n `div` (256 ^ k)) | k <- [3, 2, 1, 0 :: Int]]

made :: Word32 -> Word32 -> Word32 -> Bool -> Made
made tx height position coinbase = Made (keyOf tx 0) height position coinbase 5000 "script"

spend :: Word32 -> Word32 -> Word32 -> Word32 -> Wanted
spend tx height position input = Wanted (keyOf tx 0) height 7 position input

joinSpec :: Spec
joinSpec = do
  it "gives each input the output that it spends" $
    joinBucket False [made 1 10 1 False] [spend 1 11 2 0]
      `shouldBe` Right [Resolved 7 11 2 0 10 False 5000 "script"]
  it "takes an output earlier in the same block, and not a later one on Bitcoin" $ do
    joinBucket False [made 1 10 1 False] [spend 1 10 2 0] `shouldSatisfy` either (const False) ((== 1) . length)
    joinBucket False [made 1 10 3 False] [spend 1 10 2 0] `shouldBe` Left (SpentBeforeCreated 10 2 0 10)
  it "takes a later output of the same block on Bitcoin Cash" $
    fmap length (joinBucket True [made 1 10 3 False] [spend 1 10 2 0]) `shouldBe` Right 1
  it "refuses a missing output, and one made only later" $ do
    joinBucket False [made 2 10 1 False] [spend 1 11 2 0] `shouldBe` Left (MissingOutput 11 2 0)
    joinBucket False [made 1 12 1 False] [spend 1 11 2 0] `shouldBe` Left (SpentBeforeCreated 11 2 0 12)
  it "refuses a double spend, naming the first spend and the second" $
    joinBucket False [made 1 10 1 False] [spend 1 13 1 0, spend 1 11 2 0]
      `shouldBe` Left (DoubleSpend (11, 2, 0) (13, 1, 0))
  it "takes the later of two outputs of the same id (BIP 30), and each once" $
    joinBucket False [made 1 10 0 True, made 1 200 0 True] [spend 1 150 1 0, spend 1 400 1 0]
      `shouldBe` Right
        [ Resolved 7 400 1 0 200 True 5000 "script",
          Resolved 7 150 1 0 10 True 5000 "script"
        ]
  it "refuses a coinbase spent before 100 blocks, and takes it at 100" $ do
    joinBucket False [made 1 10 0 True] [spend 1 109 1 0] `shouldBe` Left (ImmatureCoinbase 109 1 0 10)
    fmap length (joinBucket False [made 1 10 0 True] [spend 1 110 1 0]) `shouldBe` Right 1
  it "writes and reads its records" $ do
    let r = Resolved 3 4 5 6 7 True 8 (B.replicate 300 9)
        r' = Resolved 3 4 5 6 7 False 8 ""
    decodeResolved (encodeResolved r <> encodeResolved r') `shouldBe` Right [r, r']
  describe "the amounts of a block" $ do
    let net = btcRegTest
        prev = headerHash net.genesisHeader
        found value = Map.fromList [((5, 1, 0), Resolved 0 5 1 0 1 False value "s")]
        shape claim out = Shape 5 prev [(1, claim), (1, out)]
    it "gives the spent outputs, with a fee" $
      undoOf net (found 3000) (shape (5000000000 + 1000) 2000)
        `shouldBe` Right [[Utxo (TxOut 3000 "s") 1 False]]
    it "refuses a transaction that pays more than it spends" $
      undoOf net (found 1000) (shape 5000000000 2000) `shouldBe` Left (NegativeFee 5 1)
    it "refuses a coinbase that claims more than the subsidy and the fees" $
      undoOf net (found 3000) (shape (5000000000 + 1001) 2000)
        `shouldBe` Left (CoinbaseTooLarge 5 5000001001 5000001000)
    it "refuses an amount out of the range of money" $
      undoOf net (found 3000) (shape 0 (21000000 * 100000000 + 1)) `shouldBe` Left (AmountOutOfRange 5 1)
    it "refuses an input that the join did not resolve" $
      undoOf net Map.empty (shape 0 0) `shouldBe` Left (MissingOutput 5 1 0)

-- | Thrown from the progress of a bootstrap, to stop it.
data StopHere = StopHere
  deriving (Show)

instance Exception StopHere

-- | The margin of the tests: the bootstrap ends ten blocks below the tip.
testMargin :: Int
testMargin = 10

peersTest :: NodeKind -> IO ()
peersTest kind = withThree kind $ \p nodes -> case nodes of
  n0 : _ -> do
    let net = nodeNetwork kind
    chainOfThree kind n0 nodes
    withSystemTempDirectory "haskoin-store-peers" $ \dir -> do
      copyBlocks p kind (dir </> "node")
      let files = (settingsIn net (dir </> "node") (dir </> "files") (asked net n0)) {margin = testMargin}
      fromFiles <- either (fail . describeFailure) pure =<< bootstrap files (\_ -> pure ())
      fromFiles.confirmed `shouldBe` ByNode
      seen <- newIORef Nothing
      let source slow =
            (peerSource (throttled slow) (map (.peer) nodes) False)
              { patience = 120,
                watch = writeIORef seen . Just
              }
          viaPeers slow out =
            (settingsIn net (dir </> "node") (dir </> out) (asked net n0))
              { source = NodePeers (source slow),
                margin = testMargin
              }
      -- stopped a third of the way through the blocks
      stoppedAt <- newIORef 0
      first <- bootstrap (viaPeers 500 "peers") $ \case
        Progress TakeStep n total | total > 0, 3 * n >= total -> writeIORef stoppedAt n >> throwIO StopHere
        _ -> pure ()
      either describeFailure (const "taken whole") first `shouldSatisfy` isInfixOf "StopHere"
      stopped <- readIORef stoppedAt
      stopped `shouldSatisfy` (\n -> n > 0 && n < fromIntegral fromFiles.height)
      -- started again; as soon as the target is pinned, with blocks asked
      -- of every node, the third node stops answering and keeps its
      -- connections: it withholds what it was asked for
      writeIORef seen Nothing
      frozen <- newIORef False
      let freeze = \case
            Progress TakeStep n total -> do
              done <- readIORef frozen
              when (not done && n < total) (writeIORef frozen True >> freezeNode p 2 kind)
            _ -> pure ()
      second <- bootstrap (viaPeers 500 "peers") freeze `finally` thawNode p 2 kind
      viaPeers' <- either (fail . describeFailure) pure second
      viaPeers' `shouldBe` fromFiles
      readIORef frozen `shouldReturn` True
      -- the blocks written before the stop were not asked for again: at
      -- most those after them, and those above the end, are handed over
      stats <- readIORef seen
      let wanted = fromIntegral fromFiles.height
      fmap (.handed) stats `shouldSatisfy` maybe False (<= wanted - stopped + testMargin + 1)
      -- the same settled files, byte for byte, but for the table of the
      -- blocks, which says where each block is in files laid out otherwise
      let settled out = do
            names <- filter (/= "blocks.dat") . sort <$> listDirectory (dir </> out </> "index")
            mapM (\file -> (,) file <$> B.readFile (dir </> out </> "index" </> file)) names
      ofFiles <- settled "files"
      ofPeers <- settled "peers"
      (map fst ofPeers, ofPeers == ofFiles) `shouldBe` (map fst ofFiles, True)
      -- and the same coins in the database
      coinsFiles <- coinsOfDb net (dir </> "files" </> "db")
      coinsPeers <- coinsOfDb net (dir </> "peers" </> "db")
      (length coinsPeers, sort coinsPeers == sort coinsFiles) `shouldBe` (length coinsFiles, True)
      -- the download alone, timed, with one, two and three peers: the
      -- headers and the target of a first run are copied, so that the
      -- download starts at once and the time is that of the blocks
      _ <- timedRun kind net dir nodes "warm" 3 True
      forM_ [1, 2, 3] $ \k -> do
        let out = dir </> ("timed" <> show k)
        copyFolder (dir </> "warm" </> "build" </> "peers" </> "headers") (out </> "build" </> "peers" </> "headers")
        copyFile (dir </> "warm" </> "build" </> "peers-target") (out </> "build" </> "peers-target")
        (n, bytes, secs) <- timedRun kind net dir nodes ("timed" <> show k) k False
        report kind $
          unwords
            [ show k,
              "peer(s):",
              show n,
              "blocks,",
              show bytes,
              "bytes in",
              show secs,
              "s:",
              show (round (fromIntegral n / secs) :: Int),
              "blocks/s,",
              show (fromIntegral bytes / secs / 1e6),
              "MB/s"
            ]
  [] -> expectationFailure "no node"

-- | A bootstrap from so many of the nodes into a folder, keeping its
-- temporary files or not: the blocks of the download, their bytes, and
-- the seconds from its first report of progress to its last. Its log is
-- printed if it fails.
timedRun :: NodeKind -> Network -> FilePath -> [Node] -> String -> Int -> Bool -> IO (Int, Int, Double)
timedRun kind net dir nodes out k keep = do
  marks <- newIORef []
  logged <- newIORef []
  seen <- newIORef Nothing
  let keepLog line = atomicModifyIORef' logged (\ls -> (take 80 (C8.unpack (fromLogStr line) : ls), ()))
      timedSource =
        (peerSource withConnection (map (.peer) (take k nodes)) False)
          { patience = 60,
            watch = writeIORef seen . Just,
            logger = Logger {level = LevelInfo, source = "", push = keepLog}
          }
      settings =
        (settingsIn net (dir </> "node") (dir </> out) Nothing)
          { source = NodePeers timedSource,
            margin = testMargin,
            keepTemporary = keep
          }
      mark = \case
        Progress TakeStep n total -> do
          now <- getMonotonicTime
          atomicModifyIORef' marks (\old -> ((now, n, total) : old, ()))
        -- the download is over: what comes after it is not timed, and is
        -- what the bootstrap of the test did whole, so it stops here
        PeersProgress {} -> throwIO StopHere
        _ -> pure ()
  timed <- bootstrap settings mark
  case timed of
    Right _ -> pure ()
    Left failure | "StopHere" `isInfixOf` describeFailure failure -> pure ()
    Left failure -> do
      readIORef logged >>= mapM_ putStr . reverse
      readIORef seen >>= print
      expectationFailure (show kind <> ": " <> describeFailure failure)
  points <- reverse <$> readIORef marks
  bytes <- maybe 0 (.bytes) <$> readIORef seen
  case (points, reverse points) of
    ((t0, _, _) : _, (t1, n, _) : _) -> pure (n, bytes, max 1e-3 (t1 - t0))
    _ -> (0, bytes, 0) <$ expectationFailure "no progress of the download"

-- | Print a line of measurement.
report :: NodeKind -> String -> IO ()
report kind s = putStrLn ("      [" <> show kind <> "] " <> s) >> hFlush stdout

-- | 'withConnection', with a pause of so many microseconds before each
-- kilobyte of what the peer sends: a slow link, so that a download takes
-- seconds and can be stopped in its middle.
throttled :: Int -> SockAddr -> (Conduits -> IO ()) -> IO ()
throttled pause sa f =
  withConnection sa $ \c ->
    f c {inboundConduit = c.inboundConduit .| awaitForever (mapM_ slowly . pieces)}
  where
    slowly piece = liftIO (threadDelay pause) >> yield piece
    pieces bytes
      | B.null bytes = []
      | otherwise = let (piece, rest) = B.splitAt 1024 bytes in piece : pieces rest

-- | A pod of three nodes of a kind: the first with the index of the
-- statistics of its coins, the others its peers.
withThree :: NodeKind -> (Pod -> [Node] -> IO ()) -> IO ()
withThree kind go =
  withPod (pod "peers" (map spec' [0, 1, 2])) {readyWithin = 120} $ \p -> do
    nodes <- mapM (\i -> nodeAt i kind p) [0, 1, 2]
    mapM_ waitRpc nodes
    go p nodes
  where
    spec' i =
      let c = nodeContainerAt i kind
       in c {command = c.command <> if i == (0 :: Int) then ["-coinstatsindex=1"] else ["-addnode=127.0.0.1:18444"]}

-- | Three thousand blocks on the first node: those of 'varied', forty
-- blocks of eight payments to 2,500 addresses each, about 700 kB a block
-- (a payment of 85 kB, under the 100 kB of a standard transaction), empty
-- blocks, and payments near the tip; then the two other nodes synced to
-- it.
--
-- The payments spend outputs that anyone can spend, which the wallet of
-- the node pays first: made by the wallet, each took from half a second
-- to four, longer as the wallet grew, and the chain more than a minute
-- and a half. The transactions of the wallet are those of 'varied' and
-- those near the tip.
chainOfThree :: NodeKind -> Node -> [Node] -> IO ()
chainOfThree kind n0 nodes = do
  let net = nodeNetwork kind
  ensureWallet n0
  void (varied kind n0)
  miner <- getNewAddress n0
  scripts <-
    maybe (fail "no script of an address") pure $
      mapM (\i -> H.addressToScriptBS (PubKeyAddress (ripemd160 (C8.pack (show i))))) [1 .. 2500 :: Int]
  -- each payment pays 1,000 to each address, and 100,000 to the miner,
  -- more than the least fee of 85 kB
  coins <- anyoneCoins kind net n0 miner 320 (2500 * 1000 + 100000)
  forM_ (zip [1 .. 40 :: Int] (eights coins)) $ \(b, some) -> do
    forM_ some $ \coin -> sendRaw n0 (spendAnyone coin [TxOut 1000 s | s <- scripts])
    void (generateTo n0 1 miner)
    void (generateTo n0 (b `mod` 7) miner)
  height <- blockCount n0
  forM_ (chunks (2950 - height)) (\n -> void (generateTo n0 n miner))
  forM_ [1 .. 5 :: Int] $ \_ -> do
    other <- getNewAddress n0
    void (sendTo n0 other 150000)
    void (generateTo n0 10 miner)
  tip <- bestBlockHash n0
  forM_ (drop 1 nodes) $ \n -> waitFor 180 ((== tip) <$> bestBlockHash n)
  where
    chunks left
      | left <= 0 = []
      | otherwise = min 500 left : chunks (left - 500)
    eights [] = []
    eights xs = let (a, b) = splitAt 8 xs in a : eights b

-- | The script that anyone can spend, @OP_TRUE@, and the output script
-- that pays to its hash, as in "Haskoin.Store.MempoolSpec": both nodes
-- take a spend of it as standard.
anyone :: B.ByteString
anyone = B.concat [B.pack [0xa9, 0x14], S.encode (H.addressHash (B.singleton 0x51)), B.singleton 0x87]

-- | A transaction that spends an output locked by 'anyone'.
spendAnyone :: H.OutPoint -> [TxOut] -> H.Tx
spendAnyone op outs = H.Tx 2 [H.TxIn op (B.pack [0x01, 0x51]) maxBound] outs [] 0

-- | So many confirmed outputs locked by 'anyone', of so much each: the
-- wallet of the node pays one output, a transaction splits it, and a block
-- confirms both.
anyoneCoins :: NodeKind -> Network -> Node -> Text -> Int -> Word64 -> IO [H.OutPoint]
anyoneCoins kind net node miner count each = do
  to <-
    maybe (fail "no address of the script") pure $
      either (const Nothing) Just (H.scriptToAddressBS net anyone) >>= addrToText net
  txid <- sendTo node to (fromIntegral count * each + 100000)
  paid <- rpc node "getrawtransaction" [String txid, Bool True]
  let outs = [o | Just (Array os) <- [field "vout" paid], o <- toList os]
  index <- case [n | o <- outs, isAnyone o, Just (Number n) <- [field "n" o]] of
    [n] -> pure (round n)
    _ -> fail ("the wallet of " <> show kind <> " did not pay the script once")
  hash <- maybe (fail "not a transaction id") pure (H.hexToTxHash txid)
  let split = spendAnyone (H.OutPoint hash index) (replicate count (TxOut each anyone))
  sendRaw node split
  void (generateTo node 1 miner)
  pure [H.OutPoint (H.txHash split) i | i <- [0 .. fromIntegral count - 1]]
  where
    isAnyone o = (field "scriptPubKey" o >>= textField "hex") == Just (H.encodeHex anyone)

-- | Give the node a transaction.
sendRaw :: Node -> H.Tx -> IO ()
sendRaw node tx = void (rpc node "sendrawtransaction" [String (H.encodeHex (S.encode tx))])

blockCount :: Node -> IO Int
blockCount node = do
  answer <- rpc node "getblockcount" []
  maybe (fail "no block count") pure (fromJSONInt answer)
  where
    fromJSONInt v = case v of
      Number n -> Just (round n)
      _ -> Nothing

waitFor :: Int -> IO Bool -> IO ()
waitFor secs check = go (secs * 4)
  where
    go n = do
      ok <- check
      unless ok $ do
        when (n <= 0) (expectationFailure "a node did not sync")
        threadDelay 250000
        go (n - 1)

-- | A fetch started again on a folder whose journal names every block of
-- the target, as after a stop in the steps that make the undo files: it
-- asks no peer for anything, makes the undo files, and keeps within its
-- memory. Before the records step evaluated what it kept, the shapes of
-- a block file held its blocks decoded: this chain took 435 MB, and
-- takes 140 MB.
onDriveSpec :: Spec
onDriveSpec =
  it "makes the undo files with no peer, within its memory" $ do
    enabled <- getRTSStatsEnabled
    unless enabled $ pendingWith "run with +RTS -T to measure the heap"
    withSystemTempDirectory "haskoin-store-on-drive" $ \dir -> do
      tip <- madeUpChain dir 250 1500
      let source = peerSource withConnection [] False
          fetch = fetchFromPeers H.btcRegTest source 0 2 (64 * 1024 * 1024) (dir </> "blocks") (dir </> "build")
      phases <- newIORef []
      let phased phase n total = modifyIORef' phases ((phase, n, total) :)
      (got, peak) <- peakDuring (fetch (\_ _ -> pure ()) phased)
      got `shouldBe` tip
      -- one event for each file, the last of each phase counting them all
      told <- reverse <$> readIORef phases
      forM_ [Records, Join, Undo] $ \phase -> do
        let counts = [(n, total) | (p, n, total) <- told, p == phase]
        map fst counts `shouldSatisfy` (\ns -> sort ns == [1 .. length ns])
        map snd counts `shouldSatisfy` (\ts -> not (null ts) && all (== length ts) ts || phase == Join)
      doesFileExist (peersMarker (dir </> "build")) `shouldReturn` True
      names <- listDirectory (dir </> "blocks")
      sort [drop 3 n | n <- names, take 3 n == "rev"] `shouldBe` sort [drop 3 n | n <- names, take 3 n == "blk"]
      -- 30 MB of blocks, 16 MiB for each of four sets of buckets and
      -- the undo records of one file: about 140 MB measured
      peak `shouldSatisfy` (< 200 * 1024 * 1024)

-- | The most live memory above what was live before, while an action runs,
-- sampled every millisecond from the figures of the last collection.
peakDuring :: IO a -> IO (a, Word64)
peakDuring act = do
  performMajorGC
  base <- (.gc.gcdetails_live_bytes) <$> getRTSStats
  top <- newIORef base
  let sample = forever $ do
        live <- (.gc.gcdetails_live_bytes) <$> getRTSStats
        atomicModifyIORef' top (\t -> (max t live, ()))
        threadDelay 1000
  sampler <- forkIO sample
  r <- act `finally` killThread sampler
  t <- readIORef top
  pure (r, t - base)

-- | The block and temporary folders of a fetch from peers that wrote so
-- many blocks of regtest before it stopped: block files, the journal of
-- every block and the pinned chain, with no peers marker. Each block has a
-- coinbase of so many outputs and, from the height 101, a transaction
-- that spends all those of the coinbase 100 blocks below; every amount is
-- zero. Gives the hash of the last block.
madeUpChain :: FilePath -> Word32 -> Int -> IO H.BlockHash
madeUpChain dir count width = do
  magic <- maybe (throwIO (userError "regtest has no disk magic")) pure (diskMagic net)
  mapM_ (createDirectoryIfMissing True) [blocks, work]
  journal <- openBinaryFile (work </> "journal") WriteMode
  target <- openBinaryFile (dir </> "build" </> "peers-target") WriteMode
  -- the block file, its handle, and how much of it is used
  current <- newIORef (0 :: Int, Nothing :: Maybe Handle, 0 :: Int)
  last' <- newIORef (H.headerHash net.genesisHeader)
  let put height block = do
        let bytes = S.encode block
            size = B.length bytes
        (file, h, at) <- readIORef current >>= \case
          (file, Just h, at) | at + size + 8 <= 128 * 1024 * 1024 -> pure (file, h, at)
          (file, opened, _) -> do
            mapM_ hClose opened
            let file' = maybe file (const (file + 1)) opened
            h <- openBinaryFile (blocks </> ("blk" <> padded file' <> ".dat")) WriteMode
            pure (file', h, 0)
        B.hPut h (B.pack (beBytes magic <> reverse (beBytes (fromIntegral size))))
        B.hPut h bytes
        writeIORef current (file, Just h, at + 8 + size)
        let hash = H.headerHash block.header
            place = map fromIntegral [file, at + 8, size]
        B.hPut journal (B.pack (concatMap beBytes (height : place)) <> S.encode hash)
        B.hPut target (S.encode hash)
        writeIORef last' hash
        pure hash
  genesis <- put 0 (H.genesisBlock net)
  let next prev height = do
        let txs = coinbase height : [spender height | height > 100]
        root <- either (throwIO . userError) pure (H.buildMerkleRoot (map H.txHash txs))
        put height (H.Block (H.BlockHeader 0x20000000 prev root (1700000000 + height) 0x207fffff 0) txs)
  foldM_ next genesis [1 .. count]
  readIORef current >>= \(_, h, _) -> mapM_ hClose h
  hClose journal
  hClose target
  readIORef last'
  where
    net = H.btcRegTest
    blocks = dir </> "blocks"
    work = dir </> "build" </> "peers"
    padded n = let t = show n in replicate (5 - length t) '0' <> t
    script height n = B.pack ([0x76, 0xa9, 0x14] <> beBytes height <> beBytes n <> replicate 12 7 <> [0x88, 0xac])
    coinbase height =
      H.Tx
        1
        [H.TxIn (H.OutPoint nullHash 0xffffffff) (B.pack (beBytes height) <> "made up") 0xffffffff]
        [H.TxOut 0 (script height (fromIntegral n)) | n <- [0 .. width - 1]]
        []
        0
    spender height =
      let spent = H.txHash (coinbase (height - 100))
       in H.Tx
            1
            [H.TxIn (H.OutPoint spent (fromIntegral n)) "" 0xffffffff | n <- [0 .. width - 1]]
            [H.TxOut 0 (script height maxBound)]
            []
            0
    nullHash = "0000000000000000000000000000000000000000000000000000000000000000"
    beBytes :: Word32 -> [Word8]
    beBytes n = [fromIntegral (n `shiftR` k) | k <- [24, 16, 8, 0]]
