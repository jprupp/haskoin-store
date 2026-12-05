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
-- Both nodes answer @gettxoutsetinfo@ for a height of the past when they
-- run with @-coinstatsindex=1@, with the hash type @none@: the count of
-- the unspent outputs (@txouts@) and their amount (@total_amount@). The
-- answer names its block, which must be the one of the bootstrap: a node
-- on another branch at that height would count other coins.
--
-- The alternative, the coins of the node's whole set at its tip, would be
-- those of another height: the node keeps running during a bootstrap. A
-- hash of the coins (@muhash@, @ecmh@) would say more than a count and an
-- amount, and the store would need the code of both hashes to make its
-- own; it compares what any node gives without that code.
--
-- A bootstrap that reads a node's folder in place asks the node two more
-- things: the path of its log, to check the folder as the store does
-- ('nodeLogPath', "Haskoin.Store.Node.Locate"), and a flush of its files
-- to the drive once the steps have read them ('nodeFlush').
--
-- Each is a typed method of the client of haskoin-core
-- ("Haskoin.Bitcoind.Rpc"), or of "Haskoin.Store.Node.Rpc" where
-- haskoin-core lacks it, and is listed in
-- 'Haskoin.Store.Node.Rpc.bootstrapMethods'. A call waits as long as the
-- node takes: a count of the coins without the node's index takes
-- minutes on the main network, and the bootstrap has nothing else to do
-- meanwhile.
module Haskoin.Store.Bootstrap.Node
  ( nodeBestBlock,
    nodeLogPath,
    nodeFlush,
    nodeCoinsOf,
    coinsAnswer,
  )
where

import Data.Text qualified as T
import Haskoin (BlockHash, BlockHeight, blockHashToHex)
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
import Haskoin.Store.Node.Rpc (describeCallFailure, getTxOutSetInfoAt, getTxOutSetInfoUnindexed)

-- | The best block of the node, asked before its files are taken: the
-- chain of the bootstrap is then the node's, and a block of it whose undo
-- record is missing or damaged stops the bootstrap, where the best chain
-- of the files alone would end below that block and say nothing.
nodeBestBlock :: RpcConfig -> IO (Either String BlockHash)
nodeBestBlock rpc = either (Left . described "getbestblockhash") Right <$> call rpc getBestBlockHash

-- | The path of the node's log, which @getrpcinfo@ gives as @logpath@: the
-- data directory of the network, where its blocks folder usually is.
nodeLogPath :: RpcConfig -> IO (Either String (Maybe FilePath))
nodeLogPath rpc = either (Left . described "getrpcinfo") (Right . Just . T.unpack . (.logPath)) <$> call rpc getRpcInfo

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

-- | Asks the node of this RPC for the count of its coins after the block
-- of a height and their amount in satoshis, or why there are none: the
-- node does not answer, has no index of coin statistics, or has another
-- block at that height.
nodeCoinsOf :: RpcConfig -> BlockHeight -> BlockHash -> IO (Either String (Int, Integer))
nodeCoinsOf rpc height hash = coinsAnswer hash <$> call rpc (getTxOutSetInfoAt height)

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
            ["the node has block", T.unpack (blockHashToHex info.bestBlock), "at that height, not", show hash]
    | info.outputs > fromIntegral (maxBound :: Int) -> Left "the node counts more coins than this machine can"
    | otherwise -> Right (fromIntegral info.outputs, toInteger info.totalAmount)

-- | A failure of a call of a method, in one sentence that names it, as
-- the link says it ('Haskoin.Store.Node.Rpc.describeCallFailure').
described :: T.Text -> RpcError -> String
described name = T.unpack . describeCallFailure [name]
