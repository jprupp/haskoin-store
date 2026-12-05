{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.Addresses
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of addresses and tokens
-- ("Haskoin.Store.Api.Addresses"): balances, transactions and unspent outputs,
-- the transactions in pieces read as they are sent. A request that names
-- more addresses than 'maxFullItemCount' is refused before anything is
-- read ('checkNamed').
--
module Haskoin.Store.Web.Addresses
  ( handleAddrTxs,
    handleAddrsTxs,
    handleAddrTxsFull,
    handleAddrsTxsFull,
    handleAddrBalance,
    handleAddrsBalance,
    handleAddrUnspent,
    handleAddrsUnspent,
    handleAddrTokens,
    handleTokenHolders,
    handleTokenUnspent,
    handleTokenTxs,
  )
where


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
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server

import Haskoin.Store.Web.State

-- | Handler for @GET \/address\/:address\/transactions@: transactions of an address.
handleAddrTxs ::
  WebState ->
  GetAddrTxs ->
  IO [TxRef]
handleAddrTxs st (GetAddrTxs addr pLimits) =
  withMetrics st (.addressTx) $
    st.query.getAddressTxs addr =<< paramToLimits st False pLimits

-- | Handler for @GET \/address\/transactions?addresses=…@: transactions of several addresses.
handleAddrsTxs ::
  WebState ->
  GetAddrsTxs ->
  IO [TxRef]
handleAddrsTxs st (GetAddrsTxs addrs pLimits) =
  withMetrics st (.addressTx) $ do
    checkNamed st "addresses" (length addrs)
    st.query.getAddressesTxs addrs =<< paramToLimits st False pLimits

-- | Handler for @GET \/address\/:address\/transactions\/full@: full
-- transactions of an address, in pieces. Which transactions they are is
-- read at once; their bodies are read piece by piece.
handleAddrTxsFull ::
  WebState ->
  GetAddrTxsFull ->
  IO [(Int, IO [Transaction])]
handleAddrTxsFull st (GetAddrTxsFull addr pLimits) = do
  txs <- st.query.getAddressTxs addr =<< paramToLimits st True pLimits
  return (transactionPieces st.query (map (.txid) txs))

-- | Handler for @GET \/address\/transactions\/full?addresses=…@: full
-- transactions of several addresses, in pieces.
handleAddrsTxsFull ::
  WebState ->
  GetAddrsTxsFull ->
  IO [(Int, IO [Transaction])]
handleAddrsTxsFull st (GetAddrsTxsFull addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  txs <- st.query.getAddressesTxs addrs =<< paramToLimits st True pLimits
  return (transactionPieces st.query (map (.txid) txs))

-- | Handler for @GET \/address\/:address\/balance@: balance of an address.
handleAddrBalance :: WebState -> GetAddrBalance -> IO Balance
handleAddrBalance st (GetAddrBalance addr) =
  withMetrics st (.addressBalance) $ C.getDefaultBalance st.query addr

-- | Handler for @GET \/address\/balances?addresses=…@: balances of several addresses.
handleAddrsBalance ::
  WebState ->
  GetAddrsBalance ->
  IO [Balance]
handleAddrsBalance st (GetAddrsBalance addrs) =
  withMetrics st (.addressBalance) $ checkNamed st "addresses" (length addrs) >> st.query.getBalances addrs

-- | Handler for @GET \/address\/:address\/unspent@: unspent outputs of an address.
handleAddrUnspent ::
  WebState ->
  GetAddrUnspent ->
  IO [Unspent]
handleAddrUnspent st (GetAddrUnspent addr pLimits) =
  withMetrics st (.addressUnspent) $
    st.query.getAddressUnspents addr =<< paramToLimits st False pLimits

-- | Handler for @GET \/address\/unspent?addresses=…@: unspent outputs of several addresses.
handleAddrsUnspent ::
  WebState ->
  GetAddrsUnspent ->
  IO [Unspent]
handleAddrsUnspent st (GetAddrsUnspent addrs pLimits) =
  withMetrics st (.addressUnspent) $ do
    checkNamed st "addresses" (length addrs)
    st.query.getAddressesUnspents addrs =<< paramToLimits st False pLimits

-- | Handler for @GET \/address\/:address\/tokens@: the token balances of an
-- address, one per category (CashTokens). Empty on Bitcoin.
handleAddrTokens :: WebState -> GetAddrTokens -> IO [TokenBalance]
handleAddrTokens st (GetAddrTokens addr) =
  withMetrics st (.addressBalance) $ st.query.getAddressTokens addr

-- | Handler for @GET \/token\/:category\/holders@: the token balances of a
-- category, one per address, in the order of the addresses' bytes.
handleTokenHolders :: WebState -> GetTokenHolders -> IO [TokenBalance]
handleTokenHolders st (GetTokenHolders category limit offset) =
  withMetrics st (.addressBalance) $ do
    limits <- paramToLimits st False (LimitsParam limit offset Nothing)
    st.query.getTokenHolders category limits

-- | Handler for @GET \/token\/:category\/unspent@: unspent outputs that
-- hold tokens of a category, newest first.
handleTokenUnspent :: WebState -> GetTokenUnspent -> IO [Unspent]
handleTokenUnspent st (GetTokenUnspent category pLimits) =
  withMetrics st (.addressUnspent) $
    st.query.getTokenUnspents category =<< paramToLimits st False pLimits

-- | Handler for @GET \/token\/:category\/transactions@: transactions that
-- moved tokens of a category, newest first.
handleTokenTxs :: WebState -> GetTokenTxs -> IO [TxRef]
handleTokenTxs st (GetTokenTxs category pLimits) =
  withMetrics st (.addressTx) $
    st.query.getTokenTxs category =<< paramToLimits st False pLimits
