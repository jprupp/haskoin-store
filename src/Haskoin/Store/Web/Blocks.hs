{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of blocks ("Haskoin.Store.Api.Blocks"): a
-- block by hash, height or time, the best and latest blocks, and raw blocks,
-- which are read from the node's block files where the store recorded them.
--
module Haskoin.Store.Web.Blocks
  ( handleBlock,
    getBlocks,
    handleBlocks,
    handleBlockRaw,
    handleBlockBest,
    handleBlockBestRaw,
    handleBlockLatest,
    handleBlockHeight,
    handleBlockHeights,
    handleBlockHeightRaw,
    handleBlockTime,
    handleBlockMTP,
    handleBlockTimeRaw,
    handleBlockMTPRaw,
  )
where


import Control.Monad ((<=<))
import Data.List (nub)
import Data.Maybe (catMaybes)
import Haskoin.Block qualified as H
import Haskoin.Store.Common hiding
  ( blockAtOrAfter,
    blockAtOrAfterMTP,
    blockAtOrBefore,
    getActiveBlock,
    getActiveTxData,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Common qualified as C
import Haskoin.Store.Data
import Haskoin.Store.Manager
import Haskoin.Store.Web.Pieces (Piece)
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server

import Haskoin.Store.Web.State

-- | Handler for @GET \/block\/:block@: a block by hash.
handleBlock ::
  WebState ->
  GetBlock ->
  IO BlockData
handleBlock st (GetBlock h (NoTx noTx)) = withMetrics st (.block) $ do
  st.query.getBlock h >>= \case
    Nothing ->
      raise st ThingNotFound
    Just b -> do
      return $ pruneTx noTx b

-- | Blocks by hash, without duplicates, leaving out unknown ones.
getBlocks ::
  WebState ->
  [H.BlockHash] ->
  Bool ->
  IO [BlockData]
getBlocks st hs notx =
  (pruneTx notx <$>) . catMaybes <$> mapM (st.query.getBlock) (nub hs)

-- | Handler for @GET \/blocks?blocks=…@: several blocks by hash.
handleBlocks ::
  WebState ->
  GetBlocks ->
  IO [BlockData]
handleBlocks st (GetBlocks hs (NoTx notx)) =
  withMetrics st (.block) $ do
    checkNamed st "blocks" (length hs)
    getBlocks st hs notx

-- | Keep only the coinbase in the list of transactions of a block, if the flag is 'True'.
pruneTx :: Bool -> BlockData -> BlockData
pruneTx False b = b
pruneTx True BlockData {..} = BlockData {txs = take 1 txs, ..}

-- | Handler for @GET \/block\/:block\/raw@: a block by hash, serialized as in the peer-to-peer protocol.
handleBlockRaw :: WebState -> GetBlockRaw -> IO [Piece]
handleBlockRaw st (GetBlockRaw h) = rawResult <$> getRawBlock st h

-- | The pieces of a block by hash, serialized, in hexadecimal. Responds
-- with an error if not found.
getRawBlock :: WebState -> H.BlockHash -> IO [Piece]
getRawBlock st h =
  st.query.getBlock h >>= maybe (raise st ThingNotFound) (rawBlock st.query)

-- | Handler for @GET \/block\/best@: the best block.
handleBlockBest ::
  WebState ->
  GetBlockBest ->
  IO BlockData
handleBlockBest st (GetBlockBest (NoTx notx)) =
  withMetrics st (.block) $
    (bestBlock st.query) >>= maybe (raise st ThingNotFound) (return . pruneTx notx)

-- | Handler for @GET \/block\/best\/raw@: the best block, serialized.
handleBlockBestRaw :: WebState -> GetBlockBestRaw -> IO [Piece]
handleBlockBestRaw st _ =
  st.query.getBestBlock >>= \case
    Nothing -> raise st ThingNotFound
    Just h -> rawResult <$> getRawBlock st h

-- | Handler for @GET \/block\/latest@: the best block and its ancestors, up to 100 blocks.
handleBlockLatest ::
  WebState ->
  GetBlockLatest ->
  IO [BlockData]
handleBlockLatest st (GetBlockLatest (NoTx noTx)) =
  withMetrics st (.block) $
    st.query.getBestBlock >>= maybe (raise st ThingNotFound) (go [] <=< st.query.getBlock)
  where
    go acc Nothing = return $ reverse acc
    go acc (Just b)
      | b.height <= 0 = return $ reverse acc
      | length acc == 99 = return . reverse $ pruneTx noTx b : acc
      | otherwise = go (pruneTx noTx b : acc) =<< st.query.getBlock b.header.prev

-- | Handler for @GET \/block\/height\/:height@: the blocks at a height.
handleBlockHeight ::
  WebState ->
  GetBlockHeight ->
  IO [BlockData]
handleBlockHeight st (GetBlockHeight h (NoTx notx)) =
  withMetrics st (.block) $
    st.query.getBlocksAtHeight (fromIntegral h)
      >>= (\hs -> getBlocks st hs notx)

-- | Handler for @GET \/block\/heights?heights=…@: the blocks at several heights.
handleBlockHeights ::
  WebState ->
  GetBlockHeights ->
  IO [BlockData]
handleBlockHeights st (GetBlockHeights (HeightsParam heights) (NoTx notx)) =
  withMetrics st (.block) $ do
    checkNamed st "heights" (length heights)
    mapM (st.query.getBlocksAtHeight . fromIntegral) heights
      >>= (\hs -> getBlocks st hs notx) . concat

-- | Handler for @GET \/block\/height\/:height\/raw@: the blocks at a height, serialized.
handleBlockHeightRaw :: WebState -> GetBlockHeightRaw -> IO [Piece]
handleBlockHeightRaw st (GetBlockHeightRaw h) =
  fmap rawResultList $
    mapM (getRawBlock st) =<< st.query.getBlocksAtHeight (fromIntegral h)

-- | Handler for @GET \/block\/time\/:time@: the last block with a timestamp at or before a time.
handleBlockTime ::
  WebState ->
  GetBlockTime ->
  IO BlockData
handleBlockTime st (GetBlockTime (TimeParam t) (NoTx notx)) =
  withMetrics st (.block) $ do
    C.blockAtOrBefore st.query st.config.store.chainView t >>= \case
      Nothing -> raise st ThingNotFound
      Just b -> return $ pruneTx notx b

-- | Handler for @GET \/block\/mtp\/:time@: the first block with a median time past at or after a time.
handleBlockMTP ::
  WebState ->
  GetBlockMTP ->
  IO BlockData
handleBlockMTP st (GetBlockMTP (TimeParam t) (NoTx notx)) =
  withMetrics st (.block) $ do
    C.blockAtOrAfterMTP st.query st.config.store.chainView t >>= \case
      Nothing -> raise st ThingNotFound
      Just b -> return $ pruneTx notx b

-- | Handler for @GET \/block\/time\/:time\/raw@: the last block with a timestamp at or before a time, serialized.
handleBlockTimeRaw :: WebState -> GetBlockTimeRaw -> IO [Piece]
handleBlockTimeRaw st (GetBlockTimeRaw (TimeParam t)) =
  C.blockAtOrBefore st.query st.config.store.chainView t >>= \case
    Nothing -> raise st ThingNotFound
    Just b -> rawResult <$> rawBlock st.query b

-- | Handler for @GET \/block\/mtp\/:time\/raw@: the first block with a median time
-- past at or after a time, serialized.
handleBlockMTPRaw :: WebState -> GetBlockMTPRaw -> IO [Piece]
handleBlockMTPRaw st (GetBlockMTPRaw (TimeParam t)) =
  C.blockAtOrAfterMTP st.query st.config.store.chainView t >>= \case
    Nothing -> raise st ThingNotFound
    Just b -> rawResult <$> rawBlock st.query b
