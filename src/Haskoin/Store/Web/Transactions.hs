-- |
-- Module      : Haskoin.Store.Web.Transactions
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of transactions
-- ("Haskoin.Store.Api.Transactions"), and the publication of a transaction
-- through the node ("Haskoin.Store.Web.Publish"), which they ask through
-- 'Haskoin.Store.Web.State.toNode' ("Haskoin.Store.Web.ToNode").
module Haskoin.Store.Web.Transactions
  ( handleTx,
    handleTxs,
    handleTxRaw,
    handleTxsRaw,
    getTxsBlock,
    handleTxsBlock,
    handleTxsBlockRaw,
    handleTxAfter,
    publishTx,
  )
where

import Control.Exception (throwIO)
import Data.Aeson.Encoding (fromEncoding)
import Data.ByteString.Builder qualified as Builder
import Data.ByteString.Lazy qualified as L
import Data.Containers.ListUtils (nubOrd)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Maybe (catMaybes)
import Data.Text qualified as T
import Haskoin (KnownChain, KnownNetwork)
import Haskoin.Address (Address)
import Haskoin.Block qualified as H
import Haskoin.Store.Api.Json (transactionJson)
import Haskoin.Store.Api.Transactions qualified as Api
import Haskoin.Store.BlockHead (BlockHead)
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
import Haskoin.Store.Log (logAt, withSource)
import Haskoin.Store.Web.Exposure (exposureText, parentIds, toRead, verdict)
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Haskoin.Transaction
import Warpy (Stream, streamEncoded, streamOf)
import Warpy.Json (Json (encode), decodeJson)

-- | Handler for @GET \/transaction\/:txid@: a transaction.
handleTx :: (KnownNetwork n) => WebState n -> Pinned n -> GetTx -> IO (Transaction n)
handleTx st p (GetTx txid) =
  withMetrics st (.tx) $
    C.getTransaction p.query txid >>= maybe (throwIO ThingNotFound) return

-- | Handler for @GET \/transactions?txids=…@: several transactions. The
-- client names them, so they are all read before the answer begins. Each of
-- a list that is shared between cores is encoded where it is read, and only
-- its JSON is kept ('getTransactionsWith').
--
-- A list too short to be shared goes out as one body. Encoded as it is
-- read it would go out as a stream ('encodedList'), and the compressor
-- makes room for a stream of any length, 132 kB with zstd, for an answer
-- of one or two ("Warpy.Compression").
handleTxs ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetTxs ->
  IO (Stream (Transaction n))
handleTxs st p (GetTxs txids) = do
  checkNamed st "txids" (length txids)
  if length ids < fewestShared
    then streamOf . catMaybes <$> C.getTransactions p.query ids
    else encodedList valueOf <$> p.query.getTransactionsWith jsonOf ids
  where
    ids = nubOrd txids
    jsonOf t = sizedBytes (jsonRoom t) (fromEncoding (transactionJson.encode t))
    valueOf json =
      either (error . ("The JSON of a transaction does not decode: " <>) . T.unpack) id $
        decodeJson transactionJson (L.fromStrict json)

-- | About the most bytes that the JSON of a transaction takes: its own
-- bytes in hexadecimal, and the names, numbers, ids and addresses of the
-- transaction, of each input and of each output. All 12,575 transactions of
-- the blocks that this was fitted to take less; a long script that an input
-- spends, or the data of a token, can take more ('sizedBytes').
jsonRoom :: Transaction n -> Int
jsonRoom t = 2 * fromIntegral t.size + 300 + 330 * length t.inputs + 200 * length t.outputs

-- | Handler for @GET \/transaction\/:txid\/raw@: a transaction, serialized.
handleTxRaw ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetTxRaw ->
  IO (RawResult (Tx n))
handleTxRaw _ p (GetTxRaw txid) =
  p.query.getManyTxBytes [txid] >>= \case
    [Just bytes] -> RawResult <$> decodedOf "transaction" bytes
    _ -> throwIO ThingNotFound

-- | Handler for @GET \/transactions\/raw?txids=…@: several transactions, serialized. The client names
-- them, so they are all read before the answer begins, as 'handleTxs' does.
handleTxsRaw ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetTxsRaw ->
  IO (Stream (Tx n))
handleTxsRaw st p (GetTxsRaw txids) = do
  checkNamed st "txids" (length txids)
  found <- p.query.getTxBytesWith (strictBytes . quotedHex) (nubOrd txids)
  return (streamEncoded [return [serialEncodedAs "transaction" (Builder.byteString json) bytes | (bytes, json) <- found]])

-- | A block by hash, without the ids of its transactions, which its
-- pages read. Responds with an error if not found.
getTxsBlock :: Pinned n -> H.BlockHash -> IO BlockHead
getTxsBlock p h = p.query.getBlockHead h >>= maybe (throwIO ThingNotFound) return

-- | Handler for @GET \/transactions\/block\/:block@: the transactions of a block, in pieces.
--
-- = A page at a time
--
-- Each piece reads on in the records of the block in the node's files,
-- where the piece before it stopped, which gives its transactions with the
-- outputs that they spend, and the spenders of their outputs
-- ('getBlockTransactions'). What a piece holds is its own transactions and
-- a slice of the records, whatever the size of the block.
handleTxsBlock :: WebState n -> Pinned n -> GetTxsBlock -> IO [(Int, IO [Transaction n])]
handleTxsBlock _ p (GetTxsBlock h) = p.query.getBlockTransactions pieceSize =<< getTxsBlock p h

-- | Handler for @GET \/transactions\/block\/:block\/raw@: the transactions of a block, serialized, in pieces.
-- Each piece reads on in the record of the block, where the piece before
-- it stopped ('getBlockTxBytes'), as 'handleTxsBlock' does. The bytes of
-- each transaction go out as they are read, in hexadecimal, never decoded
-- ('serialEncoded').
handleTxsBlockRaw :: (KnownChain n) => WebState n -> Pinned n -> GetTxsBlockRaw -> IO (Stream (Tx n))
handleTxsBlockRaw _ p (GetTxsBlockRaw h) =
  streamEncoded . map (fmap (map (serialEncoded "transaction")) . snd)
    <$> (p.query.getBlockTxBytes pieceSize =<< getTxsBlock p h)

-- | Handler for @GET \/transaction\/:txid\/after\/:height@: whether any ancestor
-- of a transaction is a coinbase confirmed after a height.
handleTxAfter ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetTxAfter ->
  IO (GenericResult (Maybe Bool))
handleTxAfter st p (GetTxAfter txid height) =
  withMetrics st (.txAfter) $
    GenericResult . fst <$> (cbAfterHeight p.query (saturate height.get) txid)

-- | Check if any of the ancestors of this transaction is a coinbase after the
-- specified height. Returns 'Nothing' if answer cannot be computed before
-- hitting limits.
cbAfterHeight ::
  (KnownNetwork n) =>
  StoreRead n ->
  H.BlockHeight ->
  TxHash ->
  IO (Maybe Bool, Int)
cbAfterHeight q height txid =
  inputs n HashSet.empty HashSet.empty [txid]
  where
    n = 10000
    inputs 0 _ _ [] = return (Nothing, 10000)
    inputs i is ns [] =
      let is' = HashSet.union is ns
          ns' = HashSet.empty
          ts = HashSet.toList (HashSet.difference ns is)
       in case ts of
            [] -> return (Just False, n - i)
            _ -> inputs i is' ns' ts
    inputs i is ns (t : ts) =
      C.getTransaction q t >>= \case
        Nothing -> return (Nothing, n - i)
        Just tx
          | height_check tx ->
              if cb_check tx
                then return (Just True, n - i + 1)
                else
                  let ns' = HashSet.union (ins tx) ns
                   in inputs (i - 1) is ns' ts
          | otherwise -> inputs (i - 1) is ns ts
    cb_check = any isCoinbase . (.inputs)
    ins = HashSet.fromList . map (.outpoint.hash) . (.inputs)
    height_check tx =
      case tx.block of
        BlockRef h _ -> h > height
        MemRef _ -> True

-- | Publish a transaction: 'Haskoin.Store.Api.Transactions.Published' without a message if the store
-- has it in a block, with what the store says if a node took it, and
-- @checked@ when the rules of "Haskoin.Store.Web.Exposure" ran
-- (@protect=true@, for a transaction that the store did not have).
publishTx :: (KnownNetwork n) => WebState n -> Pinned n -> PostTx n -> IO Api.Published
publishTx st p (PostTxWith tx protection) =
  withMetrics st (.txPost) $ do
    mapM_ (checkExempt . length) protection
    Publish.publish (publishing st p protection) tx >>= \case
      Publish.InBlock c -> return (Api.Published txid Nothing (c == Publish.Checked))
      Publish.ToNode c ->
        return (Api.Published txid (Just "A full node took the transaction.") (c == Publish.Checked))
      Publish.Refused why ->
        throwIO (UserError ("A node refused the transaction: " <> T.unpack why))
      Publish.NodeDown -> throwIO ServerError
      Publish.Exposed e -> throwIO (KeyExposure (T.unpack (exposureText e)))
  where
    txid = txHash tx
    checkExempt n
      | n <= maxExempt = return ()
      | otherwise = throwIO . UserError $ "exempt exceeded: " <> show n <> " > " <> show maxExempt

-- | The most addresses in @exempt@: a list of 500 of the longest addresses
-- is some 31 KB of the query string, which fits in the head of a request
-- that the web server takes (50 KiB) with room for the rest.
maxExempt :: Int
maxExempt = 500

-- | What "Haskoin.Store.Web.Publish" needs, for a request.
--
-- The node is asked through the t'Once' of the request, with the verdict
-- of the rules: a request answered again gives the node nothing more, and
-- has what was decided the first time. How to ask it ('toNode') is all
-- that the handler has of the node.
--
-- With protection, the rules read the parents of the inputs and the
-- balances of the addresses, both in the view of the request, and both
-- capped by the limit on full lists; they read nothing once the request
-- has decided, when its t'Once' has ended ('onceEnded').
publishing :: (KnownNetwork n) => WebState n -> Pinned n -> Maybe [Address n] -> Publish.Publishing n
publishing st p protection =
  Publish.Publishing
    { direct = st.toNode,
      holds = fmap heldOf . p.query.getTxData,
      judge = maybe (const (return Publish.Unjudged)) judged protection,
      decide = once p.effect,
      decided = onceEnded p.effect,
      note = \level -> logAt level (withSource "Publish" logger)
    }
  where
    logger = st.logger
    net = st.net
    judged exempt tx = do
      checkNamed st "inputs" (length tx.inputs)
      let ids = parentIds tx
      found <- p.query.getManyTxData ids
      let parents = HashMap.fromList [(h, td) | (h, Just td) <- zip ids found, not td.deleted]
      case toRead net exempt tx parents of
        Left e -> return (Publish.Exposes e)
        Right addrs -> do
          checkNamed st "addresses" (length addrs)
          balances <- p.query.getBalances addrs
          let byAddress = HashMap.fromList [(b.address, b) | b <- balances]
          case verdict net exempt tx parents byAddress of
            Left why -> throwIO (userError ("The rules of protection: " <> why))
            Right Nothing -> return Publish.Passed
            Right (Just e) -> return (Publish.Exposes e)
    heldOf = \case
      Just td
        | td.deleted -> Publish.Absent
        | confirmed td.block -> Publish.Confirmed
        | otherwise -> Publish.Pending
      Nothing -> Publish.Absent
