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
module Haskoin.Store.Web.XPubs
  ( handleXPub,
    handleXPubTxs,
    handleXPubTxsFull,
    handleXPubBalances,
    handleXPubUnspent,
  )
where

import Haskoin (KnownChain, KnownNetwork)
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
import Haskoin.Store.Web.Addresses (refStream)
import Haskoin.Store.Web.Pieces (evenly, pagesStream, pieced)
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Warpy (Stream)
import Warpy.Stream (stream, streamOf)

-- | Handler for @GET \/xpub\/:xpub@: summary of an extended public key.
handleXPub ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetXPub ->
  IO XPubSummary
handleXPub st p (GetXPub xpub deriv) =
  withMetrics st (.xpub) $
    let xs = XPubSpec xpub deriv
     in do
          derivableOr400 xs
          xPubChecked st p xs

-- | The summary of an extended public key ('xPubTotals'), refusing a wrong
-- kind of address ('checkDerive'): a key with no transaction whose
-- addresses of another kind have some. The caller refuses first a key that
-- cannot derive its addresses ('derivableOr400').
xPubChecked :: (KnownChain n) => WebState n -> Pinned n -> XPubSpec -> IO XPubSummary
xPubChecked st p xs = do
  (summary, txs) <- p.query.xPubTotals xs
  checkDerive st p xs (txs > 0)
  return summary

-- | Read something of an extended public key: refuse a key that cannot
-- derive its addresses, read, then refuse a wrong kind of address
-- ('xPubChecked'), whose totals the read of a key in the fleet keeps.
xPubRead :: (KnownChain n) => WebState n -> Pinned n -> XPubSpec -> IO a -> IO a
xPubRead st p xs act = do
  derivableOr400 xs
  a <- act
  _ <- xPubChecked st p xs
  return a

-- | Handler for @GET \/xpub\/:xpub\/transactions@: transactions of an
-- extended public key, a long list in pages read as they are sent
-- ('refStream').
handleXPubTxs ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetXPubTxs ->
  IO (Stream TxRef)
handleXPubTxs st p (GetXPubTxs xpub deriv plimits) = do
  limits <- paramToLimits st p False plimits
  let xs = XPubSpec xpub deriv
  refStream <$> xPubRead st p xs (p.query.xPubTxPages pageItems xs [] limits)

-- | Handler for @GET \/xpub\/:xpub\/transactions\/full@: full transactions
-- of an extended public key. Which transactions they are, and what is in
-- them, are read as they are sent ('transactionStream').
handleXPubTxsFull :: (KnownNetwork n) => WebState n -> Pinned n -> GetXPubTxsFull -> IO (Stream (Transaction n))
handleXPubTxsFull st p (GetXPubTxsFull xpub deriv plimits) = do
  limits <- paramToLimits st p False plimits
  let xs = XPubSpec xpub deriv
  transactionStream p.query <$> xPubRead st p xs (p.query.xPubTxPages pieceSize xs [] limits)

-- | Handler for @GET \/xpub\/:xpub\/balances@: balances of the addresses of an extended public
-- key that the scan reaches ('scanXPubBals'), the unused ones of the gaps too.
-- They are read at once, from the cache in one call if it has the key, and
-- made into JSON and sent in pieces.
handleXPubBalances ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetXPubBalances ->
  IO (Stream (XPubBal n))
handleXPubBalances st p (GetXPubBalances xpub deriv) =
  balances <$> xPubRead st p xs (p.query.xPubBals xs)
  where
    xs = XPubSpec xpub deriv
    balances bs = case pieced (evenly pieceSize) return bs of
      pieces@(_ : _ : _) -> stream (map snd pieces)
      _ -> streamOf bs

-- | Handler for @GET \/xpub\/:xpub\/unspent@: unspent outputs of an
-- extended public key, a long list in pages read as they are sent.
handleXPubUnspent ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetXPubUnspent ->
  IO (Stream (XPubUnspent n))
handleXPubUnspent st p (GetXPubUnspent xpub deriv pLimits) = do
  limits <- paramToLimits st p False pLimits
  let xs = XPubSpec xpub deriv
  pagesStream <$> xPubRead st p xs (p.query.xPubUnspents xs [] limits)
