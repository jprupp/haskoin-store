-- |
-- Module      : Haskoin.Store.Database.BlockPages
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A block of the main chain read from the node's files a page at a time,
-- for the answers that give a whole block: its bytes
-- ('blockSlices'), its transactions as the network has them
-- ('blockTxBytePages'), and its transactions with the coins that they
-- spend ('blockTxDataPages'). What an answer holds is a page and a slice
-- of the files, whatever the size of the block.
--
-- = Slices
--
-- The records of a block are read in slices of @sliceSize@, at the place
-- of the record in the files ("Haskoin.Store.BlockFiles"), and not whole.
-- The first slice of each record that the answer needs is read before the
-- answer begins: that of the block must start with its header, and that of
-- its undo data with its count of lists of coins. If one does not, the
-- store asks where the block is now, as
-- 'Haskoin.Store.Database.BlockIndex.getRawBlock' does, and reads there,
-- or gives 'Nothing' so that the caller reads by key.
--
-- = Transactions
--
-- A transaction has no fixed size: where the next one starts is known
-- once the one before it is read. So the pages of transactions read the
-- records one after the other: the bytes of the block, and its undo data,
-- the coins that its transactions spend, with no checksum checked (the
-- import checks it, "Haskoin.Store.Database.Bodies"). The pages that give
-- the bytes of the transactions decode none: they step over each one to
-- find its size ('sizeOfTx'). Each page reads on
-- where the one before it stopped, and keeps the part of the slice that
-- it did not use for the next. The pages of an answer are read in
-- parallel ("Warpy.Server.Pieces"): a page waits for the one before it to
-- be read, which then hands on what it read; the ids, the spenders and the
-- encoding of each page are not in that line, and run at once. The pages
-- must be started in their order, each once, as a stream starts them: a
-- page started before the one before it waits for it, and one started
-- again fails. A page that fails fails all the pages after it.
--
-- A record that ends early, bytes that are not transactions or coins, or a
-- list of coins that has not one coin for each input, fail the page with
-- t'PageFailure': the answer has begun, and a block with fewer
-- transactions is no block.
module Haskoin.Store.Database.BlockPages
  ( blockSlices,
    blockTxBytePages,
    blockTxDataPages,
    PageFailure (..),

    -- * Watched reads, for the tests
    Reads (..),
    plainReads,
    blockSlicesWith,
    blockTxBytePagesWith,
    blockTxDataPagesWith,
  )
where

import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (Exception (..), SomeException, mask, throwIO, try)
import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Get, describeFailure, get, remaining, runGetFailure)
import Data.Bytewise qualified as Bytewise
import Data.Functor ((<&>))
import Data.IORef (readIORef)
import Data.IntMap.Strict qualified as IntMap
import Haskoin
  ( BlockHash,
    BlockHeader (..),
    KnownChain,
    Net,
    Tx (..),
    TxOut (..),
    VarInt (..),
    blockHashToHex,
    chainSegWit,
    headerHash,
  )
import Haskoin.Store.BlockFiles (BlockReader, readBlockBytes, readUndoBytes)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Common (sharesCoinbaseId)
import Haskoin.Store.Data (BlockRef (..), Prev (..), TxData (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, holdsBlock, noteMoved)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..), Utxo (..), undoCoins)
import Haskoin.Store.NodeFiles.Compress (Step (..), parseCompactSize, runParse)
import Haskoin.Store.Settled.Kernel.Scan (Refusal (Truncated), sizeOfTx)
import Haskoin.Store.Web.Pieces (pageSpans)

-- | The bytes of a record read at once: 256 KiB, half a megabyte of
-- hexadecimal in a raw answer.
sliceSize :: Int
sliceSize = 256 * 1024

-- | How the records are read: the size of a slice, and an action run with
-- the place of each read before it is made, which the tests use to see
-- that what a page reads is bounded.
data Reads = Reads
  { slice :: !Int,
    seen :: !(Place -> IO ())
  }

-- | Slices of @sliceSize@, and nothing watched: what the store does.
plainReads :: Reads
plainReads = Reads {slice = sliceSize, seen = \_ -> return ()}

-- | A page of a block that could not be read in the node's files: the
-- hash of the block, and what was wrong.
data PageFailure = PageFailure !BlockHash !String
  deriving (Show)

instance Exception PageFailure where
  displayException (PageFailure h e) =
    "Block " <> show (blockHashToHex h) <> " could not be read from the node's files: " <> e

-- | The records of a block in the node's files, where the first slice of
-- its record starts with its header: the reader, the places, and that
-- slice.
data Found (n :: Net) = Found !(BlockReader n) !BlockFileVal !ByteString

-- | What a read makes of the first slices of a block: at its places, and
-- where the block is now if the read gives 'Nothing' there. The new places
-- are kept once they are read ('noteMoved').
findBlock :: Reads -> DatabaseReader n -> BlockHash -> (Found n -> IO (Maybe a)) -> IO (Maybe a)
findBlock how r h use = case r.blockFiles of
  Nothing -> return Nothing
  Just bf ->
    getBlockFileVal r h >>= \case
      Nothing -> return Nothing
      Just v ->
        readAt bf v >>= \case
          Just found -> return (Just found)
          Nothing ->
            readIORef r.relocate >>= ($ h) >>= \case
              Nothing -> return Nothing
              Just moved -> do
                found <- readAt bf moved
                mapM_ (const (noteMoved r h moved)) found
                return found
  where
    readAt bf v =
      watched how (readBlockBytes bf) (part v.block 0 how.slice) >>= \case
        Just bytes | holdsBlock h bytes -> use (Found bf v bytes)
        _ -> return Nothing

-- | The part of a place from an offset in it, of so many bytes at most.
part :: Place -> Int -> Int -> Place
part p from n = p {offset = p.offset + from, size = max 0 (min n (p.size - from))}

-- | A read of the files, shown to the watch of the reads first.
watched :: Reads -> (Place -> IO a) -> Place -> IO a
watched how fetch p = how.seen p >> fetch p

-- | The bytes of a block as the network has them, in slices of
-- @sliceSize@ in their order, read from the node's files: the first
-- before this returns, each other when its action runs. The actions are
-- independent of each other. 'Nothing' if the store has no files, no
-- place for the block, or the files do not hold it. A slice that the
-- files no longer hold throws t'PageFailure'.
blockSlices :: DatabaseReader n -> BlockHash -> IO (Maybe [IO ByteString])
blockSlices = blockSlicesWith plainReads

-- | 'blockSlices', with the reads given.
blockSlicesWith :: Reads -> DatabaseReader n -> BlockHash -> IO (Maybe [IO ByteString])
blockSlicesWith how r h =
  findBlock how r h (return . Just . slices)
  where
    size = max 1 how.slice
    slices (Found bf v first) =
      return first : [readSlice bf v.block at | at <- [size, 2 * size .. v.block.size - 1]]
    readSlice bf p at =
      watched how (readBlockBytes bf) (part p at size) >>= \case
        Just bytes | B.length bytes == min size (p.size - at) -> return bytes
        _ -> throwIO (PageFailure h "a slice of its record is not in the block file any more")

-------------------------------------------------------------------------------
-- Records read one after the other
-------------------------------------------------------------------------------

-- | A record read on from where the last item ended: the bytes read and
-- not used yet, and how far into the record they go.
data Stream = Stream
  { fetch :: !(Place -> IO (Maybe ByteString)),
    step :: !Int,
    place :: !Place,
    buffer :: !ByteString,
    next :: !Int
  }

-- | Read at least so many more bytes, and a slice at least.
more :: BlockHash -> Stream -> Int -> IO Stream
more h s n = do
  when (s.next >= s.place.size) $ throwIO (PageFailure h "a record ends early")
  s.fetch (part s.place s.next (max n s.step)) >>= \case
    Just bytes | not (B.null bytes) -> return s {buffer = s.buffer <> bytes, next = s.next + B.length bytes}
    _ -> throwIO (PageFailure h "a part of a record is not in the node's files any more")

-- | The next item of the block record.
takeGet :: BlockHash -> Get a -> Stream -> IO (a, Stream)
takeGet h parser s =
  case runGetFailure ((,) <$> parser <*> remaining) s.buffer of
    Right (a, left) -> return (a, s {buffer = B.takeEnd left s.buffer})
    -- the bytes so far end inside the item: read more of the record
    Left Bytewise.Short {} -> more h s 1 >>= takeGet h parser
    Left e -> throwIO (noTransaction h (describeFailure e))

-- | The bytes of the next transaction of the block record, on a network
-- with SegWit or not.
takeTx :: BlockHash -> Bool -> Stream -> IO (ByteString, Stream)
takeTx h segWit s = case sizeOfTx segWit s.buffer of
  Right size -> let (tx, rest) = B.splitAt size s.buffer in return (tx, s {buffer = rest})
  Left Truncated -> more h s 1 >>= takeTx h segWit
  Left e -> throwIO (noTransaction h (show e))

-- | Bytes of the block record that no transaction has.
noTransaction :: BlockHash -> String -> PageFailure
noTransaction h e = PageFailure h ("bytes of the block record are not a transaction: " <> e)

-- | The next list of coins of the undo record, or its count of lists.
takeParse :: BlockHash -> (ByteString -> Step a) -> Stream -> IO (a, Stream)
takeParse h parse s = case parse s.buffer of
  Done a used -> return (a, s {buffer = B.drop used s.buffer})
  Short need -> more h s (need - B.length s.buffer) >>= takeParse h parse
  Bad e -> throwIO (PageFailure h ("bytes of the undo record are not coins: " <> e))

-- | Whether a record was read to its end and nothing of it is left.
ended :: Stream -> Bool
ended s = B.null s.buffer && s.next >= s.place.size

-- | The records being read, between two pages: the block record, after
-- the transactions read so far, and the undo record, after their coins,
-- if the coins are read.
data Cursor = Cursor !Stream !(Maybe Stream)

-- | The block record of a block found, after its header and its count of
-- transactions, if it has as many as its head says.
startBlock :: Reads -> BlockHash -> BlockHead -> Found n -> IO (Maybe Stream)
startBlock how h b (Found bf v first) = do
  let s =
        Stream
          { fetch = watched how (readBlockBytes bf),
            step = max 1 how.slice,
            place = v.block,
            buffer = B.drop 80 first,
            next = B.length first
          }
  (VarInt n, s') <- takeGet h get s
  return (if fromIntegral n == b.count then Just s' else Nothing)

-- | The undo record of a block found, after its count of lists of coins, if
-- its file holds it and it has a list for each transaction but the first.
startUndo :: Reads -> BlockHead -> Found n -> IO (Maybe Stream)
startUndo how b (Found bf v _) = case v.undo of
  Nothing -> return Nothing
  Just place ->
    fetch (part place 0 step) <&> \case
      Just bytes
        | Done lists used <- runParse parseCompactSize bytes 0,
          fromIntegral lists + 1 == b.count ->
            Just Stream {fetch, step, place, buffer = B.drop used bytes, next = B.length bytes}
      _ -> Nothing
  where
    fetch = watched how (readUndoBytes bf)
    step = max 1 how.slice

-- | The pages of a block, of the size given, made by a reader of the
-- items of a page from the cursor: the first position of the page, and
-- how many it has. The last page checks that the records end there.
pagesOf :: BlockHash -> BlockHead -> Int -> Cursor -> (Int -> Int -> Cursor -> IO (a, Cursor)) -> IO [IO a]
pagesOf h b size cursor page = do
  baton <- newTVarIO (0, Right cursor)
  let spans = pageSpans size b.count
      final = length spans - 1
  return
    [ turn h baton k $ \c -> do
        (a, c'@(Cursor s u)) <- page start n c
        when (k == final) $
          unless (ended s && maybe True ended u) $
            throwIO (PageFailure h "a record has more bytes after its last transaction")
        return (a, c')
    | (k, (start, n)) <- zip [0 ..] spans
    ]

-- | Run the read of a page once the page before it handed on the cursor,
-- and hand it on to the page after it: what it read, or what failed.
turn :: BlockHash -> TVar (Int, Either SomeException Cursor) -> Int -> (Cursor -> IO (a, Cursor)) -> IO a
turn h baton k act = mask $ \restore -> do
  state <- atomically $ do
    (i, c) <- readTVar baton
    case compare i k of
      EQ -> return (Just c)
      GT -> return Nothing
      LT -> retry
  case state of
    Nothing -> throwIO (PageFailure h "a page was read twice")
    Just (Left e) -> pass (Left e) >> throwIO e
    Just (Right c) ->
      try (restore (act c)) >>= \case
        Left e -> pass (Left e) >> throwIO e
        Right (a, c') -> pass (Right c') >> return a
  where
    pass = atomically . writeTVar baton . (k + 1,)

-- | The transactions of a block as the network has them, as
-- 'blockSlices' finds its record, in pages of the size given, each read
-- on from the one before it (the head of the module). 'Nothing' for a
-- block that is not of the main chain, or that the files do not hold, or
-- whose record has not as many transactions as its head says: those are
-- read by key.
blockTxBytePages :: (KnownChain n) => DatabaseReader n -> BlockHead -> Int -> IO (Maybe [IO [ByteString]])
blockTxBytePages = blockTxBytePagesWith plainReads

-- | 'blockTxBytePages', with the reads given.
blockTxBytePagesWith ::
  forall n.
  (KnownChain n) =>
  Reads ->
  DatabaseReader n ->
  BlockHead ->
  Int ->
  IO (Maybe [IO [ByteString]])
blockTxBytePagesWith how r b size
  | not b.main = return Nothing
  | otherwise =
      findBlock how r h (startBlock how h b) >>= \case
        Nothing -> return Nothing
        Just s -> Just <$> pagesOf h b size (Cursor s Nothing) (\_ n c -> txs n c [])
  where
    h = headerHash b.header
    txs :: Int -> Cursor -> [ByteString] -> IO ([ByteString], Cursor)
    txs 0 c acc = return (reverse acc, c)
    txs n (Cursor s u) acc = do
      (bytes, s') <- takeTx h (chainSegWit r.net) s
      txs (n - 1) (Cursor s' u) (bytes : acc)

-- | The transactions of a block of the main chain with the coins that they
-- spend, as 'Haskoin.Store.Database.Bodies.blockTxData' gives them but
-- without their ids, in pages of the size given, each read on from the
-- one before it, and the undo data with no checksum checked (the head of
-- the module). 'Nothing' for the blocks that 'Haskoin.Store.Database.Bodies.blockTxData' does not read
-- either, for one whose undo data the files do not hold, and for one whose
-- records have not as many transactions, or lists of coins, as its head
-- says: those are read by key.
blockTxDataPages :: (KnownChain n) => DatabaseReader n -> BlockHead -> Int -> IO (Maybe [IO [TxData n]])
blockTxDataPages = blockTxDataPagesWith plainReads

-- | 'blockTxDataPages', with the reads given.
blockTxDataPagesWith ::
  forall n. (KnownChain n) => Reads -> DatabaseReader n -> BlockHead -> Int -> IO (Maybe [IO [TxData n]])
blockTxDataPagesWith how r b size
  -- the genesis block has no undo data
  | not b.main || b.height == 0 || sharesCoinbaseId r.net b.height = return Nothing
  | otherwise =
      findBlock how r h starts >>= \case
        Nothing -> return Nothing
        Just c -> Just <$> pagesOf h b size c page
  where
    h = headerHash b.header
    time = fromIntegral b.header.timestamp
    starts found =
      startBlock how h b found >>= \case
        Nothing -> return Nothing
        Just s -> fmap (Cursor s . Just) <$> startUndo how b found
    page start n c = go start n c []
    go _ 0 c acc = return (reverse acc, c)
    go i n (Cursor s u) acc = do
      (tx, s') <- takeGet h (get :: Get (Tx n)) s
      (coins, u') <- case u of
        Just us | i > 0 -> fmap Just <$> takeParse h (\bytes -> runParse (undoCoins r.net) bytes 0) us
        _ -> return ([], u)
      unless (i == 0 || length coins == length tx.inputs) $
        throwIO (PageFailure h "the undo record has not one coin for each input of a transaction")
      let prevs = IntMap.fromDistinctAscList (zip [0 ..] [Prev coin.output.script coin.output.value | coin <- coins])
          td = TxData (BlockRef b.height (fromIntegral i)) tx prevs False False time IntMap.empty
      go (i + 1) (n - 1) (Cursor s' u') (td : acc)
