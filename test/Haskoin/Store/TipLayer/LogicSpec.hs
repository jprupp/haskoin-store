module Haskoin.Store.TipLayer.LogicSpec (spec) where

import Control.Monad (forM, forM_, replicateM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Either (rights)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sort)
import Data.Serialize (decode, encode)
import Data.Set qualified as Set
import Database.RocksDB (columnFamilies, putCF)
import Database.RocksDB.Query (insertOp, matchingAsList)
import Haskoin
  ( Address,
    BlockHeight,
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    btcRegTest,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.Data (BlockData (..), BlockRef (..), TxData (..), TxRef (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), addrOutCF, addrTxCF, balanceCF, spenderCF, txCF, unspentCF)
import Haskoin.Store.Database.Types
  ( AddrOutKey (..),
    AddrTxKey (..),
    BalVal (..),
    SettledKey (..),
    SettledVal (..),
    SpenderKey (..),
    SpenderVal (..),
    SpentKey (..),
    balanceToVal,
  )
import Haskoin.Store.Database.Writer (insertBlock, setBest, setBlocksAtHeight, writeRaw)
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Logic (ImportException (..), revertBlock)
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Haskoin.Store.TipLayer.Fold (foldDatabase, foldDue)
import Haskoin.Store.TipLayer.Rules (mergedBalance)
import Test.Hspec

-- | Three more scripts with an address, besides the one of the coinbases.
scriptX, scriptY, scriptZ :: ByteString
scriptX = "\x00\x14" <> B.replicate 20 0x22
scriptY = "\x00\x14" <> B.replicate 20 0x33
scriptZ = "\x76\xa9\x14" <> B.replicate 20 0x44 <> "\x88\xac"

addresses :: [Address]
addresses = rights (map (scriptToAddressBS btcRegTest) [script, scriptX, scriptY, scriptZ])

-- | The transactions of the blocks of a small chain, from height 1: spends
-- of old and of recent outputs, of several in one transaction, and of an
-- output of the same block.
chain :: [[Tx]]
chain = [[], [t1], [t2, t3], [t4], [t5, t6], [t7], [t8]]
  where
    cb h = txHash (coinbaseTx h)
    pay ins outs = Tx 1 [TxIn o "" maxBound | o <- ins] [TxOut v s | (v, s) <- outs] [] 0
    t1 = pay [OutPoint (cb 1) 0] [(1000, scriptX), (2000, scriptY)]
    t2 = pay [OutPoint (txHash t1) 0] [(500, scriptY)]
    t3 = pay [OutPoint (cb 2) 0] [(7, scriptX), (9, scriptZ)]
    t4 = pay [OutPoint (txHash t1) 1, OutPoint (txHash t3) 0] [(100, scriptZ)]
    t5 = pay [OutPoint (cb 3) 0] [(1, scriptX)]
    t6 = pay [OutPoint (txHash t5) 0] [(1, scriptY)]
    t7 = pay [OutPoint (txHash t2) 0, OutPoint (txHash t4) 0] [(3, script)]
    t8 = pay [OutPoint (cb 5) 0, OutPoint (txHash t3) 1] [(4, scriptX), (5, scriptX)]

-- | What a store took over at a height, and its settled balances: a
-- database with the unspent outputs of another at that height, its best
-- block, and the fold height, as "Haskoin.Store.TipLayer.Start" leaves
-- one.
takenOver :: DatabaseReader -> DatabaseReader -> IO ()
takenOver whole db = do
  best <- Q.getBestBlock whole >>= maybe (fail "no best block") return
  bd <- Q.getBlock whole best >>= maybe (fail "no best block data") return
  coins <- dump whole (unspentCF whole.db)
  forM_ coins $ \(k, v) -> putCF db.db (unspentCF db.db) k v
  r <- run db $ \w -> do
    setBest w best
    insertBlock w bd
    setBlocksAtHeight w [best] bd.height
    writeRaw w (insertOp SettledKey SettledVal {generation = 0, height = bd.height, hash = best})
  either (fail . show) return r

-- | The keys of a column family, decoded.
keysOf ::
  (DatabaseReader -> IO [(ByteString, ByteString)]) -> DatabaseReader -> (ByteString -> Either String k) -> IO [k]
keysOf entries db get = rights . map (get . fst) <$> entries db

addrTxs :: DatabaseReader -> IO [(Address, BlockRef, TxHash)]
addrTxs db = do
  ks <- keysOf (\d -> dump d (addrTxCF d.db)) db decode
  return (sort [(a, t.block, t.txid) | AddrTxKey a t <- ks])

addrOuts :: DatabaseReader -> IO [(Address, BlockRef, OutPoint)]
addrOuts db = do
  ks <- keysOf (\d -> dump d (addrOutCF d.db)) db decode
  return (sort [(a, b, p) | AddrOutKey a b p <- ks])

-- | The record of each transaction of the database: its hash and its
-- place.
txPlaces :: DatabaseReader -> [TxHash] -> IO [(TxHash, BlockRef)]
txPlaces db hs = do
  found <- forM hs $ \h -> fmap (\td -> (h, td.block)) <$> Q.getTxData db h
  return [x | Just x <- found]

-- | Every spender under 'SpenderKey': the output and the transaction that
-- spends it.
spenders :: DatabaseReader -> IO [(OutPoint, ByteString)]
spenders db = do
  entries <- dump db (spenderCF db.db)
  return . sort $
    [ (OutPoint h (fromIntegral i), encode s)
    | (k, v) <- entries,
      Right (SpenderKey h _) <- [decode k],
      Right (SpenderVal m) <- [decode v],
      (i, s) <- IntMap.toList m
    ]

height :: BlockRef -> BlockHeight
height = \case
  BlockRef {height = h} -> h
  MemRef {} -> maxBound

balanceVal :: DatabaseReader -> Address -> IO BalVal
balanceVal db a = maybe (BalVal 0 0 0 0 0) balanceToVal <$> Q.getBalance db a

spec :: Spec
spec = describe "the rules of the chain above a fold height" $ do
  forM_ [1 .. length chain - 1] $ \s ->
    it ("give the answers of a whole database, taken over at height " <> show s) $
      withSystemTempDirectory "haskoin-store-tip-whole-" $ \wholeDir ->
        withSystemTempDirectory "haskoin-store-tip-layer-" $ \tipDir ->
          openLayered btcRegTest wholeDir $ \whole ->
            openLayered btcRegTest tipDir $ \db -> do
              let foldHeight = fromIntegral s :: BlockHeight
                  settledTxs = map txHash (concat (take s chain)) <> map (txHash . coinbaseTx) [1 .. foldHeight]
                  tipTxs =
                    map txHash (concat (drop s chain))
                      <> map (txHash . coinbaseTx) [foldHeight + 1 .. fromIntegral (length chain)]
              startChain whole
              mapM_ (mine whole) (take s chain)
              settledBalances <- mapM (balanceVal whole) addresses
              coinsThen <- dump whole (unspentCF whole.db)
              takenOver whole db
              forM_ (drop s chain) $ \txs -> mine whole txs >> mine db txs

              -- the unspent outputs are those of the whole chain
              coins <- dump db (unspentCF db.db)
              (coins ==) <$> dump whole (unspentCF whole.db) >>= (`shouldBe` True)
              -- no record of a settled transaction, and all of the others
              map fst <$> txPlaces db settledTxs >>= (`shouldBe` [])
              (==) <$> txPlaces db tipTxs <*> txPlaces whole tipTxs >>= (`shouldBe` True)
              length <$> txPlaces db tipTxs >>= (`shouldBe` length tipTxs)
              -- the histories and the unspent outputs of the addresses:
              -- those of the tip blocks
              wholeTxs <- addrTxs whole
              addrTxs db >>= (`shouldBe` [e | e@(_, b, _) <- wholeTxs, height b > foldHeight])
              wholeOuts <- addrOuts whole
              addrOuts db >>= (`shouldBe` [e | e@(_, b, _) <- wholeOuts, height b > foldHeight])
              -- the spenders: those that are in tip blocks, also of
              -- settled outputs
              let inTip = Set.fromList tipTxs
              wholeSpenders <- spenders whole
              tipPlaces <- txPlaces whole tipTxs
              spendersOfTip <-
                fmap concat . forM tipPlaces $ \(h, _) -> do
                  td <- Q.getTxData whole h >>= maybe (fail "no transaction") return
                  return [i.outpoint | i <- td.tx.inputs, i.outpoint /= nullOutPoint]
              found <- spenders db
              map fst found `shouldBe` sort spendersOfTip
              found `shouldBe` [e | e@(o, _) <- wholeSpenders, o `elem` spendersOfTip]
              Set.size inTip `shouldBe` length tipTxs
              -- where each spent output was made
              spent <- matchingAsList db.db SpentKeyS
              sort [o | (SpentKey o, _ :: BlockRef) <- spent] `shouldBe` sort spendersOfTip
              -- the balances: settled plus the difference
              deltas <- mapM (balanceVal db) addresses
              wholeBalances <- mapM (balanceVal whole) addresses
              zipWith mergedBalance settledBalances deltas `shouldBe` wholeBalances

              -- reverts down to the fold height leave the database that
              -- took over
              replicateM_ (length chain - s) (revert db)
              (coinsThen ==) <$> dump db (unspentCF db.db) >>= (`shouldBe` True)
              addrTxs db >>= (`shouldBe` [])
              addrOuts db >>= (`shouldBe` [])
              spenders db >>= (`shouldBe` [])
              length <$> dump db (balanceCF db.db) >>= (`shouldBe` 0)
              length <$> dump db (txCF db.db) >>= (`shouldBe` 0)
              (length :: [(SpentKey, BlockRef)] -> Int) <$> matchingAsList db.db SpentKeyS >>= (`shouldBe` 0)
              -- and the block of the fold height stays
              best <- Q.getBestBlock db >>= maybe (fail "no best block") return
              run db (`revertBlock` best) >>= (`shouldBe` Left BelowFold)
              fmap (.height) <$> Q.getBlock db best >>= (`shouldBe` Just foldHeight)
  forM_ [(s, s') | s <- [1 .. length chain - 2], s' <- [s + 1 .. length chain - 1]] $ \(s, s') ->
    it ("leave, after a fold from height " <> show s <> " to " <> show s' <> ", the database taken over there") $
      withSystemTempDirectory "haskoin-store-fold-whole-" $ \wholeDir ->
        withSystemTempDirectory "haskoin-store-fold-old-" $ \oldDir ->
          withSystemTempDirectory "haskoin-store-fold-new-" $ \newDir ->
            openLayered btcRegTest wholeDir $ \whole ->
              openLayered btcRegTest oldDir $ \folded ->
                openLayered btcRegTest newDir $ \direct -> do
                  startChain whole
                  mapM_ (mine whole) (take s chain)
                  takenOver whole folded
                  forM_ (take (s' - s) (drop s chain)) $ \txs -> mine whole txs >> mine folded txs
                  takenOver whole direct
                  forM_ (drop s' chain) $ \txs -> mine whole txs >> mine folded txs >> mine direct txs
                  new <- run folded (`foldDatabase` fromIntegral s') >>= either (fail . show) return
                  (new.generation, new.height) `shouldBe` (1, fromIntegral s')
                  -- every key of the chain, but the generation
                  let families db = forM [0, 1, 2, 3, 4, 5, 6, 7] $ \i -> dump db (columnFamilies db.db !! i)
                  (==) <$> families folded <*> families direct >>= (`shouldBe` True)
                  (==)
                    <$> (matchingAsList folded.db SpentKeyS :: IO [(SpentKey, BlockRef)])
                    <*> matchingAsList direct.db SpentKeyS
                    >>= (`shouldBe` True)
                  fmap (.height) <$> Q.getSettled folded `shouldReturn` Just (fromIntegral s')
                  -- and it goes on as that database does: a revert and
                  -- the same block again
                  forM_ [folded, direct] revert
                  (==) <$> families folded <*> families direct >>= (`shouldBe` True)
                  forM_ [folded, direct] (\db -> mine db (last chain))
                  (==) <$> families folded <*> families direct >>= (`shouldBe` True)
  it "say when a fold is due" $ do
    foldDue 1000 144 500 1643 5000 `shouldBe` Nothing
    foldDue 1000 144 500 1644 5000 `shouldBe` Just 644
    -- the tip of the fleet holds it back
    foldDue 1000 144 500 5000 1643 `shouldBe` Nothing
    foldDue 1000 144 500 5000 1644 `shouldBe` Just 644
