-- | What the keeper's load of its records costs: reading the records of a
-- mempool from the database, and judging each again with the mempool of
-- the node ("Haskoin.Store.Fleet.Records", "Haskoin.Store.Fleet.Keeper").
--
-- > haskoin-store-bench reload [TXS [CHAIN [DIR]]]
--
-- TXS transactions (100,000), in chains of one to three, each transaction
-- with one or two inputs, signed with real keys, half of the chains paying
-- to P2WPKH and half to P2PKH, on CHAIN (@btc@, the default, or @bch@,
-- where both are P2PKH with the signatures of Bitcoin Cash). They are
-- written as records to a database in DIR (a temporary folder by default),
-- read back with 'readRecords', ordered as a load orders them
-- ('toJudge'), and judged again one at a time, as the load does, with
-- the scripts run, as for a transaction of a peer ('FromPeer').
--
-- What it leaves out of a real load: the reads of the database for each
-- transaction (its coins, about four keys, from the view at the tip),
-- which come from a map here, and the write of the view in Redis after.
-- It prints the seconds of each step and how many the mempool took.
module Reload (reloadBench) where

import Control.Exception (evaluate)
import Control.Monad (foldM, when)
import Data.ByteString qualified as B
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import Database.RocksDB qualified as R
import GHC.Clock (getMonotonicTime)
import Haskoin
import Data.Default (def)
import Haskoin.Store.Fleet.Records (changeOps, readRecords, toJudge)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory, withTempDirectory)
import Haskoin.Store.Keeper
import Haskoin.Validation (ChainContext (..), Utxo (..))
import System.IO (BufferMode (..), hSetBuffering, stdout)
import Text.Printf (printf)

reloadBench :: [String] -> IO ()
reloadBench args = hSetBuffering stdout LineBuffering >> run args

-- | The benchmark, its output a line at a time.
run :: [String] -> IO ()
run args = within $ \dir -> R.withDB dir def {R.createIfMissing = True} $ \db -> do
  txs <- timed "sign" $ do
    let ts = made net count
    _ <- evaluate (foldl' (\n t -> n + B.length (encode t)) 0 ts)
    return ts
  -- the coins of the chain that the roots of the chains spend: each pays
  -- the key that the root pays, as its output does
  let ids = HashSet.fromList (map txHash txs)
      coins =
        HashMap.fromList
          [ (i.outpoint, Utxo (TxOut worth o.script) 1 False)
          | t <- txs,
            o : _ <- [t.outputs],
            i <- t.inputs,
            not (HashSet.member i.outpoint.hash ids)
          ]
  _ <- evaluate (HashMap.size coins)
  timed "write the records, one batch each" $
    mapM_ (\(i, t) -> R.write db (changeOps [(t, base + i)] [])) (zip [0 ..] txs)
  records <- timed "read the records" $ do
    rs <- readRecords db
    _ <- evaluate (length rs)
    return rs
  let held = toJudge [] records
      chain now =
        Chain
          { next =
              ChainContext
                { height = 1000,
                  medianTimePast = fromIntegral base,
                  medianTimeAt = const (Just (fromIntegral base))
                },
            coins = \op -> HashMap.lookup op coins,
            hashes = IntMap.empty,
            now
          }
  k <- timed "judge again, scripts run" $ do
    k <- passes chain (newKeeper net defaultKeeperConfig base) held
    _ <- evaluate (size k)
    return k
  printf "took %d of %d transactions\n" (size k) (length records)
  where
    (count, net, within) = case args of
      [] -> (100000, btcRegTest, tmp)
      [n] -> (read n, btcRegTest, tmp)
      [n, c] -> (read n, chainNamed c, tmp)
      n : c : d : _ -> (read n, chainNamed c, withTempDirectory d "haskoin-store-reload-")
    tmp = withSystemTempDirectory "haskoin-store-reload-"
    chainNamed = \case
      "bch" -> bchRegTest
      _ -> btcRegTest
    base = 1700000000 :: Int64
    -- as the load does: a child that came before its parent is judged
    -- again after it
    passes chain k todo = do
      (k', missing) <- foldM (one chain) (k, []) todo
      if null missing || length missing == length todo
        then return k'
        else passes chain k' (reverse missing)
    one chain (k, missing) (time, tx) = do
      t0 <- getMonotonicTime
      let (adm, k') = admit (chain time) FromPeer tx k
      v <- evaluate adm.verdict
      n <- evaluate (size k')
      t1 <- getMonotonicTime
      when (n `mod` 10000 == 0) $
        printf "  a mempool of %d: the last one judged in %.2f ms\n" n ((t1 - t0) * 1000)
      case v of
        Missing _ _ -> return (k', (time, tx) : missing)
        _ -> return (k', missing)

-- | The value of each coin of the chain that a root spends.
worth :: Word64
worth = 10000000

-- | Run a step, and print how long it took.
timed :: String -> IO a -> IO a
timed what act = do
  t0 <- getMonotonicTime
  x <- act
  t1 <- getMonotonicTime
  printf "%s: %.2f s\n" what (t1 - t0)
  return x

-- | So many transactions, in chains, each root spending coins of the chain
-- worth 'worth' that pay its own key.
made :: Network -> Int -> [Tx]
made net count = go 0 []
  where
    go i acc
      | i >= count = concat (reverse acc)
      | otherwise =
          let n = 1 + i `mod` 3
              ins = 1 + (i `div` 3) `mod` 2
              witness = net.segWit && even (i `div` 7)
              roots =
                [ OutPoint (TxHash (sha256 (encode (fromIntegral i :: Word32, j :: Word32)))) 0
                | j <- [0 .. fromIntegral ins - 1]
                ]
              key = keyOf i
              txs = chainFrom witness key (zip roots (repeat worth)) (min n (count - i))
           in go (i + length txs) (txs : acc)
    keyOf i =
      fromMaybe
        (error "made: a hash is a key")
        (decodeSecKey (B.take 32 (encode (sha256 (encode (fromIntegral i :: Word32))))))
    pub key = derivePublicKey (wrapSecKey True key)
    lockOf witness key
      | witness = "\x00\x14" <> encode (pubKeyHash (pub key))
      | otherwise = "\x76\xa9\x14" <> encode (pubKeyHash (pub key)) <> "\x88\xac"
    -- a transaction that spends the coins, paying all but a fee to one
    -- output of the same key, then its child, and so on
    chainFrom _ _ _ 0 = []
    chainFrom witness key spent n =
      let value = sum (map snd spent) - 1000
          script = lockOf witness key
          output
            | witness = PayWitnessPKHash (pubKeyHash (pub key))
            | otherwise = PayPKHash (pubKeyHash (pub key))
          unsigned = Tx 2 [TxIn op "" maxBound | (op, _) <- spent] [TxOut value script] [] 0
          sigs = [SigInput output v op sigHashAll Nothing | (op, v) <- spent]
          tx = either error id (signTx net unsigned sigs [key])
       in tx : chainFrom witness key [(OutPoint (txHash tx) 0, value)] (n - 1 :: Int)
