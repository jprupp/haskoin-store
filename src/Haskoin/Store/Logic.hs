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
-- ("Haskoin.Store.Fleet.Pool"), so these rules never meet an unconfirmed
-- transaction. 'importBlock' and 'revertBlock' are the only functions that
-- write to the column families of the chain, and what they write depends
-- on the block and on those column families alone: the same bytes on every
-- store that has the same blocks.
--
-- A reverted block takes its transactions out of the chain. They are not
-- kept anywhere in the database: the member that moves the fleet tip reads
-- them from its view of the database at the old tip, and gives them back to
-- the pool ("Haskoin.Store.Fleet.Member").
--
-- The import of a block also writes the block and its undo data to the
-- block files of the store, and syncs them, before its batch names them
-- (@keepBlock@, "Haskoin.Store.BlockFiles"). A revert leaves the files as
-- they are: the records of a reverted block stay, as in the nodes.
--
-- = Importing a block in stages
--
-- 'importBlock' works in four stages, and 'acceptBlock' in the same four
-- with validation between the second and the third, so that a full block
-- takes a second or two and not eighteen, as it did on a store of mainnet whose disk and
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
-- block writes how they change, as merge records, and RocksDB works out
-- the values when they are read (@addChainTx@,
-- "Haskoin.Store.Database.Merge").
--
-- = Validation comes first
--
-- A store is a full node: 'acceptBlock' validates a block with the rules of
-- the network before any change is made ("Haskoin.Store.Validate",
-- @docs\/validation.md@), and a block that fails throws there, with a
-- batch that has nothing in it. Then it runs the rules of this module with
-- the coins that validation says the block spends.
--
-- So the rules of the indexes read what they need to write a block, and
-- nothing to check it:
--
-- * __No spender of the chain is read.__ A block writes its spenders as
--   merge records and never reads a group of them.
--
-- * __An output that the block makes is not read from the database__ by
--   these rules. They find it in the changes of the batch, as each
--   transaction is applied after those that it spends (@readAheadBlock@).
--   Validation reads them where the node checks BIP 30.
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
-- 'importBlock' is the same import without validation, for a tool or a
-- test that makes its own blocks. A block that is not valid is promised
-- one thing there: it is written whole or not at all, since a batch that
-- throws writes nothing ("Haskoin.Store.Database.Writer"). It is still
-- refused when the one read that stays finds nothing: an output that does
-- not exist, that the chain has as spent, or that an earlier transaction
-- of the block spent, is not there to be read, and the block is an
-- 'Orphan'. A transaction that spends one output twice stops the batch
-- too, when it comes to spend what it just spent (@addChainTx@): a look
-- in the changes of the batch, in memory.
module Haskoin.Store.Logic
  ( ImportException (..),
    initBest,
    revertBlock,
    importBlock,

    -- * With validation
    acceptBlock,
    disconnectBlock,
    UndoMismatch (..),
    blockUndoChanges,

    -- * What a block needs worked out once
    PreparedBlock (..),
    PreparedTx (..),
    prepareBlock,
  )
where

import Control.DeepSeq (NFData, force)
import Control.Exception (Exception, evaluate, throwIO)
import Control.Monad (forM, forM_, unless, void, when, zipWithM_)
import Data.HashMap.Strict qualified as HashMap
import Data.Bifunctor (first)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.Either (rights)
import Data.Functor ((<&>))
import Data.HashSet qualified as H
import Data.IntMap.Strict qualified as I
import Data.List (nub, zip4)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, mapMaybe)
import Data.Serialize (decode, encode)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Word (Word32, Word64)
import GHC.Generics (Generic)
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
    ChainFamily (..),
    BlockHeader (..),
    BlockHeight,
    BlockNode (..),
    Network (..),
    OutPoint (..),
    TokenData (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    VarInt (..),
    blockHashToHex,
    computeSubsidy,
    doubleSHA256,
    eitherToMaybe,
    genesisBlock,
    genesisNode,
    headerHash,
    isGenesis,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
    txHashToHex,
  )
import Haskoin.Store.Log (LogLevel (..), logAt)
import Data.Maybe (maybeToList)
import Data.String.Conversions (cs)
import Haskoin.Store.BlockFiles (BlockFiles, StoreBlocks (..), Written (..), appendBlock, appendUndo, syncBlockFiles)
import Haskoin.Store.Common (nub', replacedKept, sortTxs, sortTxsWith)
import Haskoin.Store.BlockFiles (readUndoData, storeReader)
import Haskoin.Store.Database.BlockIndex (blockFileOps, getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Validate
import Haskoin.Store.Validate.State
import Haskoin.Validation
  ( ChainContext (..),
    ChainState,
    chainStateUtxoHash,
    emptyUtxoHash,
    genesisState,
    lockTimeHeights,
    withUtxoHash,
  )
import Haskoin.Store.NodeFiles (decodeUndo)
import Haskoin.Validation.BitcoinCashNode.Block (BlockChanges (..), applyBlockBelowAnchor)
import Haskoin.Validation.BitcoinCore.Block (BlockCoins (..))
import Haskoin.Validation.BitcoinCore.Block qualified as CoreBlock
import Haskoin.Validation.BitcoinCore.Transaction (isCoinBase)
import Haskoin.Validation.UtxoHash (disconnectCoins)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Validation.Common (CoinChanges (..), Utxo (..), UtxoView)
import Haskoin.Store.NodeFiles (Place (..), undoFromChanges)
import Haskoin.Store.Data
import Haskoin.Store.Database.Types (BalVal (..), BlockFileVal (..), TokBalVal (..), addTokBalVal)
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
  | -- | tip layer: the block is at or below the fold height, so its records
    -- are in the settled files, and a revert of it is a partial rebuild
    -- of those files (@docs\/tip-layer.md@, "Reorganisations")
    BelowFold
  | -- | tip layer: the database does not say where an output that the block
    -- spent was made, under its t'Haskoin.Store.Database.Types.SpentKey'
    SpentNotFound
  deriving (Eq, Ord, Exception)

instance Show ImportException where
  show PrevBlockNotBest = "Previous block not best"
  show Orphan = "Orphan"
  show BestBlockNotFound = "Best block not found"
  show BlockNotBest = "Block not best"
  show TxNotFound = "Transaction not found"
  show TxSpent = "Transaction is spent"
  show BelowFold = "Block is at or below the fold height"
  show SpentNotFound = "Place of a spent output not found"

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

-- | Data of a confirmed transaction, with the spenders of its outputs that
-- are in blocks. Version 20 kept the bodies of deleted transactions in the
-- same place; they do not count.
chainTx :: Writer -> TxHash -> IO (Maybe TxData)
chainTx wr h =
  getTxData wr h <&> \case
    Just td | not td.deleted -> Just td
    _ -> Nothing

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
-- The block is __not validated__: this is for a tool or a test that makes
-- its own blocks, and for the genesis block. A store connects the blocks
-- of its peers with 'acceptBlock'.
importBlock :: Writer -> Block -> BlockNode -> IO (BlockData, [TxData])
importBlock wr b n = do
  checkNewBlock wr b n
  (pb, preparing) <- stopwatch (prepareBlock (writerNet wr) b)
  (kinds, reading) <- stopwatch (readAheadBlock wr pb [])
  ((done, spent), applying) <- stopwatch (applyBlock wr b n pb (getUnspent wr))
  forM_ (ownFiles (writerReader wr)) $ \bf -> keepBlock wr bf b n (CoinChanges (mapMaybe coin spent) [])
  noteBlockTimes wr preparing reading kinds applying
  return done
  where
    coin u = (u.outpoint,) <$> unspentCoin u

-- | Validate a block that builds on the best block, and import it if it
-- passes: 'importBlock' for a store that is a full node. One block to a
-- batch.
--
-- The stages are those of 'importBlock', with one more before any change
-- is made:
--
-- 1. __Prepare__, as before.
--
-- 2. __Read ahead__ the coins that the rules look up
--    ('Haskoin.Store.Validate.neededCoins'): the outputs that the block
--    spends, as before, and where the node checks BIP 30 the outputs that
--    it makes.
--
-- 3. __Validate__ ('Haskoin.Store.Validate.checkBlock'), with a view of
--    those coins, where the header chain stands for the block, the state
--    that the rules carry from its parent, and the height of the tip of
--    the best valid chain of headers, which decides whether its scripts
--    run. A block that fails throws v'BlockRefused' here: the batch has
--    no change yet, and writes none.
--
-- 4. __Apply__, with the coins that validation says the block spends and
--    no other: an output of an earlier block that the rules spend comes
--    from the changes of validation, never from a read of its own, and
--    the list that the rules spent is compared with that of validation
--    ('CoinsDiffer'). So what validation judged and what the database
--    becomes are one set of coins.
--
-- 5. __Keep__ the block and its undo data in the block files. The undo
--    data is made from the changes of validation
--    ('Haskoin.Store.NodeFiles.undoFromChanges').
--
-- 6. With the batch of the block go the state of the rules after it, the
--    hash of the coin set for a store that carries it, and from which
--    height the database validated its chain
--    ("Haskoin.Store.Validate.State").
--
-- A block of the node of the operator ('Haskoin.Store.Validate.FromOwnNode')
-- goes through the same stages, but the third checks only what storing it
-- needs ('Haskoin.Store.Validate.trustBlock'), and what the database says
-- that it validated has it at the level of the coins.
acceptBlock :: Validation -> Source -> Writer -> Block -> BlockNode -> IO (BlockData, [TxData])
acceptBlock v source wr b n = do
  checkNewBlock wr b n
  let net = writerNet wr
      r = writerReader wr
      hash = headerHash n.header
  (pb, preparing) <- stopwatch (prepareBlock net b)
  let wanted = neededCoins net n.height hash [(p.txid, p.tx) | p <- pb.txs]
  (kinds, reading) <- stopwatch (readAheadBlock wr pb wanted)
  (checked, coins) <- validateBlock v source wr b n wanted
  let changes = checked.changes
      made = H.fromList (map (.txid) pb.txs)
      spent = HashMap.fromList [(o, u) | (o, _) <- changes.spent, Just u <- [HashMap.lookup o coins]]
      -- a coin of an earlier block comes from validation alone
      coinOf o
        | H.member o.hash made = getUnspent wr o
        | otherwise = return (HashMap.lookup o spent)
  ((done, applied), applying) <- stopwatch (applyBlock wr b n pb coinOf)
  unless (isGenesis n || map (.outpoint) applied == map fst changes.spent) $
    throwIO (CoinsDiffer hash "the rules of the import spent other coins than validation")
  forM_ (ownFiles r) $ \bf -> keepBlock wr bf b n changes
  let st = checked.state
  writeRaw wr (chainStateOp hash st)
  forM_ (chainStateUtxoHash st) $ \h -> writeRaw wr (coinHashOp hash (encode h))
  old <- getValidated r
  writeRaw wr (validatedOp (noteConnected checked.work.level n.height old))
  noteBlockTimes wr preparing reading kinds applying
  blockConnected v b checked.work
  return done

-- | The verdict of validation on a block, with the unspent outputs that
-- were read for it. Throws v'BlockRefused' for a block that fails.
validateBlock ::
  Validation -> Source -> Writer -> Block -> BlockNode -> [OutPoint] -> IO (Checked, HashMap.HashMap OutPoint Unspent)
validateBlock v source wr b n wanted = do
  let net = writerNet wr
      hash = headerHash n.header
  found <- forM wanted $ \o -> fmap (o,) <$> getUnspent wr o
  let coins = HashMap.fromList (catMaybes found)
      view = coinsView net coins
  (st, ctx) <-
    if isGenesis n
      then do
        -- the genesis block is not validated, as in the nodes, and makes
        -- no coin: the hash of the coin set starts empty after it
        let carried = if v.config.commitment then withUtxoHash (emptyUtxoHash net) else id
            nowhere = ChainContext {height = 0, medianTimePast = 0, medianTimeAt = const Nothing}
        return (carried (genesisState net), nowhere)
      else do
        ctx <-
          v.headers.contextAfter n.header.prev (lockTimeHeights n.height view b.txs)
            >>= either (throwIO . NoContext hash) return
        st <- parentState v wr n
        return (st, ctx)
  tip <- v.headers.tipNode
  checkBlock v source tip st ctx view b >>= \case
    Left why -> do
      blockFailed v hash why
      throwIO BlockRefused {hash, height = n.height, why}
    Right checked -> return (checked, coins)

-- | The state of the rules after the parent of a block: what the database
-- keeps for it, or for a database that kept none what its blocks give
-- ('recoverChainState'); with the hash of the coin set for a store that
-- carries it, which must be that of the parent.
parentState :: Validation -> Writer -> BlockNode -> IO ChainState
parentState v wr n = do
  let r = writerReader wr
      prev = n.header.prev
      hash = headerHash n.header
  base <-
    getChainStateVal r prev >>= \case
      Just st -> return st
      Nothing ->
        Q.getBlock r prev >>= \case
          Nothing -> throwIO (NoChainState hash "the parent of the block is not in the database")
          Just bd -> recoverChainState r bd >>= either (throwIO . NoChainState hash) return
  if v.config.commitment
    then
      getCoinHash r >>= \case
        Just (at, bytes) | at == prev, Right h <- decode bytes -> return (withUtxoHash h base)
        -- the genesis block makes no coin, and is imported without a hash
        _ | n.height == 1 -> return (withUtxoHash (emptyUtxoHash (writerNet wr)) base)
        _ -> throwIO (NoCoinHash prev)
    else return base

-- | Revert the best block ('revertBlock') for a store that validates.
--
-- The coins that the revert makes unspent again are compared with the
-- undo record of the block in the block files, coin for coin: the output,
-- the height of its block and whether a coinbase made it ('CoinsDiffer').
-- The undo record is what validation said the block spent when it was
-- connected, so a block comes out as it went in. The indexes themselves
-- are still taken out from the records of the transactions: an unspent
-- output of the store has the position of its transaction in its block,
-- which the undo data of the nodes does not hold.
--
-- The hash of the coin set, for a store that carries it, is carried back
-- with the same record ('Haskoin.Validation.UtxoHash.disconnectCoins'),
-- and what the database says that it validated loses the block. The state
-- of the rules after the parent is where the import of the parent left
-- it, under the hash of the parent.
disconnectBlock :: Validation -> Writer -> BlockHash -> IO ()
disconnectBlock v wr bh = do
  let r = writerReader wr
  bd <- bestBlockData wr
  restored <- revertBlock' wr bh
  undone <- undoChanges r bd
  forM_ undone $ \changes -> do
    let coin u = (u.outpoint,) <$> unspentCoin u
        ours = S.fromList (map (\(o, c) -> (o, c.output, c.height, c.coinbase)) (mapMaybe coin restored))
        theirs = S.fromList (map (\(o, c) -> (o, c.output, c.height, c.coinbase)) changes.spent)
    unless (ours == theirs) $
      throwIO (CoinsDiffer bh "the coins that the revert gave back are not those of the undo record")
  old <- getValidated r
  writeRaw wr (validatedOp (noteReverted bd.height old))
  when v.config.commitment $ do
    changes <- maybe (throwIO (NoCoinHash bh)) return undone
    getCoinHash r >>= \case
      Just (at, bytes) | at == bh, Right h <- decode bytes ->
        writeRaw wr (coinHashOp bd.header.prev (encode (disconnectCoins bd.height bh changes h)))
      _ -> throwIO (NoCoinHash bh)
  where
    -- what the block did to the coins, from its records in the block
    -- files, if they are there and whole
    undoChanges r bd = case r.blockFiles of
      Nothing -> return Nothing
      Just bf ->
        getBlockFileVal r bh >>= \case
          Just val | Just place <- val.undo -> do
            raw <- getRawBlock r bh
            undo <- readUndoData (storeReader bf) place bd.header.prev
            let read' = do
                  block <- maybe (Left "the block is not in the block files") decode raw
                  coins <- first show . decodeUndo r.net =<< undo
                  first show (blockUndoChanges r.net bd.height block coins)
            case read' of
              Right changes -> return (Just changes)
              Left e -> do
                logError wr $ "Undo record of block " <> blockHashToHex bh <> " cannot be read: " <> cs e
                return Nothing
          _ -> return Nothing

-- | The block files of the store's own, which an import writes to: none
-- for a store that reads the files of its node, where the follower names
-- the places that the node wrote (@docs\/shared-files.md@), and none for
-- a database without block files.
ownFiles :: DatabaseReader -> Maybe BlockFiles
ownFiles r = case r.blockFiles of
  Just (OwnBlocks bf) -> Just bf
  _ -> Nothing

-- | Write a block and its undo data to the block files, sync them, and add
-- where they are to the batch ("Haskoin.Store.Database.BlockIndex"), given
-- the unspent outputs that the block spent, as the import read them.
--
-- The undo data of the nodes needs, for each coin spent, its output, the
-- height of its block and whether a coinbase made it. The import reads
-- every coin that a block spends from an earlier block as an unspent
-- output of the database, which has all three: the output, and the height
-- and position in its block, the coinbase being at position 0. The coins
-- that the block makes and spends itself are made from the block
-- ('undoFromChanges').
--
-- A block whose records are in the files already, one that a
-- reorganisation reverted and that is imported again, is not written
-- again, as the nodes do not write a block twice. The genesis block has no
-- undo record, as in the nodes.
keepBlock :: Writer -> BlockFiles -> Block -> BlockNode -> CoinChanges -> IO ()
keepBlock wr bf b n changes = do
  let r = writerReader wr
      h = headerHash n.header
  getBlockFileVal r h >>= \case
    Just _ -> return ()
    Nothing -> do
      undo <-
        if isGenesis n
          then return Nothing
          else case undoFromChanges n.height b changes of
            Right u -> return (Just u)
            Left (k, j) -> do
              logError wr $
                "No coin for input "
                  <> cs (show j)
                  <> " of transaction "
                  <> cs (show k)
                  <> " of block "
                  <> blockHashToHex h
              throwIO Orphan
      wb <- appendBlock bf n.height (fromIntegral n.header.timestamp) b
      wu <- forM undo (appendUndo bf wb.place.file b.header.prev)
      syncBlockFiles bf
      mapM_ (writeRaw wr) $
        blockFileOps r.db h BlockFileVal {block = wb.place, undo = (.place) <$> wu} (wb : maybeToList wu)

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
-- The second list is of outputs that validation looks up besides
-- ('Haskoin.Store.Validate.neededCoins'): they are read with the others.
readAheadBlock :: Writer -> PreparedBlock -> [OutPoint] -> IO ReadTimes
readAheadBlock wr pb more
  | not (readsAhead wr) = return noReads
  | otherwise = do
      (_, unspentReads) <- stopwatch (readAheadUnspents wr (outside <> more))
      return ReadTimes {unspentReads, spenderReads = 0, balanceReads = 0}
  where
    made = H.fromList (map (.txid) pb.txs)
    -- the outputs that the block spends and that no transaction of the
    -- block makes
    outside = filter (not . (`H.member` made) . (.hash)) (concatMap (.spends) pb.txs)

-- | The rules of the import of a block, given what was worked out of it.
-- Gives also the unspent outputs of earlier blocks that the block spent.
-- The function says what the unspent output of an outpoint is: the batch
-- for a block that is not validated, and for one that is, the batch for
-- the outputs that the block makes and the coins of validation for the
-- others ('acceptBlock').
applyBlock ::
  Writer ->
  Block ->
  BlockNode ->
  PreparedBlock ->
  (OutPoint -> IO (Maybe Unspent)) ->
  IO ((BlockData, [TxData]), [Unspent])
applyBlock wr b n pb coinOf = do
  let net = writerNet wr
      subsidy = computeSubsidy net n.height
  bs <- getBlocksAtHeight wr n.height
  setBlocksAtHeight wr (nub (headerHash n.header : bs)) n.height
  setBest wr (headerHash n.header)
  imported <- importTxs wr n pb.ordered coinOf
  let tds = map fst imported
      made = H.fromList (map (.txid) pb.txs)
      -- in the order of the block, as validation lists them
      byPlace = I.fromList [(fromIntegral i, us) | ((i, _), (_, us)) <- zip pb.ordered imported]
      spent = [u | us <- I.elems byPlace, u <- us, not (H.member u.outpoint.hash made)]
  when (n.height >= replacedKept) $
    getReplacedAt wr (n.height - replacedKept) >>= mapM_ (deleteReplaced wr)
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
  return ((bd, tds), spent)

-- | Import the transactions of a block, in dependency order, each with the
-- unspent outputs that it spent.
importTxs ::
  Writer -> BlockNode -> [(Word32, PreparedTx)] -> (OutPoint -> IO (Maybe Unspent)) -> IO [(TxData, [Unspent])]
importTxs wr bn ordered coinOf = mapM (uncurry action) ordered
  where
    br i = BlockRef {height = bn.height, position = i}
    blockTime = fromIntegral bn.header.timestamp
    action i p
      -- only a transaction without inputs can be in the chain already:
      -- the inputs of any other would be spent
      | null p.spends =
          chainTx wr p.txid >>= \case
            Just td -> (,[]) <$> moveChainTx wr td (br i) blockTime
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
  Writer -> BlockRef -> Word64 -> PreparedTx -> (OutPoint -> IO (Maybe Unspent)) -> IO (TxData, [Unspent])
importChainTx wr br time p coinOf = do
  us <- forM p.spends $ \o ->
    coinOf o >>= \case
      Just u -> return u
      Nothing -> do
        logError wr $ "Attempted to import a tx missing UTXO: " <> txHashToHex p.txid
        throwIO Orphan
  let td = prepareTxData br time p.tx us
  addChainTx wr p td us
  return (td, us)

-- | Give a confirmed transaction a new position in the chain: a block has a
-- transaction that is already confirmed. Only two coinbases of 2010 are, on
-- Bitcoin; the later one takes the place of the earlier, with the outputs
-- that are still unspent, as in the layout of version 20, and the time of
-- the later block.
moveChainTx :: Writer -> TxData -> BlockRef -> Word64 -> IO TxData
moveChainTx wr t new time = do
  forM_ (txDataAddresses wr t) $ \a -> do
    deleteAddrTx wr a TxRef {block = t.block, txid = h}
    insertAddrTx wr a TxRef {block = new, txid = h}
  let spent = [(Nothing, k) | pv <- I.elems t.prevs, Just k <- [scriptTokens' wr pv.script]]
      made = [(Nothing, k) | o <- t.tx.outputs, Just k <- [scriptTokens' wr o.script]]
  forM_ (tokenCategories spent made) $ \c -> do
    deleteCatTx wr c TxRef {block = t.block, txid = h}
    insertCatTx wr c TxRef {block = new, txid = h}
  forM_ (zip [0 ..] t.tx.outputs) $ \(i, _) ->
    getUnspent wr (OutPoint h i) >>= mapM_ move
  let td = (t :: TxData) {block = new, timestamp = time}
  insertTx wr td
  return td
  where
    h = txHash t.tx
    move u = do
      let u' = (u :: Unspent) {block = new}
      insertUnspent wr u'
      forM_ u.address $ \a -> deleteAddrUnspent wr a u >> insertAddrUnspent wr a u'
      forM_ (unspentTokens wr u) $ \k -> deleteCatUnspent wr k.category u >> insertCatUnspent wr k.category u'

-- | Revert the best block: make its parent the best block, mark it as not in
-- the main chain, and take its transactions out of the chain, each after
-- the transactions of the block that spend it. Throws 'BlockNotBest' if the
-- block is not the best block.
--
-- Nothing is kept of the transactions: the pool that the fleet shares gets
-- them back from the member that moves the tip, which reads them from its
-- view of the database at the old tip ("Haskoin.Store.Fleet.Member").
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
  -- tip layer: a settled block is not reverted here
  fold <- foldHeightOf wr
  when (maybe False (bd.height <=) fold) $ do
    logError wr $ "Cannot revert a settled block: " <> blockHashToHex bh
    throwIO BelowFold
  tds <- mapM inChain bd.txs
  setBest wr bd.header.prev
  insertBlock wr bd {main = False}
  -- what the block replaced is not replaced any more
  getReplacedAt wr bd.height >>= mapM_ (deleteReplaced wr)
  -- out of the chain, each after the transactions that spend it
  let made = H.fromList bd.txs
  restored <- forM (reverse (sortTxs (map (.tx) tds))) (leave . txHash . snd)
  return [u | u <- concat restored, not (H.member u.outpoint.hash made)]
  where
    inChain h =
      chainTx wr h >>= \case
        Just td -> return td
        Nothing -> do
          logDebug wr $ "Tx not found: " <> txHashToHex h
          throwIO TxNotFound
    -- take a transaction that nothing in the chain spends out of the chain
    leave h = do
      td <- inChain h
      spent <- getChainSpenders wr h (length td.tx.outputs)
      unless (I.null spent) $ do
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
-- writing it whole. An address whose balance goes back to nothing, as when
-- the only block that paid it is reverted, has none.
--
-- The import of a block does not go through here: it changes a balance
-- without reading it (@addChainTx@). This is for taking a block out.
modifyBalance :: Writer -> Address -> (Balance -> Balance) -> IO ()
modifyBalance wr a f = do
  b <- f . fromMaybe (zeroBalance a) <$> getBalance wr a
  if nullBalance b then deleteBalance wr a else setBalance wr b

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

-- | Each number of a token balance taken off, by its two's complement: what
-- a merge adds to take a balance away.
negateTokBalVal :: TokBalVal -> TokBalVal
negateTokBalVal v =
  TokBalVal
    { amount = negate v.amount,
      nfts = negate v.nfts,
      outputs = negate v.outputs,
      count = negate v.count,
      received = negate v.received
    }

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
-- A balance is changed by its differences ('mergeBalance') and a spender
-- is added to its group ('mergeSpender') without reading either: the batch
-- writes them as merge records, and RocksDB works out the values when they
-- are read ("Haskoin.Store.Database.Merge"). Reading the balances and the
-- groups of spenders was most of the read ahead of a block on a store of
-- mainnet, and the import only read them to write them back.
--
-- Two things follow. A count or an amount of a balance is not checked
-- against going below zero here, as it is in 'removeChainTx', since that
-- takes the value: an output that is spent was unspent in the chain, so
-- its amount is in the balance. And a balance is never deleted here: the
-- count of transactions of every address that the transaction touches
-- goes up by one, so none of them comes to nothing. Taking a block out
-- reads each value and writes it whole ('removeChainTx').
addChainTx :: Writer -> PreparedTx -> TxData -> [Unspent] -> IO ()
addChainTx wr p td us = do
  forM_ (S.toList (S.fromList (mapMaybe (.address) us <> catMaybes p.paid))) $ \a -> do
    insertAddrTx wr a TxRef {block = td.block, txid = h}
    mergeBalance wr a (def :: BalVal) {txs = 1}
  forM_ (tokenCategories spent made) $ \c -> insertCatTx wr c TxRef {block = td.block, txid = h}
  forM_ (tokenHolders spent made) $ \(a, c) -> mergeTokBal wr a c (def :: TokBalVal) {count = 1}
  forM_ (zip4 [0 ..] td.tx.outputs p.paid p.tokens) $ \(i, o, address, tokens) -> do
    let u = Unspent {block = td.block, outpoint = OutPoint h i, value = o.value, script = o.script, address}
    -- tip layer: only a coin of the nodes goes under UnspentKey, as a
    -- bootstrap writes them, so that the set is the same whichever way
    -- the store came to its chain. An output that can never be spent,
    -- or one of the genesis block, has no key: nothing spends it, and
    -- validation would find it missing anyway ('storeCoin')
    when (isJust (storeCoin (writerNet wr) u)) (insertUnspent wr u)
    forM_ address $ \a -> do
      insertAddrUnspent wr a u
      mergeBalance wr a (def :: BalVal) {confirmed = o.value, utxo = 1, received = o.value}
    forM_ tokens $ \t -> do
      insertCatUnspent wr t.category u
      forM_ address $ \a -> mergeTokBal wr a t.category (tokensIn t) {received = t.amount}
  zipWithM_ spend [0 ..] p.spends
  insertTxOf wr h td
  where
    h = p.txid
    spent = [(u.address, t) | u <- us, Just t <- [unspentTokens wr u]]
    made = [(a, t) | (a, Just t) <- zip p.paid p.tokens]
    spend ix o = do
      u <-
        getUnspent wr o >>= \case
          Just u -> return u
          Nothing -> error $ "Could not find UTXO to spend: " <> show o
      deleteUnspent wr o
      -- under the key of the output: the record of the transaction that
      -- made it is written once, when it is confirmed, and is not read
      -- here either
      mergeSpender wr o (Spender h ix)
      -- tip layer: where the output was made, for the revert and the fold
      insertSpent wr o u.block
      fold <- foldHeightOf wr
      forM_ u.address $ \a -> do
        -- tip layer: a settled output has no entry of its address in the
        -- database, and its entry in the settled files stays
        when (tipMade fold u.block) (deleteAddrUnspent wr a u)
        -- taken off by adding the two's complement
        mergeBalance wr a (def :: BalVal) {confirmed = negate u.value, utxo = negate 1}
      forM_ (unspentTokens wr u) $ \t -> do
        deleteCatUnspent wr t.category u
        forM_ u.address $ \a -> mergeTokBal wr a t.category (negateTokBalVal (tokensIn t))

-- | Take a confirmed transaction that nothing in the chain spends out of
-- every index of the chain, and make the outputs that it spent unspent
-- again.
--
-- Gives the outputs that it made unspent again.
removeChainTx :: Writer -> TxData -> IO [Unspent]
removeChainTx wr td = do
  -- tip layer: with settled files a balance is a difference since the
  -- fold height, and its numbers go down modulo 2^64
  fold <- foldHeightOf wr
  let sub = minus fold
  forM_ (txDataAddresses wr td) $ \a -> do
    deleteAddrTx wr a TxRef {block = td.block, txid = h}
    modifyBalance wr a $ \b -> (b :: Balance) {txs = sub "count of transactions" b.txs 1}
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
        (b :: Balance)
          { confirmed = sub "confirmed balance" b.confirmed o.value,
            utxo = sub "count of unspent outputs" b.utxo 1,
            received = sub "amount received" b.received o.value
          }
    forM_ (unspentTokens wr u) $ \t -> do
      deleteCatUnspent wr t.category u
      forM_ u.address $ \a ->
        modifyTokBal wr a t.category $ \v ->
          (takeTokens t v) {received = less "token amount received" v.received t.amount}
  -- tip layer: an output that the transaction spent comes back from the
  -- record of the transaction itself, which has its amount and its
  -- script, and from where the import kept its place. The record of the
  -- transaction that made it is not read: it may be settled.
  restored <- forM (zip [0 ..] (prevOuts td.tx)) $ \(i, p) -> do
    prev <-
      maybe (logError wr ("No previous output: " <> cs (show p)) >> throwIO TxNotFound) return (I.lookup i td.prevs)
    place <-
      getSpent wr p
        >>= maybe (logError wr ("No place of spent output: " <> cs (show p)) >> throwIO SpentNotFound) return
    let u = unspentOutput wr place p TxOut {value = prev.value, script = prev.script}
    deleteSpender wr p
    deleteSpent wr p
    insertUnspent wr u
    forM_ u.address $ \a -> do
      -- a settled output never lost its entry in the settled files
      when (tipMade fold place) (insertAddrUnspent wr a u)
      modifyBalance wr a $ \b -> (b :: Balance) {confirmed = b.confirmed + prev.value, utxo = b.utxo + 1}
    forM_ (unspentTokens wr u) $ \t -> do
      insertCatUnspent wr t.category u
      forM_ u.address $ \a -> modifyTokBal wr a t.category (addTokBalVal (tokensIn t))
    return u
  deleteTxData wr h
  return restored
  where
    h = txHash td.tx

-- | Subtract, for a balance of the chain. A database that holds the whole
-- chain has whole balances, and none of their numbers goes below zero
-- ('less'). With settled files a balance of the database is a difference
-- since the fold height, each number modulo 2^64: an address that only
-- lost coins since then has the two's complement of what it lost
-- ("Haskoin.Store.TipLayer.Rules").
minus :: Maybe BlockHeight -> String -> Word64 -> Word64 -> Word64
minus Nothing what x y = less what x y
minus (Just _) _ x y = x - y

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

-- | Why a block and an undo record cannot give the changes of the block
-- ('blockUndoChanges').
data UndoMismatch
  = -- | its count of entries is not the count of transactions of the block
    -- but the coinbase: the record is not this block's
    UndoTxCountMismatch !Int !Int
  | -- | the entry of the transaction at this index of the block holds
    -- another count of coins than its inputs: the record is not this
    -- block's
    UndoInputCountMismatch !Int
  | -- | a coin of the undo data has no height (undo data of before Bitcoin
    -- Core 0.15): the transaction index in the block and the input
    HeightUnknown !Int !Int
  | -- | the block does not connect with these coins, as its chain applies
    -- it: the reason of the validation of haskoin-core
    UndoBlockRefused !String
  deriving (Eq, Show)

-- | The t'CoinChanges' of a block from its undo data, at its height, for
-- 'disconnectBlock': the same as the block functions of the chain give
-- with a set of coins ('Haskoin.Validation.BitcoinCore.Block.applyBlock',
-- 'Haskoin.Validation.BitcoinCashNode.Block.applyBlockBelowAnchor', which
-- this calls with the coins of the undo data and which check the Merkle
-- root), with no set of coins. Refused: undo data of another shape than
-- the block, and a coin without a height. It goes with the validation of
-- the store.
blockUndoChanges :: Network -> BlockHeight -> Block -> [[Utxo]] -> Either UndoMismatch CoinChanges
blockUndoChanges net height block undo = do
  let txs = filter (not . isCoinBase) block.txs
  unless (length txs == length undo) (Left (UndoTxCountMismatch (length txs) (length undo)))
  sequence_
    [ do
        unless (length t.inputs == length coins) (Left (UndoInputCountMismatch k))
        case [j | (j, c) <- zip [0 ..] coins, c.height == 0] of
          j : _ -> Left (HeightUnknown k j)
          [] -> Right ()
    | (k, t, coins) <- zip3 [1 ..] txs undo
    ]
  case net.chain of
    Bitcoin ->
      either
        (Left . UndoBlockRefused . show)
        (\c -> Right (CoinChanges c.spent c.created))
        (CoreBlock.applyBlock view height block)
    BitcoinCash ->
      either
        (Left . UndoBlockRefused . show)
        (\c -> Right (CoinChanges c.spent c.created))
        (applyBlockBelowAnchor height view block)
  where
    view = undoView block undo

-- | The coins that the inputs of a block spend, from its undo data, as a
-- view for the block functions of a chain. Inputs beyond the undo data
-- have no coin.
undoView :: Block -> [[Utxo]] -> UtxoView
undoView block undo = \op -> HashMap.lookup op table
  where
    table =
      HashMap.fromList
        [ (i.outpoint, c)
        | (t, coins) <- zip (filter (not . isCoinBase) block.txs) undo,
          (i, c) <- zip t.inputs coins
        ]
