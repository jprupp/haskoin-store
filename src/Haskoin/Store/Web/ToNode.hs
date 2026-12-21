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
import Haskoin.Network.Constants (KnownNetwork)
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
-- has already in its mempool was sent; one that it has in its chain is
-- confirmed ('Haskoin.Store.Web.Publish.InChain'), whether or not the
-- fleet tip has reached its block. An error of the node that is not about
-- the transaction, such as that of a Bitcoin Cash Node past its expiry
-- date, is 'Haskoin.Store.Web.Publish.Unavailable' too: the node refused
-- nothing ('nodeSaid', which reads the code of the error).
--
-- The call is given the time that the node gives a request of its own
-- ('Haskoin.Store.Node.Rpc.rpcServerTimeout'). A node that is starting
-- (@RPC_IN_WARMUP@) has refused nothing: it is
-- 'Haskoin.Store.Web.Publish.Unavailable' too.
-- A refusal of the call itself, such as a 403 of a node whose
-- @-rpcwhitelist@ leaves out @sendrawtransaction@, is logged with what to
-- do ('Haskoin.Store.Node.Rpc.describeCallFailure').
sendNode :: (KnownNetwork n) => Logger -> RpcConfig -> Tx n -> IO Publish.Direct
sendNode logger rpc tx =
  timeout rpcServerTimeout (call rpc (sendRawTransaction tx)) >>= \case
    Nothing ->
      unheard ("no answer to sendrawtransaction within " <> cs (show (rpcServerTimeout `div` 1000000)) <> " s")
    Just (Right _) -> return Publish.Sent
    Just (Left (RpcNodeError code why)) -> case nodeSaid code why of
      Publish.Unavailable ->
        unheard
          ( "sendrawtransaction failed with error "
              <> cs (show code)
              <> ", which is not about the transaction: "
              <> why
          )
      said -> return said
    Just (Left e) -> unheard (describeCallFailure ["sendrawtransaction"] e)
  where
    unheard why = do
      logWarn
        (withSource "Publish" logger)
        ("The node did not answer for a transaction posted to the store: " <> why)
      return Publish.Unavailable

-- | What the error of the node to @sendrawtransaction@ says, by its code,
-- which is the same in Bitcoin Core and Bitcoin Cash Node:
--
-- * -27 (@RPC_TRANSACTION_ALREADY_IN_CHAIN@, \"Transaction already in
--   block chain\" of Bitcoin Cash Node, \"Transaction outputs already in
--   utxo set\" of Bitcoin Core): it is confirmed.
-- * -26 (@RPC_TRANSACTION_REJECTED@): the node's rules refused it, and the
--   first word of the message is the reason. Two reasons are no refusal:
--   @txn-already-in-mempool@, which is a transaction that was sent, and
--   @txn-already-known@, which is one whose outputs the node's chain has,
--   so it is confirmed.
-- * -25 (@RPC_TRANSACTION_ERROR@, as inputs that are missing or spent, or
--   a fee above the node's limit) and -22 (@RPC_DESERIALIZATION_ERROR@):
--   a refusal.
-- * any other code is not about the transaction, as -100 of a Bitcoin
--   Cash Node past its expiry date, -9 of a node without peer-to-peer
--   networking or -32603 of an error inside the node: the node refused
--   nothing, and the client is not told that it did.
--
-- The words of the message are not searched: an error of a node to come
-- that has the word \"already\" in it is not a success.
nodeSaid :: Int -> Text -> Publish.Direct
nodeSaid code why = case code of
  -27 -> Publish.InChain
  -26 -> case T.words why of
    "txn-already-in-mempool" : _ -> Publish.Sent
    "txn-already-known" : _ -> Publish.InChain
    _ -> Publish.Declined why
  -25 -> Publish.Declined why
  -22 -> Publish.Declined why
  _ -> Publish.Unavailable
