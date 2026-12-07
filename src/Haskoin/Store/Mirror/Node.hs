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
-- RPC behind its two requests, and the messages of @sequence@ behind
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
    proofList,

    -- * What the node publishes
    sequenceHeard,
  )
where

import Control.Concurrent.Async (mapConcurrently)
import Control.Monad (zipWithM)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Word (Word64)
import Haskoin (BlockHash, Tx, TxHash, txHash)
import Haskoin.Bitcoind.Rpc
  ( MempoolEntry (..),
    MempoolSnapshot (..),
    RpcError (..),
    getBestBlockHash,
    getMempoolEntry,
    getRawMempool,
    getRawMempoolSequence,
    getRawTransaction,
    one,
  )
import Haskoin.Bitcoind.Zmq (SequenceChange (..))
import Haskoin.Store.Fleet.Proofs (ProofEntry)
import Haskoin.Store.Mirror (Chain (..), Heard (..))
import Haskoin.Store.Node.Link (NodeLink (..), LinkConfig (..), rpcBatch, unexpected)
import Haskoin.Store.Node.Rpc (getDsProofList)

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
-- at which the node took it, in the order of the ids: 'Nothing' for one
-- that the node says is not in its mempool.
--
-- The ids are cut into at most @fetchConnections@ (four) parts of equal size,
-- which go to the node at once, each on a connection of its own (the
-- client of haskoin-core opens one for each request). A part is two
-- batches, one after the other: @getmempoolentry ID@ of each of its ids,
-- then @getrawtransaction ID@, the bytes alone, of each that the first
-- found. For the mirror this is still one fetch: the worker sends nothing
-- else to the node until the whole answer is back
-- ("Haskoin.Store.Mirror.Run").
--
-- __The entries first.__ Bitcoin Cash Node answers @getrawtransaction@
-- for a transaction that a block has just confirmed: without @-txindex@,
-- it finds an unspent output of it in its coins and reads the whole block
-- from its disk, under its main lock (@GetTransaction@ of
-- @src\/validation.cpp@). A block announces each of its transactions on
-- @hashtx@, so the mirror fetches each of them after every block, and a
-- batch of both calls paid a read of the block for each: 17.8 s for a
-- thousand transactions of a block of 4.7 MB, against 0.013 s for this
-- fetch, which asks the bytes of none of them (release build, regtest).
-- @getmempoolentry@ looks in the mempool alone, in both nodes, and
-- answers -5 for the rest, so the bytes are asked only of what the
-- mempool has. A block that the node connects
-- between the two batches of a part still costs a read for each of its
-- transactions that the first batch found: a window of milliseconds.
-- Bitcoin Core looks in its mempool, then in @-txindex@ if it keeps one,
-- and never in a block that it is not named (@GetTransaction@ of
-- @src\/node\/transaction.cpp@).
--
-- __The bytes alone.__ The verbose answer was read for its @blockhash@
-- alone, which a node with @-txindex@ gives for a transaction of a block;
-- the entry now says that the transaction is in the mempool. One that a
-- block confirms between the two batches, on a node with @-txindex@,
-- comes back as if the fetch had reached the node a moment earlier, when
-- its entry was read (A4 of @docs\/mempool-mirror.md@). The bytes alone
-- cost Bitcoin Core 63 microseconds a call, against 111 for the verbose
-- answer, which it writes out as JSON.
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
-- Bitcoin Core refuses a verbose @getrawmempool@ together with its
-- sequence number, so the listing cannot give these times.
fetchTxs :: NodeLink -> [TxHash] -> IO [(TxHash, Maybe NodeTx)]
fetchTxs link ids = concat <$> mapConcurrently (fetchPart link) (parts ids)
  where
    parts xs = case splitAt size xs of
      ([], _) -> []
      (part, rest) -> part : parts rest
    size = (length ids + fetchConnections - 1) `div` fetchConnections

-- | How many connections to the node a fetch is split over, at once
-- ('fetchTxs'). Both nodes run the calls of one batch one after the
-- other, on one of their threads of the RPC, so a fetch on one connection
-- kept a single thread of the node busy. Measured on the release build,
-- with regtest nodes of 115,000 transactions fetched a thousand at a
-- time, per 100,000 transactions: on Bitcoin Core 32.1, 8.7 s on one
-- connection, 5.2 on two, 3.8 to 4.2 on four, 3.0 to 3.5 on eight, 4.0
-- on sixteen; on Bitcoin Cash Node 29.2, 3.1, 2.3, 1.2 to 2.1, 1.0 to 1.7
-- and 1.4. Four take most of the gain.
--
-- Eight would take a little more, but not through a relay of a Unix
-- socket made by @socat@, as the store's own node has and the nodes of the
-- tests: @socat@ listens with room for five connections that it has not
-- taken yet (its @backlog@). The client once failed at once when it found
-- no room (@connect@ answered @EAGAIN@); with warpy e96f918 it waits, but
-- eight or sixteen connections at once were still reset by the relay in
-- the tests (2026-12-07), and on a TCP bed of 100,000 transactions eight
-- refilled the pool in 13.5 s against 13.8 s with four. Four never failed,
-- and leave room for another call of the store at the same moment.
--
-- Both nodes have 16 threads of the RPC by default (@-rpcthreads@), and
-- queue up to 64 requests while all are busy (@-rpcworkqueue@), refusing
-- more with HTTP 503 (@DEFAULT_HTTP_THREADS@ and @DEFAULT_HTTP_WORKQUEUE@
-- of @src\/httpserver.h@). Only the keeper fetches, one fetch at a time,
-- so the mirror holds at most four threads, for the time of a part (tens
-- of milliseconds), and twelve serve the store's other calls, the follower
-- of the chain, @\/health@ and the publication of transactions, and
-- whatever else uses the node. A call that finds every thread busy waits
-- in the queue for a part to end, not for the fetch.
fetchConnections :: Int
fetchConnections = 4

-- | One part of a fetch: the entries of the ids, then the bytes of those
-- that the mempool has. A batch of no calls sends nothing.
fetchPart :: NodeLink -> [TxHash] -> IO [(TxHash, Maybe NodeTx)]
fetchPart link ids = do
  times <- rpcBatch link (traverse (one . getMempoolEntry) ids) >>= traverse timeOf
  let entered = [(h, t) | (h, Just t) <- zip ids times]
  bodies <- rpcBatch link (traverse (one . getRawTransaction link.config.net . fst) entered)
  found <- Map.fromList . catMaybes <$> zipWithM bodyOf entered bodies
  return [(h, Map.lookup h found) | h <- ids]
  where
    -- the time of the node's entry, if the mempool has the transaction
    timeOf = \case
      Left (RpcNodeError (-5) _) -> return Nothing
      Right entry -> return (Just entry.time)
      Left e -> unexpected "getmempoolentry" e
    -- the transaction, unless it left the mempool since its entry was read
    bodyOf (h, time) = \case
      Left (RpcNodeError (-5) _) -> return Nothing
      Right tx
        | txHash tx == h -> return (Just (h, NodeTx {tx, time}))
        | otherwise -> unexpected "getrawtransaction" (txHash tx)
      Left e -> unexpected "getrawtransaction" e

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
