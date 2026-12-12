{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Common
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Interfaces shared by every part of the store.
--
-- t'StoreRead' is the queries that the web server asks about blocks,
-- transactions, addresses and extended public keys, as a record of functions
-- in 'IO': "Haskoin.Store.Database.Query.Pooled" gives them for the RocksDB
-- database with the fleet's pool on top, and the web server puts the cache
-- of xpubs in front of some.
--
-- This module also has helpers for pagination (the type t'Limits'), for deriving
-- addresses from extended public keys ('scanXPubBals'), for the order of
-- transactions and outputs ('txRefKey', 'unspentKey'), and for merging sorted
-- streams.
--
-- = Why pages start at a transaction
--
-- Paging by offset alone gets slower the deeper you go, because the store must
-- read and drop every result before the page, and it shifts when new
-- transactions arrive. 'Start' lets a client continue from the last transaction
-- it saw: the store seeks straight to it, and new arrivals do not move the page.
module Haskoin.Store.Common
  ( Limits (..),
    Limit,
    DeriveAddr,
    Start (..),
    StoreRead (..),
    StoreEvent (..),
    notDeleted,
    getDefaultBalance,
    getTransaction,
    getTransactions,
    blockTxPieces,
    blockBytePieces,
    sharesCoinbaseId,
    getNumTransaction,
    chainOf,
    blockAtOrAfter,
    blockAtOrBefore,
    blockAtOrAfterMTP,
    mainBlockTime,
    nextSubsidy,
    xPubSummary,
    xPubTxCount,
    distinctTxCount,
    xPubDistinctTxCount,
    deriveAddresses,
    deriveFunction,
    networkDerive,
    networkXPubSpec,
    childKey,
    xPubDerivable,
    scanXPubBals,
    scanXPubWith,
    txRefKey,
    unspentKey,
    deOffset,
    applyLimitsC,
    sortTxs,
    sortTxsWith,
    nub',
    streamThings,
    joinDescStreams,
    mergeDescGroups,
    mergeDescBounded,
    joinDescBounded,
    loopForever,
  )
where

import Conduit
  ( ConduitT,
    await,
    dropC,
    lift,
    mapC,
    sealConduitT,
    takeC,
    yield,
    ($$++),
  )
import Control.Exception (throwIO)
import Control.Monad (foldM, unless, when)
import Data.ByteString (ByteString)
import Data.Default (Default (..))
import Data.Graph qualified as G
import Data.HashMap.Strict qualified as M
import Data.HashSet qualified as H
import Data.Hashable (Hashable)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, listToMaybe, mapMaybe, maybeToList)
import Data.Ord (Down (..))
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..), headerChainView)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    DeriveType (..),
    Spender,
    TokenBalance (..),
    Transaction (..),
    TxData (..),
    TxRef (..),
    UnixTime,
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    XPubSummary (..),
    XPubUnspent (..),
    nullBalance,
    toTransaction,
    toTransactionWithId,
    zeroBalance,
  )
import Haskoin.Store.Web.Pieces (pageSpans)

-- | The address of one kind of an extended public key: of its own public
-- key, which is the key of a child when the child is derived first
-- ('childKey'). The derivation of the child, which can fail, is apart.
--
-- 'Nothing' where the kind has no address for the key: a Taproot output key
-- that BIP 341 cannot make from it, about once in 2^128 keys
-- ('xPubTaprootAddr'). The index of such a key is left out, as an index
-- whose child BIP 32 calls invalid is ('deriveAddresses'): no address of
-- another kind stands in for it, which the wallet would never use.
type DeriveAddr = XPubKey -> Maybe Address

-- | Number of items to skip.
type Offset = Word32

-- | Maximum number of items to return; @0@ means no limit.
type Limit = Word32

-- | Where a page of results ordered from newest to oldest starts.
data Start
  = -- | at this transaction; for an unconfirmed transaction, at the time it
    -- entered the mempool, and for a confirmed one, at its position in the
    -- chain
    AtTx !TxHash
  | -- | at the last transaction confirmed at or below this block height.
    -- Nothing of the mempool is in the page, not even when the height is
    -- above the best block
    AtBlock !BlockHeight
  deriving (Eq, Show)

-- | Pagination of a query. Results are ordered from newest to oldest. The
-- 'start' is applied first, then the 'offset', then the 'limit'.
data Limits = Limits
  { -- | maximum number of results; @0@ for no limit
    limit :: !Word32,
    -- | number of results to skip after the start
    offset :: !Word32,
    -- | where to start, or from the newest result if 'Nothing'
    start :: !(Maybe Start)
  }
  deriving (Eq, Show)

-- | No limit, no offset, start from the newest result.
defaultLimits :: Limits
defaultLimits = Limits {limit = 0, offset = 0, start = Nothing}

instance Default Limits where
  def = defaultLimits

-- | The queries that the web server answers with, as plain functions in
-- 'IO'. "Haskoin.Store.Database.Query.Pooled" gives them for the chain
-- with the fleet's pool on top ('Haskoin.Store.Database.Query.Pooled.pooledRead');
-- the fleet's member puts the balances of xpubs, read once, in front of some of them ('Haskoin.Store.Fleet.Member.fleetQuery').
--
-- A record of functions rather than a class: a class needs a monad to pick
-- its instance, and the store has no monads of its own to pick it with, only
-- 'IO'. The record makes the source of every answer an ordinary value that
-- can be passed around and replaced, as the pool and the balances of xpubs do.
data StoreRead = StoreRead
  { -- | network the store indexes
    net :: !Network,
    -- | hash of the best block imported, or 'Nothing' if none yet
    getBestBlock :: IO (Maybe BlockHash),
    -- | hashes of all blocks imported at a height, side chains included
    getBlocksAtHeight :: BlockHeight -> IO [BlockHash],
    -- | data of a block imported in the past, whether still in the main
    -- chain or not; check 'Haskoin.Store.Data.main' to know. It has the
    -- ids of all its transactions: an answer that lists them reads them a
    -- page at a time instead ('getBlockHead', 'getBlockTxIds')
    getBlock :: BlockHash -> IO (Maybe BlockData),
    -- | a block as 'getBlock' gives it, without the ids of its
    -- transactions, and with how many it has
    getBlockHead :: BlockHash -> IO (Maybe BlockHead),
    -- | the ids of the transactions of a block, in its order, in pages of
    -- the size given: one action a page, which reads only the ids of its
    -- page. The actions are independent of each other
    getBlockTxIds :: Int -> BlockHead -> [IO [TxHash]],
    -- | data of a transaction that is confirmed or in the mempool. One
    -- that was deleted is not returned, here or by the two queries below;
    -- see 'notDeleted'
    getTxData :: TxHash -> IO (Maybe TxData),
    -- | data of many transactions, in the order of their hashes, read
    -- together
    getManyTxData :: [TxHash] -> IO [Maybe TxData],
    -- | many transactions as stored, in the format of the network, in the
    -- order of their hashes, read together, and left out where
    -- 'getManyTxData' leaves them out. Nothing of them is decoded, and the
    -- spenders of their outputs are not read: this is for raw answers
    getManyTxBytes :: [TxHash] -> IO [Maybe ByteString],
    -- | a block as the bytes of the network, as the block files of the
    -- store hold it, if they do ("Haskoin.Store.BlockFiles"), in slices
    -- of 256 KiB in their order, for raw answers: the first read when
    -- the outer action runs, each other when its own action runs
    -- ('Haskoin.Store.Database.BlockPages.blockSlices')
    getBlockSlices :: BlockHash -> IO (Maybe [IO ByteString]),
    -- | the transactions of a block, in its order, in pieces of at most
    -- the size given, each with how many it has, for an answer written
    -- as it is read ("Haskoin.Store.Web.Pieces"). A piece leaves out what
    -- 'getTransactions' leaves out. The outer action does what has to be
    -- done before the first piece: the first read of the block from the
    -- node's files ('blockTxPieces' says when a store reads by key). Read
    -- from the files, each piece reads on where the one before it stopped,
    -- so the pieces must be started in their order, each once
    -- ("Haskoin.Store.Database.BlockPages")
    getBlockTransactions :: Int -> BlockHead -> IO [(Int, IO [Transaction])],
    -- | the transactions of a block as stored, in the format of the
    -- network, in pieces as 'getBlockTransactions' has them, each
    -- leaving out what 'getManyTxBytes' leaves out
    getBlockTxBytes :: Int -> BlockHead -> IO [(Int, IO [ByteString])],
    -- | transaction input that spends an output, if it is spent
    getSpender :: OutPoint -> IO (Maybe Spender),
    -- | balance of an address, or 'Nothing' if it was never used
    getBalance :: Address -> IO (Maybe Balance),
    -- | unspent output, or 'Nothing' if it does not exist or is spent
    getUnspent :: OutPoint -> IO (Maybe Unspent),
    -- | whole mempool, newest first
    getMempool :: IO [(UnixTime, TxHash)],
    -- | page of the mempool, newest first, from the offset and limit of the
    -- t'Limits'; its start is ignored
    getMempoolPage :: Limits -> IO [(UnixTime, TxHash)],
    -- | transactions involving any of the addresses, newest first, without
    -- duplicates
    getAddressesTxs :: [Address] -> Limits -> IO [TxRef],
    -- | unspent outputs of any of the addresses, newest first
    getAddressesUnspents :: [Address] -> Limits -> IO [Unspent],
    -- | unused addresses to look at for an extended public key with no
    -- transactions yet
    initialGap :: !Word32,
    -- | consecutive unused addresses after which derivation of an extended
    -- public key stops
    maxGap :: !Word32,
    -- | transactions whose hash, read as a number, matches the short
    -- identifier of the Blockchain.info compatible API; there may be more
    -- than one
    getNumTxData :: Word64 -> IO [TxData],
    -- | balances of the addresses, in the same order; addresses never used
    -- get a zero balance
    getBalances :: [Address] -> IO [Balance],
    -- | transactions involving an address, newest first
    getAddressTxs :: Address -> Limits -> IO [TxRef],
    -- | unspent outputs of an address, newest first
    getAddressUnspents :: Address -> Limits -> IO [Unspent],
    -- | balances of the used addresses of an extended public key, with
    -- their derivation paths
    xPubBals :: XPubSpec -> IO [XPubBal],
    -- | unspent outputs of an extended public key, newest first, given its
    -- balances from 'xPubBals'
    xPubUnspents :: XPubSpec -> [XPubBal] -> Limits -> IO [XPubUnspent],
    -- | transactions of an extended public key, newest first, given its
    -- balances from 'xPubBals'
    xPubTxs :: XPubSpec -> [XPubBal] -> Limits -> IO [TxRef],
    -- | number of distinct transactions of a set of addresses, counted
    -- without reading them: the chain's and the pool's
    getAddressesTxCount :: [Address] -> IO Word32,
    -- | the token balances of an address, one per category (CashTokens)
    getAddressTokens :: Address -> IO [TokenBalance],
    -- | the holders of a category now, one token balance per address, in
    -- the order of the addresses' bytes: those that hold fungible tokens
    -- or a non-fungible token of it, in the chain or in the mempool. The
    -- offset and the limit count holders. It reads at most so many records
    -- of the chain, which keeps one for every address that ever held the
    -- category: 'Nothing' if the page needs more
    getTokenHolders :: TxHash -> Word32 -> Limits -> IO (Maybe [TokenBalance]),
    -- | transactions that moved tokens of a category, newest first
    getTokenTxs :: TxHash -> Limits -> IO [TxRef],
    -- | unspent outputs that hold tokens of a category, newest first
    getTokenUnspents :: TxHash -> Limits -> IO [Unspent]
  }

-- | Leave out a transaction that was deleted: replaced, dropped from the
-- mempool, or the coinbase of a block that left the main chain.
--
-- The store used to answer with such transactions, marked as deleted, so
-- that a wallet could say what became of a payment. Some clients do not
-- look at the mark, and took a payment that will never happen for one that
-- is pending. So every t'StoreRead' leaves them out, and to the API a
-- deleted transaction is one that the store does not know. Nothing in the
-- store writes the mark: every record that it makes says not
-- deleted, and a database of another version, which could hold marked
-- records, is refused ("Haskoin.Store.Database.Version"). The filter
-- stays as the rule of every reader, so that a record with the mark, which
-- the type of haskoin-core can still carry, is never answered.
notDeleted :: Maybe TxData -> Maybe TxData
notDeleted (Just td) | td.deleted = Nothing
notDeleted found = found

-- | Balance of an address, or a zero balance if the address was never used.
getDefaultBalance :: StoreRead -> Address -> IO Balance
getDefaultBalance r a = fromMaybe (zeroBalance a) <$> r.getBalance a

-- | The child of an extended public key at an index, or 'Nothing' where
-- it has none: the index is 2^31 or more, which would be a hardened child,
-- the key is at depth 255, or BIP 32 calls the child invalid, less than once
-- in 2^127 derivations. haskoin-core 3 threw an exception in each case.
childKey :: XPubKey -> Word32 -> Maybe XPubKey
childKey key i = pathIndex i >>= either (const Nothing) Just . pubSubKey key

-- | The addresses of an extended public key, with their indices, from the
-- given index on, up to the last index of a child that is not hardened,
-- 2^31 - 1: a list that no query reads to the end.
--
-- An index whose child BIP 32 calls invalid is left out, and the list goes on
-- with the next one, as BIP 32 asks of a wallet; with haskoin-core 3 the
-- derivation threw an exception there. So is an index whose child has no
-- address of the kind ('DeriveAddr'). A key at depth 255 has no child, and
-- so an empty list: the requests refuse such a key before they read it
-- ('xPubDerivable'), and the test of the depth keeps the list from trying
-- two billion indices in vain.
deriveAddresses :: DeriveAddr -> XPubKey -> Word32 -> [(Word32, Address)]
deriveAddresses derive xpub start
  | xpub.depth == maxBound = []
  | otherwise =
      [ (i, addr)
      | i <- [start .. 0x7fffffff],
        Just child <- [childKey xpub i],
        Just addr <- [derive child]
      ]

-- | Whether the store can derive the addresses of an extended public key,
-- and why not when it cannot. The store derives an address two levels below
-- the key, chain then index (@m\/0\/i@ and @m\/1\/i@), so each of the two
-- chains must have a key, below depth 255. A key at depth 254 or 255 does
-- not; nor does one of the keys for which BIP 32 calls a chain invalid, too
-- rare to meet.
--
-- haskoin-core 3 threw an exception when the store first derived from such
-- a key, and the request failed with it. The requests that take an xpub
-- now refuse it as they refuse any key that they cannot read, with 400.
xPubDerivable :: XPubKey -> Either String ()
xPubDerivable key = mapM_ chain [idx 0, idx 1]
  where
    chain m = do
      c <- pubSubKey key m
      when (c.depth == maxBound) $
        Left "The extended public key is too deep to derive addresses: depth 254 at most"

-- | The address of each type of a key on a network: legacy
-- pay-to-public-key hash, pay-to-witness-public-key-hash nested in
-- pay-to-script-hash, native pay-to-witness-public-key-hash, or Taproot of
-- a single key as BIP 86 derives it, after the type is made one that the
-- network has ('networkDerive').
--
-- = Bitcoin Cash: the type is ignored
--
-- A network without SegWit has no SegWit address, nested, native or
-- Taproot, so on it every type derives the legacy addresses: the parameter
-- @derive@ is
-- taken and does nothing there. Before 3.0.0 the store made the
-- nested address by hand on such a network, as the pay-to-script-hash
-- address of a witness program that the network does not know: an address
-- that no wallet of the network derives, and whose coins no rule of the
-- network protects as SegWit. haskoin-core 4 makes none, and the store
-- follows it.
--
-- Only a Taproot key can lack an address ('DeriveAddr'). The nested form
-- has one on every network with SegWit, the only networks on which
-- 'networkDerive' gives it. The function gave the legacy address in its
-- place where there was none, which could not happen, and would have been
-- an address of another kind: it now gives none.
deriveFunction :: Network -> DeriveType -> DeriveAddr
deriveFunction net d = case networkDerive net d of
  DeriveNormal -> Just . xPubAddr
  DeriveP2SH -> xPubCompatWitnessAddr net
  DeriveP2WPKH -> Just . xPubWitnessAddr
  DeriveP2TR -> either (const Nothing) Just . xPubTaprootAddr

-- | The type of address that a network derives for a type asked: the same
-- on a network with SegWit, and the legacy type on one without, where
-- @derive@ does nothing ('deriveFunction'). Every request normalises the
-- type with this before anything uses it, so that the four types of one
-- key are one key on such a network: one entry of the cache, one watch of
-- the events, the same answer.
networkDerive :: Network -> DeriveType -> DeriveType
networkDerive net d
  | net.segWit = d
  | otherwise = DeriveNormal

-- | An extended public key with its type normalised for the network
-- ('networkDerive').
networkXPubSpec :: Network -> XPubSpec -> XPubSpec
networkXPubSpec net spec = spec {deriv = networkDerive net spec.deriv}

-- | Balances of the addresses of an extended public key, derived up to the
-- gap: every address of each chain up to the last used one, followed by
-- exactly @gap@ unused ones. Arguments, in order: a function to read the
-- balances of addresses, the initial gap, the gap, the external chain and
-- the change chain (both infinite lists of indices and addresses).
--
-- The first @initial gap@ external addresses are read first. If none is used,
-- the key is taken as unused, those balances are returned and nothing more is
-- read. Otherwise each chain is read until the last @gap@ addresses are
-- unused, counting the unused addresses at the end of the initial block too.
-- The initial block is always returned whole, even when it reaches past the
-- gap after its last used address (an initial gap larger than the gap): it
-- was read, so a payment to any of its addresses is seen, and the cache must
-- keep those addresses to see it too.
--
-- = Why the gap is exact
--
-- The gap is the number of unused addresses a wallet may hand out in a row.
-- Wallets follow BIP 44 and stop looking for payments after that many, so a
-- store that looked further would show payments the wallet cannot see, and a
-- store that sometimes looked further and sometimes not would make the answer
-- depend on how the reads happened to be batched. Earlier versions read 32
-- addresses at a time and checked the gap only between batches, so they
-- looked between 33 and 64 addresses past the last used one, and started
-- counting again at the end of the initial block. The Redis cache keeps
-- exactly @gap@ unused addresses, so cached and uncached answers differed
-- whenever a payment fell in the extra range.
--
-- Reads are still batched: each read asks for as many addresses as are still
-- needed to complete the gap if all of them turn out unused, so no address
-- past the gap is ever read, and a run of unused addresses costs one read.
scanXPubBals ::
  (Monad m) =>
  ([Address] -> m [Balance]) ->
  Word32 ->
  Word32 ->
  [(Word32, Address)] ->
  [(Word32, Address)] ->
  m [XPubBal]
scanXPubBals getBals igap gap ext chg = map fst <$> scanXPubWith id getBals igap gap ext chg

-- | 'scanXPubBals' over what a read gives for an address when that is more
-- than its balance, such as its record in the chain with its head: each
-- balance comes with what was read for its address. The first argument
-- gives the balance of what was read.
scanXPubWith ::
  (Monad m) =>
  (b -> Balance) ->
  ([Address] -> m [b]) ->
  Word32 ->
  Word32 ->
  [(Word32, Address)] ->
  [(Word32, Address)] ->
  m [(XPubBal, b)]
scanXPubWith balanceOf getBals igap gap ext chg = do
  let (first, rest) = splitAt (fromIntegral igap) ext
  ext1 <- readChain 0 first
  if all nullxb ext1
    then return ext1
    else do
      ext2 <- go (length ext1) 0 (reverse ext1) rest
      chg' <- go 0 1 [] chg
      return (ext2 <> chg')
  where
    g = fromIntegral gap :: Int
    nullxb (b, _) = nullBalance b.balance
    readChain m as = do
      bs <- getBals (map snd as)
      return $ zipWith (\(n, _) b -> (XPubBal {path = [m, n], balance = balanceOf b}, b)) as bs
    -- acc holds the balances read so far, newest first; keep is the number
    -- of addresses at the start of the chain to return in any case
    trailing = length . takeWhile nullxb
    go keep m acc as
      | trailing acc >= g = return (trim keep acc)
      | otherwise =
          case splitAt (g - trailing acc) as of
            ([], _) -> return (trim keep acc)
            (now, later) -> do
              bs <- readChain m now
              go keep m (reverse bs <> acc) later
    trim keep acc =
      let (ns, ys) = span nullxb acc
          gapped = reverse ys <> take g (reverse ns)
       in if length gapped >= keep then gapped else take keep (reverse acc)

-- | Summary of the balances of an extended public key, from the balances of its
-- addresses. The received total only counts external addresses, and the
-- indices are those of the last used external and change addresses.
xPubSummary :: XPubSpec -> [XPubBal] -> XPubSummary
xPubSummary _xspec xbals =
  XPubSummary
    { confirmed = sum (map (.balance.confirmed) bs),
      unconfirmed = sum (map (.balance.unconfirmed) bs),
      received = rx,
      utxo = uc,
      change = ch,
      external = ex
    }
  where
    bs = filter (not . nullBalance . (.balance)) xbals
    ex = foldl max 0 [i | XPubBal {path = [0, i]} <- bs]
    ch = foldl max 0 [i | XPubBal {path = [1, i]} <- bs]
    uc = sum [b.balance.utxo | b <- bs]
    xt = [b | b@XPubBal {path = [0, _]} <- bs]
    rx = sum [b.balance.received | b <- xt]

-- | Number of transactions of an extended public key: the sum of those of
-- its addresses, from its balances. A transaction that touches several
-- addresses of the key counts once for each: the store does not walk the
-- history of a key to count it.
xPubTxCount :: [XPubBal] -> Word64
xPubTxCount = sum . map (.balance.txs)

-- | Number of distinct transactions of a set of addresses, the chain's and
-- the pool's: each transaction counts once however many of the addresses it
-- touches. This is what @accurate-ntx@ asks for, and the cost is that it
-- reads every transaction reference of every address (the key of the
-- index, once each), on each call.
distinctTxCount :: StoreRead -> [Address] -> IO Word64
distinctTxCount q addrs = fromIntegral <$> q.getAddressesTxCount addrs

-- | Number of distinct transactions of an extended public key, from its
-- balances: the transactions of its used addresses, each counted once.
-- The exact form of 'xPubTxCount', at the cost of 'distinctTxCount'.
xPubDistinctTxCount :: StoreRead -> [XPubBal] -> IO Word64
xPubDistinctTxCount q xbals =
  distinctTxCount q (map (.balance.address) (filter (not . nullBalance . (.balance)) xbals))

-- | Transaction with its metadata, or 'Nothing' if it is unknown.
getTransaction :: StoreRead -> TxHash -> IO (Maybe Transaction)
getTransaction r h = fmap (toTransactionWithId r.net h) <$> r.getTxData h

-- | Many transactions, in the order of their hashes, read together. Each is
-- read by its id, so its id is not computed again ('toTransactionWithId').
getTransactions :: StoreRead -> [TxHash] -> IO [Maybe Transaction]
getTransactions r hs = zipWith (fmap . toTransactionWithId r.net) hs <$> r.getManyTxData hs

-- | The transactions of a block in pieces of at most the size given, each
-- read by key with 'getTransactions' when it is run: one multi-get of the
-- database, and one read of the pool, a piece. This is how a store reads
-- a block that it cannot read whole from the node's files: a block off
-- the main chain, one of the four of 'sharesCoinbaseId', or any block of
-- a store without block files.
--
-- It holds nothing of the block until a piece is run, its ids neither
-- ('getBlockTxIds'), and a piece is let go once it is written, so a slow
-- client of a large block costs a few pieces of memory.
blockTxPieces :: StoreRead -> Int -> BlockHead -> [(Int, IO [Transaction])]
blockTxPieces r size b = byIds r size b (fmap catMaybes . getTransactions r)

-- | The transactions of a block as stored, in pieces as 'blockTxPieces'
-- reads them, each with 'getManyTxBytes'.
blockBytePieces :: StoreRead -> Int -> BlockHead -> [(Int, IO [ByteString])]
blockBytePieces r size b = byIds r size b (fmap catMaybes . r.getManyTxBytes)

-- | The pieces of a block, each read from the ids of its page.
byIds :: StoreRead -> Int -> BlockHead -> ([TxHash] -> IO a) -> [(Int, IO a)]
byIds r size b fetch = zip (map snd (pageSpans size b.count)) (map (>>= fetch) (r.getBlockTxIds size b))

-- | Whether a block of the main chain of Bitcoin, which Bitcoin Cash
-- shares up to its fork, has a coinbase whose id is the id of the
-- coinbase of another (BIP 30): blocks 91,722 and 91,880, and 91,812 and
-- 91,842. The database keeps one transaction of such an id, of the later
-- block; a block read whole has its own. So the queries of the transactions of these four blocks read
-- them by key, as for every block before, and answer as before.
sharesCoinbaseId :: Network -> BlockHeight -> Bool
sharesCoinbaseId net height = net.name `elem` ["btc", "bch"] && height `elem` [91722, 91812, 91842, 91880]

-- | Transactions that match a short numeric identifier; see 'getNumTxData'.
getNumTransaction :: StoreRead -> Word64 -> IO [Transaction]
getNumTransaction r i = map (toTransaction r.net) <$> r.getNumTxData i

-- | The chain of a reader: its best block, where the searches end, and the
-- block of its main chain at a height, both read through the reader. A
-- request makes it of the reader of its view ("Haskoin.Store.ChainView"),
-- so that a search finds a block of that view, never one that the store
-- imported after it.
--
-- A reader without a best block, or whose best block it does not have,
-- is a corrupt database, and the search fails with what is missing.
chainOf :: StoreRead -> ChainView
chainOf r = headerChainView top headerAt
  where
    top =
      r.getBestBlock >>= \case
        Nothing -> throwIO (userError "The view of the database has no best block")
        Just h ->
          r.getBlock h >>= \case
            Just bd -> return (ChainHeader bd.header bd.height)
            Nothing -> throwIO (userError "The view of the database lacks its best block")
    headerAt height = do
      bds <- mapM r.getBlock =<< r.getBlocksAtHeight height
      return (listToMaybe [ChainHeader bd.header bd.height | Just bd <- bds, bd.main])

-- | First block in the main chain of the reader whose timestamp is at or
-- after the given time, or 'Nothing' if there is none: the block that its
-- chain names ('firstAtOrAfter', 'chainOf').
blockAtOrAfter :: StoreRead -> UnixTime -> IO (Maybe BlockData)
blockAtOrAfter r q = (chainOf r).firstAtOrAfter q >>= maybe (return Nothing) r.getBlock

-- | Last block in the main chain of the reader whose timestamp is at or
-- before the given time, or 'Nothing' if there is none: the block that its
-- chain names ('lastAtOrBefore', 'chainOf').
blockAtOrBefore :: StoreRead -> UnixTime -> IO (Maybe BlockData)
blockAtOrBefore r q = (chainOf r).lastAtOrBefore q >>= maybe (return Nothing) r.getBlock

-- | First block in the main chain of the reader whose median time past is
-- at or after the given time, or 'Nothing' if there is none.
--
-- The median time past of a block is read from the eleven blocks up to it,
-- and the search reads the blocks it halves on ('firstMtpAtOrAfter'). A
-- block missing there means a corrupt chain, and this raises an error that
-- names the missing block, rather than count the block as before or after
-- the time: an answer from such a chain could be any block.
blockAtOrAfterMTP :: StoreRead -> UnixTime -> IO (Maybe BlockData)
blockAtOrAfterMTP r q =
  (chainOf r).firstMtpAtOrAfter q >>= \case
    Left e -> error ("blockAtOrAfterMTP: the database of headers is corrupt: " <> e)
    Right Nothing -> return Nothing
    Right (Just h) -> r.getBlock h

-- | The time of the block of the main chain at a height, given how to read
-- the blocks at a height and a block: those of a t'StoreRead', or of the
-- batch of an import ("Haskoin.Store.Logic"). It is what
-- 'Haskoin.Network.Ticks.fasterBlocksHeight' reads to find where a chain
-- of Bitcoin Cash switched to one-minute blocks, for the subsidy of a
-- block. A height without a block of the main chain, at or below the
-- best block, means a corrupt database: this throws, rather than give a
-- time that would move the switch.
mainBlockTime ::
  (BlockHeight -> IO [BlockHash]) ->
  (BlockHash -> IO (Maybe BlockData)) ->
  BlockHeight ->
  IO Word32
mainBlockTime blocksAt blockOf height = do
  found <- mapM blockOf =<< blocksAt height
  case [bd | Just bd <- found, bd.main] of
    bd : _ -> return bd.header.timestamp
    [] -> throwIO (userError ("The database has no block of the main chain at height " <> show height))

-- | The subsidy of the block after a block of the main chain of a reader,
-- in satoshi: that of the block that its miner may make next, a tenth of
-- that of a block of ten minutes once the chain up to the block given has
-- switched to blocks of one minute, on Bitcoin Cash. The block after the
-- switching one is the first of one minute, so the chain up to the block
-- given says it ('fasterBlocksHeight').
nextSubsidy :: Network -> StoreRead -> BlockData -> IO Word64
nextSubsidy net r b = do
  switched <- fasterBlocksHeight net (mainBlockTime r.getBlocksAtHeight r.getBlock) b.height
  return (blockSubsidy net switched (b.height + 1))

-- | Events that the store can generate.
data StoreEvent
  = -- | a block was imported and is now the best block
    StoreBestBlock !BlockHash
  | -- | a transaction entered the mempool
    StoreMempoolNew !TxHash
  | -- | a transaction left the mempool without being confirmed, for example
    -- because it was replaced or a conflicting transaction was confirmed
    StoreMempoolDelete !TxHash

-- | Fold the offset into the limit, so that a query returns enough results to
-- apply the offset afterwards, for example when merging results from several
-- sources.
--
-- When results from several sources are merged, the offset can only be applied
-- to the merged stream. Each source must therefore return the first
-- @offset + limit@ results.
deOffset :: Limits -> Limits
deOffset l = case l.limit of
  0 -> l {offset = 0}
  _ -> l {limit = l.limit + l.offset, offset = 0}

-- | Apply the offset and limit of t'Limits' to a stream. The start is ignored.
applyLimitsC :: (Monad m) => Limits -> ConduitT i i m ()
applyLimitsC Limits {..} = applyOffsetC offset >> applyLimitC limit

-- | Drop the offset of t'Limits' from a stream.
applyOffsetC :: (Monad m) => Offset -> ConduitT i i m ()
applyOffsetC = dropC . fromIntegral

-- | Keep the first items of a stream; a limit of @0@ keeps them all.
applyLimitC :: (Monad m) => Limit -> ConduitT i i m ()
applyLimitC 0 = mapC id
applyLimitC l = takeC (fromIntegral l)

-- | Sort transactions so that every transaction comes after those it spends.
-- Each transaction is returned with its position in the original list.
sortTxs :: [Tx] -> [(Word32, Tx)]
sortTxs = sortTxsWith txHash id

-- | 'sortTxs' for transactions that come with something else, given how to
-- get the hash and the transaction of each. The order is the one that
-- 'sortTxs' gives the same transactions.
--
-- It is for a caller that has the hashes already. A hash is two rounds of
-- SHA-256 over the whole transaction, and working out those of a block
-- again here cost more than the sort itself.
sortTxsWith :: forall a. (a -> TxHash) -> (a -> Tx) -> [a] -> [(Word32, a)]
sortTxsWith hashOf txOf xs = ts
  where
    hm :: M.HashMap TxHash Int
    hm = M.fromList $ zip (map hashOf xs) [0 ..]
    ns :: [(a, Int, [Int])]
    ns =
      let is x = nub' $ map (.outpoint.hash) (txOf x).inputs
          hs x = mapMaybe (`M.lookup` hm) (is x)
          tp i x = (x, i, hs x)
       in zipWith tp [0 ..] xs
    (g, n, _) = G.graphFromEdges ns
    vs = G.reverseTopSort g
    ts =
      let f (x, i, _) = (fromIntegral i, x)
       in map (f . n) vs

-- | Remove duplicates from a list. The order of the result is unspecified.
nub' :: (Hashable a) => [a] -> [a]
nub' = H.toList . H.fromList

-- | A 'Control.Monad.forever' that stays a flat loop in any monad.
-- 'Control.Monad.forever' sequences with @*>@; monad-logger's @LoggingT@ leaves @*>@ at its default
-- @(id \<$ a) \<*> b@ and @ReaderT@ defines @>>@ as @*>@, so a loop that is
-- polymorphic in its monad and not specialised by GHC keeps an @\<*>@
-- continuation frame and two thunks per iteration for its whole lifetime.
-- Sequencing with @>>=@ only is a tail call in all these stacks.
loopForever :: (Monad m) => m a -> m b
loopForever action = go
  where
    go = action >>= \_ -> go
{-# INLINE loopForever #-}

-- | Stream every result of a paged query, fetching one page at a time.
--
-- If a function to get the transaction of a result is given, each page starts
-- at the last transaction of the previous one. Otherwise pages are fetched by
-- offset, doubling their size each time up to 1024 results.
--
-- This is how endpoints that combine many sources, such as the transactions of
-- every address of an xpub, avoid loading everything: each source is read page by
-- page, only as far as the merged output needs.
streamThings ::
  (Monad m) =>
  (Limits -> m [a]) ->
  Maybe (a -> TxHash) ->
  Limits ->
  ConduitT () a m ()
streamThings getit gettx limits =
  lift (getit limits) >>= \case
    [] -> return ()
    ls -> mapM_ yield ls >> go limits (last ls)
  where
    -- Without a transaction to start the next page from, the next page
    -- starts at an offset, which the store reads and drops. Double the
    -- page each time, up to 'maxPage', so that the rows read and dropped
    -- stay in proportion to the rows streamed, instead of growing with
    -- their square.
    h l x = case gettx of
      Just g -> Just l {offset = 1, start = Just (AtTx (g x))}
      Nothing -> case l.limit of
        0 -> Nothing
        _ -> Just l {offset = l.offset + l.limit, limit = max l.limit (min maxPage (2 * l.limit))}
    maxPage = 1024
    go l x = case h l x of
      Nothing -> return ()
      Just l' ->
        lift (getit l') >>= \case
          [] -> return ()
          ls -> mapM_ yield ls >> go l' (last ls)

-- | Merge streams sorted in decreasing order of a key into one stream sorted
-- in decreasing order of that key, dropping items whose key is the same as
-- the one before. The key must be the order the streams are really sorted
-- in: an item that comes out of order in its stream can be emitted twice.
--
-- Use 'txRefKey' for transactions and 'unspentKey' for unspent outputs: they
-- are the order the database and the cache both keep, including the order of
-- ties between mempool transactions that arrived in the same second.
joinDescStreams ::
  (Monad m, Ord k) =>
  (a -> k) ->
  [ConduitT () a m ()] ->
  ConduitT () a m ()
joinDescStreams key xs = joinDescBounded key [(Nothing, x) | x <- xs]

-- | 'joinDescStreams' over streams of which some are known not to hold
-- anything above a key, their bound: such a stream is not asked for its
-- first item until the merge has come down to its bound. So a merge of
-- many streams that stops after a few items runs only the streams that
-- have the newest items, and a stream that costs a read to start, such as
-- a scan of the index of an address, costs nothing if the page ends above
-- it. A stream without a bound is asked at once.
--
-- A bound must be true: at least the key of every item of its stream. An
-- item above its bound can come out late, out of order.
joinDescBounded ::
  (Monad m, Ord k) =>
  (a -> k) ->
  [(Maybe k, ConduitT () a m ())] ->
  ConduitT () a m ()
joinDescBounded key xs = do
  open <- lift (foldM pull Map.empty [sealConduitT s | (Nothing, s) <- xs])
  go Nothing open (sortOn (Down . fst) [(b, sealConduitT s) | (Just b, s) <- xs])
  where
    -- the next item of a stream, among the streams that have one waiting
    pull mp s = do
      (s', mx) <- s $$++ await
      return (maybe mp (\x -> Map.insertWith (++) (key x) [(x, s')] mp) mx)
    -- seen: the key last given; open: the streams that were asked, by the
    -- key of the item that each has waiting; waiting: those that were not,
    -- highest bound first
    go seen open waiting = case (Map.lookupMax open, waiting) of
      (top, (b, s) : rest)
        | maybe True (\(k, _) -> b >= k) top -> do
            open' <- lift (pull open s)
            go seen open' rest
      (Nothing, _) -> return ()
      (Just (k, vss), _) -> do
        unless (seen == Just k) (yield (fst (last vss)))
        open' <- lift (foldM pull (Map.deleteMax open) (map snd vss))
        go (Just k) open' waiting

-- | Order of transaction references, newest first when sorted in decreasing
-- order: by block position, and between mempool transactions that arrived in
-- the same second, by the bytes of their hashes in increasing order.
--
-- The tie order is not the derived 'Ord' of t'TxRef', which would sort the
-- hashes in decreasing order. It is the order of the database keys, which
-- serialize the hash after the block position, and of the Redis sorted sets
-- of the cache, which break ties between equal scores by the bytes of the
-- member. Using it everywhere makes every source agree, so that merged pages
-- have no duplicates and the cache answers exactly like the database.
txRefKey :: TxRef -> (BlockRef, Down TxHash)
txRefKey t = (t.block, Down t.txid)

-- | Order of unspent outputs, newest first when sorted in decreasing order:
-- by block position, then by the serialized output point in increasing
-- order. See 'txRefKey' for why the ties are broken by serialized bytes.
unspentKey :: Unspent -> (BlockRef, Down ByteString)
unspentKey u = (u.block, Down (encode u.outpoint))

-- | Merge streams whose keys never increase, taking at most the given number
-- of items from each stream ('Nothing': all of them). The items come out in
-- groups of equal key, in decreasing order of key, and each group is sorted
-- in decreasing order of the second function, which must agree with the
-- first. So the output is the same as
-- sorting the first items of every stream in decreasing order, but a stream
-- is read only as far as the consumer needs: a consumer that stops after
-- the first n items makes each stream be read only a little past its first
-- n items, instead of to the end of its quota.
mergeDescGroups ::
  (Monad m, Ord o, Ord k) =>
  (a -> k) ->
  (a -> o) ->
  Maybe Word32 ->
  [ConduitT () a m ()] ->
  ConduitT () a m ()
mergeDescGroups key order quota streams =
  mergeDescBounded key order quota [(Nothing, s) | s <- streams]

-- | 'mergeDescGroups' over streams of which some have a bound, as in
-- 'joinDescBounded': a stream is not asked for its first item until the
-- merge has come down to its bound, which must be at least the key of
-- every item of the stream.
mergeDescBounded ::
  (Monad m, Ord o, Ord k) =>
  (a -> k) ->
  (a -> o) ->
  Maybe Word32 ->
  [(Maybe k, ConduitT () a m ())] ->
  ConduitT () a m ()
mergeDescBounded key order quota streams = do
  heads <- lift $ mapM (next quota . sealConduitT) [s | (Nothing, s) <- streams]
  go
    (insertAll (catMaybes heads) Map.empty)
    (sortOn (Down . fst) [(b, sealConduitT s) | (Just b, s) <- streams])
  where
    insertAll hs mp =
      foldr (\h@(x, _, _) -> Map.insertWith (<>) (Down (key x)) [h]) mp hs
    -- the next item of a stream, if any is left within its quota
    next (Just 0) _ = return Nothing
    next q s = do
      (s', mx) <- s $$++ await
      return $ (\x -> (x, subtract 1 <$> q, s')) <$> mx
    -- all the items of a stream with this key, and the first one after them
    group k (x, q, s) = do
      n <- next q s
      case n of
        Just h@(y, _, _)
          | key y == k -> do
              (ys, rest) <- group k h
              return (x : ys, rest)
        _ -> return ([x], n)
    -- mp: the streams that were asked, by the key of the item that each
    -- has waiting; waiting: those that were not, highest bound first
    go mp waiting = case (Map.lookupMin mp, waiting) of
      (top, (b, s) : rest)
        | maybe True (\(Down k, _) -> b >= k) top -> do
            h <- lift (next quota s)
            go (insertAll (maybeToList h) mp) rest
      (Nothing, _) -> return ()
      (Just (Down k, hs), _) -> do
        gs <- lift $ mapM (group k) hs
        mapM_ yield (sortOn (Down . order) (concatMap fst gs))
        go (insertAll (mapMaybe snd gs) (Map.deleteMin mp)) waiting
