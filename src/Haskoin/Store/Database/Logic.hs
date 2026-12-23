-- |
-- Module      : Haskoin.Store.Database.Logic
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The import of a block into the store's folder, and the taking back of
-- the newest blocks.
--
-- = Import
--
-- A block is worked out on all cores ('prepareBlock'), the outputs that it
-- spends are found in the newest view (@txids@, confirmed in @txs@, then
-- @spenders@, on all cores), its undo record is read from the
-- node's files, and its step is made ("Haskoin.Store.Database.Step") and
-- put on the layer. Nothing is read or written of the files of the folder
-- but by the reads; the fold writes them later, in a thread of its own.
--
-- The block is not validated: the node that the store follows did that.
--
-- = Taking back
--
-- A block is taken back by dropping the steps above its parent
-- ('takeBack'): nothing is read of the node's files. The block is kept, with
-- the ids of its transactions, as one taken back of the views from then on
-- (the type t'LeftBlock').
module Haskoin.Store.Database.Logic
  ( importBlock,
    importBlockAt,
    importBlockTimed,
    BlockTimes (..),
    initBest,
    takeBack,
    TakenBack (..),
    TakeBackFailure (..),
    genesisPlaces,
    writerFolder,
  )
where

import Control.Exception (evaluate, throwIO)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    KnownNetwork,
    Network,
    OutPoint (..),
    blockHashToHex,
    blockSubsidy,
    fasterBlocksHeight,
    genesisBlock,
    headerHash,
  )
import Haskoin.Store.BlockFiles (readUndoData)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, isGenesis)
import Haskoin.Store.Codec (encodeSmall)
import Haskoin.Store.Cores (onAllCores, stopwatch)
import Haskoin.Store.Data (BlockData)
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Chain (Chain (..), LeftBlock (..))
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder (Folder, Held (..), pushStep, rollbackTo, withHeld)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Reader qualified as R
import Haskoin.Store.Database.Records (BlockRecord (..), recordHead)
import Haskoin.Store.Database.Step (Source (..), StepInput (..), blockStep)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.Prepared (ImportException (..), PreparedBlock (..), PreparedTx (..), prepareBlock)
import Sediment qualified as S
import Sediment.Schema (StepId (..))

-- | The folder that a reader of the newest view reads, which the import
-- writes. A reader of one view is a fault of the caller.
writerFolder :: DatabaseReader n -> Folder
writerFolder r = case r.db of
  R.Live folder -> folder
  R.Fixed _ -> error "The import was given a reader of one view, not of the folder"

-- | Where the node's files hold the genesis block: first in @blk00000.dat@,
-- after the magic bytes and the size of its record, with no undo record.
-- The store never reads it there: its transaction is the network's.
genesisPlaces :: forall n. (KnownNetwork n) => Network n -> BlockFileVal
genesisPlaces _ =
  BlockFileVal {block = Place {file = 0, offset = 8, size = B.length (encode (genesisBlock @n))}, undo = Nothing}

-- | Import the genesis block if the folder has no best block yet.
initBest :: forall n. (KnownNetwork n) => DatabaseReader n -> IO (Either ImportException ())
initBest r = do
  best <- withHeld folder r.net r.spanBits r.metrics (C.getBestBlock . (.chain))
  if isNothing best
    then fmap (const ()) <$> importBlockAt r (genesisBlock @n) (genesisNode r.net) (genesisPlaces r.net)
    else return (Right ())
  where
    folder = writerFolder r

-- | 'importBlockAt' with no undo record: a block of only a coinbase, or the
-- genesis block, at made-up places. For the tests.
importBlock ::
  forall n.
  (KnownNetwork n) =>
  DatabaseReader n ->
  Block n ->
  BlockNode ->
  IO (Either ImportException (BlockData n))
importBlock r b node = importBlockAt r b node (genesisPlaces r.net)

-- | Import a block that builds on the best block, given where the node's
-- files hold it and its undo record, and give its data. 'PrevBlockNotBest'
-- for a block that does not build on the best block; 'BestBlockNotFound'
-- for one other than the genesis block on an empty folder; 'OrphanInput'
-- for one that spends what is not in the chain, or is spent; 'UndoNotRead'
-- for an undo record that the node's files do not hold, or that does not
-- fit the block.
importBlockAt ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Block n ->
  BlockNode ->
  BlockFileVal ->
  IO (Either ImportException (BlockData n))
importBlockAt r b node places = fmap fst <$> importBlockTimed r b node places

-- | How long each stage of the import of a block took, in seconds.
data BlockTimes = BlockTimes
  { -- | working out what the import needs of the block
    prepare :: !Double,
    -- | reading the undo record of the block and finding the outputs that
    -- it spends
    prefetch :: !Double,
    -- | of those, finding the outputs
    unspentReads :: !Double,
    -- | making the step of the block, in memory
    apply :: !Double,
    -- | putting the step on the layer, and reading the block back
    write :: !Double
  }
  deriving (Eq, Show)

-- | 'importBlockAt', with how long its stages took: for the metrics of the
-- store.
importBlockTimed ::
  (KnownNetwork n) =>
  DatabaseReader n ->
  Block n ->
  BlockNode ->
  BlockFileVal ->
  IO (Either ImportException (BlockData n, BlockTimes))
importBlockTimed r b node places = do
  made <- withHeld folder r.net r.spanBits r.metrics $ \held -> do
    let c = held.chain
        parent = Blocks.newest c.blocks
    case parent of
      Nothing | not (isGenesis node) -> return (Left BestBlockNotFound)
      Just p | p.hash /= b.header.prev -> return (Left PrevBlockNotBest)
      _ -> do
        (pb, prepare) <- stopwatch (prepareBlock r.net b)
        (undo, reading) <- stopwatch readUndo
        case undo of
          Left e -> return (Left e)
          Right bytes -> do
            (sources, unspentReads) <- stopwatch (findSources c pb)
            (subsidy, counting) <- stopwatch (subsidyOf c)
            let first = maybe 0 (\p -> p.first + fromIntegral p.count) parent
                firstOutput = maybe 0 (\p -> p.firstOutput + fromIntegral p.outputCount) parent
                inp =
                  StepInput
                    { net = r.net,
                      keyed = c.keyed,
                      spanBits = r.spanBits,
                      first,
                      firstOutput,
                      subsidy,
                      places,
                      undo = bytes,
                      source = (`Map.lookup` sources)
                    }
            (step, apply) <- stopwatch (evaluate (blockStep inp pb node))
            let times write =
                  BlockTimes
                    { prepare,
                      prefetch =
                        reading + unspentReads + counting,
                      unspentReads,
                      apply,
                      write
                    }
            return ((,times) <$> step)
  case made of
    Left e -> return (Left e)
    Right (step, times) -> do
      (done, write) <- stopwatch (put step)
      return ((,times write) <$> done)
  where
    put step =
      pushStep folder step >>= \case
        Left (S.NotNext _ _) -> return (Left PrevBlockNotBest)
        Left (S.Malformed e) -> throwIO (userError ("The step of block " <> hex <> " is malformed: " <> e))
        Right () ->
          withHeld folder r.net r.spanBits r.metrics $ \held ->
            C.getBlock held.chain h >>= \case
              Just bd -> return (Right bd)
              Nothing -> throwIO (userError ("The folder lacks block " <> hex <> " just imported"))
    folder = writerFolder r
    h = headerHash b.header
    hex = show (blockHashToHex h)
    readUndo = case places.undo of
      Nothing -> return (Right Nothing)
      Just at -> case r.blockFiles of
        Nothing -> return (Left (UndoNotRead "the store reads no node's files"))
        Just bf -> either (Left . UndoNotRead) (Right . Just) <$> readUndoData bf at b.header.prev
    -- the new coins of the block: on Bitcoin Cash, after the switch to
    -- blocks of one minute, of the blocks before it too
    subsidyOf c = do
      switched <-
        if isGenesis node
          then return Nothing
          else fasterBlocksHeight r.net (C.getBlockTime c) (node.height - 1)
      return (blockSubsidy r.net switched node.height)

-- | Where each output that a block spends and does not make is, read in a
-- view on all cores. An output that is not found is left out: the step
-- refuses its input as an 'OrphanInput'.
findSources :: Chain n -> PreparedBlock n -> IO (Map.Map OutPoint Source)
findSources c pb = do
  found <- concat <$> onAllCores 64 256 (mapM one) outside
  return (Map.fromList [(o, s) | (o, Just s) <- found])
  where
    made = Map.fromList [(p.txid, ()) | p <- pb.txs]
    outside = [o | p <- pb.txs, o <- p.spends, not (Map.member o.hash made)]
    one o =
      C.outputSource c o >>= \case
        Nothing -> return (o, Nothing)
        Just (n, output)
          | n > fromIntegral (maxBound :: Word32) ->
              throwIO (userError ("A transaction number above 32 bits: " <> show n))
          | otherwise -> return (o, Just Source {number = fromIntegral n, output})

-- | A block taken back: its hash and its height.
data TakenBack = TakenBack
  { hash :: !BlockHash,
    head :: !BlockHead
  }

-- | Why the best block was not taken back.
data TakeBackFailure
  = -- | the block is not one to take back: 'BlockNotBest' for a block that
    -- is not the best block, 'BestBlockNotFound' for an empty folder or
    -- the genesis block
    NotToTakeBack !ImportException
  | -- | the steps of the folder do not reach below the block:
    -- 'Sediment.TooDeep' when the files hold it, and then only a rebuild
    -- of the folder takes it back
    StepsNotDropped !S.RollbackFailure
  deriving (Eq, Show)

-- | Take the best block back: drop its step, and keep it, with the ids of
-- its transactions, as a block taken back, a t'LeftBlock'.
takeBack :: DatabaseReader n -> BlockHash -> IO (Either TakeBackFailure TakenBack)
takeBack r h = do
  found <- withHeld folder r.net r.spanBits r.metrics $ \held -> do
    let c = held.chain
    case Blocks.newest c.blocks of
      Nothing -> return (Left BestBlockNotFound)
      Just best
        | best.hash /= h -> return (Left BlockNotBest)
        | otherwise ->
            case Blocks.heightOf c.blocks h of
              Nothing -> return (Left BestBlockNotFound)
              Just height
                | height == 0 -> return (Left BestBlockNotFound)
                | otherwise -> do
                    record <- C.recordAt c height h
                    let bhead = recordHead height record
                    txids <- C.blockTxIds c bhead
                    return (Right (height, record, bhead {main = False}, txids))
  case found of
    Left e -> return (Left (NotToTakeBack e))
    Right (height, record, bhead, txids) -> do
      let parent = StepId {height = height - 1, hash = encodeSmall record.header.prev}
      rollbackTo
        folder
        parent
        [LeftBlock {hash = h, head = bhead, txids, places = BlockFileVal {block = record.block, undo = record.undo}}]
        >>= \case
          Left e -> return (Left (StepsNotDropped e))
          Right () -> return (Right TakenBack {hash = h, head = bhead})
  where
    folder = writerFolder r
