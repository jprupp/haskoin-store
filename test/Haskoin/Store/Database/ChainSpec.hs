-- | The reads of a view of the sediment folder
-- ("Haskoin.Store.Database.Chain") give what the reads of the RocksDB
-- database give ("Haskoin.Store.Database.Rocks.Query" and the chain streams of
-- "Haskoin.Store.Database.Query.Pooled"), on the same made-up chain: of
-- Bitcoin and of Bitcoin Cash, with every kind of script
-- ("Haskoin.Store.Bootstrap.EqualSpec"), a category of tokens, and a
-- transaction of 300 outputs. The view is one of maps, filled from the
-- rows of the database after the import, each turned into the record of
-- the folder ("Haskoin.Store.Database.Records"). The rows of the
-- histories have spans of 8 numbers, so that a chain crosses many spans.
module Haskoin.Store.Database.ChainSpec (spec) where

import Conduit (ConduitT, concatMapC, runConduit, sinkList, takeC, (.|))
import Control.Exception (try)
import Control.Monad (foldM, forM, unless)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Serial, encode, putBE, runPut)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust, isJust)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Database.RocksDB (ColumnFamily, DB, Iterator)
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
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
    finalSequence,
    genesisBlock,
    headerHash,
    nullOutPoint,
    sha256,
    txHash,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Bootstrap.EqualSpec (ceilingChain, chainOf)
import Haskoin.Store.Common (Pages (..))
import Haskoin.Store.Data (BlockData (..), BlockRef (..), TxData (..), TxRef (..), Unspent (..))
import Haskoin.Store.Database.BlockIndex qualified as NI
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Bodies qualified as NB
import Haskoin.Store.Database.Chain (ChainView (..))
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder (FolderOptions (..), Held (..), ownTag, settledStep, storeOptions, withFolder, withHeld)
import Haskoin.Store.Database.Logic qualified as L
import Haskoin.Store.Database.Reader qualified as NR
import Haskoin.Store.Database.Records
  ( BlockRecord (..),
    TokensKey (..),
    TxRecord (..),
    addressBytes,
    addressKey,
    balanceKey,
    catTxMarker,
    coinKey,
    decodeTxId,
    encodeBalance,
    encodeBlockRecord,
    encodeCoin,
    encodeOutVal,
    encodeSpender,
    encodeTokBal,
    encodeTxId,
    encodeTxNumber,
    encodeTxRecord,
    rowKey,
    tokensKey,
    txRecordSize,
    txidKey,
  )
import Haskoin.Store.Database.Rocks.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Rocks.BlockIndex qualified as RI
import Haskoin.Store.Database.Rocks.Bodies (chainTxData)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader
  ( DatabaseReader (..),
    addrOutCF,
    addrTxCF,
    balanceCF,
    catOutCF,
    catTxCF,
    holderCF,
    spenderCF,
    tokBalCF,
    txCF,
  )
import Haskoin.Store.Database.Schema
  ( Name,
    addressesName,
    blockModeTag,
    blocksName,
    coinsName,
    leftForGoodTag,
    spendersName,
    tokensName,
    txidsName,
    txsName,
  )
import Haskoin.Store.Database.Small (decodeSmall, encodeSmall)
import Haskoin.Store.Database.Types
import Haskoin.Store.Histories (foldAll)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.RocksHistories (dump, importWritten, openLayered, startChain)
import Haskoin.Store.Settled.Files.Spenders qualified as Settled (Spender (..))
import Sediment (StepId (..))
import Sediment qualified as S
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "The reads of a view of the sediment folder" $ do
  it "give what the RocksDB database gives, on chains of Bitcoin" $
    property . withMaxSuccess 10 . forAll (chainOf btcRegTest) $ \blocks ->
      ioProperty (sameReads btcRegTest blocks)
  it "give what the RocksDB database gives, on chains of Bitcoin Cash" $
    property . withMaxSuccess 10 . forAll (chainOf bchRegTest) $ \blocks ->
      ioProperty (sameReads bchRegTest blocks)
  it "give the tokens of a category as the RocksDB database does" $
    sameReads bchRegTest ceilingChain >>= quickCheck'
  it "give what the RocksDB database gives after the import into a folder, with a block taken back and imported again, on chains of Bitcoin" $
    property . withMaxSuccess 10 . forAll (chainOf btcRegTest) $ \blocks ->
      ioProperty (folderReads storeOptions btcRegTest blocks)
  it "give what the RocksDB database gives after the import into a folder, with a block taken back and imported again, on chains of Bitcoin Cash" $
    property . withMaxSuccess 10 . forAll (chainOf bchRegTest) $ \blocks ->
      ioProperty (folderReads storeOptions bchRegTest blocks)
  it "give what the RocksDB database gives with the older blocks in the files and the newest in the recent layer, on chains of Bitcoin" $
    property . withMaxSuccess 10 . forAll (chainOf btcRegTest) $ \blocks ->
      ioProperty (folderReads folding btcRegTest blocks)
  it "give what the RocksDB database gives with the older blocks in the files and the newest in the recent layer, on chains of Bitcoin Cash" $
    property . withMaxSuccess 10 . forAll (chainOf bchRegTest) $ \blocks ->
      ioProperty (folderReads folding bchRegTest blocks)
  it "give a block taken back with its transactions, beside the main chain" $
    property . withMaxSuccess 10 . forAll (chainOf btcRegTest) $ \blocks ->
      ioProperty (leftReads btcRegTest blocks)
  it "give the holders of a category of every address type in the order of their bytes, as the RocksDB database does" $
    sameReads bchRegTest holdersChain >>= quickCheck'
  it "give the outputs of a transaction of 300 outputs, past output 255, as the RocksDB database does" $
    sameReads btcRegTest wideChain >>= quickCheck'
  it "read the ids of numbers in their own order, each once, and give them in the order asked" $ do
    let idOf n = either error id (decodeTxId (encode (sha256 (encode (n :: Word64)))))
        arrays = Map.fromList [(txsName, (txRecordSize, B.concat [encodeTxRecord (TxRecord (idOf n) 0 0 0) | n <- [0 .. 4999]]))]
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
  where
    folding = FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024}
    quickCheck' p =
      quickCheckWithResult stdArgs {maxSuccess = 1, chatty = False} p >>= \case
        Success {} -> return ()
        failure -> expectationFailure (output failure)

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
    coinbase h = Tx 1 [TxIn nullOutPoint (heightBytes h <> "\x00") finalSequence] [TxOut (Satoshi 5000000000) (pkh 0x77)] [] (LockTime 0)
    pkh n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
    sh n = "\xa9\x14" <> B.replicate 20 n <> "\x87"
    sh32 n = "\xaa\x20" <> B.replicate 32 n <> "\x87"
    category = txHash (coinbase 1)
    holding amount script = TxOut (Satoshi 400000000) (fromJust (encodeTokenPrefix (TokenData category (TokenAmount amount) Nothing)) <> script)
    genesis =
      Tx
        2
        [TxIn (OutPoint category 0) "" finalSequence]
        (zipWith holding [10 ..] (concat [[pkh 0x90, pkh 0x20, pkh 0x55], [sh 0x70, sh 0x05, sh 0xa0], [sh32 0x40, sh32 0xf0, sh32 0x01]]))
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
    coinbase h n = Tx 1 [TxIn nullOutPoint (heightBytes h <> "\x00") finalSequence] [TxOut (Satoshi 5000000000) (pay n)] [] (LockTime 0)
    wide = Tx 2 [TxIn (OutPoint (txHash (coinbase 1 0x11)) 0) "" finalSequence] [TxOut (Satoshi 10000000) (pay 0x44) | _ <- [1 .. 300 :: Int]] [] (LockTime 0)
    spend = Tx 2 [TxIn (OutPoint (txHash wide) i) "" finalSequence | i <- [1, 256, 299]] [TxOut (Satoshi 29000000) (pay 0x55)] [] (LockTime 0)
    pay n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"

type Word8' = Word8

-- | A height in eight bytes, the most significant first.
heightBytes :: Int -> ByteString
heightBytes h = runPut (putBE (fromIntegral h :: Int64))

-- | The seeded hash of the folder, for the tests: 16 bytes of SHA-256.
keyedHash :: ByteString -> ByteString
keyedHash = B.take 16 . encode . sha256

-- | The chain imported into a RocksDB database, and a view of maps made
-- from its rows: every read of the two gives the same.
sameReads :: forall n. (KnownNetwork n) => Network n -> [[Tx n]] -> IO Property
sameReads net txss = withViewOf net txss $ \db view made -> do
  chain <- C.newChain net keyedHash 3 Nothing [] view >>= either fail return
  compareReads db chain made

-- | Run an action with the RocksDB database of a chain and the view of
-- maps made from its rows.
withViewOf ::
  forall n a.
  (KnownNetwork n) =>
  Network n ->
  [[Tx n]] ->
  (DatabaseReader n -> ChainView -> Made n -> IO a) ->
  IO a
withViewOf net txss f =
  withSystemTempDirectory "haskoin-store-chain-" $ \dir ->
    openLayered net (dir </> "db") $ \db0 -> do
      let db = db0 {spanBits = 3}
      startChain db
      _ <-
        foldM
          ( \parent txs -> do
              let header =
                    mineHeader $
                      BlockHeader
                        0x20000000
                        (headerHash parent.header)
                        (either error id (buildMerkleRoot (map txHash txs)))
                        (parent.header.timestamp + 600)
                        parent.header.bits
                  node = BlockNode {header, height = parent.height + 1, work = parent.work + headerWork header}
              importWritten net db (Block header txs) node >>= either (fail . show) return
              return node
          )
          (genesisNode net)
          txss
      let blockTxs = (case genesisBlock @n of Block _ txs -> txs) : txss
      (view, made) <- viewOf db blockTxs
      f db view made

-- | The blocks of a chain imported into a sediment folder through the
-- import ("Haskoin.Store.Database.Logic"), at the places and with the undo
-- records of the node's files that the RocksDB import wrote: the reads of
-- the newest view give what the RocksDB database gives. The best block is
-- taken back and imported again first: taken back, the parent is the best
-- block and the block is one taken back at its height; imported again, it
-- is of the main chain. All blocks but the newest @keep@ of the settings
-- are in the files before that, and again when the reads are compared.
folderReads :: forall n. (KnownNetwork n) => FolderOptions -> Network n -> [[Tx n]] -> IO Property
folderReads opts net txss = withViewOf net txss $ \db _ made ->
  withSystemTempDirectory "haskoin-store-folder-" $ \dir ->
    withFolder (dir </> "folder") (net.name == bchRegTest.name) opts $ \folder -> do
      r0 <- NR.readerOf net 20 3 Nothing folder
      let r = r0 {NR.blockFiles = db.blockFiles}
          mode = SharedFilesMode "/node/blocks" "/node/blocks/index"
      -- tags set before the first step, which carries them
      NI.settleBlockMode (const (return ())) r mode
      NI.setLeftForGood r 3
      L.initBest r >>= either (fail . show) return
      L.initBest r >>= either (fail . show) return
      blocks <- forM [1 .. fromIntegral (length txss)] $ \height -> do
        hash <-
          Q.getBlocksAtHeight db height >>= \case
            h : _ -> return h
            [] -> fail ("no block at the height " <> show height)
        b <- Q.getBlockHead db hash >>= maybe (fail "no head") return
        places <- getBlockFileVal db hash >>= maybe (fail "no places") return
        let txs = txss !! fromIntegral (height - 1)
        return (Block b.header txs, BlockNode {header = b.header, height, work = b.work}, places)
      let importOne (b, node, places) = L.importBlockAt r b node places >>= either (fail . show) (const (return ()))
          fold = foldAll r >> fmap (fromIntegral . (.height)) <$> settledStep folder
          inFiles = if length blocks > opts.keep then Just (length blocks - opts.keep) else Nothing
      mapM_ importOne blocks
      foldedFirst <- fold
      taken <- case reverse blocks of
        [] -> return (property True)
        best@(b, node, _) : _ -> do
          let hash = headerHash b.header
          _ <- L.takeBack r hash >>= either (fail . show) return
          (tip, atHeight) <- withHeld folder net 3 Nothing $ \held ->
            (,) <$> C.getBestBlock held.chain <*> C.getBlocksAtHeight held.chain node.height
          importOne best
          (tip', atHeight') <- withHeld folder net 3 Nothing $ \held ->
            (,) <$> C.getBestBlock held.chain <*> C.getBlocksAtHeight held.chain node.height
          return $
            conjoin
              [ same "best block after the block is taken back" (Just b.header.prev) tip,
                same "blocks at its height when taken back" [hash] atHeight,
                same "best block after its import again" (Just hash) tip',
                same "blocks at its height after its import again" [hash] atHeight'
              ]
      foldedLast <- fold
      matched <- withHeld folder net 3 Nothing $ \held -> compareReads db held.chain made
      -- the bodies, one by one and by blocks, and the raw blocks
      bodiesRocks <- chainTxData db made.refs
      bodies <- NB.chainTxData r made.refs
      -- transactions by their ids, with the spenders of their outputs, and
      -- their bytes: the record that confirms an id is the only one read
      spentRocks <- Q.withChainSpenders db (zip (map fst made.refs) bodiesRocks)
      ((spent, inBytes), bytesReads) <- NR.withFixed r $ \fixed -> case fixed.db of
        NR.Fixed held -> do
          (view, reads') <- counted held.chain.view
          let at = fixed {NR.db = NR.Fixed held {chain = held.chain {C.view = view}}}
          tds <- NB.chainTxDataSpent at (unknownHash : map fst made.refs)
          _ <- reads'
          raw <- NB.chainTxBytes at (unknownHash : map fst made.refs)
          ((tds, raw),) <$> reads'
        NR.Live _ -> fail "a live reader for one view"
      byBlocks <- forM blocks $ \(b, _, _) -> do
        let hash = headerHash b.header
        bd <- Q.getBlock db hash >>= maybe (fail "no block") return
        (,) <$> chainTxData db [(h, BlockRef bd.height i) | (i, h) <- zip [0 ..] bd.txs] <*> NB.blockTxDataOrKeys r bd
      raws <- forM blocks $ \(b, _, _) -> do
        let hash = headerHash b.header
        (,) <$> RI.getRawBlock db hash <*> NI.getRawBlock r hash
      leftForGood <- NI.getLeftForGood r
      -- what was set is what the newest view has, though the step that
      -- carried the tags first is far below it
      set <- mapM (ownTag folder) [blockModeTag, leftForGoodTag]
      carried <- withHeld folder net 3 Nothing $ \held -> return (map (S.tag held.view) [blockModeTag, leftForGoodTag])
      NI.settleBlockMode (const (return ())) r mode
      changed <- try (NI.settleBlockMode (const (return ())) r (SharedFilesMode "/other" "/other/index"))
      return $
        conjoin
          [ same "height of the files" (inFiles, inFiles) (foldedFirst, foldedLast),
            taken,
            matched,
            same "files left for good, from the tag" (Just 3) leftForGood,
            same "tags set" True (all isJust set),
            same "tags of the newest view" set carried,
            same "another mode" True (either (\NI.ModeChanged {} -> True) (const False) changed),
            same "bodies of the transactions" bodiesRocks bodies,
            same "transactions with spenders" (Map.fromList (zip (map fst made.refs) spentRocks)) spent,
            same "bytes of the transactions" (Map.fromList (zip (map fst made.refs) (map (encode . (.tx)) bodiesRocks))) inBytes,
            same "a transaction with a spender" True (any (not . IntMap.null . (.spenders)) spent),
            same
              "reads of the records of transactions, one for each"
              (length made.refs)
              (length [() | (name, _, _) <- bytesReads, name == txsName]),
            same "bodies of the blocks" (map fst byBlocks) (map snd byBlocks),
            same "raw blocks" (map fst raws) (map snd raws),
            same "raw blocks found" True (all (\(a, _) -> a /= Nothing) raws)
          ]

-- | A block taken back beside the block of the main chain at its height:
-- it is found by its hash and after the other at its height, with all its
-- transactions, whole and in pages, and it is not of the main chain.
leftReads :: forall n. (KnownNetwork n) => Network n -> [[Tx n]] -> IO Property
leftReads net txss = withViewOf net txss $ \db view made -> do
  tip <- Q.getBestBlock db >>= maybe (fail "no best block") return
  mainHead <- Q.getBlockHead db tip >>= maybe (fail "no head") return
  let ids = map fst made.refs
      header = case mainHead.header of
        BlockHeader v p m t bits _ -> mineHeader (BlockHeader v p m (t + 1) bits)
      hash = headerHash header
      left = C.LeftBlock {hash, head = mainHead {header, main = False, count = length ids}, txids = ids, places = BlockFileVal {block = Place 0 8 285, undo = Nothing}}
  chain <- C.newChain net keyedHash 3 Nothing [left] view >>= either fail return
  b <- C.getBlockHead chain hash >>= maybe (fail "no head of the block taken back") return
  whole <- C.getBlock chain hash
  pages <- sequence (C.txIdPages chain b 2)
  part <- C.txIdsFrom chain b 1 2
  best <- C.getBestBlock chain
  atHeight <- C.getBlocksAtHeight chain mainHead.height
  gone <- C.getBlockHead chain {C.left = []} hash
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
        same "head of a block that is not kept" Nothing (headOf <$> gone),
        same "ids of a block that is not kept" (Left (C.LeftBlockUnknown hash)) refused
      ]

-- | What the view was made from, which the comparisons ask about.
data Made n = Made
  { hashes :: [BlockHash],
    txs :: Map TxHash (Tx n),
    refs :: [(TxHash, BlockRef)],
    numbers :: Word64,
    addresses :: [Address n],
    categories :: [TxHash]
  }

-- | A view of maps of the rows of a database after the import of blocks
-- with these transactions, from the genesis block.
viewOf :: forall n. (KnownNetwork n) => DatabaseReader n -> [[Tx n]] -> IO (ChainView, Made n)
viewOf db blockTxs = do
  heads <- forM (zip [0 ..] blockTxs) $ \(h, txs) ->
    Q.getBlocksAtHeight db h >>= \case
      hash : _ -> Q.getBlockHead db hash >>= maybe (fail "no head") (\b -> return (hash, b, txs))
      [] -> fail ("no block at the height " <> show h)
  let counts = [length txs | (_, _, txs) <- heads]
      firsts = scanl (+) 0 (map fromIntegral counts) :: [Word64]
      outsOf txs = [length tx.outputs | tx <- txs]
      blockOuts = [sum (outsOf txs) | (_, _, txs) <- heads]
      firstOuts = scanl (+) 0 (map fromIntegral blockOuts) :: [Word64]
      txCount = last firsts
      totalOuts = last firstOuts
  unless (and [b.first == f && b.count == k | ((_, b, _), f, k) <- zip3 heads firsts counts]) $
    fail "the tx numbers of the database are not those of the blocks in order"
  let records =
        [ encodeBlockRecord
            BlockRecord
              { header = b.header,
                hash,
                work = b.work,
                size = b.size,
                weight = b.weight,
                count = fromIntegral b.count,
                first = b.first,
                firstOutput = fo,
                outputCount = fromIntegral oc,
                outputs = b.outputs,
                fee = b.fee,
                subsidy = b.subsidy,
                block = Place 0 0 0,
                undo = Nothing
              }
        | ((hash, b, _), fo, oc) <- zip3 heads firstOuts blockOuts
        ]
      txRecords =
        [ encodeTxRecord TxRecord {txid = txHash tx, offset = 0, coins = 0, firstOutput = fromIntegral k}
        | (_, _, txs) <- heads,
          (tx, k) <- zip txs (scanl (+) 0 (outsOf txs))
        ]
      firstsV = Map.fromList (zip [0 :: Word32 ..] firsts)
      blockFirstOut = Map.fromList (zip [0 :: Word32 ..] firstOuts)
      txFirstOut = Map.fromList [((h, p), fromIntegral k) | (h, (_, _, txs)) <- zip [0 :: Word32 ..] heads, (p, k) <- zip [0 ..] (init (scanl (+) 0 (outsOf txs)))]
      numberOf = \case
        BlockRef {height, position} -> firstsV Map.! height + fromIntegral position
        MemRef {} -> error "a place of the pool in the database"
      outputOf ref = case ref of
        BlockRef {height, position} -> blockFirstOut Map.! height + txFirstOut Map.! (height, position)
        MemRef {} -> error "a place of the pool in the database"
      ak = addressKey keyedHash
  txRows <- rows db txCF $ \k ref -> case k of
    TxKey th -> return (th, ref :: BlockRef)
    other -> fail ("a key of tx: " <> show other)
  spenderRows <- rows db spenderCF $ \k (v :: SpenderVal) -> case k of
    SpenderKey ref i -> return (outputOf ref + fromIntegral i, encodeSpender Settled.Spender {tx = fromIntegral (numberOf v.block), input = v.index})
    other -> fail ("a key of spender: " <> show other)
  balances <- rows db balanceCF $ \(BalKey a :: BalKey n) v -> return (a, (balanceKey (ak a), encodeBalance v))
  histories <- rows db addrTxCF $ \k (HistoryRow bytes) -> case k :: AddrTxKey n of
    AddrTxKey a sp -> return (rowKey (ak a) sp, bytes)
    other -> fail ("a key of addr-tx: " <> show other)
  coins <- rows db addrOutCF $ \k (OutVal amount script) -> case k :: AddrOutKey n of
    AddrOutKey a ref p -> return (coinKey (ak a) (fromIntegral (numberOf ref)) p.index, encodeCoin a p.hash amount script)
    other -> fail ("a key of addr-out: " <> show other)
  tokBals <- rows db tokBalCF $ \k (v :: TokBalVal) -> case k :: TokBalKey n of
    TokBalKey a c -> return (tokensKey (TokBalOf (ak a) c), encodeTokBal v)
    other -> fail ("a key of tok-bal: " <> show other)
  holders <- rows db holderCF $ \k (v :: TokBalVal) -> case k :: HolderKey n of
    HolderKey c a -> return (c, (tokensKey (HolderOf c (addressBytes a)), encodeTokBal v))
    other -> fail ("a key of holder: " <> show other)
  catTxs <- rows db catTxCF $ \k () -> case k of
    CatTxKey c t -> return (tokensKey (CatTxOf c (fromIntegral (numberOf t.block))), catTxMarker)
    other -> fail ("a key of cat-tx: " <> show other)
  catOuts <- rows db catOutCF $ \k v -> case k of
    CatOutKey c ref p -> return (tokensKey (CatOutOf c (fromIntegral (numberOf ref)) p.index), encodeOutVal v)
    other -> fail ("a key of cat-out: " <> show other)
  let number32 ref = fromIntegral (numberOf ref) :: Word32
      -- each txid has the number of another transaction too, older than
      -- its own: a candidate that @txs@ does not confirm
      index =
        Map.fromListWith
          (<>)
          [ (txidKey th, [encodeTxNumber ((number32 ref + 1) `mod` fromIntegral txCount), encodeTxNumber (number32 ref)])
          | (th, ref) <- txRows
          ]
      arrays =
        Map.fromList
          [ (blocksName, (224, B.concat records)),
            (txsName, (txRecordSize, B.concat txRecords))
          ]
      runs =
        Map.fromList
          [ (addressesName, Map.fromList (map snd balances <> histories)),
            (coinsName, Map.fromList coins),
            (tokensName, Map.fromList (tokBals <> map snd holders <> catTxs <> catOuts))
          ]
      made =
        Made
          { hashes = [h | (h, _, _) <- heads],
            txs = Map.fromList [(txHash tx, tx) | (_, _, txs) <- heads, tx <- txs],
            refs = txRows,
            numbers = txCount,
            addresses = map fst balances,
            categories = nub (map fst holders)
          }
  tip <- case reverse (zip [0 ..] heads) of
    (height, (hash, _, _)) : _ -> return (StepId height (encodeSmall hash))
    [] -> fail "no blocks"
  return (mapView arrays (totalOuts, Map.fromList spenderRows) index runs tip, made)

-- | The rows of a column family, each decoded and turned into something.
rows ::
  (Serial k, Serial v) =>
  DatabaseReader n ->
  (DB -> ColumnFamily) ->
  (k -> v -> IO a) ->
  IO [a]
rows db cf f = do
  found <- dump db (cf db.db)
  forM found $ \(k, v) -> case (decodeSmall k, decodeSmall v) of
    (Right key, Right value) -> f key value
    (Left e, _) -> fail ("a key of the database: " <> e)
    (_, Left e) -> fail ("a value of the database: " <> e)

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
    (\name key -> if name == txidsName then return (Map.findWithDefault [] key index) else fail ("no index " <> show name))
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

-- | Every read of the database and of the view, on the blocks, the
-- transactions, the addresses and the categories of the chain.
compareReads :: forall n. (KnownNetwork n) => DatabaseReader n -> C.Chain n -> Made n -> IO Property
compareReads db chain made = do
  let best = fromIntegral (length made.hashes) - 1 :: Word32
      unknownBlock = case genesisBlock @n of
        Block g _ -> headerHash (BlockHeader 0x20000000 (headerHash g) (either error id (buildMerkleRoot [unknownHash])) 1 g.bits 0)
      positions = [BlockRef h p | h <- nub [0, 1, best `div` 2, best, best + 1], p <- [0, 1, maxBound]]
      outpoints = [OutPoint th i | (th, tx) <- Map.toList made.txs, i <- [0 .. fromIntegral (length tx.outputs)]]
      oldIt :: forall k a. (Serial k) => (DB -> ColumnFamily) -> k -> (Iterator -> IO a) -> IO a
      oldIt cf prefix f = Q.withManyIters db (cf db.db) [prefix] $ \case
        [iter] -> f iter
        _ -> fail "one iterator"
  -- blocks
  blocks <-
    sequence
      [ same "best block" <$> Q.getBestBlock db <*> C.getBestBlock chain,
        same "blocks at heights" <$> mapM (Q.getBlocksAtHeight db) [0 .. best + 1] <*> mapM (C.getBlocksAtHeight chain) [0 .. best + 1],
        same "block heads" <$> mapM (fmap (fmap headOf) . Q.getBlockHead db) (unknownBlock : made.hashes) <*> mapM (fmap (fmap headOf) . C.getBlockHead chain) (unknownBlock : made.hashes),
        same "blocks" <$> mapM (fmap (fmap dataOf) . Q.getBlock db) (unknownBlock : made.hashes) <*> mapM (fmap (fmap dataOf) . C.getBlock chain) (unknownBlock : made.hashes),
        do
          heads <- forM made.hashes $ \h -> Q.getBlockHead db h >>= maybe (fail "no head") return
          old <- sequence [sequence (Q.txIdPages db b.slot b.count 2) | b <- heads]
          new <- sequence [sequence (C.txIdPages chain b 2) | b <- heads]
          return (same "pages of txids" old new),
        same "checked slots" <$> Q.checkSlots db <*> C.checkSlots chain,
        same "start numbers" <$> mapM (Q.startNumber db) (MemRef 0 : positions) <*> mapM (C.startNumber chain) (MemRef 0 : positions)
      ]
  -- transactions
  let ths = unknownHash : map fst made.refs
      numbers = reverse [0 .. made.numbers - 1]
  oldPlaces <- Q.withPlaces db $ \p -> mapM (Q.placeAt p) numbers
  newPlaces <- C.withPlaces chain $ \p -> mapM (C.placeAt p) numbers
  oldTds <- chainTxData db made.refs
  newTds <- chainTxData db made.refs
  transactions <-
    sequence
      [ same "tx refs" <$> mapM (Q.getTxRef db) ths <*> mapM (C.getTxRef chain) ths,
        same "ids of numeric identifiers" [[th] | (th, _) <- made.refs] <$> mapM (C.getTxIdsNumbered chain . numericOf . fst) made.refs,
        same "id of an unknown numeric identifier" [] <$> C.getTxIdsNumbered chain (numericOf unknownHash),
        same "lists of transactions" [(th, ref) | (th, ref) <- made.refs] . map (fmap (.ref)) <$> C.findTxs chain ths,
        same "txids at places" <$> Q.getTxIdsAt db (reverse (map snd made.refs)) <*> C.getTxIdsAt chain (reverse (map snd made.refs)),
        return (same "places of numbers" (map fst oldPlaces) (map fst newPlaces)),
        return (same "slots of numbers" numbers (map snd newPlaces)),
        same "txids in slots" <$> Q.getTxIdsIn db [(s, r) | (r, s) <- oldPlaces] <*> C.getTxIdsIn chain [(s, r) | (r, s) <- newPlaces],
        same "spenders" <$> mapM (Q.getChainSpender db) outpoints <*> mapM (C.getChainSpender chain) outpoints,
        same "spenders of transactions" <$> Q.chainSpendersOf db oldTds <*> C.chainSpendersOf chain newTds,
        same "spenders of transactions, the last first" <$> Q.chainSpendersOf db (reverse oldTds) <*> C.chainSpendersOf chain (reverse newTds),
        same "unspent outputs" <$> mapM (Q.getUnspent db) outpoints <*> mapM (C.getUnspent chain body) outpoints
      ]
  -- addresses
  let as = made.addresses
      spans = [0 .. fromIntegral (made.numbers `div` 8) + 1] :: [Word32]
      starts = Nothing : Just maxBound : Just (2 ^ (30 :: Int)) : map Just (nub [0, 1, 7, 8, made.numbers `div` 2, made.numbers - 1])
      froms = Nothing : map Just positions
  addressReads <- fmap concat . forM as $ \a -> do
    let historyOld start skip = oldIt addrTxCF (AddrTxKeyA a) $ \iter -> runConduit (Q.historySkipC db iter a start skip .| sinkList)
        historyNew start skip = runConduit (C.historySkipC chain a start skip .| sinkList)
        pagesOld start skip most size = oldIt addrTxCF (AddrTxKeyA a) $ \iter -> Q.historyPages db iter a start skip most size (return . VU.toList) >>= allPages
        pagesNew start skip most size = C.historyPages chain a start skip most size (return . VU.toList) >>= allPages
        unspentOld from skip = oldIt addrOutCF (AddrOutKeyA a) $ \iter -> runConduit (oldUnspents iter from skip .| sinkList)
        -- the stream of @Query.Pooled.chainUnspentsPastC@
        oldUnspents :: Iterator -> Maybe BlockRef -> Int -> ConduitT () (Unspent n) IO ()
        oldUnspents iter from skip =
          Q.scanPast iter (AddrOutKeyA a) (maybe (AddrOutKeyA a) (AddrOutKeyB a) from) skip
            .| concatMapC (\case (AddrOutKey _ block outpoint, OutVal value script) -> Just Unspent {block, outpoint, value = Satoshi value, script, address = Just a}; _ -> Nothing)
        chunks _ [] = []
        chunks k xs = take k xs : chunks k (drop k xs)
    sequence $
      [ same "balance" <$> Q.getBalance db a <*> C.getBalance chain a,
        same "rows" <$> mapM (Q.getHistoryRow db a) spans <*> mapM (C.getHistoryRow chain a) spans,
        same "span entries" <$> mapM (\sp -> Q.getSpanEntries db sp [encode a]) spans <*> mapM (\sp -> C.getSpanEntries chain sp [encode a]) spans,
        same "entry heads" <$> mapM (\k -> Q.getEntryHeads db k [a]) [1, 3] <*> mapM (\k -> C.getEntryHeads chain k [a]) [1, 3],
        same "tx heads" <$> Q.getTxHeads db 3 [a] <*> C.getTxHeads chain 3 [a],
        same "entries from" <$> mapM (\lo -> Q.getEntriesFrom db lo [a]) [0, 5, made.numbers] <*> mapM (\lo -> C.getEntriesFrom chain lo [a]) [0, 5, made.numbers]
      ]
        <> [ same ("history from " <> show start <> " past " <> show skip) <$> historyOld start skip <*> historyNew start skip
           | start <- starts,
             skip <- [0, 1, 3, 9]
           ]
        <> [ same ("pages from " <> show start <> " past " <> show skip <> ", at most " <> show most <> ", of " <> show size)
               <$> pagesOld start skip most size
               <*> pagesNew start skip most size
           | start <- take 4 starts,
             skip <- [0, 2],
             most <- [0, 5],
             size <- [1, 3]
           ]
        <> [ same ("unspent from " <> show from <> " past " <> show skip) <$> unspentOld from skip <*> C.unspentsPast chain from a skip 0
           | from <- froms,
             skip <- [0, 1, 3]
           ]
        <> [ same ("unspent pages from " <> show from <> " past 1, at most " <> show most <> ", of " <> show size)
               <$> (chunks size . (if most > 0 then take most else id) <$> unspentOld from 1)
               <*> (C.unspentPages chain from a 1 most size id >>= allPages')
           | from <- take 3 froms,
             most <- [0, 4],
             size <- [1, 2]
           ]
        <> [same "unspent stream" <$> unspentOld Nothing 0 <*> runConduit (C.chainUnspentsC chain Nothing a .| sinkList)]
        <> [ same ("places of the history from " <> show from)
               <$> ( Q.withPlaces db $ \p -> oldIt addrTxCF (AddrTxKeyA a) $ \iter -> do
                       start <- maybe (return Nothing) (Q.startNumber db) from
                       runConduit (Q.chainRefsC db p iter a start .| sinkList)
                   )
               <*> (C.withPlaces chain $ \p -> runConduit (C.chainTxsC chain p from a .| sinkList) >>= return . map fst)
           | from <- froms
           ]
        <> [ same "token balances" <$> Q.getAddressTokens db a <*> C.getAddressTokens chain a,
             same "token balance of each category" <$> mapM (Q.getTokBal db a) (unknownHash : made.categories) <*> mapM (C.getTokBal chain a) (unknownHash : made.categories)
           ]
  -- tokens
  let allBalances = same "balances of all addresses" <$> Q.getBalances db (unknownAddress : as) <*> C.getBalances chain (unknownAddress : as)
      unknownAddress = case as of
        a : _ -> a
        [] -> error "no address"
  tokens <- fmap concat . forM (unknownHash : made.categories) $ \c -> do
    let catTxsOld from = oldIt catTxCF (CatTxKeyC c) $ \iter ->
          runConduit $
            maybe (Q.scan iter (CatTxKeyC c)) (Q.scanFrom iter (CatTxKeyC c) . CatTxKeyB c) from
              .| concatMapC (\case (CatTxKey _ t, ()) -> Just t; _ -> Nothing)
              .| sinkList
        catOutsOld from = oldIt catOutCF (CatOutKeyC c) $ \iter ->
          runConduit $
            maybe (Q.scan iter (CatOutKeyC c)) (Q.scanFrom iter (CatOutKeyC c) . CatOutKeyB c) from
              .| concatMapC (\case (CatOutKey _ block outpoint, OutVal value script) -> Just (block, outpoint, value, script); _ -> Nothing)
              .| sinkList
        outOf u = (u.block, u.outpoint, u.value.get, u.script)
    sequence $
      [ same "holders, in order" <$> Q.withCategoryHolders db c (\src -> runConduit (src .| sinkList)) <*> C.withCategoryHolders chain c (\src -> runConduit (src .| sinkList))
      ]
        <> [ same ("category txs from " <> show from) <$> catTxsOld from <*> runConduit (C.chainCatTxsC chain from c .| sinkList)
           | from <- froms
           ]
        <> [ same ("category outputs from " <> show from) <$> catOutsOld from <*> (map outOf <$> runConduit (C.chainCatUnspentsC chain from c .| takeC 1000 .| sinkList))
           | from <- froms
           ]
  balancesAll <- allBalances
  -- the comparisons are not of empty reads only
  histories <- forM as $ \a -> oldIt addrTxCF (AddrTxKeyA a) $ \iter -> runConduit (Q.historySkipC db iter a Nothing 0 .| sinkList)
  unspents <- forM as $ \a -> runConduit (C.chainUnspentsC chain Nothing a .| sinkList)
  categoryTxs <- forM made.categories $ \c -> runConduit (C.chainCatTxsC chain Nothing c .| sinkList)
  let filled =
        counterexample "no history" (any (not . null) histories)
          .&&. counterexample "no unspent output" (any (not . null) unspents)
          .&&. counterexample "categories without txs" (all (not . null) categoryTxs)
  return (conjoin (blocks <> transactions <> addressReads <> tokens <> [balancesAll, filled]))
  where
    -- the first 53 bits of a txid, as the Blockchain.info API gives them
    numericOf th = B.foldl' (\n byte -> n * 256 + fromIntegral byte) 0 (B.take 8 (encodeTxId th)) `shiftR` 11 :: Word64
    body th _ = maybe (fail ("no body of " <> show th)) return (Map.lookup th made.txs)

-- | The items of all the pages.
allPages :: Pages a -> IO [[a]]
allPages (Pages first more) = (first :) <$> go more
  where
    go [] = return []
    go (next : rest) =
      next >>= \case
        Nothing -> return []
        Just items -> (items :) <$> go rest

-- | The items of all the pages of 'Haskoin.Store.Common.conduitPages'.
allPages' :: Pages a -> IO [[a]]
allPages' pages = filter (not . null) <$> allPages pages

-- | A head, without its slot, which only the RocksDB database has.
headOf :: BlockHead -> (Word32, Bool, Integer, BlockHeader, Word32, Word32, Int, Word64, Word64, Word64, Word64)
headOf b = (b.height, b.main, b.work, b.header, b.size, b.weight, b.count, b.first, b.outputs, b.fee, b.subsidy)

-- | The data of a block, which have no slot.
dataOf :: BlockData n -> (Word32, Bool, BlockHeader, [TxHash], Satoshi, Satoshi, Satoshi)
dataOf b = (b.height, b.main, b.header, b.txs, b.outputs, b.fee, b.subsidy)

-- | Both reads gave the same.
same :: (Eq a, Show a) => String -> a -> a -> Property
same what old new = counterexample (what <> ":\n  RocksDB: " <> show old <> "\n  view:    " <> show new) (old == new)
