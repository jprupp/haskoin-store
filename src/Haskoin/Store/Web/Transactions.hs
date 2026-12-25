-- |
-- Module      : Haskoin.Store.Web.Transactions
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The handlers of the endpoints of transactions
-- ("Haskoin.Store.Api.Transactions"), whose lists are read as they are
-- sent ("Haskoin.Store.Web.Pieces"), and the publication of a transaction
-- through the node ("Haskoin.Store.Web.Publish"), which they ask through
-- 'Haskoin.Store.Web.State.toNode' ("Haskoin.Store.Web.ToNode").
module Haskoin.Store.Web.Transactions
  ( handleTx,
    handleTxs,
    handleTxRaw,
    handleTxsRaw,
    namedTxs,
    getTxsBlock,
    handleTxsBlock,
    handleTxsBlockRaw,
    handleTxAfter,
    cbAfterHeight,
    mostAncestors,
    publishTx,
  )
where

import Control.Exception (throwIO)
import Control.Monad (foldM)
import Data.Containers.ListUtils (nubOrd)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Maybe (catMaybes)
import Data.Text qualified as T
import Haskoin (KnownChain, KnownNetwork)
import Haskoin.Address (Address)
import Haskoin.Block qualified as H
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
import Haskoin.Store.Web.Pieces (Sizes (..), named, namedEncoded)
import Haskoin.Store.Web.Publish qualified as Publish
import Haskoin.Store.Web.State
import Haskoin.Store.WebCommon
import Haskoin.Transaction
import Warpy (Stream, streamEncoded)

-- | Handler for @GET \/transaction\/:txid@: a transaction.
handleTx :: (KnownNetwork n) => WebState n -> Pinned n -> GetTx -> IO (Transaction n)
handleTx st p (GetTx txid) =
  withMetrics st (.tx) $
    C.getTransaction p.query txid >>= maybe (throwIO ThingNotFound) return

-- | Handler for @GET \/transactions?txids=…@: several transactions, each
-- once, read a few at a time as they are sent ('named'). One that is not
-- found is left out.
handleTxs ::
  (KnownNetwork n) =>
  WebState n ->
  Pinned n ->
  GetTxs ->
  IO (Stream (Transaction n))
handleTxs st p (GetTxs txids) = do
  checkNamed st "txids" (length txids)
  named namedSizes (fmap catMaybes . C.getTransactions p.query) (nubOrd txids)

-- | How many of the transactions that a client names are read at once. A
-- transaction can be large: of the lists asked for on mainnet, some have a
-- hundred whose JSON takes 700 kB each. So the first is sent as soon as it
-- is read, alone. A larger piece after it would hold more of them in memory,
-- and a smaller one would send fewer reads to the drive together; the pieces
-- that are read ahead use the other cores.
namedSizes :: Sizes
namedSizes = Sizes {first = 1, next = 4}

-- | The most transactions that a client names and gets as one body, not in
-- pieces: those of the first piece.
namedTxs :: Int
namedTxs = namedSizes.first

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

-- | Handler for @GET \/transactions\/raw?txids=…@: several transactions,
-- serialized, in pieces as 'handleTxs' has them. Their bytes go out as they
-- are read, as in 'handleTxsBlockRaw'.
handleTxsRaw ::
  (KnownChain n) =>
  WebState n ->
  Pinned n ->
  GetTxsRaw ->
  IO (Stream (Tx n))
handleTxsRaw st p (GetTxsRaw txids) = do
  checkNamed st "txids" (length txids)
  namedEncoded namedSizes known (nubOrd txids)
  where
    known = fmap (map (serialEncoded "transaction") . catMaybes) . p.query.getManyTxBytes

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
    GenericResult <$> cbAfterHeight p.query (saturate height.get) txid

-- | Whether an ancestor of a transaction, itself included, is a coinbase
-- after a height: 'Nothing' if one of them is unknown, or if the answer
-- takes more than 'mostAncestors' of them.
--
-- They are read a generation at a time, the parents of all the transactions
-- of the one before it, and a generation in pieces of 'pieceSize', each read
-- together. What is not after the height has no ancestor that is.
cbAfterHeight :: (KnownNetwork n) => StoreRead n -> H.BlockHeight -> TxHash -> IO (Maybe Bool)
cbAfterHeight q height txid = generation mostAncestors HashSet.empty [txid]
  where
    generation _ _ [] = return (Just False)
    generation left seen ids =
      pieces left HashSet.empty ids >>= \case
        Left answer -> return answer
        Right (left', parents) ->
          let seen' = HashSet.union seen (HashSet.fromList ids)
           in generation left' seen' (HashSet.toList (HashSet.difference parents seen'))
    pieces left parents [] = return (Right (left, parents))
    pieces 0 _ _ = return (Left Nothing)
    pieces left parents ids = do
      let (now, later) = splitAt (min left pieceSize) ids
      found <- C.getTransactions q now
      case foldM parentsOf parents found of
        Left answer -> return (Left answer)
        Right parents' -> pieces (left - length now) parents' later
    parentsOf parents = \case
      Nothing -> Left Nothing
      Just tx
        | not (after tx.block) -> Right parents
        | any isCoinbase tx.inputs -> Left (Just True)
        | otherwise -> Right (foldr (HashSet.insert . (.outpoint.hash)) parents tx.inputs)
    after = \case
      BlockRef h _ -> h > height
      MemRef _ -> True

-- | The most transactions that 'cbAfterHeight' reads for an answer.
mostAncestors :: Int
mostAncestors = 10000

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
