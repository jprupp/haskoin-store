-- | Reads of the chain when the chain changes between two of them, and the
-- lookup of many keys: an answer is of one block and one view, or it is
-- refused. The changes are made between the reads by the test itself, not
-- by a thread beside it.
module Haskoin.Store.Database.ViewReadsSpec (spec) where

import Control.Concurrent (myThreadId)
import Control.Concurrent.MVar (newEmptyMVar, readMVar, tryPutMVar)
import Control.Exception (evaluate)
import Control.Monad (forM_, replicateM, replicateM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub)
import Data.Maybe (fromMaybe, isJust)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin
  ( Address,
    BlockHash,
    LockTime (..),
    Net (BtcRegTest),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    btcRegTest,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Cores (newFan)
import Haskoin.Store.Data (Balance (..), BlockRef (..), Spender (..), Transaction (..), TxData (..), zeroBalance)
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock, noteMoved)
import Haskoin.Store.Database.BlockPages (blockSlices, blockTxDataPages)
import Haskoin.Store.Database.Bodies (blockTxData, chainTxBytes, chainTxData, chainTxsWith)
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder (FolderOptions (..), Held (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..), chainRead, emptyPool, pooledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), LiveStream (..), Source (..), withFixed)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Histories (mine, openWith, revert, startChain)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = describe "The reads of the chain" $ do
  describe "of the ids of a block, from a head read before a reorganisation" $ do
    it "are those of the block when it was taken back for another" $
      withDb $ \db -> do
        replicateM_ 2 (mine db [])
        b <- headOf db =<< mine db [paying 1]
        revert db
        _ <- mine db [paying 2]
        Q.blockTxIds db b `shouldReturn` idsWith (paying 1)
    it "are those of the block when it came back to the chain" $
      withDb $ \db -> do
        replicateM_ 2 (mine db [])
        h <- mine db [paying 1]
        revert db
        b <- headOf db h
        b.main `shouldBe` False
        mine db [paying 1] `shouldReturn` h
        Q.blockTxIds db b `shouldReturn` idsWith (paying 1)
    it "are of one block in all its pages, or refused once the block is forgotten" $
      withDb $ \db -> do
        replicateM_ 2 (mine db [])
        h <- mine db [paying 1]
        b <- headOf db h
        case (chainRead db).getBlockTxIds 1 b of
          [page1, page2] -> do
            one <- page1
            revert db
            _ <- mine db [paying 2]
            two <- page2
            one <> two `shouldBe` idsWith (paying 1)
            replicateM_ 3 (mine db [])
            page2 `shouldThrow` (== C.LeftBlockUnknown h)
          pages -> expectationFailure (show (length pages) <> " pages")
  it "of a transaction are all of one view, also when its block is taken back and forgotten between them" $
    withDb $ \db -> do
      a <- mine db []
      _ <- mine db []
      _ <- mine db [paying 1]
      -- the block at height 1 is not where the reader looks first, so the
      -- read asks where it is; the block at height 3 goes then
      Just right <- getBlockFileVal db a
      noteMoved db a (BlockFileVal {block = right.block {offset = right.block.offset + 1}, undo = right.undo})
      asked <- newIORef (0 :: Int)
      writeIORef db.relocate $ \_ -> do
        atomicModifyIORef' asked (\n -> (n + 1, ()))
        revert db
        replicateM_ 4 (mine db [])
        return (Just right)
      found <- chainTxData db [(txHash (coinbase 1), BlockRef 1 0), (txHash (paying 1), BlockRef 3 1)]
      map (.tx) found `shouldBe` [coinbase 1, paying 1]
      readIORef asked `shouldReturn` 1
  it "of a block whose first file is gone find the block at its new place" $
    withDb $ \db -> do
      replicateM_ 2 (mine db [])
      h <- mine db [paying 1]
      Just right <- getBlockFileVal db h
      Just block <- Q.getBlock db h
      let gone place = place {file = 99}
          ref = (txHash (paying 1), BlockRef 3 1)
          -- a read of the block when its recorded places are in files that
          -- are not there, with how often it asked where the block is
          moved :: IO a -> IO (a, Int)
          moved = movedFrom BlockFileVal {block = gone right.block, undo = gone <$> right.undo}
          movedFrom :: BlockFileVal -> IO a -> IO (a, Int)
          movedFrom places ask = do
            noteMoved db h places
            asked <- newIORef (0 :: Int)
            writeIORef db.relocate $ \_ -> atomicModifyIORef' asked (\n -> (n + 1, Just right))
            (,) <$> ask <*> readIORef asked
      bytes <- getRawBlock db h
      bytes `shouldSatisfy` isJust
      moved (getRawBlock db h) `shouldReturn` (bytes, 1)
      moved (map (.tx) <$> chainTxData db [ref]) `shouldReturn` ([paying 1], 1)
      moved (chainTxBytes db [fst ref]) `shouldReturn` ([(fst ref, encode (paying 1))], 1)
      moved (fmap (map fst) <$> blockTxData db block) `shouldReturn` (Just (idsWith (paying 1)), 1)
      moved (fmap (fmap B.concat) . traverse sequence =<< blockSlices db h) `shouldReturn` (bytes, 1)
      b <- headOf db h
      let paged = fmap (map (.tx) . concat) <$> (traverse sequence =<< blockTxDataPages db b 1)
      moved paged `shouldReturn` (Just [coinbase 3, paying 1], 1)
      -- the block still at its place, and its undo file gone
      movedFrom right {undo = gone <$> right.undo} paged `shouldReturn` (Just [coinbase 3, paying 1], 1)
      getBlockFileVal db h `shouldReturn` Just right
      -- and the files hold it nowhere: read by key, and no failure
      noteMoved db h right {undo = gone <$> right.undo}
      writeIORef db.relocate (\_ -> return Nothing)
      paged `shouldReturn` Nothing
  it "that give pages, or take or give tx numbers, are refused on a reader of the newest view" $
    withDb $ \db -> do
      _ <- mine db []
      addr <- payee
      let refused what act = act `shouldThrow` (\(LiveStream w) -> w == what)
      refused "historyPages" (void (Q.historyPages db addr Nothing 0 10 10 (\_ -> return [()])))
      refused "unspentPages" (void (Q.unspentPages db Nothing addr 0 10 10 (const ())))
      refused "getTxIdsIn" (void (Q.getTxIdsIn db [(0, BlockRef 0 0)]))
      refused "refPage" (void (Q.refPage db (VU.singleton 0)))
      refused "startNumber" (void (Q.startNumber db (BlockRef 0 0) >>= evaluate))
      refused "getEntriesFrom" (void (Q.getEntriesFrom db 0 [addr]))
      refused "withPlaces" (Q.withPlaces db (\places -> void (Q.placeAt places 0)))
  it "of many balances and transactions are made by two threads at once, in the order asked" $
    withDb $ \db -> do
      replicateM_ 2 (mine db [])
      addr <- payee
      others <- mapM (either fail return . scriptToAddressBS . unusedScript) [1 .. 300]
      two <- newFan 2
      withFixed db $ \fixed -> do
        let addrs = take 150 others <> [addr] <> drop 150 others
            ids = map (txHash . paying) [1 .. 300]
            asked = take 150 ids <> [txHash (coinbase 2)] <> drop 150 ids <> [txHash (coinbase 1)]
            db2 = fixed {fan = two}
        balances <- together db2 (`Q.getBalances` addrs)
        map (.address) balances `shouldBe` addrs
        [b | b <- balances, b /= zeroBalance b.address] `shouldSatisfy` ((== [addr]) . map (.address))
        datas <- together db2 $ \r -> chainTxsWith r (\_ td -> return (td.block, td.tx)) asked
        datas `shouldBe` [(txHash (coinbase i), (BlockRef (fromIntegral i) 0, coinbase i)) | i <- [2, 1]]
        raw <- together db2 $ \r -> chainTxBytes r asked
        raw `shouldBe` [(txHash (coinbase i), encode (coinbase i)) | i <- [2, 1]]
  it "of a few balances and transactions stay on the thread that asks" $
    withDb $ \db -> do
      replicateM_ 2 (mine db [])
      addr <- payee
      four <- newFan 4
      threads <- newIORef []
      withFixed db $ \fixed -> do
        let noted =
              beforeReads
                (myThreadId >>= \t -> atomicModifyIORef' threads (\ts -> (t : ts, ())))
                fixed
                  { fan =
                      four
                  }
        _ <- Q.getBalances noted (replicate 31 addr)
        _ <- chainTxsWith noted (\_ _ -> return ()) (replicate 7 (txHash (coinbase 1)))
        _ <- chainTxBytes noted (replicate 23 (txHash (coinbase 1)))
        me <- myThreadId
        nub <$> readIORef threads `shouldReturn` [me]

  it "of a list give what the pool has first, then the chain, in the order asked and as often" $
    withDb $ \db -> do
      replicateM_ 2 (mine db [])
      _ <- mine db [paying 1]
      let spentBy tx = IntMap.singleton 0 Spender {txid = txHash tx, index = 0}
          pooled tx = TxData (MemRef 7) tx IntMap.empty False False 7 IntMap.empty
          -- the pool still has a transaction of the chain, and spends an
          -- output of another
          inPool = [(txHash tx, pooled tx) | tx <- [coinbase 2, paying 2, paying 3]]
          pool =
            emptyPool
              { bodies =
                  return
                    . map
                      (\h -> (lookup h inPool, if h == txHash (coinbase 3) then spentBy (paying 9) else IntMap.empty))
              }
          known =
            [ (txHash tx, (ref, tx, spenders))
            | (ref, tx, spenders) <-
                [ (BlockRef 1 0, coinbase 1, spentBy (paying 1)),
                  (MemRef 7, coinbase 2, IntMap.empty),
                  (BlockRef 3 0, coinbase 3, spentBy (paying 9)),
                  (BlockRef 3 1, paying 1, IntMap.empty),
                  (MemRef 7, paying 2, IntMap.empty),
                  (MemRef 7, paying 3, IntMap.empty)
                ]
            ]
          q = pooledRead db pool
      -- every list of three ids at most, one of them of no transaction
      forM_ (concatMap (`replicateM` (txHash (paying 4) : map fst known)) [0 .. 3]) $ \hs -> do
        let expected = map (`lookup` known) hs
        datas <- q.getManyTxData hs
        map (fmap (\td -> (td.block, td.tx, td.spenders))) datas `shouldBe` expected
        q.getManyTxBytes hs `shouldReturn` map (fmap (\(_, tx, _) -> encode tx)) expected
        q.getTransactionsWith (\t -> encode t.txid) hs `shouldReturn` [encode h | (h, Just _) <- zip hs expected]

-- | Ask a reader of one view a list, where the first thread that reads the
-- database goes on only once another has read it too: one thread alone would
-- wait for ever.
together :: DatabaseReader n -> (DatabaseReader n -> IO a) -> IO a
together r ask = do
  first <- newIORef Nothing
  another <- newEmptyMVar
  let meet = do
        me <- myThreadId
        waits <- atomicModifyIORef' first $ \was -> let t = fromMaybe me was in (Just t, t == me)
        if waits then readMVar another else void (tryPutMVar another ())
  ask (beforeReads meet r)

-- | A reader of one view that runs an action before each lookup of a
-- balance or of an id.
beforeReads :: IO () -> DatabaseReader n -> DatabaseReader n
beforeReads act r = case r.db of
  Live _ -> error "a live reader for one view"
  Fixed held ->
    let v = held.chain.view
        noted = v {C.find = \n k -> act >> v.find n k, C.candidates = \n k -> act >> v.candidates n k}
     in r {db = Fixed held {chain = held.chain {C.view = noted}}}

-- | An empty chain with block files, which keeps two blocks: one taken back
-- is forgotten when the chain is two blocks past its height.
withDb :: (DatabaseReader 'BtcRegTest -> IO a) -> IO a
withDb f = withSystemTempDirectory "haskoin-store-view-reads-" $ \dir ->
  openWith FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024} btcRegTest (dir </> "db") $ \db ->
    startChain db >> f db

headOf :: DatabaseReader 'BtcRegTest -> BlockHash -> IO BlockHead
headOf db h = Q.getBlockHead db h >>= maybe (fail "no head of the block") return

coinbase :: Int -> Tx 'BtcRegTest
coinbase = coinbaseTx . fromIntegral

-- | A transaction that spends the coinbase of height 1 and pays an amount.
paying :: Int -> Tx 'BtcRegTest
paying amount =
  Tx
    1
    [TxIn (OutPoint (txHash (coinbase 1)) 0) "" (Sequence maxBound)]
    [TxOut (Satoshi (fromIntegral amount)) script]
    []
    (LockTime 0)

-- | The ids of a block at height 3 with a transaction.
idsWith :: Tx 'BtcRegTest -> [TxHash]
idsWith tx = [txHash (coinbase 3), txHash tx]

-- | The address that every output pays.
payee :: IO (Address 'BtcRegTest)
payee = either fail return (scriptToAddressBS script)

-- | A script of an address that nothing pays.
unusedScript :: Word32 -> ByteString
unusedScript i = "\x76\xa9\x14" <> B.replicate 16 0x22 <> runPut (putBE i) <> "\x88\xac"
