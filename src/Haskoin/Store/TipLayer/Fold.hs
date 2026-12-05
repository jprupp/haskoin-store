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
-- tested in @Haskoin.Store.TipLayer.LogicSpec@.
--
-- The unspent outputs and the tokens are not touched.
module Haskoin.Store.TipLayer.Fold
  ( FoldFailed (..),
    SettledConfig (..),
    settledConfig,
    defaultJoinAt,
    minimumFoldDepth,
    checkSettledConfig,
    foldDue,
    foldedBlocks,
    foldDatabase,
    FoldPlan (..),
    FoldTx (..),
    planFold,
    applyFold,

    -- * With the files
    foldFacts,
    prepareFold,
    finishFold,
    foldStore,

    -- * The join of base and recent
    joinDue,
    prepareJoin,
    finishJoin,
  )
where

import Control.Exception (Exception, bracket, throwIO)
import Control.Monad (foldM)
import Control.Monad (forM, forM_, unless, when)
import Data.Containers.ListUtils (nubOrd)
import Data.Default (def)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.ByteString qualified as B
import Data.Map.Strict qualified as Map
import Data.ByteString.Short (toShort)
import Data.Serialize (decode, encode)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Database.RocksDB (flush)
import Data.Set qualified as Set
import Database.RocksDB.Query (deleteOpCF, insertOp, retrieve)
import Haskoin
  ( Address,
    TxHash,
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
import Haskoin.Store.Log (Logger)
import Haskoin.Store.Data (BlockData (..), BlockRef (..), Prev (..), TxData (..), TxRef (..), Unspent (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), heightCF)
import Haskoin.Store.Database.Types
  ( BalVal (..),
    BlockFileVal (..),
    BlockMode (..),
    BlockModeKey (..),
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
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), decodeEntry, entrySize)
import Haskoin.Store.Settled.Files.Manifest (Manifest (..), decodeManifest, fileNameText)
import Haskoin.Store.Settled.Files.Txids (encodeTxid, idPrefix)
import Haskoin.Store.Settled.Files.Txs (decodeTxPlace, txPlaceOffset, txPlaceSize)
import Haskoin.Store.Settled.Fold (Facts (..), FoldStep, FoldedBlock (..), foldDone, foldFiles, manifestOf)
import Haskoin.Store.Settled.Join (DriveRoom (..), joinFiles, partBytes, recentBytes, roomMargin)
import Haskoin.Store.Settled.Generations (generationAt)
import Haskoin.Store.Settled.Read (Generation (..), describeOpenFailure, openGenerationAt, sharedBy)
import Haskoin.Store.Settled.Read.Index (Index (..), describeFailure)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressDigest, addressKey, addressKeySize)
import Haskoin.Store.Settled.Scan.BuildRecord (TxPlace (..))
import Haskoin.Store.TipLayer.Rules (Delta, isNoDelta, negateDelta)
import Haskoin.Store.NodeFiles (Place (..))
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
  | -- | the store is configured to fold as it cannot: why
    -- ('checkSettledConfig')
    SettledConfigWrong !String
  deriving (Eq, Show)

instance Exception FoldFailed

-- | The settled files of a store, and how it folds into them: store
-- options (@--fold-depth@, @--fold-every@ of the program).
data SettledConfig = SettledConfig
  { -- | the folder of the settled files, where a bootstrap leaves them
    folder :: !FilePath,
    -- | how many blocks the tip layer always keeps: a reorganisation up
    -- to this deep is a revert of blocks of the database, and a deeper
    -- one is refused, and needs a new bootstrap. At least
    -- 'minimumFoldDepth'.
    depth :: !BlockHeight,
    -- | how many blocks a fold moves, and so how often a fold is made
    every :: !BlockHeight,
    -- | the bytes of the recent files at which they are joined into a
    -- new base ("Haskoin.Store.Settled.Join"): each fold writes them
    -- again whole, so this bounds what a fold writes
    joinAt :: !Int
  }
  deriving (Eq, Show)

-- | The settled files of a folder, with the default fold depth, 144
-- blocks (a day of Bitcoin), and a fold every 6 blocks (an hour).
--
-- Why these: a reorganisation of more than a day is an event that
-- warrants stopping the store and making a new bootstrap, so the tip
-- layer need not keep more; a small tip layer is a small database, and
-- a fold of a few blocks is short. A fold every block would write the
-- recent files as often as blocks come; every 6 blocks, about an hour,
-- they are written 24 times a day. The recent files are joined into a
-- new base when they reach 256 MiB, which bounds what a fold writes: on
-- mainnet they grow by about 22 MB a day, so a join comes every 12 days
-- or so (256 MiB is 268 MB, twelve days of 22 MB), and reads and writes
-- the base files once (67 GB).
settledConfig :: FilePath -> SettledConfig
settledConfig folder = SettledConfig {folder, depth = 144, every = 6, joinAt = defaultJoinAt}

-- | The bytes of recent files at which they are joined, by default:
-- 256 MiB (see 'settledConfig').
defaultJoinAt :: Int
defaultJoinAt = 256 * 1024 * 1024

-- | The smallest fold depth: 100 blocks. The rules of a store that
-- validates trust a block that deep less than the tip, and the owner's
-- requirement is that a reorganisation of 100 blocks is followed.
minimumFoldDepth :: BlockHeight
minimumFoldDepth = 100

-- | A configuration that a store can run with, or why not: a fold depth
-- below 'minimumFoldDepth', or a fold of no block.
checkSettledConfig :: SettledConfig -> Either String SettledConfig
checkSettledConfig cfg
  | cfg.depth < minimumFoldDepth =
      Left ("the fold depth is " <> show cfg.depth <> " blocks, below the least, " <> show minimumFoldDepth)
  | cfg.every < 1 = Left "a fold must move at least one block"
  | cfg.joinAt < 1 = Left "a join must wait for some bytes of recent files"
  | otherwise = Right cfg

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

-- | What the batch of a fold writes, worked out from the blocks that it
-- moves alone: see 'planFold' and 'applyFold'.
data FoldPlan = FoldPlan
  { -- | what the database names before the fold, and after it
    old :: !SettledVal,
    new :: !SettledVal,
    -- | the transactions of the folded blocks, lowest block first
    txs :: ![FoldTx],
    -- | what the folded blocks added to the balance of each address
    added :: !(Map.Map Address Delta)
  }

-- | The keys of the tip layer that one transaction of a fold has.
data FoldTx = FoldTx
  { txid :: !TxHash,
    block :: !BlockRef,
    -- | the addresses that it spends from or pays to
    touched :: ![Address],
    -- | its outputs that have an address
    made :: ![(Address, Unspent)],
    -- | the outputs that it spends
    spent :: ![OutPoint]
  }

-- | The batch of a fold to the block of a height, which becomes the last
-- block of the settled files of the generation after the current one:
-- see the head of the module. The files of that generation must be on
-- the drive, whole, before the batch is written. Gives what the database
-- names from then on. It is 'planFold' then 'applyFold', in one batch.
foldDatabase :: Writer -> BlockHeight -> IO SettledVal
foldDatabase wr newFold = planFold wr newFold >>= applyFold wr

-- | What the batch of a fold writes, from the records of the folded
-- blocks and of their transactions. It reads nothing that the import of
-- a new block or the revert of one changes: the folded blocks are a
-- fold depth below the tip ('foldDue'), and no revert reaches them. So
-- it can run beside the block store, on a batch that writes nothing,
-- while the block store goes on; only 'applyFold' must be in the batch
-- of the block store.
planFold :: Writer -> BlockHeight -> IO FoldPlan
planFold wr newFold = do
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
  txs <- forM blocks $ \bd -> forM bd.txs $ \h -> do
    td <- getTxData once h >>= maybe (throwIO (TipRecordMissing bd.height)) return
    when td.deleted (throwIO (TipRecordMissing bd.height))
    let prevs = IntMap.elems td.prevs
        touched =
          Set.toList . Set.fromList $
            [a | pv <- prevs, Just a <- [addressOf pv.script]]
              <> [a | o <- td.tx.outputs, Just a <- [addressOf o.script]]
        made =
          [ ( a,
              Unspent {block = td.block, outpoint = OutPoint h i, value = o.value, script = o.script, address = Just a}
            )
          | (i, o) <- zip [0 ..] td.tx.outputs,
            Just a <- [addressOf o.script]
          ]
        spent = filter (/= nullOutPoint) (map (.outpoint) td.tx.inputs)
    forM_ touched $ \a -> add a BalVal {confirmed = 0, unconfirmed = 0, utxo = 0, txs = 1, received = 0}
    forM_ made $ \(a, u) -> add a BalVal {confirmed = u.value, unconfirmed = 0, utxo = 1, txs = 0, received = u.value}
    forM_ (zip [0 ..] spent) $ \(i, _) ->
      forM_ (IntMap.lookup i td.prevs) $ \pv -> forM_ (addressOf pv.script) $ \a ->
        add a BalVal {confirmed = negate pv.value, unconfirmed = 0, utxo = negate 1, txs = 0, received = 0}
    return FoldTx {txid = h, block = td.block, touched, made, spent}
  deltas <- readIORef added
  let new = SettledVal {generation = old.generation + 1, height = newFold, hash = headerHash top.header}
  return FoldPlan {old, new, txs = concat txs, added = deltas}
  where
    lastOf xs = case reverse xs of
      x : _ -> Just x
      [] -> Nothing

-- | The writes of a fold that 'planFold' worked out, in the batch of the
-- one that writes to the database: the keys of the folded blocks go, each
-- balance is read and less what they added, and t'SettledKey' names the
-- next generation. Throws t'FoldFailed' if the database no longer names
-- the generation of the plan.
applyFold :: Writer -> FoldPlan -> IO SettledVal
applyFold wr plan = do
  let r = writerReader wr
      once = withoutReadCache wr
  now <- Q.getSettled r
  unless (now == Just plan.old) $ throwIO (FoldHeightWrong plan.old.height plan.new.height)
  forM_ plan.txs $ \t -> do
    deleteTxData wr t.txid
    forM_ t.touched $ \a -> deleteAddrTx wr a TxRef {block = t.block, txid = t.txid}
    -- still there unless a tip block spent the output
    forM_ t.made $ \(a, u) -> deleteAddrUnspent wr a u
    -- the settled files have the spender from now on
    forM_ t.spent $ \p -> deleteSpender wr p >> deleteSpent wr p
  -- each balance less what the folded blocks added: a difference since
  -- the new fold height
  forM_ (Map.toList plan.added) $ \(a, d) -> do
    current <- maybe def balanceToVal <$> getBalance once a
    let after = addBalVal current (negateDelta d)
    if isNoDelta after then deleteBalance wr a else setBalance wr (valToBalance a after)
  -- the records of the blocks below the new fold height, with those that
  -- a reorganisation left at their heights
  forM_ [plan.old.height .. plan.new.height - 1] $ \h -> do
    getBlocksAtHeight wr h >>= mapM_ (deleteBlock wr)
    writeRaw wr (deleteOpCF (heightCF r.db) (HeightKey h))
  writeRaw wr (insertOp SettledKey plan.new)
  return plan.new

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
-- output is then arithmetic on the record of its block in @blocks.dat@
-- and one read of @txs.dat@, with no search of an id.
--
-- The record is read from the file at its place, as the place in
-- @txs.dat@ is: a read of 180 bytes for each settled output that the
-- blocks spend. The fold once read the whole table into memory and
-- indexed its hashes, which it does not use: a table of the whole chain
-- for the minute of each fold, 77 MiB on the testnet4 of Bitcoin Cash and
-- 0.22 GB on mainnet, beside those of the generations open.
foldFacts :: Writer -> FilePath -> Manifest -> [BlockData] -> IO Facts
foldFacts wr folder manifest blocks =
  withBinaryFile (folder </> fileNameText manifest.blocks) ReadMode $ \settled ->
  withBinaryFile (folder </> fileNameText manifest.txs) ReadMode $ \txs -> do
    (_, _, _, parts) <- foldM (one settled txs) (manifest.txCount, manifest.outputCount, Map.empty, []) blocks
    let ordered = reverse parts
    return
      Facts
        { blocks = map (\(b, _, _, _, _, _) -> b) ordered,
          txids = concatMap (\(_, x, _, _, _, _) -> x) ordered,
          spenders = concatMap (\(_, _, x, _, _, _) -> x) ordered,
          funded = concatMap (\(_, _, _, x, _, _) -> x) ordered,
          digests = nubOrd (concatMap (\(_, _, _, _, _, x) -> x) ordered),
          spent = concatMap (\(_, _, _, _, x, _) -> x) ordered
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
          base
            | net.segWit = (fromIntegral bd.weight - fromIntegral bd.size) `div` 3
            | otherwise = fromIntegral bd.size :: Int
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
          -- the key of the digest is its first bytes, as 'addressKey' takes them
          digests =
            [ (AddressKey (toShort (B.take addressKeySize digest)), digest)
            | tx <- block.txs,
              o <- tx.outputs,
              Just digest <- [addressDigest net o.script]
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
              let spentFrom = (,(Output creator position pv.value, numberOf j)) <$> addressKey net pv.script
              return (blockFirst + fromIntegral position, numberOf j, spentFrom)
      return
        ( firstTx + fromIntegral count,
          firstOutput + fromIntegral outputs,
          numbered',
          ( FoldedBlock {entry, hash, places = take count places},
            txids,
            [(output, spender) | (output, spender, _) <- spends],
            funded,
            [x | (_, _, Just x) <- spends],
            digests
          )
            : parts
        )
    -- the number of the transaction that made an output, the position of
    -- the output among those of its block, and the number of the first
    -- output of that block
    placeOf ::
      Handle ->
      Handle ->
      Map.Map BlockHeight Numbered ->
      BlockHeight ->
      BlockRef ->
      Word32 ->
      IO (Word32, Word32, Word64)
    placeOf settled txs numbered at made index = case made of
      BlockRef {height, position}
        | height <= manifest.height -> do
            hSeek settled AbsoluteSeek (fromIntegral height * fromIntegral entrySize)
            entry <- B.hGet settled entrySize >>= either (throwIO . FilesFailed) return . decodeEntry
            let number = entry.firstTx + position
            hSeek txs AbsoluteSeek (fromIntegral (txPlaceOffset number))
            place <- B.hGet txs txPlaceSize >>= either (throwIO . FilesFailed) return . decodeTxPlace
            return (number, place.firstOutput + index, entry.firstOutput)
        | Just (Numbered firstTx firstOutput firsts) <- Map.lookup height numbered,
          Just first <- firsts VU.!? fromIntegral position ->
            return (firstTx + position, first + index, firstOutput)
      _ -> missing at

-- | The part of a fold that can run while the block store imports: the
-- files of the next generation ('foldFiles'), and the plan of its batch
-- ('planFold'), from the database and the block files as they are. It
-- writes nothing to the database. The block store then writes the plan
-- in its own batch ('finishFold'). A fold that fails, or a store that
-- stops, before that batch leaves the database on the current generation,
-- and the next start or the next fold undoes what the files got
-- ('Haskoin.Store.Settled.Fold.settleStart'). The action is told each
-- step of the files when it is done.
prepareFold :: Network -> DatabaseReader -> Logger -> FilePath -> BlockHeight -> (FoldStep -> IO ()) -> IO FoldPlan
prepareFold net r logger folder newFold tell =
  runWriter net r logger $ \wr -> do
    old <- Q.getSettled r >>= maybe (throwIO NoSettledFiles) return
    manifest <-
      readDecoded decodeManifest (manifestOf folder old.generation)
        >>= maybe (throwIO (FilesFailed "the manifest of the current generation cannot be read")) return
    blocks <- foldedBlocks wr newFold
    facts <- foldFacts wr folder manifest blocks
    added <- withCurrent old.generation $ \generation -> do
      unless (generation.index.manifest == manifest) $
        throwIO (FilesFailed "the generation open is not the one that the database names")
      sharedBy generation facts.digests >>= either (throwIO . FilesFailed . describeFailure) return
    _ <- foldFiles folder old.generation manifest facts added tell >>= either (throwIO . FilesFailed) return
    planFold wr newFold
  where
    -- The current generation: that of the store when it has its
    -- generations open, or else opened for the fold, on the block files
    -- that the database names
    withCurrent number go = case r.settled of
      Just gens -> generationAt gens number >>= go
      Nothing ->
        retrieve r.db BlockModeKey >>= \case
          Just (SharedFilesMode blocks _) ->
            bracket
              (openGenerationAt net folder (manifestOf folder number) blocks Nothing >>= either
                (throwIO . FilesFailed . describeOpenFailure) return)
              snd
              (go . fst)
          _ -> throwIO (FilesFailed "the database names no block files of a node for the settled files")

-- | The end of a fold, in the batch of the block store: the plan of
-- 'prepareFold' is written ('applyFold'), the database is flushed, and
-- the journal of the fold goes ('foldDone'). The database is flushed
-- before the journal is deleted, so that a journal is there for as long
-- as the batch may still be lost.
finishFold :: Network -> DatabaseReader -> Logger -> FilePath -> FoldPlan -> IO SettledVal
finishFold net r logger folder plan = do
  new <- runWriter net r logger (`applyFold` plan)
  flush r.db Nothing
  foldDone folder
  return new

-- | A whole fold of the store, to the block of a height: 'prepareFold',
-- then 'finishFold' (@docs\/tip-layer.md@, "The fold"). The caller is the
-- one that writes to the database, between two blocks.
foldStore :: Network -> DatabaseReader -> Logger -> FilePath -> BlockHeight -> (FoldStep -> IO ()) -> IO SettledVal
foldStore net r logger folder newFold tell =
  prepareFold net r logger folder newFold tell >>= finishFold net r logger folder

-- | Whether the recent files of the current generation are due to be
-- joined into a new base: they hold the bytes of the configuration.
joinDue :: SettledConfig -> Manifest -> Bool
joinDue cfg manifest = recentBytes manifest >= cfg.joinAt

-- | The part of a join that runs beside the block store: the base files
-- and the manifest of the next generation, from the open index of the
-- current one ('joinFiles'). It writes nothing to the database. Gives
-- what the database names before the join and after it; the block store
-- then names the new generation in its own batch ('finishJoin'). Throws
-- t'FoldFailed' when the join cannot be made, with what it wrote deleted.
prepareJoin :: FilePath -> SettledVal -> Index -> IO (SettledVal, SettledVal)
prepareJoin folder old index =
  joinFiles folder old.generation index partBytes roomMargin (\_ -> pure ()) >>= \case
    Left why -> throwIO (FilesFailed ("the join: " <> why))
    Right (Left room) ->
      throwIO . FilesFailed $
        "the join needs " <> show room.needed <> " bytes of the drive, and " <> show room.free <> " are free"
    Right (Right _) -> pure (old, old {generation = old.generation + 1})

-- | The end of a join, in the batch of the block store: the database
-- names the next generation, at the same fold height. Throws
-- t'FoldFailed' if the database no longer names the generation of the
-- join.
finishJoin :: Network -> DatabaseReader -> Logger -> (SettledVal, SettledVal) -> IO SettledVal
finishJoin net r logger (old, new) = do
  _ <- runWriter net r logger $ \wr -> do
    now <- Q.getSettled r
    unless (now == Just old) $ throwIO (FoldHeightWrong old.height new.height)
    writeRaw wr (insertOp SettledKey new)
  flush r.db Nothing
  return new
