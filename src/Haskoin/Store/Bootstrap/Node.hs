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
module Haskoin.Store.Bootstrap.Node
  ( nodeBestBlock,
    nodeCommitmentOf,
    commitmentAnswer,
  )
where

import Control.Exception (SomeException, displayException, try)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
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
