{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.Transactions
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of transactions
-- ("Haskoin.Store.Api.Transactions"), and the publication of a transaction
-- through the node ("Haskoin.Store.Web.Publish"), which they ask through
-- 'Haskoin.Store.Web.State.toNode' ("Haskoin.Store.Web.ToNode").
--
module Haskoin.Store.Web.Transactions
  ( handleTx,
    handleTxs,
    handleTxRaw,
    handleTxsRaw,
    getTxsBlock,
    handleTxsBlock,
    handleTxsBlockRaw,
    handleTxAfter,
    publishTx,
  )
where


import Data.Aeson.Encoding (unsafeToEncoding)
import Data.HashSet qualified as HashSet
import Data.List (intersperse, nub)
import Data.Maybe (catMaybes)
import Data.Text qualified as T
import Haskoin.Block qualified as H
import Haskoin.Store.Log (logAt, withSource)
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
import Haskoin.Store.Web.Pieces (Piece, listPieces, piece, pieceOf)
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.Api.Transactions qualified as Api
import Haskoin.Transaction

import Haskoin.Store.Web.State

-- | Handler for @GET \/transaction\/:txid@: a transaction.
handleTx :: WebState -> Pinned -> GetTx -> IO Transaction
handleTx st p (GetTx txid) =
  withMetrics st (.tx) $
    C.getTransaction p.query txid >>= maybe (raise st ThingNotFound) return

-- | Handler for @GET \/transactions?txids=…@: several transactions.
handleTxs ::
  WebState ->
  Pinned ->
  GetTxs ->
  IO [Transaction]
handleTxs st p (GetTxs txids) =
  withMetrics st (.tx) $ do
    checkNamed st "txids" (length txids)
    catMaybes <$> C.getTransactions p.query (nub txids)

-- | Handler for @GET \/transaction\/:txid\/raw@: a transaction, serialized.
handleTxRaw ::
  WebState ->
  Pinned ->
  GetTxRaw ->
  IO [Piece]
handleTxRaw st p (GetTxRaw txid) =
  p.query.getManyTxBytes [txid] >>= \case
    [Just bytes] -> return (rawResult [pieceOf 1 (return (rawHex bytes))])
    _ -> raise st ThingNotFound

-- | Handler for @GET \/transactions\/raw?txids=…@: several transactions, serialized. The client names
-- them, so they are all read before the answer begins, in one piece.
handleTxsRaw ::
  WebState ->
  Pinned ->
  GetTxsRaw ->
  IO [Piece]
handleTxsRaw st p (GetTxsRaw txids) = do
  checkNamed st "txids" (length txids)
  found <- catMaybes <$> p.query.getManyTxBytes (nub txids)
  return [piece (return (listOf (map quoted found)))]
  where
    listOf items = "[" <> mconcat (intersperse "," items) <> "]"
    quoted bytes = "\"" <> rawHex bytes <> "\""

-- | A block by hash. Responds with an error if not found.
getTxsBlock :: WebState -> Pinned -> H.BlockHash -> IO BlockData
getTxsBlock st p h = p.query.getBlock h >>= maybe (raise st ThingNotFound) return

-- | Handler for @GET \/transactions\/block\/:block@: the transactions of a block, in pieces.
--
-- = One read of a block
--
-- The transactions of a block are read with one read of the whole block
-- in the node's files, which gives them with the outputs that they spend
-- and the spenders of their outputs ('getBlockTransactions'), and are then
-- encoded a piece at a time, so that the first bytes still leave early.
-- The price is memory: the whole block is held until its last piece is
-- written, up to 32 MB of block on Bitcoin Cash, and several times that
-- decoded.
handleTxsBlock :: WebState -> Pinned -> GetTxsBlock -> IO [(Int, IO [Transaction])]
handleTxsBlock st p (GetTxsBlock h) = p.query.getBlockTransactions pieceSize =<< getTxsBlock st p h

-- | Handler for @GET \/transactions\/block\/:block\/raw@: the transactions of a block, serialized, in pieces.
-- A block is read once, and its transactions are cut out of it
-- ('getBlockTxBytes'), with the memory that 'handleTxsBlock' says.
handleTxsBlockRaw :: WebState -> Pinned -> GetTxsBlockRaw -> IO [Piece]
handleTxsBlockRaw st p (GetTxsBlockRaw h) =
  listPieces hex =<< p.query.getBlockTxBytes pieceSize =<< getTxsBlock st p h
  where
    hex bytes = unsafeToEncoding ("\"" <> rawHex bytes <> "\"")

-- | Handler for @GET \/transaction\/:txid\/after\/:height@: whether any ancestor
-- of a transaction is a coinbase confirmed after a height.
handleTxAfter ::
  WebState ->
  Pinned ->
  GetTxAfter ->
  IO (GenericResult (Maybe Bool))
handleTxAfter st p (GetTxAfter txid height) =
  withMetrics st (.txAfter) $
    GenericResult . fst <$> (cbAfterHeight p.query (fromIntegral height) txid)

-- | Check if any of the ancestors of this transaction is a coinbase after the
-- specified height. Returns 'Nothing' if answer cannot be computed before
-- hitting limits.
cbAfterHeight ::
  StoreRead ->
  H.BlockHeight ->
  TxHash ->
  IO (Maybe Bool, Int)
cbAfterHeight q height txid =
  inputs n HashSet.empty HashSet.empty [txid]
  where
    n = 10000
    inputs 0 _ _ [] = return (Nothing, 10000)
    inputs i is ns [] =
      let is' = HashSet.union is ns
          ns' = HashSet.empty
          ts = HashSet.toList (HashSet.difference ns is)
       in case ts of
            [] -> return (Just False, n - i)
            _ -> inputs i is' ns' ts
    inputs i is ns (t : ts) =
      C.getTransaction q t >>= \case
        Nothing -> return (Nothing, n - i)
        Just tx
          | height_check tx ->
              if cb_check tx
                then return (Just True, n - i + 1)
                else
                  let ns' = HashSet.union (ins tx) ns
                   in inputs (i - 1) is ns' ts
          | otherwise -> inputs (i - 1) is ns ts
    cb_check = any isCoinbase . (.inputs)
    ins = HashSet.fromList . map (.outpoint.hash) . (.inputs)
    height_check tx =
      case tx.block of
        BlockRef h _ -> h > height
        MemRef _ -> True

-- | Publish a transaction: 'Haskoin.Store.Api.Transactions.Published' without a message if the store
-- has it in a block, with what the store says if a node took it.
publishTx :: WebState -> Pinned -> PostTx -> IO Api.Published
publishTx st p (PostTx tx) =
  withMetrics st (.txPost) $
    Publish.publish (publishing st p) tx >>= \case
      Publish.InBlock -> return (Api.Published txid Nothing)
      Publish.ToNode -> return (Api.Published txid (Just "A full node took the transaction."))
      Publish.Refused why ->
        raise st (UserError ("A node refused the transaction: " <> T.unpack why))
      Publish.NodeDown -> raise st ServerError
  where
    txid = txHash tx

-- | What "Haskoin.Store.Web.Publish" needs, for a request.
--
-- The node is asked through the t'Once' of the request: a request answered
-- again gives the node nothing more, and has what it said the first time.
-- How to ask it ('toNode') is all that the handler has of the node.
publishing :: WebState -> Pinned -> Publish.Publishing
publishing st p =
  Publish.Publishing
    { direct = once p.effect . st.toNode,
      holds = fmap heldOf . p.query.getTxData,
      note = \level -> logAt level (withSource "Publish" logger)
    }
  where
    logger = st.logger
    heldOf = \case
      Just td
        | td.deleted -> Publish.Absent
        | confirmed td.block -> Publish.Confirmed
        | otherwise -> Publish.Pending
      Nothing -> Publish.Absent
