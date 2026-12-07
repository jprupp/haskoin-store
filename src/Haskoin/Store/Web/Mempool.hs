{-# LANGUAGE BlockArguments #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-deprecations #-}

-- |
-- Module      : Haskoin.Store.Web.Mempool
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of the mempool ("Haskoin.Store.Api.Mempool"):
-- its transactions, and the double-spend proofs of Bitcoin Cash.
--
module Haskoin.Store.Web.Mempool
  ( handleMempool,
    dsProofs,
    dsProof,
  )
where


import Data.Aeson qualified as A
import Data.Text (Text)
import Data.Text qualified as T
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
import Haskoin.Store.Api.Mempool qualified as Api
import Haskoin.Transaction

import Haskoin.Store.Web.State

-- | Handler for @GET \/mempool@: hashes of mempool transactions, newest
-- first. A page has the limits of every list of ids: @limit=0@, or one
-- above 'maxItemCount', is cut down to that maximum, and @offset@ stops
-- at 'maxOffset'. The pool has no @start@ to page from, so paging reaches
-- the first @maxItemCount + maxOffset@ transactions of it, 250,000
-- ('maxListItems' and 'maxListOffset'); a store whose pool is larger is
-- built with larger constants.
handleMempool ::
  WebState ->
  Pinned ->
  GetMempool ->
  IO [TxHash]
handleMempool st p (GetMempool limitM (OffsetParam o)) =
  withMetrics st (.mempool) $ do
    offset <- checkOffset st o
    let l = Limits (validateLimit st.limits False limitM) offset Nothing
    map snd <$> p.query.getMempoolPage l

-- | The ids of the double-spend proofs of the pool.
dsProofs :: WebState -> Pinned -> Api.DsProofs -> IO [Text]
dsProofs st p _ = withMetrics st (.mempool) p.proofs.ids

-- | A double-spend proof of the pool, by its id or that of its transaction.
dsProof :: WebState -> Pinned -> Text -> IO A.Value
dsProof st p asked =
  withMetrics st (.mempool) $ do
    found <- p.proofs.proof (T.toLower asked)
    maybe (raise st ThingNotFound) return found
