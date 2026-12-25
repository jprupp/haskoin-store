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
-- in 'IO': "Haskoin.Store.Database.Query.Pooled" gives them for the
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
    defaultLimits,
    Limit,
    DeriveAddr,
    Start (..),
    StoreRead (..),
    PagesOf (..),
    Pages,
    RefPages (..),
    onePage,
    allPages,
    pageItems,
    pageSpans,
    orderedPages,
    firstOf,
    conduitPages,
    pagesInHand,
    Origin (..),
    Touch (..),
    GroupAt (..),
    Group (..),
    KeyTotals (..),
    WalletJoin (..),
    Counted (..),
    Skipped (..),
    StoreEvent (..),
    getDefaultBalance,
    getTransaction,
    getTransactions,
    fewestShared,
    blockTxPieces,
    blockBytePieces,
    sharesCoinbaseId,
    getNumTransaction,
    chainOf,
    blockAtOrAfter,
    blockAtOrBefore,
    blockAtOrAfterMTP,
    coinbaseOnly,
    nextSubsidy,
    xPubSummary,
    xPubTooLarge,
    xPubTxCount,
    deriveAddresses,
    deriveFunction,
    networkDerive,
    networkXPubSpec,
    childKey,
    xPubDerivable,
    scanXPubBals,
    txRefKey,
    unspentKey,
    deOffset,
    applyLimitsC,
    applyLimitC,
    sortTxs,
    sortTxsWith,
    nub',
    mergeDescGroups,
    mergeDescBounded,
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
    sinkList,
    takeC,
    yield,
    ($$+),
    ($$++),
    (.|),
  )
import Control.Concurrent.STM (atomically, newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (onException, throwIO)
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.Bytewise (encode)
import Data.Graph qualified as G
import Data.HashMap.Strict qualified as M
import Data.HashSet qualified as H
import Data.Hashable (Hashable)
import Data.Int (Int64)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, listToMaybe, mapMaybe, maybeToList)
import Data.Ord (Down (..))
import Data.Word (Word32, Word64)
import GHC.Conc (par)
import Haskoin
import Haskoin.Store.BlockHead (BlockHead (..), withTxIds)
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..), headerChainView)
import Haskoin.Store.Cores (chunksOf, manyReads)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    DeriveType (..),
    Except (..),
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
import Haskoin.Store.Database.RefPage (RefPage)

-- | The address of one kind of an extended public key: of its own public
-- key, which is the key of a child when the child is derived first
-- ('childKey'). The derivation of the child, which can fail, is apart.
--
-- 'Nothing' where the kind has no address for the key: a Taproot output key
-- that BIP 341 cannot make from it, about once in 2^128 keys
-- ('xPubTaprootAddr'). The index of such a key is left out, as an index
-- whose child BIP 32 calls invalid is ('deriveAddresses'): no address of
-- another kind stands in for it, which the wallet would never use.
type DeriveAddr n = XPubKey -> Maybe (Address n)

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

-- | A list read in pages of some type, in its order: the first page, read
-- already, and the actions that read the pages after it, 'Nothing' where
-- the list ends. No action for a list that the first page holds whole. The
-- actions may run at once, in threads of their own (the read ahead of
-- warpy's server): each gives the page of its place in the list.
data PagesOf p = Pages !p [IO (Maybe p)]

-- | Pages that are lists.
type Pages a = PagesOf [a]

-- | The transactions of addresses in pages: in lists, or in arrays where
-- they are of the chain alone and none waits for a join.
data RefPages
  = RefLists !(Pages TxRef)
  | RefArrays !(PagesOf RefPage)

-- | A list in one page.
onePage :: [a] -> Pages a
onePage xs = Pages xs []

-- | All the items of a list in pages, read in order.
allPages :: Pages a -> IO [a]
allPages (Pages xs more) = (xs <>) <$> go more
  where
    go [] = return []
    go (page : pages) = page >>= maybe (return []) (\ys -> (ys <>) <$> go pages)

-- | The pages of a list of so many items, of a size each but the last:
-- the position of the first item of each page, and how many it has.
pageSpans :: Int -> Int -> [(Int, Int)]
pageSpans size n = [(start, min step (n - start)) | start <- [0, step .. n - 1]]
  where
    step = max 1 size

-- | The actions of the pages of a list that is read from a state, each
-- page from where the one before it ended, whatever threads run them and
-- in whatever order they start: the action of a page waits for the one
-- before it to be done with the state. A step gives its page, what is left
-- to do for it once the state is passed on (the reads that are its own),
-- and the state of the next, 'Nothing' at the end of the list. A step
-- that fails ends the list for the pages after it.
orderedPages :: s -> (s -> IO (Maybe (IO p, Maybe s))) -> IO [IO (Maybe p)]
orderedPages s0 step = do
  turn <- newTVarIO (0 :: Int, Just s0)
  let pass k s = atomically (writeTVar turn (k + 1, s))
      page k = do
        mine <- atomically (readTVar turn >>= \(t, s) -> if t == k then return s else retry)
        case mine of
          Nothing -> pass k Nothing >> return Nothing
          Just s ->
            (step s `onException` pass k Nothing) >>= \case
              Nothing -> pass k Nothing >> return Nothing
              Just (finish, s') -> pass k s' >> Just <$> finish
  return (map page [0 ..])

-- | The items of a conduit in pages of so many, the first one shorter
-- ('firstOf'), each page made by an action from its items (the reads that
-- the items of a page need, all at once). A conduit of fewer items than the
-- first page is read whole, in hand.
conduitPages :: Int -> ConduitT () a IO () -> ([a] -> IO [b]) -> IO (Pages b)
conduitPages size source make = do
  (sealed, xs) <- source $$+ page (firstOf size)
  first <- make xs
  if length xs < firstOf size
    then return (Pages first [])
    else Pages first <$> orderedPages sealed next
  where
    page n = takeC n .| sinkList
    next sealed = do
      (sealed', xs) <- sealed $$++ page size
      return $ case xs of
        [] -> Nothing
        _ -> Just (make xs, if length xs < size then Nothing else Just sealed')

-- | How many items a page of a long list of small items holds: a list of
-- fewer is read whole, and a longer one is held a few pages at a time while
-- it is sent.
pageItems :: Int
pageItems = 2048

-- | How many items the first page of a list has, given the size of the
-- others: at most 100, since the answer starts once that page is read. A
-- page without a bound ('maxBound') is the whole list, and has it all.
firstOf :: Int -> Int
firstOf size = if size == maxBound then size else min 100 size

-- | The pages that 'conduitPages' gives of so many items, for items that are
-- in hand: each page is made by an action from the place of its first
-- item, from 0, and how many it has at most.
pagesInHand :: Int -> Int -> (Int -> Int -> IO p) -> IO (PagesOf p)
pagesInHand size total page = do
  first <- page 0 start
  return . Pages first $
    if total < start
      then []
      else [Just <$> page at size | at <- [start, start + size .. total - 1]] <> [return Nothing]
  where
    start = firstOf size

-- | The queries that the web server answers with, as plain functions in
-- 'IO'. "Haskoin.Store.Database.Query.Pooled" gives them for the chain
-- with the fleet's pool on top
-- ('Haskoin.Store.Database.Query.Pooled.pooledRead'); the fleet's member
-- puts the balances of xpubs, read once, in front of some of them
-- ('Haskoin.Store.Fleet.Member.fleetQuery').
--
-- A record of functions rather than a class: a class needs a monad to pick
-- its instance, and the store has no monads of its own to pick it with, only
-- 'IO'. The record makes the source of every answer an ordinary value that
-- can be passed around and replaced, as the pool and the balances of xpubs do.
data StoreRead (n :: Net) = StoreRead
  { -- | network the store indexes
    net :: !(Network n),
    -- | hash of the best block imported, or 'Nothing' if none yet
    getBestBlock :: IO (Maybe BlockHash),
    -- | hashes of all blocks imported at a height, side chains included
    getBlocksAtHeight :: BlockHeight -> IO [BlockHash],
    -- | the time in the header of the block of the main chain at a height:
    -- no block is read for it. A height above the best block is an error
    getBlockTime :: BlockHeight -> IO Word32,
    -- | the height of a block imported in the past, whether still in the
    -- main chain or not: no block is read for it
    getBlockHeight :: BlockHash -> IO (Maybe BlockHeight),
    -- | data of a block imported in the past, whether still in the main
    -- chain or not; check 'Haskoin.Store.Data.main' to know. It has the
    -- ids of all its transactions: an answer that lists them reads them a
    -- page at a time instead ('getBlockHead', 'getBlockTxIds')
    getBlock :: BlockHash -> IO (Maybe (BlockData n)),
    -- | blocks as 'getBlock' gives them, in the order asked, whose reads
    -- wait for the drive together
    getBlocks :: [BlockHash] -> IO [Maybe (BlockData n)],
    -- | a block as 'getBlock' gives it, without the ids of its
    -- transactions, and with how many it has
    getBlockHead :: BlockHash -> IO (Maybe BlockHead),
    -- | the ids of the transactions of a block, in its order, in pages of
    -- the size given: one action a page, which reads only the ids of its
    -- page. The actions are independent of each other
    getBlockTxIds :: Int -> BlockHead -> [IO [TxHash]],
    -- | data of a transaction that is confirmed or in the mempool
    getTxData :: TxHash -> IO (Maybe (TxData n)),
    -- | data of many transactions, in the order of their hashes, read
    -- together
    getManyTxData :: [TxHash] -> IO [Maybe (TxData n)],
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
    getBlockTransactions :: Int -> BlockHead -> IO [(Int, IO [Transaction n])],
    -- | the transactions of a block as stored, in the format of the
    -- network, in pieces as 'getBlockTransactions' has them, each
    -- leaving out what 'getManyTxBytes' leaves out
    getBlockTxBytes :: Int -> BlockHead -> IO [(Int, IO [ByteString])],
    -- | transaction input that spends an output, if it is spent
    getSpender :: OutPoint -> IO (Maybe Spender),
    -- | balance of an address, or 'Nothing' if it was never used
    getBalance :: Address n -> IO (Maybe (Balance n)),
    -- | unspent output, or 'Nothing' if it does not exist or is spent
    getUnspent :: OutPoint -> IO (Maybe (Unspent n)),
    -- | the ids of the mempool, newest first, from the offset and limit of
    -- the t'Limits', a limit of 0 for all; its start is ignored
    getMempoolPages :: Limits -> IO (Pages TxHash),
    -- | transactions involving any of the addresses, newest first, without
    -- duplicates
    getAddressesTxs :: [Address n] -> Limits -> IO [TxRef],
    -- | unspent outputs of any of the addresses, newest first
    getAddressesUnspents :: [Address n] -> Limits -> IO [Unspent n],
    -- | unused addresses to look at for an extended public key with no
    -- transactions yet
    initialGap :: !Word32,
    -- | consecutive unused addresses after which derivation of an extended
    -- public key stops
    maxGap :: !Word32,
    -- | transactions whose hash, read as a number, matches the short
    -- identifier of the Blockchain.info compatible API; there may be more
    -- than one
    getNumTxData :: Word64 -> IO [TxData n],
    -- | balances of the addresses, in the same order; addresses never used
    -- get a zero balance
    getBalances :: [Address n] -> IO [Balance n],
    -- | transactions involving an address, newest first
    getAddressTxs :: Address n -> Limits -> IO [TxRef],
    -- | unspent outputs of an address, newest first
    getAddressUnspents :: Address n -> Limits -> IO [Unspent n],
    -- | 'getAddressesTxs' in pages of so many (type t'RefPages'): a long
    -- list is read as it is sent, and held a few pages at a time
    addressesTxPages :: Int -> [Address n] -> Limits -> IO RefPages,
    -- | 'getAddressesUnspents' in pages
    addressesUnspentPages :: [Address n] -> Limits -> IO (Pages (Unspent n)),
    -- | balances of the used addresses of an extended public key, with
    -- their derivation paths
    xPubBals :: XPubSpec -> IO [XPubBal n],
    -- | the summary of an extended public key ('xPubSummary') and the sum
    -- of the counts of transactions of its addresses ('xPubTxCount'), as
    -- its balances give them
    xPubTotals :: XPubSpec -> IO (XPubSummary, Word64),
    -- | unspent outputs of an extended public key, newest first, given its
    -- balances from 'xPubBals', in pages
    xPubUnspents :: XPubSpec -> [XPubBal n] -> Limits -> IO (Pages (XPubUnspent n)),
    -- | transactions of an extended public key, newest first, given its
    -- balances from 'xPubBals'
    xPubTxs :: XPubSpec -> [XPubBal n] -> Limits -> IO [TxRef],
    -- | 'xPubTxs' in pages of so many
    xPubTxPages :: Int -> XPubSpec -> [XPubBal n] -> Limits -> IO RefPages,
    -- | the token balances of an address, one per category (CashTokens),
    -- in pages
    getAddressTokens :: Address n -> IO (Pages (TokenBalance n)),
    -- | the holders of a category now, one token balance per address, in
    -- the order of the addresses' bytes: those that hold fungible tokens
    -- or a non-fungible token of it, in the chain or in the mempool. The
    -- offset and the limit count holders. It reads at most so many records
    -- of the chain, which keeps one for every address that ever held the
    -- category: 'Nothing' if the page needs more
    getTokenHolders :: TxHash -> Word32 -> Limits -> IO (Maybe [TokenBalance n]),
    -- | transactions that moved tokens of a category, newest first, in
    -- pages
    getTokenTxs :: TxHash -> Limits -> IO (Pages TxRef),
    -- | unspent outputs that hold tokens of a category, newest first, in
    -- pages
    getTokenUnspents :: TxHash -> Limits -> IO (Pages (Unspent n)),
    -- | the join of a wallet, its keys and its loose addresses, given to an
    -- action: from a start, down to the first transaction of a block if
    -- one is given, read for about so many transactions at first. The
    -- join reads more when it is asked for more
    walletJoin ::
      [XPubSpec] ->
      [Address n] ->
      Maybe Start ->
      Maybe BlockHeight ->
      Word32 ->
      (WalletJoin n -> IO ()) ->
      IO (),
    -- | the unspent outputs of a wallet, its keys and its loose addresses,
    -- newest first ('unspentKey'), each with where its address comes from,
    -- read as the stream is: the view must be held for as long
    walletCoins :: [XPubSpec] -> [Address n] -> IO (ConduitT () (Origin, Unspent n) IO ())
  }

-- | Where an address of a wallet comes from: a loose address of the
-- request, or an address of a key of the request, by the place of the key
-- among the keys of the request, its chain (0 external, 1 change) and its
-- index. The address book of a transaction shown.
data Origin
  = Loose
  | OfKey !Int !Word32 !Word32
  deriving (Eq, Ord, Show)

-- | Where a transaction of a join is: in the pool, entered at a time, with
-- its id, or in the chain at a number, whose place and id are read only
-- for what is shown.
data GroupAt = PoolAt !UnixTime !TxHash | ChainAt !Word64
  deriving (Eq, Show)

-- | A member that a transaction touches, with the amounts that it pays to
-- the address and spends from it.
data Touch (n :: Net) = Touch {address :: !(Address n), origin :: !Origin, paid :: !Word64, spent :: !Word64}
  deriving (Eq, Show)

-- | One transaction of a join and the members that it touches.
data Group (n :: Net) = Group {at :: !GroupAt, touches :: ![Touch n]}
  deriving (Eq, Show)

-- | The totals of a key: its summary, as the balances of its addresses
-- with the pool applied give it ('xPubSummary'), the sum of their counts
-- of transactions ('xPubTxCount'), and the last used index of each chain,
-- 'Nothing' for a chain with no used address, which the summary writes as
-- 0.
data KeyTotals = KeyTotals
  { summary :: !XPubSummary,
    txs :: !Word64,
    lastExternal :: !(Maybe Word32),
    lastChange :: !(Maybe Word32)
  }
  deriving (Eq, Show)

-- | A wallet of a request, as 'walletJoin' gives it: the totals of its
-- keys, which of its loose addresses are a key's, and its transactions.
data WalletJoin (n :: Net) = WalletJoin
  { -- | the totals of each key, in the order of the keys
    totals :: ![KeyTotals],
    -- | the loose addresses that a key reaches, with their place in it:
    -- such an address is a member of its key, never loose
    owned :: !(M.HashMap (Address n) Origin),
    -- | the transactions of the wallet, newest first, one group each,
    -- without reading a body
    groups :: ConduitT () (Group n) IO (),
    -- | the transactions of some groups, in their order: the numbers of the
    -- chain turned into places, and the ids read
    refs :: [Group n] -> IO [TxRef],
    -- | for a wallet of one key alone, read from the newest: its groups in
    -- the chain after so many, given to an action, the whole spans of its
    -- transactions passed over by what each counts of them: from a
    -- t'Counted' to the count, or 'Nothing' for a span that must be read.
    -- 'Nothing' given
    -- when the key has no spans to pass over by
    past :: Maybe ((Counted -> Maybe Word64) -> Word64 -> (Maybe (Skipped n) -> IO ()) -> IO ())
  }

-- | What a span of the transactions of a key in the chain counts: all of
-- them, those received and sent as the filters of Blockchain.info count
-- them (with the fee when what they move is not above 0), those whose
-- direction needs their bodies, and what they move at the key.
data Counted = Counted
  { distinct :: !Word32,
    received :: !Word32,
    sent :: !Word32,
    unknown :: !Word32,
    net :: !Int64
  }
  deriving (Eq, Show)

-- | The groups of the chain of a key after an offset, passed over by
-- whole spans: what is left of the offset, what the spans passed over
-- moved at the key, and the groups from the newest that is left.
data Skipped (n :: Net) = Skipped
  { left :: !Word64,
    net :: !Int64,
    groups :: ConduitT () (Group n) IO ()
  }

-- | Balance of an address, or a zero balance if the address was never used.
getDefaultBalance :: StoreRead n -> Address n -> IO (Balance n)
getDefaultBalance r a = fromMaybe (zeroBalance a) <$> r.getBalance a

-- | The child of an extended public key at an index, or 'Nothing' where
-- it has none: the index is 2^31 or more, which would be a hardened child,
-- the key is at depth 255, or BIP 32 calls the child invalid, less than once
-- in 2^127 derivations.
childKey :: XPubKey -> Word32 -> Maybe XPubKey
childKey key i = pathIndex i >>= either (const Nothing) Just . pubSubKey key

-- | The addresses of an extended public key, with their indices, from the
-- given index on, up to the last index of a child that is not hardened,
-- 2^31 - 1: a list that no query reads to the end.
--
-- An index whose child BIP 32 calls invalid is left out, and the list goes on
-- with the next one, as BIP 32 asks of a wallet. So is an index whose child has no
-- address of the kind ('DeriveAddr'). A key at depth 255 has no child, and
-- so an empty list: the requests refuse such a key before they read it
-- ('xPubDerivable'), and the test of the depth keeps the list from trying
-- two billion indices in vain.
--
-- = Several cores
--
-- The list is derived 64 indices at a time. Whoever reads into such a part
-- derives it from its start, and leaves the rest of the part as sparks to
-- the cores that have nothing to do. A busy store has none, and then the
-- reader derives them all, as it would without sparks.
deriveAddresses :: DeriveAddr n -> XPubKey -> Word32 -> [(Word32, Address n)]
deriveAddresses derive xpub start
  | xpub.depth == maxBound = []
  | otherwise = concatMap part (chunksOf 64 [start .. 0x7fffffff])
  where
    part is =
      let found = [(i,) <$> (childKey xpub i >>= derive) | i <- is]
       in foldr (par . derived) (catMaybes found) (drop 1 (chunksOf 8 found))
    derived = foldr (\found rest -> maybe () (\(_, a) -> a `seq` ()) found `seq` rest) ()

-- | Whether the store can derive the addresses of an extended public key,
-- and why not when it cannot. The store derives an address two levels below
-- the key, chain then index (@m\/0\/i@ and @m\/1\/i@), so each of the two
-- chains must have a key, below depth 255. A key at depth 254 or 255 does
-- not; nor does one of the keys for which BIP 32 calls a chain invalid, too
-- rare to meet.
--
-- The requests that take an xpub refuse such a key as they refuse any key
-- that they cannot read, with 400.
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
-- Taproot, so on it every type derives the legacy addresses: the type
-- given does nothing there.
--
-- Only a Taproot key can lack an address ('DeriveAddr'). The nested form
-- has one on every network with SegWit, the only networks on which
-- 'networkDerive' gives it.
deriveFunction :: (KnownChain n) => Network n -> DeriveType -> DeriveAddr n
deriveFunction net d = case knownChain net of
  SBitcoinCash -> Just . xPubAddr
  SBitcoin -> case d of
    DeriveNormal -> Just . xPubAddr
    DeriveP2SH -> Just . xPubCompatWitnessAddr
    DeriveP2WPKH -> Just . xPubWitnessAddr
    DeriveP2TR -> eitherToMaybe . xPubTaprootAddr

-- | The type of address that a network derives for a type asked: the same
-- on a network with SegWit, and the legacy type on one without, where
-- @derive@ does nothing ('deriveFunction'). Every request normalises the
-- type with this before anything uses it, so that the four types of one
-- key are one key on such a network: one entry of the cache, one watch of
-- the events, the same answer.
networkDerive :: Network n -> DeriveType -> DeriveType
networkDerive net d
  | net.segWit = d
  | otherwise = DeriveNormal

-- | An extended public key with its type normalised for the network
-- ('networkDerive').
networkXPubSpec :: Network n -> XPubSpec -> XPubSpec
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
-- depend on how the reads happened to be batched. The Redis cache keeps
-- exactly @gap@ unused addresses, so cached and uncached answers would
-- differ whenever a payment fell in an extra range.
--
-- = How the reads are batched
--
-- One read asks for addresses of both chains together: for each, as many as
-- are still needed to complete the gap if all of them turn out unused, or
-- half as many as the scan has gone through on that chain, if that is more.
-- So a large wallet takes a few reads that grow, not one for each gap. What
-- was read past the gap is dropped, and is not in the answer: it is at most
-- half as many addresses as the answer has.
--
-- = The most addresses
--
-- The last argument but two, @most@, is the most addresses that the scan
-- reads, of both chains together, used and unused (0 for no limit): the
-- number of balances of the answer. 'Nothing' when the key has more: the
-- scan stops before the read that the gap needs and that would pass @most@,
-- so the cost of a key that is too large is that of about @most@ addresses,
-- not of all of its own ('xPubTooLarge').
scanXPubBals ::
  (Monad m) =>
  ([Address n] -> m [Balance n]) ->
  Word32 ->
  Word32 ->
  Word32 ->
  [(Word32, Address n)] ->
  [(Word32, Address n)] ->
  m (Maybe [XPubBal n])
scanXPubBals getBals igap gap most ext chg = do
  let (first, rest) = splitAt (fromIntegral igap) ext
  if over (length first)
    then return Nothing
    else do
      ext1 <- balancesOf 0 first
      if all nullxb ext1
        then return (Just ext1)
        else go (branch 0 (length ext1) (reverse ext1) rest) (branch 1 0 [] chg)
  where
    g = fromIntegral gap :: Int
    over n = most > 0 && toInteger n > toInteger most
    nullxb b = nullBalance b.balance
    balancesOf m as = zipWith (\(n, _) b -> XPubBal {path = [m, n], balance = b}) as <$> getBals (map snd as)
    branch m keep acc later = settle Branch {chain = m, keep, acc, count = length acc, held = [], later}
    -- how many more addresses the gap needs, if all of them are unused
    needed b = max 0 (g - length (takeWhile nullxb (take g b.acc)))
    -- go through the balances at hand, as far as the gap needs
    settle b
      | n > 0, not (null b.held) = settle b {acc = reverse now <> b.acc, count = b.count + length now, held}
      | otherwise = b
      where
        n = needed b
        (now, held) = splitAt n b.held
    go e c
      -- also when nothing more is needed: a read may have gone past the most
      | over (e.count + length (need e) + c.count + length (need c)) = return Nothing
      | null (need e) && null (need c) = return (Just (found e <> found c))
      | otherwise = do
          let (nowE, laterE) = splitAt (size e) e.later
              (nowC, laterC) = splitAt (size c) c.later
          -- one read for both chains
          bs <- getBals (map snd (nowE <> nowC))
          let (bsE, bsC) = splitAt (length nowE) bs
          go
            (settle e {held = placed e nowE bsE, later = laterE})
            (settle c {held = placed c nowC bsC, later = laterC})
    need b = take (needed b) b.later
    -- a chain that has its gap reads nothing more
    size b = case needed b of
      0 -> 0
      n -> max n (b.count `div` 2)
    placed b = zipWith (\(n, _) x -> XPubBal {path = [b.chain, n], balance = x})
    -- up to the gap after the last used address, and the first of the chain
    -- that are kept in any case
    found b =
      let (ns, ys) = span nullxb b.acc
          gapped = reverse ys <> take g (reverse ns)
       in if length gapped >= b.keep then gapped else take b.keep (reverse b.acc)

-- | A chain of a key in the middle of its scan ('scanXPubBals').
data Branch n = Branch
  { chain :: !Word32,
    -- | how many addresses at the start of the chain to return in any case
    keep :: !Int,
    -- | the balances that the scan went through, newest first, and how many
    acc :: ![XPubBal n],
    count :: !Int,
    -- | balances read, after those
    held :: ![XPubBal n],
    -- | the addresses after those read
    later :: ![(Word32, Address n)]
  }

-- | The error of a request about an extended public key whose scan passes
-- the most addresses of the store (@--xpub-max-addresses@, 'scanXPubBals'):
-- 400, with the most in the message. The whole request is refused: an
-- answer about part of a wallet would show too little and not say so.
xPubTooLarge :: Word32 -> Except
xPubTooLarge most =
  UserError ("xpub addresses exceeded: more than " <> show most <> " (the most of the store, used and unused)")

-- | Summary of the balances of an extended public key, from the balances of its
-- addresses. The received total only counts external addresses, and the
-- indices are those of the last used external and change addresses.
xPubSummary :: [XPubBal n] -> XPubSummary
xPubSummary xbals =
  XPubSummary
    { confirmed = mconcat (map (.balance.confirmed) bs),
      unconfirmed = mconcat (map (.balance.unconfirmed) bs),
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
    rx = mconcat [b.balance.received | b <- xt]

-- | Number of transactions of an extended public key: the sum of those of
-- its addresses, from its balances. A transaction that touches several
-- addresses of the key counts once for each: the store does not walk the
-- history of a key to count it.
xPubTxCount :: [XPubBal n] -> Word64
xPubTxCount = sum . map (.balance.txs)

-- | Transaction with its metadata, or 'Nothing' if it is unknown.
getTransaction :: (KnownNetwork n) => StoreRead n -> TxHash -> IO (Maybe (Transaction n))
getTransaction r h = fmap (toTransactionWithId h) <$> r.getTxData h

-- | Many transactions, in the order of their hashes, read together. Each is
-- read by its id, so its id is not computed again ('toTransactionWithId').
getTransactions :: (KnownNetwork n) => StoreRead n -> [TxHash] -> IO [Maybe (Transaction n)]
getTransactions r hs = zipWith (fmap . toTransactionWithId) hs <$> r.getManyTxData hs

-- | The fewest transactions whose reading by key is shared with other
-- cores, eight: a shorter list is not worth a thread.
fewestShared :: Int
fewestShared = 8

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
blockTxPieces :: (KnownNetwork n) => StoreRead n -> Int -> BlockHead -> [(Int, IO [Transaction n])]
blockTxPieces r size b = byIds r size b (fmap catMaybes . getTransactions r)

-- | The transactions of a block as stored, in pieces as 'blockTxPieces'
-- reads them, each with 'getManyTxBytes'.
blockBytePieces :: StoreRead n -> Int -> BlockHead -> [(Int, IO [ByteString])]
blockBytePieces r size b = byIds r size b (fmap catMaybes . r.getManyTxBytes)

-- | The pieces of a block, each read from the ids of its page.
byIds :: StoreRead n -> Int -> BlockHead -> ([TxHash] -> IO a) -> [(Int, IO a)]
byIds r size b fetch = zip (map snd (pageSpans size b.count)) (map (>>= fetch) (r.getBlockTxIds size b))

-- | Whether a block of the main chain of Bitcoin, which Bitcoin Cash
-- shares up to its fork, has a coinbase whose id is the id of the
-- coinbase of another (BIP 30): blocks 91,722 and 91,880, and 91,812 and
-- 91,842. The database keeps one transaction of such an id, of the later
-- block; a block read whole has its own. So the queries of the
-- transactions of these four blocks read them by key.
sharesCoinbaseId :: Network n -> BlockHeight -> Bool
sharesCoinbaseId net height = net.name `elem` ["btc", "bch"] && height `elem` [91722, 91812, 91842, 91880]

-- | Transactions that match a short numeric identifier; see 'getNumTxData'.
getNumTransaction :: (KnownNetwork n) => StoreRead n -> Word64 -> IO [Transaction n]
getNumTransaction r i = map toTransaction <$> r.getNumTxData i

-- | The chain of a reader: its best block, where the searches end, and the
-- block of its main chain at a height, both read through the reader. A
-- request makes it of the reader of its view ("Haskoin.Store.ChainView"),
-- so that a search finds a block of that view, never one that the store
-- imported after it.
--
-- A reader without a best block, or whose best block it does not have,
-- is a corrupt database, and the search fails with what is missing.
chainOf :: StoreRead n -> ChainView
chainOf r = headerChainView top headerAt
  where
    top =
      r.getBestBlock >>= \case
        Nothing -> throwIO (userError "The view of the database has no best block")
        Just h ->
          r.getBlockHead h >>= \case
            Just b -> return (ChainHeader b.header b.height)
            Nothing -> throwIO (userError "The view of the database lacks its best block")
    headerAt height = do
      heads <- mapM r.getBlockHead =<< r.getBlocksAtHeight height
      return (listToMaybe [ChainHeader b.header b.height | Just b <- heads, b.main])

-- | First block in the main chain of the reader whose timestamp is at or
-- after the given time, or 'Nothing' if there is none: the block that its
-- chain names ('firstAtOrAfter', 'chainOf').
blockAtOrAfter :: StoreRead n -> UnixTime -> IO (Maybe (BlockData n))
blockAtOrAfter r q = (chainOf r).firstAtOrAfter q >>= maybe (return Nothing) r.getBlock

-- | Last block in the main chain of the reader whose timestamp is at or
-- before the given time, or 'Nothing' if there is none: the block that its
-- chain names ('lastAtOrBefore', 'chainOf').
blockAtOrBefore :: StoreRead n -> UnixTime -> IO (Maybe (BlockData n))
blockAtOrBefore r q = (chainOf r).lastAtOrBefore q >>= maybe (return Nothing) r.getBlock

-- | First block in the main chain of the reader whose median time past is
-- at or after the given time, or 'Nothing' if there is none.
--
-- The median time past of a block is read from the eleven blocks up to it,
-- and the search reads the blocks it halves on ('firstMtpAtOrAfter'). A
-- block missing there means a corrupt chain, and this raises an error that
-- names the missing block, rather than count the block as before or after
-- the time: an answer from such a chain could be any block.
blockAtOrAfterMTP :: StoreRead n -> UnixTime -> IO (Maybe (BlockData n))
blockAtOrAfterMTP r q =
  (chainOf r).firstMtpAtOrAfter q >>= \case
    Left e -> error ("blockAtOrAfterMTP: the database of headers is corrupt: " <> e)
    Right Nothing -> return Nothing
    Right (Just h) -> r.getBlock h

-- | A reader whose blocks list no transaction but their coinbase, if the
-- flag is 'True' (the parameter @notx@ of the API): it reads the row of a
-- block and one id, however many transactions the block has.
coinbaseOnly :: Bool -> StoreRead n -> StoreRead n
coinbaseOnly False r = r
coinbaseOnly True r = r {getBlock = one, getBlocks = manyReads one}
  where
    one h = r.getBlockHead h >>= mapM short
    short b = withTxIds b . concat <$> sequence (take 1 (r.getBlockTxIds 1 b))

-- | The subsidy of the block after the one at a height of the main chain of
-- a reader, in satoshi: that of the block that its miner may make next, a
-- tenth of that of a block of ten minutes once the chain up to that height
-- has switched to blocks of one minute, on Bitcoin Cash. The block after
-- the switching one is the first of one minute, so the chain up to that
-- height says it ('fasterBlocksHeight').
nextSubsidy :: (KnownNetwork n) => Network n -> StoreRead n -> BlockHeight -> IO Word64
nextSubsidy net r height = do
  switched <- fasterBlocksHeight net r.getBlockTime height
  return (blockSubsidy net switched (height + 1))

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
sortTxs :: [Tx n] -> [(Word32, Tx n)]
sortTxs = sortTxsWith txHash id

-- | 'sortTxs' for transactions that come with something else, given how to
-- get the hash and the transaction of each. The order is the one that
-- 'sortTxs' gives the same transactions.
--
-- It is for a caller that has the hashes already: a hash is two rounds of
-- SHA-256 over the whole transaction, dearer than the sort itself.
sortTxsWith :: forall a n. (a -> TxHash) -> (a -> Tx n) -> [a] -> [(Word32, a)]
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
-- 'Control.Monad.forever' sequences with @*>@, which a monad may leave at
-- its default @(id \<$ a) \<*> b@, so a loop that is polymorphic in its
-- monad and not specialised by GHC keeps an @\<*>@ continuation frame and
-- two thunks per iteration for its whole lifetime. Sequencing with @>>=@
-- only is a tail call.
loopForever :: (Monad m) => m a -> m b
loopForever action = go
  where
    go = action >>= \_ -> go
{-# INLINE loopForever #-}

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
unspentKey :: Unspent n -> (BlockRef, Down ByteString)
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

-- | 'mergeDescGroups' over streams of which some have a bound: such a
-- stream is not asked for its first item until the merge has come down to
-- its bound, which must be at least the key of every item of the stream.
-- So a merge of many streams that stops after a few items runs only the
-- streams that have the newest items, and a stream that costs a read to
-- start, such as a scan of the index of an address, costs nothing if the
-- page ends above it.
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
