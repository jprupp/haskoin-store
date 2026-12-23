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
    refStream,
    unspentStream,
  )
where

import Control.Exception (throwIO)
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Builder.Extra qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.HashMap.Lazy qualified as HashMap
import Haskoin (Address, KnownNetwork, addrJson)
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
import Haskoin.Store.Database.RefPage (refAt, refCount, refJson, refPageList)
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Warpy.Stream (Encoded (..), Stream (..), defaultReadAhead, streamOf, streamUntil)

-- | Handler for @GET \/address\/:address\/transactions@: transactions of
-- an address, a long list in pages read as they are sent ('refStream').
handleAddrTxs ::
  WebState n ->
  Pinned n ->
  GetAddrTxs n ->
  IO (Stream TxRef)
handleAddrTxs st p (GetAddrTxs addr pLimits) =
  refStream <$> (p.query.addressesTxPages [addr] =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/address\/transactions?addresses=…@: transactions of several addresses.
handleAddrsTxs ::
  WebState n ->
  Pinned n ->
  GetAddrsTxs n ->
  IO (Stream TxRef)
handleAddrsTxs st p (GetAddrsTxs addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  refStream <$> (p.query.addressesTxPages addrs =<< paramToLimits st p False pLimits)

-- | The stream of transactions read in pages: in hand if the first page
-- holds them all, and else the pages, the first one read already. The JSON
-- of a page in arrays is written from them, with no value made for a
-- transaction ('refJson').
refStream :: RefPages -> Stream TxRef
refStream = \case
  RefLists (Pages xs []) -> streamOf xs
  RefLists (Pages xs more) -> streamUntil (return (Just xs) : more)
  RefArrays (Pages p []) -> streamOf (refPageList p)
  RefArrays (Pages p more) -> PagedEncoded defaultReadAhead (map (fmap (fmap encoded)) (return (Just p) : more))
  where
    encoded p = [Encoded {bytes = refJson p i, value = refAt p i} | i <- [0 .. refCount p - 1]]

-- | The stream of unspent outputs read in pages, in hand if the first page
-- holds them all. The pages after it are written as @encodedUnspents@.
unspentStream :: (KnownNetwork n) => Pages (Unspent n) -> Stream (Unspent n)
unspentStream = \case
  Pages xs [] -> streamOf xs
  Pages xs more -> PagedEncoded defaultReadAhead (map (fmap (fmap encodedUnspents)) (return (Just xs) : more))

-- | Unspent outputs with their JSON, with that of an address made once for
-- all the outputs of it in the list ('unspentJsonWith') and not once for
-- each: it is a fifth of the work of an output. The outputs of several
-- addresses come mixed, so the JSON of each is kept; those of one address
-- come in a row, where the last one is at hand.
encodedUnspents :: forall n. (KnownNetwork n) => [Unspent n] -> [Encoded (Unspent n)]
encodedUnspents = go Nothing HashMap.empty
  where
    go ::
      Maybe (Address n, BB.Builder) ->
      HashMap.HashMap (Address n) BB.Builder ->
      [Unspent n] ->
      [Encoded (Unspent n)]
    go _ _ [] = []
    go before made (u : us) = case u.address of
      Nothing -> with (BB.byteString "null") : go before made us
      Just a
        | Just (b, json) <- before, a == b -> with json : go before made us
        | Just json <- HashMap.lookup a made -> with json : go (Just (a, json)) made us
        -- the first output of an address is written as usual, and the bytes
        -- for the rest are made only if there is another
        | json <- addressJson a -> with (addrJson a) : go (Just (a, json)) (HashMap.insert a json made) us
      where
        with json = Encoded {bytes = unspentJsonWith json u, value = u}
    addressJson =
      BB.byteString
        . BL.toStrict
        . BB.toLazyByteStringWith (BB.untrimmedStrategy 128 BB.smallChunkSize) BL.empty
        . addrJson

-- | Handler for @GET \/address\/:address\/transactions\/full@: full
-- transactions of an address, in pieces. Which transactions they are is
-- read at once; their bodies are read piece by piece.
handleAddrTxsFull ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrTxsFull n ->
  IO [(Int, IO [Transaction n])]
handleAddrTxsFull st p (GetAddrTxsFull addr pLimits) = do
  txs <- p.query.getAddressTxs addr =<< paramToLimits st p True pLimits
  return (transactionPieces p.query (map (.txid) txs))

-- | Handler for @GET \/address\/transactions\/full?addresses=…@: full
-- transactions of several addresses, in pieces.
handleAddrsTxsFull ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrsTxsFull n ->
  IO [(Int, IO [Transaction n])]
handleAddrsTxsFull st p (GetAddrsTxsFull addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  txs <- p.query.getAddressesTxs addrs =<< paramToLimits st p True pLimits
  return (transactionPieces p.query (map (.txid) txs))

-- | Handler for @GET \/address\/:address\/balance@: balance of an address.
handleAddrBalance :: WebState n -> Pinned n -> GetAddrBalance n -> IO (Balance n)
handleAddrBalance st p (GetAddrBalance addr) =
  withMetrics st (.addressBalance) $ C.getDefaultBalance p.query addr

-- | Handler for @GET \/address\/balances?addresses=…@: balances of several addresses.
handleAddrsBalance ::
  WebState n ->
  Pinned n ->
  GetAddrsBalance n ->
  IO [Balance n]
handleAddrsBalance st p (GetAddrsBalance addrs) =
  withMetrics st (.addressBalance) $ checkNamed st "addresses" (length addrs) >> p.query.getBalances addrs

-- | Handler for @GET \/address\/:address\/unspent@: unspent outputs of an address.
handleAddrUnspent ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrUnspent n ->
  IO (Stream (Unspent n))
handleAddrUnspent st p (GetAddrUnspent addr pLimits) =
  unspentStream <$> (p.query.addressesUnspentPages [addr] =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/address\/unspent?addresses=…@: unspent outputs of several addresses.
handleAddrsUnspent ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrsUnspent n ->
  IO (Stream (Unspent n))
handleAddrsUnspent st p (GetAddrsUnspent addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  unspentStream <$> (p.query.addressesUnspentPages addrs =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/address\/:address\/tokens@: the token balances of an
-- address, one per category (CashTokens). Empty on Bitcoin.
handleAddrTokens :: WebState n -> Pinned n -> GetAddrTokens n -> IO [TokenBalance n]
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
handleTokenHolders :: WebState n -> Pinned n -> GetTokenHolders -> IO [TokenBalance n]
handleTokenHolders st p (GetTokenHolders category limit offset) =
  withMetrics st (.addressBalance) $ do
    limits <- paramToLimits st p False (LimitsParam limit offset Nothing)
    let most = st.limits.maxOffset + st.limits.maxItemCount
    p.query.getTokenHolders category most limits >>= \case
      Just page -> return page
      Nothing ->
        throwIO . UserError $
          unwords
            [ "holders: this page needs more than",
              show most,
              "records of the addresses that hold or once held the category"
            ]

-- | Handler for @GET \/token\/:category\/unspent@: unspent outputs that
-- hold tokens of a category, newest first.
handleTokenUnspent :: WebState n -> Pinned n -> GetTokenUnspent -> IO [Unspent n]
handleTokenUnspent st p (GetTokenUnspent category pLimits) =
  withMetrics st (.addressUnspent) $
    p.query.getTokenUnspents category =<< paramToLimits st p False pLimits

-- | Handler for @GET \/token\/:category\/transactions@: transactions that
-- moved tokens of a category, newest first.
handleTokenTxs :: WebState n -> Pinned n -> GetTokenTxs -> IO [TxRef]
handleTokenTxs st p (GetTokenTxs category pLimits) =
  withMetrics st (.addressTx) $
    p.query.getTokenTxs category =<< paramToLimits st p False pLimits
