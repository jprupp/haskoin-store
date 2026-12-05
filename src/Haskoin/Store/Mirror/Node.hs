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
-- Each call is one batch of typed methods of the RPC of the link
-- ('Haskoin.Store.Node.Link.rpcBatch'), which marks the link down and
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

import Data.Maybe (isJust)
import Data.Text qualified as T
import Data.Word (Word64)
import Haskoin (BlockHash, Tx, TxHash, txHash)
import Haskoin.Bitcoind.Rpc
  ( FeeCheck (..),
    MempoolEntry (..),
    MempoolSnapshot (..),
    RpcError (..),
    getBestBlockHash,
    getMempoolEntry,
    getRawMempool,
    getRawMempoolSequence,
    one,
    sendRawTransactionWith,
  )
import Haskoin.Bitcoind.Zmq (SequenceChange (..))
import Haskoin.Store.Fleet.Proofs (ProofEntry)
import Haskoin.Store.Mirror (Chain (..), Heard (..), Sent (..))
import Haskoin.Store.Node.Link (NodeLink (..), LinkConfig (..), rpcBatch, unexpected)
import Haskoin.Store.Node.Rpc (RawTxInfo (..), getDsProofList, getRawTransactionInfo)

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
  rpcBatch link ((,,) <$> one getBestBlockHash <*> one listing <*> one getBestBlockHash) >>= \case
    (Right before, Right (ids, number), Right after) -> return PoolRead {before, ids, sequence = number, after}
    (b0, l, b1) -> unexpected "getrawmempool" (b0, fmap (const ()) l, b1)
  where
    listing = case chain of
      BitcoinCore -> (\s -> (s.txids, Just s.mempoolSequence)) <$> getRawMempoolSequence
      BitcoinCashNode -> (,Nothing) <$> getRawMempool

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
-- So the answer is asked for in full, whatever the node's options
-- ('Haskoin.Store.Node.Rpc.getRawTransactionInfo').
-- @getmempoolentry@ answers -5 too for a transaction that is not in the
-- mempool. The node runs the calls of a batch in their order, and can
-- take the transaction out between the two: either says so.
fetchTxs :: NodeLink -> [TxHash] -> IO [(TxHash, Maybe NodeTx)]
fetchTxs _ [] = return []
fetchTxs link ids = do
  answers <- rpcBatch link (traverse (\h -> (,) <$> one (getMempoolEntry h) <*> one (raw h)) ids)
  mapM read' (zip ids answers)
  where
    raw = getRawTransactionInfo link.config.net
    read' (h, (e, r)) = do
      time <- timeOf e
      body <- bodyOf h r
      return (h, NodeTx <$> body <*> time)
    -- the time of the node's entry, if the mempool has the transaction
    timeOf = \case
      Left (RpcNodeError (-5) _) -> return Nothing
      Right entry -> return (Just entry.time)
      Left e -> unexpected "getmempoolentry" e
    bodyOf h = \case
      Left (RpcNodeError (-5) _) -> return Nothing
      Right info
        | isJust info.block -> return Nothing
        | txHash info.tx == h -> return (Just info.tx)
        | otherwise -> unexpected "getrawtransaction" (txHash info.tx)
      Left e -> unexpected "getrawtransaction" e

-- | Give transactions back to the node, in one batch, in their order
-- (@sendrawtransaction@), and say of each whether the node has it now.
--
-- The node is asked to take them whatever their fee: each was in a
-- mempool already, and the limit that @sendrawtransaction@ puts on a fee
-- by default is there to stop a wallet's mistake, not to judge a
-- transaction (@maxfeerate@ 0 on Bitcoin Core, @allowhighfees@ on Bitcoin
-- Cash Node). A transaction that the node has already is 'Accepted'
-- (Bitcoin Core answers its id; Bitcoin Cash Node an error that says that
-- it has it). Any other error of the node is its refusal.
sendBack :: NodeLink -> Chain -> [Tx] -> IO [(TxHash, Sent)]
sendBack _ _ [] = return []
sendBack link chain txs = do
  answers <- rpcBatch link (traverse (one . sendRawTransactionWith anyFee) txs)
  mapM said (zip txs answers)
  where
    anyFee = case chain of
      BitcoinCore -> CoreMaxFeeRate 0
      BitcoinCashNode -> BchnAllowHighFees True
    said (tx, answer) = case answer of
      Right _ -> return (txHash tx, Accepted)
      Left (RpcNodeError _ why) -> return (txHash tx, judged why)
      Left (RpcWarmingUp _ why) -> return (txHash tx, judged why)
      Left e -> unexpected "sendrawtransaction" e
    judged why
      | "already" `T.isInfixOf` T.toLower why, not (inChain why) = Accepted
      | otherwise = Refused
    -- in the chain already: the node has it in a block, not in its mempool
    inChain why = any (`T.isInfixOf` T.toLower why) ["chain", "utxo"]

-- | The double-spend proofs of Bitcoin Cash Node's mempool, each as the
-- node shows it, with the transaction that it is attached to
-- ('Haskoin.Store.Node.Rpc.getDsProofList').
proofList :: NodeLink -> IO [ProofEntry]
proofList link = rpcBatch link (one getDsProofList) >>= either (unexpected "getdsprooflist") return

-- | What the machine hears in a change of @sequence@ of Bitcoin Core
-- ('Haskoin.Bitcoind.Zmq.SequenceChange'): a transaction added to the
-- mempool (@A@) or removed from it (@R@), with the mempool's sequence
-- number. 'Nothing' for the changes of blocks, which the follower hears.
sequenceHeard :: SequenceChange -> Maybe (Heard TxHash)
sequenceHeard = \case
  TxAdded h s -> Just (Added h s)
  TxRemoved h s -> Just (Removed h s)
  BlockConnected _ -> Nothing
  BlockDisconnected _ -> Nothing
