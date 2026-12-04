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
    PoolRead (..),
    fetchTxs,
    NodeTx (..),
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
import Haskoin (BlockHash, Tx, TxHash, decodeHex, encodeHex, hexToBlockHash, hexToTxHash, txHash, txHashToHex)
import Haskoin.Store.Mirror (Chain (..), Heard (..), Sent (..))
import Haskoin.Store.Node.Link (NodeLink, rpcCalls)
import Haskoin.Store.NodeRpc (RpcFailure (..))
import Haskoin.Store.Fleet.Proofs (ProofEntry, proofEntry)

-- | A reading of the node's mempool, between two looks at its best block.
data PoolRead = PoolRead
  { -- | the node's best block just before the ids were read
    before :: !BlockHash,
    -- | the ids of the mempool, in the node's order
    ids :: ![TxHash],
    -- | Bitcoin Core: the mempool's sequence number, read with the ids
    sequence :: !(Maybe Word64),
    -- | the node's best block just after
    after :: !BlockHash
  }
  deriving (Eq, Show)

-- | The ids of the node's mempool, with the mempool's sequence number on
-- Bitcoin Core, read under the same lock as the ids
-- (@getrawmempool false true@, @MempoolToJSON@ of @src\/rpc\/mempool.cpp@).
-- Bitcoin Cash Node has no such number (@getrawmempool@). Both list a
-- transaction after those of the mempool that it spends from.
--
-- The best block of the node is read just before and just after, in the
-- same batch: both nodes run the calls of a batch one after the other, in
-- their order (@JSONRPCExecBatch@ of @src\/rpc\/server.cpp@ in Bitcoin
-- Cash Node, the loop over the batch in @HTTPReq_JSONRPC@ of
-- @src\/httprpc.cpp@ in Bitcoin Core). The node can connect a block between
-- two calls, so one look would not do: the ids are of the chain of the
-- best block only when both looks agree. The mirror uses it to tell a
-- transaction that the node dropped from one that it confirmed
-- ("Haskoin.Store.Mirror", @onTip@ of t'Haskoin.Store.Mirror.Listing').
readPool :: NodeLink -> Chain -> IO PoolRead
readPool link chain =
  rpcCalls link [best, listing, best] >>= \case
    [Right b0, Right v, Right b1] -> do
      before <- blockOf b0
      after <- blockOf b1
      (ids, number) <- idsOf v
      return PoolRead {before, ids, sequence = number, after}
    other -> unexpected "getrawmempool" other
  where
    best = ("getbestblockhash", [])
    listing = case chain of
      BitcoinCore -> ("getrawmempool", [A.Bool False, A.Bool True])
      BitcoinCashNode -> ("getrawmempool", [])
    idsOf v = case (chain, v) of
      (BitcoinCore, A.Object o)
        | Just (A.Array ids) <- KeyMap.lookup "txids" o,
          Just (A.Number n) <- KeyMap.lookup "mempool_sequence" o,
          n >= 0 ->
            (,Just (round n)) <$> mapM txidOf (toList ids)
      (BitcoinCashNode, A.Array ids) -> (,Nothing) <$> mapM txidOf (toList ids)
      _ -> unexpected "getrawmempool" v
    blockOf v = maybe (unexpected "getbestblockhash" v) return (hexToBlockHash =<< text v)
    txidOf v = maybe (unexpected "getrawmempool" v) return (hexToTxHash =<< text v)

-- | A transaction of the node's mempool, with the time at which the node
-- took it into its mempool.
data NodeTx = NodeTx
  { tx :: !Tx,
    -- | seconds since 1970, by the node's clock: @time@ of
    -- @getmempoolentry@, the time of the node's entry
    -- (@CTxMemPoolEntry::GetTime@)
    time :: !Word64
  }
  deriving (Eq, Show)

-- | Transactions of the node's mempool, by their ids, each with the time
-- at which the node took it, in one batch: for each id
-- @getmempoolentry ID@, then @getrawtransaction ID true@. 'Nothing' for
-- one that the node says is not in its mempool, by either call.
--
-- The time is the node's, so that every store that follows a node, and
-- every fleet, shows the same time for a transaction of the pool, and
-- the time means what it means at the node: when the node took the
-- transaction into its mempool. Both nodes keep it in the entry, in
-- seconds, and give it as @time@ of @getmempoolentry@ (@entryToJSON@ of
-- @src\/rpc\/blockchain.cpp@ in Bitcoin Cash Node, @entryToJSON@ of
-- @src\/rpc\/mempool.cpp@ in Bitcoin Core). A transaction loaded from
-- @mempool.dat@ at a start keeps the time that the file saved
-- (@LoadMempool@). One that a reorganisation returns to the mempool from
-- a block taken back has the time of its return on Bitcoin Core
-- (@MaybeUpdateMempoolForReorg@); on Bitcoin Cash Node, which takes the
-- whole mempool out and back in at a reorganisation, those of the
-- mempool keep their time, and those of the blocks have the time of
-- their return (@DisconnectedBlockTransactions::updateMempoolForReorg@).
--
-- Without @-txindex@, @getrawtransaction@ looks in the mempool alone, and
-- answers @RPC_INVALID_ADDRESS_OR_KEY@ (-5, in both nodes) for the rest.
-- With it, a node also finds a transaction of a block, and says which
-- block (@blockhash@): such a transaction is not in the mempool either.
-- So the answer is asked for in full, whatever the node's options; the
-- fields other than @hex@ and @blockhash@ are not read.
-- @getmempoolentry@ answers -5 too for a transaction that is not in the
-- mempool. The node runs the calls of a batch in their order, and can
-- take the transaction out between the two: either says so.
fetchTxs :: NodeLink -> [TxHash] -> IO [(TxHash, Maybe NodeTx)]
fetchTxs _ [] = return []
fetchTxs link ids = do
  answers <- rpcCalls link (concat [[entry h, raw h] | h <- ids])
  if length answers /= 2 * length ids
    then unexpected "getmempoolentry and getrawtransaction" (length answers)
    else mapM read' (zip ids (pairs answers))
  where
    entry h = ("getmempoolentry", [A.String (txHashToHex h)])
    raw h = ("getrawtransaction", [A.String (txHashToHex h), A.Bool True])
    pairs (a : b : rest) = (a, b) : pairs rest
    pairs _ = []
    read' (h, (e, r)) = do
      time <- timeOf e
      body <- bodyOf h r
      return (h, NodeTx <$> body <*> time)
    -- the time of the node's entry, if the mempool has the transaction
    timeOf = \case
      Left e | code e == Just (-5) -> return Nothing
      Right (A.Object o)
        | Just (A.Number t) <- KeyMap.lookup "time" o, t >= 0 -> return (Just (round t))
      other -> unexpected "getmempoolentry" other
    bodyOf h = \case
      Left e | code e == Just (-5) -> return Nothing
      Right (A.Object o)
        | KeyMap.member "blockhash" o -> return Nothing
        | Just tx <- txOf =<< KeyMap.lookup "hex" o, txHash tx == h -> return (Just tx)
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

-- | The double-spend proofs of Bitcoin Cash Node's mempool, each as the
-- node shows it, with the transaction that it is attached to
-- (@getdsprooflist 3@, which leaves out the proofs whose transaction the
-- node does not have). A proof that is not of the node's form is an
-- unexpected answer, which names what is wrong with it
-- ('Haskoin.Store.Fleet.Proofs.proofEntry').
proofList :: NodeLink -> IO [ProofEntry]
proofList link =
  rpcCalls link [("getdsprooflist", [A.Number 3])] >>= \case
    [Right (A.Array entries)] -> mapM entry (toList entries)
    other -> unexpected "getdsprooflist" other
  where
    entry v = either (\why -> unexpected "getdsprooflist" (why, v)) return (proofEntry v)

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
