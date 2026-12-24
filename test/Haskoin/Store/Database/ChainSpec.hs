-- | The reads of a view of the sediment folder
-- ("Haskoin.Store.Database.Chain") give what the chain says, worked out
-- plainly from its blocks ("Haskoin.Store.Database.PlainChain"): on made-up
-- chains of Bitcoin and of Bitcoin Cash, with every kind of script
-- ("Haskoin.Store.Bootstrap.EqualSpec"), a category of tokens, and a
-- transaction of 300 outputs. The view is one of maps, filled with the
-- tables that the chain gives ("Haskoin.Store.Database.StepSpec"), or that
-- of a folder after the import. The rows of the histories have spans of 8
-- numbers, so that a chain crosses many spans.
module Haskoin.Store.Database.ChainSpec (spec, withStore, importPlain, heightBytes) where

import Conduit (runConduit, sinkList, (.|))
import Control.Exception (IOException, try)
import Control.Monad (forM, forM_)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Serial, encode, putBE, runPut)
import Data.Either (isLeft)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub, sort, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust, isJust, listToMaybe)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    KnownNetwork,
    LockTime (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    buildMerkleRoot,
    encodeTokenPrefix,
    fasterBlocksHeight,
    finalSequence,
    genesisBlock,
    headerHash,
    nullOutPoint,
    scriptToAddressBS,
    setFasterBlocksTime,
    sha256,
    txHash,
  )
import Haskoin.Store.BlockFiles (BlockReader)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Bootstrap.EqualSpec (ceilingChain, chainOf)
import Haskoin.Store.Common (Pages, PagesOf (..))
import Haskoin.Store.Cores (newFan)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    zeroBalance,
  )
import Haskoin.Store.Database.BlockIndex qualified as NI
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.BlocksSpec (added, hashOf, moreOf, recordsFrom, timed)
import Haskoin.Store.Database.Bodies qualified as NB
import Haskoin.Store.Database.Chain (ChainView (..))
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder
  ( Folder,
    FolderOptions (..),
    Held (..),
    ownTag,
    settledStep,
    storeOptions,
    withFolder,
    withHeld,
  )
import Haskoin.Store.Database.Layer (keepingLayer)
import Haskoin.Store.Database.Logic qualified as L
import Haskoin.Store.Database.PlainChain
import Haskoin.Store.Database.Reader qualified as NR
import Haskoin.Store.Database.Records
  ( TxRecord (..),
    blockRecordSize,
    decodeTxId,
    encodeTxId,
    encodeTxNumber,
    encodeTxRecord,
    txRecordSize,
    txidKey,
  )
import Haskoin.Store.Database.RefPage (refPageList)
import Haskoin.Store.Database.Schema (Name, blockModeTag, blocksName, leftForGoodTag, spendersName, txidsName, txsName)
import Haskoin.Store.Database.StepSpec (Model (..), plainModel)
import Haskoin.Store.Database.Types
import Haskoin.Store.Histories (foldAll)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Sediment (StepId (..))
import Sediment qualified as S
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "The reads of a view of the sediment folder" $ do
  it "give what the chain says, on chains of Bitcoin" $
    property . withMaxSuccess 10 . forAll (chainOf btcRegTest) $ \blocks ->
      ioProperty (sameReads btcRegTest blocks)
  it "give what the chain says, on chains of Bitcoin Cash" $
    property . withMaxSuccess 10 . forAll (chainOf bchRegTest) $ \blocks ->
      ioProperty (sameReads bchRegTest blocks)
  it "give the tokens of a category" $
    sameReads bchRegTest ceilingChain >>= quickCheck'
  it
    "give what the chain says after the import into a folder, with a block taken back and imported \
    \again, on chains of Bitcoin"
    $ property . withMaxSuccess 10 . forAll (chainOf btcRegTest)
    $ \blocks ->
      ioProperty (folderReads storeOptions btcRegTest blocks)
  it
    "give what the chain says after the import into a folder, with a block taken back and imported \
    \again, on chains of Bitcoin Cash"
    $ property . withMaxSuccess 10 . forAll (chainOf bchRegTest)
    $ \blocks ->
      ioProperty (folderReads storeOptions bchRegTest blocks)
  it
    "give what the chain says with the older blocks in the files and the newest in the recent layer, on \
    \chains of Bitcoin"
    $ property . withMaxSuccess 10 . forAll (chainOf btcRegTest)
    $ \blocks ->
      ioProperty (folderReads folding btcRegTest blocks)
  it
    "give what the chain says with the older blocks in the files and the newest in the recent layer, on \
    \chains of Bitcoin Cash"
    $ property . withMaxSuccess 10 . forAll (chainOf bchRegTest)
    $ \blocks ->
      ioProperty (folderReads folding bchRegTest blocks)
  it "give a block taken back with its transactions, beside the main chain" $
    property . withMaxSuccess 10 . forAll (chainOf btcRegTest) $ \blocks ->
      ioProperty (leftReads btcRegTest blocks)
  it "give the holders of a category of every address type in the order of their bytes" $
    sameReads bchRegTest holdersChain >>= quickCheck'
  it "give the outputs of a transaction of 300 outputs, past output 255" $
    sameReads btcRegTest wideChain >>= quickCheck'
  it
    "give the subsidy of the ticks of each block, where the import passes the switch to one-minute \
    \blocks, and where a branch passes it earlier"
    $
    -- the switch at the median time past of any block of the chain, or after it
    property . withMaxSuccess 10 . forAll (chainOf bchRegTest)
    $ \blocks ->
      forAll (choose (0, length blocks + 2)) $ \k -> forAll (choose (0, length blocks)) $ \back ->
        let time = bchRegTest.genesisHeader.timestamp + 600 * fromIntegral k
         in ioProperty (subsidyReads (setFasterBlocksTime time bchRegTest) blocks back)
  it "give the times of the main chain, which say where it switched to one-minute blocks, and read nothing for them"
    $ property . withMaxSuccess 10
    $ forAll
      ((,,) <$> listOf1 (choose (1, 3000)) <*> choose (0, 40) <*> choose (0, 600))
    $ \(steps, k, extra) -> ioProperty $ do
      let times = scanl (+) 1000000 steps
          heights = [0 .. fromIntegral (length steps)]
          time = 1000000 + k * 600 + extra
          net = setFasterBlocksTime time bchRegTest
      (view, reads') <- counted (blocksView [0])
      let chain = C.chainWith net keyedHash 3 Nothing [] view (timed times)
      found <- mapM (fasterBlocksHeight net (C.getBlockTime chain)) heights
      above <- try @IOException (C.getBlockTime chain (fromIntegral (length times)))
      asked <- reads'
      return $
        conjoin
          [ same
              "switch of the chain up to each block"
              [firstMedianAtOrAfter time (take (fromIntegral h + 1) times) | h <- heights]
              found,
            counterexample "a time above the best block" (isLeft above),
            same "reads" [] asked
          ]
  it "read the ids of numbers in their own order, each once, and give them in the order asked" $ do
    let idOf n = either error id (decodeTxId (encode (sha256 (encode (n :: Word64)))))
        arrays =
          Map.fromList
            [(txsName, (txRecordSize, B.concat [encodeTxRecord (TxRecord (idOf n) 0 0 0) | n <- [0 .. 4999]]))]
    (view, reads') <- counted (mapView arrays (0, Map.empty) Map.empty Map.empty (StepId 0 ""))
    let chain = C.chainWith btcRegTest keyedHash 3 Nothing [] view Blocks.noBlocks
        gives numbers asked = do
          C.getTxIdsIn chain [(n, MemRef 0) | n <- numbers] `shouldReturn` map idOf numbers
          reads' `shouldReturn` [(txsName, from, n) | (from, n) <- asked]
    gives [] []
    gives [7] [(7, 1)]
    gives [10, 3000, 12, 3001, 10, 4999, 11] [(10, 3), (3000, 2), (4999, 1)]
    -- a number more than 100 past the one before starts a read, and so does
    -- one 1,024 past the first
    gives [0, 201, 100] [(0, 101), (201, 1)]
    gives [1100, 1000 .. 0] [(0, 1001), (1100, 1)]
    C.getTxIdsIn chain [(n, MemRef 0) | n <- [5000, 4999]] `shouldThrow` (== C.TxIdsMissing 5000 1)
  it "read a page of numbers in one read for each run of them that goes down" $ do
    let idOf n = either error id (decodeTxId (encode (sha256 (encode (n :: Word64)))))
        arrays =
          Map.fromList
            [(txsName, (txRecordSize, B.concat [encodeTxRecord (TxRecord (idOf n) 0 0 0) | n <- [0 .. 4999]]))]
    (view, reads') <- counted (mapView arrays (0, Map.empty) Map.empty Map.empty (StepId 0 ""))
    -- ten transactions a block, and a block more than @txs@ holds
    let chain = C.chainWith btcRegTest keyedHash 3 Nothing [] view (moreOf (replicate 501 10) Blocks.noBlocks)
        refOf n = TxRef {block = BlockRef (fromIntegral (n `div` 10)) (fromIntegral (n `mod` 10)), txid = idOf n}
        gives numbers asked = do
          refPageList <$> C.refPage chain (VU.fromList numbers) `shouldReturn` map refOf numbers
          reads' `shouldReturn` [(txsName, from, n) | (from, n) <- asked]
    gives [] []
    gives [7] [(7, 1)]
    gives [4999, 4998 .. 2952] [(3976, 1024), (2952, 1024)]
    gives [4999, 3001, 3000, 12, 11, 10] [(4999, 1), (3000, 2), (10, 3)]
    -- a number more than 100 below the one before starts a read, and so
    -- does one 1,024 below the first
    gives [201, 100, 0] [(201, 1), (0, 101)]
    gives [1100, 1000 .. 0] [(100, 1001), (0, 1)]
    -- any other order costs reads, and gives the same
    gives [10, 12, 12, 11, 3000, 10] [(10, 1), (11, 2), (3000, 1), (10, 1)]
    C.refPage chain (VU.fromList [5000, 4999]) `shouldThrow` (== C.TxIdsMissing 5000 1)
    C.refPage chain (VU.fromList [5010, 4999]) `shouldThrow` (== C.NumberUnknown 5010)
  it "read the records of the blocks that are missing, those of a chunk at a time, and no others" $ do
    (view, reads') <- counted (blocksView [0 .. 2499])
    let given others = C.readBlocks view others >>= either fail return
        holdsAll blocks =
          map (Blocks.hashAt blocks) [0 .. 2500] `shouldBe` map (Just . hashOf) [0 .. 2499] <> [Nothing]
    blocks <- given Blocks.noBlocks
    holdsAll blocks
    reads' `shouldReturn` [(blocksName, 0, 1024), (blocksName, 1024, 1024), (blocksName, 2048, 452)]
    _ <- given blocks
    reads' `shouldReturn` []
    -- two blocks of the other step are not of this one
    given (added ([0 .. 1499] <> [9000, 9001])) >>= holdsAll
    reads'
      `shouldReturn` [(blocksName, from, n) | (from, n) <- [(1501, 1), (1500, 1), (1499, 1), (1500, 548), (2048, 452)]]
  it "read the record of a block for its head, and refuse one of another block" $ do
    (view, reads') <- counted (blocksView [0 .. 9])
    blocks <- C.readBlocks view Blocks.noBlocks >>= either fail return
    _ <- reads'
    let chainOver v = C.chainWith btcRegTest keyedHash 3 Nothing [] v blocks
        headIn v h = C.getBlockHead (chainOver v) h
    fmap (\b -> (b.height, headerHash b.header, b.first))
      <$> headIn view (hashOf 7)
      `shouldReturn` Just (7, hashOf 7, 21)
    reads' `shouldReturn` [(blocksName, 7, 1)]
    headIn view (hashOf 10) `shouldReturn` Nothing
    reads' `shouldReturn` []
    headIn (blocksView ([0 .. 6] <> [100 .. 102])) (hashOf 7) `shouldThrow` anyIOException
  where
    -- the view of a folder with only the records of the blocks of these seeds
    blocksView seeds =
      mapView (Map.singleton blocksName (blockRecordSize, recordsFrom 0 seeds)) (0, Map.empty) Map.empty Map.empty $
        StepId (fromIntegral (length seeds) - 1) (encode (hashOf (last seeds)))
    folding = FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024}
    quickCheck' p =
      quickCheckWithResult stdArgs {maxSuccess = 1, chatty = False} p >>= \case
        Success {} -> return ()
        failure -> expectationFailure (output failure)

-- | The first height of the times given at which the median time past of
-- the block (of it and the ten before) is at or after a time, or none: the
-- height at which a chain of Bitcoin Cash switched to one-minute blocks.
firstMedianAtOrAfter :: Word32 -> [Word32] -> Maybe Word32
firstMedianAtOrAfter time times =
  listToMaybe
    [ fromIntegral h
    | h <- [0 .. length times - 1],
      let window = take (min h 10 + 1) (drop (h - min h 10) times),
      sort window !! (length window `div` 2) >= time
    ]

-- | A chain of Bitcoin Cash where one category goes to nine holders: three
-- of each address type that a script gives (pay to public key hash, pay to
-- script hash, pay to script hash of 32 bytes), with bytes that do not sort
-- as the keys of their hashes do, and then moves from one of them to a
-- fourth of the third type. The holders come in the order of their bytes:
-- the type first, then the hash, whatever the length of the address.
holdersChain :: [[Tx 'BchRegTest]]
holdersChain = [[coinbase 1], [coinbase 2, genesis], [coinbase 3, move]]
  where
    coinbase :: Int -> Tx 'BchRegTest
    coinbase h =
      Tx
        1
        [TxIn nullOutPoint (heightBytes h <> "\x00") finalSequence]
        [TxOut (Satoshi 5000000000) (pkh 0x77)]
        []
        (LockTime 0)
    pkh n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
    sh n = "\xa9\x14" <> B.replicate 20 n <> "\x87"
    sh32 n = "\xaa\x20" <> B.replicate 32 n <> "\x87"
    category = txHash (coinbase 1)
    holding amount script =
      TxOut
        (Satoshi 400000000)
        (fromJust (encodeTokenPrefix (TokenData category (TokenAmount amount) Nothing)) <> script)
    genesis =
      Tx
        2
        [TxIn (OutPoint category 0) "" finalSequence]
        ( zipWith
            holding
            [10 ..]
            (concat [[pkh 0x90, pkh 0x20, pkh 0x55], [sh 0x70, sh 0x05, sh 0xa0], [sh32 0x40, sh32 0xf0, sh32 0x01]])
        )
        []
        (LockTime 0)
    move =
      Tx
        2
        [TxIn (OutPoint (txHash genesis) 8) "" finalSequence]
        [holding 3 (sh32 0x33), holding 7 (pkh 0x20)]
        []
        (LockTime 0)

-- | A chain with a transaction of 300 outputs to one address, three of
-- which, 1, 256 and 299, a later block spends: the order of the outputs
-- of a transaction, and the spenders of one wider than 256 outputs.
wideChain :: [[Tx n]]
wideChain = [[coinbase 1 0x11], [coinbase 2 0x22, wide], [coinbase 3 0x33, spend]]
  where
    coinbase :: Int -> Word8' -> Tx n
    coinbase h n =
      Tx
        1
        [TxIn nullOutPoint (heightBytes h <> "\x00") finalSequence]
        [TxOut (Satoshi 5000000000) (pay n)]
        []
        (LockTime 0)
    wide =
      Tx
        2
        [TxIn (OutPoint (txHash (coinbase 1 0x11)) 0) "" finalSequence]
        [TxOut (Satoshi 10000000) (pay 0x44) | _ <- [1 .. 300 :: Int]]
        []
        (LockTime 0)
    spend =
      Tx
        2
        [TxIn (OutPoint (txHash wide) i) "" finalSequence | i <- [1, 256, 299]]
        [TxOut (Satoshi 29000000) (pay 0x55)]
        []
        (LockTime 0)
    pay n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"

type Word8' = Word8

-- | A height in eight bytes, the most significant first.
heightBytes :: Int -> ByteString
heightBytes h = runPut (putBE (fromIntegral h :: Int64))

-- | The seeded hash of the folder, for the tests: 16 bytes of SHA-256.
keyedHash :: ByteString -> ByteString
keyedHash = B.take 16 . encode . sha256

-- | Every read of a view of maps gives what the chain says.
sameReads :: (KnownNetwork n) => Network n -> [[Tx n]] -> IO Property
sameReads net txss = withPlainChain net (chainFrom 600 (genesisNode net) txss) $ \_ plain -> do
  chain <- C.newChain net keyedHash 3 Nothing [] (viewOf net plain) >>= either fail return
  compareReads net plain chain

-- | A sediment folder of these settings, which is empty before the first of
-- its starts: each gives an action the folder, with the layer that the
-- start before it left, and its reader, which reads the block files given.
withStarts ::
  FolderOptions ->
  Network n ->
  BlockReader n ->
  ((forall b. (Folder -> NR.DatabaseReader n -> IO b) -> IO b) -> IO a) ->
  IO a
withStarts opts net files starts =
  withSystemTempDirectory "haskoin-store-folder-" $ \tmp ->
    let dir = tmp </> "folder"
     in starts $ \action ->
          withFolder dir (net.name == bchRegTest.name) opts $ \folder ->
            keepingLayer quiet dir folder $ do
              r <- NR.readerOf net 20 3 Nothing folder
              -- threads that read lists, whatever the cores of the computer
              four <- newFan 4
              action folder r {NR.blockFiles = Just files, NR.fan = four}
  where
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

-- | A folder of 'withStarts', started once.
withStore :: FolderOptions -> Network n -> BlockReader n -> (Folder -> NR.DatabaseReader n -> IO a) -> IO a
withStore opts net files action = withStarts opts net files (\start -> start action)

-- | Import a block at its places in the node's files.
importPlain :: (KnownNetwork n) => NR.DatabaseReader n -> PlainBlock n -> IO ()
importPlain r b = L.importBlockAt r b.block b.node b.places >>= either (fail . show) (const (return ()))

-- | The blocks of a chain imported into a sediment folder through the
-- import ("Haskoin.Store.Database.Logic"), at the places and with the undo
-- records of a node's files: the reads of the newest view give what the
-- chain says. The best block is taken back and imported again first: taken
-- back, the parent is the best block and the block is one taken back at its
-- height; imported again, it is of the main chain. All blocks but the
-- newest @keep@ of the settings are in the files before that, and again
-- when the reads are compared: by the process that imported the blocks, and
-- by the next, which imports none.
folderReads :: (KnownNetwork n) => FolderOptions -> Network n -> [[Tx n]] -> IO Property
folderReads opts net txss = withPlainChain net (chainFrom 600 (genesisNode net) txss) $ \files plain ->
  withStarts opts net files $ \start -> do
    imported <- start $ \folder r -> (.&&.) <$> importedReads opts plain folder r <*> settledReads opts plain folder r
    started <- start (settledReads opts plain)
    return (imported .&&. counterexample "started again" started)

-- | The import of a chain into an empty folder, for 'folderReads'.
importedReads :: (KnownNetwork n) => FolderOptions -> PlainChain n -> Folder -> NR.DatabaseReader n -> IO Property
importedReads opts plain folder r = do
  let net = r.net
      blocks = drop 1 plain.blocks
  -- tags set before the first step, which carries them
  NI.settleBlockMode (const (return ())) r nodeMode
  NI.setLeftForGood r 3
  L.initBest r >>= either (fail . show) return
  L.initBest r >>= either (fail . show) return
  mapM_ (importPlain r) blocks
  folded <- foldedTo r
  taken <- case reverse blocks of
    [] -> return (property True)
    best : _ -> do
      let state = withHeld folder net 3 Nothing $ \held ->
            (,) <$> C.getBestBlock held.chain <*> C.getBlocksAtHeight held.chain best.node.height
      _ <- L.takeBack r best.hash >>= either (fail . show) return
      (tip, atHeight) <- state
      importPlain r best
      (tip', atHeight') <- state
      return $
        conjoin
          [ same "best block after the block is taken back" (Just best.block.header.prev) tip,
            same "blocks at its height when taken back" [best.hash] atHeight,
            same "best block after its import again" (Just best.hash) tip',
            same "blocks at its height after its import again" [best.hash] atHeight'
          ]
  return (same "height of the files after the import" (inFiles opts plain) folded .&&. taken)

-- | Every read of a folder that has the chain, for 'folderReads'.
settledReads :: (KnownNetwork n) => FolderOptions -> PlainChain n -> Folder -> NR.DatabaseReader n -> IO Property
settledReads opts plain folder r = do
  let net = r.net
      blocks = drop 1 plain.blocks
  folded <- foldedTo r
  matched <- withHeld folder net 3 Nothing $ \held -> compareReads net plain held.chain
  -- the bodies, one by one and by blocks, and the raw blocks
  bodies <- NB.chainTxData r [(t.txid, t.place) | t <- plain.txs]
  -- transactions by their ids, with the spenders of their outputs, and
  -- their bytes: the record that confirms an id is the only one read
  ((spent, inBytes), bytesReads) <- NR.withFixed r $ \fixed -> case fixed.db of
    NR.Fixed held -> do
      (view, reads') <- counted held.chain.view
      let at = fixed {NR.db = NR.Fixed held {chain = held.chain {C.view = view}}}
      tds <- NB.chainTxsWith at (\_ td -> return td) (unknownHash : map (.txid) plain.txs)
      _ <- reads'
      raw <- NB.chainTxBytes at (unknownHash : map (.txid) plain.txs)
      ((tds, raw),) <$> reads'
    NR.Live _ -> fail "a live reader for one view"
  byBlocks <- mapM (NB.blockTxDataOrKeys r . blockData) blocks
  raws <- mapM (NI.getRawBlock r . (.hash)) blocks
  leftForGood <- NI.getLeftForGood r
  -- what was set is what the newest view has, though the step that
  -- carried the tags first is far below it
  set <- mapM (ownTag folder) [blockModeTag, leftForGoodTag]
  carried <- withHeld folder net 3 Nothing $ \held -> return (map (S.tag held.view) [blockModeTag, leftForGoodTag])
  NI.settleBlockMode (const (return ())) r nodeMode
  changed <- try (NI.settleBlockMode (const (return ())) r (SharedFilesMode "/other" "/other/index"))
  return $
    conjoin
      [ same "height of the files" (inFiles opts plain) folded,
        matched,
        same "files left for good, from the tag" (Just 3) leftForGood,
        same "tags set" True (all isJust set),
        same "tags of the newest view" set carried,
        same "another mode" True (either (\NI.ModeChanged {} -> True) (const False) changed),
        same "bodies of the transactions" (map txData plain.txs) bodies,
        same
          "transactions with spenders"
          [(t.txid, (txData t) {spenders = spendersOf plain t}) | t <- plain.txs]
          spent,
        same "bytes of the transactions" [(t.txid, encode t.tx) | t <- plain.txs] inBytes,
        same "a transaction with a spender" True (any (not . IntMap.null . (.spenders) . snd) spent),
        same
          "reads of the records of transactions, one for each"
          (length plain.txs)
          (length [() | (name, _, _) <- bytesReads, name == txsName]),
        same "bodies of the blocks" [map txData (txsOf plain b) | b <- blocks] byBlocks,
        same "raw blocks" [Just (encode b.block) | b <- blocks] raws
      ]

-- | The mode of the places of 'folderReads'.
nodeMode :: BlockMode
nodeMode = SharedFilesMode "/node/blocks" "/node/blocks/index"

-- | Fold what is due: the height of the step of the files.
foldedTo :: NR.DatabaseReader n -> IO (Maybe Int)
foldedTo r = foldAll r >> fmap (fromIntegral . (.height)) <$> settledStep (L.writerFolder r)

-- | The height of the step that the files have of a chain, once folded.
inFiles :: FolderOptions -> PlainChain n -> Maybe Int
inFiles opts plain
  | above > opts.keep = Just (above - opts.keep)
  | otherwise = Nothing
  where
    above = length plain.blocks - 1

-- | A chain imported into a folder, then so many blocks taken back and a
-- branch of one block more imported, of coinbases alone and with its blocks
-- two hours apart: every block has the head that the chain says, with its
-- subsidy, before and after.
subsidyReads :: (KnownNetwork n) => Network n -> [[Tx n]] -> Int -> IO Property
subsidyReads net txss back =
  withPlainChain net trunk $ \files plain -> withStarts storeOptions net files $ \start -> start $ \folder r -> do
    let heads chain = withHeld folder net 3 Nothing $ \held ->
          same "heads of the blocks" [Just b.head | b <- chain.blocks]
            <$> mapM (C.getBlockHead held.chain . (.hash)) chain.blocks
    L.initBest r >>= either (fail . show) return
    mapM_ (importPlain r) (drop 1 plain.blocks)
    heightsBefore <- heads plain
    forM_ (take back (reverse plain.blocks)) $ \b -> L.takeBack r b.hash >>= either (fail . show) return
    heightsAfter <- withPlainChain net (kept <> branch) $ \files' plain' -> do
      mapM_ (importPlain r {NR.blockFiles = Just files'}) (drop (length kept + 1) plain'.blocks)
      heads plain'
    return (heightsBefore .&&. counterexample "after the reorganisation" heightsAfter)
  where
    trunk = chainFrom 600 (genesisNode net) txss
    kept = take (length trunk - back) trunk
    fork = maybe (genesisNode net) snd (listToMaybe (reverse kept))
    branch = chainFrom 7200 fork [[coinbase (length kept + i)] | i <- [1 .. back + 1]]
    coinbase h =
      Tx
        1
        [TxIn nullOutPoint (heightBytes h <> "\x01") finalSequence]
        [TxOut (Satoshi 500000000) ("\x76\xa9\x14" <> B.replicate 20 0x77 <> "\x88\xac")]
        []
        (LockTime 0)

-- | A block taken back beside the block of the main chain at its height:
-- it is found by its hash and after the other at its height, with all its
-- transactions, whole and in pages, and it is not of the main chain.
leftReads :: (KnownNetwork n) => Network n -> [[Tx n]] -> IO Property
leftReads net txss = withPlainChain net (chainFrom 600 (genesisNode net) txss) $ \_ plain -> do
  best' <- maybe (fail "no best block") return (listToMaybe (reverse plain.blocks))
  let tip = best'.hash
      mainHead = best'.head
      ids = map (.txid) plain.txs
      header = case mainHead.header of
        BlockHeader v p m t bits _ -> mineHeader (BlockHeader v p m (t + 1) bits)
      hash = headerHash header
      left =
        C.LeftBlock
          { hash,
            head = mainHead {header, main = False, count = length ids},
            txids = ids,
            places = BlockFileVal {block = Place 0 8 285, undo = Nothing}
          }
  chain <- C.newChain net keyedHash 3 Nothing [left] (viewOf net plain) >>= either fail return
  b <- C.getBlockHead chain hash >>= maybe (fail "no head of the block taken back") return
  whole <- C.getBlock chain hash
  pages <- sequence (C.txIdPages chain b 2)
  part <- C.txIdsFrom chain b 1 2
  best <- C.getBestBlock chain
  atHeight <- C.getBlocksAtHeight chain mainHead.height
  heights <- mapM (C.getBlockHeight chain) [tip, hash]
  gone <- C.getBlockHead chain {C.left = []} hash
  goneHeight <- C.getBlockHeight chain {C.left = []} hash
  refused <- try (sequence (C.txIdPages chain {C.left = []} b 2))
  return $
    conjoin
      [ same "main" False b.main,
        same "txids of the block" (Just ids) ((.txs) <$> whole),
        same "pages" ids (concat pages),
        same "sizes of pages" True (all ((<= 2) . length) pages),
        same "part" (take 2 (drop 1 ids)) (if length ids > 2 then part else take 2 (drop 1 ids)),
        same "best block" (Just tip) best,
        same "blocks at the height" [tip, hash] atHeight,
        same "heights of both" (replicate 2 (Just mainHead.height)) heights,
        same "head of a block that is not kept" Nothing gone,
        same "height of a block that is not kept" Nothing goneHeight,
        same "ids of a block that is not kept" (Left (C.LeftBlockUnknown hash)) refused
      ]

-- | A view of maps of the tables that a chain gives
-- ("Haskoin.Store.Database.StepSpec").
viewOf :: (KnownNetwork n) => Network n -> PlainChain n -> ChainView
viewOf net plain = mapView arrays (model.grown, model.slots) index model.runs tip
  where
    model = plainModel net keyedHash 3 plain
    arrays = Map.mapWithKey (\name bytes -> (sizeOf name, bytes)) model.arrays
    sizeOf name
      | name == blocksName = blockRecordSize
      | name == txsName = txRecordSize
      | otherwise = error ("no array " <> show name)
    -- each txid has the number of another transaction too: a candidate that
    -- @txs@ does not confirm
    index =
      Map.fromListWith
        (<>)
        [ ( txidKey t.txid,
            [encodeTxNumber (fromIntegral ((t.number + 1) `mod` model.bound)), encodeTxNumber (fromIntegral t.number)]
          )
        | t <- plain.txs
        ]
    tip = case reverse plain.blocks of
      b : _ -> StepId b.node.height (encode b.hash)
      [] -> error "no blocks"

-- | A view of the arrays (record size and bytes), the slots of
-- @spenders@ (how many and the filled ones), the index @txids@ and the
-- runs given.
mapView ::
  Map Name (Int, ByteString) ->
  (Word64, Map Word64 ByteString) ->
  Map ByteString [ByteString] ->
  Map Name (Map ByteString ByteString) ->
  StepId ->
  ChainView
mapView arrays (slots, spenders) index runs step =
  ChainView
    element
    slot
    ( \name key ->
        if name == txidsName then return (Map.findWithDefault [] key index) else fail ("no index " <> show name)
    )
    (\name key -> return (Map.lookup key =<< Map.lookup name runs))
    range
    count
    (const Nothing)
    (Just step)
  where
    element name from n = case Map.lookup name arrays of
      Just (size, bytes) -> return (B.take (n * size) (B.drop (fromIntegral from * size) bytes))
      Nothing -> fail ("no array " <> show name)
    slot name from n
      | name == spendersName = return [Map.lookup s spenders | s <- takeWhile (< slots) (take n [from ..])]
      | otherwise = fail ("no slots " <> show name)
    range name from = do
      left <- newIORef (Map.toAscList (Map.dropWhileAntitone (< from) (Map.findWithDefault Map.empty name runs)))
      return (atomicModifyIORef' left (\case [] -> ([], Nothing); kv : more -> (more, Just kv)))
    count name
      | name == spendersName = slots
      | otherwise = maybe 0 (\(size, bytes) -> fromIntegral (B.length bytes `div` size)) (Map.lookup name arrays)

-- | A view that keeps what is read of its arrays, and what was read since
-- it was asked last: the array, the first record and how many.
counted :: ChainView -> IO (ChainView, IO [(Name, Word64, Int)])
counted view = do
  seen <- newIORef []
  let element name from n = do
        atomicModifyIORef' seen (\rs -> ((name, from, n) : rs, ()))
        view.element name from n
  return (view {element}, reverse <$> atomicModifyIORef' seen ([],))

-- | The id of a transaction that no block has.
unknownHash :: TxHash
unknownHash = txHash (Tx 9 [] [] [] (LockTime 0))

-- | The transactions of a block.
txsOf :: PlainChain n -> PlainBlock n -> [PlainTx n]
txsOf plain b = take b.head.count (drop (fromIntegral b.head.first) plain.txs)

-- | A block as the API gives it.
blockData :: PlainBlock n -> BlockData n
blockData b =
  BlockData
    { height = b.head.height,
      main = True,
      work = b.head.work,
      header = b.head.header,
      size = b.head.size,
      weight = b.head.weight,
      txs = map txHash b.block.txs,
      outputs = Satoshi b.head.outputs,
      fee = Satoshi b.head.fee,
      subsidy = Satoshi b.head.subsidy
    }

-- | A transaction with the outputs that it spends, without its spenders.
txData :: PlainTx n -> TxData n
txData t =
  TxData
    { block = t.place,
      tx = t.tx,
      prevs = IntMap.fromList [(i, Prev {script = o.script, value = Satoshi o.value}) | (i, o) <- zip [0 ..] t.spends],
      deleted = False,
      rbf = False,
      timestamp = t.time,
      spenders = IntMap.empty
    }

-- | The input that spends an output, if one does.
spenderOf :: PlainChain n -> PlainOutput n -> Maybe Spender
spenderOf plain = \o -> (\(n, index) -> Spender {txid = txids Map.! n, index}) <$> o.spender
  where
    txids = Map.fromList [(t.number, t.txid) | t <- plain.txs]

-- | The inputs that spend the outputs of a transaction, by output.
spendersOf :: PlainChain n -> PlainTx n -> IntMap.IntMap Spender
spendersOf plain = \t -> Map.findWithDefault IntMap.empty t.number made
  where
    spender = spenderOf plain
    made =
      Map.fromListWith
        (<>)
        [(o.maker, IntMap.singleton (fromIntegral o.point.index) s) | o <- plain.outputs, Just s <- [spender o]]

-- | Every read of a view gives what the chain says, on its blocks, its
-- transactions, its addresses and its categories, and on some that it does
-- not have.
compareReads :: forall n. (KnownNetwork n) => Network n -> PlainChain n -> C.Chain n -> IO Property
compareReads net plain chain = do
  four <- newFan 4
  let best = fromIntegral (length plain.blocks) - 1 :: Word32
      txTotal = fromIntegral (length plain.txs) :: Word64
      unknownBlock = case genesisBlock @n of
        Block g _ ->
          headerHash
            (BlockHeader 0x20000000 (headerHash g) (either error id (buildMerkleRoot [unknownHash])) 1 g.bits 0)
      hashes = unknownBlock : map (.hash) plain.blocks
      positions = [BlockRef h p | h <- nub [0, 1, best `div` 2, best, best + 1], p <- [0, 1, maxBound]]
      -- the number that a page from a place starts with: that of the last
      -- transaction of the block for a place past it, none past the best block
      startAt = \case
        BlockRef h p ->
          listToMaybe
            [ min (b.head.first + fromIntegral p) (b.head.first + fromIntegral b.head.count - 1)
            | b <-
                plain.blocks,
              b.head.height == h
            ]
        MemRef {} -> Nothing
      upTo start n = maybe True (n <=) start
      places = Map.fromList [(t.number, t.place) | t <- plain.txs]
      ids = Map.fromList [(t.number, t.txid) | t <- plain.txs]
  -- blocks
  blocks <-
    sequence
      [ same "best block" ((.hash) <$> listToMaybe (reverse plain.blocks)) <$> C.getBestBlock chain,
        same "blocks at heights" (map (\b -> [b.hash]) plain.blocks <> [[]])
          <$> mapM (C.getBlocksAtHeight chain) [0 .. best + 1],
        same "block heads" (Nothing : map (Just . (.head)) plain.blocks) <$> mapM (C.getBlockHead chain) hashes,
        same "blocks" (Nothing : map (Just . blockData) plain.blocks) <$> mapM (C.getBlock chain) hashes,
        same "pages of txids" [chunks 2 (map txHash b.block.txs) | b <- plain.blocks]
          <$> sequence [sequence (C.txIdPages chain b.head 2) | b <- plain.blocks],
        same "checked slots" (Right ()) <$> C.checkSlots chain,
        same "start numbers" (map startAt (MemRef 0 : positions)) <$> mapM (C.startNumber chain) (MemRef 0 : positions)
      ]
  -- transactions
  let ths = unknownHash : map (.txid) plain.txs
      refs = Nothing : map (Just . (.place)) plain.txs
      backwards = reverse plain.txs
      made = Map.fromListWith (flip (<>)) [(o.maker, [o]) | o <- plain.outputs]
      outputsOf t = Map.findWithDefault [] t.number made
      spendersIn = spendersOf plain
      -- each output of each transaction, and one past them
      outpoints =
        concat
          [ [(o.point, Just o) | o <- outputsOf t] <> [(OutPoint t.txid (fromIntegral (length t.tx.outputs)), Nothing)]
          | t <-
              plain.txs
          ]
      -- the coin of an output: none of the genesis block, none that can
      -- never be spent, none that is spent
      coinOf o
        | isJust o.spender || fst (placeParts o.made) == 0 || not (isCoin net o.script) = Nothing
        | otherwise = Just (unspentOf o)
  transactions <-
    sequence
      [ same "tx refs" refs <$> mapM (C.getTxRef chain) ths,
        same "ids of numeric identifiers" [[t.txid] | t <- plain.txs]
          <$> mapM (C.getTxIdsNumbered chain . numericOf . (.txid)) plain.txs,
        same "id of an unknown numeric identifier" [] <$> C.getTxIdsNumbered chain (numericOf unknownHash),
        same "lists of transactions" [(t.txid, t.place) | t <- plain.txs] . map (fmap (.ref)) <$> C.findTxs chain ths,
        same "txids at places" (map (.txid) backwards) <$> C.getTxIdsAt chain (map (.place) backwards),
        same "places and slots of numbers" [(t.place, t.number) | t <- backwards]
          <$> C.withPlaces chain (\p -> mapM (C.placeAt p . (.number)) backwards),
        same "txids in slots" (map (.txid) backwards) <$> C.getTxIdsIn chain [(t.number, t.place) | t <- backwards],
        same "spenders" [o >>= spenderOf plain | (_, o) <- outpoints]
          <$> mapM (C.getChainSpender chain . fst) outpoints,
        same "spenders of transactions" (map spendersIn plain.txs) <$> C.chainSpendersOf chain (map txData plain.txs),
        same "spenders of transactions, the last first" (map spendersIn backwards)
          <$> C.chainSpendersOf chain (map txData backwards),
        same "unspent outputs" [o >>= coinOf | (_, o) <- outpoints] <$> mapM (C.getUnspent chain body . fst) outpoints
      ]
  -- addresses
  let spans = [0 .. fromIntegral (txTotal `div` 8) + 1] :: [Word32]
      starts =
        Nothing : Just maxBound : Just (2 ^ (30 :: Int)) : map Just (nub [0, 1, 7, 8, txTotal `div` 2, txTotal - 1])
      froms = Nothing : map Just positions
      addressBalances = balances plain
      addressCoins = coinsOf plain
      held = tokenBalances plain
      balanceOf a v =
        Balance
          { address = a,
            confirmed = Satoshi v.confirmed,
            unconfirmed = Satoshi v.unconfirmed,
            utxo = v.utxo,
            txs = v.txs,
            received = Satoshi v.received
          }
  addressReads <- fmap concat . forM (Map.toList (histories plain)) $ \(a, entries) -> do
    let entriesFrom start skip = drop skip [e | e <- entries, upTo start e.number]
        coins = Map.findWithDefault [] a addressCoins
        -- the unspent outputs of an address have the address of the key
        unspentFrom from skip = drop skip [unspentOf o | o <- coins, upTo (from >>= startAt) o.maker]
        rowOf sp = [e | e <- entries, e.number `div` 8 == fromIntegral sp]
        limit most = if most > 0 then take most else id
    sequence $
      [ same "balance" (balanceOf a <$> Map.lookup a addressBalances) <$> C.getBalance chain a,
        same "rows" (map rowOf spans) <$> mapM (C.getHistoryRow chain a) spans,
        same "span entries" (map (\sp -> [rowOf sp]) spans)
          <$> mapM (\sp -> C.getSpanEntries chain sp [encode a]) spans,
        same "entry heads" [[take k entries] | k <- [1, 3]] <$> mapM (\k -> C.getEntryHeads chain k [a]) [1, 3],
        same "tx heads" [[places Map.! e.number | e <- take 3 entries]] <$> C.getTxHeads chain 3 [a],
        same "entries from" [[[e | e <- entries, e.number >= lo]] | lo <- [0, 5, txTotal]]
          <$> mapM (\lo -> C.getEntriesFrom chain lo [a]) [0, 5, txTotal]
      ]
        <> [ same ("history from " <> show start <> " past " <> show skip) (entriesFrom start skip)
               <$> runConduit (C.historySkipC chain a start skip .| sinkList)
           | start <- starts,
             skip <- [0, 1, 3, 9]
           ]
        <> [ same
               ( "pages from "
                   <> show start
                   <> " past "
                   <> show skip
                   <> ", at most "
                   <> show most
                   <> ", of "
                   <> show size
               )
               (chunks size (limit most (map (.number) (entriesFrom start skip))))
               <$> (C.historyPages chain a start skip most size (return . VU.toList) >>= allPages')
           | start <- take 4 starts,
             skip <- [0, 2],
             most <- [0, 5],
             size <- [1, 3]
           ]
        <> [ same
               ("transactions in pages of " <> show size)
               (chunks size [TxRef {block = places Map.! e.number, txid = ids Map.! e.number} | e <- entries])
               . map refPageList
               <$> (C.historyPages chain a Nothing 0 0 size (C.refPage chain) >>= allPages)
           | size <- [1, 3, 1000]
           ]
        <> [ same ("unspent from " <> show from <> " past " <> show skip) (unspentFrom from skip)
               <$> C.unspentsPast chain from a skip 0
           | from <- froms,
             skip <- [0, 1, 3]
           ]
        <> [ same
               ("unspent pages from " <> show from <> " past 1, at most " <> show most <> ", of " <> show size)
               (chunks size (limit most (unspentFrom from 1)))
               <$> (C.unspentPages chain from a 1 most size id >>= allPages')
           | from <- take 3 froms,
             most <- [0, 4],
             size <- [1, 2]
           ]
        <> [ same "unspent stream" (unspentFrom Nothing 0)
               <$> runConduit (C.chainUnspentsC chain Nothing a .| sinkList)
           ]
        <> [ same
               ("places of the history from " <> show from)
               [(places Map.! e.number, e.number) | e <- entriesFrom (from >>= startAt) 0]
               <$> C.withPlaces chain (\p -> runConduit (C.chainTxsC chain p from a .| sinkList))
           | from <- froms
           ]
        <> [ same "token balances" (inOrder [(c, v) | ((a', c), v) <- Map.toList held, a' == a])
               <$> runConduit (C.addressTokensC chain a .| sinkList),
             same "token balance of each category" [Map.lookup (a, c) held | c <- unknownHash : categories plain]
               <$> mapM (C.getTokBal chain a) (unknownHash : categories plain)
           ]
  -- tokens
  tokens <- fmap concat . forM (unknownHash : categories plain) $ \c ->
    sequence $
      ( same "holders, in order" (inOrder [(a, v) | ((a, c'), v) <- Map.toList held, c' == c])
          <$> C.withCategoryHolders chain c (\src -> runConduit (src .| sinkList))
      )
        : [ same
              ("category txs from " <> show from)
              [TxRef {block = t.place, txid = t.txid} | t <- categoryTxs plain c, upTo (from >>= startAt) t.number]
              <$> runConduit (C.chainCatTxsC chain from c .| sinkList)
          | from <- froms
          ]
          <> [ same
                 ("category outputs from " <> show from)
                 [unspentOf o | o <- categoryCoins plain c, upTo (from >>= startAt) o.maker]
                 <$> runConduit (C.chainCatUnspentsC chain from c .| sinkList)
             | from <- froms
             ]
  -- an address that the chain does not have, among the others
  let unknownAddress = either error id (scriptToAddressBS ("\x76\xa9\x14" <> B.replicate 20 0xee <> "\x88\xac"))
      as = Map.keys addressBalances
  allBalances <-
    same
      "balances of all addresses"
      (zeroBalance unknownAddress : [balanceOf a v | (a, v) <- Map.toList addressBalances])
      <$> C.getBalances four chain (unknownAddress : as)
  -- the comparisons are not of empty reads only
  let filled =
        counterexample "no history" (not (null as))
          .&&. counterexample "no unspent output" (not (null addressCoins))
          .&&. counterexample "categories without txs" (all (not . null . categoryTxs plain) (categories plain))
  return (conjoin (blocks <> transactions <> addressReads <> tokens <> [allBalances, filled]))
  where
    -- the first 53 bits of a txid, as the Blockchain.info API gives them
    numericOf th = B.foldl' (\n byte -> n * 256 + fromIntegral byte) 0 (B.take 8 (encodeTxId th)) `shiftR` 11 :: Word64
    bodies = Map.fromList [(t.txid, t.tx) | t <- plain.txs]
    body th _ = maybe (fail ("no body of " <> show th)) return (Map.lookup th bodies)
    unspentOf o =
      Unspent {block = o.made, outpoint = o.point, value = Satoshi o.value, script = o.script, address = o.address}
    chunks _ [] = []
    chunks k xs = take k xs : chunks k (drop k xs)
    -- by the bytes of what comes first
    inOrder :: (Serial k) => [(k, v)] -> [(k, v)]
    inOrder = sortOn (encode . fst)

-- | All the pages.
allPages :: PagesOf p -> IO [p]
allPages (Pages first more) = (first :) <$> go more
  where
    go [] = return []
    go (next : rest) =
      next >>= \case
        Nothing -> return []
        Just page -> (page :) <$> go rest

-- | The items of all the pages that have any.
allPages' :: Pages a -> IO [[a]]
allPages' pages = filter (not . null) <$> allPages pages

-- | A read gave what the chain says.
same :: (Eq a, Show a) => String -> a -> a -> Property
same what expected found =
  counterexample (what <> ":\n  chain: " <> show expected <> "\n  read:  " <> show found) (expected == found)
