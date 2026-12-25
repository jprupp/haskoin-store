{-# LANGUAGE MultiWayIf #-}

-- | The queries of the transactions of a block ('getBlockTransactions',
-- 'getBlockTxBytes'), which read a block of the main chain from the
-- node's block files a page at a time, held to the queries by key
-- (@getManyTxData@ and @getManyTxBytes@, a hundred hashes a piece): the
-- JSON of each transaction, as
-- @\/transactions\/block\/:hash@ and the Blockchain.info blocks write it,
-- its raw bytes, and the cut of the pieces must be the same bytes. So
-- must the other readers of a block in pages, against the whole read: the
-- ids of its transactions in pages ('Q.txIdPages') and its bytes in
-- slices ('blockSlices'). And what a page reads in the files must be
-- bounded by the page, not by the block.
--
-- The world is a database with block files, whose blocks spend each
-- other's outputs, and a pool that spends some of their outputs.
module Haskoin.Store.BlockReadSpec (spec) where

import Control.Exception (finally, throwIO)
import Control.Monad (forM, forM_, void, (<=<))
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json qualified as Json
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, listToMaybe)
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word64)
import Haskoin
  ( BlockHash,
    BlockHeader (..),
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    headerHash,
    sha256,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.Api.Blocks (getBlockBest)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.BlockHead (BlockHead (..), headOf, withTxIds)
import Haskoin.Store.ChainView (ChainView (..))
import Haskoin.Store.Common
  ( StoreRead (..),
    blockAtOrAfter,
    blockAtOrBefore,
    chainOf,
    coinbaseOnly,
    getTransaction,
    getTransactions,
    pageSpans,
  )
import Haskoin.Store.Data
  ( BlockData (..),
    BlockRef (..),
    Spender (..),
    StoreInput (..),
    Transaction (..),
    TxData (..),
    isCoinbase,
    toBinfoTxSimple,
  )
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.BlockPages
  ( PageFailure (..),
    Reads (..),
    blockSlices,
    blockSlicesWith,
    blockTxBytePagesWith,
    blockTxDataPages,
    blockTxDataPagesWith,
    plainReads,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    chainRead,
    emptyPool,
    pooledRead,
    tipBlockTransactions,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..), withSnapshotReader)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Histories (mineIn, openLayered, startChainIn)
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Haskoin.Store.Web.Pieces (evenly, pieced)
import Haskoin.Store.Web.Pinned (Pinned (..), ProofReads (..), newOnce, requestHeight)
import Haskoin.Store.Web.State (bestAnswer, keptBest, newBestBlock, rawBlock)
import Haskoin.Store.Web.Transactions (cbAfterHeight, mostAncestors)
import System.FilePath ((</>))
import System.Mem.StableName (makeStableName)
import Test.Hspec
import Warpy.Endpoint (Endpoint (..))
import Warpy.Response (Outgoing (..), Response (..), bodyBytes)

-- | What every test has: the database, its blocks, and the pool.
data World = World
  { db :: DatabaseReader 'BtcRegTest,
    -- | the blocks of the database, by height, from 1
    blocks :: [BlockData 'BtcRegTest],
    -- | the number of the first transaction of each block, by its hash,
    -- which is its first slot too: the blocks were imported in turn, with
    -- no reorganisation
    firsts :: Map.Map BlockHash Word64,
    pool :: PoolReads 'BtcRegTest
  }

spec :: Spec
spec = sequential $ aroundAll withWorld $ do
  describe "a block" $ do
    it "is the same as read by key" $ \w -> do
      wrong <- forM w.blocks $ \b -> do
        same <- sameAnswers (pooledRead w.db w.pool) (headIn w b) b
        pure [b.height | not same]
      concat wrong `shouldBe` []
    it "is read from the block files, and not by key" $ \w -> do
      let poisoned = (pooledRead w.db w.pool) {getManyTxData = \_ -> fail "read by key"}
      forM_ w.blocks $ \b -> do
        pieces <- tipBlockTransactions w.db w.pool poisoned 100 (headIn w b)
        n <- length . concat <$> mapM snd pieces
        n `shouldBe` length b.txs
    it "has blocks with only a coinbase, of more than a piece, spent in the pool" $ \w ->
      map (length . (.txs)) w.blocks `shouldBe` [1, 2, 3, 2, 251, 3]
    -- a block whose record is not at its place in the block files is made
    -- from its transactions, each read at its own place
    it "is never served raw without a transaction that its header counts" $ \w ->
      withSnapshotReader w.db $ \fixed -> do
        let q = pooledRead fixed w.pool
            b = last w.blocks
            lost = last b.txs
            scattered = q {getBlockSlices = \_ -> return Nothing}
            -- the reads of the transactions, which have all but one
            holed = scattered {getManyTxBytes = \hs -> zipWith hole hs <$> q.getManyTxBytes hs}
            hole h x = if h == lost then Nothing else x
            written r = fmap (B.concat . concat) . sequence <=< rawBlock r
        -- made from its transactions, it is the block of the files
        whole <- written q (headIn w b)
        getRawBlock w.db (headerHash b.header) `shouldReturn` Just whole
        written scattered (headIn w b) `shouldReturn` whole
        void (written holed (headIn w b)) `shouldThrow` anyIOException
    it "with outputs spent in the pool, has those spenders" $ \w -> do
      let q = pooledRead w.db w.pool
      found <- concat <$> forM w.blocks (\b -> concat <$> (mapM snd =<< q.getBlockTransactions 100 (headIn w b)))
      let json = L.toStrict (mconcat (map (Json.encode) found))
      encodeUtf8 (txHashToHex poolSpender) `B.isInfixOf` json `shouldBe` True
  describe "the ids of a block" $ do
    it "are read in pages as the block lists them" $ \w ->
      forM_ [(b, size) | b <- w.blocks, size <- [1, 7, 100, 256, 257, 1000]] $ \(b, size) -> do
        let n = length b.txs
        pages <- withSnapshotReader w.db $ \r -> sequence (Q.txIdPages r (headIn w b) size)
        map length pages `shouldBe` map snd (pageSpans size n)
        concat pages `shouldBe` b.txs
        chained <- sequence ((chainRead w.db).getBlockTxIds size (headIn w b))
        concat chained `shouldBe` b.txs
    it "are the ids of the row of the block, which has their count only" $ \w ->
      forM_ w.blocks $ \b -> do
        Q.getBlockHead w.db (headerHash b.header) `shouldReturn` Just (headIn w b)
        (.count) (headIn w b) `shouldBe` length b.txs
    it "are not read for a block asked for without them, but that of its coinbase" $ \w ->
      withSnapshotReader w.db $ \fixed -> do
        let q = pooledRead fixed w.pool
            -- the pages of the ids of a block, which fail but for one id
            first size h = [if size == 1 then page else fail "read many ids" | page <- take 1 (q.getBlockTxIds size h)]
            short = coinbaseOnly True q {getBlock = \_ -> fail "read all the ids", getBlockTxIds = first}
        forM_ w.blocks $ \b -> do
          found <- short.getBlock (headerHash b.header)
          found `shouldBe` Just (withTxIds (headIn w b) (take 1 b.txs))
          (coinbaseOnly False q).getBlock (headerHash b.header) `shouldReturn` Just b
    it "are read by a search by time for the block that it finds alone" $ \w ->
      withSnapshotReader w.db $ \fixed -> do
        read' <- newIORef []
        let q = pooledRead fixed w.pool
            noted = q {getBlock = \h -> atomicModifyIORef' read' (\hs -> (h : hs, ())) >> q.getBlock h}
            searched b = do
              let time = fromIntegral b.header.timestamp
              found <- (,) <$> blockAtOrAfter noted time <*> blockAtOrBefore noted time
              (found,) <$> atomicModifyIORef' read' ([],)
        forM_ w.blocks $ \b -> searched b `shouldReturn` ((Just b, Just b), replicate 2 (headerHash b.header))
    it "are found by time and by median time past from the times in memory, with the head of two blocks" $ \w ->
      withSnapshotReader w.db $ \fixed -> do
        heads <- newIORef (0 :: Int)
        let q = pooledRead fixed w.pool
        [Just genesis] <- mapM q.getBlock =<< q.getBlocksAtHeight 0
        let counted = q {getBlockHead = \h -> atomicModifyIORef' heads (\n -> (n + 1, ())) >> q.getBlockHead h}
            chain = genesis : w.blocks
            timeOf b = fromIntegral b.header.timestamp :: Word64
            -- the middle of the times of the eleven blocks up to one
            median height =
              let ts = map timeOf (take (min 11 (height + 1)) (drop (max 0 (height - 10)) chain))
               in sort ts !! (length ts `div` 2)
            medians = map median [0 .. length chain - 1]
            hashes = map (\b -> headerHash b.header) chain
            view = chainOf counted
        -- both only go up in this chain, so the block is known
        forM_ (concat [[t - 1, t, t + 1] | t <- medians <> map timeOf chain]) $ \t -> do
          view.firstMtpAtOrAfter t `shouldReturn` listToMaybe [h | (m, h) <- zip medians hashes, m >= t]
          view.firstAtOrAfter t `shouldReturn` listToMaybe [h | (b, h) <- zip chain hashes, timeOf b >= t]
          view.lastAtOrBefore t `shouldReturn` listToMaybe (reverse [h | (b, h) <- zip chain hashes, timeOf b <= t])
        writeIORef heads 0
        void (view.firstMtpAtOrAfter (last medians))
        readIORef heads >>= (`shouldSatisfy` (<= 2))
  it "gives the height of a request, and the time at a height, without a read of a block" $ \w ->
    withSnapshotReader w.db $ \fixed ->
      forM_ [pooledRead fixed w.pool, chainRead w.db] $ \q ->
        forM_ w.blocks $ \b -> do
          (requestHeight =<< pinnedAt b (shut q)) `shouldReturn` b.height
          (shut q).getBlockTime b.height `shouldReturn` b.header.timestamp
  describe "the best block of the requests" $ do
    it "is read once while the tip is the same" $ \w ->
      withSnapshotReader w.db $ \fixed -> do
        best <- newBestBlock
        let asks b query = keptBest best =<< pinnedAt b query
            q = pooledRead fixed w.pool
        -- each tip in turn, and back to the first one
        forM_ (w.blocks <> take 1 w.blocks) $ \b -> do
          asks b q `shouldReturn` b
          asks b (shut q) `shouldReturn` b
        asks (w.blocks !! 1) (shut q) `shouldThrow` anyIOException
    it "is encoded once while the tip is the same, with the ids of its transactions and without them" $ \w ->
      withSnapshotReader w.db $ \fixed -> do
        best <- newBestBlock
        let asks b query notx = pinnedAt b query >>= \p -> bestAnswer best p notx
            q = pooledRead fixed w.pool
            sent b notx =
              (getBlockBest @'BtcRegTest).response.send (if notx then withTxIds (headIn w b) (take 1 b.txs) else b)
            shown out = (out.status, out.headers, bodyBytes out.body)
        forM_ (w.blocks <> take 1 w.blocks) $ \b -> do
          first <- forM [True, False] (asks b q)
          map shown first `shouldBe` map (shown . sent b) [True, False]
          -- the same answer, not another with the same bytes
          again <- forM [True, False] (asks b (shut q))
          same <- (==) <$> mapM makeStableName first <*> mapM makeStableName again
          same `shouldBe` True
        asks (w.blocks !! 1) (shut q) True `shouldThrow` anyIOException
  describe "whether a transaction comes from a coinbase after a height" $ do
    it "is what a walk of its ancestors one by one says, read a generation at a time" $ \w -> do
      let q = pooledRead w.db w.pool
          top = maximum (map (.height) w.blocks)
          -- each ancestor by itself, with the count of generations
          walk height ids = do
            txs <- catMaybes <$> mapM (getTransaction q) ids
            let isLater tx = case tx.block of
                  BlockRef h _ -> h > height
                  MemRef _ -> True
                new = filter isLater txs
            if
              | null new -> return False
              | any (any isCoinbase . (.inputs)) new -> return True
              | otherwise -> walk height (nubOrd [i.outpoint.hash | tx <- new, i <- tx.inputs])
      forM_ [(h, txid) | h <- [0 .. top], b <- w.blocks, txid <- take 5 b.txs] $ \(h, txid) -> do
        said <- cbAfterHeight q h txid
        walked <- walk h [txid]
        (h, txid, said) `shouldBe` (h, txid, Just walked)
    it "is not said after the most ancestors, which are read many together" $ \w -> do
      let q = pooledRead w.db w.pool
          spent = last (w.blocks !! 4).txs
      Just real <- q.getTxData spent
      asked <- newIORef []
      made <- newIORef (0 :: Word64)
      -- every transaction has two parents of its own, none a coinbase
      let parents = do
            n <- atomicModifyIORef' made (\n -> (n + 2, n))
            let spends i x = TxIn (named i) x.script x.sequence
                named i = OutPoint {hash = TxHash (sha256 (C8.pack (show i))), index = 0}
                prev = snd (IntMap.findMin real.prevs)
            return
              real
                { tx = real.tx {inputs = [spends i x | i <- [n, n + 1], x <- take 1 real.tx.inputs], witness = []},
                  prevs = IntMap.fromList [(0, prev), (1, prev)]
                }
          endless = q {getManyTxData = \hs -> modifyIORef' asked (length hs :) >> mapM (\_ -> Just <$> parents) hs}
      cbAfterHeight endless 0 spent `shouldReturn` Nothing
      sizes <- readIORef asked
      sum sizes `shouldBe` mostAncestors
      length sizes `shouldSatisfy` (< 120)
  describe "a raw block" $ do
    it "is read in slices that make the whole record" $ \w ->
      forM_ w.blocks $ \b -> do
        let h = headerHash b.header
        Just whole <- getRawBlock w.db h
        Just slices <- blockSlices w.db h
        B.concat <$> sequence slices `shouldReturn` whole
        Just small <- blockSlicesWith plainReads {slice = 1000} w.db h
        parts <- sequence small
        B.concat parts `shouldBe` whole
        all ((<= 1000) . B.length) parts `shouldBe` True
        length parts `shouldBe` (B.length whole + 999) `div` 1000
  describe "a block of many transactions" $ do
    it "is read a page at a time, each read a slice, and each byte once" $ \w -> do
      let b = w.blocks !! 4
          step = 1024
      length b.txs `shouldBe` 251
      Just v <- getBlockFileVal w.db (headerHash b.header)
      undoSize <- maybe (fail "the block has no undo record") (return . (.size)) v.undo
      seen <- newIORef []
      let watch p = atomicModifyIORef' seen (\ps -> (p.size : ps, ()))
          counted = Reads {slice = step, seen = watch}
          taken = readIORef seen <* writeIORef seen []
      -- the block is many slices; the first page reads a few of them
      v.block.size `shouldSatisfy` (> 10 * step)
      Just pages <- blockTxDataPagesWith counted w.db (headIn w b) 10
      length pages `shouldBe` 26
      first <- taken
      firstPage <- concat <$> sequence (take 1 pages)
      length firstPage `shouldBe` 10
      read1 <- taken
      sum (first <> read1) `shouldSatisfy` (<= 4 * step)
      rest <- concat <$> sequence (drop 1 pages)
      later <- taken
      all (<= step) (first <> read1 <> later) `shouldBe` True
      sum (first <> read1 <> later) `shouldBe` v.block.size + undoSize
      -- the same transactions as read in slices of the store
      Just plain <- blockTxDataPages w.db (headIn w b) 10
      whole <- concat <$> sequence plain
      firstPage <> rest `shouldBe` whole
      -- and the raw transactions the same
      void taken
      Just raw <- blockTxBytePagesWith counted w.db (headIn w b) 10
      cut <- concat <$> sequence raw
      rawReads <- taken
      all (<= step) rawReads `shouldBe` True
      sum rawReads `shouldBe` v.block.size
      -- each the bytes that a read by its id gives, though slices end
      -- inside transactions
      byKey <- (chainRead w.db).getManyTxBytes b.txs
      (map Just cut == byKey) `shouldBe` True
    it "fails a page read twice" $ \w -> do
      let b = w.blocks !! 4
      Just (page : _) <- blockTxDataPages w.db (headIn w b) 100
      void page
      void page `shouldThrow` \(PageFailure _ e) -> e == "a page was read twice"

-- | Whether the queries of a block give what the queries by key give,
-- byte for byte: the JSON of the transactions as the store and as
-- Blockchain.info write them, with ids as hashes and as numbers, their
-- raw bytes, and the count of each piece.
sameAnswers :: StoreRead 'BtcRegTest -> BlockHead -> BlockData 'BtcRegTest -> IO Bool
sameAnswers q h b = do
  let oldPieces = pieced (evenly 100) (fmap catMaybes . getTransactions q) b.txs
  newPieces <- q.getBlockTransactions 100 h
  old <- mapM snd oldPieces
  new <- mapM snd newPieces
  oldRaw <- mapM snd (pieced (evenly 100) (fmap catMaybes . q.getManyTxBytes) b.txs)
  newRaw <- mapM snd =<< q.getBlockTxBytes 100 h
  -- each item as warpy encodes it in a page
  let json = map (Json.encode) :: [Transaction 'BtcRegTest] -> [L.ByteString]
      binfo numeric = map (Json.encode . toBinfoTxSimple numeric)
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
tipChain :: [[Tx 'BtcRegTest]]
tipChain = [[], [t1], [t2, t3], [payout], spends, [t4, t5]]
  where
    cb h = txHash (coinbaseTx h)
    pay ins outs =
      Tx 1 [TxIn o "" (Sequence maxBound) | o <- ins] [TxOut (Satoshi v) script | v <- outs] [] (LockTime 0)
    t1 = pay [OutPoint (cb 1) 0] [1000, 2000]
    t2 = pay [OutPoint (txHash t1) 0] [500]
    t3 = pay [OutPoint (cb 2) 0, OutPoint (txHash t1) 1] [7, 9]
    payout = pay [OutPoint (cb 3) 0] (replicate 250 10)
    spends = [pay [OutPoint (txHash payout) i] [fromIntegral i + 1] | i <- [0 .. 249]]
    t4 = pay [OutPoint (txHash s) 0 | s <- take 3 spends] [6]
    t5 = pay [OutPoint (txHash t3) 0] [5]

-- | The head of a block of the world, as the database has it.
headIn :: World -> BlockData 'BtcRegTest -> BlockHead
headIn w b = headOf first first b
  where
    first = Map.findWithDefault (error "a block not of the world") (headerHash b.header) w.firsts

-- | What a request at a block answers from.
pinnedAt :: BlockData 'BtcRegTest -> StoreRead 'BtcRegTest -> IO (Pinned 'BtcRegTest)
pinnedAt b query = do
  effect <- newOnce
  return Pinned {block = headerHash b.header, query, proofs = ProofReads (return []) (\_ -> return Nothing), effect}

-- | The queries, with those of a block that fail.
shut :: StoreRead n -> StoreRead n
shut q = q {getBlock = \_ -> fail "read again", getBlockHead = \_ -> fail "read again"}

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
      -- the genesis block of regtest has one transaction, number 0
      let firsts =
            Map.fromList
              (zip (map (headerHash . (.header)) blocks) (scanl (\n b -> n + fromIntegral (length b.txs)) 1 blocks))
      action World {db, blocks, firsts, pool}
        `finally` closeBlockReader files
  where
    blockOf db h = Q.getBlock db h >>= maybe (fail "a mined block is not in the database") pure
