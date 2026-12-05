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
    getActiveBlock,
    getActiveTxData,
    getDefaultBalance,
    getNumTransaction,
    getTransaction,
    getTransactions,
  )
import Haskoin.Store.Data
import Haskoin.Store.Fleet.Member (memberProof, memberProofIds)
import Haskoin.Store.Fleet.Proofs (proofValue)
import Haskoin.Store.Manager
import Haskoin.Store.WebCommon
-- the endpoints of the API as values of warpy, and their server
import Haskoin.Store.Api.Mempool qualified as Api
import Haskoin.Transaction

import Haskoin.Store.Web.State

-- | Handler for @GET \/mempool@: hashes of mempool transactions, newest
-- first. A page has the limits of every list of ids: @limit=0@, or one
-- above 'maxItemCount', is cut down to that maximum, and @offset@ stops
-- at 'maxOffset'. The pool has no @start@ to page from, so paging reaches
-- the first @maxItemCount + maxOffset@ transactions of it, 250,000 with
-- the defaults; a store whose pool is larger raises either setting, or
-- sets one to 0, no limit.
handleMempool ::
  WebState ->
  GetMempool ->
  IO [TxHash]
handleMempool st (GetMempool limitM (OffsetParam o)) =
  withMetrics st (.mempool) $ do
    offset <- checkOffset st o
    let l = Limits (validateLimit st.config.limits False limitM) offset Nothing
    map snd <$> st.query.getMempoolPage l

-- | The ids of the double-spend proofs of the pool.
dsProofs :: WebState -> Api.DsProofs -> IO [Text]
dsProofs st _ = withMetrics st (.mempool) $ maybe (return []) memberProofIds st.config.store.fleet

-- | A double-spend proof of the pool, by its id or that of its transaction.
dsProof :: WebState -> Text -> IO A.Value
dsProof st asked =
  withMetrics st (.mempool) $ do
    let i = T.toLower asked
    found <- maybe (return Nothing) (`memberProof` i) st.config.store.fleet
    maybe (raise st ThingNotFound) (return . proofValue) found
