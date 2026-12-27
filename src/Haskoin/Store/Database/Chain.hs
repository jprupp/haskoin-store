-- |
-- Module      : Haskoin.Store.Database.Chain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The reads of the chain over a view of the sediment folder.
-- "Haskoin.Store.Database.Query" gives them for the reader of a store, and
-- "Haskoin.Store.Database.Query.Pooled" puts the pool of the fleet on top.
--
-- A read takes a t'Chain': a t'ChainView', the read functions of one view
-- of the folder, and the blocks of the main chain in memory. A view does
-- not change, so a stream here holds no iterator: nothing to open or close.
-- The tables are those of "Haskoin.Store.Database.Schema", their records
-- those of "Haskoin.Store.Database.Records".
--
-- A read of a page takes the place of the chain where the page starts,
-- 'Nothing' for the newest.
module Haskoin.Store.Database.Chain
  ( -- * Views
    ChainView (..),
    Chain (..),
    LeftBlock (..),
    leftBlock,
    newChain,
    chainWith,
    readBlocks,

    -- * Blocks
    count,
    getBestBlock,
    getBlocksAtHeight,
    getBlockTime,
    getBlockHeight,
    recordAt,
    getBlockHead,
    getBlock,
    blockTxIds,
    txIdPages,
    txIdsFrom,

    -- * Histories of addresses
    getHistoryRow,
    rowEntries,
    Places,
    withPlaces,
    placeOf,
    placeAt,
    chainPlacesC,
    startNumber,
    historyC,
    historySkipC,
    historyPages,
    numbersTogether,
    chainRefsC,
    getTxHeads,
    getEntryHeads,
    getEntriesFrom,
    getSpanEntries,

    -- * Transactions
    Placed (..),
    findTx,
    findTxs,
    placedAt,
    getTxRef,
    getTxIdsNumbered,
    getTxIdsAt,
    getTxIdsIn,
    refPage,
    checkSlots,
    getChainSpender,
    outputSource,
    outputPlaces,
    chainSpendersOf,
    spendersAt,

    -- * Addresses
    getBalance,
    getBalances,
    getUnspent,
    chainTxsC,
    chainUnspentsC,
    chainUnspentsPastC,
    coinBatch,
    unspentsPast,
    unspentPages,
    unspentsTogether,

    -- * Tokens of Bitcoin Cash
    getTokBal,
    addressTokensC,
    withCategoryHolders,
    chainCatTxsC,
    chainCatUnspentsC,

    -- * Faults
    TxIdsMissing (..),
    NumberUnknown (..),
    PlaceUnknown (..),
    LeftBlockUnknown (..),
  )
where

import Conduit
  ( ConduitT,
    await,
    concatC,
    concatMapC,
    liftIO,
    mapMC,
    runConduit,
    sinkList,
    takeC,
    takeWhileC,
    yield,
    yieldMany,
    (.|),
  )
import Control.Exception (Exception (..), throwIO)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe qualified as BU
import Data.Bytewise (decode)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.List (nub)
import Data.List qualified as List
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, maybeToList)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (castPtr, plusPtr)
import Haskoin
  ( Address,
    BlockHash,
    BlockHeight,
    KnownNetwork,
    Network,
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxHash,
    TxOut (..),
    blockHashToHex,
    eitherToMaybe,
    headerHash,
    scriptToAddressBS,
  )
import Haskoin.Store.BlockHead (BlockHead (..), withTxIds)
import Haskoin.Store.Codec (decodeSmall, encodeSmall)
import Haskoin.Store.Common (Pages, PagesOf (..), firstOf, orderedPages)
import Haskoin.Store.Cores (Fan, Grain (..), manyReads, shared)
import Haskoin.Store.Data
  ( Balance,
    BlockData,
    BlockRef (..),
    Spender (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    zeroBalance,
  )
import Haskoin.Store.Database.Blocks (Blocks)
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Metrics (DataMetrics (..))
import Haskoin.Store.Database.Records
  ( AddressKey,
    AddressesKey (..),
    BlockRecord (..),
    Entry (..),
    OutVal (..),
    TokBalVal,
    TokensKey (..),
    TxRecord (..),
    addressKey,
    addressKeyBytes,
    addressKeyFrom,
    addressKeySize,
    balanceKey,
    blockRecordSize,
    catOutPrefix,
    catTxPrefix,
    coinKey,
    coinOrder,
    coinPrefix,
    countEntries,
    decodeAddressesKey,
    decodeBalance,
    decodeBlockRecord,
    decodeCatOut,
    decodeCatTx,
    decodeCoin,
    decodeCoinKey,
    decodeEntries,
    decodeSpender,
    decodeTokBal,
    decodeTokensKey,
    decodeTxId,
    decodeTxNumber,
    decodeTxRecord,
    holderPrefix,
    newestEntries,
    recordHead,
    rowKey,
    rowNumbers,
    spanOf,
    tokBalPrefix,
    tokensKey,
    txRecordSize,
    txidKey,
    txidKeyOfIndex,
    valToBalance,
  )
import Haskoin.Store.Database.RefPage (RefPage (..))
import Haskoin.Store.Database.Schema
  ( Name,
    addressesName,
    blocksName,
    coinsKeySize,
    coinsName,
    spendersName,
    tokensKeySize,
    tokensName,
    txidsName,
    txsName,
  )
import Haskoin.Store.Database.Types (BlockFileVal)
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Haskoin.Store.Settled.Files.Spenders qualified as Settled (Spender (..))
import Sediment.Schema (StepId (..))
import System.Metrics.StatsD (incrementCounter)

-------------------------------------------------------------------------------
-- Views
-------------------------------------------------------------------------------

-- | The reads of one view of the folder, by the name of a table: those of
-- the handle of the library (@Sediment.element@, @slot@, @candidates@,
-- @find@, @range@, @count@, @tag@, @viewStep@), with the view and the
-- table given. The cut-over makes one from a @Sediment.View@; the tests
-- make one of maps.
data ChainView = ChainView
  { -- | at most so many records of an array from the record of a number,
    -- one after the other: fewer at the end
    element :: Name -> Word64 -> Int -> IO ByteString,
    -- | at most so many slots from the slot of a number: 'Nothing' for
    -- an empty one; fewer at the end
    slot :: Name -> Word64 -> Int -> IO [Maybe ByteString],
    -- | the payloads of a key of an index, to be confirmed
    candidates :: Name -> ByteString -> IO [ByteString],
    -- | the value of a key of a run, if it has one
    find :: Name -> ByteString -> IO (Maybe ByteString),
    -- | the keys of a run from a key up, with their values, as a pull
    range :: Name -> ByteString -> IO (IO (Maybe (ByteString, ByteString))),
    -- | the records of an array, or the slots of a slots table
    count :: Name -> Word64,
    -- | the newest value of a tag
    tag :: ByteString -> Maybe ByteString,
    -- | the step of the view, 'Nothing' for an empty folder
    step :: Maybe StepId
  }

-- | A block that this process took back: not in the arrays of the view
-- any more, kept with the ids of its transactions and where the node's
-- files hold it, which still serve its bytes. Its head has
-- @main = False@.
data LeftBlock = LeftBlock
  { hash :: !BlockHash,
    head :: !BlockHead,
    txids :: ![TxHash],
    places :: !BlockFileVal
  }

-- | What the reads read: a view, the blocks of the main chain (a part of
-- each record of @blocks@, read once: "Haskoin.Store.Database.Blocks"), and
-- the blocks taken back, newest first.
data Chain n = Chain
  { view :: !ChainView,
    net :: !(Network n),
    blocks :: !Blocks,
    left :: ![LeftBlock],
    -- | the seeded hash of the folder, of at least 12 bytes
    -- ('Haskoin.Store.Database.Records.addressKey')
    keyed :: ByteString -> ByteString,
    -- | the bits of a number below its span
    spanBits :: !Int,
    metrics :: !(Maybe DataMetrics)
  }

-- | A t'Chain' of a view, with its blocks read from it ('readBlocks'), or
-- why they are refused.
newChain ::
  Network n ->
  (ByteString -> ByteString) ->
  Int ->
  Maybe DataMetrics ->
  [LeftBlock] ->
  ChainView ->
  IO (Either String (Chain n))
newChain net keyed spanBits metrics left view =
  fmap (chainWith net keyed spanBits metrics left view) <$> readBlocks view Blocks.noBlocks

-- | A t'Chain' of a view and its blocks, which must be those of the view's
-- step ('readBlocks').
chainWith ::
  Network n ->
  (ByteString -> ByteString) ->
  Int ->
  Maybe DataMetrics ->
  [LeftBlock] ->
  ChainView ->
  Blocks ->
  Chain n
chainWith net keyed spanBits metrics left view blocks =
  Chain {view, net, blocks, left, keyed, spanBits, metrics}

-- | The blocks of a view, given those of another step, or why they are
-- refused. Blocks above the last one that both have are dropped, and the
-- records of those that are missing are read, so many at a time that the
-- bytes of all of them are never held at once. It reads nothing when the
-- blocks given are those of the view.
readBlocks :: ChainView -> Blocks -> IO (Either String Blocks)
readBlocks view before = case view.step of
  Nothing -> return (Right Blocks.noBlocks)
  Just tip -> do
    let total = fromIntegral (view.count blocksName) :: Int
        same h = (encodeSmall <$> Blocks.hashAt before (fromIntegral h)) == Just tip.hash
    if total == fromIntegral tip.height + 1
      then
        if Blocks.size before >= total && same (total - 1)
          then return (Right (Blocks.truncate total before))
          else do
            common <- lastShared (min total (Blocks.size before))
            added <- addUpTo total (Blocks.truncate common before)
            return $ do
              blocks <- added
              if (encodeSmall <$> Blocks.hashAt blocks tip.height) == Just tip.hash
                then Right $! Blocks.indexed blocks
                else Left ("the last of the " <> show total <> " blocks is not the block of the view's step")
      else return (Left ("the view is at height " <> show tip.height <> " and has " <> show total <> " blocks"))
  where
    -- each read ends where a chunk of the blocks does
    addUpTo total blocks
      | missing <= 0 = return (Right blocks)
      | otherwise = do
          bytes <- view.element blocksName (fromIntegral from) n
          if BS.length bytes == n * blockRecordSize
            then either (return . Left) (addUpTo total) (Blocks.append bytes blocks)
            else return (Left (short total (BS.length bytes) n from))
      where
        from = Blocks.size blocks
        missing = total - from
        n = min missing (Blocks.chunkRows - from `mod` Blocks.chunkRows)
    short total bytes n from =
      unwords
        [ "the view has",
          show total,
          "blocks, and gives",
          show bytes,
          "bytes of",
          show n,
          "of them from height",
          show from
        ]
    -- how many blocks from the genesis block up are the same, of so many
    lastShared 0 = return 0
    lastShared n = do
      bytes <- view.element blocksName (fromIntegral (n - 1)) 1
      if ((.hash) <$> eitherToMaybe (decodeBlockRecord bytes)) == Blocks.hashAt before (fromIntegral (n - 1))
        then return n
        else lastShared (n - 1 :: Int)

-- | Records of a size, one after the other.
records :: Int -> ByteString -> [ByteString]
records size bytes
  | BS.null bytes = []
  | otherwise = BS.take size bytes : records size (BS.drop size bytes)

-- | The keys of a run from a key up, with their values, in key order.
rangeC :: ChainView -> Name -> ByteString -> ConduitT i (ByteString, ByteString) IO ()
rangeC view name from = liftIO (view.range name from) >>= go
  where
    go next =
      liftIO next >>= \case
        Nothing -> return ()
        Just kv -> yield kv >> go next

-- | 'rangeC' from a key while the keys start with a prefix.
prefixC :: ChainView -> Name -> ByteString -> ByteString -> ConduitT i (ByteString, ByteString) IO ()
prefixC view name prefix from = rangeC view name from .| takeWhileC (\(k, _) -> prefix `BS.isPrefixOf` k)

-- | A prefix with zeros after it to a size: the first key of a run that
-- has the prefix.
padded :: Int -> ByteString -> ByteString
padded size bytes = bytes <> BS.replicate (size - BS.length bytes) 0

-- | Count something in the metrics, if they are enabled.
count :: Chain n -> (DataMetrics -> IO ()) -> IO ()
count c f = mapM_ f c.metrics

-- | A read that does not decode: the folder contradicts itself.
orFail :: String -> Either String a -> IO a
orFail what = either (throwIO . userError . ((what <> ": ") <>)) return

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | The whole record of a block of the main chain, given its height and its
-- hash, which 'blocks' has: one read of the view. The blocks in memory are
-- those of the same view, so the record is that of the block. One of another
-- block is an error: the folder contradicts itself.
recordAt :: Chain n -> BlockHeight -> BlockHash -> IO BlockRecord
recordAt c height h = do
  record <- orFail "blocks" . decodeBlockRecord =<< c.view.element blocksName (fromIntegral height) 1
  unless (record.hash == h) $
    throwIO . userError . unwords $
      ["blocks: the record at height", show height, "is that of block", hex record.hash <> ", not of", hex h]
  return record
  where
    hex = show . blockHashToHex

-- | Hash of the best block, if the folder has any.
getBestBlock :: Chain n -> IO (Maybe BlockHash)
getBestBlock c = do
  count c $ \s -> incrementCounter s.dataBestCount 1
  return ((.hash) <$> Blocks.newest c.blocks)

-- | Hashes of the blocks at a height: of the main chain, then those taken
-- back, newest first.
getBlocksAtHeight :: Chain n -> BlockHeight -> IO [BlockHash]
getBlocksAtHeight c h = do
  let found = maybeToList (Blocks.hashAt c.blocks h) <> [l.hash | l <- c.left, l.head.height == h]
  unless (null found) $ count c $ \s -> incrementCounter s.dataBlockCount (length found)
  return found

-- | The time in the header of the block of the main chain at a height, from
-- memory. It is what 'Haskoin.Network.fasterBlocksHeight' asks for to find
-- where a chain of Bitcoin Cash switched to one-minute blocks, for the subsidy
-- of a block. A height above the best block is an error, rather than a time
-- that would move the switch.
getBlockTime :: Chain n -> BlockHeight -> IO Word32
getBlockTime c height = maybe (throwIO (userError missing)) return (Blocks.timeAt c.blocks height)
  where
    missing = "The database has no block of the main chain at height " <> show height

-- | The height of a block, of the main chain or taken back, from memory.
getBlockHeight :: Chain n -> BlockHash -> IO (Maybe BlockHeight)
getBlockHeight c h =
  return $! case Blocks.heightOf c.blocks h of
    Nothing -> (.head.height) <$> leftBlock c h
    found -> found

-- | The head of a block, without the ids of its transactions: of the main
-- chain, which takes a read of its record ('recordAt'), or one taken back.
-- Its slot is its first tx number.
getBlockHead :: Chain n -> BlockHash -> IO (Maybe BlockHead)
getBlockHead c h = do
  found <- case Blocks.heightOf c.blocks h of
    Just height -> Just . recordHead height <$> recordAt c height h
    Nothing -> return ((.head) <$> leftBlock c h)
  mapM_ (\_ -> count c $ \s -> incrementCounter s.dataBlockCount 1) found
  return found

-- | A block taken back, by its hash.
leftBlock :: Chain n -> BlockHash -> Maybe LeftBlock
leftBlock c h = List.find (\l -> l.hash == h) c.left

-- | Data of a block, with the ids of all its transactions: of @txs@ for a
-- block of the main chain, those kept for one taken back.
getBlock :: Chain n -> BlockHash -> IO (Maybe (BlockData n))
getBlock c h =
  getBlockHead c h >>= \case
    Nothing -> return Nothing
    Just b -> Just . withTxIds b <$> blockTxIds c b

-- | @txs@ does not hold records that a read names: the number of the
-- first asked, and how many were asked.
data TxIdsMissing = TxIdsMissing !Word64 !Int
  deriving (Eq, Show)

instance Exception TxIdsMissing where
  displayException (TxIdsMissing from n) =
    "The view names " <> show n <> " transactions from number " <> show from <> ", and txs does not hold them all"

-- | The ids of all the transactions of a block, in its order, from its
-- head: one read.
blockTxIds :: Chain n -> BlockHead -> IO [TxHash]
blockTxIds c b = txIdsFrom c b 0 b.count

-- | The ids of the transactions of a block, in pages of the size given:
-- one independent action a page, in the order of the block.
txIdPages :: Chain n -> BlockHead -> Int -> [IO [TxHash]]
txIdPages c b n = [txIdsFrom c b start k | (start, k) <- spans]
  where
    step = max 1 n
    spans = [(start, min step (b.count - start)) | start <- [0, step .. b.count - 1]]

-- | The ids of so many transactions of a block from a position, given its
-- head ('getBlockHead'): one read of @txs@, or those kept of a block taken
-- back. The head may be of another view: where the block is in this one is
-- looked up by its hash, so the ids are never those of another block.
txIdsFrom :: Chain n -> BlockHead -> Int -> Int -> IO [TxHash]
txIdsFrom c b start n
  | n <= 0 = return []
  | Just block <- Blocks.numbersAt c.blocks =<< Blocks.heightOf c.blocks h = do
      let from = block.first + fromIntegral start
      bytes <- c.view.element txsName from n
      unless (BS.length bytes == n * txRecordSize) $ throwIO (TxIdsMissing from n)
      orFail "txs" (mapM idIn (records txRecordSize bytes))
  | Just l <- leftBlock c h,
    ids <- take n (drop start l.txids),
    length ids == n =
      return ids
  | otherwise = throwIO (LeftBlockUnknown h)
  where
    h = headerHash b.header

-- | A block that the view does not hold with all the ids asked, neither in
-- the main chain nor among those taken back.
newtype LeftBlockUnknown = LeftBlockUnknown BlockHash
  deriving (Eq, Show)

instance Exception LeftBlockUnknown where
  displayException (LeftBlockUnknown h) =
    "The view does not hold the ids asked of the transactions of the block " <> show h

-------------------------------------------------------------------------------
-- Histories
-------------------------------------------------------------------------------

-- | The address key of an address in this folder.
keyOf :: (KnownNetwork n) => Chain n -> Address n -> AddressKey
keyOf c = addressKey c.keyed

-- | The entries of the row of the history of an address in a span,
-- newest first; none for a row that is not there.
getHistoryRow :: (KnownNetwork n) => Chain n -> Address n -> Word32 -> IO [Entry]
getHistoryRow c a sp
  | sp == maxBound = return []
  | otherwise =
      c.view.find addressesName (rowKey (keyOf c a) sp) >>= \case
        Nothing -> return []
        Just row -> rowEntries c a sp row

-- | The entries of the bytes of a row of the history of an address: an
-- error when they do not decode.
rowEntries :: Chain n -> Address n -> Word32 -> ByteString -> IO [Entry]
rowEntries c a sp bytes =
  case decodeEntries c.spanBits sp bytes of
    Right es -> return es
    Left e -> throwIO (userError ("row of the history of " <> show a <> ", span " <> show sp <> ": " <> e))

-- | What finds the block of a tx number: the blocks in memory, and the
-- block found last, as the numbers of a history come many to a block.
data Places = Places !Blocks !(IORef Blocks.Numbers)

-- | Run an action with the t'Places' of a chain.
withPlaces :: Chain n -> (Places -> IO a) -> IO a
withPlaces c f = newIORef Blocks.noNumbers >>= f . Places c.blocks

-- | The place in the chain of the transaction of a number. A number of no
-- block is an error: the folder contradicts itself.
placeOf :: Places -> Word64 -> IO BlockRef
placeOf (Places blocks found) n = do
  before <- readIORef found
  if n `Blocks.within` before
    then return $! placeIn before n
    else do
      block <- numbered blocks n
      writeIORef found block
      return $! placeIn block n

-- | 'placeOf' with the slot of the transaction, where its id is: its
-- number, in @txs@.
placeAt :: Places -> Word64 -> IO (BlockRef, Word64)
placeAt p n = do
  ref <- placeOf p n
  return (ref, n)

-- | The place of a number, without a t'Places'.
refOf :: Chain n -> Word64 -> IO BlockRef
refOf c n = do
  block <- numbered c.blocks n
  return $! placeIn block n

-- | The block that holds a number: one of no block is an error.
numbered :: Blocks -> Word64 -> IO Blocks.Numbers
numbered blocks n = maybe (throwIO (NumberUnknown n)) return (Blocks.blockOfNumber blocks n)

-- | The place of a number of a block.
placeIn :: Blocks.Numbers -> Word64 -> BlockRef
placeIn block n = BlockRef {height = block.height, position = fromIntegral (n - block.first)}

-- | A number that no block of the main chain holds: the folder
-- contradicts itself.
newtype NumberUnknown = NumberUnknown Word64
  deriving (Eq, Show)

instance Exception NumberUnknown where
  displayException (NumberUnknown n) =
    "The view has a record with the tx number " <> show n <> ", which no block of the main chain holds"

-- | The number of the last transaction of the main chain at or before a
-- place: 'Nothing' when the main chain has no block at its height, which
-- is then above the best block. A place of the pool is above every
-- number.
startNumber :: Chain n -> BlockRef -> IO (Maybe Word64)
startNumber c = \case
  BlockRef {height, position} -> return $ case Blocks.numbersAt c.blocks height of
    Just b
      | b.end > b.first -> Just (min (b.first + fromIntegral position) (b.end - 1))
      | otherwise -> Just b.first
    Nothing -> Nothing
  MemRef {} -> return Nothing

-- | The span of a number, if a row key can hold it: one of a number past
-- every span is above the whole history.
spanAt :: Chain n -> Word64 -> Maybe Word32
spanAt c n
  | s >= fromIntegral (maxBound :: Word32) = Nothing
  | otherwise = Just (fromIntegral s)
  where
    s = n `shiftR` c.spanBits

-- | Where the rows of the history of an address start for a number: the
-- row of its span, or the newest row.
historyFrom :: (KnownNetwork n) => Chain n -> Address n -> Maybe Word64 -> (ByteString, ByteString)
historyFrom c a start = (prefix, from)
  where
    ak = keyOf c a
    prefix = addressKeyBytes ak
    -- the newest row has the key with sub 1, past the balance
    from = case start >>= spanAt c of
      Just sp -> rowKey ak sp
      Nothing -> prefix <> BS.pack [0, 0, 0, 1]

-- | The rows of the history of an address from where 'historyFrom' says,
-- by span, newest first.
historyRowsC :: (KnownNetwork n) => Chain n -> Address n -> Maybe Word64 -> ConduitT i (Word32, ByteString) IO ()
historyRowsC c a start = prefixC c.view addressesName prefix from .| mapMC row .| concatC
  where
    (prefix, from) = historyFrom c a start
    row (k, v) = case decodeAddressesKey k of
      Right (RowOf _ sp) -> return (Just (sp, v))
      Right (BalanceOf _) -> return Nothing
      Left e -> throwIO (userError ("a key of the history of " <> show a <> ": " <> e))

-- | The entries of the history of an address, newest first, from a number
-- down, or from its newest if none.
historyC :: (KnownNetwork n) => Chain n -> Address n -> Maybe Word64 -> ConduitT i Entry IO ()
historyC c a start = historySkipC c a start 0

-- | The entries of the history of an address as 'historyC' gives them,
-- after so many are passed over: a row whose entries are all passed over
-- is counted, not decoded.
historySkipC :: (KnownNetwork n) => Chain n -> Address n -> Maybe Word64 -> Int -> ConduitT i Entry IO ()
historySkipC c a start skip = historyRowsC c a start .| go skip
  where
    go n =
      await >>= \case
        Nothing -> return ()
        Just (sp, bytes)
          | n > 0,
            maybe True ((/= sp) . spanOf c.spanBits) start,
            Right k <- countEntries bytes,
            k <= n ->
              go (n - k)
          | otherwise -> entries sp bytes n >>= go
    entries sp bytes = each (newestEntries c.spanBits sp bytes)
      where
        each [] k = return k
        each (Left e : _) _ =
          liftIO (throwIO (userError ("row of the history of " <> show a <> ", span " <> show sp <> ": " <> e)))
        each (Right e : es) k
          | not (keep e) = each es k
          | k > 0 = each es (k - 1)
          | otherwise = yield e >> each es 0
    keep :: Entry -> Bool
    keep e = maybe True (e.number <=) start

-- | The numbers of the transactions of several addresses, newest first and
-- each once: those known, each list newest first, and those of the history
-- of each address asked for, from a number down, so many at most. The
-- histories are read with the help of the cores that are free, each one's
-- numbers at once.
numbersTogether ::
  (KnownNetwork n) =>
  Fan ->
  Chain n ->
  [VU.Vector Word64] ->
  [(Address n, Maybe Word64, Int)] ->
  IO (VU.Vector Word64)
numbersTogether fan c known asked = do
  found <- shared fan Grain {least = 16, size = 4} (fmap union . manyReads numbers) asked
  return (union (known <> found))
  where
    numbers (a, from, most) = do
      Pages ns _ <- historyPages c a from 0 most maxBound return
      return ns
    union = \case
      [] -> VU.empty
      [ns] -> ns
      nss -> union (pairs nss)
    pairs = \case
      a : b : more -> merge a b : pairs more
      one -> one
    merge a b = VU.unfoldrN (VU.length a + VU.length b) (next a b) (0, 0)
    next :: VU.Vector Word64 -> VU.Vector Word64 -> (Int, Int) -> Maybe (Word64, (Int, Int))
    next a b (i, j) = case (a VU.!? i, b VU.!? j) of
      (Nothing, Nothing) -> Nothing
      (Just x, Nothing) -> Just (x, (i + 1, j))
      (Nothing, Just y) -> Just (y, (i, j + 1))
      (Just x, Just y) -> case compare x y of
        GT -> Just (x, (i + 1, j))
        LT -> Just (y, (i, j + 1))
        EQ -> Just (x, (i + 1, j + 1))

-- | The numbers of the history of an address as 'historySkipC' gives
-- them, at most so many (none for no limit), in pages of so many, the
-- first one shorter ('firstOf'), each made into a page of any type by an
-- action: the first page now, each later one when its action runs, in order
-- ('orderedPages'), from where the one before it stopped. One strict loop
-- over the rows for each page, with the numbers of a row in one array
-- ('rowNumbers').
historyPages ::
  forall n p.
  (KnownNetwork n) =>
  Chain n ->
  Address n ->
  Maybe Word64 ->
  Int ->
  Int ->
  Int ->
  (VU.Vector Word64 -> IO p) ->
  IO (PagesOf p)
historyPages c a start skip most size make = do
  pull <- c.view.range addressesName from
  ended <- newIORef False
  let nextRow =
        readIORef ended >>= \case
          True -> return Nothing
          False ->
            pull >>= \case
              Just (k, v) | prefix `BS.isPrefixOf` k -> case decodeAddressesKey k of
                Right (RowOf _ sp) -> return (Just (sp, v))
                Right (BalanceOf _) -> nextRow
                Left e -> throwIO (userError ("a key of the history of " <> show a <> ": " <> e))
              _ -> writeIORef ended True >> return Nothing
      -- a page of at most @size@ numbers within what is left of the
      -- limit: the numbers held from the rows read before, then rows
      -- until it is full; and what is held and left after it, if there
      -- may be more
      page len skipping held left' = go skipping [held] (VU.length held)
        where
          want = min len left'
          go skipping' acc !got
            | got >= want = done acc True
            | otherwise =
                nextRow >>= \case
                  Nothing -> done acc False
                  Just row -> do
                    (skipping'', acc', got') <- eat skipping' acc got row
                    go skipping'' acc' got'
          done acc more =
            let numbers = case filter (not . VU.null) acc of
                  [one] -> one
                  some -> VU.concat (reverse some)
                (shown, kept) = VU.splitAt want numbers
                left'' = left' - VU.length shown
             in return (shown, if (more || not (VU.null kept)) && left'' > 0 then Just (kept, left'') else Nothing)
      step (held, left') =
        page size (Right ()) held left' >>= \case
          (numbers, next)
            | VU.null numbers -> return Nothing
            | otherwise -> return (Just (make numbers, next))
  (first, next) <- page (firstOf size) (Left skip) VU.empty (if most <= 0 then maxBound else most)
  made <- make first
  case next of
    Nothing -> return (Pages made [])
    Just s -> Pages made <$> orderedPages s step
  where
    (prefix, from) = historyFrom c a start
    -- the numbers of a row, newest first, after the offset if it is not
    -- used up: a row whose numbers are all passed over is counted, not
    -- decoded, unless it is the row of the start
    eat ::
      Either Int () ->
      [VU.Vector Word64] ->
      Int ->
      (Word32, ByteString) ->
      IO (Either Int (), [VU.Vector Word64], Int)
    eat skipping acc !got (sp, v) = case skipping of
      Left n
        | n > 0,
          maybe True ((/= sp) . spanOf c.spanBits) start,
          Right k <- countEntries v,
          k <= n ->
            return (Left (n - k), acc, got)
      _ -> do
        numbers <- either (throwIO . userError . bad sp) return (rowNumbers c.spanBits sp v)
        let kept = maybe numbers (\s -> VU.dropWhile (> s) numbers) start
            n = either id (const 0) skipping
            shown = VU.drop n kept
            skipping' = if n > VU.length kept then Left (n - VU.length kept) else Right ()
        return (skipping', shown : acc, got + VU.length shown)
    bad sp e = "row of the history of " <> show a <> ", span " <> show sp <> ": " <> e

-- | The places of the transactions of the history of an address, newest
-- first, from a number down ('historyC').
chainRefsC :: (KnownNetwork n) => Chain n -> Places -> Address n -> Maybe Word64 -> ConduitT i BlockRef IO ()
chainRefsC c p a start = historyC c a start .| mapMC (placeOf p . (.number))

-- | 'chainRefsC' with the slot of each, its number ('placeAt').
chainPlacesC ::
  (KnownNetwork n) =>
  Chain n ->
  Places ->
  Address n ->
  Maybe Word64 ->
  ConduitT i (BlockRef, Word64) IO ()
chainPlacesC c p a start = historyC c a start .| mapMC (placeAt p . (.number))

-- | The places of the newest transactions of each of some addresses, at
-- most so many of each, newest first, in the order of the addresses.
getTxHeads :: (KnownNetwork n) => Chain n -> Int -> [Address n] -> IO [[BlockRef]]
getTxHeads _ _ [] = return []
getTxHeads c n as = withPlaces c $ \places -> getEntryHeads c n as >>= mapM (mapM (placeOf places . (.number)))

-- | The newest entries of the history of each address, at most so many,
-- newest first, in the order of the addresses.
getEntryHeads :: (KnownNetwork n) => Chain n -> Int -> [Address n] -> IO [[Entry]]
getEntryHeads c n = manyReads (\a -> runConduit (historyC c a Nothing .| takeC n .| sinkList))

-- | The entries of the history of each address with a number at or above
-- one, newest first, in the order of the addresses.
getEntriesFrom :: (KnownNetwork n) => Chain n -> Word64 -> [Address n] -> IO [[Entry]]
getEntriesFrom c lo =
  manyReads (\a -> runConduit (historyC c a Nothing .| takeWhileC ((>= lo) . (.number)) .| sinkList))

-- | The entries of each address in one span of numbers, in the order of
-- the addresses, each given by its bytes ('Data.Bytewise.encode'): the
-- row of each, none for an address without one.
getSpanEntries :: forall n. (KnownNetwork n) => Chain n -> Word32 -> [ByteString] -> IO [[Entry]]
getSpanEntries c sp = manyReads entries
  where
    entries bytes
      | sp == maxBound = return []
      | otherwise = do
          ak <- orFail "an address key" (addressKeyFrom (BS.take addressKeySize (c.keyed bytes)))
          c.view.find addressesName (rowKey ak sp) >>= \case
            Nothing -> return []
            Just row -> case decodeEntries c.spanBits sp row of
              Right es -> return es
              Left e ->
                throwIO (userError ("row of the history of " <> named bytes <> ", span " <> show sp <> ": " <> e))
    named bytes = either (const (show bytes)) show (decodeSmall bytes :: Either String (Address n))

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | A transaction of the main chain, with its record in @txs@.
data Placed = Placed
  { number :: !Word64,
    ref :: !BlockRef,
    record :: !TxRecord,
    -- | the record of the next transaction of its block: 'Nothing' for the
    -- last
    next :: !(Maybe TxRecord)
  }

-- | A transaction of the main chain by its id: the candidates of @txids@,
-- each confirmed by its record in @txs@, which says where it is too; the
-- highest of a txid that the chain has twice (BIP 30).
findTx :: Chain n -> TxHash -> IO (Maybe Placed)
findTx c th = do
  numbers <- candidatesOf c (txidKey th)
  candidates <- mapM (\n -> (n,) <$> twoRecords c n) numbers
  let confirmed = Map.fromList [(n, recs) | (n, recs@(t : _)) <- candidates, t.txid == th]
  mapM (uncurry (placed c)) (Map.lookupMax confirmed)

-- | Those of some transactions that the main chain has, in their order.
findTxs :: Chain n -> [TxHash] -> IO [(TxHash, Placed)]
findTxs c ths = do
  found <- catMaybes <$> manyReads (\th -> fmap (th,) <$> findTx c th) ths
  count c $ \s -> incrementCounter s.dataTxCount (length found)
  return found

-- | The transaction at a place of the main chain.
placedAt :: Chain n -> BlockRef -> IO Placed
placedAt c ref = do
  n <- numberAt c ref
  twoRecords c n >>= placed c n

-- | The records in @txs@ of a number and of the next one, where @txs@
-- holds them, in one read.
twoRecords :: Chain n -> Word64 -> IO [TxRecord]
twoRecords c n = c.view.element txsName n 2 >>= orFail "txs" . mapM decodeTxRecord . records txRecordSize

-- | The transaction of a number, given its record and the next one.
placed :: Chain n -> Word64 -> [TxRecord] -> IO Placed
placed c n recs = do
  block <- numbered c.blocks n
  let made record next = Placed {number = n, ref = placeIn block n, record, next}
  case recs of
    t : rest
      | n + 1 == block.end -> return (made t Nothing)
      | u : _ <- rest -> return (made t (Just u))
    _ -> throwIO (TxIdsMissing n 2)

-- | The tx numbers that @txids@ gives for a key, each once: to be confirmed.
candidatesOf :: Chain n -> ByteString -> IO [Word64]
candidatesOf c key = do
  payloads <- c.view.candidates txidsName key
  map fromIntegral . nub <$> orFail "a payload of txids" (mapM decodeTxNumber payloads)

-- | The ids of the transactions of the main chain with a numeric identifier
-- of the Blockchain.info API ('txidKeyOfIndex'), each once.
getTxIdsNumbered :: Chain n -> Word64 -> IO [TxHash]
getTxIdsNumbered c i = do
  let key = txidKeyOfIndex i
  ids <- candidatesOf c key >>= mapM (\n -> idsOfNumbers c [n])
  return (nub [h | h <- concat ids, txidKey h == key])

-- | Where a confirmed transaction is in the chain, if it is.
getTxRef :: Chain n -> TxHash -> IO (Maybe BlockRef)
getTxRef c th = do
  count c $ \s -> incrementCounter s.dataTxCount 1
  fmap (.ref) <$> findTx c th

-- | A place in the chain where the main chain has no transaction.
newtype PlaceUnknown = PlaceUnknown BlockRef
  deriving (Eq, Show)

instance Exception PlaceUnknown where
  displayException (PlaceUnknown ref) =
    "A read names the place " <> show ref <> ", where no block of the main chain has a transaction"

-- | The ids of transactions by their slots, which are their numbers, in
-- the order asked, a number asked twice too. The numbers are read in their
-- own order, each once: one read for each run of them close together (each
-- within 100 of the one before, the run at most 1,024 long). The runs are
-- read many at once ('manyReads').
getTxIdsIn :: Chain n -> [(Word64, BlockRef)] -> IO [TxHash]
getTxIdsIn c refs = idsOfNumbers c (map fst refs)

-- | The ids of transactions by their numbers, as 'getTxIdsIn' reads them.
idsOfNumbers :: Chain n -> [Word64] -> IO [TxHash]
idsOfNumbers c asked = do
  found <- IntMap.fromDistinctAscList . concat <$> manyReads (idsOfRun c) (runs distinct)
  mapM (\n -> maybe (throwIO (TxIdsMissing (fromIntegral n) 1)) return (IntMap.lookup n found)) numbers
  where
    numbers = map fromIntegral asked
    distinct = IntSet.toAscList (IntSet.fromList numbers)
    runs [] = []
    runs (lo : more) = let (run, rest) = close lo lo more in (lo, lo : run) : runs rest
    close lo before (n : more)
      | n - before <= 100, n - lo < 1024 = let (run, rest) = close lo n more in (n : run, rest)
    close _ _ more = ([], more)

-- | The ids of some numbers of transactions, in one read from the first of
-- them, given with them, to the last. A number past the end has none.
idsOfRun :: Chain n -> (Int, [Int]) -> IO [(Int, TxHash)]
idsOfRun c (lo, run) = do
  bytes <- c.view.element txsName (fromIntegral lo) (last run - lo + 1)
  forM [(n, BS.drop ((n - lo) * txRecordSize) bytes) | n <- run, BS.length bytes >= (n - lo + 1) * txRecordSize] $
    \(n, one) -> orFail "txs" (idIn one) >>= \ !h -> return (n, h)

-- | The transactions of numbers, in the order given: the numbers of a
-- history, newest first, read as 'getTxIdsIn' reads them, but with no
-- value made for any one of them. A read takes the numbers that go down
-- from the one before by at most 100, to less than 1,024 below its first;
-- a number above the one before it starts another.
refPage :: Chain n -> VU.Vector Word64 -> IO RefPage
refPage c numbers = do
  places <- either (throwIO . NumberUnknown) return (Blocks.placesOf c.blocks numbers)
  ids <- BI.create (32 * total) $ \out -> void (manyReads (readRun out) (runsFrom 0))
  return RefPage {ids, places}
  where
    total = VU.length numbers
    number = VU.unsafeIndex numbers
    runsFrom start
      | start >= total = []
      | otherwise = let end = runEnd (number start) (start + 1) in (start, end) : runsFrom end
    readRun out (start, end) = do
      let lowest = number (end - 1)
          recordOf i = fromIntegral (number i - lowest) * txRecordSize
      bytes <- c.view.element txsName lowest (fromIntegral (number start - lowest) + 1)
      -- the first number is the highest, whose record is the last
      when (BS.length bytes < recordOf start + txRecordSize) $ throwIO (TxIdsMissing (number start) 1)
      BU.unsafeUseAsCString bytes $ \from ->
        forM_ [start .. end - 1] $ \i ->
          -- a record starts with the id
          copyBytes (out `plusPtr` (32 * i)) (castPtr from `plusPtr` recordOf i) 32
    -- the differences wrap for a number that is not below the one before
    runEnd highest i
      | i < total, number (i - 1) - number i <= 100, highest - number i < 1024 = runEnd highest (i + 1)
      | otherwise = i

-- | The id in a record of @txs@, which it starts.
idIn :: ByteString -> Either String TxHash
idIn = decodeTxId . BS.take 32

-- | The ids of the transactions of the main chain at some places, in the
-- same order. Throws @PlaceUnknown@ for a place where the main chain has
-- no transaction.
getTxIdsAt :: Chain n -> [BlockRef] -> IO [TxHash]
getTxIdsAt c refs = mapM (numberAt c) refs >>= idsOfNumbers c

-- | The tx number of a place of the main chain.
numberAt :: Chain n -> BlockRef -> IO Word64
numberAt c ref = case ref of
  BlockRef {height, position}
    | Just b <- Blocks.numbersAt c.blocks height,
      b.first + fromIntegral position < b.end ->
        return (b.first + fromIntegral position)
  _ -> throwIO (PlaceUnknown ref)

-- | Whether @txs@ holds the records of the best block. The words of the
-- fault if not.
checkSlots :: Chain n -> IO (Either String ())
checkSlots c = return $ case Blocks.newest c.blocks of
  Nothing -> Right ()
  Just best ->
    let needed = best.first + fromIntegral best.count
        held = c.view.count txsName
     in if held >= needed
          then Right ()
          else
            Left
              ( "The array "
                  <> show txsName
                  <> " holds "
                  <> show held
                  <> " records, and the best block names transactions up to "
                  <> show needed
              )

-- | The output number of the first output of a transaction, and how many
-- outputs it has: up to those of the next transaction, or all that are
-- left of its block for the last one.
outputsOf :: Chain n -> Placed -> IO (Word64, Word32)
outputsOf c t = case outputsOfBlock t.ref of
  Nothing -> throwIO (PlaceUnknown t.ref)
  Just (ofBlock, outputs) -> do
    let first = t.record.firstOutput
        !from = ofBlock + fromIntegral first
        !n = maybe outputs (.firstOutput) t.next - first
    return (from, n)
  where
    outputsOfBlock = \case
      BlockRef {height} -> Blocks.outputsAt c.blocks height
      MemRef {} -> Nothing

-- | The input of a block that spends an output, if one does: the slot of
-- the output in @spenders@, with the id of the spender from @txs@.
getChainSpender :: Chain n -> OutPoint -> IO (Maybe Spender)
getChainSpender c p = do
  count c $ \s -> incrementCounter s.dataTxCount 1
  findTx c p.hash >>= \case
    Nothing -> return Nothing
    Just t -> do
      (o, k) <- outputsOf c t
      if p.index >= k
        then return Nothing
        else
          c.view.slot spendersName (o + fromIntegral p.index) 1 >>= \case
            [Just bytes] -> do
              s <- orFail "spenders" (decodeSpender bytes)
              ids <- idsOfNumbers c [fromIntegral s.tx]
              return (Just Spender {txid = head' ids, index = s.input})
            _ -> return Nothing
  where
    head' = \case
      [h] -> h
      _ -> error "One id read for one number"

-- | Where an output of the main chain is, if it is there and no block
-- spends it: the number of its transaction and its output number, which
-- is its slot in @spenders@. What the step of a block needs of each output
-- that it spends ("Haskoin.Store.Database.Step"). Of two transactions with
-- one id, the later one ('findTx').
outputSource :: Chain n -> OutPoint -> IO (Maybe (Word64, Word64))
outputSource c p =
  findTx c p.hash >>= \case
    Nothing -> return Nothing
    Just t -> do
      (o, k) <- outputsOf c t
      let out = o + fromIntegral p.index
      if p.index >= k
        then return Nothing
        else
          c.view.slot spendersName out 1 >>= \case
            [Nothing] -> return (Just (t.number, out))
            _ -> return Nothing

-- | Where a transaction of the main chain is, and for each of some of its
-- outputs the place of the transaction that spends it, if a block does.
-- 'Nothing' for a transaction that the chain does not have, or that has
-- not all of these outputs.
outputPlaces :: Chain n -> TxHash -> [Word32] -> IO (Maybe (Placed, [Maybe BlockRef]))
outputPlaces c th indices =
  findTx c th >>= \case
    Nothing -> return Nothing
    Just t -> do
      (o, k) <- outputsOf c t
      if any (>= k) indices
        then return Nothing
        else Just . (t,) <$> mapM (spenderAt . (o +) . fromIntegral) indices
  where
    spenderAt out =
      c.view.slot spendersName out 1 >>= \case
        [Just bytes] -> do
          s <- orFail "spenders" (decodeSpender bytes)
          Just <$> refOf c (fromIntegral s.tx)
        _ -> return Nothing

-- | The inputs of blocks that spend the outputs of each transaction, by
-- output, in the order of the transactions ('spendersAt'). Of transactions
-- given in the order of their block, one after the other, as in a page of
-- a block, only the first is read in @txs@: the outputs of a block follow
-- each other. A transaction of the pool has no spender in the chain.
chainSpendersOf :: Chain n -> [TxData n] -> IO [IntMap.IntMap Spender]
chainSpendersOf c tds = concat <$> manyReads placesOf (runs tds) >>= spendersAt c
  where
    -- the transactions from a place of a block on
    runs [] = []
    runs (td : more) =
      let (next, rest) = follow td.block more
       in (td.block, td : next) : runs rest
    follow (BlockRef height position) (td : more)
      | td.block == BlockRef height (position + 1) =
          let (next, rest) = follow td.block more
           in (td : next, rest)
    follow _ more = ([], more)
    placesOf (MemRef {}, these) = return (map (const (0, 0)) these)
    placesOf (ref, these) = do
      (o, _) <- placedAt c ref >>= outputsOf c
      let counts = [length td.tx.outputs | td <- these]
      return (zip (scanl (\at k -> at + fromIntegral k) o counts) counts)

-- | The inputs of blocks that spend the outputs of each transaction, by
-- output, given the output number of its first output and how many it has:
-- the slots of its outputs in @spenders@, and the ids of all the spenders
-- together ('getTxIdsIn'). Transactions whose outputs follow each other
-- share one read of the slots. The outputs of one large transaction are
-- spent all over the chain, so each id is mostly a read of its own.
spendersAt :: Chain n -> [(Word64, Int)] -> IO [IntMap.IntMap Spender]
spendersAt c places = do
  found <- concat <$> manyReads ofRun (runs places)
  ids <- idsOfNumbers c [fromIntegral s.tx | outs <- found, (_, s) <- outs]
  return (spread found ids)
  where
    spread [] _ = []
    spread (outs : more) ids =
      let (these, rest) = splitAt (length outs) ids
       in IntMap.fromList [(i, Spender {txid = h, index = s.input}) | ((i, s), h) <- zip outs these] : spread more rest
    runs [] = []
    runs ((o, k) : more) = let (counts, rest) = follow (o + fromIntegral k) more in (o, k : counts) : runs rest
    follow end ((o, k) : more)
      | o == end = let (counts, rest) = follow (o + fromIntegral k) more in (k : counts, rest)
    follow _ more = ([], more)
    ofRun (o, counts) = c.view.slot spendersName o (sum counts) >>= mapM spendersIn . cut counts
    cut counts slots = case counts of
      [] -> []
      k : more -> let (these, rest) = splitAt k slots in these : cut more rest
    spendersIn slots =
      forM [(i, bytes) | (i, Just bytes) <- zip [0 :: Int ..] slots] $ \(i, bytes) ->
        (i,) <$> orFail "spenders" (decodeSpender bytes)

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | Balance of an address, if it was ever used.
getBalance :: (KnownNetwork n) => Chain n -> Address n -> IO (Maybe (Balance n))
getBalance c a = do
  count c $ \s -> incrementCounter s.dataBalanceCount 1
  balanceOf c a

-- | The balance of an address in @addresses@.
balanceOf :: (KnownNetwork n) => Chain n -> Address n -> IO (Maybe (Balance n))
balanceOf c a =
  c.view.find addressesName (balanceKey (keyOf c a))
    >>= mapM (fmap (valToBalance a) . orFail ("the balance of " <> show a) . decodeBalance)

-- | Balances of addresses, in the same order, many of them read with the
-- help of the cores that are free. Addresses never used get a zero balance.
getBalances :: (KnownNetwork n) => Fan -> Chain n -> [Address n] -> IO [Balance n]
getBalances _ _ [] = return []
getBalances fan c as = do
  count c $ \s -> incrementCounter s.dataBalanceCount (length as)
  concat <$> shared fan Grain {least = 32, size} (manyReads (\a -> fromMaybe (zeroBalance a) <$> balanceOf c a)) as
  where
    -- a long list goes in larger chunks, for each of them has more reads
    -- wait for the drive at once
    size = max 8 (min 128 (length as `div` 16))

-- | Unspent output, if the chain has it and does not spend it: its
-- transaction by @txids@, its slot in @spenders@ empty, and its value and
-- script from the body of the transaction, which the function given reads
-- from the node's files ("Haskoin.Store.Database.Bodies"). An output that
-- can never be spent, or one of the genesis block, is none.
getUnspent :: (KnownNetwork n) => Chain n -> (TxHash -> BlockRef -> IO (Tx n)) -> OutPoint -> IO (Maybe (Unspent n))
getUnspent c body p =
  findTx c p.hash >>= \case
    Nothing -> return Nothing
    Just Placed {ref = BlockRef {height = 0}} -> return Nothing
    Just t -> do
      (o, k) <- outputsOf c t
      if p.index >= k
        then return Nothing
        else
          c.view.slot spendersName (o + fromIntegral p.index) 1 >>= \case
            [Nothing] -> do
              tx <- body p.hash t.ref
              case drop (fromIntegral p.index) tx.outputs of
                out : _
                  | isCoin c.net out.script -> do
                      count c $ \s -> incrementCounter s.dataUnspentCount 1
                      return
                        ( Just
                            Unspent
                              { block = t.ref,
                                outpoint = p,
                                value = out.value,
                                script = out.script,
                                address = eitherToMaybe (scriptToAddressBS out.script)
                              }
                        )
                  | otherwise -> return Nothing
                [] -> throwIO (userError ("The body of " <> show p.hash <> " has fewer outputs than txs says"))
            _ -> return Nothing

-- | Batches of a stream, each read together: 32 at first, so that a short
-- page reads little that it does not use, and then twice as many as before,
-- up to 256.
batchesC :: ConduitT a [a] IO ()
batchesC = loop 32
  where
    loop k = do
      xs <- takeC k .| sinkList
      unless (null xs) (yield xs >> loop (min 256 (2 * k)))

-- | The tx number where a stream of a key that sorts by @~tx number@
-- starts for a place, or 'Nothing' for the newest.
startOf :: Chain n -> Maybe BlockRef -> IO (Maybe Word64)
startOf c = maybe (return Nothing) (startNumber c)

-- | Transactions of an address in the chain, newest first, from where a
-- page starts, each with its slot ('chainPlacesC'): the rows of
-- @Query.Pooled.chainTxsC@.
chainTxsC ::
  (KnownNetwork n) =>
  Chain n ->
  Places ->
  Maybe BlockRef ->
  Address n ->
  ConduitT i (BlockRef, Word64) IO ()
chainTxsC c places from a = liftIO (startOf c from) >>= chainPlacesC c places a

-- | Unspent outputs of an address in the chain, newest first, from where a
-- page starts. Those that the pool spends are among them.
chainUnspentsC :: (KnownNetwork n) => Chain n -> Maybe BlockRef -> Address n -> ConduitT i (Unspent n) IO ()
chainUnspentsC c from a = chainUnspentsPastC c from a 0

-- | The unspent outputs of 'chainUnspentsC' after so many, which are
-- passed over without being decoded. They are read in batches: 'coinBatch'
-- rows at first, for a join of many addresses takes few of each, and then
-- twice as many as before, up to 32.
chainUnspentsPastC :: (KnownNetwork n) => Chain n -> Maybe BlockRef -> Address n -> Int -> ConduitT i (Unspent n) IO ()
chainUnspentsPastC c from a skip = liftIO (coinRows c from a skip) >>= go coinBatch
  where
    go n rows = do
      page <- liftIO (rows n)
      liftIO (unspentsOf c a (const id) page) >>= yieldMany
      unless (length page < n) (go (min 32 (2 * n)) rows)

-- | How many rows 'chainUnspentsPastC' reads first.
coinBatch :: Int
coinBatch = 4

-- | The rows of the unspent outputs of an address after so many: each
-- call gives the next ones, as many as it asks for, fewer at the end.
coinRows ::
  (KnownNetwork n) =>
  Chain n ->
  Maybe BlockRef ->
  Address n ->
  Int ->
  IO (Int -> IO [(ByteString, ByteString)])
coinRows c from a skip = do
  start <- startOf c from
  pull <- c.view.range coinsName (maybe (padded coinsKeySize prefix) (\n -> coinKey ak (fromIntegral n) 0) start)
  ended <- newIORef False
  let next =
        pull >>= \case
          Just row@(k, _) | prefix `BS.isPrefixOf` k -> return (Just row)
          _ -> writeIORef ended True >> return Nothing
      rows acc n
        | n <= 0 = return (reverse acc)
        | otherwise = next >>= maybe (return (reverse acc)) (\row -> rows (row : acc) (n - 1))
      pass n = when (n > 0) (next >>= mapM_ (const (pass (n - 1))))
  pass skip
  return $ \n -> readIORef ended >>= \e -> if e then return [] else rows [] n
  where
    ak = keyOf c a
    prefix = coinPrefix ak

-- | Unspent outputs of an address from their rows ('coinRows'): each has
-- the address given and the place of its number, from the blocks. Each is
-- made by a function of its place in the order of the outputs of all
-- addresses ('coinOrder'), here and not when it is read, so that it does
-- not keep its row.
unspentsOf :: Chain n -> Address n -> (Word64 -> Unspent n -> b) -> [(ByteString, ByteString)] -> IO [b]
unspentsOf c a make rows = withPlaces c $ \places -> forM rows $ \(k, v) -> do
  (_, n, index) <- orFail "a key of coins" (decodeCoinKey k)
  (hash, amount, script) <- orFail ("an unspent output of " <> show a) (coinOf v)
  ref <- placeOf places (fromIntegral n)
  let !u = Unspent {block = ref, outpoint = OutPoint {hash, index}, value = Satoshi amount, script, address = Just a}
  return $! make (coinOrder k) u
  where
    coinOf = decodeCoin a

-- | The unspent outputs of an address in the chain after so many, at most
-- so many (none for no limit), as a list: what @Query.Pooled.coinsPast@
-- gives for one address that the pool does not touch.
unspentsPast :: (KnownNetwork n) => Chain n -> Maybe BlockRef -> Address n -> Int -> Int -> IO [Unspent n]
unspentsPast c from a skip most = do
  rows <- coinRows c from a skip
  rows (if most <= 0 then maxBound else most) >>= unspentsOf c a (const id)

-- | The outputs of 'unspentsPast' in pages of so many, each made by a
-- function: what @Query.Pooled.coinPagesOf@ gives for one address that
-- the pool does not touch. A page takes its rows in its turn, and decodes
-- them after it, with no other read: a row has the txid of its output.
unspentPages ::
  (KnownNetwork n) =>
  Chain n ->
  Maybe BlockRef ->
  Address n ->
  Int ->
  Int ->
  Int ->
  (Unspent n -> a) ->
  IO (Pages a)
unspentPages c from a skip most size make = do
  rows <- coinRows c from a skip
  let page len left = do
        let want = min len left
        these <- rows want
        return (these, if length these < want || want == left then Nothing else Just (left - want))
      step left =
        page size left >>= \case
          ([], _) -> return Nothing
          (these, next) -> return (Just (items these, next))
  (these, next) <- page (firstOf size) (if most <= 0 then maxBound else most)
  first <- items these
  maybe (return (Pages first [])) (\left -> Pages first <$> orderedPages left step) next
  where
    items = unspentsOf c a (const make)

-- | An item with its place in an order.
data Ordered a = Ordered !Word64 !a

-- | The unspent outputs of several addresses in the chain, newest first,
-- from where a page starts: of each address the newest ones, so many at
-- most, and of those the ones that a function keeps, made by it. The
-- addresses are read with the help of the cores that are free, each one's
-- outputs at once, and what they give is held whole and put in order once:
-- for lists that are not long ('Haskoin.Store.Database.Query.Pooled.coinsPast').
unspentsTogether ::
  (KnownNetwork n) =>
  Fan ->
  Chain n ->
  Maybe BlockRef ->
  [(Address n, Int, Unspent n -> Maybe a)] ->
  IO [a]
unspentsTogether fan c from asked = do
  found <- shared fan Grain {least = 16, size = 4} (fmap (inOrder . concat) . manyReads outputs) asked
  return [x | Ordered _ x <- inOrder (concat found)]
  where
    outputs (a, most, keep) = do
      rows <- coinRows c from a 0
      let make o u = case keep u of
            Nothing -> Nothing
            Just x -> Just $! Ordered o x
      catMaybes <$> (rows most >>= unspentsOf c a make)
    -- the outputs of one address come in order, and those of the addresses
    -- of a chunk after its sort: the sort of a list merges what it finds in
    -- order, so each only merges. The thread that sorts does all of it.
    inOrder xs =
      let sorted = List.sortBy (\(Ordered a _) (Ordered b _) -> compare a b) xs in length sorted `seq` sorted

-------------------------------------------------------------------------------
-- Tokens of Bitcoin Cash
-------------------------------------------------------------------------------

-- | The tokens of a category that an address holds in the chain, if it
-- ever held any.
getTokBal :: (KnownNetwork n) => Chain n -> Address n -> TxHash -> IO (Maybe TokBalVal)
getTokBal c a cat =
  c.view.find tokensName (tokensKey (TokBalOf (keyOf c a) cat)) >>= mapM (orFail "a token balance" . decodeTokBal)

-- | The token balances of an address in the chain, one per category, in
-- the order of the categories' bytes.
addressTokensC :: (KnownNetwork n) => Chain n -> Address n -> ConduitT i (TxHash, TokBalVal) IO ()
addressTokensC c a =
  prefixC c.view tokensName prefix (padded tokensKeySize prefix) .| mapMC balance
  where
    prefix = tokBalPrefix (keyOf c a)
    balance (k, v) =
      orFail "a key of tokens" (decodeTokensKey k) >>= \case
        TokBalOf _ cat -> (cat,) <$> orFail "a token balance" (decodeTokBal v)
        other -> throwIO (userError ("a key of tokens under the balances of an address: " <> show other))

-- | The records of the holders of a category in the chain, one token
-- balance per address, as a stream that the consumer reads as far as it
-- needs. They come in the order of the addresses' bytes: the key holds the address itself. A record stays
-- when its tokens are gone.
withCategoryHolders ::
  (KnownNetwork n) =>
  Chain n ->
  TxHash ->
  (ConduitT () (Address n, TokBalVal) IO () -> IO a) ->
  IO a
withCategoryHolders c cat f =
  f (prefixC c.view tokensName prefix (padded tokensKeySize prefix) .| mapMC holder)
  where
    prefix = holderPrefix cat
    holder (k, v) =
      orFail "a key of tokens" (decodeTokensKey k) >>= \case
        HolderOf _ bytes ->
          (,)
            <$> orFail "the address of a holder" (decode bytes)
            <*> orFail "a token balance of a holder" (decodeTokBal v)
        other -> throwIO (userError ("a key of tokens under the holders of a category: " <> show other))

-- | The tx numbers of the keys of a category that sort by @~tx number@,
-- from where a page starts, with what else each key holds.
categoryC ::
  Chain n ->
  Maybe BlockRef ->
  ByteString ->
  (Word32 -> ByteString) ->
  ConduitT i (TokensKey, ByteString) IO ()
categoryC c from prefix keyAt = do
  start <- liftIO (startOf c from)
  let key = maybe (padded tokensKeySize prefix) (keyAt . fromIntegral) start
  prefixC c.view tokensName prefix key .| mapMC (\(k, v) -> (,v) <$> orFail "a key of tokens" (decodeTokensKey k))

-- | Transactions of a category in the chain, newest first, from where a
-- page starts.
chainCatTxsC :: Chain n -> Maybe BlockRef -> TxHash -> ConduitT i TxRef IO ()
chainCatTxsC c from cat =
  categoryC c from (catTxPrefix cat) (tokensKey . CatTxOf cat)
    .| concatMapC row
    .| batchesC
    .| mapMC refs
    .| concatC
  where
    row = \case
      (CatTxOf _ n, v) -> Just (fromIntegral n :: Word64, v)
      _ -> Nothing
    refs rows = withPlaces c $ \places ->
      forM rows $ \(n, v) ->
        TxRef <$> placeOf places n <*> orFail "a transaction of a category" (decodeCatTx v)

-- | Unspent outputs of a category in the chain, newest first, from where a
-- page starts. Those that the pool uses up are among them.
chainCatUnspentsC :: (KnownNetwork n) => Chain n -> Maybe BlockRef -> TxHash -> ConduitT i (Unspent n) IO ()
chainCatUnspentsC c from cat =
  categoryC c from (catOutPrefix cat) (\n -> tokensKey (CatOutOf cat n 0))
    .| concatMapC output
    .| batchesC
    .| mapMC outs
    .| concatC
  where
    output = \case
      (CatOutOf _ n i, v) -> Just (fromIntegral n :: Word64, i, v)
      _ -> Nothing
    outs rows = withPlaces c $ \places ->
      forM rows $ \(n, i, v) -> do
        (txid, OutVal value script) <- orFail "an unspent output of a category" (decodeCatOut v)
        block <- placeOf places n
        return
          Unspent
            { block,
              outpoint = OutPoint txid i,
              value = Satoshi value,
              script,
              address = eitherToMaybe (scriptToAddressBS script)
            }
