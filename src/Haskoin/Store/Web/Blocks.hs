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

import Control.Exception (throwIO)
import Control.Monad ((<=<))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Containers.ListUtils (nubOrd)
import Data.Maybe (catMaybes)
import Haskoin (KnownChain, KnownNetwork)
import Haskoin.Block (Block)
import Haskoin.Block qualified as H
import Haskoin.Store.BlockHead (BlockHead (..))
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
import Haskoin.Store.Web.Pieces (evenly, named, weighed)
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Warpy (Stream, stream, streamEncoded, streamOf)
import Warpy.Response (Outgoing)

-- | Handler for @GET \/block\/:block@: a block by hash.
handleBlock ::
  WebState n ->
  Pinned n ->
  GetBlock ->
  IO (BlockData n)
handleBlock st p (GetBlock h (NoTx noTx)) = withMetrics st (.block) $ do
  (coinbaseOnly noTx p.query).getBlock h >>= maybe (throwIO ThingNotFound) return

-- | Blocks by hash, in their order, leaving out unknown ones, read as they are
-- sent: without the ids of their transactions, many at a time, whose reads
-- wait for the drive together ('Haskoin.Store.Common.getBlocks'); with them,
-- in the pages of 'weighed', once the head of every block is read.
listed :: Pinned n -> Bool -> [H.BlockHash] -> IO (Stream (BlockData n))
listed p notx hashes
  | notx = named (evenly 64) (fmap catMaybes . (coinbaseOnly True p.query).getBlocks) hashes
  | otherwise = do
      heads <- blockHeads p.query hashes
      case map (wholeBlocks p.query) (weighed enoughIds (.count) heads) of
        [] -> return (streamOf [])
        [page] -> streamOf <$> page
        pages -> return (stream pages)

-- | The ids of transactions that are enough for a page of blocks: 64 KB of
-- them in JSON.
enoughIds :: Int
enoughIds = 1000

-- | Handler for @GET \/blocks?blocks=…@: several blocks by hash, each once,
-- read as they are sent.
handleBlocks ::
  WebState n ->
  Pinned n ->
  GetBlocks ->
  IO (Stream (BlockData n))
handleBlocks st p (GetBlocks hs (NoTx notx)) = do
  checkNamed st "blocks" (length hs)
  listed p notx (nubOrd hs)

-- | Handler for @GET \/block\/:block\/raw@: a block by hash, serialized in the node's wire format.
handleBlockRaw :: WebState n -> Pinned n -> GetBlockRaw -> IO (Stream ByteString)
handleBlockRaw _ p (GetBlockRaw h) = stream <$> getRawBlock p h

-- | The pages of a block by hash, serialized ('rawBlock'). Responds with
-- an error if not found.
getRawBlock :: Pinned n -> H.BlockHash -> IO [IO [ByteString]]
getRawBlock p h =
  p.query.getBlockHead h >>= maybe (throwIO ThingNotFound) (rawBlock p.query)

-- | Handler for @GET \/block\/best@: the best block, as the answer that
-- is sent ('answeredAsMade'), which is made once for a tip ('bestAnswer').
handleBlockBest ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetBlockBest ->
  IO Outgoing
handleBlockBest st p (GetBlockBest (NoTx notx)) =
  withMetrics st (.block) $ bestAnswer st.best p notx

-- | Handler for @GET \/block\/best\/raw@: the best block, serialized.
handleBlockBestRaw :: WebState n -> Pinned n -> GetBlockBestRaw -> IO (Stream ByteString)
handleBlockBestRaw _ p _ =
  p.query.getBestBlock >>= \case
    Nothing -> throwIO ThingNotFound
    Just h -> stream <$> getRawBlock p h

-- | Handler for @GET \/block\/latest@: the best block and its ancestors, up
-- to 100 blocks, read as they are sent: those of the main chain at the
-- heights below it, which are in memory, so that no block waits for the
-- header of the one after it. The genesis block is not listed.
handleBlockLatest ::
  WebState n ->
  Pinned n ->
  GetBlockLatest ->
  IO (Stream (BlockData n))
handleBlockLatest _ p (GetBlockLatest (NoTx notx)) =
  p.query.getBestBlock >>= \case
    Nothing -> throwIO ThingNotFound
    Just best -> do
      top <- maybe (throwIO ThingNotFound) return =<< p.query.getBlockHeight best
      let heights = takeWhile (> 0) (take 100 (iterate pred' top))
      mainHashes p.query heights >>= listed p notx
  where
    -- the heights end at 0, below which there is no number
    pred' h = if h == 0 then 0 else h - 1

-- | Handler for @GET \/block\/height\/:height@: the blocks at a height.
handleBlockHeight ::
  WebState n ->
  Pinned n ->
  GetBlockHeight ->
  IO (Stream (BlockData n))
handleBlockHeight _ p (GetBlockHeight h (NoTx notx)) =
  blocksAtHeight p.query h.get >>= listed p notx . nubOrd

-- | Handler for @GET \/block\/heights?heights=…@: the blocks at several
-- heights, read as they are sent.
handleBlockHeights ::
  WebState n ->
  Pinned n ->
  GetBlockHeights ->
  IO (Stream (BlockData n))
handleBlockHeights st p (GetBlockHeights (HeightsParam heights) (NoTx notx)) = do
  checkNamed st "heights" (length heights)
  mapM (blocksAtHeight p.query) (nubOrd heights) >>= listed p notx . concat

-- | Handler for @GET \/block\/height\/:height\/raw@: the blocks at a height, serialized,
-- one at a time: a page is a block, read whole ('rawBlock'), and sent in
-- hexadecimal as it was read, never decoded ('serialEncoded').
handleBlockHeightRaw :: (KnownChain n) => WebState n -> Pinned n -> GetBlockHeightRaw -> IO (Stream (Block n))
handleBlockHeightRaw _ p (GetBlockHeightRaw h) = do
  blocks <- mapM found =<< blocksAtHeight p.query h.get
  return (streamEncoded [pure . serialEncoded "block" <$> whole b | b <- blocks])
  where
    whole b = B.concat . concat <$> (sequence =<< rawBlock p.query b)
    found = maybe (throwIO ThingNotFound) return <=< p.query.getBlockHead

-- | Handler for @GET \/block\/time\/:time@: the last block with a timestamp at or before a time.
handleBlockTime ::
  WebState n ->
  Pinned n ->
  GetBlockTime ->
  IO (BlockData n)
handleBlockTime st p (GetBlockTime (TimeParam t) (NoTx notx)) =
  withMetrics st (.block) $
    C.blockAtOrBefore (coinbaseOnly notx p.query) t >>= maybe (throwIO ThingNotFound) return

-- | Handler for @GET \/block\/mtp\/:time@: the first block with a median time past at or after a time.
handleBlockMTP ::
  WebState n ->
  Pinned n ->
  GetBlockMTP ->
  IO (BlockData n)
handleBlockMTP st p (GetBlockMTP (TimeParam t) (NoTx notx)) =
  withMetrics st (.block) $
    C.blockAtOrAfterMTP (coinbaseOnly notx p.query) t >>= maybe (throwIO ThingNotFound) return

-- | Handler for @GET \/block\/time\/:time\/raw@: the last block with a timestamp at or before a time, serialized.
handleBlockTimeRaw :: WebState n -> Pinned n -> GetBlockTimeRaw -> IO (Stream ByteString)
handleBlockTimeRaw _ p (GetBlockTimeRaw (TimeParam t)) =
  (C.chainOf p.query).lastAtOrBefore t >>= \case
    Nothing -> throwIO ThingNotFound
    Just h -> stream <$> getRawBlock p h

-- | Handler for @GET \/block\/mtp\/:time\/raw@: the first block with a median time
-- past at or after a time, serialized.
handleBlockMTPRaw :: WebState n -> Pinned n -> GetBlockMTPRaw -> IO (Stream ByteString)
handleBlockMTPRaw _ p (GetBlockMTPRaw (TimeParam t)) =
  (C.chainOf p.query).firstMtpAtOrAfter t >>= \case
    Nothing -> throwIO ThingNotFound
    Just h -> stream <$> getRawBlock p h
