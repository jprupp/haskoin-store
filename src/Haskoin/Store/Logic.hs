{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-ambiguous-fields #-}

-- |
-- Module      : Haskoin.Store.Logic
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Rules to import and revert blocks. The database holds the chain and
-- nothing else: the mempool is the pool that the fleet shares in Redis
-- ("Haskoin.Store.Fleet.Pool.Decide"), so these rules never meet an unconfirmed
-- transaction. 'importBlock' and 'revertBlock' are the only functions that
-- write to the column families of the chain, and what they write depends
-- on the block and on those column families alone: the same bytes on every
-- store that has the same blocks.
--
-- A reverted block takes its transactions out of the chain. They are not
-- kept anywhere in the database: the move of the fleet tip that abandons
-- the block empties the pool, and the keeper fills it again from its
-- node's mempool, where the node puts them back itself
-- ("Haskoin.Store.Fleet.Member", "Haskoin.Store.Mirror").
--
-- The import of a block writes nothing to block files: the store keeps
-- none of its own, and reads the node's where they are. The follower
-- gives the import the places where the node's files hold the block and
-- its undo record, which go into the same batch ('importBlockAt'). A
-- revert leaves the places as they are: the records of a reverted block
-- stay in the node's files, as the node leaves them.
--
-- = Importing a block in stages
--
-- 'importBlock' works in four stages, so that a full block takes a second
-- or two and not eighteen, as it did on a store of mainnet whose disk and
-- cores were mostly idle. What cost the time was thirty thousand reads of
-- the database, one after another from one thread, many of them of a key
-- that had been read already.
--
-- 1. __Prepare__ ('prepareBlock'), on all cores, from the block alone: the
--    hash of each transaction, the address of each output, the sizes. They
--    are carried along from there.
--
-- 2. __Read ahead__: the outputs that the block spends are read with
--    multi-gets on all cores into the read cache of the batch
--    ("Haskoin.Store.Database.Writer").
--
-- 3. __Apply__: the rules, one transaction after another, without a read of
--    the database between them.
--
-- 4. __Write__: the batch.
--
-- Since database version 23 the balances of the addresses of a block and
-- the spenders of the outputs that it spends are not read at all: the
-- block writes how the balances change, as merge records, and RocksDB
-- works out the values when they are read (@addChainTx@,
-- "Haskoin.Store.Database.Merge"); each spender is a key of its own,
-- put as it is.
--
-- = The node is the judge
--
-- The store validates nothing: it imports the blocks of the node that it
-- follows, which the node validated ("Haskoin.Store.Follower"). So the
-- rules of the indexes read what they need to write a block, and nothing
-- to check it:
--
-- * __No spender of the chain is read.__ A block puts a key for each
--   output that it spends and reads none.
--
-- * __An output that the block makes is not read from the database__ by
--   these rules. They find it in the changes of the batch, as each
--   transaction is applied after those that it spends (@readAheadBlock@).
--
-- * __Only a coinbase is looked up in the chain__, in case it is confirmed
--   already. That happened to two coinbases of 2010, and it is data, not
--   a check: the later one takes the place of the earlier. A transaction
--   with an input cannot be confirmed twice, since its input is spent.
--
-- What stays is what the store's own data needs: the unspent outputs that
-- the block spends, whose values, scripts and positions the balances and
-- the indexes are made from, and the order in which transactions are taken
-- ('sortTxs', needed on Bitcoin Cash, whose blocks are in the order of the
-- hashes).
--
-- A block is written whole or not at all, since a batch that throws writes
-- nothing ("Haskoin.Store.Database.Writer"). It is refused when the one
-- read that stays finds nothing: an output that does not exist, that the
-- chain has as spent, or that an earlier transaction of the block spent,
-- is not there to be read, and the block is an 'Orphan'. That is how a
-- store whose coins are not its node's chain finds out
-- ("Haskoin.Store.Follower"). A transaction that spends one output twice
-- stops the batch too, when it comes to spend what it just spent
-- (@addChainTx@): a look in the changes of the batch, in memory.
module Haskoin.Store.Logic
  ( ImportException (..),
    initBest,
    revertBlock,
    importBlock,
    importBlockAt,

    -- * What a block needs worked out once
    PreparedBlock (..),
    PreparedTx (..),
    prepareBlock,
  )
where

import Control.DeepSeq (NFData, force)
import Control.Exception (Exception, evaluate, throwIO)
import Control.Monad (forM, forM_, unless, void, when, zipWithM_)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.Either (rights)
import Data.HashMap.Strict qualified as HM
import Data.HashSet qualified as H
import Data.IntMap.Strict qualified as I
import Data.List (nub, zip4)
import Data.Maybe (catMaybes, fromMaybe, isNothing, mapMaybe)
import Data.Serialize (encode)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Word (Word32, Word64)
import GHC.Generics (Generic)
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    Network (..),
    OutPoint (..),
    TokenData (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    VarInt (..),
    blockHashToHex,
    blockSubsidy,
    doubleSHA256,
    eitherToMaybe,
    fasterBlocksHeight,
    genesisBlock,
    headerHash,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, isGenesis)
import Haskoin.Store.Log (LogLevel (..), logAt)
import Data.String.Conversions (cs)
import Haskoin.Store.Common (mainBlockTime, nub', sortTxs, sortTxsWith)
import Haskoin.Store.BlockFiles (readUndoData)
import Haskoin.Store.Database.Bodies (blockTxPlaces, blockTxData)
import Haskoin.Store.Database.BlockIndex (blockFileOps, txPlacesOps)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Haskoin.Store.Data
import Haskoin.Store.Database.Types
  ( BalVal (..),
    BlockFileVal (..),
    SpenderVal (..),
    TokBalVal (..),
    addTokBalVal,
    movePlace,
    placeOf,
    withHead,
  )
import Haskoin.Store.Database.Writer

-- | Reasons why an import can fail.
data ImportException
  = -- | the block does not build on the best block
    PrevBlockNotBest
  | -- | the transaction spends an output that is unknown or already spent
    Orphan
  | -- | the database has no best block, or it cannot be read
    BestBlockNotFound
  | -- | only the best block can be reverted
    BlockNotBest
  | -- | a transaction that should be in the database is not
    TxNotFound
  | -- | a transaction cannot be taken out while another one spends it
    TxSpent
  | -- | the node's files do not hold the block to revert, or its undo
    -- record: what it spent cannot be put back
    BlockNotInFiles
  deriving (Eq, Ord, Exception)

instance Show ImportException where
  show PrevBlockNotBest = "Previous block not best"
  show Orphan = "Orphan"
  show BestBlockNotFound = "Best block not found"
  show BlockNotBest = "Block not best"
  show TxNotFound = "Transaction not found"
  show TxSpent = "Transaction is spent"
  show BlockNotInFiles = "Block not in the node's files"

-------------------------------------------------------------------------------
-- Reading
-------------------------------------------------------------------------------

-- | Log a message with the logger of the writer.
logDebug, logError :: Writer -> Text -> IO ()
logDebug wr = logAt LevelDebug (writerLogger wr)
logError wr = logAt LevelError (writerLogger wr)

-- | Address of an output script, if it has one on the network.
scriptAddress :: Writer -> B.ByteString -> Maybe Address
scriptAddress wr = eitherToMaybe . scriptToAddressBS (writerNet wr)

-- | An output as an unspent output, given the position of its transaction.
unspentOutput :: Writer -> BlockRef -> OutPoint -> TxOut -> Unspent
unspentOutput wr br p o =
  Unspent
    { block = br,
      outpoint = p,
      value = o.value,
      script = o.script,
      address = scriptAddress wr o.script
    }

-- | Data of the best block. Throws 'BestBlockNotFound' if there is none.
bestBlockData :: Writer -> IO BlockData
bestBlockData wr = do
  h <-
    getBestBlock wr >>= \case
      Nothing -> do
        logError wr "Best block unknown"
        throwIO BestBlockNotFound
      Just h -> return h
  getBlock wr h >>= \case
    Nothing -> do
      logError wr "Best block not found"
      throwIO BestBlockNotFound
    Just b -> return b

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | Import the genesis block if the database has no best block yet.
initBest :: Writer -> IO ()
initBest wr = do
  logDebug wr "Initializing best block"
  let net = writerNet wr
  m <- getBestBlock wr
  when (isNothing m) . void $ do
    logDebug wr "Importing Genesis block"
    importBlock wr (genesisBlock net) (genesisNode net)

-- | Check that a block builds on the best block, or that it is the genesis block
-- of an empty database.
checkNewBlock :: Writer -> Block -> BlockNode -> IO ()
checkNewBlock wr b n =
  getBestBlock wr >>= \case
    Nothing
      | isGenesis n -> return ()
      | otherwise -> do
          logError wr $ "Cannot import non-genesis block: " <> blockHashToHex (headerHash b.header)
          throwIO BestBlockNotFound
    Just h
      | b.header.prev == h -> return ()
      | otherwise -> do
          logError wr $ "Block does not build on head: " <> blockHashToHex (headerHash b.header)
          throwIO PrevBlockNotBest

-- | Import a block that builds on the best block, and make it the best block.
-- Returns its data and the data of its transactions.
--
-- It works in the stages that the head of this module describes, and notes
-- how long each took ('noteBlockTimes').
--
-- The block is not validated: the node that the store follows did that
-- (see the head of the module).
importBlock :: Writer -> Block -> BlockNode -> IO (BlockData, [TxData])
importBlock wr b n = snd <$> importPrepared wr b n

-- | 'importBlock', with what was worked out of the block.
importPrepared :: Writer -> Block -> BlockNode -> IO (PreparedBlock, (BlockData, [TxData]))
importPrepared wr b n = do
  checkNewBlock wr b n
  (pb, preparing) <- stopwatch (prepareBlock (writerNet wr) b)
  (kinds, reading) <- stopwatch (readAheadBlock wr pb)
  (done, applying) <- stopwatch (applyBlock wr b n pb (getUnspent wr))
  noteBlockTimes wr preparing reading kinds applying
  return (pb, done)

-- | 'importBlock', with where the node's files hold the block and its undo
-- record in the same batch ("Haskoin.Store.Database.BlockIndex"): the
-- import of the follower, which found the places in the node's files
-- ("Haskoin.Store.Node.Shared"), and of the tests and benchmarks that
-- wrote block files of a made-up chain. A block imported again after a
-- reorganisation is given its places again, as the node has them.
--
-- It writes where each transaction of the block starts in the two records
-- too ("Haskoin.Store.Database.Bodies"): the database holds no
-- transaction, and that is how one is read. The offsets in the block come
-- from the sizes of the transactions, worked out for the import already;
-- those in the undo record from a read of it, which the watch of the
-- node's files has just made, so that it is in the page cache. A block
-- whose undo record the files do not hold, or that does not decode, is
-- not imported.
importBlockAt :: Writer -> Block -> BlockNode -> BlockFileVal -> IO (BlockData, [TxData])
importBlockAt wr b n places = do
  (pb, done) <- importPrepared wr b n
  undo <- case places.undo of
    Nothing -> return Nothing
    Just at -> case (writerReader wr).blockFiles of
      Nothing -> do
        logError wr "Cannot read an undo record without the node's block files"
        throwIO BlockNotInFiles
      Just bf ->
        readUndoData bf at b.header.prev >>= \case
          Right bytes -> return (Just bytes)
          Left e -> do
            logError wr $ "Cannot read the undo record of block " <> blockHashToHex h <> ": " <> cs e
            throwIO BlockNotInFiles
  let first = B.length (encode b.header) + B.length (encode (VarInt (fromIntegral (length pb.txs))))
  txs <- case blockTxPlaces (writerNet wr) first (map (.size) pb.txs) undo of
    Right txs -> return txs
    Left e -> do
      logError wr $ "Cannot find the transactions of block " <> blockHashToHex h <> ": " <> cs e
      throwIO BlockNotInFiles
  writeRaw wr (blockFileOps db h places)
  writeRaw wr (txPlacesOps db h txs)
  return done
  where
    h = headerHash b.header
    db = (writerReader wr).db

-- | A transaction of a block with what its import needs of it, worked out
-- once, from the transaction alone.
data PreparedTx = PreparedTx
  { tx :: !Tx,
    -- | its hash
    txid :: !TxHash,
    -- | the outputs that it spends, in the order of its inputs: none for a
    -- coinbase
    spends :: ![OutPoint],
    -- | the address of each of its outputs, for those that have one
    paid :: ![Maybe Address],
    -- | the tokens of each of its outputs, for those that hold any
    -- (CashTokens, on Bitcoin Cash only)
    tokens :: ![Maybe TokenData],
    -- | bytes that it takes in a block, with its witness
    size :: !Int,
    -- | the same without its witness
    base :: !Int
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (NFData)

-- | A block with what its import needs of it, worked out once.
data PreparedBlock = PreparedBlock
  { -- | its transactions, in its order
    txs :: ![PreparedTx],
    -- | the same, each after those that it spends, with its position in
    -- the block ('sortTxs')
    ordered :: ![(Word32, PreparedTx)],
    -- | bytes of the block
    size :: !Int,
    -- | weight of the block, as BIP 141 defines it
    weight :: !Int
  }
  deriving (Eq, Show)

-- | Work out what the import of a block needs of it, on all cores.
--
-- Each transaction is serialised once without its witness: the hash is
-- taken of those bytes, and their length is its part of the size of the
-- block. One with a witness is serialised once more for its length. The
-- size and the weight of the block are sums of those, with the header and
-- the count of transactions, instead of two more serialisations of the
-- whole block.
prepareBlock :: Network -> Block -> IO PreparedBlock
prepareBlock net b = do
  txs <- concat <$> onAllCores 2 16 (evaluate . force . map (prepareTx net)) b.txs
  let count = length txs
      overhead = B.length (encode b.header) + B.length (encode (VarInt (fromIntegral count)))
      base = overhead + sum (map (.base) txs)
      full = overhead + sum (map (.size) txs)
      ordered = sortTxsWith (.txid) (.tx) txs
  -- the sort is part of this stage
  _ <- evaluate (length ordered)
  return PreparedBlock {txs, ordered, size = full, weight = 3 * base + full}

-- | Work out what the import of a block needs of one of its transactions.
prepareTx :: Network -> Tx -> PreparedTx
prepareTx net tx =
  PreparedTx
    { tx,
      txid = TxHash (doubleSHA256 stripped),
      spends = prevOuts tx,
      paid = map (eitherToMaybe . scriptToAddressBS net . (.script)) tx.outputs,
      tokens = map (scriptTokens net . (.script)) tx.outputs,
      size = if null tx.witness then B.length stripped else B.length (encode tx),
      base = B.length stripped
    }
  where
    -- what 'txHash' hashes
    stripped = encode (tx :: Tx) {witness = []}

-- | Read ahead what the rules will read from the database for a block,
-- into the read cache of the batch: the outputs that the block spends and
-- does not make, as unspent outputs of the chain, with multi-gets on all
-- cores. Their values, scripts and positions are what the balances and the
-- indexes of the block are made from.
--
-- An output that a transaction of the block makes is not asked for. The
-- database does not have it, and the rules find it in the changes of the
-- batch, since each transaction is applied after those that it spends. On
-- Bitcoin mainnet in November 2026 that was 3,000 to 6,500 of the inputs
-- of a block.
--
-- A key that is missing here costs a read when the rules ask for it, and
-- nothing else.
--
-- The balances of the addresses of the block, and the groups of spenders
-- of the outputs that it spends, are not read: they are changed without
-- being read (@addChainTx@). It says how long the read took, as
-- t'ReadTimes'.
--
readAheadBlock :: Writer -> PreparedBlock -> IO ReadTimes
readAheadBlock wr pb = do
  (_, unspentReads) <- stopwatch (readAheadUnspents wr outside)
  return ReadTimes {unspentReads}
  where
    made = H.fromList (map (.txid) pb.txs)
    -- the outputs that the block spends and that no transaction of the
    -- block makes
    outside = filter (not . (`H.member` made) . (.hash)) (concatMap (.spends) pb.txs)

-- | The rules of the import of a block, given what was worked out of it.
-- The function says what the unspent output of an outpoint is: the batch
-- that the import reads ('importBlock').
applyBlock ::
  Writer ->
  Block ->
  BlockNode ->
  PreparedBlock ->
  (OutPoint -> IO (Maybe Unspent)) ->
  IO (BlockData, [TxData])
applyBlock wr b n pb coinOf = do
  let net = writerNet wr
  -- the height at which the chain up to the parent switched to blocks of
  -- one minute, on Bitcoin Cash: no read on Bitcoin, eleven before the
  -- switch, some two hundred after it, all of headers that the batch has
  switched <-
    if isGenesis n
      then return Nothing
      else fasterBlocksHeight net (mainBlockTime (getBlocksAtHeight wr) (getBlock wr)) (n.height - 1)
  let subsidy = blockSubsidy net switched n.height
  bs <- getBlocksAtHeight wr n.height
  setBlocksAtHeight wr (nub (headerHash n.header : bs)) n.height
  setBest wr (headerHash n.header)
  tds <- importTxs wr n pb.ordered coinOf
  let bd =
        BlockData
          { height = n.height,
            main = True,
            work = n.work,
            header = n.header,
            size = fromIntegral pb.size,
            txs = map (.txid) pb.txs,
            weight = if net.segWit then fromIntegral pb.weight else 0,
            subsidy = subsidy,
            fee = sum $ map txDataFee tds,
            outputs = sum $ map (sum . map (.value) . (.outputs)) (drop 1 b.txs)
          }
  insertBlock wr bd
  logDebug wr $ "Finished importing block: " <> blockHashToHex (headerHash n.header)
  return (bd, tds)

-- | Import the transactions of a block, in dependency order.
importTxs ::
  Writer -> BlockNode -> [(Word32, PreparedTx)] -> (OutPoint -> IO (Maybe Unspent)) -> IO [TxData]
importTxs wr bn ordered coinOf = mapM (uncurry action) ordered
  where
    br i = BlockRef {height = bn.height, position = i}
    blockTime = fromIntegral bn.header.timestamp
    action i p
      -- only a transaction without inputs can be in the chain already:
      -- the inputs of any other would be spent
      | null p.spends =
          getTxRef wr p.txid >>= \case
            Just old -> moveChainTx wr p old (br i) blockTime
            Nothing -> importChainTx wr (br i) blockTime p coinOf
      | otherwise = importChainTx wr (br i) blockTime p coinOf

-- | Import a transaction of a block into the chain, with the time of the
-- block. Throws 'Orphan' if an output that it spends is not unspent in the
-- chain. That is not a check of the block: the output is read for what the
-- transaction needs of it, and there is nothing to go on with when it is
-- not there.
--
-- = Why the time of the block
--
-- What the chain's column families hold is to follow from the chain and
-- from nothing else: the same bytes on every store that has the same
-- blocks, whatever each of them saw before. The time of a transaction was
-- the one thing in them that did not. A store kept the time at which it
-- first saw a transaction in its mempool when a block confirmed it, so two
-- stores had two times for it, a store that synced later had the time of
-- the block, and the stores of a fleet gave different answers about the
-- same confirmed transaction. The time of first sight is what a
-- transaction has while it is in the pool.
importChainTx ::
  Writer -> BlockRef -> Word64 -> PreparedTx -> (OutPoint -> IO (Maybe Unspent)) -> IO TxData
importChainTx wr br time p coinOf = do
  us <- forM p.spends $ \o ->
    coinOf o >>= \case
      Just u -> return u
      Nothing -> do
        logError wr $ "Attempted to import a tx missing UTXO: " <> txHashToHex p.txid
        throwIO Orphan
  let td = prepareTxData br time p.tx us
  addChainTx wr p td us
  return td

-- | Give a confirmed transaction a new position in the chain: a block has a
-- transaction that is already confirmed, at the place given. Only two
-- coinbases of 2010 are, on Bitcoin; the later one takes the place of the
-- earlier, with the outputs that are still unspent, as in the layout of
-- version 20, and the time of the later block. A coinbase spends nothing,
-- and one of the same id is the same transaction, so the one of the block
-- is the one moved.
moveChainTx :: Writer -> PreparedTx -> BlockRef -> BlockRef -> Word64 -> IO TxData
moveChainTx wr p old new time = do
  forM_ (nub' (catMaybes p.paid)) $ \a -> do
    deleteAddrTx wr a old
    insertAddrTx wr a new
    modifyBalance wr a (movePlace old new)
  let made = [(Nothing, k) | o <- p.tx.outputs, Just k <- [scriptTokens' wr o.script]]
  forM_ (tokenCategories [] made) $ \c -> do
    deleteCatTx wr c TxRef {block = old, txid = h}
    insertCatTx wr c TxRef {block = new, txid = h}
  forM_ (zip [0 ..] p.tx.outputs) $ \(i, _) ->
    getUnspent wr (OutPoint h i) >>= mapM_ move
  insertTxRef wr h new
  return (prepareTxData new time p.tx [])
  where
    h = p.txid
    move u = do
      let u' = (u :: Unspent) {block = new}
      insertUnspent wr u'
      forM_ u.address $ \a -> deleteAddrUnspent wr a u >> insertAddrUnspent wr a u'
      forM_ (unspentTokens wr u) $ \k -> deleteCatUnspent wr k.category u >> insertCatUnspent wr k.category u'

-- | Revert the best block: make its parent the best block, mark it as not in
-- the main chain, and take its transactions out of the chain, each after
-- the transactions of the block that spend it. Throws 'BlockNotBest' if the
-- block is not the best block, and 'BlockNotInFiles' if the node's files no
-- longer hold it or its undo record: its transactions and the outputs that
-- they spent are read there, at the places that its import recorded
-- ("Haskoin.Store.Database.Bodies"), and the database keeps no copy of
-- them. A node that crashed before it flushed its files may have written
-- other blocks over those places; the bytes are then not the block's, and
-- are not used ("Haskoin.Store.Follow", "A block that cannot be taken
-- back").
--
-- Any block of the chain can be taken back this way, however deep, as long
-- as the node keeps its files: a node keeps the block and undo records of
-- every block, of its best chain or not, unless it prunes them, and a
-- store does not follow a pruned node. A revert reads the block and its
-- undo record whole, and each balance that it changes, which an import
-- does not: it is slower than an import, and rare.
--
-- Nothing is kept of the transactions: the move of the fleet tip that
-- abandons the block empties the pool that the fleet shares, and the
-- keeper fills it again from its node's mempool, which holds them again
-- ("Haskoin.Store.Fleet.Member").
revertBlock :: Writer -> BlockHash -> IO ()
revertBlock wr bh = void (revertBlock' wr bh)

-- | 'revertBlock', with the unspent outputs of earlier blocks that it made
-- unspent again: the coins that the block had spent.
revertBlock' :: Writer -> BlockHash -> IO [Unspent]
revertBlock' wr bh = do
  bd <-
    bestBlockData wr >>= \b ->
      if headerHash b.header == bh
        then return b
        else do
          logError wr $ "Cannot revert non-head block: " <> blockHashToHex bh
          throwIO BlockNotBest
  tds <-
    blockTxData (writerReader wr) bd >>= \case
      Just tds -> return (HM.fromList tds)
      Nothing -> do
        logError wr $ "Cannot read the transactions of block " <> blockHashToHex bh <> " in the node's files"
        throwIO BlockNotInFiles
  setBest wr bd.header.prev
  insertBlock wr bd {main = False}
  -- out of the chain, each after the transactions that spend it
  let made = H.fromList bd.txs
  restored <- forM (reverse (sortTxs (map (.tx) (HM.elems tds)))) (leave tds . txHash . snd)
  return [u | u <- concat restored, not (H.member u.outpoint.hash made)]
  where
    -- take a transaction that nothing in the chain spends out of the chain
    leave tds h = do
      td <- case HM.lookup h tds of
        Just td -> return td
        Nothing -> do
          logDebug wr $ "Tx not found: " <> txHashToHex h
          throwIO TxNotFound
      spent <- spentOutputs wr td.block (length td.tx.outputs)
      unless (null spent) $ do
        logError wr $ "Tried to revert spent tx: " <> txHashToHex h
        throwIO TxSpent
      removeChainTx wr td

-- The chain's column families
-------------------------------------------------------------------------------

-- | Data of a new transaction of a block, from its position, time and the
-- outputs it spends. It cannot be replaced by fee: a block confirms it.
prepareTxData :: BlockRef -> Word64 -> Tx -> [Unspent] -> TxData
prepareTxData br tt tx us =
  TxData
    { block = br,
      tx = tx,
      prevs = ps,
      deleted = False,
      rbf = False,
      timestamp = tt,
      spenders = I.empty
    }
  where
    mkprv Unspent {..} = Prev script value
    ps = I.fromList $ zip [0 ..] $ map mkprv us

-- | Change the balance of an address in the chain, by reading it and
-- writing it whole, head included. An address whose balance goes back to
-- nothing, as when the only block that paid it is reverted, has none.
--
-- The import of a block does not go through here: it changes a balance
-- without reading it (@addChainTx@). This is for taking a block out.
modifyBalance :: Writer -> Address -> (BalVal -> BalVal) -> IO ()
modifyBalance wr a f = do
  b <- f . fromMaybe def <$> getBalance wr a
  if nullBalVal b then deleteBalance wr a else setBalance wr a b

-- | Whether a balance is that of an address that was never used: every
-- number of it is zero. Its head is then none.
nullBalVal :: BalVal -> Bool
nullBalVal b = all (== 0) [b.confirmed, b.unconfirmed, b.utxo, b.txs, b.received]

-- | Change the tokens of a category at an address in the chain, by reading
-- them and writing them whole, as 'modifyBalance' does a balance.
modifyTokBal :: Writer -> Address -> TxHash -> (TokBalVal -> TokBalVal) -> IO ()
modifyTokBal wr a c f = do
  v <- f . fromMaybe def <$> getTokBal wr a c
  setTokBal wr a c (Just v)

-- | The tokens of the script field of an output, on Bitcoin Cash.
scriptTokens' :: Writer -> B.ByteString -> Maybe TokenData
scriptTokens' wr = scriptTokens (writerNet wr)

-- | The tokens of an unspent output.
unspentTokens :: Writer -> Unspent -> Maybe TokenData
unspentTokens wr u = scriptTokens' wr u.script

-- | What an output that holds some tokens adds to the token balance of its
-- address: its fungible amount, its non-fungible token if any, and one
-- output. The amount received and the count of transactions are counted
-- apart.
tokensIn :: TokenData -> TokBalVal
tokensIn t = (def :: TokBalVal) {amount = t.amount, nfts = maybe 0 (const 1) t.nft, outputs = 1}

-- | What an output that holds some tokens takes off the token balance of
-- its address when it is spent: 'tokensIn', each number by its two's
-- complement, which a merge adds. The amount received stays, as it is a
-- sum of everything that ever came in: no merge record takes from it, which
-- the merge operator of the tokens relies on, since it stops that amount at
-- 2^64 - 1 ('addTokBalVal').
tokensOut :: TokenData -> TokBalVal
tokensOut t =
  (def :: TokBalVal) {amount = negate i.amount, nfts = negate i.nfts, outputs = negate i.outputs}
  where
    i = tokensIn t

-- | Take the tokens of an output out of a token balance, or stop if any
-- number would go below zero.
takeTokens :: TokenData -> TokBalVal -> TokBalVal
takeTokens t v =
  v
    { amount = less "token amount" v.amount d.amount,
      nfts = less "count of non-fungible tokens" v.nfts d.nfts,
      outputs = less "count of token outputs" v.outputs d.outputs
    }
  where
    d = tokensIn t

-- | The categories of the tokens that a transaction spends and makes.
tokenCategories :: [(Maybe Address, TokenData)] -> [(Maybe Address, TokenData)] -> [TxHash]
tokenCategories spent made = S.toList (S.fromList [t.category | (_, t) <- spent <> made])

-- | The addresses and categories of the tokens that a transaction spends
-- and makes, each pair once: their counts of transactions go up by one.
tokenHolders :: [(Maybe Address, TokenData)] -> [(Maybe Address, TokenData)] -> [(Address, TxHash)]
tokenHolders spent made = S.toList (S.fromList [(a, t.category) | (Just a, t) <- spent <> made])

-- | Subtract, or stop: no count or amount of the chain goes below zero.
less :: String -> Word64 -> Word64 -> Word64
less what x y
  | y > x = error $ "The " <> what <> " of an address would go below zero"
  | otherwise = x - y

-- | Take an output's tokens off the amount of tokens that an address
-- received, as a revert does, stopping at zero.
--
-- The amount received stops at 2^64 - 1
-- ('Haskoin.Store.Database.Types.addReceived'). After it has, the
-- figure is below the true sum, and a revert that takes off what it added
-- can take off more than is left: three receipts of 2^63 - 1 leave the
-- ceiling, and taking the three back leaves 2^63, then 1, then less than
-- nothing. So it stops at zero instead of failing the store. The figure
-- stays a lower bound of the true sum, which is all that it claims once it
-- has reached the ceiling. Below the ceiling nothing changes: a sum that
-- never stopped is exact, and what a revert takes off is in it.
lessReceived :: Word64 -> Word64 -> Word64
lessReceived x y = x - min x y

-- | Add a confirmed transaction to every index of the chain, given what
-- was worked out of it and the outputs that it spends, which must be
-- unspent in the chain.
--
-- Its addresses are those worked out before: of its outputs, and of the
-- outputs that it spends, which came with them. Each is taken once, by
-- comparing them: hashing an address, as 'nub'' does, costs more than the
-- few comparisons that a transaction needs. Each output is asked for
-- again as it is spent, which the batch answers from memory: it is how a
-- transaction that spends an output twice is stopped in an import
-- without validation ('importBlock'). It stays because it costs nothing
-- that could be measured: the benchmark took as long without it
-- (@docs\/block-import.md@).
--
-- = Nothing is read to be changed
--
-- A balance is changed by its differences ('mergeBalance') without reading
-- it: the batch writes them as merge records, and RocksDB works out the
-- values when they are read ("Haskoin.Store.Database.Merge"). A spender is
-- a key of its own for each spent output ('insertSpender'), put without
-- reading anything. Reading the balances and the groups of spenders was
-- most of the read ahead of a block on a store of mainnet, and the import
-- only read them to write them back.
--
-- Two things follow. A count or an amount of a balance is not checked
-- against going below zero here, as it is in 'removeChainTx', since that
-- takes the value: an output that is spent was unspent in the chain, so
-- its amount is in the balance. And a balance is never deleted here: the
-- count of transactions of every address that the transaction touches
-- goes up by one, so none of them comes to nothing. Taking a block out
-- reads each value and writes it whole ('removeChainTx').
--
-- The record that an address gets for the transaction carries the place of
-- the transaction's block, which the merge keeps as the newest of the head
-- of the balance if it is one of the two newest ('Haskoin.Store.Database.Types.BalVal').
addChainTx :: Writer -> PreparedTx -> TxData -> [Unspent] -> IO ()
addChainTx wr p td us = do
  forM_ (S.toList (S.fromList (mapMaybe (.address) us <> catMaybes p.paid))) $ \a -> do
    insertAddrTx wr a td.block
    mergeBalance wr a (def :: BalVal) {txs = 1, newest = placeOf td.block}
  forM_ (tokenCategories spent made) $ \c -> insertCatTx wr c TxRef {block = td.block, txid = h}
  forM_ (tokenHolders spent made) $ \(a, c) -> mergeTokBal wr a c (def :: TokBalVal) {count = 1}
  forM_ (zip4 [0 ..] td.tx.outputs p.paid p.tokens) $ \(i, o, address, tokens) -> do
    let u = Unspent {block = td.block, outpoint = OutPoint h i, value = o.value, script = o.script, address}
    -- only a coin of the nodes goes under UnspentKey, as a bootstrap
    -- writes them, so that the set is the node's own. An output that can never be spent,
    -- or one of the genesis block, has no key: nothing spends it ('isCoin')
    when (genesisless td.block && isCoin (writerNet wr) o.script) (insertUnspent wr u)
    forM_ address $ \a -> do
      insertAddrUnspent wr a u
      mergeBalance wr a (def :: BalVal) {confirmed = o.value, utxo = 1, received = o.value}
    forM_ tokens $ \t -> do
      insertCatUnspent wr t.category u
      forM_ address $ \a -> mergeTokBal wr a t.category (tokensIn t) {received = t.amount}
  zipWithM_ spend [0 ..] p.spends
  insertTxRef wr h td.block
  where
    genesisless = \case
      BlockRef {height} -> height /= 0
      MemRef {} -> False
    h = p.txid
    spent = [(u.address, t) | u <- us, Just t <- [unspentTokens wr u]]
    made = [(a, t) | (a, Just t) <- zip p.paid p.tokens]
    spend ix o = do
      u <-
        getUnspent wr o >>= \case
          Just u -> return u
          Nothing -> error $ "Could not find UTXO to spend: " <> show o
      deleteUnspent wr o
      -- under the key of the output, by the place of the transaction that
      -- made it, which the unspent output has: nothing is read for it
      insertSpender wr u.block o.index SpenderVal {block = td.block, index = ix}
      forM_ u.address $ \a -> do
        deleteAddrUnspent wr a u
        -- taken off by adding the two's complement
        mergeBalance wr a (def :: BalVal) {confirmed = negate u.value, utxo = negate 1}
      forM_ (unspentTokens wr u) $ \t -> do
        deleteCatUnspent wr t.category u
        forM_ u.address $ \a -> mergeTokBal wr a t.category (tokensOut t)

-- | The height of a place in the chain.
chainHeight :: BlockRef -> BlockHeight
chainHeight = \case
  BlockRef {height} -> height
  MemRef {} -> error "A transaction taken out of the chain is in a block"

-- | Take a confirmed transaction that nothing in the chain spends out of
-- every index of the chain, and make the outputs that it spent unspent
-- again.
--
-- Gives the outputs that it made unspent again. A count or an amount that
-- would go below zero stops the store (@less@), but for the amount of
-- tokens received, which stops at zero ('lessReceived').
--
-- The head of the balance of each address of the transaction becomes the
-- two newest rows of the address below the height of the transaction's
-- block, which are in the database: a revert runs one block at a time, in
-- a batch of its own, so the rows of the block are not yet gone from it
-- but are above that height, and are not read ('getHeadBelow', once for
-- each address and height in a batch).
removeChainTx :: Writer -> TxData -> IO [Unspent]
removeChainTx wr td = do
  forM_ (txDataAddresses wr td) $ \a -> do
    deleteAddrTx wr a td.block
    below <- getHeadBelow wr a (chainHeight td.block)
    modifyBalance wr a $ \b -> withHead below (b {txs = less "count of transactions" b.txs 1} :: BalVal)
  let spent = [(scriptAddress wr pv.script, t) | pv <- I.elems td.prevs, Just t <- [scriptTokens' wr pv.script]]
      made = [(scriptAddress wr o.script, t) | o <- td.tx.outputs, Just t <- [scriptTokens' wr o.script]]
  forM_ (tokenCategories spent made) $ \c -> deleteCatTx wr c TxRef {block = td.block, txid = h}
  forM_ (tokenHolders spent made) $ \(a, c) ->
    modifyTokBal wr a c $ \v -> v {count = less "count of token transactions" v.count 1}
  forM_ (zip [0 ..] td.tx.outputs) $ \(i, o) -> do
    let p = OutPoint h i
        u = unspentOutput wr td.block p o
    deleteUnspent wr p
    forM_ u.address $ \a -> do
      deleteAddrUnspent wr a u
      modifyBalance wr a $ \b ->
        (b :: BalVal)
          { confirmed = less "confirmed balance" b.confirmed o.value,
            utxo = less "count of unspent outputs" b.utxo 1,
            received = less "amount received" b.received o.value
          }
    forM_ (unspentTokens wr u) $ \t -> do
      deleteCatUnspent wr t.category u
      forM_ u.address $ \a ->
        modifyTokBal wr a t.category $ \v ->
          (takeTokens t v) {received = lessReceived v.received t.amount}
  -- an output that the transaction spent comes back from the undo record
  -- of its block, which has its amount and its script, and from the record
  -- of the transaction that made it, which says where that one is
  restored <- forM (zip [0 ..] (prevOuts td.tx)) $ \(i, p) -> do
    prev <-
      maybe (logError wr ("No previous output: " <> cs (show p)) >> throwIO TxNotFound) return (I.lookup i td.prevs)
    place <-
      getTxRef wr p.hash
        >>= maybe (logError wr ("No transaction of spent output: " <> cs (show p)) >> throwIO TxNotFound) return
    let u = unspentOutput wr place p TxOut {value = prev.value, script = prev.script}
    deleteSpender wr place p.index
    insertUnspent wr u
    forM_ u.address $ \a -> do
      insertAddrUnspent wr a u
      modifyBalance wr a $ \b -> (b :: BalVal) {confirmed = b.confirmed + prev.value, utxo = b.utxo + 1}
    forM_ (unspentTokens wr u) $ \t -> do
      insertCatUnspent wr t.category u
      forM_ u.address $ \a -> modifyTokBal wr a t.category (addTokBalVal (tokensIn t))
    return u
  deleteTxRef wr h
  return restored
  where
    h = txHash td.tx

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | Addresses that a transaction is indexed under: those of its outputs and
-- of the outputs that it spends. An output script counts only when it has
-- an address on the network.
txDataAddresses :: Writer -> TxData -> [Address]
txDataAddresses wr t =
  nub' . rights $
    map (scriptToAddressBS net . (.script)) (I.elems t.prevs)
      <> map (scriptToAddressBS net . (.script)) t.tx.outputs
  where
    net = writerNet wr :: Network

-- | Outputs spent by a transaction, without the null outpoint of a coinbase.
prevOuts :: Tx -> [OutPoint]
prevOuts tx = filter (/= nullOutPoint) (map (.outpoint) tx.inputs)

