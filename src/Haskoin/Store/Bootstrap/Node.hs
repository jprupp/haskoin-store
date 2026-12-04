-- |
-- Module      : Haskoin.Store.Bootstrap.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a bootstrap asks the node over its RPC: what its own coins hash to
-- after the block where the bootstrap ends (@docs\/bootstrap.md@).
--
-- Both nodes answer @gettxoutsetinfo@ for a height of the past when they
-- run with @-coinstatsindex=1@: Bitcoin Core 32.1 with the hash type
-- @muhash@, Bitcoin Cash Node 29.2.0 with @ecmh@. The answer names its
-- block, which must be the one of the bootstrap: a node on another branch
-- at that height would give the commitment of other coins.
--
-- The alternative, a hash of the node's whole set at its tip, would be the
-- hash of another height: the node keeps running during a bootstrap.
--
-- A bootstrap that reads a node's folder in place asks the node two more
-- things: the path of its log, to check the folder as the store does
-- ('nodeLogPath', "Haskoin.Store.Node.Locate"), and a flush of its files
-- to the drive once the steps have read them ('nodeFlush').
module Haskoin.Store.Bootstrap.Node
  ( nodeBestBlock,
    nodeLogPath,
    nodeFlush,
    nodeCommitmentOf,
    commitmentAnswer,
  )
where

import Control.Exception (SomeException, displayException, try)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Functor ((<&>))
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHash, BlockHeight, ChainFamily (..), Network (..), blockHashToHex, hexToBlockHash)
import Haskoin.Store.NodeRpc (nodeAnswers)
import Network.Wreq.Session (Session)

-- | The best block of the node, asked before its files are taken: the
-- chain of the bootstrap is then the node's, and a block of it whose undo
-- record is missing or damaged stops the bootstrap, where the best chain
-- of the files alone would end below that block and say nothing.
nodeBestBlock :: Session -> String -> IO (Either String BlockHash)
nodeBestBlock session url =
  try (nodeAnswers session url [("getbestblockhash", [])]) >>= \case
    Left e -> pure (Left (displayException (e :: SomeException)))
    Right [Right (A.String hex)] -> pure (maybe (Left "the node gave no block hash") Right (hexToBlockHash hex))
    Right _ -> pure (Left "the node gave no block hash")

-- | The path of the node's log, which @getrpcinfo@ gives as @logpath@: the
-- data directory of the network, where its blocks folder usually is.
-- 'Nothing' if the node gives none.
nodeLogPath :: Session -> String -> IO (Either String (Maybe FilePath))
nodeLogPath session url =
  try (nodeAnswers session url [("getrpcinfo", [])]) >>= \case
    Left e -> pure (Left (displayException (e :: SomeException)))
    Right [Right (A.Object o)] -> pure . Right $ case KeyMap.lookup "logpath" o of
      Just (A.String path) -> Just (T.unpack path)
      _ -> Nothing
    Right _ -> pure (Left "the node did not answer getrpcinfo")

-- | Makes the node write its block and undo files, its coins and its block
-- index to the drive: @gettxoutsetinfo none@, which both nodes begin with a
-- flush (@ForceFlushStateToDisk@ in @gettxoutsetinfo@ of
-- @src\/rpc\/blockchain.cpp@ of Bitcoin Core, before anything else;
-- @FlushStateToDisk@ there in Bitcoin Cash Node, before the statistics,
-- whether its index of coin statistics answers or not). The hash type
-- @none@ asks for no hash. Bitcoin Cash Node refuses the call before its
-- flush while that index is behind the tip, so a refusal is followed by
-- the same call without the index (@use_index@ false), which flushes too
-- and counts the coins itself. Nothing of the answer is read: the flush is
-- what is asked, whatever the bootstrap compares of the coins.
nodeFlush :: Session -> String -> IO (Either String ())
nodeFlush session url =
  call [A.String "none"] >>= \case
    Right (Right _) -> pure (Right ())
    Right (Left _) ->
      call [A.String "none", A.Null, A.Bool False] <&> \case
        Right (Right _) -> Right ()
        Right (Left e) -> Left ("the node refused gettxoutsetinfo: " <> show (A.encode e))
        Left e -> Left e
    Left e -> pure (Left e)
  where
    call params =
      try (nodeAnswers session url [("gettxoutsetinfo", params)]) <&> \case
        Left e -> Left (displayException (e :: SomeException))
        Right [answer] -> Right answer
        Right _ -> Left "the node gave no single answer to gettxoutsetinfo"

-- | Asks the node at this address of its RPC for the commitment to its
-- coins after the block of a height, and gives it as hex, or why there is
-- none: the node does not answer, has no index of coin statistics, or has
-- another block at that height.
nodeCommitmentOf :: Network -> Session -> String -> BlockHeight -> BlockHash -> IO (Either String Text)
nodeCommitmentOf net session url height hash =
  try (nodeAnswers session url [("gettxoutsetinfo", [A.String kind, A.toJSON height])]) >>= \case
    Left e -> pure (Left (displayException (e :: SomeException)))
    Right [answer] -> pure (commitmentAnswer kind hash answer)
    Right _ -> pure (Left "the node gave no single answer")
  where
    kind = case net.chain of
      Bitcoin -> "muhash"
      BitcoinCash -> "ecmh"

-- | The commitment of an answer of @gettxoutsetinfo@ for a hash type and
-- the block expected, or why the answer gives none. Pure, so that it is
-- tested on answers written by hand.
commitmentAnswer :: Text -> BlockHash -> Either A.Value A.Value -> Either String Text
commitmentAnswer kind hash = \case
  Left e -> Left ("the node refused gettxoutsetinfo: " <> show (A.encode e))
  Right (A.Object o) -> case (KeyMap.lookup "bestblock" o, KeyMap.lookup (keyOf kind) o) of
    (Just (A.String block), Just (A.String commitment))
      | block == blockHashToHex hash -> Right (T.toLower commitment)
      | otherwise -> Left ("the node has block " <> T.unpack block <> " at that height, not " <> show hash)
    _ -> Left ("the answer of the node has no bestblock or no " <> T.unpack kind)
  Right _ -> Left "the answer of the node is no object"
  where
    keyOf = Key.fromText
