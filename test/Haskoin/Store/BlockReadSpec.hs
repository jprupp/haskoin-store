-- | The queries of the transactions of a block ('getBlockTransactions',
-- 'getBlockTxBytes'), which read a settled block from the settled files
-- and a block of the tip layer from the block files of the store, each
-- once, held to the queries by key that the routes used before
-- (@getManyTxData@ and @getManyTxBytes@, a hundred hashes a piece): the
-- JSON of each transaction, as @\/transactions\/block\/:hash@ and the
-- Blockchain.info blocks write it, its raw bytes, and the cut of the
-- pieces must be the same bytes.
--
-- The settled blocks are those of the regtest chain of
-- "Haskoin.Store.Settled.RegtestData", built into settled files. The tip
-- layer is a database with block files, on the same genesis block, whose
-- blocks spend each other's outputs. Spenders are laid over both: some
-- settled outputs have a spender under 'SpenderKey', as a tip block
-- writes one, and the pool spends some settled and some tip outputs.
--
-- The same world holds the settled read of many transactions by their
-- ids ('S.txDataMany', under @getManyTxData@), which reads the undo data
-- of each block once for all its transactions, to the read of each
-- transaction alone ('S.txData') and to the read of its whole block
-- ('S.blockTransactions'): the JSON of each must be the same. Through the
-- queries of a request, they are held to the reads of before, which
-- asked the pool and scanned the spenders of the tip layer for each
-- settled transaction ('oldManyTxData', 'oldManyTxBytes'), and the pool
-- is asked once for all of them.
module Haskoin.Store.BlockReadSpec (spec) where

import Control.Exception (finally, throwIO)
import Control.Monad (forM, forM_, (<=<))
import Data.Aeson.Encoding (encodingToLazyByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as L
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.HashMap.Strict qualified as HashMap
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.List (zip4)
import Data.Maybe (catMaybes)
import Data.Serialize (encode)
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32)
import Database.RocksDB (putCF)
import Haskoin
  ( Block (..),
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    btcRegTest,
    headerHash,
    txHash,
    txHashToHex,
  )
import Haskoin.Util.Marshal (MarshalJSON (..))
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Common (StoreRead (..), getTransactions)
import Haskoin.Store.Data
  ( BlockData (..),
    Spender (..),
    Transaction,
    TxData (..),
    toBinfoTxSimple,
    toTransaction,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    emptyPool,
    pooledRead,
    tipBlockTransactions,
    withSpenders,
  )
import Haskoin.Store.Database.Query.Settled (settledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), spenderCF)
import Haskoin.Store.Database.Types (SpenderVal (..), spenderKey)
import Haskoin.Store.Histories (mineIn, openLayered, startChainIn)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Settled.Build.Runs (builtIndex)
import Haskoin.Store.Settled.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Store.Settled.Read (Generation, TxList (..), describeFailure, describeOpenFailure)
import Haskoin.Store.Settled.Read qualified as S
import Haskoin.Store.Settled.RegtestData (blocksFolder)
import Haskoin.Store.Bootstrap.Model (chainOf)
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Haskoin.Store.TipLayer.Rules (mergedSpender)
import Haskoin.Store.Web.Pieces (pieced)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (Gen, forAll, ioProperty, property, shuffle, sublistOf, (===))

-- | What every test has: the settled files, the database of the tip layer,
-- the blocks of both, and the pool, whose questions are counted.
data World = World
  { generation :: Generation,
    db :: DatabaseReader,
    -- | the settled blocks, by height
    settledBlocks :: [BlockData],
    -- | the blocks of the tip layer, by height, from 1
    tipBlocks :: [BlockData],
    pool :: PoolReads,
    -- | how many times the pool was asked for bodies
    asked :: IORef Int
  }

-- | The settled fold height: the last block of the regtest chain.
fold :: Word32
fold = 240

spec :: Spec
spec = aroundAll withWorld $ do
  describe "a settled block" $ do
    it "is the same as read by key, for every block of the regtest chain" $ \w -> do
      let q = queries w
      wrong <- forM w.settledBlocks $ \b -> do
        same <- sameAnswers q b
        pure [b.height | not same]
      concat wrong `shouldBe` []
    it "has among them blocks with only a coinbase, and blocks of many transactions" $ \w -> do
      any ((== 1) . length . (.txs)) w.settledBlocks `shouldBe` True
      any ((> 2) . length . (.txs)) w.settledBlocks `shouldBe` True
    it "is read whole: the pool is asked once for all its transactions" $ \w -> do
      let q = queries w
          many = [b | b <- w.settledBlocks, length b.txs > 2]
      counts <- forM many $ \b -> do
        writeIORef w.asked 0
        _ <- concat <$> (mapM snd =<< q.getBlockTransactions 100 b)
        readIORef w.asked
      counts `shouldBe` map (const 1) many
    it "with outputs spent in the tip layer and in the pool, has those spenders" $ \w -> do
      let q = queries w
      found <- concat <$> forM w.settledBlocks (\b -> concat <$> (mapM snd =<< q.getBlockTransactions 100 b))
      let json = L.toStrict (mconcat (map (encodingToLazyByteString . marshalEncoding btcRegTest) found))
          has s = s `B.isInfixOf` json
      -- the spenders of the fixture, whose ids are of no real transaction
      (has (hexId tipSpender), has (hexId poolSpender)) `shouldBe` (True, True)

  describe "a block of the tip layer" $ do
    it "is the same as read by key, through the settled queries and through those of the database alone" $ \w ->
      forM_ [queries w, pooledRead w.db w.pool] $ \q -> do
        wrong <- forM w.tipBlocks $ \b -> do
          same <- sameAnswers q b
          pure [b.height | not same]
        concat wrong `shouldBe` []
    it "is read from the block files, and not by key" $ \w -> do
      let poisoned = (pooledRead w.db w.pool) {getManyTxData = \_ -> fail "read by key"}
      forM_ w.tipBlocks $ \b -> do
        pieces <- tipBlockTransactions w.db w.pool poisoned 100 b
        n <- length . concat <$> mapM snd pieces
        n `shouldBe` length b.txs
    it "has blocks with only a coinbase, of more than a piece, spent at the tip and in the pool" $ \w -> do
      map (length . (.txs)) w.tipBlocks `shouldBe` [1, 2, 3, 2, 251, 3]

  describe "settled transactions by their ids" $ do
    it "are those read one by one and those of their blocks, for every settled transaction at once" $ \w -> do
      let ids = settledIds w
      wrong <- differences w ids
      (length ids > 300, wrong) `shouldBe` (True, [])
    modifyMaxSuccess (const 20) . it "are those read one by one, in any order, with repeats and unknown ids" $ \w ->
      property . forAll (askedIds w) $ \ids -> ioProperty $ do
        wrong <- differences w ids
        pure (wrong === [])
    modifyMaxSuccess (const 30) . it "through the queries of a request are those of the reads of before" $ \w ->
      property . forAll (askedIds w) $ \ids -> ioProperty $ do
        let q = queries w
        new <- q.getManyTxData ids
        old <- oldManyTxData w ids
        newRaw <- q.getManyTxBytes ids
        oldRaw <- oldManyTxBytes w ids
        let json = map (fmap (encodingToLazyByteString . marshalEncoding btcRegTest . toTransaction btcRegTest))
        pure ((new == old, json new == json old, newRaw == oldRaw) === (True, True, True))
    it "through the queries of a request ask the pool once, whatever their count" $ \w -> do
      let q = queries w
          ids = concatMap (.txs) (drop 1 w.settledBlocks)
      counts <- forM [take 1 ids, take 10 ids, ids, ids <> concatMap (.txs) w.tipBlocks] $ \some -> do
        writeIORef w.asked 0
        found <- q.getManyTxData some
        n <- readIORef w.asked
        pure (n, length (catMaybes found) == length some)
      writeIORef w.asked 0
      _ <- oldManyTxData w (take 10 ids)
      oldCount <- readIORef w.asked
      (counts, oldCount > 5) `shouldBe` (replicate 4 (1, True), True)
    it "are those of the largest block, asked in reverse, through the queries of a request" $ \w -> do
      let b = snd (maximum [(length b'.txs, b') | b' <- w.settledBlocks])
          ids = reverse b.txs <> take 5 b.txs
          json = map (fmap (encodingToLazyByteString . marshalEncoding btcRegTest))
      many <- getTransactions (queries w) ids
      one <- concat <$> mapM (getTransactions (queries w) . pure) ids
      (length b.txs > 2, length many, json many == json one) `shouldBe` (True, length ids, True)
  where
    hexId = encodeUtf8 . txHashToHex

-- | The ids of every transaction of the settled blocks, in their order.
settledIds :: World -> [TxHash]
settledIds w = concatMap (.txs) w.settledBlocks

-- | Ids to ask for at once: some settled ones, in any order, some of them
-- twice, with ids of transactions of the tip layer and of none, which the
-- settled files do not have.
askedIds :: World -> Gen [TxHash]
askedIds w = do
  let unknown = [tipSpender, poolSpender] <> concatMap (.txs) w.tipBlocks
  some <- sublistOf (settledIds w)
  again <- sublistOf some
  others <- sublistOf unknown
  shuffle (some <> again <> take 20 others)

-- | The ids whose settled transaction read with the others differs from
-- the one read alone, or from the one of its block: none when the read of
-- many is right. Only the ids are shown: never the transactions.
differences :: World -> [TxHash] -> IO [TxHash]
differences w ids = do
  many <- orFail =<< S.txDataMany w.generation ids
  alone <- mapM (orFail <=< S.txData w.generation) ids
  blocks <- forM w.settledBlocks $ \b ->
    orFail =<< S.blockTransactions w.generation (headerHash b.header)
  let ofBlocks = Map.fromList (concat (catMaybes blocks))
      byBlock = map (`Map.lookup` ofBlocks) ids
  pure [h | (h, m, a, b) <- zip4 ids many alone byBlock, m /= a || m /= b]
  where
    orFail = either (fail . describeFailure) pure

-- | The settled transactions of a request as they were read before: a
-- question to the pool and a scan of the spenders of the tip layer for
-- each ('Haskoin.Store.Database.Query.Settled.settledRead' before it read
-- them together). The oracle of the tests.
oldManyTxData :: World -> [TxHash] -> IO [Maybe TxData]
oldManyTxData w hs = do
  found <- (pooledRead w.db w.pool).getManyTxData hs
  let missing = [h | (h, Nothing) <- zip hs found]
  fromFiles <- case missing of
    [] -> pure Map.empty
    _ -> do
      datas <- either (fail . describeFailure) pure =<< S.txDataMany w.generation missing
      overlaid <- forM [(h, td) | (h, Just td) <- zip missing datas] $ \(h, td) -> do
        atTip <- Q.getChainSpenders w.db h
        pooled <- w.pool.bodies [h]
        pure (h, overlay atTip (map snd pooled) h td)
      pure (Map.fromList overlaid)
  pure (zipWith (\h f -> maybe (Map.lookup h fromFiles) Just f) hs found)
  where
    overlay atTip pooled h td =
      let fromPool = HashMap.fromList [(h, s) | s <- pooled, not (IntMap.null s)]
          spenders =
            IntMap.fromList
              [ (i, s)
              | i <- IntMap.keys (IntMap.union atTip td.spenders),
                Just s <- [mergedSpender (IntMap.lookup i atTip) (IntMap.lookup i td.spenders)]
              ]
       in withSpenders fromPool h (TxData td.block td.tx td.prevs td.deleted td.rbf td.timestamp spenders)

-- | The raw settled transactions of a request as they were read before:
-- one after the other. The oracle of the tests.
oldManyTxBytes :: World -> [TxHash] -> IO [Maybe B.ByteString]
oldManyTxBytes w hs = do
  found <- (pooledRead w.db w.pool).getManyTxBytes hs
  forM (zip hs found) $ \case
    (_, Just bytes) -> pure (Just bytes)
    (h, Nothing) -> either (fail . describeFailure) pure =<< S.rawTx w.generation h

-- | The queries of a request of the world: the settled files under the
-- tip layer, with the pool on top.
queries :: World -> StoreRead
queries w = settledRead w.generation fold w.db w.pool

-- | Whether the queries of a block give what the queries by key gave,
-- byte for byte: the JSON of the transactions as the store and as
-- Blockchain.info write them, with ids as hashes and as numbers, their
-- raw bytes, and the count of each piece.
sameAnswers :: StoreRead -> BlockData -> IO Bool
sameAnswers q b = do
  let oldPieces = pieced 100 (fmap catMaybes . getTransactions q) b.txs
  newPieces <- q.getBlockTransactions 100 b
  old <- mapM snd oldPieces
  new <- mapM snd newPieces
  oldRaw <- mapM snd (pieced 100 (fmap catMaybes . q.getManyTxBytes) b.txs)
  newRaw <- mapM snd =<< q.getBlockTxBytes 100 b
  -- each item as 'Haskoin.Store.Web.Pieces.listPieces' encodes it
  let json = map (encodingToLazyByteString . marshalEncoding btcRegTest) :: [Transaction] -> [L.ByteString]
      binfo numeric = map (encodingToLazyByteString . marshalEncoding btcRegTest . toBinfoTxSimple numeric)
  pure $
    map fst oldPieces == map fst newPieces
      && map length old == map length new
      && length (concat new) == length b.txs
      && json (concat old) == json (concat new)
      && and [binfo n (concat old) == binfo n (concat new) | n <- [False, True]]
      && map length oldRaw == map length newRaw
      && concat oldRaw == concat newRaw

-- | A spender that a block of the tip layer has for some settled outputs,
-- and one that the pool has for some settled and some tip outputs. Their
-- ids are those of transactions that are nowhere.
tipSpender, poolSpender :: TxHash
tipSpender = txHash (coinbaseTx 100001)
poolSpender = txHash (coinbaseTx 100002)

-- | The blocks of the tip layer, from height 1: a block with only a
-- coinbase; spends of old and of recent outputs, of several in one
-- transaction; a payout to 250 outputs, each spent in one block of 250
-- transactions, more than two pieces; and spends of some of those.
tipChain :: [[Tx]]
tipChain = [[], [t1], [t2, t3], [payout], spends, [t4, t5]]
  where
    cb h = txHash (coinbaseTx h)
    pay ins outs = Tx 1 [TxIn o "" maxBound | o <- ins] [TxOut v script | v <- outs] [] 0
    t1 = pay [OutPoint (cb 1) 0] [1000, 2000]
    t2 = pay [OutPoint (txHash t1) 0] [500]
    t3 = pay [OutPoint (cb 2) 0, OutPoint (txHash t1) 1] [7, 9]
    payout = pay [OutPoint (cb 3) 0] (replicate 250 10)
    spends = [pay [OutPoint (txHash payout) i] [fromIntegral i + 1] | i <- [0 .. 249]]
    t4 = pay [OutPoint (txHash s) 0 | s <- take 3 spends] [6]
    t5 = pay [OutPoint (txHash t3) 0] [5]

-- | The world of the tests: see the head of the module.
withWorld :: (World -> IO ()) -> IO ()
withWorld action = do
  blocks <- chainOf btcRegTest blocksFolder
  builtIndex id blocksFolder $ \out _ -> do
    folder <- openBlocksFolder btcRegTest blocksFolder
    result <- S.withGeneration (out </> "index") folder $ \g ->
      withSystemTempDirectory "haskoin-store-block-read" $ \dir ->
        openLayered btcRegTest (dir </> "db") $ \db0 -> do
          -- the blocks of the tip layer in files written as a node
          -- writes them, which the store reads
          writer <- newChainWriter btcRegTest (dir </> "blocks") maxBlockFileSize
          files <- openNodeReader btcRegTest (dir </> "blocks") >>= either throwIO pure
          let db = db0 {blockFiles = Just files}
          startChainIn writer db
          hashes <- mapM (mineIn writer db) tipChain
          tips <- mapM (blockOf db) hashes
          settledBlocks <- forM [0 .. fold] $ \height ->
            S.blockAtHeight g EveryTx height
              >>= either (fail . describeFailure) (maybe (fail "no settled block") pure)
          -- spenders of settled outputs: under 'SpenderKey' for some
          -- transactions, in the pool for others, and both for some
          let settledTxs = zip [0 :: Int ..] [txHash tx | (_, block) <- blocks, tx <- drop 1 block.txs]
              atTip = [h | (i, h) <- settledTxs, i `mod` 3 == 0]
              inPool =
                Map.fromList $
                  [(h, IntMap.singleton 0 (Spender poolSpender 0)) | (i, h) <- settledTxs, i `mod` 4 == 1]
                    -- output 1 of some whose output 0 the tip layer spends
                    <> [(h, IntMap.singleton 1 (Spender poolSpender 1)) | (i, h) <- settledTxs, i `mod` 6 == 0]
                    -- tip outputs: of the payout and of its first spend
                    <> [ (h, IntMap.singleton 0 (Spender poolSpender 2))
                       | b <- take 2 (drop 3 tips),
                         h <- take 1 (drop 1 b.txs)
                       ]
          forM_ atTip $ \h ->
            putCF db.db (spenderCF db.db) (encode (spenderKey (OutPoint h 0)))
              (encode (SpenderVal (IntMap.singleton 0 (Spender tipSpender 0))))
          asked <- newIORef 0
          let pool =
                emptyPool
                  { bodies = \hs -> do
                      atomicModifyIORef' asked (\n -> (n + 1, ()))
                      pure [(Nothing, Map.findWithDefault IntMap.empty h inPool) | h <- hs]
                  }
          action World {generation = g, db, settledBlocks, tipBlocks = tips, pool, asked}
            `finally` closeBlockReader files
    either (fail . describeOpenFailure) pure result
  where
    blockOf db h = Q.getBlock db h >>= maybe (fail "a mined block is not in the database") pure

