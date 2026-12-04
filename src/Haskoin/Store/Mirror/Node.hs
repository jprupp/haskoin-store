-- |
-- Module      : Haskoin.Store.Mirror.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the mirror of a node's mempool ("Haskoin.Store.Mirror") asks of
-- the node, and how it reads what the node publishes: the calls of the
-- RPC behind its three requests, and the messages of @sequence@ behind
-- what it hears of Bitcoin Core.
--
-- Each call is one batch of the RPC of the link
-- ('Haskoin.Store.Node.Link.rpcCalls'), which marks the link down and
-- throws if the node does not answer within the bound of a call. An error
-- that the node gives for one transaction is an answer, read here; any
-- other answer that cannot be read throws, and the runner tells the
-- machine that the request failed ("Haskoin.Store.Mirror.Run").
module Haskoin.Store.Mirror.Node
  ( -- * Requests
    readPool,
    fetchTxs,
    sendBack,
    proofList,

    -- * What the node publishes
    sequenceHeard,
  )
where

import Control.Exception (throwIO)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytes.Get (runGetS)
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (deserialize, serialize)
import Data.Foldable (toList)
import Data.Serialize (decode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin (Tx, TxHash, decodeHex, encodeHex, hexToTxHash, txHash, txHashToHex)
import Haskoin.Store.Mirror (Chain (..), Heard (..), Sent (..))
import Haskoin.Store.Node.Link (NodeLink, rpcCalls)
import Haskoin.Store.NodeRpc (RpcFailure (..))
import Haskoin.Validation.BitcoinCashNode.Mempool.DoubleSpendProof (DoubleSpendProof, decodeProof)

-- | The ids of the node's mempool, with the mempool's sequence number on
-- Bitcoin Core, read under the same lock as the ids
-- (@getrawmempool false true@, @MempoolToJSON@ of @src\/rpc\/mempool.cpp@).
-- Bitcoin Cash Node has no such number (@getrawmempool@). Both list a
-- transaction after those of the mempool that it spends from.
readPool :: NodeLink -> Chain -> IO ([TxHash], Maybe Word64)
readPool link chain = case chain of
  BitcoinCore ->
    one "getrawmempool" [A.Bool False, A.Bool True] >>= \case
      A.Object o
        | Just (A.Array ids) <- KeyMap.lookup "txids" o,
          Just (A.Number n) <- KeyMap.lookup "mempool_sequence" o,
          n >= 0 ->
            (,Just (round n)) <$> mapM txidOf (toList ids)
      v -> unexpected "getrawmempool" v
  BitcoinCashNode ->
    one "getrawmempool" [] >>= \case
      A.Array ids -> (,Nothing) <$> mapM txidOf (toList ids)
      v -> unexpected "getrawmempool" v
  where
    one name params =
      rpcCalls link [(name, params)] >>= \case
        [Right v] -> return v
        other -> unexpected name other
    txidOf v = maybe (unexpected "getrawmempool" v) return (hexToTxHash =<< text v)

-- | Transactions of the node's mempool, by their ids, in one batch
-- (@getrawtransaction ID true@): 'Nothing' for one that the mempool does
-- not have. Without @-txindex@ the call looks in the mempool alone, and
-- answers @RPC_INVALID_ADDRESS_OR_KEY@ (-5, in both nodes) for the rest.
-- With it, a node also finds a transaction of a block, and says which
-- block (@blockhash@): such a transaction is not in the mempool either.
-- So the answer is asked for in full, whatever the node's options; the
-- fields other than @hex@ and @blockhash@ are not read.
fetchTxs :: NodeLink -> [TxHash] -> IO [(TxHash, Maybe Tx)]
fetchTxs _ [] = return []
fetchTxs link ids = do
  answers <- rpcCalls link [("getrawtransaction", [A.String (txHashToHex h), A.Bool True]) | h <- ids]
  if length answers /= length ids
    then unexpected "getrawtransaction" (length answers)
    else mapM read' (zip ids answers)
  where
    read' (h, answer) = case answer of
      Left e | code e == Just (-5) -> return (h, Nothing)
      Right (A.Object o)
        | KeyMap.member "blockhash" o -> return (h, Nothing)
        | Just tx <- txOf =<< KeyMap.lookup "hex" o, txHash tx == h -> return (h, Just tx)
      other -> unexpected "getrawtransaction" other
    txOf v = text v >>= decodeHex >>= either (const Nothing) Just . runGetS deserialize

-- | Give transactions back to the node, in one batch, in their order
-- (@sendrawtransaction@), and say of each whether the node has it now.
--
-- The node is asked to take them whatever their fee: each was in a
-- mempool already, and the limit that @sendrawtransaction@ puts on a fee
-- by default is there to stop a wallet's mistake, not to judge a
-- transaction (@maxfeerate@ 0 on Bitcoin Core, @allowhighfees@ on Bitcoin
-- Cash Node). A transaction that the node has already is 'Accepted'
-- (Bitcoin Core answers its id; Bitcoin Cash Node an error that says that
-- it has it). Any other error is the node's refusal.
sendBack :: NodeLink -> Chain -> [Tx] -> IO [(TxHash, Sent)]
sendBack _ _ [] = return []
sendBack link chain txs = do
  answers <- rpcCalls link [("sendrawtransaction", [A.String (hexOf tx), anyFee]) | tx <- txs]
  if length answers /= length txs
    then unexpected "sendrawtransaction" (length answers)
    else return (zipWith said txs answers)
  where
    anyFee = case chain of
      BitcoinCore -> A.Number 0
      BitcoinCashNode -> A.Bool True
    hexOf tx = encodeHex (runPutS (serialize tx))
    said tx = \case
      Right _ -> (txHash tx, Accepted)
      Left e
        | Just why <- message e, "already" `T.isInfixOf` T.toLower why, not (inChain why) -> (txHash tx, Accepted)
        | otherwise -> (txHash tx, Refused)
    -- in the chain already: the node has it in a block, not in its mempool
    inChain why = any (`T.isInfixOf` T.toLower why) ["chain", "utxo"]

-- | The double-spend proofs of Bitcoin Cash Node's mempool, each with the
-- transaction that it is attached to (@getdsprooflist 1@: the proof as
-- the network sends it, and the id of its transaction, or none for a proof
-- whose transaction the node does not have, which is left out).
proofList :: NodeLink -> IO [(DoubleSpendProof, TxHash)]
proofList link =
  rpcCalls link [("getdsprooflist", [A.Number 1])] >>= \case
    [Right (A.Array entries)] -> concat <$> mapM entry (toList entries)
    other -> unexpected "getdsprooflist" other
  where
    entry = \case
      A.Object o
        | Just bytes <- decodeHex =<< text =<< KeyMap.lookup "hex" o,
          Right proof <- decodeProof bytes ->
            case KeyMap.lookup "txid" o of
              Just A.Null -> return []
              Just v | Just h <- hexToTxHash =<< text v -> return [(proof, h)]
              v -> unexpected "getdsprooflist" v
      v -> unexpected "getdsprooflist" v

-- | What the machine hears in a message of @sequence@ of Bitcoin Core
-- ('Haskoin.Store.NodeZmq.MempoolEvent'): a hash of 32 bytes in the order
-- in which people write it, a letter, and for @A@ (added) and @R@
-- (removed) the mempool's sequence number in eight bytes, least
-- significant first. 'Nothing' for any other body.
sequenceHeard :: ByteString -> Maybe (Heard TxHash)
sequenceHeard body = case B.unpack (B.drop 32 body) of
  0x41 : rest | Just s <- word64 rest -> (`Added` s) <$> hash
  0x52 : rest | Just s <- word64 rest -> (`Removed` s) <$> hash
  _ -> Nothing
  where
    hash = either (const Nothing) Just (decode (B.reverse (B.take 32 body)))
    word64 bytes
      | length bytes == 8 = Just (foldr (\w acc -> acc `shiftL` 8 .|. fromIntegral w) 0 bytes)
      | otherwise = Nothing

text :: A.Value -> Maybe Text
text = \case
  A.String t -> Just t
  _ -> Nothing

-- | The code of an error of the node.
code :: A.Value -> Maybe Int
code = \case
  A.Object o | Just (A.Number c) <- KeyMap.lookup "code" o -> Just (round c)
  _ -> Nothing

-- | The message of an error of the node.
message :: A.Value -> Maybe Text
message = \case
  A.Object o | Just (A.String m) <- KeyMap.lookup "message" o -> Just m
  _ -> Nothing

unexpected :: (Show v) => Text -> v -> IO a
unexpected name v = throwIO (RpcFailure ("Unexpected answer to " <> T.unpack name <> ": " <> take 200 (show v)))
