{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.TipLayer.Fold
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The part of a fold that the database sees: one batch that takes the
-- oldest blocks of the tip layer out of the database and names the next
-- generation of the settled files (@docs\/tip-layer.md@, "The fold").
--
-- = The problem
--
-- A fold moves blocks from the database to the settled files. Both have
-- to change at one moment for every reader, and for a store that stops
-- in the middle: a block in both is counted twice in a balance, and a
-- block in neither is lost.
--
-- = The design
--
-- The files of the next generation are written first, beside those of
-- the current one ("Haskoin.Store.Settled.Fold"). Then 'foldDatabase'
-- changes the database in the one batch of its t'Writer':
--
-- * the records of the folded blocks, of their transactions, of their
--   entries in the histories and among the unspent outputs of the
--   addresses, the spenders of the outputs that they spend and where
--   those were made, are deleted;
-- * each balance is read, gets the negation of what the folded blocks
--   added to it, and is written whole, or deleted when it comes to
--   nothing. The store has one writer, so the balance read is the one
--   that the batch replaces;
-- * t'SettledKey' names the next generation and its fold height.
--
-- The batch is all or nothing, and the generation that the database
-- names is the one whose files go with its other keys: before the batch
-- the old generation with every tip key, after it the new one without
-- them. It is 'Haskoin.Store.TipLayer.Rules.foldTo' on the database, and
-- leaves the database of a store that took over at the new fold height:
-- tested in "Haskoin.Store.TipLayer.LogicSpec".
--
-- The unspent outputs and the tokens are not touched.
module Haskoin.Store.TipLayer.Fold
  ( FoldFailed (..),
    foldDepth,
    foldEvery,
    foldDue,
    foldedBlocks,
    foldDatabase,

    -- * With the files
    foldFacts,
    foldStore,
  )
where

import Control.Exception (Exception, throwIO)
import Control.Monad (foldM)
import Control.Monad (forM, forM_, unless, when)
import Data.Default (def)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.ByteString qualified as B
import Data.Map.Strict qualified as Map
import Data.Serialize (decode, encode)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Database.RocksDB (flush)
import Data.Set qualified as Set
import Database.RocksDB.Query (deleteOpCF, insertOp)
import Haskoin
  ( Address,
    Block (..),
    BlockHeight,
    Network (..),
    VarInt (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    eitherToMaybe,
    headerHash,
    nullOutPoint,
    scriptToAddressBS,
  )
import Haskoin.Node (Logger)
import Haskoin.Store.Data (BlockData (..), BlockRef (..), Prev (..), TxData (..), TxRef (..), Unspent (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), heightCF)
import Haskoin.Store.Database.Types
  ( BalVal (..),
    BlockFileVal (..),
    HeightKey (..),
    SettledKey (..),
    SettledVal (..),
    addBalVal,
    balanceToVal,
    valToBalance,
  )
import Haskoin.Store.Database.Writer
import Haskoin.Store.Settled.Build.Drive (readDecoded)
import Haskoin.Store.Settled.Files.Address.Record (Output (..))
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blocksTable)
import Haskoin.Store.Settled.Files.Manifest (Manifest (..), decodeManifest, fileNameText)
import Haskoin.Store.Settled.Files.Txids (encodeTxid, idPrefix)
import Haskoin.Store.Settled.Files.Txs (decodeTxPlace, txPlaceOffset, txPlaceSize)
import Haskoin.Store.Settled.Fold (Facts (..), FoldStep, FoldedBlock (..), foldDone, foldFiles, manifestOf)
import Haskoin.Store.Settled.Scan.AddressKey (addressKey)
import Haskoin.Store.Settled.Scan.BuildRecord (TxPlace (..))
import Haskoin.Store.TipLayer.Rules (Delta, isNoDelta, negateDelta)
import Haskoin.Validation.NodeFiles (Place (..))
import System.FilePath ((</>))
import System.IO (Handle, IOMode (ReadMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)

-- | Why a fold cannot be made. Nothing was written.
data FoldFailed
  = -- | the database names no settled files: it holds the whole chain
    NoSettledFiles
  | -- | the new fold height is not above the current one, or is above
    -- the best block
    FoldHeightWrong !BlockHeight !BlockHeight
  | -- | the database lacks a record of a block or of a transaction of the
    -- tip layer at this height
    TipRecordMissing !BlockHeight
  | -- | the files of the next generation could not be written, or those
    -- of the current one not read: why
    FilesFailed !String
  deriving (Eq, Show)

instance Exception FoldFailed

-- | How many blocks the tip layer always keeps: a reorganisation up to
-- this deep is a revert of blocks of the database.
foldDepth :: BlockHeight
foldDepth = 1000

-- | How many blocks a fold moves: about a day of Bitcoin.
foldEvery :: BlockHeight
foldEvery = 144

-- | The new fold height, when a fold is due: when the lower of the best
-- block of the store and the tip of its fleet is a fold depth and a fold
-- above the fold height. So no block that a fold moves is one that a
-- view can be of, and the tip layer holds between a fold depth and a
-- fold depth and a fold of blocks.
foldDue :: BlockHeight -> BlockHeight -> BlockHeight -> BlockHeight -> BlockHeight -> Maybe BlockHeight
foldDue depth every foldHeight own fleet
  | every > 0 && min own fleet >= foldHeight + depth + every = Just (foldHeight + every)
  | otherwise = Nothing

-- | The blocks that a fold to a height moves, lowest first: those of the
-- chain of the store above the fold height, up to the new one.
foldedBlocks :: Writer -> BlockHeight -> IO [BlockData]
foldedBlocks wr newFold = do
  old <- Q.getSettled (writerReader wr) >>= maybe (throwIO NoSettledFiles) return
  best <- getBestBlock wr >>= maybe (return Nothing) (getBlock wr)
  unless (newFold > old.height && maybe False (\b -> newFold <= b.height) best) $
    throwIO (FoldHeightWrong old.height newFold)
  forM [old.height + 1 .. newFold] $ \h -> do
    candidates <- getBlocksAtHeight wr h >>= mapM (getBlock wr)
    case [bd | Just bd <- candidates, bd.main] of
      [bd] -> return bd
      _ -> throwIO (TipRecordMissing h)

-- | The batch of a fold to the block of a height, which becomes the last
-- block of the settled files of the generation after the current one:
-- see the head of the module. The files of that generation must be on
-- the drive, whole, before the batch is written. Gives what the database
-- names from then on.
foldDatabase :: Writer -> BlockHeight -> IO SettledVal
foldDatabase wr newFold = do
  let r = writerReader wr
      net = writerNet wr
      -- a fold reads each record once: nothing of it is worth keeping
      once = withoutReadCache wr
      addressOf script = eitherToMaybe (scriptToAddressBS net script)
  old <- Q.getSettled r >>= maybe (throwIO NoSettledFiles) return
  blocks <- foldedBlocks wr newFold
  top <- maybe (throwIO (TipRecordMissing newFold)) return (lastOf blocks)
  added <- newIORef (Map.empty :: Map.Map Address Delta)
  let add a d = modifyIORef' added (Map.insertWith addBalVal a d)
  forM_ blocks $ \bd -> forM_ bd.txs $ \h -> do
    td <- getTxData once h >>= maybe (throwIO (TipRecordMissing bd.height)) return
    when td.deleted (throwIO (TipRecordMissing bd.height))
    let prevs = IntMap.elems td.prevs
        touched =
          Set.toList . Set.fromList $
            [a | pv <- prevs, Just a <- [addressOf pv.script]]
              <> [a | o <- td.tx.outputs, Just a <- [addressOf o.script]]
    deleteTxData wr h
    forM_ touched $ \a -> do
      deleteAddrTx wr a TxRef {block = td.block, txid = h}
      add a BalVal {confirmed = 0, unconfirmed = 0, utxo = 0, txs = 1, received = 0}
    forM_ (zip [0 ..] td.tx.outputs) $ \(i, o) -> forM_ (addressOf o.script) $ \a -> do
      let u = Unspent {block = td.block, outpoint = OutPoint h i, value = o.value, script = o.script, address = Just a}
      -- still there unless a tip block spent the output
      deleteAddrUnspent wr a u
      add a BalVal {confirmed = o.value, unconfirmed = 0, utxo = 1, txs = 0, received = o.value}
    forM_ (zip [0 ..] (filter (/= nullOutPoint) (map (.outpoint) td.tx.inputs))) $ \(i, p) -> do
      -- the settled files have the spender from now on
      deleteSpender wr p
      deleteSpent wr p
      forM_ (IntMap.lookup i td.prevs) $ \pv -> forM_ (addressOf pv.script) $ \a ->
        add a BalVal {confirmed = negate pv.value, unconfirmed = 0, utxo = negate 1, txs = 0, received = 0}
  -- each balance less what the folded blocks added: a difference since
  -- the new fold height
  deltas <- readIORef added
  forM_ (Map.toList deltas) $ \(a, d) -> do
    current <- maybe def balanceToVal <$> getBalance once a
    let after = addBalVal current (negateDelta d)
    if isNoDelta after then deleteBalance wr a else setBalance wr (valToBalance a after)
  -- the records of the blocks below the new fold height, with those that
  -- a reorganisation left at their heights
  forM_ [old.height .. newFold - 1] $ \h -> do
    getBlocksAtHeight wr h >>= mapM_ (deleteBlock wr)
    writeRaw wr (deleteOpCF (heightCF r.db) (HeightKey h))
  let new = SettledVal {generation = old.generation + 1, height = newFold, hash = headerHash top.header}
  writeRaw wr (insertOp SettledKey new)
  return new
  where
    lastOf xs = case reverse xs of
      x : _ -> Just x
      [] -> Nothing

-- | Where the transactions of a block of a fold are in the settled files
-- of the next generation: the number of its first transaction, the number
-- of its first output, and for each transaction the position of its first
-- output among the outputs of the block.
data Numbered = Numbered !Word32 !Word64 !(VU.Vector Word32)

-- | What the blocks of a fold say, with the numbers that the settled
-- files give their transactions and outputs
-- ('Haskoin.Store.Settled.Fold.Facts'), from the database and the block
-- files, given the manifest of the current generation.
--
-- A block is read from the block files, for the place of each of its
-- transactions. What it spends comes from the records of its
-- transactions, and where each spent output was made from
-- t'Haskoin.Store.Database.Types.SpentKey': the number of a settled
-- output is then arithmetic on the table of blocks and one read of
-- @txs.dat@, with no search of an id.
foldFacts :: Writer -> FilePath -> Manifest -> [BlockData] -> IO Facts
foldFacts wr folder manifest blocks = do
  table <- B.readFile (folder </> fileNameText manifest.blocks)
  settled <- either (throwIO . FilesFailed) return (blocksTable (fromIntegral manifest.height + 1) table)
  withBinaryFile (folder </> fileNameText manifest.txs) ReadMode $ \txs -> do
    (_, _, _, parts) <- foldM (one settled txs) (manifest.txCount, manifest.outputCount, Map.empty, []) blocks
    let ordered = reverse parts
    return
      Facts
        { blocks = map (\(b, _, _, _, _) -> b) ordered,
          txids = concatMap (\(_, x, _, _, _) -> x) ordered,
          spenders = concatMap (\(_, _, x, _, _) -> x) ordered,
          funded = concatMap (\(_, _, _, x, _) -> x) ordered,
          spent = concatMap (\(_, _, _, _, x) -> x) ordered
        }
  where
    r = writerReader wr
    net = writerNet wr
    once = withoutReadCache wr
    missing :: BlockHeight -> IO a
    missing = throwIO . TipRecordMissing
    one settled txs (firstTx, firstOutput, numbered, parts) bd = do
      let hash = headerHash bd.header
      raw <- getRawBlock r hash >>= maybe (missing bd.height) return
      block <- either (const (missing bd.height)) return (decode raw) :: IO Block
      val <- getBlockFileVal r hash >>= maybe (missing bd.height) return
      let count = length block.txs
          start = 80 + B.length (encode (VarInt (fromIntegral count)))
          offsets = scanl (+) start (map (B.length . encode) block.txs)
          firsts = scanl (+) 0 (map (length . (.outputs)) block.txs)
          outputs = sum (map (length . (.outputs)) block.txs)
          places = zipWith (\o f -> TxPlace {offset = fromIntegral o, firstOutput = fromIntegral f}) offsets firsts
          base = if net.segWit then (fromIntegral bd.weight - fromIntegral bd.size) `div` 3 else fromIntegral bd.size :: Int
          entry =
            BlockEntry
              { header = bd.header,
                block = val.block,
                undo = val.undo,
                firstTx,
                txCount = fromIntegral count,
                outputCount = fromIntegral outputs,
                inputCount = fromIntegral (sum (map (length . (.inputs)) block.txs)),
                firstOutput,
                fees = bd.fee,
                outputValue = sum [o.value | tx <- block.txs, o <- tx.outputs],
                weight = fromIntegral (3 * base + val.block.size),
                work = bd.work
              }
          here = Numbered firstTx firstOutput (VU.fromList (map fromIntegral (take count firsts)))
          numbered' = Map.insert bd.height here numbered
          numberOf j = firstTx + fromIntegral (j :: Int)
          txids = [encodeTxid (idPrefix h) (numberOf j) | (j, h) <- zip [0 ..] bd.txs]
          funded =
            [ (key, Output {tx = numberOf j, position = fromIntegral (f + k), amount = o.value})
            | (j, tx, f) <- zip3 [0 ..] block.txs firsts,
              (k, o) <- zip [0 ..] tx.outputs,
              Just key <- [addressKey net o.script]
            ]
      spends <- fmap concat . forM (zip3 [0 ..] bd.txs block.txs) $ \(j, h, tx) ->
        if all ((== nullOutPoint) . (.outpoint)) tx.inputs
          then return []
          else do
            td <- getTxData once h >>= maybe (missing bd.height) return
            forM (zip [0 ..] (map (.outpoint) tx.inputs)) $ \(i, p) -> do
              pv <- maybe (missing bd.height) return (IntMap.lookup i td.prevs)
              made <- getSpent wr p >>= maybe (missing bd.height) return
              (creator, position, blockFirst) <- placeOf settled txs numbered' bd.height made p.index
              return (blockFirst + fromIntegral position, numberOf j, (,(Output creator position pv.value, numberOf j)) <$> addressKey net pv.script)
      return
        ( firstTx + fromIntegral count,
          firstOutput + fromIntegral outputs,
          numbered',
          ( FoldedBlock {entry, hash, places = take count places},
            txids,
            [(output, spender) | (output, spender, _) <- spends],
            funded,
            [x | (_, _, Just x) <- spends]
          )
            : parts
        )
    -- the number of the transaction that made an output, the position of
    -- the output among those of its block, and the number of the first
    -- output of that block
    placeOf :: Blocks -> Handle -> Map.Map BlockHeight Numbered -> BlockHeight -> BlockRef -> Word32 -> IO (Word32, Word32, Word64)
    placeOf settled txs numbered at made index = case made of
      BlockRef {height, position}
        | height <= manifest.height -> do
            entry <- maybe (missing at) return (blockAt settled height)
            let number = entry.firstTx + position
            hSeek txs AbsoluteSeek (fromIntegral (txPlaceOffset number))
            place <- B.hGet txs txPlaceSize >>= either (throwIO . FilesFailed) return . decodeTxPlace
            return (number, place.firstOutput + index, entry.firstOutput)
        | Just (Numbered firstTx firstOutput firsts) <- Map.lookup height numbered,
          Just first <- firsts VU.!? fromIntegral position ->
            return (firstTx + position, first + index, firstOutput)
      _ -> missing at

-- | A fold of the store, to the block of a height: the files of the next
-- generation ('foldFiles'), then the batch of the database
-- ('foldDatabase'), then the journal of the fold goes
-- (@docs\/tip-layer.md@, "The fold"). The caller is the one that writes
-- to the database, between two blocks. The action is told each step of
-- the files when it is done.
--
-- The files are written inside the batch, before any of its writes: a
-- fold that fails, or a store that stops, before the batch is written
-- leaves the database on the current generation, and the next start or
-- the next fold undoes what the files got
-- ('Haskoin.Store.Settled.Fold.settleStart'). The database is flushed
-- before the journal is deleted, so that a journal is there for as long
-- as the batch may still be lost.
foldStore :: Network -> DatabaseReader -> Logger -> FilePath -> BlockHeight -> (FoldStep -> IO ()) -> IO SettledVal
foldStore net r logger folder newFold tell = do
  new <- runWriter net r logger $ \wr -> do
    old <- Q.getSettled r >>= maybe (throwIO NoSettledFiles) return
    manifest <-
      readDecoded decodeManifest (manifestOf folder old.generation)
        >>= maybe (throwIO (FilesFailed "the manifest of the current generation cannot be read")) return
    blocks <- foldedBlocks wr newFold
    facts <- foldFacts wr folder manifest blocks
    _ <- foldFiles folder old.generation manifest facts tell >>= either (throwIO . FilesFailed) return
    foldDatabase wr newFold
  flush r.db Nothing
  foldDone folder
  return new
