-- | The queries of the transactions of a block ('getBlockTransactions',
-- 'getBlockTxBytes'), which read a block of the main chain from the
-- node's block files once, held to the queries by key that the routes
-- used before (@getManyTxData@ and @getManyTxBytes@, a hundred hashes a
-- piece): the JSON of each transaction, as @\/transactions\/block\/:hash@
-- and the Blockchain.info blocks write it, its raw bytes, and the cut of
-- the pieces must be the same bytes.
--
-- The world is a database with block files, whose blocks spend each
-- other's outputs, and a pool that spends some of their outputs.
module Haskoin.Store.BlockReadSpec (spec) where

import Control.Exception (finally, throwIO)
import Control.Monad (forM, forM_, void, (<=<))
import Data.Aeson.Encoding (encodingToLazyByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as L
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Text.Encoding (encodeUtf8)
import Haskoin
  ( OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    btcRegTest,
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
    toBinfoTxSimple,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    emptyPool,
    pooledRead,
    tipBlockTransactions,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Histories (mineIn, openLayered, startChainIn)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Haskoin.Store.Web.Pieces (pieced, toPieces)
import Haskoin.Store.Web.State (rawBlock)
import System.FilePath ((</>))
import Test.Hspec
import Warpy.Server.Pieces qualified as W

-- | What every test has: the database, its blocks, and the pool.
data World = World
  { db :: DatabaseReader,
    -- | the blocks of the database, by height, from 1
    blocks :: [BlockData],
    pool :: PoolReads
  }

spec :: Spec
spec = aroundAll withWorld $ do
  describe "a block" $ do
    it "is the same as read by key" $ \w -> do
      wrong <- forM w.blocks $ \b -> do
        same <- sameAnswers (pooledRead w.db w.pool) b
        pure [b.height | not same]
      concat wrong `shouldBe` []
    it "is read from the block files, and not by key" $ \w -> do
      let poisoned = (pooledRead w.db w.pool) {getManyTxData = \_ -> fail "read by key"}
      forM_ w.blocks $ \b -> do
        pieces <- tipBlockTransactions w.db w.pool poisoned 100 b
        n <- length . concat <$> mapM snd pieces
        n `shouldBe` length b.txs
    it "has blocks with only a coinbase, of more than a piece, spent in the pool" $ \w ->
      map (length . (.txs)) w.blocks `shouldBe` [1, 2, 3, 2, 251, 3]
    -- a block whose record is not at its place in the block files is made
    -- from its transactions, each read at its own place
    it "is never served raw without a transaction that its header counts" $ \w -> do
      let q = pooledRead w.db w.pool
          b = last w.blocks
          lost = last b.txs
          scattered = q {getBlockBytes = \_ -> return Nothing}
          -- the reads of the transactions, which have all but one
          holed = scattered {getManyTxBytes = \hs -> zipWith hole hs <$> q.getManyTxBytes hs}
          hole h x = if h == lost then Nothing else x
          written r = sequence . (.actions) <=< toPieces 1 <=< rawBlock r
      -- made from its transactions, it is the block of the files
      whole <- written q b
      written scattered b `shouldReturn` whole
      void (written holed b) `shouldThrow` anyIOException
    it "with outputs spent in the pool, has those spenders" $ \w -> do
      let q = pooledRead w.db w.pool
      found <- concat <$> forM w.blocks (\b -> concat <$> (mapM snd =<< q.getBlockTransactions 100 b))
      let json = L.toStrict (mconcat (map (encodingToLazyByteString . marshalEncoding btcRegTest) found))
      encodeUtf8 (txHashToHex poolSpender) `B.isInfixOf` json `shouldBe` True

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

-- | A spender that the pool has for some outputs of the blocks. Its id is
-- that of a transaction that is nowhere.
poolSpender :: TxHash
poolSpender = txHash (coinbaseTx 100002)

-- | The blocks of the database, from height 1: a block with only a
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
withWorld action =
  withSystemTempDirectory "haskoin-store-block-read" $ \dir ->
    openLayered btcRegTest (dir </> "db") $ \db0 -> do
      -- the blocks in files written as a node writes them, which the
      -- store reads
      writer <- newChainWriter btcRegTest (dir </> "blocks") maxBlockFileSize
      files <- openNodeReader btcRegTest (dir </> "blocks") >>= either throwIO pure
      let db = db0 {blockFiles = Just files}
      startChainIn writer db
      hashes <- mapM (mineIn writer db) tipChain
      blocks <- mapM (blockOf db) hashes
      -- spenders in the pool: of the first output of each transaction of
      -- the last block, which no block spends
      let inPool =
            Map.fromList
              [ (h, IntMap.singleton 0 (Spender poolSpender 2))
              | b <- drop 5 blocks,
                h <- drop 1 b.txs
              ]
      let pool =
            emptyPool
              { bodies = \hs -> pure [(Nothing, Map.findWithDefault IntMap.empty h inPool) | h <- hs]
              }
      action World {db, blocks, pool}
        `finally` closeBlockReader files
  where
    blockOf db h = Q.getBlock db h >>= maybe (fail "a mined block is not in the database") pure
