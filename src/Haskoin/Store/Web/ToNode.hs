-- |
-- Module      : Haskoin.Store.Web.ToNode
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the web server says to the node: a transaction posted to the
-- store, given to the node ('sendNode'). Apart from the handlers, which
-- are given the send alone ('Haskoin.Store.Web.State.toNode'): a handler
-- that could call the node could read its chain, which is ahead of the
-- fleet tip, and no module of the handlers imports this one or the RPC
-- ("Haskoin.Store.Web.Pinned").
module Haskoin.Store.Web.ToNode
  ( sendNode,
    nodeSaid,
  )
where

import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Bitcoind.Rpc (RpcConfig, RpcError (..), call, sendRawTransaction)
import Haskoin.Store.Log (Logger, logWarn, withSource)
import Haskoin.Store.Node.Rpc (describeCallFailure, rpcServerTimeout)
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Transaction (Tx)
import System.Timeout (timeout)

-- | Give a transaction to a full node over its JSON-RPC interface
-- (@sendrawtransaction@).
--
-- The node runs every script, holds the transaction to its own rules and
-- its own mempool, and says why it refuses. A transaction that the node
-- takes comes back to the store as any other, in the mirror of the node's
-- mempool. A node that does not answer, or answers what cannot be read,
-- is 'Haskoin.Store.Web.Publish.Unavailable'. A transaction that the node
-- has already in its mempool was sent; one that it has in its chain
-- (\"already in block chain\", \"outputs already in utxo set\") is
-- confirmed ('Haskoin.Store.Web.Publish.InChain'), whether or not the
-- fleet tip has reached its block ('nodeSaid').
--
-- The call is given the time that the node gives a request of its own
-- ('Haskoin.Store.Node.Rpc.rpcServerTimeout'). A node that is starting
-- (@RPC_IN_WARMUP@) has refused nothing: it is
-- 'Haskoin.Store.Web.Publish.Unavailable' too.
-- A refusal of the call itself, such as a 403 of a node whose
-- @-rpcwhitelist@ leaves out @sendrawtransaction@, is logged with what to
-- do ('Haskoin.Store.Node.Rpc.describeCallFailure').
sendNode :: Logger -> RpcConfig -> Tx -> IO Publish.Direct
sendNode logger rpc tx =
  timeout rpcServerTimeout (call rpc (sendRawTransaction tx)) >>= \case
    Nothing ->
      unheard ("no answer to sendrawtransaction within " <> cs (show (rpcServerTimeout `div` 1000000)) <> " s")
    Just (Right _) -> return Publish.Sent
    Just (Left (RpcNodeError _ why)) -> return (nodeSaid why)
    Just (Left e) -> unheard (describeCallFailure ["sendrawtransaction"] e)
  where
    unheard why = do
      logWarn
        (withSource "Publish" logger)
        ("The node did not answer for a transaction posted to the store: " <> why)
      return Publish.Unavailable

-- | What the error of the node to @sendrawtransaction@ says, in its words:
-- a transaction that it has already, in its mempool (\"txn-already-known\",
-- \"txn-already-in-mempool\") was sent; one that it has in its chain
-- (\"Transaction already in block chain\" of Bitcoin Cash Node,
-- \"Transaction outputs already in utxo set\" of Bitcoin Core) is
-- confirmed; anything else is a refusal.
nodeSaid :: Text -> Publish.Direct
nodeSaid why
  | not ("already" `T.isInfixOf` w) = Publish.Declined why
  | any (`T.isInfixOf` w) ["chain", "utxo"] = Publish.InChain
  | otherwise = Publish.Sent
  where
    w = T.toLower why
