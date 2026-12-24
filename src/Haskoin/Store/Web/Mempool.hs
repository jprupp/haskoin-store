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
module Haskoin.Store.Web.Mempool
  ( handleMempool,
    dsProofs,
    dsProof,
  )
where

import Control.Exception (throwIO)
import Data.Bytewise.Json qualified as A
import Data.Functor ((<&>))
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Store.Api.Mempool qualified as Api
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
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Haskoin.Transaction
import Warpy.Stream (Stream, streamOf, streamUntil)

-- | Handler for @GET \/mempool@: hashes of mempool transactions, newest
-- first. A page has the limits of every list of ids: @limit=0@, or one
-- above 'maxItemCount', is cut down to that maximum, and @offset@ stops
-- at 'maxOffset'. The pool has no @start@ to page from, so paging reaches
-- the first @maxItemCount + maxOffset@ transactions of it, 250,000
-- (@maxListItems@ and @maxListOffset@ of "Haskoin.Store.Web.State"); a store whose pool is larger is
-- built with larger constants. A long list is sent in pages, as they are
-- read.
handleMempool ::
  WebState n ->
  Pinned n ->
  GetMempool ->
  IO (Stream TxHash)
handleMempool st p (GetMempool limitM (OffsetParam o)) = do
  offset <- checkOffset st o
  p.query.getMempoolPages (Limits (validateLimit st.limits False limitM) offset Nothing) <&> \case
    Pages hs [] -> streamOf hs
    Pages hs more -> streamUntil (return (Just hs) : more)

-- | The ids of the double-spend proofs of the pool.
dsProofs :: WebState n -> Pinned n -> Api.DsProofs -> IO [Text]
dsProofs st p _ = withMetrics st (.mempool) p.proofs.ids

-- | A double-spend proof of the pool, by its id or that of its transaction.
dsProof :: WebState n -> Pinned n -> Text -> IO A.Value
dsProof st p asked =
  withMetrics st (.mempool) $ do
    found <- p.proofs.proof (T.toLower asked)
    maybe (throwIO ThingNotFound) return found
