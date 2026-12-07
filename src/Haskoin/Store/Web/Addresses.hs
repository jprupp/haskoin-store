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
  Pinned ->
  GetAddrTxs ->
  IO [TxRef]
handleAddrTxs st p (GetAddrTxs addr pLimits) =
  withMetrics st (.addressTx) $
    p.query.getAddressTxs addr =<< paramToLimits st p False pLimits

-- | Handler for @GET \/address\/transactions?addresses=…@: transactions of several addresses.
handleAddrsTxs ::
  WebState ->
  Pinned ->
  GetAddrsTxs ->
  IO [TxRef]
handleAddrsTxs st p (GetAddrsTxs addrs pLimits) =
  withMetrics st (.addressTx) $ do
    checkNamed st "addresses" (length addrs)
    p.query.getAddressesTxs addrs =<< paramToLimits st p False pLimits

-- | Handler for @GET \/address\/:address\/transactions\/full@: full
-- transactions of an address, in pieces. Which transactions they are is
-- read at once; their bodies are read piece by piece.
handleAddrTxsFull ::
  WebState ->
  Pinned ->
  GetAddrTxsFull ->
  IO [(Int, IO [Transaction])]
handleAddrTxsFull st p (GetAddrTxsFull addr pLimits) = do
  txs <- p.query.getAddressTxs addr =<< paramToLimits st p True pLimits
  return (transactionPieces p.query (map (.txid) txs))

-- | Handler for @GET \/address\/transactions\/full?addresses=…@: full
-- transactions of several addresses, in pieces.
handleAddrsTxsFull ::
  WebState ->
  Pinned ->
  GetAddrsTxsFull ->
  IO [(Int, IO [Transaction])]
handleAddrsTxsFull st p (GetAddrsTxsFull addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  txs <- p.query.getAddressesTxs addrs =<< paramToLimits st p True pLimits
  return (transactionPieces p.query (map (.txid) txs))

-- | Handler for @GET \/address\/:address\/balance@: balance of an address.
handleAddrBalance :: WebState -> Pinned -> GetAddrBalance -> IO Balance
handleAddrBalance st p (GetAddrBalance addr) =
  withMetrics st (.addressBalance) $ C.getDefaultBalance p.query addr

-- | Handler for @GET \/address\/balances?addresses=…@: balances of several addresses.
handleAddrsBalance ::
  WebState ->
  Pinned ->
  GetAddrsBalance ->
  IO [Balance]
handleAddrsBalance st p (GetAddrsBalance addrs) =
  withMetrics st (.addressBalance) $ checkNamed st "addresses" (length addrs) >> p.query.getBalances addrs

-- | Handler for @GET \/address\/:address\/unspent@: unspent outputs of an address.
handleAddrUnspent ::
  WebState ->
  Pinned ->
  GetAddrUnspent ->
  IO [Unspent]
handleAddrUnspent st p (GetAddrUnspent addr pLimits) =
  withMetrics st (.addressUnspent) $
    p.query.getAddressUnspents addr =<< paramToLimits st p False pLimits

-- | Handler for @GET \/address\/unspent?addresses=…@: unspent outputs of several addresses.
handleAddrsUnspent ::
  WebState ->
  Pinned ->
  GetAddrsUnspent ->
  IO [Unspent]
handleAddrsUnspent st p (GetAddrsUnspent addrs pLimits) =
  withMetrics st (.addressUnspent) $ do
    checkNamed st "addresses" (length addrs)
    p.query.getAddressesUnspents addrs =<< paramToLimits st p False pLimits

-- | Handler for @GET \/address\/:address\/tokens@: the token balances of an
-- address, one per category (CashTokens). Empty on Bitcoin.
handleAddrTokens :: WebState -> Pinned -> GetAddrTokens -> IO [TokenBalance]
handleAddrTokens st p (GetAddrTokens addr) =
  withMetrics st (.addressBalance) $ p.query.getAddressTokens addr

-- | Handler for @GET \/token\/:category\/holders@: the token balances of
-- the addresses that hold something of a category now, in the order of
-- the addresses' bytes. The database keeps a record for every address
-- that ever held the category, so a page that passes records of past
-- holders reads more than it lists. It reads at most as many records as
-- the largest offset and the largest page together (250,000): a category
-- without past holders never reaches it. A page that needs more is
-- refused with a 400 that says so, rather than cut short, which a client
-- would take for the end of the list.
handleTokenHolders :: WebState -> Pinned -> GetTokenHolders -> IO [TokenBalance]
handleTokenHolders st p (GetTokenHolders category limit offset) =
  withMetrics st (.addressBalance) $ do
    limits <- paramToLimits st p False (LimitsParam limit offset Nothing)
    let most = st.limits.maxOffset + st.limits.maxItemCount
    p.query.getTokenHolders category most limits >>= \case
      Just page -> return page
      Nothing ->
        raise st . UserError $
          unwords
            [ "holders: this page needs more than",
              show most,
              "records of the addresses that hold or once held the category"
            ]

-- | Handler for @GET \/token\/:category\/unspent@: unspent outputs that
-- hold tokens of a category, newest first.
handleTokenUnspent :: WebState -> Pinned -> GetTokenUnspent -> IO [Unspent]
handleTokenUnspent st p (GetTokenUnspent category pLimits) =
  withMetrics st (.addressUnspent) $
    p.query.getTokenUnspents category =<< paramToLimits st p False pLimits

-- | Handler for @GET \/token\/:category\/transactions@: transactions that
-- moved tokens of a category, newest first.
handleTokenTxs :: WebState -> Pinned -> GetTokenTxs -> IO [TxRef]
handleTokenTxs st p (GetTokenTxs category pLimits) =
  withMetrics st (.addressTx) $
    p.query.getTokenTxs category =<< paramToLimits st p False pLimits
