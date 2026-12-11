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
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.List (nub)
import Data.Maybe (catMaybes)
import Haskoin.Block (Block)
import Haskoin.Block qualified as H
import Haskoin.Store.ChainView (ChainView (..))
import Haskoin.Store.Common hiding
  ( blockAtOrAfter,
    blockAtOrAfterMTP,
    blockAtOrBefore,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Common qualified as C
import Haskoin.Store.Data
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Warpy (Stream, stream, streamEncoded)

-- | Handler for @GET \/block\/:block@: a block by hash.
handleBlock ::
  WebState ->
  Pinned ->
  GetBlock ->
  IO BlockData
handleBlock st p (GetBlock h (NoTx noTx)) = withMetrics st (.block) $ do
  p.query.getBlock h >>= \case
    Nothing ->
      raise st ThingNotFound
    Just b -> do
      return $ pruneTx noTx b

-- | Blocks by hash, without duplicates, leaving out unknown ones.
getBlocks ::
  Pinned ->
  [H.BlockHash] ->
  Bool ->
  IO [BlockData]
getBlocks p hs notx =
  (pruneTx notx <$>) . catMaybes <$> mapM (p.query.getBlock) (nub hs)

-- | Handler for @GET \/blocks?blocks=…@: several blocks by hash.
handleBlocks ::
  WebState ->
  Pinned ->
  GetBlocks ->
  IO [BlockData]
handleBlocks st p (GetBlocks hs (NoTx notx)) =
  withMetrics st (.block) $ do
    checkNamed st "blocks" (length hs)
    getBlocks p hs notx

-- | Keep only the coinbase in the list of transactions of a block, if the flag is 'True'.
pruneTx :: Bool -> BlockData -> BlockData
pruneTx False b = b
pruneTx True BlockData {..} = BlockData {txs = take 1 txs, ..}

-- | Handler for @GET \/block\/:block\/raw@: a block by hash, serialized as in the peer-to-peer protocol.
handleBlockRaw :: WebState -> Pinned -> GetBlockRaw -> IO (Stream ByteString)
handleBlockRaw st p (GetBlockRaw h) = stream <$> getRawBlock st p h

-- | The pages of a block by hash, serialized ('rawBlock'). Responds with
-- an error if not found.
getRawBlock :: WebState -> Pinned -> H.BlockHash -> IO [IO [ByteString]]
getRawBlock st p h =
  p.query.getBlockHead h >>= maybe (raise st ThingNotFound) (rawBlock p.query)

-- | Handler for @GET \/block\/best@: the best block.
handleBlockBest ::
  WebState ->
  Pinned ->
  GetBlockBest ->
  IO BlockData
handleBlockBest st p (GetBlockBest (NoTx notx)) =
  withMetrics st (.block) $
    (bestBlock p.query) >>= maybe (raise st ThingNotFound) (return . pruneTx notx)

-- | Handler for @GET \/block\/best\/raw@: the best block, serialized.
handleBlockBestRaw :: WebState -> Pinned -> GetBlockBestRaw -> IO (Stream ByteString)
handleBlockBestRaw st p _ =
  p.query.getBestBlock >>= \case
    Nothing -> raise st ThingNotFound
    Just h -> stream <$> getRawBlock st p h

-- | Handler for @GET \/block\/latest@: the best block and its ancestors, up to 100 blocks.
handleBlockLatest ::
  WebState ->
  Pinned ->
  GetBlockLatest ->
  IO [BlockData]
handleBlockLatest st p (GetBlockLatest (NoTx noTx)) =
  withMetrics st (.block) $
    p.query.getBestBlock >>= maybe (raise st ThingNotFound) (go [] <=< p.query.getBlock)
  where
    go acc Nothing = return $ reverse acc
    go acc (Just b)
      | b.height <= 0 = return $ reverse acc
      | length acc == 99 = return . reverse $ pruneTx noTx b : acc
      | otherwise = go (pruneTx noTx b : acc) =<< p.query.getBlock b.header.prev

-- | Handler for @GET \/block\/height\/:height@: the blocks at a height.
handleBlockHeight ::
  WebState ->
  Pinned ->
  GetBlockHeight ->
  IO [BlockData]
handleBlockHeight st p (GetBlockHeight h (NoTx notx)) =
  withMetrics st (.block) $
    p.query.getBlocksAtHeight (fromIntegral h)
      >>= (\hs -> getBlocks p hs notx)

-- | Handler for @GET \/block\/heights?heights=…@: the blocks at several heights.
handleBlockHeights ::
  WebState ->
  Pinned ->
  GetBlockHeights ->
  IO [BlockData]
handleBlockHeights st p (GetBlockHeights (HeightsParam heights) (NoTx notx)) =
  withMetrics st (.block) $ do
    checkNamed st "heights" (length heights)
    mapM (p.query.getBlocksAtHeight . fromIntegral) heights
      >>= (\hs -> getBlocks p hs notx) . concat

-- | Handler for @GET \/block\/height\/:height\/raw@: the blocks at a height, serialized,
-- one at a time: a page is a block, read whole ('rawBlock'), and sent in
-- hexadecimal as it was read, never decoded ('serialEncoded').
handleBlockHeightRaw :: WebState -> Pinned -> GetBlockHeightRaw -> IO (Stream Block)
handleBlockHeightRaw st p (GetBlockHeightRaw h) = do
  blocks <- mapM found =<< p.query.getBlocksAtHeight (fromIntegral h)
  return (streamEncoded [pure . serialEncoded "block" <$> whole b | b <- blocks])
  where
    whole b = B.concat . concat <$> (sequence =<< rawBlock p.query b)
    found = maybe (raise st ThingNotFound) return <=< p.query.getBlockHead

-- | Handler for @GET \/block\/time\/:time@: the last block with a timestamp at or before a time.
handleBlockTime ::
  WebState ->
  Pinned ->
  GetBlockTime ->
  IO BlockData
handleBlockTime st p (GetBlockTime (TimeParam t) (NoTx notx)) =
  withMetrics st (.block) $ do
    C.blockAtOrBefore p.query t >>= \case
      Nothing -> raise st ThingNotFound
      Just b -> return $ pruneTx notx b

-- | Handler for @GET \/block\/mtp\/:time@: the first block with a median time past at or after a time.
handleBlockMTP ::
  WebState ->
  Pinned ->
  GetBlockMTP ->
  IO BlockData
handleBlockMTP st p (GetBlockMTP (TimeParam t) (NoTx notx)) =
  withMetrics st (.block) $ do
    C.blockAtOrAfterMTP p.query t >>= \case
      Nothing -> raise st ThingNotFound
      Just b -> return $ pruneTx notx b

-- | Handler for @GET \/block\/time\/:time\/raw@: the last block with a timestamp at or before a time, serialized.
handleBlockTimeRaw :: WebState -> Pinned -> GetBlockTimeRaw -> IO (Stream ByteString)
handleBlockTimeRaw st p (GetBlockTimeRaw (TimeParam t)) =
  (C.chainOf p.query).lastAtOrBefore t >>= \case
    Nothing -> raise st ThingNotFound
    Just h -> stream <$> getRawBlock st p h

-- | Handler for @GET \/block\/mtp\/:time\/raw@: the first block with a median time
-- past at or after a time, serialized.
handleBlockMTPRaw :: WebState -> Pinned -> GetBlockMTPRaw -> IO (Stream ByteString)
handleBlockMTPRaw st p (GetBlockMTPRaw (TimeParam t)) =
  (C.chainOf p.query).firstMtpAtOrAfter t >>= \case
    Left e -> error ("handleBlockMTPRaw: the database of headers is corrupt: " <> e)
    Right Nothing -> raise st ThingNotFound
    Right (Just h) -> stream <$> getRawBlock st p h
