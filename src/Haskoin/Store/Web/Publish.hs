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
-- * __The node judges.__ The store checks nothing of a transaction itself,
--   unless the request asks: a check of its own could only disagree with
--   the node, and the node's answer is the one that counts. Its refusal
--   reaches the client in the node's words.
--
-- * __Unless the request asks for protection__ (@protect=true@): then a
--   transaction that the store does not have is held to the rules of
--   "Haskoin.Store.Web.Exposure" before it goes to the node ('judge'), and
--   one that would make or leave a coin on an address whose key is shown
--   is not sent ('Exposed'). One that the store has in a block or in its
--   pool is public already, and is not checked: refusing it protects
--   nothing. The verdict is taken inside the t'Haskoin.Store.Web.Pinned.Once'
--   of the request, with the send ('decide'): a request answered again
--   repeats its first verdict, a refusal as much as a send, and never
--   refuses what it sent. The reads of the rules come before, outside it,
--   so that a moved tip makes the request answered again instead of
--   leaving its t'Haskoin.Store.Web.Pinned.Once' begun.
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
    Checked (..),
    Decision (..),
    Direct (..),
    Held (..),
    Verdict (..),
    publish,
  )
where

import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (Net, Tx, TxHash, txHash, txHashToHex)
import Haskoin.Store.Log (LogLevel (..))
import Haskoin.Store.Web.Exposure (Exposure)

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

-- | Whether the rules of "Haskoin.Store.Web.Exposure" ran on a transaction
-- that was sent: the answer says so (@\"checked\": true@).
data Checked
  = -- | they did not: no protection was asked, or the store had the
    -- transaction already
    Unchecked
  | -- | they ran, and the transaction kept to every one
    Checked
  deriving (Eq, Show)

-- | The answer to a request to publish.
data Answer (n :: Net)
  = -- | the store has it in a block, and nothing was sent, or the node
    -- has it in a block
    InBlock !Checked
  | -- | the node took it
    ToNode !Checked
  | -- | the node refused it, and said why
    Refused !Text
  | -- | not sent: the node did not answer
    NodeDown
  | -- | not sent: it breaks a rule of "Haskoin.Store.Web.Exposure"
    Exposed !(Exposure n)
  deriving (Eq, Show)

-- | What the rules said of a transaction ('judge').
data Verdict (n :: Net)
  = -- | they were not asked for, or were taken already in the request
    Unjudged
  | -- | they ran, and the transaction keeps to every one
    Passed
  | -- | they ran, and it breaks this one
    Exposes !(Exposure n)
  deriving (Eq, Show)

-- | What a request decided, once ('decide'): to send the transaction, and
-- what the node said, or to keep it back.
data Decision (n :: Net)
  = -- | given to the node, after the rules or without them
    Given !Checked !Direct
  | -- | not sent: it breaks a rule
    Withheld !(Exposure n)
  deriving (Eq, Show)

-- | What publishing needs: functions, so that the rules can be tested
-- without a node.
data Publishing (n :: Net) = Publishing
  { -- | give the transaction to the node over its RPC
    direct :: !(Tx n -> IO Direct),
    -- | whether the store has the transaction, and where, from the
    -- queries of the request
    holds :: !(TxHash -> IO Held),
    -- | the rules of "Haskoin.Store.Web.Exposure", with their reads, for a
    -- transaction that the store does not have: 'Unjudged' without
    -- protection, doing no reads
    judge :: !(Tx n -> IO (Verdict n)),
    -- | take the decision once in the request, however many times it is
    -- answered: the t'Haskoin.Store.Web.Pinned.Once' of the request
    decide :: !(IO (Decision n) -> IO (Decision n)),
    -- | whether the request has decided already, so that an answer given
    -- again reads nothing for the rules
    decided :: !(IO Bool),
    note :: !(LogLevel -> Text -> IO ())
  }

-- | Publish a transaction, and say what came of it. See the module header.
--
-- In this order: where the store has it ('holds'); for one that it does
-- not have, the rules ('judge'), unless the request has decided already
-- ('decided'); then, once in the request ('decide'), the verdict and the
-- send.
publish :: Publishing n -> Tx n -> IO (Answer n)
publish p tx =
  p.holds txid >>= \case
    Confirmed -> return (InBlock Unchecked)
    Pending -> p.decide (Given Unchecked <$> p.direct tx) >>= answer
    Absent -> do
      v <- p.decided >>= \ended -> if ended then return Unjudged else p.judge tx
      answer =<< p.decide (decision v)
  where
    txid = txHash tx
    name = txHashToHex txid
    decision = \case
      Unjudged -> Given Unchecked <$> p.direct tx
      Passed -> Given Checked <$> p.direct tx
      Exposes e -> return (Withheld e)
    answer = \case
      Given c Sent -> do
        p.note LevelDebug ("The node took " <> name)
        return (ToNode c)
      Given c InChain -> do
        p.note LevelDebug ("The node has " <> name <> " in a block")
        return (InBlock c)
      Given _ (Declined why) -> do
        p.note LevelInfo ("The node refused " <> name <> ": " <> why)
        return (Refused why)
      Given _ Unavailable -> do
        p.note LevelWarn ("The node did not answer for " <> name)
        return NodeDown
      Withheld e -> do
        p.note LevelInfo ("Not sent, by the rules of protection: " <> name <> ": " <> T.pack (show e))
        return (Exposed e)
