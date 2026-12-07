-- |
-- Module      : Haskoin.Store.Bootstrap.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a bootstrap asks the node over its RPC: how many coins it has, and
-- their amount, after the block where the bootstrap ends
-- (@docs\/bootstrap.md@).
--
-- Both nodes answer @gettxoutsetinfo@ for a block of the past when they
-- run with @-coinstatsindex=1@, with the hash type @none@: the count of
-- the unspent outputs (@txouts@) and their amount (@total_amount@). The
-- block is named by its hash: by its height, a node that left the block
-- while the bootstrap ran, an hour on Bitcoin, would count the coins of
-- another branch, and the bootstrap would fail at its end. The answer
-- names its block, which must be the one of the bootstrap.
--
-- The alternative, the coins of the node's whole set at its tip, would be
-- those of another height: the node keeps running during a bootstrap. A
-- hash of the coins (@muhash@, @ecmh@) would say more than a count and an
-- amount, and the store would need the code of both hashes to make its
-- own; it compares what any node gives without that code.
--
-- A bootstrap that reads a node's folder in place also asks the node for
-- a flush of its files to the drive once the steps have read them
-- ('nodeFlush').
--
-- Before it starts, a bootstrap finds the node's folder as the store does
-- when it follows ('nodeFolder', "Haskoin.Store.Node.Locate").
--
-- Each is a typed method of the client of haskoin-core
-- ("Haskoin.Bitcoind.Rpc"), or of "Haskoin.Store.Node.Rpc" where
-- haskoin-core lacks it. A call waits as long as the
-- node takes: a count of the coins without the node's index takes
-- minutes on the main network, and the bootstrap has nothing else to do
-- meanwhile.
module Haskoin.Store.Bootstrap.Node
  ( nodeFolder,
    nodeFlush,
    nodeCoinsOf,
    coinsAnswer,
  )
where

import Data.Text qualified as T
import Haskoin (BlockHash, Network, blockHashToHex)
import Haskoin.Bitcoind.Rpc
  ( CoinSetHash (..),
    CoinSetInfo (..),
    RpcConfig,
    RpcError,
    RpcInfo (..),
    call,
    getBestBlockHash,
    getRpcInfo,
    getTxOutSetInfo,
  )
import Haskoin.Store.Node.Locate (Ask (..), Decision (..), SharedFolder (..), describeDecision, locateFiles)
import System.Directory (canonicalizePath)
import Haskoin.Store.Node.Rpc (describeCallFailure, getTxOutSetInfoAt, getTxOutSetInfoUnindexed)

-- | The blocks folder and the block index of the node of this RPC, as the
-- store finds them to follow it ("Haskoin.Store.Node.Locate"): the folder
-- given, or the one beside the log that @getrpcinfo@ names. 'Left' with
-- what to do when the node does not answer or the folder is not one that
-- the store can read.
nodeFolder :: Network -> RpcConfig -> Maybe FilePath -> IO (Either String SharedFolder)
nodeFolder net rpc blocksFolder =
  call rpc getBestBlockHash >>= \case
    Left e -> pure (Left (described "getbestblockhash" e))
    Right best ->
      call rpc getRpcInfo >>= \case
        Left e -> pure (Left (described "getrpcinfo" e))
        Right info ->
          locateFiles Ask {network = net, logPath = Just (T.unpack info.logPath), blocksFolder} best >>= \case
            Share shared -> do
              blocks <- canonicalizePath shared.blocks
              index <- canonicalizePath shared.index
              pure (Right SharedFolder {blocks, index})
            decision -> pure (Left (describeDecision decision))

-- | Makes the node write its block and undo files, its coins and its block
-- index to the drive: @gettxoutsetinfo none@, which both nodes begin with a
-- flush (@ForceFlushStateToDisk@ in @gettxoutsetinfo@ of
-- @src\/rpc\/blockchain.cpp@ of Bitcoin Core, before anything else;
-- @FlushStateToDisk@ there in Bitcoin Cash Node, before the statistics,
-- whether its index of coin statistics answers or not). The hash type
-- @none@ asks for no hash. Bitcoin Cash Node refuses the call before its
-- flush while that index is behind the tip, so a refusal is followed by
-- the same call without the index (@use_index@ false,
-- 'Haskoin.Store.Node.Rpc.getTxOutSetInfoUnindexed'), which flushes too
-- and counts the coins itself. Nothing of the answer is used: the flush is
-- what is asked, whatever the bootstrap compares of the coins.
nodeFlush :: RpcConfig -> IO (Either String ())
nodeFlush rpc =
  call rpc (getTxOutSetInfo NoCoinSetHash) >>= \case
    Right _ -> pure (Right ())
    Left _ ->
      call rpc getTxOutSetInfoUnindexed >>= \case
        Right _ -> pure (Right ())
        Left e -> pure (Left (described "gettxoutsetinfo" e))

-- | Asks the node of this RPC for the count of its coins after a block and
-- their amount in satoshis, or why there are none: the node does not
-- answer, has no index of coin statistics, or does not know the block.
nodeCoinsOf :: RpcConfig -> BlockHash -> IO (Either String (Int, Integer))
nodeCoinsOf rpc hash = coinsAnswer hash <$> call rpc (getTxOutSetInfoAt hash)

-- | The count of the coins and their amount in satoshis of an answer of
-- @gettxoutsetinfo@ for the block expected, or why the answer gives none.
-- The amount is read by haskoin-core exactly: an amount with more than
-- eight places is an answer that cannot be read. Pure, so that it is
-- tested on answers written by hand.
coinsAnswer :: BlockHash -> Either RpcError CoinSetInfo -> Either String (Int, Integer)
coinsAnswer hash = \case
  Left e -> Left (described "gettxoutsetinfo" e)
  Right info
    | info.bestBlock /= hash ->
        Left $
          unwords
            [ "the node counted the coins after block",
              T.unpack (blockHashToHex info.bestBlock) <> ",",
              "not",
              show hash
            ]
    | info.outputs > fromIntegral (maxBound :: Int) -> Left "the node counts more coins than this machine can"
    | otherwise -> Right (fromIntegral info.outputs, toInteger info.totalAmount)

-- | A failure of a call of a method, in one sentence that names it, as
-- the link says it ('Haskoin.Store.Node.Rpc.describeCallFailure').
described :: T.Text -> RpcError -> String
described name = T.unpack . describeCallFailure [name]
