-- |
-- Module      : Haskoin.Store.Paying
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Payments of a key of the tests, made and given to a node of a bed of
-- "Haskoin.Store.MempoolSpec": coins of one coin each, a transaction that
-- spends them, signed here so that a test chooses exactly what it
-- spends, and a wait for a condition. The specs of the mirror against
-- real nodes use them ("Haskoin.Store.MirrorNodeSpec").
module Haskoin.Store.Paying
  ( testKey,
    payScript,
    coin,
    fund,
    spending,
    sendRaw,
    waitUntil,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (try)
import Control.Monad (forM, unless, when)
import Data.Aeson (Value (..))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Foldable (toList)
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store.Integration.Node
import Haskoin.Store.MempoolSpec (Bed (..))
import Test.Hspec

-- | The key of the tests.
testKey :: SecKey
testKey = fromMaybe (error "no key") (decodeSecKey (B.replicate 32 3))

-- | The script that pays a key, to the hash of its public key.
payScript :: SecKey -> ByteString
payScript k = "\x76\xa9\x14" <> encode (pubKeyHash (derivePublicKey (wrapSecKey True k))) <> "\x88\xac"

-- | 1 coin, in satoshis.
coin :: Word64
coin = 100000000

-- | Coins of 1 coin each for the key of the tests, confirmed in a block:
-- the coins, and the block.
fund :: Bed -> Int -> IO ([OutPoint], BlockHash)
fund bed n = do
  let lock = payScript testKey
      address = fromMaybe (error "no address") (eitherToMaybe (scriptToAddressBS bed.net lock) >>= addrToText bed.net)
  coins <- forM [1 .. n] $ \_ -> do
    h <- sendTo bed.node address coin
    tx <- getRawTx bed.node h
    let outs = case field "vout" tx of
          Just (Array a) -> toList a
          _ -> []
        index = [round i :: Word32 | o <- outs, isLock lock o, Just (Number i) <- [field "n" o]]
    hash <- maybe (fail "not a transaction id") return (hexToTxHash h)
    case index of
      [i] -> return (OutPoint hash i)
      _ -> fail "the wallet did not pay the key once"
  block <- generateTo bed.node 1 bed.miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
  return (coins, block)
  where
    isLock lock o = (field "scriptPubKey" o >>= textField "hex") == Just (encodeHex lock)

-- | A transaction that spends outputs of the key of the tests, each of so
-- much, and pays outputs to that key.
spending :: Network -> [(OutPoint, Word64)] -> [Word64] -> Tx
spending net ins outs = either error id (signTx net unsigned sigs [testKey])
  where
    paid = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True testKey)))
    unsigned = Tx 2 [TxIn op "" maxBound | (op, _) <- ins] [TxOut v (payScript testKey) | v <- outs] [] 0
    sigs = [SigInput paid v op sigHashAll Nothing | (op, v) <- ins]

-- | Give a transaction to the node over RPC: its id, or the message of
-- the refusal.
sendRaw :: Node -> Tx -> IO (Either Text Text)
sendRaw node tx =
  try (rpc node "sendrawtransaction" [String (encodeHex (encode tx))]) >>= \case
    Right (String t) -> return (Right t)
    Right v -> fail ("Unexpected answer to sendrawtransaction: " <> show v)
    Left (RpcError _ e) -> return (Left (fromMaybe "" (textField "message" e)))

-- | Wait for a condition, so many seconds at most, looking four times a
-- second.
waitUntil :: Int -> String -> IO Bool -> IO ()
waitUntil secs what check = go (secs * 4)
  where
    go n = do
      ok <- check
      unless ok $ do
        when (n <= (0 :: Int)) $ expectationFailure ("Gave up waiting for " <> what)
        threadDelay 250000
        go (n - 1)
