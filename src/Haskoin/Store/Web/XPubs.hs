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
    getActiveBlock,
    getActiveTxData,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Data
import Haskoin.Store.Fleet.Member (Member (..))
import Haskoin.Store.Manager
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.XPub.Service qualified as Door

import Haskoin.Store.Web.State

-- | Handler for @GET \/xpub\/:xpub@: summary of an extended public key.
handleXPub ::
  WebState ->
  GetXPub ->
  IO XPubSummary
handleXPub st (GetXPub xpub deriv _) =
  withMetrics st (.xpub) $
    let xs = XPubSpec xpub deriv
     in xPubSummary xs <$> xPubBalsChecked st xs

-- | Handler for @DELETE \/xpub\/:xpub@: remove an extended public key from
-- the fleet's cache. Returns 'True' if the store has the cache.
handleDelXPub ::
  WebState ->
  DelCachedXPub ->
  IO (GenericResult Bool)
handleDelXPub st (DelCachedXPub xpub deriv) =
  withMetrics st (.xpubDelete) $
    GenericResult <$> case st.config.store.fleet of
      Just member -> Door.xpubDelete member.door (XPubSpec xpub deriv)
      Nothing -> return False

-- | Balances of the addresses of an extended public key ('xPubBals'), from
-- the cache, refusing a key that cannot derive its addresses
-- ('derivableOr400') and a wrong kind of address ('checkDerive').
xPubBalsChecked :: WebState -> XPubSpec -> IO [XPubBal]
xPubBalsChecked st xs = do
  derivableOr400 st xs
  bals <- st.query.xPubBals xs
  checkDerive st xs (any (\b -> b.balance.txs > 0) bals)
  return bals

-- | What a page of the lists of an extended public key checks first, as
-- 'xPubBalsChecked' but without reading the balances ('xpubHad').
xPubPageChecked :: WebState -> XPubSpec -> IO ()
xPubPageChecked st xs = do
  derivableOr400 st xs
  xpubHad ((.door) <$> st.config.store.fleet) st.aside st.reading.reads xs >>= checkDerive st xs

-- | Transactions of an extended public key, from the cache.
getXPubTxs ::
  WebState ->
  XPubKey ->
  DeriveType ->
  LimitsParam ->
  IO [TxRef]
getXPubTxs st xpub deriv plimits = do
  limits <- paramToLimits st False plimits
  let xs = XPubSpec xpub deriv
  -- the cache takes no balances for a page
  xPubPageChecked st xs
  st.query.xPubTxs xs [] limits

-- | Handler for @GET \/xpub\/:xpub\/transactions@: transactions of an extended public key.
handleXPubTxs ::
  WebState ->
  GetXPubTxs ->
  IO [TxRef]
handleXPubTxs st (GetXPubTxs xpub deriv plimits _) =
  withMetrics st (.xpubTx) $
    getXPubTxs st xpub deriv plimits

-- | Handler for @GET \/xpub\/:xpub\/transactions\/full@: full transactions of an extended public key, in pieces.
handleXPubTxsFull :: WebState -> GetXPubTxsFull -> IO [(Int, IO [Transaction])]
handleXPubTxsFull st (GetXPubTxsFull xpub deriv plimits _) =
  transactionPieces st.query . map (.txid)
    <$> getXPubTxs st xpub deriv plimits

-- | Handler for @GET \/xpub\/:xpub\/balances@: balances of the used addresses of an extended public key.
handleXPubBalances ::
  WebState ->
  GetXPubBalances ->
  IO [XPubBal]
handleXPubBalances st (GetXPubBalances xpub deriv _) =
  withMetrics st (.xpubBalance) $
    xPubBalsChecked st (XPubSpec xpub deriv)

-- | Handler for @GET \/xpub\/:xpub\/unspent@: unspent outputs of an extended public key.
handleXPubUnspent ::
  WebState ->
  GetXPubUnspent ->
  IO [XPubUnspent]
handleXPubUnspent st (GetXPubUnspent xpub deriv pLimits _) =
  withMetrics st (.xpubUnspent) $ do
    limits <- paramToLimits st False pLimits
    let xspec = XPubSpec xpub deriv
    xPubPageChecked st xspec
    st.query.xPubUnspents xspec [] limits
