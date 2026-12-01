-- |
-- Module      : Haskoin.Store.Bootstrap.Spent
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The search for the spend that an undo record lies about, once the sums
-- of the digests say that there is one among the outputs made in a range
-- of heights ("Haskoin.Store.Settled.Kernel.Digest").
--
-- The sums say where the outputs were made, not who spends them. The
-- settled files say that: @spenders.dat@ names the transaction that
-- spends each output. So for each block of the range, the search decodes
-- the block, finds the blocks of the spenders of its outputs, decodes
-- those with their undo records, and compares what each record says of an
-- output of the block with the output itself: its amount, its script, the
-- height of its block and whether a coinbase made it.
--
-- It decodes with haskoin-core and reads one block at a time: it is slow,
-- and runs only when a bootstrap is about to stop, to say why.
module Haskoin.Store.Bootstrap.Spent
  ( Mismatch (..),
    Differs (..),
    describeMismatch,
    findMismatches,
  )
where

import Control.Monad (forM)
import Data.Bifunctor (first)
import Data.ByteString qualified as B
import Data.Bytes.Get (runGetS)
import Data.Bytes.Serial (deserialize)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, mapMaybe)
import Data.Serialize (getWord32le, runGet)
import Data.Word (Word64)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    headerHash,
    txHash,
  )
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount, heightOfTx)
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder (..), readBlock, readUndo)
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Validation.NodeFiles (checkUndo, decodeUndo)
import System.IO (IOMode (ReadMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)

-- | How what an undo record says of an output differs from the output.
data Differs
  = -- | the amount of the record, and the amount of the output
    AmountDiffers !Word64 !Word64
  | ScriptDiffers
  | -- | the height of the record, and the height of the block of the output
    HeightDiffers !BlockHeight !BlockHeight
  | -- | what the record says: whether a coinbase made the output
    CoinbaseDiffers !Bool
  | -- | the undo record of the spending block does not decode, or is not
    -- one of that block
    UndoUnreadable !String
  deriving (Eq, Show)

-- | A spend whose undo record does not describe the output that it
-- spends.
data Mismatch = Mismatch
  { -- | the block of the spending transaction
    height :: !BlockHeight,
    block :: !BlockHash,
    -- | the spending transaction, and which of its inputs
    tx :: !TxHash,
    input :: !Int,
    -- | the output that it spends, and the height of its block
    outpoint :: !OutPoint,
    made :: !BlockHeight,
    differs :: ![Differs]
  }
  deriving (Eq, Show)

-- | A mismatch as a sentence.
describeMismatch :: Mismatch -> String
describeMismatch m =
  unwords
    [ "input",
      show m.input,
      "of transaction",
      show m.tx,
      "in block",
      show m.height,
      "(" <> show m.block <> ")",
      "spends output",
      show m.outpoint.index,
      "of transaction",
      show m.outpoint.hash,
      "of block",
      show m.made <> ",",
      "and the undo record of the spending block says of that output:",
      unwords (map what m.differs)
    ]
  where
    what = \case
      AmountDiffers said is -> "an amount of " <> show said <> " where it holds " <> show is <> ";"
      ScriptDiffers -> "another script;"
      HeightDiffers said is -> "height " <> show said <> " where it is " <> show is <> ";"
      CoinbaseDiffers True -> "a coinbase output, which it is not;"
      CoinbaseDiffers False -> "no coinbase output, which it is;"
      UndoUnreadable e -> "nothing that can be read (" <> e <> ");"

-- | The spends of outputs made in blocks of these heights (the first, and
-- the one after the last) whose undo record does not describe the output:
-- see the head of the module. An 'IOError' of a file is thrown.
findMismatches ::
  BlocksFolder ->
  Blocks ->
  -- | @spenders.dat@
  FilePath ->
  (BlockHeight, BlockHeight) ->
  IO [Mismatch]
findMismatches folder blocks spendersPath (from, to) =
  withBinaryFile spendersPath ReadMode $ \spenders ->
    fmap concat . forM [h | h <- [from .. to], h < to, fromIntegral h < blockCount blocks] $ \made ->
      case blockAt blocks made of
        Nothing -> pure []
        Just entry ->
          decoded entry >>= \case
            Nothing -> pure []
            Just block -> do
              hSeek spenders AbsoluteSeek (4 * fromIntegral entry.firstOutput)
              bytes <- B.hGet spenders (4 * fromIntegral entry.outputCount)
              let count = fromIntegral entry.outputCount :: Int
                  numbers = either (const []) id (runGet (mapM (const getWord32le) [1 .. count]) bytes)
                  heights = nub (mapMaybe (heightOfTx blocks) (filter (/= noSpender) numbers))
                  outputs =
                    Map.fromList
                      [ (OutPoint (txHash t) index, (out, position == (0 :: Int)))
                      | (position, t) <- zip [0 ..] block.txs,
                        (index, out) <- zip [0 ..] t.outputs
                      ]
              concat <$> mapM (spendsIn made outputs) heights
  where
    decoded entry = either (const Nothing) Just . runGetS deserialize <$> readBlock folder entry.block
    spendsIn made outputs height = case blockAt blocks height of
      Nothing -> pure []
      Just entry ->
        decoded entry >>= \case
          Nothing -> pure []
          Just spending -> do
            undo <- case entry.undo of
              Nothing -> pure (Right [])
              Just place -> do
                record <- readUndo folder place
                pure (checkUndo spending.header.prev record >>= first show . decodeUndo folder.network)
            pure (compared made outputs height spending undo)

-- | The spends of a block of outputs of a map, each compared with what
-- the undo data of the block says of it.
compared ::
  BlockHeight ->
  Map OutPoint (TxOut, Bool) ->
  BlockHeight ->
  Block ->
  Either String [[Utxo]] ->
  [Mismatch]
compared made outputs height spending undo =
  catMaybes
    [ mismatch t n i <$> wrong
    | (position, t) <- zip [1 :: Int ..] (drop 1 spending.txs),
      (n, i) <- zip [0 ..] t.inputs,
      Just (out, coinbase) <- [Map.lookup i.outpoint outputs],
      let wrong = case undo of
            Left e -> Just [UndoUnreadable e]
            Right entries -> case drop n =<< take 1 (drop (position - 1) entries) of
              said : _ -> case differences out coinbase said of
                [] -> Nothing
                found -> Just found
              [] -> Just [UndoUnreadable "the record has no entry for this input"]
    ]
  where
    mismatch t n i differs =
      Mismatch
        { height,
          block = headerHash spending.header,
          tx = txHash t,
          input = n,
          outpoint = i.outpoint,
          made,
          differs
        }
    differences out coinbase said =
      [AmountDiffers said.output.value out.value | said.output.value /= out.value]
        <> [ScriptDiffers | said.output.script /= out.script]
        <> [HeightDiffers said.height made | said.height /= made]
        <> [CoinbaseDiffers said.coinbase | said.coinbase /= coinbase]
