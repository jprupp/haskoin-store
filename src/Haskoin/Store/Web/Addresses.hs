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
-- the lists in pieces read as they are sent. A request that names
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
    mixedUnspentJson,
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
import Haskoin.Store.Database.RefPage (refAt, refCount, refJson)
import Haskoin.Store.Web.Pieces (evenly, named, pagesStream)
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Warpy.Stream (Encoded (..), Stream (..), defaultReadAhead, streamOf, streamOfEncoded, streamUntil)

-- | Handler for @GET \/address\/:address\/transactions@: transactions of
-- an address, a long list in pages read as they are sent ('refStream').
handleAddrTxs ::
  WebState n ->
  Pinned n ->
  GetAddrTxs n ->
  IO (Stream TxRef)
handleAddrTxs st p (GetAddrTxs addr pLimits) =
  refStream <$> (p.query.addressesTxPages pageItems [addr] =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/address\/transactions?addresses=…@: transactions of several addresses.
handleAddrsTxs ::
  WebState n ->
  Pinned n ->
  GetAddrsTxs n ->
  IO (Stream TxRef)
handleAddrsTxs st p (GetAddrsTxs addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  refStream <$> (p.query.addressesTxPages pageItems addrs =<< paramToLimits st p False pLimits)

-- | The stream of transactions read in pages: in hand if the first page
-- holds them all, and else the pages, the first one read already. The JSON
-- of a page in arrays is written from them, with no value made for a
-- transaction ('refJson').
refStream :: RefPages -> Stream TxRef
refStream = \case
  RefLists (Pages xs []) -> streamOf xs
  RefLists (Pages xs more) -> streamUntil (return (Just xs) : more)
  RefArrays (Pages p []) -> streamOfEncoded (encoded p)
  RefArrays (Pages p more) -> PagedEncoded defaultReadAhead (map (fmap (fmap encoded)) (return (Just p) : more))
  where
    encoded p = [Encoded {bytes = refJson p i, value = refAt p i} | i <- [0 .. refCount p - 1]]

-- | The stream of unspent outputs read in pages, in hand if the first page
-- holds them all, given what writes the JSON of each output of a page: the
-- text of an address is a fifth of the work of an output, and is made once
-- for its outputs in a page, by 'unspentJsonList' if they come in a row, as
-- those of one address do, and by 'mixedUnspentJson' if not.
unspentStream :: ([Unspent n] -> [BB.Builder]) -> Pages (Unspent n) -> Stream (Unspent n)
unspentStream write = \case
  Pages xs [] -> streamOfEncoded (encoded xs)
  Pages xs more -> PagedEncoded defaultReadAhead (map (fmap (fmap encoded)) (return (Just xs) : more))
  where
    encoded us = zipWith (\bytes value -> Encoded {bytes, value}) (write us) us

-- | The JSON of each unspent output of a list whose addresses come mixed, as
-- those of several addresses do, given what writes the JSON of an address
-- ('addrJson'). That is asked for twice at most for each address, however
-- many outputs the address has: its first output is written as any other, and
-- the bytes for the rest are made only if there is another.
mixedUnspentJson :: forall n. (KnownNetwork n) => (Address n -> BB.Builder) -> [Unspent n] -> [BB.Builder]
mixedUnspentJson write = go HashMap.empty
  where
    go :: HashMap.HashMap (Address n) BB.Builder -> [Unspent n] -> [BB.Builder]
    go _ [] = []
    go made (u : us) = case u.address of
      Nothing -> unspentJsonWith (BB.byteString "null") u : go made us
      Just a -> case HashMap.lookup a made of
        Just json -> unspentJsonWith json u : go made us
        Nothing -> unspentJsonWith (write a) u : go (HashMap.insert a (inBytes (write a)) made) us
    inBytes =
      BB.byteString
        . BL.toStrict
        . BB.toLazyByteStringWith (BB.untrimmedStrategy 128 BB.smallChunkSize) BL.empty

-- | Handler for @GET \/address\/:address\/transactions\/full@: full
-- transactions of an address. Which transactions they are, and what is in
-- them, are read as they are sent ('transactionStream').
handleAddrTxsFull ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrTxsFull n ->
  IO (Stream (Transaction n))
handleAddrTxsFull st p (GetAddrTxsFull addr pLimits) = do
  txs <- p.query.addressesTxPages pieceSize [addr] =<< paramToLimits st p True pLimits
  return (transactionStream p.query txs)

-- | Handler for @GET \/address\/transactions\/full?addresses=…@: full
-- transactions of several addresses, read as they are sent.
handleAddrsTxsFull ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrsTxsFull n ->
  IO (Stream (Transaction n))
handleAddrsTxsFull st p (GetAddrsTxsFull addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  txs <- p.query.addressesTxPages pieceSize addrs =<< paramToLimits st p True pLimits
  return (transactionStream p.query txs)

-- | Handler for @GET \/address\/:address\/balance@: balance of an address.
handleAddrBalance :: WebState n -> Pinned n -> GetAddrBalance n -> IO (Balance n)
handleAddrBalance st p (GetAddrBalance addr) =
  withMetrics st (.addressBalance) $ C.getDefaultBalance p.query addr

-- | Handler for @GET \/address\/balances?addresses=…@: balances of
-- several addresses, in pieces read as they are sent.
handleAddrsBalance ::
  WebState n ->
  Pinned n ->
  GetAddrsBalance n ->
  IO (Stream (Balance n))
handleAddrsBalance st p (GetAddrsBalance addrs) = do
  checkNamed st "addresses" (length addrs)
  named (evenly pieceSize) p.query.getBalances addrs

-- | Handler for @GET \/address\/:address\/unspent@: unspent outputs of an address.
handleAddrUnspent ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrUnspent n ->
  IO (Stream (Unspent n))
handleAddrUnspent st p (GetAddrUnspent addr pLimits) =
  unspentStream unspentJsonList <$> (p.query.addressesUnspentPages [addr] =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/address\/unspent?addresses=…@: unspent outputs of several addresses.
handleAddrsUnspent ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetAddrsUnspent n ->
  IO (Stream (Unspent n))
handleAddrsUnspent st p (GetAddrsUnspent addrs pLimits) = do
  checkNamed st "addresses" (length addrs)
  unspentStream (mixedUnspentJson addrJson)
    <$> (p.query.addressesUnspentPages addrs =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/address\/:address\/tokens@: the token balances of an
-- address, one per category (CashTokens). Empty on Bitcoin.
handleAddrTokens :: WebState n -> Pinned n -> GetAddrTokens n -> IO (Stream (TokenBalance n))
handleAddrTokens _ p (GetAddrTokens addr) = pagesStream <$> p.query.getAddressTokens addr

-- | Handler for @GET \/token\/:category\/holders@: the token balances of
-- the addresses that hold something of a category now, in the order of
-- the addresses' bytes. The database keeps a record for every address
-- that ever held the category, so a page that passes records of past
-- holders reads more than it lists. It reads at most as many records as
-- the largest offset and the largest page together (250,000): a category
-- without past holders never reaches it. A page that needs more is
-- refused with a 400 that says so, rather than cut short, which a client
-- would take for the end of the list. That is known only once the page is
-- read, so the page is read whole before the answer begins: it is the one
-- list of tokens that is not sent as it is read.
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
handleTokenUnspent :: WebState n -> Pinned n -> GetTokenUnspent -> IO (Stream (Unspent n))
handleTokenUnspent st p (GetTokenUnspent category pLimits) =
  pagesStream <$> (p.query.getTokenUnspents category =<< paramToLimits st p False pLimits)

-- | Handler for @GET \/token\/:category\/transactions@: transactions that
-- moved tokens of a category, newest first.
handleTokenTxs :: WebState n -> Pinned n -> GetTokenTxs -> IO (Stream TxRef)
handleTokenTxs st p (GetTokenTxs category pLimits) =
  pagesStream <$> (p.query.getTokenTxs category =<< paramToLimits st p False pLimits)
