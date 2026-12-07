{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.XPubs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of extended public keys
-- ("Haskoin.Store.Api.XPubs"), which read the fleet's cache of them, and the
-- check that a key can derive its addresses.
--
module Haskoin.Store.Web.XPubs
  ( handleXPub,
    handleDelXPub,
    getXPubTxs,
    handleXPubTxs,
    handleXPubTxsFull,
    handleXPubBalances,
    handleXPubUnspent,
  )
where


import Haskoin.Crypto.Keys
import Haskoin.Store.Common hiding
  ( blockAtOrAfter,
    blockAtOrAfterMTP,
    blockAtOrBefore,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Data
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.XPub.Service qualified as Door

import Haskoin.Store.Web.State

-- | Handler for @GET \/xpub\/:xpub@: summary of an extended public key.
handleXPub ::
  WebState ->
  Pinned ->
  GetXPub ->
  IO XPubSummary
handleXPub st p (GetXPub xpub deriv _) =
  withMetrics st (.xpub) $
    let xs = XPubSpec xpub deriv
     in xPubSummary xs <$> xPubBalsChecked st p xs

-- | Handler for @DELETE \/xpub\/:xpub@: remove an extended public key from
-- the fleet's cache. Returns 'True' if the store has the cache. A write:
-- the key is deleted once in a request, through its t'Once'.
handleDelXPub ::
  WebState ->
  Pinned ->
  DelCachedXPub ->
  IO (GenericResult Bool)
handleDelXPub st p (DelCachedXPub xpub deriv) =
  withMetrics st (.xpubDelete) $
    GenericResult <$> case p.door of
      Just door -> once p.effect (Door.xpubDelete door (XPubSpec xpub deriv))
      Nothing -> return False

-- | Balances of the addresses of an extended public key ('xPubBals'), from
-- the cache, refusing a key that cannot derive its addresses
-- ('derivableOr400') and a wrong kind of address ('checkDerive').
xPubBalsChecked :: WebState -> Pinned -> XPubSpec -> IO [XPubBal]
xPubBalsChecked st p xs = do
  derivableOr400 st xs
  bals <- p.query.xPubBals xs
  checkDerive st p xs (any (\b -> b.balance.txs > 0) bals)
  return bals

-- | What a page of the lists of an extended public key checks first, as
-- 'xPubBalsChecked' but without reading the balances ('xpubHad').
xPubPageChecked :: WebState -> Pinned -> XPubSpec -> IO ()
xPubPageChecked st p xs = do
  derivableOr400 st xs
  xpubHad p.door p.aside p.reading.reads xs >>= checkDerive st p xs

-- | Transactions of an extended public key, from the cache.
getXPubTxs ::
  WebState ->
  Pinned ->
  XPubKey ->
  DeriveType ->
  LimitsParam ->
  IO [TxRef]
getXPubTxs st p xpub deriv plimits = do
  limits <- paramToLimits st p False plimits
  let xs = XPubSpec xpub deriv
  -- the cache takes no balances for a page
  xPubPageChecked st p xs
  p.query.xPubTxs xs [] limits

-- | Handler for @GET \/xpub\/:xpub\/transactions@: transactions of an extended public key.
handleXPubTxs ::
  WebState ->
  Pinned ->
  GetXPubTxs ->
  IO [TxRef]
handleXPubTxs st p (GetXPubTxs xpub deriv plimits _) =
  withMetrics st (.xpubTx) $
    getXPubTxs st p xpub deriv plimits

-- | Handler for @GET \/xpub\/:xpub\/transactions\/full@: full transactions of an extended public key, in pieces.
handleXPubTxsFull :: WebState -> Pinned -> GetXPubTxsFull -> IO [(Int, IO [Transaction])]
handleXPubTxsFull st p (GetXPubTxsFull xpub deriv plimits _) =
  transactionPieces p.query . map (.txid)
    <$> getXPubTxs st p xpub deriv plimits

-- | Handler for @GET \/xpub\/:xpub\/balances@: balances of the used addresses of an extended public key.
handleXPubBalances ::
  WebState ->
  Pinned ->
  GetXPubBalances ->
  IO [XPubBal]
handleXPubBalances st p (GetXPubBalances xpub deriv _) =
  withMetrics st (.xpubBalance) $
    xPubBalsChecked st p (XPubSpec xpub deriv)

-- | Handler for @GET \/xpub\/:xpub\/unspent@: unspent outputs of an extended public key.
handleXPubUnspent ::
  WebState ->
  Pinned ->
  GetXPubUnspent ->
  IO [XPubUnspent]
handleXPubUnspent st p (GetXPubUnspent xpub deriv pLimits _) =
  withMetrics st (.xpubUnspent) $ do
    limits <- paramToLimits st p False pLimits
    let xspec = XPubSpec xpub deriv
    xPubPageChecked st p xspec
    p.query.xPubUnspents xspec [] limits
