{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Web.Publish
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Publishing a transaction that a client posted: @POST \/transactions@.
--
-- The store gives every transaction to the node that it follows
-- (@sendrawtransaction@ over its RPC), and answers what the node said. The
-- node is the judge of its mempool: it runs every script, holds the
-- transaction to its own rules of relay, says why it refuses, and relays
-- what it takes to its peers. The mempool of the fleet mirrors the node's
-- ("Haskoin.Store.Mirror.Run"), so a transaction that the node took comes
-- back into the pool as any other, once the node announces it over ZeroMQ.
--
-- Only a transaction that the store has in a block is answered without
-- asking ('InBlock'): the node would refuse it as one it already has, and
-- the client wants to hear that it is confirmed. One that the node has in
-- a block that the fleet tip has not reached yet is answered the same:
-- the node says so ('InChain'), and the client hears that it is
-- confirmed, not that it was refused.
--
-- The node is asked once in a request, however many times the request is
-- answered, through its t'Haskoin.Store.Web.Pinned.Once': a request
-- whose read found the fleet tip moved is answered again, and the
-- transaction does not go to the node twice.
--
-- = Why it is this way
--
-- * __The node judges.__ The store checks nothing of a transaction itself:
--   a check of its own could only disagree with the node, and the node's
--   answer is the one that counts. Its refusal reaches the client in the
--   node's words.
--
-- * __No waiting for the echo.__ The request does not wait for the
--   transaction to come back into the pool of the fleet: the node took it,
--   and the client finds it there as it finds any transaction.
--
-- * __A node that does not answer__ is 'NodeDown': the store has nowhere
--   else to send a transaction, since it is no peer of any node.
module Haskoin.Store.Web.Publish
  ( Publishing (..),
    Answer (..),
    Direct (..),
    Held (..),
    publish,
  )
where

import Data.Text (Text)
import Haskoin (Tx, TxHash, txHash, txHashToHex)
import Haskoin.Store.Log (LogLevel (..))

-- | Whether the store has a transaction, and where.
data Held
  = -- | the store does not have it
    Absent
  | -- | in its mempool: it goes to the node again, which may have
    -- forgotten it
    Pending
  | -- | in a block: there is nothing to send
    Confirmed
  deriving (Eq, Show)

-- | What came of giving a transaction to the node over its RPC.
data Direct
  = -- | the node took it into its mempool, or had it
    Sent
  | -- | the node has it in a block: it is confirmed, whether or not the
    -- fleet tip has reached that block
    InChain
  | -- | the node refused it, with this reason
    Declined !Text
  | -- | the node did not answer, or answered what cannot be read
    Unavailable
  deriving (Eq, Show)

-- | The answer to a request to publish.
data Answer
  = -- | the store has it in a block, and nothing was sent, or the node
    -- has it in a block
    InBlock
  | -- | the node took it
    ToNode
  | -- | the node refused it, and said why
    Refused !Text
  | -- | not sent: the node did not answer
    NodeDown
  deriving (Eq, Show)

-- | What publishing needs: functions, so that the rules can be tested
-- without a node.
data Publishing = Publishing
  { -- | give the transaction to the node over its RPC
    direct :: !(Tx -> IO Direct),
    -- | whether the store has the transaction, and where, from the
    -- queries of the request
    holds :: !(TxHash -> IO Held),
    note :: !(LogLevel -> Text -> IO ())
  }

-- | Publish a transaction, and say what came of it. See the module header.
publish :: Publishing -> Tx -> IO Answer
publish p tx =
  p.holds txid >>= \case
    Confirmed -> return InBlock
    _ ->
      p.direct tx >>= \case
        Sent -> do
          p.note LevelDebug ("The node took " <> name)
          return ToNode
        InChain -> do
          p.note LevelDebug ("The node has " <> name <> " in a block")
          return InBlock
        Declined why -> do
          p.note LevelInfo ("The node refused " <> name <> ": " <> why)
          return (Refused why)
        Unavailable -> do
          p.note LevelWarn ("The node did not answer for " <> name)
          return NodeDown
  where
    txid = txHash tx
    name = txHashToHex txid
