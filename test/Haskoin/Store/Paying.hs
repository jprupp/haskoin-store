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
  ( coin,
    fund,
    spending,
    sendRaw,
    waitUntil,
  )
where

import Control.Exception (try)
import Control.Monad (forM, unless)
import Data.Bytewise.Json (Value (..))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Word (Word64)
import Haskoin
import Haskoin.Store.Integration.Backoff (holdsWithin)
import Haskoin.Store.Integration.Node
import Haskoin.Store.MempoolSpec (Bed (..), payOnce)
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
fund :: (KnownNetwork n) => Bed n -> Int -> IO ([OutPoint], BlockHash)
fund bed n = do
  coins <- forM [1 .. n] $ \_ -> payOnce bed (payScript testKey) coin
  block <- generateTo bed.node 1 bed.miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
  return (coins, block)

-- | A transaction that spends outputs of the key of the tests, each of so
-- much, and pays outputs to that key. The network given is the one of the
-- transaction: it says the type, and the signatures are those of its chain.
spending :: (KnownNetwork n) => Network n -> [(OutPoint, Word64)] -> [Word64] -> Tx n
spending _ ins outs = either error id (signTx unsigned sigs [testKey])
  where
    paid = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True testKey)))
    unsigned =
      Tx
        2
        [TxIn op "" (Sequence maxBound) | (op, _) <- ins]
        [TxOut (Satoshi v) (payScript testKey) | v <- outs]
        []
        (LockTime 0)
    sigs = [SigInput paid (Satoshi v) Nothing op sigHashAll Nothing | (op, v) <- ins]

-- | Give a transaction to the node over RPC: its id, or the message of
-- the refusal.
sendRaw :: (KnownChain n) => Node -> Tx n -> IO (Either Text Text)
sendRaw node tx =
  try (rpc node "sendrawtransaction" [String (encodeHex (encode tx))]) >>= \case
    Right (String t) -> return (Right t)
    Right v -> fail ("Unexpected answer to sendrawtransaction: " <> show v)
    Left (RpcError _ e) -> return (Left (fromMaybe "" (textField "message" e)))

-- | Wait for a condition, so many seconds at most, looking again soon
-- after each look ('holdsWithin'): for a condition that nothing signals.
waitUntil :: Int -> String -> IO Bool -> IO ()
waitUntil secs what check = do
  ok <- holdsWithin (fromIntegral secs) check
  unless ok $ expectationFailure ("Gave up waiting for " <> what)
