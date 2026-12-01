-- | The model that the tests of the bootstrap compare with: the blocks of
-- the best chain of a folder, decoded with haskoin-core, and the coins
-- after a block by a replay of the blocks in order with a map.
module Haskoin.Store.Bootstrap.Model
  ( Coin,
    chainOf,
    undoPlacesOf,
    replay,
    commitmentOf,
    coinsOfDb,
  )
where

import Control.Monad (foldM, forM)
import Data.ByteString qualified as B
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Database.RocksDB.Query (matchingAsListCF)
import Haskoin
  ( Block (..),
    BlockHeight,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    commitmentToHex,
    txHash,
  )
import Haskoin.Store.Bootstrap.Coins (isCoin)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Reader (DatabaseReader (..), unspentCF, withLayeredReader)
import Haskoin.Store.Database.Types (UnspentKey (..), UnspentVal (..))
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    Survey (..),
    openBlocksFolder,
    surveyFolder,
    withNodeFile,
  )
import Haskoin.Validation.NodeFiles (Place (..), readBlock)
import Haskoin.Validation.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlocks)
import Haskoin.Validation.UtxoHash (addRawCoin, emptyUtxoHash, utxoCommitment)

-- | A coin of the model: amount, script, height, position in its block.
type Coin = (Integer, B.ByteString, BlockHeight, Int)

-- | The blocks of the best chain of a folder, decoded, lowest first.
chainOf :: Network -> FilePath -> IO [(BlockHeight, Block)]
chainOf net path = do
  folder <- openBlocksFolder net path
  survey <- either (fail . show) pure =<< surveyFolder 2 folder
  forM (chainBlocks (bestChain survey.tree survey.pairing)) $ \b -> do
    block <-
      withNodeFile folder BlockFile b.block.place.file $ \file ->
        readBlock folder.key file b.block.place b.block.hash
    either fail (pure . (,) b.block.height) block

-- | Where the undo data of each block of the best chain of a folder is.
undoPlacesOf :: Network -> FilePath -> IO [(BlockHeight, Place)]
undoPlacesOf net path = do
  folder <- openBlocksFolder net path
  survey <- either (fail . show) pure =<< surveyFolder 2 folder
  pure [(b.block.height, place) | b <- chainBlocks (bestChain survey.tree survey.pairing), Just place <- [b.undo]]

-- | The coins after the block of a height, by a replay of the blocks in
-- order with a map: what the bootstrap must find with no order at all.
replay :: Network -> BlockHeight -> [(BlockHeight, Block)] -> Either String (Map OutPoint Coin)
replay net end blocks = foldM connect Map.empty [b | b@(h, _) <- blocks, h >= 1, h <= end]
  where
    -- On Bitcoin a transaction spends outputs made before it. On Bitcoin
    -- Cash the transactions of a block are in the order of their ids, so
    -- one can spend an output of a later one: all are made first.
    connect coins (height, block) = case net.chain of
      Bitcoin -> foldM (\cs t -> make height t <$> spends cs t) coins (zip [0 ..] block.txs)
      BitcoinCash -> foldM spends (foldl (flip (make height)) coins (zip [0 ..] block.txs)) (zip [0 ..] block.txs)
    spends coins (position, tx) = if position == (0 :: Int) then Right coins else foldM spend coins tx.inputs
    make height (position, tx) coins = foldl (made height position (txHash tx)) coins (zip [0 ..] tx.outputs)
    spend coins input
      | Map.member input.outpoint coins = Right (Map.delete input.outpoint coins)
      | otherwise = Left ("a missing output is spent: " <> show input.outpoint)
    made height position txid coins (index, out)
      | isCoin net out.script =
          Map.insert (OutPoint txid index) (toInteger out.value, out.script, height, position) coins
      | otherwise = coins

-- | The commitment of the coins of a model, as the node prints it.
commitmentOf :: Network -> Map OutPoint Coin -> Text
commitmentOf net coins = commitmentToHex (utxoCommitment (Map.foldlWithKey' add (emptyUtxoHash net) coins))
  where
    add h op (value, script, height, position) = addRawCoin op (fromInteger value) script height (position == 0) h

-- | The coins of the database of a store.
coinsOfDb :: Network -> FilePath -> IO [(OutPoint, Coin)]
coinsOfDb net dir =
  withLayeredReader net 20 20 dir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader -> do
    entries <- matchingAsListCF reader.db (unspentCF reader.db) UnspentKeyB :: IO [(UnspentKey, UnspentVal)]
    pure
      [ (op, (toInteger v.value, v.script, height, fromIntegral position))
      | (UnspentKey op, v) <- entries,
        BlockRef {height, position} <- [v.block]
      ]

