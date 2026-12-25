-- | The join of step 3 of the first build as a slow, pure function,
-- 'rangeSpenders', with maps where the spend kernel in C
-- ("Haskoin.Store.Settled.Kernel.Spend") has a table of its own making:
-- the rules of "Haskoin.Store.Settled.Build.SpendJoin", which say what is
-- right. 'kernelSpenders' runs the kernel on a whole range with vectors,
-- as a task of the build does with its memory, so that the specs ask both
-- the same cases.
module Haskoin.Store.Settled.Build.SpendJoinRules
  ( RangeError (..),
    rangeSpenders,
    kernelSpenders,
    unspent,
  )
where

import Control.Exception (bracket)
import Control.Monad (foldM, unless, when, zipWithM)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Word (Word32, Word64)
import Foreign.Marshal.Alloc (free, mallocBytes)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Build.Packed (Form (..), spendForm)
import Haskoin.Store.Settled.Build.SpendJoin
import Haskoin.Store.Settled.Files.Spenders (Spender (..), noSpender)
import Haskoin.Store.Settled.Kernel.Spend (indexTxs, joinSpends, slotCount, slotSize, withPackedPlace)
import Haskoin.Store.Settled.Scan.BuildRecord (IdPrefix, SpendRecord (..), TxPlace (..))
import System.IO.Unsafe (unsafePerformIO)

-- | The count of the transactions of a range.
rangeTxs :: RangeBlocks -> Int
rangeTxs blocks = if VS.null blocks.txStarts then 0 else fromIntegral (VS.last blocks.txStarts)

-- | The count of the outputs of a range: the records of its part of the
-- file of spenders.
rangeOutputs :: RangeBlocks -> Int
rangeOutputs blocks = if VS.null blocks.outputStarts then 0 else fromIntegral (VS.last blocks.outputStarts)

-- | The most outputs of a transaction that the kernel counts:
-- 8,388,607. A block of 4 million bytes has fewer than half a million.
mostOutputs :: Word64
mostOutputs = 0x7fffff

-- | Why a join gives no spenders.
data RangeError
  = NotIndexed !IndexError
  | -- | the join stopped at the record of this rank
    Stopped !Int !Stop
  deriving (Eq, Show)

-- | A transaction of a range as a spend record needs it: the rank of
-- its first output among the outputs of the range, and the count of its
-- outputs.
data Made = Made !Word64 !Word64

-- | The spender of each output of a range, from the starts of the ids
-- and the places of its transactions, in the order of the chain, and
-- from its spend records: the spender with its input, or
-- 'unspent'. The second argument is
-- the count of the transactions of the whole chain.
--
-- A transaction with no output is not looked for: nothing spends from
-- it.
rangeSpenders ::
  RangeBlocks ->
  Word32 ->
  VS.Vector IdPrefix ->
  VS.Vector TxPlace ->
  VS.Vector SpendRecord ->
  Either RangeError (VS.Vector Spender)
rangeSpenders blocks chainTxs ids places spends = do
  unless
    (wellFormed blocks && VS.length ids == rangeTxs blocks && VS.length places == rangeTxs blocks)
    (Left (NotIndexed BadLayout))
  made <- either (Left . NotIndexed) Right (concat <$> mapM blockTxs [0 .. blockCount blocks - 1])
  let byBlock = Map.fromListWith (flip (<>)) [(key, [tx]) | (key, tx) <- made]
  spenders <- foldM (place byBlock) IntMap.empty (zip [0 ..] (VS.toList spends))
  pure (VS.generate (rangeOutputs blocks) (\output -> IntMap.findWithDefault unspent output spenders))
  where
    start numbers block = numbers VS.! block
    -- The transactions of a block that have an output, each under its
    -- block and the start of its id, or the first one whose place is
    -- wrong
    blockTxs :: Int -> Either IndexError [((Int, IdPrefix), Made)]
    blockTxs block = concat <$> zipWithM one txs (drop 1 positions <> [outputs])
      where
        txs = [fromIntegral (start blocks.txStarts block) .. fromIntegral (start blocks.txStarts (block + 1)) - 1]
        positions = [fromIntegral (places VS.! tx).firstOutput | tx <- txs]
        base = start blocks.outputStarts block
        outputs = start blocks.outputStarts (block + 1) - base
        one tx next = do
          let position = fromIntegral (places VS.! tx).firstOutput
          when (next < position || next > outputs) (Left (BadPlace tx))
          when (next - position > mostOutputs || base + position >= 2 ^ (40 :: Int)) (Left (TooLarge tx))
          pure [((block, ids VS.! tx), Made (base + position) (next - position)) | next > position]
    -- The spenders with the one of a record more, or why the record
    -- stops the join
    place :: Map (Int, IdPrefix) [Made] -> IntMap Spender -> (Int, SpendRecord) -> Either RangeError (IntMap Spender)
    place byBlock spenders (rank, spend) = do
      let block = fromIntegral spend.height - fromIntegral blocks.firstHeight :: Int
          stop :: Stop -> Either RangeError a
          stop = Left . Stopped rank
      when (block < 0 || block >= blockCount blocks) (stop (Refused HeightOutside))
      when (spend.spender >= chainTxs) (stop (Refused UnknownSpender))
      case Map.findWithDefault [] (block, spend.txid) byBlock of
        [] -> stop (Refused NoTransaction)
        [Made first count] -> do
          when (fromIntegral spend.output >= count) (stop (Refused NoOutput))
          let output = fromIntegral first + fromIntegral spend.output
          case IntMap.lookup output spenders of
            Just earlier -> stop (Refused (SpentTwice earlier.tx))
            Nothing -> pure (IntMap.insert output (Spender spend.spender spend.input) spenders)
        _ -> stop Twins

-- | The spender of each output of a range, by the kernel: the same
-- arguments and the same answer as 'rangeSpenders'. It packs the spend
-- records first.
kernelSpenders ::
  RangeBlocks ->
  Word32 ->
  VS.Vector IdPrefix ->
  VS.Vector TxPlace ->
  VS.Vector SpendRecord ->
  Either RangeError (VS.Vector Spender)
kernelSpenders blocks chainTxs ids places spends
  | not (wellFormed blocks) || VS.length ids /= rangeTxs blocks || VS.length places /= rangeTxs blocks =
      Left (NotIndexed BadLayout)
  | otherwise = unsafePerformIO . bracket (mallocBytes (slotSize * slots)) free $ \table ->
      VS.unsafeWith ids $ \idBytes -> VS.unsafeWith places $ \placeBytes ->
        indexTxs blocks (castPtr idBytes) (castPtr placeBytes) slots table >>= \case
          Left failed -> pure (Left (NotIndexed failed))
          Right _ -> do
            part <- VSM.replicate (rangeOutputs blocks) unspent
            stopped <- VS.unsafeWith spends $ \records ->
              bracket (mallocBytes (max 1 (spendForm.mostPacked * VS.length spends))) free $ \body -> do
                _ <- spendForm.pack (castPtr records) (VS.length spends) body
                withPackedPlace body $ \place ->
                  VSM.unsafeWith part (joinSpends blocks chainTxs table slots place (VS.length spends))
            case stopped of
              (rank, Just (spend, stop))
                | spend == spends VS.! rank -> pure (Left (Stopped rank stop))
                | otherwise -> fail ("the kernel hands over " <> show spend <> " as record " <> show rank)
              (_, Nothing) -> Right <$> VS.freeze part
  where
    slots = slotCount (rangeTxs blocks)

-- | The record of an output that nothing spends, as the build fills a part
-- before the join: every byte @ff@.
unspent :: Spender
unspent = Spender noSpender noSpender
