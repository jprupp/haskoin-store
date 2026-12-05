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
-- through the node.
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
    unixSocketManager,
  )
where


import Data.Aeson.Encoding (unsafeToEncoding)
import Data.HashSet qualified as HashSet
import Data.List (intersperse, nub)
import Data.Maybe (catMaybes)
import Data.String.Conversions (cs)
import Data.Text qualified as T
import Haskoin.Bitcoind.Rpc (RpcConfig, RpcError (..), call, sendRawTransaction)
import Haskoin.Block qualified as H
import Haskoin.Store.Log (logAt, logWarn, withSource)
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
import Haskoin.Store.Exception (onException)
import Haskoin.Store.Node.Rpc (describeCallFailure, rpcServerTimeout)
import Haskoin.Store.Web.Pieces (Piece, listPieces, piece, pieceOf)
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.Api.Transactions qualified as Api
import Haskoin.Transaction
import Network.HTTP.Client (ManagerSettings (..), defaultManagerSettings)
import Network.HTTP.Client.Internal (socketConnection)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Stream))
import Network.Socket qualified as Socket
import System.Timeout (timeout)

import Haskoin.Store.Web.State

-- | Handler for @GET \/transaction\/:txid@: a transaction.
handleTx :: WebState -> GetTx -> IO Transaction
handleTx st (GetTx txid) =
  withMetrics st (.tx) $
    C.getTransaction st.query txid >>= maybe (notFoundTx st txid) return

-- | Handler for @GET \/transactions?txids=…@: several transactions.
handleTxs ::
  WebState ->
  GetTxs ->
  IO [Transaction]
handleTxs st (GetTxs txids) =
  withMetrics st (.tx) $ do
    checkNamed st "txids" (length txids)
    catMaybes <$> C.getTransactions st.query (nub txids)

-- | Handler for @GET \/transaction\/:txid\/raw@: a transaction, serialized.
handleTxRaw ::
  WebState ->
  GetTxRaw ->
  IO [Piece]
handleTxRaw st (GetTxRaw txid) =
  st.query.getManyTxBytes [txid] >>= \case
    [Just bytes] -> return (rawResult [pieceOf 1 (return (rawHex bytes))])
    _ -> notFoundTx st txid

-- | Handler for @GET \/transactions\/raw?txids=…@: several transactions, serialized. The client names
-- them, so they are all read before the answer begins, in one piece.
handleTxsRaw ::
  WebState ->
  GetTxsRaw ->
  IO [Piece]
handleTxsRaw st (GetTxsRaw txids) = do
  checkNamed st "txids" (length txids)
  found <- catMaybes <$> st.query.getManyTxBytes (nub txids)
  return [piece (return (listOf (map quoted found)))]
  where
    listOf items = "[" <> mconcat (intersperse "," items) <> "]"
    quoted bytes = "\"" <> rawHex bytes <> "\""

-- | A block by hash. Responds with an error if not found.
getTxsBlock :: WebState -> H.BlockHash -> IO BlockData
getTxsBlock st h = st.query.getBlock h >>= maybe (raise st ThingNotFound) return

-- | Handler for @GET \/transactions\/block\/:block@: the transactions of a block, in pieces.
--
-- = One read of a settled block
--
-- The transactions of a settled block are read with one read of the
-- whole block, which gives them with the outputs that they spend and the
-- spenders of their outputs ('getBlockTransactions'), and are then
-- encoded a piece at a time, so that the first bytes still leave early.
-- Read one at a time, each transaction cost a lookup of its id, a read of
-- its own, a read of the undo data of the block and one of the spenders,
-- and a read of the database and of the pool. The price is memory: the
-- whole block is held until its last piece is written, up to 32 MB of
-- block on Bitcoin Cash, and several times that decoded. A block of the
-- tip layer, or any block of a store without settled files, is read by
-- key a piece at a time, as before.
handleTxsBlock :: WebState -> GetTxsBlock -> IO [(Int, IO [Transaction])]
handleTxsBlock st (GetTxsBlock h) = st.query.getBlockTransactions pieceSize =<< getTxsBlock st h

-- | Handler for @GET \/transactions\/block\/:block\/raw@: the transactions of a block, serialized, in pieces.
-- A settled block is read once, and its transactions are cut out of it
-- ('getBlockTxBytes'), with the memory that 'handleTxsBlock' says.
handleTxsBlockRaw :: WebState -> GetTxsBlockRaw -> IO [Piece]
handleTxsBlockRaw st (GetTxsBlockRaw h) =
  listPieces hex =<< st.query.getBlockTxBytes pieceSize =<< getTxsBlock st h
  where
    hex bytes = unsafeToEncoding ("\"" <> rawHex bytes <> "\"")

-- | Handler for @GET \/transaction\/:txid\/after\/:height@: whether any ancestor
-- of a transaction is a coinbase confirmed after a height.
handleTxAfter ::
  WebState ->
  GetTxAfter ->
  IO (GenericResult (Maybe Bool))
handleTxAfter st (GetTxAfter txid height) =
  withMetrics st (.txAfter) $
    GenericResult . fst <$> (cbAfterHeight st.query (fromIntegral height) txid)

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
publishTx :: WebState -> PostTx -> IO Api.Published
publishTx st (PostTx tx) =
  withMetrics st (.txPost) $
    Publish.publish (publishing st) tx >>= \case
      Publish.InBlock -> return (Api.Published txid Nothing)
      Publish.ToNode -> return (Api.Published txid (Just "A full node took the transaction."))
      Publish.Refused why ->
        raise st (UserError ("A node refused the transaction: " <> T.unpack why))
      Publish.NodeDown -> raise st ServerError
  where
    txid = txHash tx

-- | Give a transaction to a full node over its JSON-RPC interface
-- (@sendrawtransaction@).
--
-- The node runs every script, holds the transaction to its own rules and
-- its own mempool, and says why it refuses. A transaction that the node
-- takes comes back to the store as any other, in the mirror of the node's
-- mempool. A node that does not answer, or answers what cannot be read,
-- is 'Publish.Unavailable'. A transaction that the node has already in its
-- mempool was sent; one that it has in its chain (\"already in block
-- chain\", \"outputs already in utxo set\") is its refusal, in its words, as
-- 'Haskoin.Store.Mirror.Node.sendBack' takes it.
--
-- The call is given the time that the node gives a request of its own
-- ('Haskoin.Store.Node.Rpc.rpcServerTimeout'). A node that is starting
-- (@RPC_IN_WARMUP@) has refused nothing: it is 'Publish.Unavailable' too.
-- A refusal of the call itself, such as a 403 of a node whose
-- @-rpcwhitelist@ leaves out @sendrawtransaction@, is logged with what to
-- do ('Haskoin.Store.Node.Rpc.describeCallFailure').
sendNode :: WebState -> RpcConfig -> Tx -> IO Publish.Direct
sendNode st rpc tx =
  timeout rpcServerTimeout (call rpc (sendRawTransaction tx)) >>= \case
    Nothing ->
      unheard ("no answer to sendrawtransaction within " <> cs (show (rpcServerTimeout `div` 1000000)) <> " s")
    Just (Right _) -> return Publish.Sent
    Just (Left (RpcNodeError _ why))
      | inMempool (T.toLower why) -> return Publish.Sent
      | otherwise -> return (Publish.Declined why)
    Just (Left e) -> unheard (describeCallFailure ["sendrawtransaction"] e)
  where
    inMempool w = "already" `T.isInfixOf` w && not (any (`T.isInfixOf` w) ["chain", "utxo"])
    unheard why = do
      logWarn
        (withSource "Publish" st.config.logger)
        ("The node did not answer for a transaction posted to the store: " <> why)
      return Publish.Unavailable

-- | Settings of an HTTP client whose every connection goes to a Unix
-- socket, whatever host and port the URL names: for a client of a web
-- server that listens on one (@--socket@), as the tests of the store and
-- its benchmark reach it.
unixSocketManager :: FilePath -> ManagerSettings
unixSocketManager path =
  defaultManagerSettings
    { managerRawConnection = return $ \_ _ _ -> do
        s <- Socket.socket AF_UNIX Stream Socket.defaultProtocol
        Socket.connect s (SockAddrUnix path) `onException` Socket.close s
        socketConnection s 8192
    }

-- | What "Haskoin.Store.Web.Publish" needs, for a request.
publishing :: WebState -> Publish.Publishing
publishing st =
  Publish.Publishing
    { direct = maybe (\_ -> return Publish.Unavailable) (sendNode st) st.nodeRpcConfig,
      holds = fmap heldOf . st.query.getTxData,
      note = \level -> logAt level (withSource "Publish" st.config.logger)
    }
  where
    heldOf = \case
      Just td
        | td.deleted -> Publish.Absent
        | confirmed td.block -> Publish.Confirmed
        | otherwise -> Publish.Pending
      Nothing -> Publish.Absent
